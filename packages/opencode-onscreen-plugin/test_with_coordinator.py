#!/usr/bin/env python3
"""Check stock OpenCode 2.6.7 with the coordinator plugin and real workers:
group live reports, keep the native outcome through a settings reload, and never replay an orphan after a server kill.

Uses an empty home, a scripted model and a made-up phone on this computer. The grouping window is 5 seconds here.
Usage: python3 test_with_coordinator.py <opencode program> <coordinator plugin folder> [--onscreen-archive <archive>]"""
import argparse, base64, http.server, json, os, re, signal, socket, socketserver, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request, uuid
from pathlib import Path
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec
from test_onscreen_2_6_7 import checked_onscreen_archive, runtime_matches

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("opencode", type=Path)
parser.add_argument("coordinator", type=Path)
parser.add_argument("--onscreen-archive", type=Path)
args = parser.parse_args()
BINARY, PLUGIN = args.opencode.resolve(), args.coordinator.resolve()
SCREEN = str(Path(__file__).parent.resolve())
archive = None
if args.onscreen_archive:
    candidate = args.onscreen_archive.resolve(strict=True)
    version, archive = checked_onscreen_archive(candidate)
    print(f"Testing exact OnScreen {version}; quietLines=false", flush=True)
engine = subprocess.check_output([BINARY, "--version"], text=True).strip()
assert engine.removeprefix("opencode v") == "2.6.7", engine
SETTLE = 5
PROBE = """import { appendFileSync } from "node:fs";
export default { id: "test.probe", async setup(ctx) {
  await ctx.experimental.push.hook("send", (event) => {
    appendFileSync(process.env.HOME + "/alerts", JSON.stringify({ at: Date.now() / 1000, chat: event.title, type: event.type, same: event.id === event.sessionID, text: event.data?.text ?? event.body, skip: event.skip, idleID: event.data?.idleMessageID, messageID: event.data?.messageID, time: event.time }) + "\\n");
  });
  appendFileSync(process.env.HOME + "/probe-setups", JSON.stringify({ directory: ctx.location.directory, settle: ctx.options.settle }) + "\\n");
} };"""


