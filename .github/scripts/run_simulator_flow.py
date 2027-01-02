#!/usr/bin/env python3
"""Exercise Duo app flows against an isolated stock OpenCode server."""

import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from contextlib import contextmanager
import json
import os
from pathlib import Path
import plistlib
import runpy
import signal
import subprocess
import sys
import threading
import time
from urllib.parse import urlencode

ROOT = Path(__file__).resolve().parents[2]
OFFLINE = runpy.run_path(str(ROOT / "scripts/test_opencode_offline.py"))
STOCK = runpy.run_path(str(ROOT / "packages/opencode-artifacts-plugin/test_stock_opencode_2_6_7.py"))
CHROME_FIXTURE = runpy.run_path(str(ROOT / ".github/scripts/chrome_takeover_fixture.py"))
ARTIFACTS = "/api/experimental/artifacts"
QUESTION_TEST = "testOnePreviewDoesNotReplaceTheChoices"
FOLD_TEST = "testOpenArtifactKeepsItsDraftAndPageThroughBothHingeMoves"
COMPACT_TEST = "testFoldedArtifactOpensFromCardAndSwipesBack"
CHROME_TEST = "testChromeTakeoverHoldsAcrossDuoLayouts"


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


def seed_fold(fixture, dark=False):
    project = fixture.session("Artifact fold fixture", project=True, order=1)
    style = "<style>:root { color-scheme: dark; background: #171819; color: #f5f5f5 }</style>" if dark else ""
    motion = """
        <p id="motion" role="status"></p>
        <script>
        const preference = matchMedia("(prefers-reduced-motion: reduce)");
        function showMotionPreference() {
            document.getElementById("motion").textContent = preference.matches
              ? "Reduce Motion on" : "Reduce Motion off";
        }
        preference.addEventListener("change", showMotionPreference);
        showMotionPreference();
        </script>
    """ if dark else ""
    artifact = fixture.artifact(project, "Page with saved edits", style + motion + """
        <h1>A page with saved edits</h1>
        <button id="save">Save a page edit</button>
        <p>A paragraph for a comment.</p>
        <p id="ready" role="status"></p>
        <p id="saved" role="status"></p>
        <p id="live" role="status"></p>
        <script>
        const bridge = window.webkit?.messageHandlers?.unboundAnswers;
        const load = () => bridge.postMessage({stateAction: "load"});
        const saved = document.getElementById("saved");
        const live = document.getElementById("live");
        if (bridge) load().then(json => {
          document.getElementById("ready").textContent = "Page storage ready";
          if (JSON.parse(json)?.edit === "draft page edit") {
            saved.textContent = "Saved page edit restored";
          }
        });
        document.getElementById("save").onclick = async () => {
          await bridge.postMessage({stateAction: "save", json: JSON.stringify({edit: "draft page edit"})});
          if (JSON.parse(await load())?.edit === "draft page edit") {
            saved.textContent = "Saved edit verified";
            live.textContent = "Original page still running";
          }
        };
        </script>
    """)
    return {"OC_TEST_FOLD_PROJECT": project, "OC_TEST_FOLD_ARTIFACT": artifact}


def seed_chrome(fixture):
    project = fixture.session("Chrome fold fixture", project=True, order=1)
    return {"OC_TEST_CHROME_PROJECT": project}


