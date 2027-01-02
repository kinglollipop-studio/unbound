#!/usr/bin/env python3
"""Run swipe-back checks against an isolated stock OpenCode server."""

import argparse
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import plistlib
import runpy
import secrets
import signal
import subprocess
import threading
import time
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OFFLINE = runpy.run_path(str(ROOT / "scripts/test_opencode_offline.py"))
FLOW = runpy.run_path(str(ROOT / ".github/scripts/run_simulator_flow.py"))
STOCK = FLOW["STOCK"]
TASK_TEST = "testTaskPageAndChangesSwipeBack"
CHAT_TEST = "testChatSwipesReplyOpenTasksAndRespectHorizontalScrolling"


def seed_swipe_back(fixture):
    project = fixture.session("Everything", primary=True, order=0)
    task_id = "ses_" + uuid.uuid4().hex
    fixture.request("POST", "/api/session", {
        "id": task_id,
        "parentID": project,
        "title": "Check the launch",
        "location": {"directory": str(fixture.project)},
        "model": {"providerID": "omlx", "id": "first"},
    })
    table = (
        "The launch checklist is ready.\n\n"
        "| Review | Owner | Status | Notes | Next |\n"
        "| --- | --- | --- | --- | --- |\n"
        "| Needs approval | Platform | Waiting | Ready after validation | Friday |\n"
        "| Ship notes | Docs | Draft | Keep names | Monday |\n"
    )
    fixture.model.answer = lambda _body: table
    fixture.prompt(project, "Could you share the launch checklist?")
    STOCK["wait_idle"](fixture.port, fixture.auth, project, OFFLINE, min_messages=2)
    return {
        "OC_TEST_SWIPE_BACK_TASK": task_id,
        "OC_TEST_SWIPE_BACK_TASK_TITLE": "Check the launch",
        "OC_TEST_CHAT_SWIPES_DEVICE": "phone",
    }


class Recorder:
    """Records one display of the simulator only while the test asks for it."""

    def __init__(self, device, path, display):
        self.device, self.path, self.display = device, Path(path), display
        self.process = None
        self.log = None

    def start(self):
        if self.process is not None and self.process.poll() is None:
            return
        self.stop()
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.path.unlink(missing_ok=True)
        log_path = self.path.with_name(self.path.name + ".log")
        log_path.unlink(missing_ok=True)
        command = ["xcrun", "simctl", "io", self.device, "recordVideo", "--codec=h264",
                   f"--display={self.display}", "--mask=ignored", "--force", str(self.path)]
        self.log = log_path.open("w", encoding="utf-8")
        try:
            self.process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=self.log,
                                            stderr=subprocess.STDOUT, start_new_session=True)
        except OSError:
            self.log.close()
            self.log = None
            raise
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            text = log_path.read_text(errors="replace")
            if self.process.poll() is not None:
                raise RuntimeError(f"simctl recordVideo exited: {text.strip()[-300:]}")
            if "Recording started" in text:
                return
            time.sleep(0.1)

    def stop(self):
        process, log = self.process, self.log
        self.process, self.log = None, None
        if process is None:
            return
        try:
            if process.poll() is None:
                try:
                    os.killpg(os.getpgid(process.pid), signal.SIGINT)
                except ProcessLookupError:
                    pass
                try:
                    process.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(os.getpgid(process.pid), signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    process.wait(timeout=5)
        finally:
            if log is not None:
                log.close()
        if not self.path.exists() or self.path.stat().st_size == 0:
            raise RuntimeError("simctl recordVideo wrote no movie.")


@contextmanager
def recorder_control(recorder):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, _format, *_args):
            pass

        def do_POST(self):
            if self.path not in ("/record-start", "/record-stop"):
                self.send_error(404)
                return
            try:
                if self.path == "/record-start":
                    recorder.start()
                else:
                    recorder.stop()
            except Exception as error:
                self.send_error(500, " ".join(str(error).split())[:200])
                return
            self.send_response(200)
            self.end_headers()

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}"
        finally:
            server.shutdown()
            thread.join()
            recorder.stop()


def test_manifest(source, environment, test):
    payload = plistlib.loads(source.read_bytes())
    if "TestConfigurations" in payload:
        targets = [target for config in payload["TestConfigurations"] for target in config["TestTargets"]]
    else:
        targets = [target for key, target in payload.items() if key != "__xctestrun_metadata__"]
    if len(targets) != 1 or not targets[0].get("IsUITestBundle"):
        raise RuntimeError("Expected only the Unbound UI test target.")
    targets[0].setdefault("EnvironmentVariables", {}).update(environment)
    target = source.with_name(test + ".xctestrun")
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
        return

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

    walk(json.loads(manifest.read_text()))


def run_test(manifest, device, workspace, environment, invite, test):
    manifest = test_manifest(manifest, environment, test)
    result = workspace / "ui.xcresult"
    command = ["xcrun", "xcodebuild", "test-without-building", "-xctestrun", str(manifest),
               "-destination", f"platform=iOS Simulator,id={device}", "-parallel-testing-enabled", "NO",
               f"-only-testing:UnboundUITests/DirectOpenCodeTests/{test}", "-resultBundlePath", str(result)]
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
        if any(marker in line for marker in ("SWIPE-BACK", "CHAT-SWIPES", "XCTAssert", "error:", "Test Case ",
                                             "** TEST ", "Could not scroll", "Couldn’t tap", "Missing visible")):
            for secret in (invite,):
                if secret:
                    line = line.replace(secret, "[fixture invitation]")
            print(line)
    if result.exists():
        export_pictures(result, workspace)
    if status:
        raise RuntimeError(f"{test} timed out." if timed_out else f"{test} exited {status}.")
    summary = json.loads(subprocess.check_output(
        ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result)]))
    if [summary.get(key) for key in ("passedTests", "failedTests", "skippedTests")] != [1, 0, 0]:
        raise RuntimeError(f"{test} did not pass without skips.")
    print(f"{test} passed (1 passed, 0 failed, 0 skipped).")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("device")
    parser.add_argument("workspace", type=Path)
    parser.add_argument("--test", choices=("task", "chat"), default="task")
    parser.add_argument("--record", type=Path, help="Record this movie while the test asks for it")
    parser.add_argument("--display", choices=("primary", "primary-1"), default="primary")
    parser.add_argument("--layout", choices=("standard", "unfolded"), default="standard")
    args = parser.parse_args()
    os.umask(0o077)
    workspace = args.workspace.resolve()
    workspace.mkdir(parents=True, exist_ok=True)
    binary = STOCK["checked_binary"](args.binary)
    with FLOW["stock_fixture"](binary, workspace) as fixture:
        environment = seed_swipe_back(fixture)
        invite = fixture.request("POST", "/api/pair")["code"]
        environment["OC_TEST_SWIPE_BACK_PAIR"] = f"http://127.0.0.1:{fixture.port}/auth/connect/{invite}"
        environment["OC_TEST_CHAT_SWIPES_PAIR"] = environment["OC_TEST_SWIPE_BACK_PAIR"]
        if args.layout == "unfolded":
            environment["OC_TEST_DUO_UNFOLDED"] = "1"
        if args.record is None:
            run_test(args.manifest, args.device, workspace, environment, invite,
                     TASK_TEST if args.test == "task" else CHAT_TEST)
            return
        recorder = Recorder(args.device, args.record.resolve(), args.display)
        with recorder_control(recorder) as control:
            environment["OC_TEST_SWIPE_RECORD"] = control
            run_test(args.manifest, args.device, workspace, environment, invite, TASK_TEST)


if __name__ == "__main__":
    main()
