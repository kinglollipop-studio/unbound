#!/usr/bin/env python3
"""Run one unfolded Duo flow against an isolated stock OpenCode server."""

import argparse
from contextlib import contextmanager, nullcontext
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import runpy
import struct
import subprocess
import threading
from urllib.parse import urlencode
import zlib

ROOT = Path(__file__).resolve().parents[2]
OFFLINE = runpy.run_path(str(ROOT / "scripts/test_opencode_offline.py"))
STOCK = runpy.run_path(str(ROOT / "packages/opencode-artifacts-plugin/test_stock_opencode_2_6_7.py"))
ARTIFACTS = "/api/experimental/artifacts"
TESTS = {"chat-return": "testComingBackShowsTheSameLine",
         "question-choice": "testOnePreviewDoesNotReplaceTheChoices"}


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

    def turns(self, sid, prompts):
        path = f"/api/session/{sid}"
        for count, prompt in enumerate(prompts, 1):
            self.prompt(sid, prompt)

            def completed():
                if self.request("GET", path)["data"].get("outcome") != "succeeded":
                    return False
                messages = self.request("GET", f"{path}/message?limit=200")["data"]
                return sum(row["type"] == "assistant" and bool(row.get("finish")) for row in messages) >= count

            OFFLINE["wait_for"](completed, f"stock fixture reply {count}", seconds=30, interval=0.12)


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


def picture(rgb):
    def chunk(kind, body):
        return (struct.pack(">I", len(body)) + kind + body
                + struct.pack(">I", zlib.crc32(kind + body)))

    width, height = 240, 80
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress((b"\0" + bytes(rgb) * width) * height)) + chunk(b"IEND", b""))


def seed_chat(fixture):
    other = fixture.session("Garden list", order=1, icon="leaf", color="green")
    log = fixture.session("Harbor log", order=2, icon="number", color="blue")
    long = fixture.session("Winter log", order=3, icon="number", color="gray")
    artifact = fixture.artifact(other, "Harbor map", "The inner pier has two boats.")
    for name, color in (("north-pier.png", (64, 128, 176)), ("south-pier.png", (218, 161, 102))):
        (fixture.project / name).write_bytes(picture(color))

    def reply(body):
        words = str(body["messages"][-1].get("content", ""))
        match = re.search(r"(?:harbor|winter) log (\d+)", words)
        if match:
            number, count = int(match[1]), 9
        elif "whole week" in words:
            number, count = 90, 26
        else:
            return "The garden list is ready."

        paragraphs = [f"Marker {number:02d}-{index:02d}. The crew checked the tide and copied the readings into the log. "
                      "The next entry records a different part of the day." for index in range(1, count + 1)]
        if number == 16:
            paragraphs[1:1] = ["![North pier](north-pier.png)\n![South pier](south-pier.png)",
                               f"[Harbor map]({ARTIFACTS}/{artifact}/view/)"]
        return "\n\n".join(paragraphs)

    fixture.model.answer = reply
    fixture.turns(other, ["Is the garden list ready?"])
    fixture.turns(log, (f"Please read harbor log {i}." for i in range(1, 19)))
    fixture.turns(long, (f"Please read winter log {i}." for i in range(30, 79)))
    return {"OC_TEST_CHAT_RETURN_LOG": log, "OC_TEST_CHAT_RETURN_OTHER": other, "OC_TEST_CHAT_RETURN_LONG": long}


def test_manifest(source, flow, environment):
    payload = plistlib.loads(source.read_bytes())
    if "TestConfigurations" in payload:
        targets = [target for config in payload["TestConfigurations"] for target in config["TestTargets"]]
    else:
        targets = [target for key, target in payload.items() if key != "__xctestrun_metadata__"]
    if len(targets) != 1 or not targets[0].get("IsUITestBundle"):
        raise RuntimeError("Expected only the Unbound UI test target.")
    targets[0].setdefault("EnvironmentVariables", {}).update(environment)
    # __TESTROOT__ must still resolve beside the build products.
    target = source.with_name(f"{flow}.xctestrun")
    fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as handle:
        plistlib.dump(payload, handle)
    return target


@contextmanager
def duo_controls(workspace, device, display_info):
    screens = workspace / "inner-screens"
    screens.mkdir()
    token = secrets.token_urlsafe(24)
    display = None
    if display_info:
        displays = json.loads(display_info.read_text())["result"]["displays"]
        display = next((d.get("uniqueId") for d in displays if d["name"] == "LCD-1"), None)

    class Capture(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            action = self.path.removeprefix(f"/{token}/") if self.path.startswith(f"/{token}/") else ""
            if re.fullmatch(r"[1-9][0-9]?", action):
                image = screens / f"{action}.png"
                command = ["xcrun", "simctl", "io", device, "screenshot", "--display=primary-1", str(image)]
            elif display and action == "background":
                command = ["xcrun", "devicectl", "device", "process", "launch", "--device", device,
                           "--display", str(display), "com.apple.Preferences"]
            elif display and action in ("rotate-left", "rotate-right"):
                command = ["xcrun", "devicectl", "device", "orientation", "rotate", "--device", device,
                           action.removeprefix("rotate-")]
            else:
                self.send_error(404)
                return
            try:
                subprocess.run(command, check=True, capture_output=True, timeout=12)
            except (OSError, subprocess.SubprocessError):
                self.send_error(500)
                return
            self.send_response(204)
            self.end_headers()

    with HTTPServer(("127.0.0.1", 0), Capture) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}/{token}"
        finally:
            server.shutdown()
            thread.join()


