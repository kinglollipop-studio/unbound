#!/usr/bin/env python3
"""Run the approved server-update proof on a real simulator against a local stock OpenCode.

The app uses the same production path as on a real server: it pairs with a stock
OpenCode through a loopback invitation and calls the unbound.server-update RPC.
A fixture plugin stands in for the managed-server plugin, and this script plays
the root updater: it watches request/cancel markers, changes the status file and
really stops and starts the stock OpenCode process. No app debug hook is needed
for update status. A debug-only release feed/key seam is optional and described
in the accompanying plan.

Usage:
  run_server_update_flow.py BINARY MANIFEST DEVICE WORKSPACE \
    --kind phone|tablet --test testServerUpdateFlow --keep
"""

import argparse
import base64
import hashlib
import http.client
import http.server
import json
import os
import plistlib
import re
import runpy
import secrets
import shutil
import socket
import subprocess
import threading
import time
from pathlib import Path
from urllib.parse import urlencode

ROOT = Path(__file__).resolve().parents[2]
OFFLINE = runpy.run_path(str(ROOT / "scripts/test_opencode_offline.py"))
STOCK = runpy.run_path(str(ROOT / "packages/opencode-artifacts-plugin/test_stock_opencode_2_6_7.py"))
HOST = "127.0.0.1"
PLUGIN_ID = "unbound.server-update"
TEST_TARGET = "UnboundUITests/DirectServerUpdateTests"

# One invented release. Each run generates a fresh temporary fixture key with
# OpenSSL 3; it is a test key, never a production trust key.
FIXTURE_NOTES = ["Large chats open faster.", "Add-ons reconnect after a restart."]
FIXTURE_VERSION = "2.6.8"
FIXTURE_PREVIOUS = "2.6.7"
FIXTURE_SEQUENCE = 5
FIXTURE_ADDONS = {"coordinator": "0.1.3"}

# ---------------------------------------------------------------------------
# OpenSSL 3 signs the fixture release feed with a fresh per-run key. No
# production key is read. Use the installed OpenSSL 3 executable.
# ---------------------------------------------------------------------------
def find_openssl(override=None):
    candidates = [override] if override else []
    candidates += [os.environ.get("OPENSSL"), "/opt/homebrew/opt/openssl@3/bin/openssl",
                   "/usr/local/opt/openssl@3/bin/openssl", shutil.which("openssl"), "/usr/bin/openssl"]
    for candidate in candidates:
        if not candidate or not Path(candidate).exists():
            continue
        result = subprocess.run([candidate, "version"], capture_output=True, text=True, timeout=10)
        if result.returncode == 0 and result.stdout.startswith("OpenSSL 3."):
            return candidate
    raise RuntimeError("OpenSSL 3 is required to sign the fixture server release.")


