#!/usr/bin/env python3
"""Run an isolated stock OpenCode 2.7.0 service through a graceful stop and restart.

Checks update_activity.py's live API contracts, a prompt accepted right at SIGTERM,
a queued inbox item, the durable restart marker, and session time/outcome fields.
The stock binary is passed as an argument or in UNBOUND_TEST_OPENCODE. Nothing outside
the temporary workspace is written and only the fixture's own process group is stopped.
"""
import argparse
import base64
import http.client
import json
import os
import runpy
import secrets
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
OFFLINE_PATH = REPO / "scripts/test_opencode_offline.py"
FIXTURE_PATH = REPO / "packages/opencode-artifacts-plugin/test_stock_opencode_2_6_7.py"


def require(condition, message):
    if not condition:
        raise AssertionError(message)


class Server:
    def __init__(self, binary, root, project, port, password):
        self.binary = Path(binary)
        self.root = root
        self.project = project
        self.port = port
        self.password = password
        self.auth = "Basic " + base64.b64encode(f"opencode:{password}".encode()).decode()
        self.log = root / "server.log"
        self.process = None
        self.log_handle = None
        self.env = {
            "HOME": str(root / "home"), "USER": "fixture", "LOGNAME": "fixture",
            "LANG": "en_US.UTF-8", "PATH": "/usr/bin:/bin", "TMPDIR": str(root / "tmp"),
            "SHELL": "/bin/sh", "ENV": "/dev/null",
            "XDG_CONFIG_HOME": str(root / "home/.config"),
            "XDG_DATA_HOME": str(root / "home/.xdg-data"),
            "XDG_CACHE_HOME": str(root / "home/.xdg-cache"),
            "XDG_STATE_HOME": str(root / "home/.xdg-state"),
            "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1",
            "OPENCODE_DISABLE_DEFAULT_PLUGINS": "1", "OPENCODE_DISABLE_CLAUDE_CODE": "1",
        }

    def request(self, method, path, body=None, timeout=15, raw=False):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout)
        headers = {"Authorization": self.auth}
        payload = None
        if body is not None:
            payload = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        try:
            conn.request(method, path, payload, headers)
            reply = conn.getresponse()
            content = reply.read()
            if raw:
                return reply.status, content, dict(reply.getheaders())
            data = json.loads(content) if content else None
            return reply.status, data, dict(reply.getheaders())
        finally:
            conn.close()

    def get(self, path):
        status, body, _ = self.request("GET", path)
        require(status == 200, f"GET {path} returned HTTP {status}: {body!r}")
        return body

    def start(self, offline):
        self.log_handle = self.log.open("ab")
        self.process = subprocess.Popen(
            [str(self.binary), "serve", "--service", "--hostname", "127.0.0.1", "--port", str(self.port)],
            cwd=self.project, env=self.env, stdin=subprocess.DEVNULL,
            stdout=self.log_handle, stderr=self.log_handle, start_new_session=True,
        )

        def ready():
            require(self.process.poll() is None, f"OpenCode exited early: {self.log.read_text(errors='replace')[-1500:]}")
            try:
                status, body, _ = self.request("GET", "/api/info", timeout=2)
                return status == 200 and body.get("version") == "2.7.0"
            except OSError:
                return False

        offline["wait_for"](ready, "stock OpenCode startup", seconds=30, interval=0.05)

    def peak_rss_kib(self):
        if not self.process:
            return 0
        try:
            for line in Path(f"/proc/{self.process.pid}/status").read_text().splitlines():
                if line.startswith("VmHWM:"):
                    return int(line.split()[1])
        except OSError:
            pass
        return 0

    def stop(self):
        started = time.monotonic()
        if self.process and self.process.poll() is None:
            os.kill(self.process.pid, signal.SIGTERM)
            try:
                self.process.wait(timeout=15)
            except subprocess.TimeoutExpired:
                os.killpg(self.process.pid, signal.SIGKILL)
                self.process.wait(timeout=5)
        elapsed = round(time.monotonic() - started, 3)
        code = self.process.returncode if self.process else None
        if self.log_handle:
            self.log_handle.close()
            self.log_handle = None
        return code, elapsed