def export_failure_evidence(result, workspace, destination, flow, invite):
    # Keep the original result and all unselected attachments on the runner.
    raw = workspace / "attachments"
    subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", str(result),
                    "--output-path", str(raw)], check=True, capture_output=True)
    trees = {}
    for test in json.loads((raw / "manifest.json").read_text()):
        for attachment in test["attachments"]:
            match = re.match(r"duo-evidence-(\d+)-tree(?:[_. -]|$)",
                             attachment["suggestedHumanReadableName"])
            if match:
                filename = Path(attachment["exportedFileName"]).name
                trees[match[1]] = raw / filename
    count = 0
    for number, source in trees.items():
        tree = source.read_text().replace(invite, "[invitation]")
        tree = re.sub(r'(?i)(?:https?|file)://[^\s"\\]+|/auth/connect/[^\s"\\]+',
                      "[fixture address]", tree)
        tree = re.sub(r'/(?:Users|Volumes|private|tmp|var)/[^\s"\\]+', "[local path]", tree)
        tree = re.sub(r'(?i)\b[\w.-]+\.local\b', "[simulator host]", tree)
        folder = destination / f"{flow}-{number}"
        folder.mkdir(parents=True, exist_ok=False)
        (folder / "accessibility.txt").write_text(tree)
        image = workspace / "inner-screens" / f"{number}.png"
        if image.is_file() and (screen := image.read_bytes()).startswith(b"\x89PNG\r\n\x1a\n"):
            (folder / "screen.png").write_bytes(screen)
            count += 1
        else:
            print(f"::warning::Missing inner display screenshot for {flow} failure {number}.")
    print(f"Exported {len(trees)} accessibility tree(s) and {count} inner display screenshot(s) for {flow}.")


def run_test(manifest, device, workspace, flow, environment, invite, evidence):
    test = TESTS[flow]
    manifest = test_manifest(manifest, flow, environment)
    result = workspace / "ui.xcresult"
    command = ["xcrun", "xcodebuild", "test-without-building", "-xctestrun", str(manifest),
               "-destination", f"platform=iOS Simulator,id={device}", "-parallel-testing-enabled", "NO",
               f"-only-testing:UnboundUITests/DirectOpenCodeTests/{test}", "-resultBundlePath", str(result)]
    log = workspace / "ui.log"
    timed_out = False
    with log.open("w", encoding="utf-8") as output:
        child = subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            status = child.wait(timeout=1200 if flow == "chat-return" else 950)
        except subprocess.TimeoutExpired:
            status = 124
            timed_out = True
        finally:
            OFFLINE["stop_child"](child)
    # Only diagnostics useful for these tests, never the raw XCTest log or fixture outputs.
    for line in log.read_text(errors="replace").splitlines():
        if any(marker in line for marker in ("Unfolded Duo window:", "RETURN ", "Duo fixture ", "XCTAssert", "error:", "Test Case ",
                                             "** TEST ", "Could not scroll", "Couldn’t tap")):
            print(line.replace(invite, "[fixture invitation]"))
    if status:
        if evidence and result.exists():
            try:
                export_failure_evidence(result, workspace, evidence, flow, invite)
            except (OSError, ValueError, KeyError, subprocess.CalledProcessError):
                print(f"::warning::Could not export {flow} evidence; the test result still failed.")
        raise RuntimeError(f"{test} timed out." if timed_out else f"{test} exited {status}.")
    summary = json.loads(subprocess.check_output(
        ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result)]))
    if [summary.get(key) for key in ("passedTests", "failedTests", "skippedTests")] != [1, 0, 0]:
        raise RuntimeError(f"{test} did not pass without skips.")
    print(f"{test} passed on the unfolded Duo (1 passed, 0 failed, 0 skipped).")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("flow", choices=TESTS)
    parser.add_argument("binary", type=Path)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("device")
    parser.add_argument("workspace", type=Path)
    parser.add_argument("--evidence", type=Path)
    parser.add_argument("--display-info", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    binary = STOCK["checked_binary"](args.binary)
    with stock_fixture(binary, args.workspace.resolve()) as fixture:
        fixture.session("Everything", primary=True, order=0)
        if args.flow == "question-choice":
            environment, receipt = seed_question(fixture)
            pair_key = "OC_TEST_DECISION_PAIR"
        else:
            environment = seed_chat(fixture)
            receipt = None
            pair_key = "OC_TEST_CHAT_RETURN_PAIR"
        print(f"Seeded stock OpenCode for {args.flow}.", flush=True)
        invite = fixture.request("POST", "/api/pair")["code"]
        environment[pair_key] = f"http://127.0.0.1:{fixture.port}/auth/connect/{invite}"
        environment["OC_TEST_DUO_UNFOLDED"] = "1"
        capture = duo_controls(args.workspace, args.device, args.display_info) if args.evidence else nullcontext()
        with capture as capture_url:
            if capture_url:
                environment["OC_TEST_DUO_CAPTURE_URL"] = capture_url
            run_test(args.manifest, args.device, args.workspace, args.flow, environment, invite, args.evidence)
        if receipt:
            state = fixture.request("GET", receipt)["data"]["state"]
            if state.get("status") != "answered" or state.get("answer") != {
                "q0": "A custom first answer", "q1": "Change it"
            }:
                raise RuntimeError("OpenCode did not record both question answers.")
            print("OpenCode recorded the custom answer and the selected choice.")


if __name__ == "__main__":
    main()