class Model(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        said = [m["content"] if isinstance(m.get("content"), str) else json.dumps(m.get("content")) for m in body["messages"] if m["role"] != "system"]
        last, tools, text = said[-1], [], "ok"
        if job := re.search(r"worker job (\S+) for (\S+) s", last): time.sleep(float(job[2])); text = f"Report of job {job[1]}."
        elif not body.get("tools"): pass
        elif "OWNER_FOLLOWUP" in last: text = "Answer for the owner."
        elif last.startswith("go "): tools = [("subagent", {"agent": "general", "description": f"Job {n}", "prompt": f"worker job {n} for {wait} s", "background": True}) for n, wait in enumerate(last.split()[1:], 1)]
        elif done := re.findall(r"Report of job (\d+)", last): text = f"News of job {done[-1]}."
        elif body["messages"][-1]["role"] == "tool": text = "Started."
        else: text = "Hello."
        delta = {"role": "assistant", "tool_calls": [{"index": n, "id": f"c{time.time_ns()}{n}", "type": "function", "function": {"name": name, "arguments": json.dumps(args)}} for n, (name, args) in enumerate(tools)]} if tools else {"role": "assistant", "content": text}
        try:
            self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
            for part, finish in [(delta, None), ({}, "tool_calls" if tools else "stop")]:
                self.wfile.write(f"data: {json.dumps({'id': 'x', 'object': 'chat.completion.chunk', 'created': 1, 'model': 'm', 'choices': [{'index': 0, 'delta': part, 'finish_reason': finish}]})}\n\n".encode())
            self.wfile.write(b"data: [DONE]\n\n")
        except OSError: pass


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True


model = Server(("127.0.0.1", 0), Model); threading.Thread(target=model.serve_forever, daemon=True).start()
with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw:
    home = Path(raw).resolve(); settings = home / ".config/opencode"; folders = [home / "one", home / "two"]; probe = home / "probe"
    expected = {"unbound-role-selector": (None, None), "unbound.onscreen": (None, None), "test.probe": (None, None)}
    if archive is not None:
        packaged = home / candidate.name
        packaged.write_bytes(archive)
        SCREEN = "file:" + str(packaged)
        expected["unbound.onscreen"] = (SCREEN, version)
    for folder in (settings, probe, *folders): folder.mkdir(parents=True)
    (probe / "index.mjs").write_text(PROBE); (probe / "package.json").write_text('{"name":"probe","version":"1.0.0","exports":{".":"./index.mjs"}}')
    # Reminders and unfinished-work notes would start turns of their own.
    def save(settle): (settings / "opencode.json").write_text(json.dumps({"model": "p/m", "plugins": [{"package": str(PLUGIN), "options": {"finish": False, "quietLines": False, "updates": {"graceSeconds": {"result": 600, "failed": 600, "stalled": 600}}}}, {"package": SCREEN, "options": {"quietLines": False, "settleMs": settle * 1000, "recheckMs": 1000, "answerMs": 500}}, {"package": str(probe), "options": {"settle": settle}}],
        "providers": {"p": {"name": "p", "package": "aisdk:@ai-sdk/openai-compatible", "settings": {"baseURL": f"http://127.0.0.1:{model.server_address[1]}/v1", "apiKey": "x"},
                            "models": {"m": {"name": "m", "capabilities": {"tools": True}, "limit": {"context": 200000, "output": 1000}}}}}}))
    save(SETTLE)
    with socket.socket() as free: free.bind(("127.0.0.1", 0)); port = free.getsockname()[1]
    (settings / "service.json").write_text(json.dumps({"password": "pw", "port": port, "hostname": "127.0.0.1"}))

    def call(method, path, body=None):
        request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(),
            headers={"Authorization": "Basic " + base64.b64encode(b"opencode:pw").decode(), "Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=60) as answer: text = answer.read()
        return json.loads(text) if text else None

    def until(check, what, seconds=40):
        end = time.time() + seconds
        while time.time() < end:
            try:
                if found := check(): return found
            except (urllib.error.URLError, ConnectionError): pass
            time.sleep(.2)
        raise AssertionError(f"{what}\n{(home / 'log').read_text()[-3000:]}")

    def start():
        process = subprocess.Popen([BINARY, "serve", "--service"], cwd=folders[0], stdout=(home / "log").open("a"), stderr=subprocess.STDOUT, env={
            "PATH": os.environ["PATH"], "HOME": str(home), "OPENCODE_PASSWORD": "pw", "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"})
        for folder in folders:
            until(lambda: runtime_matches(call("GET", f"/api/plugin?location[directory]={folder}")["data"], expected),
                  "The exact fixture plugins didn't start.")
        return process

    def alerts(chat): return [a for a in map(json.loads, (home / "alerts").read_text().splitlines()) if a["chat"] == chat] if (home / "alerts").exists() else []
    def history(id): return call("GET", f"/api/session/{id}/message?order=asc&limit=100")["data"]
    def outcome(id, text):
        rows = history(id)
        for index, message in enumerate(rows):
            if message["type"] != "assistant" or not any(part.get("text") == text for part in message["content"]):
                continue
            idle = next((row for row in rows[index + 1:] if row["type"] == "idle"), None)
            if idle and idle.get("outcome") == "succeeded":
                return (idle["id"], message["id"], idle["time"]["created"])

    def reloaded(settle):
        call("GET", f"/api/plugin?location[directory]={folders[0]}")
        return any(row == {"directory": str(folders[0]), "settle": settle}
                   for row in map(json.loads, (home / "probe-setups").read_text().splitlines()))

    def chat(title, text):
        id = call("POST", "/api/session", {"title": title, "location": {"directory": str(folders[0])}, "model": {"providerID": "p", "id": "m"}})["data"]["id"]
        call("POST", f"/api/session/{id}/prompt", {"text": text}); return id

    opencode = start(); ok = True
    def result(name, good, *facts):
        global ok; ok = ok and good; print("PASS" if good else "FAIL", name, *facts, flush=True)
    try:
        public = ec.generate_private_key(ec.SECP256R1()).public_key().public_bytes(serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)
        call("PUT", f"/api/experimental/push/device/{uuid.uuid4()}", {"callbackURL": "https://localhost:9/none", "expiresAt": int(time.time() * 1000) + 10**9, "publicKey": base64.b64encode(public).decode(), "platform": "ios", "name": "Test"})
        sent = lambda title: [a["text"] for a in alerts(title) if not a["skip"]]
        waiting = lambda id: any(id in line and "waiting, until" in line for line in (home / "log").read_text().splitlines())
        chat("Plain", "hi")
        until(lambda: sent("Plain"), "Ordinary owner reply did not reach the push chain", 5)
        result("a plain answer", sent("Plain") == ["Hello."], sent("Plain"))
        batch = chat("Batch", "go 5 12"); busy = chat("Busy", "go 4 300"); wrote = chat("Wrote", "go 3 300")
        time.sleep(12); call("POST", f"/api/session/{wrote}/prompt", {"text": "OWNER_FOLLOWUP"}); time.sleep(20)
        # Stock 2.6.7 records parent replies but does not originate parent turn pushes while a child is still active.
        result("two workers: one alert after the last report",
               outcome(batch, "Started.") and sent("Batch") == ["News of job 2."], sent("Batch"))
        result("the first report is recorded but does not alert while another worker runs",
               outcome(busy, "News of job 1.") and sent("Busy") == [], sent("Busy"))
        result("the owner reply is recorded but stock does not push it while another worker runs",
               outcome(wrote, "Answer for the owner.") and sent("Wrote") == [], sent("Wrote"))
        killed = chat("Killed", "go 3"); until(lambda: waiting(killed), "Nothing waits."); time.sleep(1)
        original_id = outcome(killed, "News of job 1.")
        result("the original report was waiting before the server stopped", original_id and sent("Killed") == [], sent("Killed"))
        opencode.send_signal(signal.SIGKILL); opencode.wait(); opencode = start(); time.sleep(SETTLE + 10)
        result("cold restart keeps the transcript and does not reissue the waiting alert",
               original_id and sent("Killed") == [] and outcome(killed, "News of job 1.") == original_id, sent("Killed"))
        saved = chat("Saved", "go 3"); until(lambda: waiting(saved), "Nothing waits."); time.sleep(1)
        original_id = outcome(saved, "News of job 1.")
        result("the original report was waiting before settings reload", original_id and sent("Saved") == [], sent("Saved"))
        save(SETTLE + 0.5)
        until(lambda: reloaded(SETTLE + 0.5), "The new probe configuration was not activated")
        time.sleep(SETTLE + 14)
        reports = [a for a in alerts("Saved") if not a["skip"] and a["text"] == "News of job 1."]
        result("settings reload sends the original native report exactly once",
               sent("Saved") == ["News of job 1."] and opencode.poll() is None
               and [(a["type"], a["same"], a["idleID"], a["messageID"], a["time"]) for a in reports]
               == [("turn", True, *original_id)], reports)
        chat("After", "hi"); time.sleep(5); result("and alerts go on", sent("After") == ["Hello."], sent("After"))
    finally:
        opencode.kill(); opencode.wait()
        if not ok: print((home / "log").read_text()[-5000:])
sys.exit(not ok)
