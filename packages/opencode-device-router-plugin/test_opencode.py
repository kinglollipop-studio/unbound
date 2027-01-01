#!/usr/bin/env python3
"""Runs the DeviceRouter plugin on a private stock OpenCode server with a pretend cloud and CLI. No outside requests."""
import argparse, base64, http.server, json, os, socket, subprocess, sys, tempfile, threading, time, urllib.error, urllib.parse, urllib.request
from pathlib import Path
from uuid import uuid4

HERE = Path(__file__).resolve().parent

FAKE_CLI = r'''import fs from "node:fs"; import path from "node:path"
const stateDir = path.dirname(process.env.AGENT_DEVICE_STATE_DIR)
const controlFile = path.join(stateDir, "fake-control.json")
const logFile = path.join(stateDir, "fake-cli.log")
const args = process.argv.slice(2)
fs.appendFileSync(logFile, JSON.stringify(args) + "\n")
let control = {}
try { control = JSON.parse(fs.readFileSync(controlFile, "utf8")) } catch {}
const session = args.includes("--session") ? args[args.indexOf("--session") + 1] : null
const out = (value, code = 0) => { process.stdout.write(JSON.stringify(value)); process.exit(code) }
if (args[0] === "connect" && args[1] === "cloud" && args[2] === "list") out({ success: true, data: [{ platform: "ios", device: "iphone-duo", deviceName: "iPhone Duo", os: "iOS 27", vendor: "revyl", usdPerMinute: 0.06, needs: ["app-install"], available: true }] })
if (args[0] === "connect" && args[1] === "cloud") out({ success: true, data: { connected: true, session, cloudSessionId: "cs-" + session, vendor: "revyl", ready: true, readyElapsedMs: 12000, deadlineAt: new Date(Date.now() + 5 * 60000).toISOString(), timings: [{ stage: "create", ms: 10 }] } })
if (args[0] === "disconnect" && args.includes("--all")) out({ success: true, data: { released: true } })
if (args[0] === "disconnect") out({ success: true, data: { connected: false, session, cloudSessionId: "cs-" + session, released: true, charge: { status: "final", usd: 0.031, usdMicros: "31000", billedSeconds: 31 } } })
if (args[0] === "connection" && args[1] === "cost") out({ success: true, data: { cloudSessionId: args[2], charge: { status: "final", usd: 0.031, usdMicros: "31000", billedSeconds: 31 } } })
if (args[0] === "auth" && args[1] === "logout") out({ success: true, data: { removed: true, cloudSessionEnded: true } })
if (args[0] === "install") out({ success: true, data: { message: "Installed: com.example.app", bundleId: "com.example.app" } })
if (args[0] === "screenshot") { const target = args[1]; fs.mkdirSync(path.dirname(target), { recursive: true }); fs.writeFileSync(target, "png"); process.stdout.write("Saved screenshot"); process.exit(0) }
if (args[0] === "list") out({ success: true, data: [] })
process.stdout.write("Snapshot: 2 nodes\n@e1 [text] \"Unbound\"\n@e2 [button] \"Scan pairing code\"")
process.exit(0)
'''


def check(name, passed, detail=None):
    print(("ok   " if passed else "FAIL ") + name + ("" if passed else f": {detail}")); check.failed += not passed
check.failed = 0


def until(read, seconds=20):
    end = time.time() + seconds
    while time.time() < end:
        if value := read(): return value
        time.sleep(.2)
    return read()


