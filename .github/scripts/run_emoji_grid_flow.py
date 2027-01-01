#!/usr/bin/env python3
"""Run the emoji grid check on a long message against an isolated stock OpenCode server."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import runpy
import subprocess

ROOT = Path(__file__).resolve().parents[2]
OFFLINE = runpy.run_path(str(ROOT / "scripts/test_opencode_offline.py"))
FLOW = runpy.run_path(str(ROOT / ".github/scripts/run_simulator_flow.py"))
TEST = "testEmojiGridShowsEveryEmojiOnALongMessage"


def test_manifest(source, environment):
    payload = plistlib.loads(source.read_bytes())
    if "TestConfigurations" in payload:
        targets = [target for config in payload["TestConfigurations"] for target in config["TestTargets"]]
    else:
        targets = [target for key, target in payload.items() if key != "__xctestrun_metadata__"]
    if len(targets) != 1 or not targets[0].get("IsUITestBundle"):
        raise RuntimeError("Expected only the Unbound UI test target.")
    targets[0].setdefault("EnvironmentVariables", {}).update(environment)
    target = source.with_name("emoji-grid.xctestrun")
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


def run_test(manifest, device, workspace, environment, kind):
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
        if any(marker in line for marker in ("Unfolded Duo window:", "XCTAssert", "error:", "Test Case ",
                                             "** TEST ", "Could not scroll", "Couldn’t tap", "Picture:")):
            print(line)
    if result.exists():
        export_pictures(result, workspace)
    if status:
        raise RuntimeError(f"{TEST} timed out." if timed_out else f"{TEST} failed on {kind} (exit {status}).")
    summary = json.loads(subprocess.check_output(
        ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result)]))
    if [summary.get(key) for key in ("passedTests", "failedTests", "skippedTests")] != [1, 0, 0]:
        raise RuntimeError(f"{TEST} did not pass without skips on {kind}.")
    print(f"{TEST} passed on {kind} (1 passed, 0 failed, 0 skipped).")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("device")
    parser.add_argument("workspace", type=Path)
    parser.add_argument("kind", choices=("iphone", "ipad", "duo"))
    args = parser.parse_args()
    os.umask(0o077)
    workspace = args.workspace.resolve()
    workspace.mkdir(parents=True, exist_ok=True)
    binary = FLOW["STOCK"]["checked_binary"](args.binary)
    reply = " ".join(f"Part {part} of the desert notes is finished." for part in range(1, 41))
    with FLOW["stock_fixture"](binary, workspace) as fixture:
        project = fixture.session("Field notes", primary=True, order=0)
        fixture.model.answer = lambda body: reply
        fixture.prompt(project, "What about the desert?")

        def arrived():
            rows = fixture.request("GET", f"/api/session/{project}/message?limit=200")["data"]
            return any(reply in json.dumps(row) for row in rows)

        OFFLINE["wait_for"](arrived, "the long fixture reply", seconds=30, interval=0.2)
        invite = fixture.request("POST", "/api/pair")["code"]
        environment = {
            "OC_TEST_MENU_PAIR": f"http://127.0.0.1:{fixture.port}/auth/connect/{invite}",
            "OC_TEST_LONG_WORDS": reply,
        }
        if args.kind == "duo":
            environment["OC_TEST_DUO_UNFOLDED"] = "1"
        if args.kind in ("duo", "ipad"):
            environment["OC_TEST_WIDE"] = "2" if args.kind == "duo" else "1"
        run_test(args.manifest, args.device, workspace, environment, args.kind)


if __name__ == "__main__":
    main()