def make_fixture_key(openssl, fixture_dir):
    private = fixture_dir / "fixture-key.pem"
    public = fixture_dir / "fixture-pub.pem"
    subprocess.run([openssl, "genpkey", "-algorithm", "ED25519", "-out", str(private)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20)
    os.chmod(private, 0o600)
    subprocess.run([openssl, "pkey", "-in", str(private), "-pubout", "-out", str(public)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20)
    return private, public.read_text()


def sign_fixture_release(openssl, private, message, fixture_dir):
    source = fixture_dir / "server-release.json"
    signature = fixture_dir / "server-release.sig"
    source.write_bytes(message)
    subprocess.run([openssl, "pkeyutl", "-sign", "-inkey", str(private), "-rawin",
                    "-in", str(source), "-out", str(signature)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20)
    return signature.read_bytes()


# ---------------------------------------------------------------------------
# Fixture OpenCode plugin. Its RPC is the production unbound.server-update
# contract; only markers and JSON files are local to the fixture.
# ---------------------------------------------------------------------------
PLUGIN_SOURCE = r'''
import { readFile, appendFile } from "node:fs/promises";

const DIR = process.env.UNBOUND_UPDATE_FIXTURE_DIR;
const EMPTY = { type: "object", properties: {}, required: [], additionalProperties: false };
const REQUESTED = { type: "object", required: ["requested"], additionalProperties: false,
  properties: { requested: { type: "boolean" } } };
const PHASES = ["idle", "checking", "waiting", "staging", "restarting", "installed", "rolled_back", "failed"];

export const rpc = {
  id: "unbound.server-update",
  methods: {
    getStatus: { input: EMPTY, output: { type: "object", required: ["managed"], additionalProperties: false,
      properties: {
        managed: { type: "boolean" }, phase: { type: "string", enum: PHASES },
        canUpdate: { type: "boolean" }, keyGeneration: { type: "integer" },
        opencode: { type: "string" }, addons: { type: "object", additionalProperties: { type: "string" } },
        sequence: { type: "integer" }, message: { type: "string" },
        interrupted: { type: "array", items: { type: "string" } },
        active: { type: "object", additionalProperties: { type: "integer", minimum: 0 } },
      } } },
    requestUpdate: { input: EMPTY, output: REQUESTED },
    holdCall: { input: { type: "object", required: ["id", "active"], additionalProperties: false,
      properties: { id: { type: "string", minLength: 36, maxLength: 36 }, active: { type: "boolean" } } }, output: REQUESTED },
    cancelUpdate: { input: EMPTY, output: REQUESTED },
  },
  events: {},
};

const readStatus = async () => JSON.parse(await readFile(DIR + "/status.json", "utf8"));
const mark = async (method, extra = "") => appendFile(DIR + "/calls.log", JSON.stringify({ method, extra, at: Date.now() }) + "\n");

export default {
  id: "unbound.server-update",
  async setup(ctx) {
    await ctx.rpc.register(rpc, {
      async getStatus() {
        return { managed: true, ...(await readStatus()) };
      },
      async requestUpdate() {
        const status = await readStatus();
        await mark("requestUpdate", status.phase);
        if (status.canUpdate !== true) return { requested: false };
        await appendFile(DIR + "/request.marker", String(Date.now()));
        return { requested: true };
      },
      async holdCall(input) {
        await mark("holdCall", String(input.active));
        return { requested: true };
      },
      async cancelUpdate() {
        const status = await readStatus();
        await mark("cancelUpdate", status.phase);
        if (status.canUpdate !== true || !["idle", "checking", "waiting", "staging"].includes(status.phase)) {
          return { requested: false };
        }
        await appendFile(DIR + "/cancel.marker", String(Date.now()));
        return { requested: true };
      },
    });
  },
};
'''


def checked_binary(path):
    """Use the stock OpenCode binary staged by the workflow's pinned fetch step."""
    binary = Path(path).resolve()
    if not binary.is_file():
        raise RuntimeError(f"Stock OpenCode binary not found: {binary}")
    result = subprocess.run([str(binary), "--version"], capture_output=True, text=True, timeout=20)
    if result.returncode != 0 or not re.search(r"v?\d+\.\d+\.\d+", result.stdout + result.stderr):
        raise RuntimeError(f"Unexpected stock OpenCode version output: {result.stdout!r} {result.stderr!r}")
    return binary


def free_port():
    with socket.socket() as sock:
        sock.bind((HOST, 0))
        return sock.getsockname()[1]


class StockServer:
    """One real stock OpenCode process in the fixture workspace; restartable on the same port."""

    def __init__(self, binary, workspace, project, plugin_dir, fixture_dir, model, offline):
        self.binary = binary
        self.workspace = workspace
        self.project = project
        self.plugin_dir = plugin_dir
        self.fixture_dir = fixture_dir
        self.model = model
        self.offline = offline
        self.port = free_port()
        self.password = secrets.token_urlsafe(32)
        self.auth = "Basic " + base64.b64encode(("opencode:" + self.password).encode()).decode()
        self.proc = None

    def start(self):
        home = self.workspace / "home"
        env = {
            "HOME": str(home), "USER": "fixture", "LOGNAME": "fixture", "LANG": "en_US.UTF-8",
            "PATH": "/usr/bin:/bin", "TMPDIR": str(self.workspace / "tmp"),
            "XDG_CONFIG_HOME": str(home / ".config"), "XDG_DATA_HOME": str(home / ".xdg-data"),
            "XDG_CACHE_HOME": str(home / ".xdg-cache"), "XDG_STATE_HOME": str(home / ".xdg-state"),
            "SHELL": "/bin/sh", "ENV": "/dev/null", "OPENCODE_PASSWORD": self.password,
            "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1",
            "OPENCODE_DISABLE_DEFAULT_PLUGINS": "1", "OPENCODE_DISABLE_CLAUDE_CODE": "1",
            "UNBOUND_UPDATE_FIXTURE_DIR": str(self.fixture_dir),
        }
        log = (self.workspace / "server.log").open("ab")
        self.proc = subprocess.Popen(
            [str(self.binary), "serve", "--hostname", HOST, "--port", str(self.port)],
            cwd=self.project, env=env, stdout=log, stderr=subprocess.STDOUT, start_new_session=True,
        )
        log.close()
        self.offline["wait_for"](self._healthy, "restarted stock OpenCode", seconds=30, interval=0.2)

    def _healthy(self):
        if self.proc is None or self.proc.poll() is not None:
            return False
        try:
            status, _ = STOCK["http_req"](self.port, "GET", "/api/info", auth=self.auth, expect=None, timeout=2)
            return status == 200
        except Exception:
            return False

    def stop(self):
        if self.proc is None:
            return
        proc, self.proc = self.proc, None
        try:
            proc.terminate()
            proc.wait(timeout=5)
        except Exception:
            self.offline["stop_child"](proc)

    def request(self, method, path, body=None, expect=200):
        return STOCK["http_req"](self.port, method, path, body=body, auth=self.auth, expect=expect)[1]


class FixtureUpdater:
    """Plays the root updater. Status and restarts change only through its control API."""

    def __init__(self, server, fixture_dir, workspace, plugin_dir, openssl=None, model=None):
        self.server = server
        self.dir = fixture_dir
        self.workspace = workspace
        self.plugin_dir = plugin_dir
        self.token = secrets.token_urlsafe(24)
        self.lock = threading.Lock()
        self.scenario = "success"
        self.status = self._initial_status()
        self.history = []
        self.control = None
        self._stop = threading.Event()
        self._thread = None
        self.openssl = find_openssl(openssl)
        self.private_key, self.public_pem = make_fixture_key(self.openssl, fixture_dir)
        self.manifest_bytes = json.dumps(self._manifest()).encode()
        self.signature = sign_fixture_release(self.openssl, self.private_key, self.manifest_bytes, fixture_dir)
        self.model = model
        self._busy_gate = None
        self._busy_token = None
        self._busy_sequence = 0
        self._write_status()

    def _initial_status(self):
        return {"phase": "idle", "canUpdate": True, "keyGeneration": 1, "opencode": FIXTURE_PREVIOUS,
                "addons": dict(FIXTURE_ADDONS), "sequence": 4, "interrupted": [],
                "active": {"sessions": 0, "jobs": 0, "terminals": 0}}

    def _release_busy_gate(self):
        gate, self._busy_gate = self._busy_gate, None
        self._busy_token = None
        if gate is not None:
            try:
                gate.__exit__(None, None, None)
            except Exception:
                pass

    def arm_busy(self):
        """Start two real active sessions held in the offline model, so preflight sees 2 tasks."""
        self._release_busy_gate()
        self._busy_sequence += 1
        token = f"busy-hold-{self._busy_sequence}"
        self._busy_token = token
        def idle_now():
            status, body = STOCK["http_req"](self.server.port, "GET", "/api/session/active",
                                             auth=self.server.auth, expect=None, timeout=5)
            return status == 200 and len(body.get("data", {})) == 0
        try:
            OFFLINE["wait_for"](idle_now, "idle sessions before arming", seconds=8, interval=0.1)
        except Exception:
            pass
        self._busy_gate = self.model.hold(token)
        self._busy_gate.__enter__()
        for title in ("Test the checkout", "Check color contrast"):
            session, _ = STOCK["create_session"](self.server.port, self.server.auth, self.server.project, title)
            STOCK["send_prompt"](self.server.port, self.server.auth, session, f"Keep working on {token}.")
        def active_two():
            status, body = STOCK["http_req"](self.server.port, "GET", "/api/session/active",
                                             auth=self.server.auth, expect=None, timeout=5)
            return status == 200 and len(body.get("data", {})) >= 2
        OFFLINE["wait_for"](active_two, "two active fixture sessions", seconds=15, interval=0.15)
        with self.lock:
            self.status["active"] = {"sessions": 2, "jobs": 0, "terminals": 0}
            self._write_status()
            self._record("two tasks armed")
        return self.snapshot()

    def release_busy(self):
        self._release_busy_gate()
        with self.lock:
            if self.status["phase"] in ("idle", "failed", "rolled_back"):
                self.status["active"] = {"sessions": 0, "jobs": 0, "terminals": 0}
                self._write_status()
            self._record("tasks released")
        return self.snapshot()

    def _write_status(self):
        (self.dir / "status.json").write_text(json.dumps(self.status))

    def _record(self, label):
        self.history.append({"label": label, "phase": self.status["phase"], "at": time.time()})

    def _manifest(self):
        digest = hashlib.sha256(b"unbound simulator fixture").hexdigest()
        return {
            "schema": 1, "sequence": FIXTURE_SEQUENCE, "app_version": "0.1.0",
            "security_update": False, "notes": FIXTURE_NOTES,
            "engine": {"version": FIXTURE_VERSION, "x86_64": digest, "aarch64": digest},
            "addons": [], "instructions_sha256": digest, "permissions_sha256": digest,
        }

    def start(self):
        self._thread = threading.Thread(target=self._watch, daemon=True)
        self._thread.start()
        updater = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def _send(self, status, body, kind="application/json"):
                data = body if isinstance(body, bytes) else json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Type", kind)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                if self.path == "/release/server-release.json":
                    return self._send(200, updater.manifest_bytes, "application/json")
                if self.path == "/release/server-release.sig":
                    return self._send(200, updater.signature, "application/octet-stream")
                if self.path == "/release/key.pem":
                    return self._send(200, updater.public_pem.encode(), "application/x-pem-file")
                self._send(404, {"error": "not found"})

            def do_POST(self):
                if self.headers.get("X-Fixture-Token") != updater.token:
                    return self._send(403, {"error": "token"})
                length = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(length) or b"{}")
                action = self.path.removeprefix("/control/")
                try:
                    result = updater.action(action, body)
                except Exception as error:
                    return self._send(409, {"error": str(error)})
                self._send(200, result)

        self.control = http.server.ThreadingHTTPServer((HOST, 0), Handler)
        threading.Thread(target=self.control.serve_forever, daemon=True).start()

    def stop(self):
        self._stop.set()
        if self.control:
            self.control.shutdown()
            self.control.server_close()
        self.server.stop()

    @property
    def control_url(self):
        return f"http://{HOST}:{self.control.server_address[1]}"

    # -- root updater side -------------------------------------------------
    def _watch(self):
        while not self._stop.is_set():
            with self.lock:
                if (self.dir / "request.marker").exists():
                    (self.dir / "request.marker").unlink()
                    if self.status["phase"] in ("idle", "failed", "rolled_back") and self.status["canUpdate"]:
                        busy = any(count > 0 for count in self.status["active"].values())
                        self.status["phase"] = "waiting" if busy else "staging"
                        self._write_status()
                        self._record("requested")
                if (self.dir / "cancel.marker").exists():
                    (self.dir / "cancel.marker").unlink()
                    if self.status["phase"] in ("idle", "checking", "waiting", "staging"):
                        self.status["phase"] = "idle"
                        self._write_status()
                        self._record("cancelled")
            time.sleep(0.1)

    def calls(self):
        path = self.dir / "calls.log"
        if not path.exists():
            return []
        return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]

    def action(self, action, body):
        if action == "arm-busy":
            if self.model is None:
                raise RuntimeError("no offline model for busy sessions")
            return self.arm_busy()
        if action == "release-busy":
            return self.release_busy()
        with self.lock:
            if action == "arm-busy":
                pass
            if action == "release-busy":
                pass
            if action == "reset":
                self._release_busy_gate()
                self.scenario = body.get("scenario", "success")
                self.status = self._initial_status()
                self.status.update({key: body[key] for key in ("active", "opencode", "sequence") if key in body})
                self.status["active"] = dict(self.status["active"])
                self.status.update({"phase": "idle", "canUpdate": True})
                for name in ("calls.log", "request.marker", "cancel.marker"):
                    path = self.dir / name
                    if path.exists():
                        path.unlink()
                self.history = []
                self._write_status()
                self._record("reset " + self.scenario)
                return self.snapshot()
            if action == "log":
                return self.snapshot()
            if action == "finish-tasks":
                if self.status["phase"] != "waiting":
                    raise RuntimeError("not waiting")
                self._release_busy_gate()
                self.status["active"] = {"sessions": 0, "jobs": 0, "terminals": 0}
                self.status["phase"] = "staging"
                self._write_status()
                self._record("tasks finished, installing")
                return self.snapshot()
            if action == "stage":
                if self.status["phase"] != "staging":
                    raise RuntimeError("not staging")
                self.status["phase"] = "restarting"
                self._write_status()
                self._record("restarting")
                return self.snapshot()
            if action == "drop":
                if self.status["phase"] != "restarting":
                    raise RuntimeError("not restarting")
                self.server.stop()
                self._record("server down")
                return self.snapshot()
            if action == "finish-restart":
                if self.status["phase"] != "restarting":
                    raise RuntimeError("not restarting")
                if self.server.proc is None or self.server.proc.poll() is not None:
                    self.server.start()
                    wait_for_plugin(self.server)
                if self.scenario == "rollback":
                    self.status.update({"phase": "rolled_back", "opencode": FIXTURE_PREVIOUS,
                                        "sequence": self.status["sequence"], "canUpdate": True})
                else:
                    self.status.update({"phase": "installed", "opencode": FIXTURE_VERSION,
                                        "sequence": FIXTURE_SEQUENCE, "canUpdate": True})
                self._write_status()
                self._record("server back")
                return self.snapshot()
            raise RuntimeError("unknown action " + action)

    def snapshot(self):
        return {"scenario": self.scenario, "status": self.status, "history": self.history, "calls": self.calls()}


def seed_workspace(workspace, fixture_dir, plugin_dir):
    for folder in (workspace / "home/.config/opencode", workspace / "home/.xdg-data",
                   workspace / "home/.xdg-cache", workspace / "home/.xdg-state",
                   workspace / "project", workspace / "tmp"):
        folder.mkdir(parents=True, exist_ok=True)
    plugin_dir.mkdir(parents=True, exist_ok=True)
    fixture_dir.mkdir(parents=True, exist_ok=True)
    (plugin_dir / "server.js").write_text(PLUGIN_SOURCE)
    (plugin_dir / "package.json").write_text(json.dumps({"type": "module", "main": "server.js"}))


def wait_for_plugin(server):
    query = urlencode({"location[directory]": str(server.project)})
    for _ in range(30):
        status, body = STOCK["http_req"](server.port, "GET", f"/api/plugin?{query}", auth=server.auth, expect=None)
        rows = body.get("data", []) if status == 200 else []
        local = [row for row in rows if row.get("id") == PLUGIN_ID]
        if local and local[0].get("state", {}).get("status") == "active":
            return
        if local and local[0].get("state", {}).get("status") == "failed":
            raise RuntimeError(f"Fixture update plugin failed: {local[0]}")
        # The plugin loads lazily on first use; call getStatus to start it.
        STOCK["http_req"](server.port, "POST", f"/api/rpc/{PLUGIN_ID}/getStatus?{query}",
                          body={"input": {}}, auth=server.auth, expect=None)
        time.sleep(0.4)
    raise RuntimeError("Fixture update plugin did not become active.")


def seed_chat(server, offline):
    """Give the paired chat a real invented transcript long enough to scroll."""
    session, _ = STOCK["create_session"](server.port, server.auth, server.project, "Fix the empty cart crash")
    # The stock fixtures make one primary sidebar root so the app selects this
    # real chat after pairing instead of an empty or missing conversation.
    server.request("PATCH", f"/api/session/{session}", {"metadata": {"unbound.sidebar": {"primary": True, "order": 0}}}, expect=204)
    prompts = (
        "Checkout crashes when the cart is empty. Can you fix it and check dark mode too?",
        "Also check the color contrast on the checkout button and the link back to the shop.",
        "Please keep the error message short and make sure the layout still fits on a small phone screen.",
        "Add a test for an empty cart, a single item, and many items with a long product name.",
        "Then summarize what changed in the checkout flow for the release notes.",
    )
    for index, words in enumerate(prompts, start=1):
        STOCK["send_prompt"](server.port, server.auth, session, words)
        STOCK["wait_idle"](server.port, server.auth, session, offline, min_messages=index * 2)
    return session


def test_manifest(source, environment, target):
    payload = plistlib.loads(source.read_bytes())
    if "TestConfigurations" in payload:
        targets = [target for config in payload["TestConfigurations"] for target in config["TestTargets"]]
    else:
        targets = [target for key, target in payload.items() if key != "__xctestrun_metadata__"]
    if len(targets) != 1 or not targets[0].get("IsUITestBundle"):
        raise RuntimeError("Expected only the Unbound UI test target.")
    targets[0].setdefault("EnvironmentVariables", {}).update(environment)
    with target.open("wb") as handle:
        plistlib.dump(payload, handle)
    return target


def runtime_bundle_id(manifest):
    payload = plistlib.loads(Path(manifest).read_bytes())
    targets = [target for config in payload.get("TestConfigurations", []) for target in config.get("TestTargets", [])]
    if not targets:
        targets = [target for key, target in payload.items() if key != "__xctestrun_metadata__"]
    for target in targets:
        if target.get("UITargetAppBundleIdentifier"):
            return target["UITargetAppBundleIdentifier"]
        path = target.get("UITargetAppPath")
        if path:
            info = Path(path.replace("__TESTROOT__", str(Path(manifest).parent))) / "Info.plist"
            if info.exists():
                return plistlib.loads(info.read_bytes()).get("CFBundleIdentifier")
    raise RuntimeError("Could not find the app bundle identifier in the test manifest.")


def uninstall_app(device, manifest):
    try:
        bundle = runtime_bundle_id(manifest)
    except Exception:
        bundle = "org.example.unbound"
    subprocess.run(["xcrun", "simctl", "uninstall", device, bundle], check=False,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return bundle


def export_screenshots(result, folder):
    folder.mkdir(parents=True, exist_ok=True)
    subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", str(result),
                    "--output-path", str(folder)], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    manifest = folder / "manifest.json"
    if manifest.exists():
        try:
            data = json.loads(manifest.read_text())
            for test in data:
                for attachment in test.get("attachments", []):
                    source = folder / Path(attachment.get("exportedFileName", "")).name
                    if not source.is_file() or source.suffix.lower() not in (".png", ".jpg", ".jpeg"):
                        continue
                    name = Path(attachment.get("suggestedHumanReadableName") or source.name).name
                    if not name.lower().endswith(source.suffix.lower()):
                        name += source.suffix
                    if source.name != name:
                        source.replace(folder / name)
        except (ValueError, OSError):
            pass


ANSI_ESCAPES = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")


def sanitize(text, secrets):
    text = ANSI_ESCAPES.sub("", text)
    for secret in secrets:
        if secret:
            text = text.replace(secret, "[fixture]")
    return text


def report_failure_diagnostics(result, log_text, secrets, label):
    """Print a bounded, redacted xcresult summary and log tail for a failed run."""
    if result.exists():
        try:
            raw = subprocess.check_output(
                ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result)],
                text=True, timeout=60, stderr=subprocess.DEVNULL)
            summary = json.loads(raw)
            failures = [
                {key: row.get(key) for key in ("testName", "targetName", "fileName", "lineNumber", "failureText")
                 if key in row}
                for row in (summary.get("testFailures") or [])
            ]
            safe = {key: summary.get(key) for key in
                    ("result", "totalTestCount", "passedTests", "failedTests", "skippedTests", "expectedFailures")
                    if key in summary}
            printable = sanitize(json.dumps({"summary": safe, "failures": failures}, ensure_ascii=False), secrets)
            print(f"SERVER_UPDATE_XCRESULT {label} {printable[:2400]}", flush=True)
        except Exception as error:
            print(f"SERVER_UPDATE_XCRESULT {label} unavailable: " + sanitize(str(error), secrets)[:300], flush=True)
    else:
        print(f"SERVER_UPDATE_XCRESULT {label} unavailable: no result bundle", flush=True)
    tail = [line.rstrip() for line in sanitize(log_text, secrets).splitlines() if line.strip()][-25:]
    print(f"SERVER_UPDATE_LOG_TAIL {label} begin", flush=True)
    for line in tail:
        print(line[:300], flush=True)
    print(f"SERVER_UPDATE_LOG_TAIL {label} end", flush=True)


