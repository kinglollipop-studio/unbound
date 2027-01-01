#!/usr/bin/env python3
"""Run the manual Duo question choice check against an isolated stock OpenCode server."""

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
STOCK = runpy.run_path(str(ROOT / "packages/opencode-artifacts-plugin/test_stock_opencode_2_6_7.py"))
ARTIFACTS = "/api/experimental/artifacts"
TEST = "testOnePreviewDoesNotReplaceTheChoices"


class Fixture:
    def __init__(self, model, port, auth, project):
        self.model, self.port, self.auth, self.project = model, port, auth, project

    def request(self, method, path, body=None, status=200):
        return STOCK["http_req"](self.port, method, path, body=body, auth=self.auth, expect=status)[1]

    def session(self, title, **sidebar):
        sid, _ = STOCK["create_session"](self.port, self.auth, self.project, title)
        self.request("PATCH", f"/api/session/{sid}", {"metadata": {"unbound.sidebar": sidebar}}, status=204)
        return sid

    def artifact(self, sid, title, words):
        location = urlencode({"location[directory]": str(self.project)})
        return self.request("POST", f"{ARTIFACTS}?{location}", {
            "sessionID": sid, "title": title, "visibility": "local",
            "files": {"index.html": f"<!doctype html><html><body>{words}</body></html>"},
        })["data"]["id"]

    def prompt(self, sid, words):
        STOCK["send_prompt"](self.port, self.auth, sid, words)


@contextmanager
def stock_fixture(binary, workspace):
    home = workspace / "home"
    config = home / ".config/opencode/opencode.jsonc"
    project = workspace / "project"
    for folder in (home / ".xdg-data", home / ".xdg-cache", home / ".xdg-state", project, workspace / "tmp"):
        folder.mkdir(parents=True)

    with OFFLINE["Models"]() as model:
        thread = threading.Thread(target=model.serve_forever, daemon=True)
        thread.start()
        try:
            profile = STOCK["base_config"](OFFLINE, model, plugins=[], codemode=False)
            profile["policies"] = [{"action": "experimental.server.pair", "resource": "*", "effect": "allow"}]
            STOCK["write_commented_config"](config, profile)
            with STOCK["start_opencode"](binary, OFFLINE, workspace, project, model.server_port) as (port, auth):
                yield Fixture(model, port, auth, project)
        finally:
            model.shutdown()
            thread.join()


def seed_question(fixture):
    project = fixture.session("Layout review", project=True, order=1)
    artifact = fixture.artifact(project, "Fixture artifact", "Read the fixture artifact.")
    reader = f"{ARTIFACTS}/{artifact}/view/"
    labels = ["Use it", "Change it", "Leave it"]
    references = [artifact, reader, f"http://127.0.0.1:{fixture.port}{reader}"]
    prompt = "Ask about the layout preview."
    fixture.model.queue(prompt, "question", {"questions": [
        {"header": "Start", "question": "What should happen first?",
         "options": [{"label": label, "description": f"{label} the review."} for label in ("Start", "Wait", "Stop")]},
        {"header": "Layout", "question": "What should we do with the layout?",
         "options": [{"label": label, "description": f"Review the layout.\nPreview: {reference}"}
                     for label, reference in zip(labels, references, strict=True)]},
    ]})
    fixture.prompt(project, prompt)
    path = f"/api/session/{project}/form"

    def find_question():
        return next((form for form in fixture.request("GET", path)["data"]
                     if form.get("metadata", {}).get("kind") == "question"), None)

    form = OFFLINE["wait_for"](find_question, "native question form", seconds=30)
    return {
        "OC_TEST_PREVIEW_MODE": "shared",
        "OC_TEST_PREVIEW_CHOICES": json.dumps(labels),
        "OC_TEST_DECISION_PROJECT": project,
    }, f"{path}/{form['id']}"


def test_manifest(source, environment):
    payload = plistlib.loads(source.read_bytes())
    if "TestConfigurations" in payload:
        targets = [target for config in payload["TestConfigurations"] for target in config["TestTargets"]]
    else:
        targets = [target for key, target in payload.items() if key != "__xctestrun_metadata__"]
    if len(targets) != 1 or not targets[0].get("IsUITestBundle"):
        raise RuntimeError("Expected only the Unbound UI test target.")
    targets[0].setdefault("EnvironmentVariables", {}).update(environment)
    # __TESTROOT__ must still resolve beside the build products.
    target = source.with_name("question-choice.xctestrun")
    fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as handle:
        plistlib.dump(payload, handle)
    return target


def run_test(manifest, device, workspace, environment, invite):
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
    # Only diagnostics useful for these tests, never the raw XCTest log or fixture outputs.
    for line in log.read_text(errors="replace").splitlines():
        if any(marker in line for marker in ("Unfolded Duo window:", "XCTAssert", "error:", "Test Case ",
                                             "** TEST ", "Could not scroll", "Couldn’t tap")):
            print(line.replace(invite, "[fixture invitation]"))
    if status:
        raise RuntimeError(f"{TEST} timed out." if timed_out else f"{TEST} exited {status}.")
    summary = json.loads(subprocess.check_output(
        ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result)]))
    if [summary.get(key) for key in ("passedTests", "failedTests", "skippedTests")] != [1, 0, 0]:
        raise RuntimeError(f"{TEST} did not pass without skips.")
    print(f"{TEST} passed on the unfolded Duo (1 passed, 0 failed, 0 skipped).")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("device")
    parser.add_argument("workspace", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    binary = STOCK["checked_binary"](args.binary)
    with stock_fixture(binary, args.workspace.resolve()) as fixture:
        fixture.session("Everything", primary=True, order=0)
        environment, receipt = seed_question(fixture)
        print("Seeded stock OpenCode for question choice.", flush=True)
        invite = fixture.request("POST", "/api/pair")["code"]
        environment["OC_TEST_DECISION_PAIR"] = f"http://127.0.0.1:{fixture.port}/auth/connect/{invite}"
        environment["OC_TEST_DUO_UNFOLDED"] = "1"
        run_test(args.manifest, args.device, args.workspace, environment, invite)
        state = fixture.request("GET", receipt)["data"]["state"]
        if state.get("status") != "answered" or state.get("answer") != {
            "q0": "A custom first answer", "q1": "Change it"
        }:
            raise RuntimeError("OpenCode did not record both question answers.")
        print("OpenCode recorded the custom answer and the selected choice.")


if __name__ == "__main__":
    main()