class SimulatorRecorder:
    """Records the Duo outer display and finalizes the movie with SIGINT."""

    def __init__(self, device, path):
        self.device = device
        self.path = Path(path)
        self.log_path = self.path.with_name(self.path.name + ".log")
        self.process = None
        self.log = None

    def start(self):
        if self.process is not None and self.process.poll() is None:
            return
        self.stop()
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.path.unlink(missing_ok=True)
        self.log_path.unlink(missing_ok=True)
        # The folded Duo's outer display is primary (LCD); the default capture
        # is the dark inner panel (LCD-1).
        command = ["xcrun", "simctl", "io", self.device, "recordVideo",
                   "--codec=h264", "--display=primary", "--mask=ignored", "--force", str(self.path)]
        log = self.log_path.open("w", encoding="utf-8")
        try:
            self.process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                                            start_new_session=True)
        except OSError:
            log.close()
            raise
        self.log = log
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            text = self.log_path.read_text(errors="replace")
            status = self.process.poll()
            if status is not None:
                self.log.close()
                self.log = None
                self.process = None
                if status != 0 or not self.path.exists() or self.path.stat().st_size == 0:
                    raise RuntimeError(f"simctl recordVideo exited {status}: {text.strip()[-300:]}")
                return
            if "Recording started" in text:
                return
            time.sleep(0.1)
        # The outer display can stay dark until the Duo folds; let recording run.

    def stop(self):
        process, log = self.process, self.log
        self.process = None
        self.log = None
        if process is None:
            return
        forced = False
        try:
            if process.poll() is None:
                try:
                    os.killpg(os.getpgid(process.pid), signal.SIGINT)
                except ProcessLookupError:
                    pass
                try:
                    process.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    forced = True
                    try:
                        os.killpg(os.getpgid(process.pid), signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    process.wait(timeout=5)
        finally:
            if log is not None:
                log.close()
        text = self.log_path.read_text(errors="replace") if self.log_path.exists() else ""
        status = process.returncode
        if forced or status not in (0, -signal.SIGINT, 128 + signal.SIGINT):
            raise RuntimeError(f"simctl recordVideo exited {status}: {text.strip()[-300:]}")
        if not self.path.exists() or self.path.stat().st_size == 0:
            raise RuntimeError(f"simctl recordVideo wrote no movie: {text.strip()[-300:]}")
        print(f"Recorded {self.path} ({self.path.stat().st_size} bytes).", flush=True)


@contextmanager
def hinge_control(helper, device, fixture, issued, record_path=None, pair_base=None, chrome=None):
    recorder = SimulatorRecorder(device, record_path) if record_path is not None else None
    lock = threading.Lock()

    class HingeHandler(BaseHTTPRequestHandler):
        def log_message(self, _format, *_args):
            pass

        def failure(self, error):
            print(f"Hinge control {self.path}: {error}", file=sys.stderr, flush=True)
            self.send_error(500, " ".join(str(error).split())[:200])

        def do_POST(self):
            if self.path != "/pair":
                self.send_error(404)
                return
            try:
                invite = fixture.request("POST", "/api/pair")["code"]
                issued.append(invite)
                base = pair_base or f"http://127.0.0.1:{fixture.port}"
                url = f"{base}/auth/connect/{invite}".encode()
            except Exception:
                self.send_error(500)
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(url)))
            self.end_headers()
            self.wfile.write(url)

        def do_GET(self):
            if self.path == "/chrome-state":
                if chrome is None:
                    self.send_error(404)
                    return
                data = json.dumps(chrome.snapshot()).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                return
            if self.path in ("/record-start", "/record-stop"):
                with lock:
                    if recorder is not None:
                        try:
                            if self.path == "/record-start":
                                recorder.start()
                            else:
                                recorder.stop()
                        except Exception as error:
                            self.failure(error)
                            return
                self.send_response(200)
                self.end_headers()
                return
            angles = {"/fold": ("0", "180"), "/unfold": ("180", "0")}.get(self.path)
            if angles is None:
                self.send_error(404)
                return
            try:
                subprocess.run(["xcrun", "simctl", "spawn", device, str(helper), *angles, "0.6"],
                               check=True, timeout=15)
            except (subprocess.SubprocessError, OSError):
                self.send_error(500)
                return
            self.send_response(200)
            self.end_headers()

    with ThreadingHTTPServer(("127.0.0.1", 0), HingeHandler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}"
        finally:
            server.shutdown()
            thread.join()
            with lock:
                if recorder is not None:
                    try:
                        recorder.stop()
                    except Exception as error:
                        print(f"Recording cleanup failed: {error}", file=sys.stderr, flush=True)


def test_manifest(source, environment, test):
    payload = plistlib.loads(source.read_bytes())
    if "TestConfigurations" in payload:
        targets = [target for config in payload["TestConfigurations"] for target in config["TestTargets"]]
    else:
        targets = [target for key, target in payload.items() if key != "__xctestrun_metadata__"]
    if len(targets) != 1 or not targets[0].get("IsUITestBundle"):
        raise RuntimeError("Expected only the Unbound UI test target.")
    targets[0].setdefault("EnvironmentVariables", {}).update(environment)
    # __TESTROOT__ must still resolve beside the build products.
    target = source.with_name(test + ".xctestrun")
    fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as handle:
        plistlib.dump(payload, handle)
    return target