class Fake(http.server.ThreadingHTTPServer):
    """DeviceRouter cloud device-auth endpoints and the scripted model."""
    daemon_threads = True
    def handle_error(self, *_): pass
    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server_port}"
        self.plan, self.starts, self.polls, self.pending = None, 0, 0, 1
        self.approval = {"accessToken": "access-1", "cliSession": {"id": "sess-1", "workspaceId": "ws-1", "accountId": "acc-1", "name": "Tester", "refreshCredential": "refresh-secret", "expiresAt": "2027-03-31T00:12:51.032Z"}}
        threading.Thread(target=self.serve_forever, daemon=True).start()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *_): pass
    def answer(self, body, status=200, kind="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status); self.send_header("content-type", kind); self.send_header("content-length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_POST(self):
        owner = self.server
        body = self.rfile.read(int(self.headers.get("content-length", 0)))
        if self.path == "/api/control-plane/device-auth/start":
            owner.starts += 1
            return self.answer({"deviceCode": "dev-1", "userCode": "ABCD-EFGH", "verificationUri": "https://router.agent-device.dev/cli", "verificationUriComplete": "https://router.agent-device.dev/cli?user_code=ABCD-EFGH", "expiresIn": 600, "interval": 0.05})
        if self.path == "/api/control-plane/device-auth/poll":
            owner.polls += 1
            if owner.polls <= owner.pending: return self.answer({"status": "authorization_pending"})
            return self.answer({"status": "approved", **owner.approval})
        data = json.loads(body)
        tools = [tool["function"]["name"] for tool in data.get("tools", [])]
        if tools: owner.tools = tools
        last = next(row for row in reversed(data["messages"]) if not (row["role"] == "user" and "<system-update>" in str(row["content"])))
        call = owner.plan if tools and last["role"] != "tool" else None
        delta = {"tool_calls": [{"index": 0, "id": "call" + uuid4().hex[:8], "type": "function", "function": {"name": call[0], "arguments": json.dumps(call[1])}}]} if call else {"content": "Done"}
        chunks = [{"index": 0, "delta": {"role": "assistant", **delta}, "finish_reason": None}, {"index": 0, "delta": {}, "finish_reason": "tool_calls" if call else "stop"}]
        self.answer(("".join("data: " + json.dumps({"id": "x", "object": "chat.completion.chunk", "model": "m", "choices": [chunk]}) + "\n\n" for chunk in chunks) + "data: [DONE]\n\n").encode(), kind="text/event-stream")


def scenario(opencode, root, full):
    fake = Fake()
    project, second, home = root / "Project", root / "Second", root / "home"
    for folder in (project, second, home / ".config/opencode"): folder.mkdir(parents=True)
    state = root / "state"
    cli = root / "fake-cli.mjs"; cli.write_text(FAKE_CLI)
    (project / "Build/App.app").mkdir(parents=True)
    (home / ".config/opencode/opencode.json").write_text(json.dumps({
        "autoupdate": False, "model": "fixture/m", "permissions": [{"action": "*", "resource": "*", "effect": "allow"}], "experimental": {"full_codemode": full},
        "providers": {"fixture": {"package": "@opencode/ai/providers/openai-compatible", "settings": {"baseURL": fake.url + "/v1", "apiKey": "f"}, "models": {"m": {"name": "m", "capabilities": {"tools": True}, "limit": {"context": 200000, "output": 8000}}}}},
        "plugins": [{"package": HERE.as_uri(), "options": {"stateDir": str(state), "cloudBaseUrl": fake.url, "cli": str(cli), "watchdog": False}}]}))
    with socket.socket() as probe: probe.bind(("127.0.0.1", 0)); port = probe.getsockname()[1]
    env = {"PATH": os.environ["PATH"], "HOME": str(home), "OPENCODE_SERVER_PASSWORD": "f", "OPENCODE_PASSWORD": "f", "NO_PROXY": "127.0.0.1", "OPENCODE_DISABLE_MODELS_FETCH": "1", "OPENCODE_DISABLE_AUTOUPDATE": "1"}
    out = open(root / "out", "w"); process = None

    def boot():
        nonlocal process
        process = subprocess.Popen([opencode, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=project, env=env, stdout=out, stderr=out)
        until(lambda: _up(port), 30); until(lambda: isinstance(call("GET", "/api/integration/device-router").get("data"), dict), 30)

    def call(method, path, body=None, folder=project):
        request = urllib.request.Request(f"http://127.0.0.1:{port}{path}?" + urllib.parse.urlencode({"location[directory]": str(folder)}), method=method, data=None if body is None else json.dumps(body).encode(),
                                         headers={"authorization": "Basic " + base64.b64encode(b"opencode:f").decode(), "content-type": "application/json"})
        try: raw = urllib.request.urlopen(request, timeout=20).read()
        except urllib.error.HTTPError as error: return {"status": error.code, "body": error.read()[:1000].decode()}
        return json.loads(raw) if raw else {}
    def make(folder=project): return call("POST", "/api/session", {"title": "Chat", "location": {"directory": str(folder)}}, folder)["data"]["id"]
    def finish(chat, folder=project):
        call("POST", f"/api/experimental/session/{chat}/wait", folder=folder)
        rows = call("GET", f"/api/session/{chat}/message", folder=folder)["data"]
        states = {part["id"]: part["state"] for row in rows for part in row.get("content", []) if isinstance(part, dict) and part.get("type") == "tool"}
        return next((state for name, state in states.items() if name not in seen and not seen.add(name)), {})
    def run(code, folder=project):
        fake.plan = ("execute", {"code": code})
        chat = chats[folder]
        call("POST", f"/api/session/{chat}/prompt", {"text": "go", "id": "msg_" + uuid4().hex, "files": []}, folder)
        state = finish(chat, folder)
        text = "".join(part.get("text", "") for part in state.get("content") or [] if isinstance(part, dict)) or json.dumps(state)
        try: return json.loads(text)
        except ValueError: return text
    def invocations():
        try: return [json.loads(line) for line in (state / "fake-cli.log").read_text().splitlines() if line]
        except FileNotFoundError: return []
    seen = set()

    stale_path = state / "rentals" / "stale-job.json"
    stale_path.parent.mkdir(parents=True, exist_ok=True)
    stale_path.write_text(json.dumps({"name": "stale-job", "cloudSessionId": "cs-stale-job", "createdAt": "2026-12-30T00:00:00.000Z", "deadlineAt": "2026-12-30T00:05:00.000Z", "minutes": 5, "maxUsd": 0.3, "ownerSessionID": "ses_old", "bootId": "old-boot", "released": False}))
    try:
        boot()
        swept = until(lambda: json.loads(stale_path.read_text()).get("released") is True and any(a[0] == "disconnect" and "--all" in a for a in invocations()), 12)
        stale = json.loads(stale_path.read_text())
        startup_calls = invocations()
        check("startup sweep returns devices left by an earlier server", swept and stale.get("releaseReason") == "server_restarted" and stale.get("charge", {}).get("usd") == 0.031 and any(a[0] == "disconnect" and "--session" in a and a[a.index("--session") + 1] == "stale-job" for a in startup_calls) and any(a[0] == "disconnect" and "--all" in a for a in startup_calls), stale)
        try: (state / "fake-cli.log").unlink()
        except FileNotFoundError: pass
        chats = {project: make(), second: make(second)}
        integ = call("GET", "/api/integration/device-router")["data"]
        check("DeviceRouter appears as a sign-in integration", integ["name"] == "DeviceRouter" and integ["methods"] == [{"id": "browser", "type": "oauth", "label": "Sign in"}] and integ["connections"] == [], integ)
        out1 = run('return await tools.device_router({ action: "status" })')
        check("signed out is said exactly and rents nothing", out1.get("ok") is True and out1.get("signedIn") is False and "isn't signed in" in out1.get("message", "") and invocations() == [], out1)

        attempt = call("POST", "/api/integration/device-router/connect/oauth", {"methodID": "browser"})
        data = attempt.get("data", {})
        check("sign-in starts with a device link and code, no localhost callback", attempt.get("status", 200) == 200 and data.get("mode") == "auto" and "user_code=ABCD-EFGH" in data.get("url", "") and "ABCD-EFGH" in data.get("instructions", "") and "redirect_uri" not in json.dumps(data), attempt)
        attempt_id = data.get("attemptID")
        status = until(lambda: (s := call("GET", f"/api/integration/device-router/connect/oauth/{attempt_id}").get("data", {}).get("status")) in ("complete", "failed") and s, 20)
        check("approval in the browser completes sign-in", status == "complete", status)
        integ = call("GET", "/api/integration/device-router")["data"]
        conns = integ.get("connections", [])
        check("Connections shows DeviceRouter connected until the sign-in ends", len(conns) == 1 and conns[0]["method"] == "oauth" and conns[0]["label"] == "Signed in until 31 Mar 2027", integ)
        session_file = state / "agent-state/auth/cli-session.json"
        saved = json.loads(session_file.read_text()) if session_file.exists() else {}
        check("the login is a private CLI session on the server", session_file.exists() and (session_file.stat().st_mode & 0o777) == 0o600 and saved.get("version") == 2 and saved.get("refreshCredential") == "refresh-secret", oct(session_file.stat().st_mode & 0o777) if session_file.exists() else "missing")
        check("the login was never shown in the conversation", "refresh-secret" not in json.dumps(call("GET", f"/api/session/{chats[project]}/message")) and "refresh-secret" not in json.dumps(integ), "secret leaked")

        mixed = run('''const r = await tools.device_router({action:"rent", name:"int-job", platform:"ios", vendor:"revyl", device:"iphone-duo", os:"iOS 27", needs:["app-install"], max_usd:"0.30", minutes:5});
const i = await tools.device_router_device({name:"int-job", action:"install", app:"com.example.app", path:"./Build/App.app"});
const o = await tools.device_router_device({name:"int-job", action:"open", app:"com.example.app"});
const s = await tools.device_router_device({name:"int-job", action:"snapshot"});
const p = await tools.device_router_device({name:"int-job", action:"fill", target:"@e7", text:"https://example.invalid/join#invented"});
const shot = await tools.device_router_device({name:"int-job", action:"screenshot"});
const rel = await tools.device_router({action:"release", name:"int-job"});
return { r, i, o, s, p, shot, rel }''')
        check("Code Mode rents, installs, reads, types, takes a picture and returns", all(mixed.get(k, {}).get("ok") for k in ("r", "i", "o", "s", "p", "shot", "rel")) and mixed.get("rel", {}).get("charge", {}).get("usd") == 0.031 and mixed.get("r", {}).get("name") == "int-job", {k: mixed.get(k, {}).get("message") for k in ("r", "i", "o", "s", "p", "shot", "rel")})
        calls = invocations()
        connect = next((a for a in calls if a[0] == "connect" and a[1] == "cloud"), [])
        check("both the time and money limits and the job name reach the CLI", "--max-minutes" in connect and "--max-usd" in connect and connect[connect.index("--max-usd") + 1] == "0.30" and connect[connect.index("--session") + 1] == "int-job", connect)
        check("all device calls use the same job session", all("--session" in a and a[a.index("--session") + 1] == "int-job" for a in calls if a[0] in ("install", "open", "snapshot", "fill", "screenshot", "disconnect")), calls)
        journal = json.loads((state / "rentals/int-job.json").read_text()) if (state / "rentals/int-job.json").exists() else {}
        check("the returned rental records its final cost", journal.get("released") is True and journal.get("charge", {}).get("status") == "final" and (state / "rentals/int-job.json").exists(), journal)

        auto = run('return await tools.device_router({action:"rent", name:"auto-job", max_usd:"0.30", minutes:5})')
        released = until(lambda: (j := json.loads((state / "rentals/auto-job.json").read_text()) if (state / "rentals/auto-job.json").exists() else {}).get("released") is True, 12)
        journal2 = json.loads((state / "rentals/auto-job.json").read_text()) if (state / "rentals/auto-job.json").exists() else {}
        check("a finished turn returns its device automatically", auto.get("ok") is True and released is True and journal2.get("releaseReason") == "session_ended" and journal2.get("charge", {}).get("usd") == 0.031, journal2)

        # Other folders see the same connection and tools.
        status2 = run('return await tools.device_router({ action: "status" })', second)
        check("a second folder shares the connection and sees recent costs", status2.get("signedIn") is True and any(r.get("name") == "int-job" and r.get("charge", {}).get("usd") == 0.031 for r in status2.get("recent", [])), status2)

        cred = call("GET", "/api/credential")["data"][0]["id"]
        removed = call("DELETE", f"/api/credential/{cred}")
        ended = until(lambda: not session_file.exists() and any(a[:2] == ["auth", "logout"] for a in invocations()), 12)
        check("signing out revokes the login and removes the local session", removed.get("status", 200) in (200, 204) and ended and any(a[0] == "disconnect" and "--all" in a for a in invocations()) and call("GET", "/api/integration/device-router")["data"]["connections"] == [], removed)
    finally:
        if process:
            process.terminate(); process.wait(10)
        if check.failed: print((root / "out").read_text()[-3000:])


def _up(port):
    try: socket.create_connection(("127.0.0.1", port), 1).close(); return True
    except OSError: return False


def main():
    parser = argparse.ArgumentParser(description=__doc__); parser.add_argument("--opencode", required=True); parser.add_argument("--mode", choices=["standard", "full"]); options = parser.parse_args()
    if options.mode:
        with tempfile.TemporaryDirectory(prefix="dr-oc-") as root: scenario(options.opencode, Path(root).resolve(), options.mode == "full")
        sys.exit(bool(check.failed))
    runs = [(mode, subprocess.Popen([sys.executable, "-B", __file__, "--opencode", options.opencode, "--mode", mode], stdout=subprocess.PIPE, text=True)) for mode in ("standard", "full")]
    for mode, run in runs: print(f"{mode} code mode\n{run.communicate()[0]}")
    sys.exit(any(run.returncode for _, run in runs))


main()
