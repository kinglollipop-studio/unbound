#!/usr/bin/env python3
"""Check on a stock OpenCode that a reply sent while a worker still runs alerts the phone: at once for the owner's message,
grouped for task news, once for a reply that comes just as the wait ends, and also when the server is killed meanwhile.

Uses an empty home, a scripted model and a made-up phone on this computer. The ten minutes are 10 seconds here.
Usage: python3 alerts_check.py <opencode program> <on-screen plugin folder> [plugin folder]"""
import base64, http.server, json, os, re, signal, socket, socketserver, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request, uuid
from pathlib import Path
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec

BINARY, SCREEN, PLUGIN = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(sys.argv[3] if len(sys.argv) > 3 else Path(__file__).parent).resolve()
GROUP = 10
PROBE = """import { appendFileSync } from "node:fs";
export default { id: "test.probe", setup: (ctx) => ctx.experimental.push.hook("send", (event) => {
  appendFileSync(process.env.HOME + "/alerts", JSON.stringify({ at: Date.now() / 1000, chat: event.title, type: event.type, same: event.id === event.sessionID, text: event.data?.text ?? event.body, skip: event.skip }) + "\\n");
}) };"""


class Model(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        said = [m["content"] if isinstance(m.get("content"), str) else json.dumps(m.get("content")) for m in body["messages"] if m["role"] != "system"]
        last, tools, text = said[-1], [], "ok"
        if job := re.search(r"worker job (\S+) for (\S+) s", last): time.sleep(float(job[2])); text = f"Report of job {job[1]}."
        elif not body.get("tools"): pass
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
    for folder in (settings, probe, *folders): folder.mkdir(parents=True)
    (probe / "index.mjs").write_text(PROBE); (probe / "package.json").write_text('{"name":"probe","version":"1.0.0","exports":{".":"./index.mjs"}}')
    # Reminders and unfinished-work notes would start turns of their own.
    # Test Role's grouping clock. OnScreen's independent news filter waits for all workers
    # to finish, but these scenarios deliberately leave a worker running for five minutes.
    (settings / "opencode.json").write_text(json.dumps({"model": "p/m", "plugins": [{"package": str(PLUGIN), "options": {"alerts": {"everyMinutes": GROUP / 60}, "finish": False, "updates": {"graceSeconds": {"result": 600, "failed": 600, "stalled": 600}}}}, {"package": str(SCREEN), "options": {"newsOnly": False}}, {"package": str(probe)}],
        "providers": {"p": {"name": "p", "package": "aisdk:@ai-sdk/openai-compatible", "settings": {"baseURL": f"http://127.0.0.1:{model.server_address[1]}/v1", "apiKey": "x"},
                            "models": {"m": {"name": "m", "capabilities": {"tools": True}, "limit": {"context": 200000, "output": 1000}}}}}}))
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
            until(lambda: {"unbound-role-selector", "test.probe"} <= {p["id"] for p in call("GET", f"/api/plugin?location[directory]={folder}")["data"] if p["state"]["status"] == "active"}, "The plugins didn't start.")
        return process

    def alerts(chat): return [a for a in map(json.loads, (home / "alerts").read_text().splitlines()) if a["chat"] == chat] if (home / "alerts").exists() else []
    def texts(chat): return [a["text"] for a in alerts(chat)]
    def chat(title, text):
        id = call("POST", "/api/session", {"title": title, "location": {"directory": str(folders[0])}, "model": {"providerID": "p", "id": "m"}})["data"]["id"]
        call("POST", f"/api/session/{id}/prompt", {"text": text}); return id

    opencode = start(); ok = True
    def result(name, good, *facts):
        global ok; ok = ok and good; print("PASS" if good else "FAIL", name, *facts, flush=True)
    try:
        public = ec.generate_private_key(ec.SECP256R1()).public_key().public_bytes(serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)
        call("PUT", f"/api/experimental/push/device/{uuid.uuid4()}", {"callbackURL": "https://localhost:9/none", "expiresAt": int(time.time() * 1000) + 10**9, "publicKey": base64.b64encode(public).decode(), "platform": "ios", "name": "Test"})
        # The first alert comes about 3 seconds after the start, so the wait ends about 13 seconds after it.
        moments = {f"Edge {wait}": wait for wait in (8.5, 9.5, 10, 10.5, 11, 11.5, 12, 13)}
        chat("Plain", "hi"); group = chat("Group", "go 5 7 300"); view = chat("View", "go 4 300"); wrote = chat("Wrote", "go 4 300")
        for title, wait in moments.items(): chat(title, f"go 4 {wait} 300")
        time.sleep(10)
        call("POST", f"/api/session/{view}/view", {"idle": call("GET", f"/api/session/{view}")["data"]["time"]["idle"]})
        call("POST", f"/api/session/{wrote}/prompt", {"text": "And now?"})
        time.sleep(18)
        result("OpenCode's own alert stays alone", [(a["type"], a["text"]) for a in alerts("Plain")] == [("turn", "Hello.")], texts("Plain"))
        gap = alerts("Group")[1]["at"] - alerts("Group")[0]["at"] if len(alerts("Group")) > 1 else 0
        result("own message at once, then one for two news", texts("Group") == ["Started.", "News of job 2."] and GROUP - 1 < gap < GROUP + 3 and all(a["same"] and a["type"] == "plugin" for a in alerts("Group")), texts("Group"), f"{gap:.1f} s apart")
        result("viewed", texts("View") == ["Started."], texts("View"))
        result("the owner wrote", texts("Wrote") == ["Started.", "Hello."], texts("Wrote"))
        for title in moments:
            found = texts(title); result(title, len(found) == len(set(found)) and found[0] == "Started." and found[-1] == "News of job 2." and len(found) <= 3, found)
        chat("Killed", "go 4 300"); until(lambda: "grouped" in (home / "log").read_text().splitlines()[-1], "Nothing waits."); time.sleep(1)
        before = texts("Killed"); opencode.send_signal(signal.SIGKILL); opencode.wait(); opencode = start(); time.sleep(GROUP + 8)
        found = texts("Killed"); result("killed while it waits", before == ["Started."] and found[1:] and len(found) == len(set(found)), found)
    finally:
        opencode.kill(); opencode.wait()
        if not ok: print((home / "log").read_text()[-5000:])
sys.exit(not ok)