class Probe:
    def __init__(self, binary):
        self.binary = Path(binary)
        self.offline = runpy.run_path(str(OFFLINE_PATH))
        self.fixture = runpy.run_path(str(FIXTURE_PATH))
        self.activity = runpy.run_path(str(HERE / "update_activity.py"))
        self.scratch = tempfile.TemporaryDirectory(prefix="stock-update-recovery.")
        self.root = Path(self.scratch.name)
        for part in ("home/.config/opencode", "home/.xdg-data", "home/.xdg-cache", "home/.xdg-state", "tmp", "project"):
            (self.root / part).mkdir(parents=True, exist_ok=True)
        self.project = self.root / "project"
        (self.project / "opencode.json").write_text('{"experimental":{"artifacts":false}}\n')
        self.model = self.offline["Models"]()
        slow = self.offline["ContinuousReply"]

        class ShortSlow(slow):
            interval = 1

        slow_calls = set()

        def answer(body):
            text = json.dumps(body["messages"])
            markers = [part for part in text.split() if "SLOW_MARKER" in part]
            key = markers[0] if markers else ""
            if key and key not in slow_calls:
                slow_calls.add(key)
                return ShortSlow(3)
            return "Fixture reply."

        self.model.answer = answer
        self.model_thread = threading.Thread(target=self.model.serve_forever, daemon=True)
        self.model_thread.start()
        config = self.fixture["base_config"](self.offline, self.model, plugins=[], codemode=False)
        config["plugins"] = []
        (self.root / "home/.config/opencode/opencode.jsonc").write_text(json.dumps(config, indent=2))
        self.port = self.offline["port"]()
        self.password = secrets.token_urlsafe(32)
        (self.root / "home/.config/opencode/service.json").write_text(json.dumps(
            {"password": self.password, "hostname": "127.0.0.1", "port": self.port}))
        self.server = Server(self.binary, self.root, self.project, self.port, self.password)
        self.db = self.root / "home/.xdg-data/opencode/opencode.db"

    def close(self):
        try:
            if self.server.process and self.server.process.poll() is None:
                self.server.stop()
        finally:
            self.model.shutdown()
            self.model_thread.join(timeout=2)
            self.scratch.cleanup()

    def session(self, title):
        status, body, _ = self.server.request("POST", "/api/session", {
            "location": {"directory": str(self.project)}, "title": title,
            "model": {"providerID": "omlx", "id": "first"},
        })
        require(status == 200, f"session create failed: {status} {body!r}")
        return body["data"]["id"]

    def prompt(self, session_id, text, **extra):
        payload = {"id": "msg_" + secrets.token_hex(12), "text": text, **extra}
        return self.server.request("POST", f"/api/session/{session_id}/prompt", payload)

    def row(self, session_id):
        connection = sqlite3.connect(self.db)
        try:
            session = connection.execute(
                "select time_updated, time_busy, time_idle, time_suspended, resume_attempts, doorbell, idle_outcome "
                "from session_v2 where id=?", (session_id,)).fetchone()
            inbox = connection.execute(
                "select id, delivery, payload from session_inbox where session_id=?", (session_id,)).fetchall()
            return session, inbox
        finally:
            connection.close()

    def messages(self, session_id):
        return self.server.get(f"/api/session/{session_id}/message?order=asc&limit=200")["data"]

    def wait_settled(self, session_id, timeout=10):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                session, inbox = self.row(session_id)
                active = self.server.get("/api/session/active")["data"]
                if session[3] is None and not inbox and session[5] == 0 and session_id not in active:
                    time.sleep(0.12)
                    session, inbox = self.row(session_id)
                    active = self.server.get("/api/session/active")["data"]
                    if session[3] is None and not inbox and session[5] == 0 and session_id not in active:
                        return
            except OSError:
                pass
            time.sleep(0.05)
        raise AssertionError(f"session {session_id} did not settle after restart")

    def check_transcript(self, session_id, marker, queued=None):
        rows = self.messages(session_id)
        user_marker = [row for row in rows if row.get("type") == "user" and marker in (row.get("text") or "")]
        require(len(user_marker) == 1, f"accepted prompt was not stored exactly once: {len(user_marker)}")
        restart_notices = [row for row in rows if row.get("type") == "synthetic"
                           and (row.get("metadata") or {}).get("notice") == "restart"]
        if queued is not None:
            queued_rows = [row for row in rows if row.get("type") == "user" and queued in (row.get("text") or "")]
            require(len(queued_rows) == 1, f"queued inbox item was not delivered exactly once: {len(queued_rows)}")
            require(len(restart_notices) == 1, "restart notice missing after interrupted turn")
            notice_index = rows.index(restart_notices[0])
            queued_index = rows.index(queued_rows[0])
            require(notice_index < queued_index, "queued item ran before the resumed turn's restart notice")
            interrupted = [row for row in rows if row.get("type") == "assistant" and row.get("finish") == "error"]
            require(any((row.get("error") or {}).get("message") == "Step interrupted" for row in interrupted),
                    "interrupted assistant step did not record Step interrupted")
            require(rows[-1].get("type") == "idle" and rows[-1].get("outcome") == "succeeded",
                    "resumed turn did not finish successfully")
        return rows

    def run(self):
        self.server.start(self.offline)
        # 1. Exact live shapes update_activity.py consumes.
        session = self.session("Activity contract")
        status, _, _ = self.prompt(session, "warmup")
        require(status == 200, "warmup prompt failed")
        self.wait_settled(session)
        status, _, _ = self.server.request("POST", f"/api/experimental/session/{session}/terminal", {
            "command": "/bin/sh", "args": [], "cwd": str(self.project), "title": "Fixture terminal",
            "env": {}, "size": {"cols": 80, "rows": 24}})
        require(status == 200, "terminal create failed")
        projects = self.server.get("/api/project?archived=true")
        require(isinstance(projects, list) and projects and isinstance(projects[0].get("canonical"), str)
                and isinstance(projects[0].get("sandboxes"), list), "project list shape changed")
        pty = self.server.get("/api/pty")
        require(isinstance(pty, dict) and isinstance(pty.get("data"), list), "pty list shape changed")
        sessions = self.server.get("/api/session?limit=100")
        require(isinstance(sessions.get("data"), list) and isinstance(sessions.get("cursor"), dict),
                "session list shape changed")
        jobs = self.server.get("/api/experimental/job?status=running")
        require(isinstance(jobs.get("data"), list), "job list shape changed")
        active = self.server.get("/api/session/active")
        require(isinstance(active.get("data"), dict), "active map shape changed")
        terminals = self.server.get(f"/api/experimental/session/{session}/terminal")
        require(isinstance(terminals.get("data"), list) and terminals["data"], "session terminal list shape changed")
        inbox = self.server.get(f"/api/session/{session}/inbox")
        require(isinstance(inbox.get("data"), list), "inbox shape changed")
        snapshot = self.activity["snapshot"](self.server.get)
        require(set(snapshot) == {"sessions", "jobs", "queued", "terminals", "commands"} and snapshot["terminals"] >= 1,
                f"update_activity snapshot failed: {snapshot!r}")

        # 2. Graceful SIGTERM while streaming, with a queued inbox item.
        marked = "MARK_" + secrets.token_hex(4)
        queued = "QUEUED_" + secrets.token_hex(4)
        status, _, _ = self.prompt(session, marked + " SLOW_MARKER hello")
        require(status == 200, "slow prompt failed")
        self.offline["wait_for"](lambda: session in self.server.get("/api/session/active")["data"],
                                 "active slow turn", seconds=10, interval=0.02)
        status, _, _ = self.prompt(session, queued + " later", delivery="queue")
        require(status == 200, "queued prompt failed")
        require(len(self.server.get(f"/api/session/{session}/inbox")["data"]) == 1, "queued item not pending")
        time.sleep(0.15)
        peak_kib = self.server.peak_rss_kib()
        code, elapsed = self.server.stop()
        require(code == 143, f"graceful SIGTERM exit code was {code}, expected 143")
        before, inbox_before = self.row(session)
        require(before[3] is not None, "durable execution claim (time_suspended) was not preserved on shutdown")
        database = runpy.run_path(str(HERE / "update_database.py"))
        require(session in database["suspended"](self.db),
                "the update did not identify the suspended chat from the stopped database")
        require(before[5] == 1, "durable doorbell was not preserved on shutdown")
        require(any(row[1] == "queue" for row in inbox_before), "queued inbox item did not survive shutdown")
        require(before[6] == "succeeded" and before[2] is not None,
                "shutdown unexpectedly rewrote the previous completed outcome/time.idle")
        with (self.root / "database-backup").open("w+b") as backup:
            database["backup"](self.db, backup)
            connection = sqlite3.connect(self.db)
            with connection:
                connection.execute("CREATE TABLE fixture_migration (id INTEGER)")
            connection.close()
            backup.seek(0)
            database["restore"](self.db, backup)
        connection = sqlite3.connect(self.db)
        try:
            require(connection.execute("PRAGMA quick_check").fetchone() == ("ok",),
                    "the restored stock database did not pass SQLite quick_check")
            require(connection.execute(
                "SELECT name FROM sqlite_schema WHERE name='fixture_migration'"
            ).fetchone() is None, "the candidate's schema remained in the restored OpenCode database")
        finally:
            connection.close()
        require(self.row(session) == (before, inbox_before), "the backup did not restore the session and queue")
        self.server.start(self.offline)
        self.wait_settled(session)
        rows = self.check_transcript(session, marked, queued=queued)
        after, inbox_after = self.row(session)
        require(after[3] is None and after[5] == 0 and not inbox_after, "post-restart state still pending")
        require(after[6] == "succeeded", "graceful startup recovery did not finish successfully")
        require(sum(1 for row in rows if row.get("type") == "assistant" and row.get("finish") == "stop") >= 2,
                "resumed and queued replies missing")
        graceful = {"exit": code, "shutdownSeconds": elapsed, "peakRssKiB": peak_kib,
                    "claimAfterStop": before[3], "doorbellAfterStop": before[5],
                    "previousOutcomeAfterStop": before[6], "identifiedSuspendedChat": True, "databaseRestored": True,
                    "queuedDeliveredOnce": True, "restartNoticeOnce": True}

        # 3. A prompt whose POST returned 200 immediately before SIGTERM survives once.
        race_session = self.session("Prompt at SIGTERM")
        status, _, _ = self.prompt(race_session, "warmup")
        require(status == 200, "race warmup failed")
        self.wait_settled(race_session)
        final_view = self.activity["snapshot"](self.server.get)
        require(not any(final_view.values()), f"the final idle snapshot was busy: {final_view!r}")
        final_check = time.monotonic()
        race_marker = "RACE_" + secrets.token_hex(4)
        status, body, _ = self.prompt(race_session, race_marker + " hello")
        require(status == 200 and body["data"]["payload"]["text"].startswith(race_marker),
                "accepted prompt response changed")
        gap_ms = round((time.monotonic() - final_check) * 1000)
        code2, elapsed2 = self.server.stop()
        require(code2 == 143, f"second SIGTERM exit code was {code2}")
        self.server.start(self.offline)
        self.wait_settled(race_session)
        race_rows = self.check_transcript(race_session, race_marker)
        require(sum(1 for row in race_rows if row.get("type") == "user" and race_marker in (row.get("text") or "")) == 1,
                "accepted-at-SIGTERM prompt was duplicated or lost")

        # 4. A user interrupt is a distinct native terminal outcome.
        user_session = self.session("User interrupt")
        status, _, _ = self.prompt(user_session, "warmup")
        require(status == 200, "user interrupt warmup failed")
        self.wait_settled(user_session)
        user_marker = "STOP_" + secrets.token_hex(4)
        status, _, _ = self.prompt(user_session, user_marker + " SLOW_MARKER")
        require(status == 200, "slow user prompt failed")
        self.offline["wait_for"](lambda: user_session in self.server.get("/api/session/active")["data"],
                                 "active user turn", seconds=10, interval=0.02)
        time.sleep(0.15)
        interrupt_cutoff = int(time.time() * 1000)
        status, body, _ = self.server.request("POST", f"/api/session/{user_session}/interrupt")
        require(status == 200 and body == {"interrupted": True}, f"interrupt response changed: {status} {body!r}")
        self.wait_settled(user_session)
        user_row, _ = self.row(user_session)
        require(user_row[6] == "interrupted", f"user interrupt outcome was {user_row[6]!r}")
        require(user_row[2] >= interrupt_cutoff, "the user interruption did not advance time.idle")
        code3, elapsed3 = self.server.stop()
        return {"version": "2.7.0", "graceful": graceful, "promptAtSigterm": {
            "exit": code2, "finalCheckToStopMs": gap_ms, "shutdownSeconds": elapsed2, "storedOnce": True, "restartNotice": any(
                row.get("type") == "synthetic" and (row.get("metadata") or {}).get("notice") == "restart"
                for row in race_rows)},
            "userInterrupt": {"outcome": user_row[6], "timeIdle": user_row[2], "timeUpdated": user_row[0]},
            "finalExit": code3, "finalShutdownSeconds": elapsed3}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", nargs="?", default=os.environ.get("UNBOUND_TEST_OPENCODE"),
                        help="path to the verified stock OpenCode 2.7.0 binary (or UNBOUND_TEST_OPENCODE)")
    args = parser.parse_args()
    if not args.binary:
        print("Skipped: set UNBOUND_TEST_OPENCODE to the verified stock binary.")
        return 0
    if not Path(args.binary).is_file():
        parser.error(f"stock binary not found: {args.binary}")
    probe = Probe(args.binary)
    try:
        result = probe.run()
    finally:
        probe.close()
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