def run_test(manifest, device, workspace, environment, test, label, invite):
    # __TESTROOT__ resolves beside the build products, so keep the modified
    # manifest next to the one build-for-testing produced.
    target = test_manifest(manifest, environment, Path(manifest).with_name(f"server-update-{label}.xctestrun"))
    result = workspace / f"{label}.xcresult"
    if result.exists():
        shutil.rmtree(result)
    command = ["xcrun", "xcodebuild", "test-without-building", "-xctestrun", str(target),
               "-destination", f"platform=iOS Simulator,id={device}", "-parallel-testing-enabled", "NO",
               f"-only-testing:{TEST_TARGET}/{test}", "-resultBundlePath", str(result)]
    log = workspace / f"{label}.ui.log"
    timed_out = False
    with log.open("w", encoding="utf-8") as output:
        child = subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            status = child.wait(timeout=1500)
        except subprocess.TimeoutExpired:
            status = 124
            timed_out = True
        finally:
            OFFLINE["stop_child"](child)
    secrets = [invite, environment.get("OC_TEST_SERVER_UPDATE_CONTROL_TOKEN")]
    # Keep ephemeral fixture credentials out of logs and diagnostics.
    text = sanitize(log.read_text(errors="replace"), secrets)
    log.write_text(text)
    for line in text.splitlines():
        if any(marker in line for marker in ("XCTAssert", "error:", "Test Case ", "** TEST ", "Could not scroll",
                                             "Couldn’t tap", "Failed to", "Missing")):
            print(line)
    if result.exists():
        export_screenshots(result, workspace / "screenshots" / label)
    failure = None
    if status:
        failure = f"{test} timed out." if timed_out else f"{test} exited {status}."
    else:
        try:
            summary = json.loads(subprocess.check_output(
                ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result)]))
        except Exception as error:
            summary = None
            failure = f"{test} summary unavailable: {sanitize(str(error), secrets)[:200]}"
        if summary is not None and [summary.get(key) for key in ("passedTests", "failedTests", "skippedTests")] != [1, 0, 0]:
            counts = {key: summary.get(key) for key in ("passedTests", "failedTests", "skippedTests")}
            failure = f"{test} did not pass without skips: {counts}"
    if failure:
        report_failure_diagnostics(result, text, secrets, label)
        raise RuntimeError(failure)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("device")
    parser.add_argument("workspace", type=Path)
    parser.add_argument("--kind", choices=("phone", "tablet"), required=True)
    parser.add_argument("--test", default="testServerUpdateFlow")
    parser.add_argument("--openssl", help="OpenSSL 3 executable (defaults to PATH, Homebrew, /usr/bin).")
    parser.add_argument("--combos", default="light:success,light:rollback,dark:success,dark:rollback",
                        help="Comma-separated appearance:scenario runs; each starts from a fresh app install.")
    parser.add_argument("--keep", action="store_true", help="Keep the workspace for inspection.")
    args = parser.parse_args()
    os.umask(0o077)
    binary = checked_binary(args.binary)
    workspace = args.workspace.resolve()
    workspace.mkdir(parents=True, exist_ok=True)
    project = workspace / "project"
    plugin_dir = workspace / "fixture-plugin"
    fixture_dir = workspace / "fixture-state"
    seed_workspace(workspace, fixture_dir, plugin_dir)
    combos = [tuple(part.split(":", 1)) for part in args.combos.split(",") if part]
    for appearance, scenario in combos:
        if appearance not in ("light", "dark") or scenario not in ("success", "rollback"):
            raise RuntimeError(f"Unsupported combo {appearance}:{scenario}")

    with OFFLINE["Models"]() as model:
        thread = threading.Thread(target=model.serve_forever, daemon=True)
        thread.start()
        # Long invented replies make the seeded transcript overflow every
        # supported simulator so the notice scroll-stability check is real.
        # The answer to the final seeding prompt is uniquely identifiable for the
        # transcript-tail clearance assertion.
        def fixture_answer(body):
            messages = body.get("messages", [])
            last = json.dumps(messages[-1]) if messages else ""
            prefix = "Fixture reply final:" if "Then summarize what changed" in last else "Fixture reply:"
            return prefix + " " + (
                "Checkout notes for the empty cart, the shop link and the contrast check stay readable on every screen. " * 3)

        model.answer = fixture_answer
        config = STOCK["base_config"](OFFLINE, model, plugins=[str(plugin_dir.resolve())], codemode=False)
        config["policies"] = [{"action": "experimental.server.pair", "resource": "*", "effect": "allow"}]
        STOCK["write_commented_config"](workspace / "home/.config/opencode/opencode.jsonc", config)
        server = StockServer(binary, workspace, project, plugin_dir, fixture_dir, model, OFFLINE)
        updater = FixtureUpdater(server, fixture_dir, workspace, plugin_dir, openssl=args.openssl, model=model)
        try:
            server.start()
            wait_for_plugin(server)
            updater.start()
            seed_chat(server, OFFLINE)
            server_name = server.request("GET", "/api/info").get("hostname") or HOST
            failures = []
            for appearance, scenario in combos:
                label = f"{appearance}-{scenario}"
                invite = None
                try:
                    # Every run starts from a clean install and a fresh one-time
                    # invitation so no earlier appearance or installed version can
                    # hide the notice or the update row.
                    bundle = uninstall_app(args.device, args.manifest)
                    updater.action("reset", {"scenario": scenario})
                    if server.proc is None or server.proc.poll() is not None:
                        server.start()
                        wait_for_plugin(server)
                    invite = server.request("POST", "/api/pair")["code"]
                    environment = {
                        "OC_TEST_SERVER_UPDATE_PAIR": f"http://{HOST}:{server.port}/auth/connect/{invite}",
                        "OC_TEST_SERVER_UPDATE_CONTROL": updater.control_url,
                        "OC_TEST_SERVER_UPDATE_CONTROL_TOKEN": updater.token,
                        "OC_TEST_SERVER_UPDATE_RELEASE_URL": updater.control_url + "/release",
                        "OC_TEST_SERVER_UPDATE_RELEASE_KEY": updater.public_pem,
                        "OC_TEST_SERVER_UPDATE_SERVER_NAME": server_name,
                        "OC_TEST_SERVER_UPDATE_DEVICE": args.kind,
                        "OC_TEST_SERVER_UPDATE_APPEARANCE": appearance,
                        "OC_TEST_SERVER_UPDATE_SCENARIO": scenario,
                        "OC_TEST_SERVER_UPDATE_BUNDLE": bundle,
                    }
                    print(f"Seeded stock OpenCode for {label}.", flush=True)
                    run_test(args.manifest, args.device, workspace, environment, args.test, label, invite)
                    print(f"{label} passed; screenshots are in {workspace / 'screenshots' / label}.", flush=True)
                except Exception as error:
                    detail = sanitize(str(error), [invite, updater.token])[:300]
                    failures.append(f"{label}: {detail}")
                    print(f"SERVER_UPDATE_COMBO_FAILED {label}: {detail}", flush=True)
                    try:
                        updater.action("release-busy")
                    except Exception:
                        pass
                    if server.proc is None or server.proc.poll() is not None:
                        try:
                            server.start()
                            wait_for_plugin(server)
                        except Exception as restart_error:
                            detail = sanitize(str(restart_error), [invite, updater.token])[:300]
                            print(f"Could not restart stock OpenCode after {label}: {detail}", flush=True)
            if failures:
                raise RuntimeError("Server update proof failed: " + " | ".join(failures))
            print("Server-update proof passed for every requested appearance and scenario.", flush=True)
        finally:
            updater.stop()
            model.shutdown()
            thread.join(timeout=5)
            if not args.keep:
                shutil.rmtree(workspace, ignore_errors=True)


if __name__ == "__main__":
    main()