def run_test(manifest, device, workspace, environment, invite, test, *, issued=()):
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
    # Only diagnostics useful for these tests, never the raw XCTest log or fixture outputs.
    for line in log.read_text(errors="replace").splitlines():
        if any(marker in line for marker in ("Folded Duo window:", "Unfolded Duo window:", "Duo fixture", "Duo pairing:", "Duo comment:",
                                             "Chrome fixture", "Chrome pairing", "XCTAssert", "error:", "Test Case ",
                                             "** TEST ", "Could not scroll", "Couldn’t tap")):
            for secret in (invite, *issued):
                if secret:
                    line = line.replace(secret, "[fixture invitation]")
            print(line)
    if status:
        raise RuntimeError(f"{test} timed out." if timed_out else f"{test} exited {status}.")
    summary = json.loads(subprocess.check_output(
        ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result)]))
    if [summary.get(key) for key in ("passedTests", "failedTests", "skippedTests")] != [1, 0, 0]:
        raise RuntimeError(f"{test} did not pass without skips.")
    place = ("the folded Duo" if test == COMPACT_TEST else "both Duo displays" if test == FOLD_TEST
             else "both Duo displays, rotation and Chrome release" if test == CHROME_TEST else "the unfolded Duo")
    print(f"{test} passed on {place} (1 passed, 0 failed, 0 skipped).")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("device")
    parser.add_argument("workspace", type=Path)
    parser.add_argument("--hinge", type=Path, help="Exercise artifact continuity using this compiled hinge helper")
    parser.add_argument("--test", choices=(FOLD_TEST, COMPACT_TEST, CHROME_TEST), default=FOLD_TEST,
                        help="Hinge fixture UI test to run")
    parser.add_argument("--record", type=Path,
                        help="Record the Duo outer display to this movie when the test calls /record-start and /record-stop")
    parser.add_argument("--reduce-motion", action="store_true",
                        help="The simulator's system Reduce Motion is already on; assert the artifact CSS status and swipe/Close without changing Settings")
    args = parser.parse_args()
    if not args.hinge and (args.record is not None or args.test != FOLD_TEST or args.reduce_motion):
        parser.error("--test, --record and --reduce-motion require --hinge")
    os.umask(0o077)
    binary = STOCK["checked_binary"](args.binary)
    with stock_fixture(binary, args.workspace.resolve()) as fixture:
        fixture.session("Everything", primary=True, order=0)
        if args.hinge:
            issued = []
            # Preparing an XCTest runner can take longer than a pairing code lasts.
            if args.test == CHROME_TEST:
                environment = seed_chrome(fixture)
                environment["OC_TEST_DUO_UNFOLDED"] = "1"
                with CHROME_FIXTURE["chrome_tls_fixture"](
                        fixture.port, args.device, args.workspace.resolve() / "chrome-fixture") as chrome:
                    with hinge_control(args.hinge.resolve(strict=True), args.device, fixture, issued,
                                       None, pair_base=chrome.pair_base, chrome=chrome.state) as control:
                        environment["OC_TEST_CHROME_HINGE"] = control
                        run_test(args.manifest, args.device, args.workspace, environment, None,
                                 args.test, issued=issued)
                return
            environment = seed_fold(fixture, dark=args.test == COMPACT_TEST)
            environment["OC_TEST_DUO_UNFOLDED"] = "1"
            if args.reduce_motion:
                environment["OC_TEST_REDUCE_MOTION"] = "1"
            with hinge_control(args.hinge.resolve(strict=True), args.device, fixture, issued,
                               args.record.resolve() if args.record is not None else None) as control:
                environment["OC_TEST_ARTIFACT_HINGE"] = control
                run_test(args.manifest, args.device, args.workspace, environment, None, args.test, issued=issued)
            return
        environment, receipt = seed_question(fixture)
        print("Seeded stock OpenCode for question choice.", flush=True)
        invite = fixture.request("POST", "/api/pair")["code"]
        environment["OC_TEST_DECISION_PAIR"] = f"http://127.0.0.1:{fixture.port}/auth/connect/{invite}"
        environment["OC_TEST_DUO_UNFOLDED"] = "1"
        run_test(args.manifest, args.device, args.workspace, environment, invite, QUESTION_TEST)
        state = fixture.request("GET", receipt)["data"]["state"]
        if state.get("status") != "answered" or state.get("answer") != {
            "q0": "A custom first answer", "q1": "Change it"
        }:
            raise RuntimeError("OpenCode did not record both question answers.")
        print("OpenCode recorded the custom answer and the selected choice.")


if __name__ == "__main__":
    main()
