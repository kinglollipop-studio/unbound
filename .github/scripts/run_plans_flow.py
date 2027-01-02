#!/usr/bin/env python3
"""Run the flat plan usage and live agent counts check against an isolated stock OpenCode server."""

import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import plistlib
import runpy
import subprocess
import threading
from urllib.parse import urlencode

ROOT = Path(__file__).resolve().parents[2]
OFFLINE = runpy.run_path(str(ROOT / "scripts/test_opencode_offline.py"))
FLOW = runpy.run_path(str(ROOT / ".github/scripts/run_simulator_flow.py"))
STOCK = FLOW["STOCK"]
TEST = "testFlatPlansShowCountedUsageInLightAndDark"

PLUGIN = '''const object = { input: { type: "object" }, output: { type: "object" } }
export default { id: "unbound.limits", async setup(ctx) {
  await ctx.rpc.register({ id: "unbound.limits", methods: { listLimits: object }, events: {} }, {
    listLimits: async () => {
      const checkedAt = Date.now()
      const timeZone = "America/New_York"
      const since = checkedAt - 45 * 60 * 1000
      const reset = checkedAt + 60 * 60 * 1000
      const planRow = (provider, name, wallet, usage) => ({ provider, name, group: "example", kind: "plan", state: "ok",
        balance: { left: wallet, currency: "USD" }, plan: { name: "Plan" }, note: null,
        billingUrl: "https://app.openscale.so/credits", checkedAt, ...(usage ? { usage } : {}) })
      const claude = { provider: "claude-agent", name: "Claude", readable: true, usedBy: ["Claude"],
        accounts: [{ id: "claude-1", ordinal: 1, state: "ok", checkedAt, windows: [
          { id: "five-hour", label: "5-hour limit", percent: 34, reached: false, resetAt: reset },
          { id: "week", label: "Weekly limit", percent: 41, reached: false, resetAt: reset + 4 * 86400000 },
        ] }], credits: { has: false }, checkedAt }
      return { alerts: true, providers: [claude], balances: [
        planRow("example-plan", "Example 1", 0.99, {
          counted: "server", timeZone,
          today: { answers: 42, tokens: 231000000, costUsd: 12.10 },
          last7Days: { answers: 1204, tokens: 9200000000, costUsd: 176.30 },
          wait: { averageMs: 2100, samples: 38, minutes: 15 },
          live: { limit: 16, answering: 3, waiting: 2, peak: 12, peakSince: since },
        }),
        planRow("example-plan-2", "Example 2", 1.00, {
          counted: "server", timeZone,
          today: { answers: 0, tokens: 0, costUsd: 0 },
          last7Days: { answers: 0, tokens: 0, costUsd: 0 },
          live: { limit: 16, answering: 0, waiting: 0, peak: 0 },
        }),
        { provider: "example-paygo", name: "Example (pay as you go)", group: "example", kind: "credit", state: "ok",
          balance: { left: 0.99, currency: "USD" }, plan: null, note: null,
          billingUrl: "https://billing.example.com/credits", checkedAt },
        { provider: "other-credit", name: "Other Credit", group: "other", kind: "credit", state: "ok",
          balance: { left: 8.42, currency: "USD" }, plan: null, note: null,
          billingUrl: "https://other.example.com/credits", checkedAt },
      ] }
    },
  })
} }
'''
FALLBACK_PLUGIN = '''const object = { input: { type: "object" }, output: { type: "object" } }
export default { id: "unbound.fallback", async setup(ctx) {
  let revision = 3
  let settings = { fallback: null, agents: {}, planLimit: "ask", placeOpenScaleWorkers: true }
  let failNext = true
  await ctx.rpc.register({ id: "unbound.fallback", methods: { getFallbacks: object, updateFallbacks: object }, events: {} }, {
    getFallbacks: async () => ({ revision, settings }),
    updateFallbacks: async (input) => {
      if (failNext) {
        failNext = false
        revision += 1
        return { ok: false, error: "fixture_save_failed" }
      }
      if (input?.expectedRevision !== revision) return { ok: false, error: "settings_conflict" }
      const patch = input?.settings ?? {}
      if (typeof patch.placeOpenScaleWorkers !== "boolean") return { ok: false, error: "invalid_setting:placeOpenScaleWorkers" }
      revision += 1
      settings = { ...settings, ...patch }
      return { ok: true, revision, settings }
    },
  })
} }
'''


@contextmanager
def plans_fixture(binary, workspace):
    home = workspace / "home"
    config = home / ".config/opencode/opencode.jsonc"
    project = workspace / "project"
    for folder in (home / ".xdg-data", home / ".xdg-cache", home / ".xdg-state", project, workspace / "tmp"):
        folder.mkdir(parents=True)
    plugin = workspace / "limits-fixture"
    plugin.mkdir()
    fallback = workspace / "fallback-fixture"
    fallback.mkdir()
    (plugin / "package.json").write_text(json.dumps({
        "name": "limits-fixture", "version": "1.0.0", "type": "module",
        "exports": {".": "./index.mjs", "./server": "./index.mjs"},
    }, indent=2) + "\n")
    (plugin / "index.mjs").write_text(PLUGIN)
    (fallback / "package.json").write_text(json.dumps({
        "name": "fallback-fixture", "version": "1.0.0", "type": "module",
        "exports": {".": "./index.mjs", "./server": "./index.mjs"},
    }, indent=2) + "\n")
    (fallback / "index.mjs").write_text(FALLBACK_PLUGIN)
    with OFFLINE["Models"]() as model:
        thread = threading.Thread(target=model.serve_forever, daemon=True)
        thread.start()
        try:
            profile = STOCK["base_config"](OFFLINE, model, plugins=[], codemode=False)
            profile["policies"] = [{"action": "experimental.server.pair", "resource": "*", "effect": "allow"}]
            profile["plugins"].append({"package": plugin.as_uri()})
            profile["plugins"].append({"package": fallback.as_uri()})
            STOCK["write_commented_config"](config, profile)
            with STOCK["start_opencode"](binary, OFFLINE, workspace, project, model.server_port) as (port, auth):
                yield FLOW["Fixture"](model, port, auth, project)
        finally:
            model.shutdown()
            thread.join()


def test_manifest(source, environment):
    payload = plistlib.loads(source.read_bytes())
    if "TestConfigurations" in payload:
        targets = [target for config in payload["TestConfigurations"] for target in config["TestTargets"]]
    else:
        targets = [target for key, target in payload.items() if key != "__xctestrun_metadata__"]
    if len(targets) != 1 or not targets[0].get("IsUITestBundle"):
        raise RuntimeError("Expected only the Unbound UI test target.")
    targets[0].setdefault("EnvironmentVariables", {}).update(environment)
    target = source.with_name("plans-flow.xctestrun")
    fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as handle:
        plistlib.dump(payload, handle)
    return target


def export_pictures(result, workspace):
    pictures = workspace / "screenshots"
    pictures.mkdir(parents=True, exist_ok=True)
    subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", str(result),
                    "--output-path", str(pictures)], check=False)
    manifest = pictures / "manifest.json"
    if not manifest.exists():
        print("No attachment manifest was exported.")
        return
    data = json.loads(manifest.read_text())

    def walk(node):
        if isinstance(node, dict):
            name = node.get("suggestedHumanReadableName") or node.get("name") or ""
            exported = node.get("exportedFileName")
            if name and exported:
                source = pictures / exported
                if source.exists():
                    target = pictures / ("".join(c if c.isalnum() else "-" for c in name.lower()).strip("-") + source.suffix)
                    if source != target:
                        source.replace(target)
                    print("Picture:", target)
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)

    walk(data)


def run_test(manifest, device, workspace, environment):
    manifest = test_manifest(manifest, environment)
    result = workspace / "ui.xcresult"
    command = ["xcrun", "xcodebuild", "test-without-building", "-xctestrun", str(manifest),
               "-destination", f"platform=iOS Simulator,id={device}", "-parallel-testing-enabled", "NO",
               f"-only-testing:UnboundUITests/DirectOpenCodeTests/{TEST}", "-resultBundlePath", str(result)]
    log = workspace / "ui.log"
    timed_out = False
    with log.open("w", encoding="utf-8") as output:
        child = subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            status = child.wait(timeout=950)
        except subprocess.TimeoutExpired:
            status = 124
            timed_out = True
        finally:
            OFFLINE["stop_child"](child)
    for line in log.read_text(errors="replace").splitlines():
        if any(marker in line for marker in ("XCTAssert", "error:", "Test Case ", "** TEST ", "Picture:")):
            print(line)
    if result.exists():
        export_pictures(result, workspace)
    if status:
        raise RuntimeError(f"{TEST} timed out." if timed_out else f"{TEST} failed on iPhone (exit {status}).")
    summary = json.loads(subprocess.check_output(
        ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result)]))
    if [summary.get(key) for key in ("passedTests", "failedTests", "skippedTests")] != [1, 0, 0]:
        raise RuntimeError(f"{TEST} did not pass without skips.")
    print(f"{TEST} passed (1 passed, 0 failed, 0 skipped).")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("device")
    parser.add_argument("workspace", type=Path)
    parser.add_argument("--duo", action="store_true", help="Running on the unfolded iPhone Duo")
    args = parser.parse_args()
    os.umask(0o077)
    workspace = args.workspace.resolve()
    workspace.mkdir(parents=True, exist_ok=True)
    binary = STOCK["checked_binary"](args.binary)
    with plans_fixture(binary, workspace) as fixture:
        project = fixture.session("Usage fixture", primary=True, order=0)
        location = "?" + urlencode({"location[directory]": str(fixture.project)})

        def active():
            rows = fixture.request("GET", "/api/plugin" + location)["data"]
            return all(any(row.get("id") == plugin_id and row.get("state", {}).get("status") == "active"
                           for row in rows) for plugin_id in ("unbound.limits", "unbound.fallback"))

        OFFLINE["wait_for"](active, "isolated plan fixtures", seconds=20, interval=0.15)
        fallback = fixture.request("POST", "/api/rpc/unbound.fallback/getFallbacks" + location, {"input": {}})["output"]
        if fallback["settings"].get("placeOpenScaleWorkers") is not True:
            raise RuntimeError("The isolated fallback fixture did not start with worker placement on.")
        reply = fixture.request("POST", "/api/rpc/unbound.limits/listLimits" + location, {"input": {}})["output"]
        busy, unused = reply["balances"][:2]
        if (busy["name"] != "Example 1" or unused["name"] != "Example 2"
                or busy.get("group") != "example" or busy.get("balance", {}).get("left") != 0.99
                or busy["usage"]["live"]["answering"] != 3 or unused["usage"]["live"]["peak"] != 0
                or reply["providers"][0]["provider"] != "claude-agent"):
            raise RuntimeError("The isolated limits fixture did not return the expected plans.")
        invite = fixture.request("POST", "/api/pair")["code"]
        environment = {
            "OC_TEST_CLAUDE_PLANS_PAIR": f"http://127.0.0.1:{fixture.port}/auth/connect/{invite}",
            "OC_TEST_CLAUDE_PLANS_READING": "flat",
            "OC_TEST_DUO_UNFOLDED": "1" if args.duo else "0",
        }
        run_test(args.manifest, args.device, workspace, environment)


if __name__ == "__main__":
    main()
