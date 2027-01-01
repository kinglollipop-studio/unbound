#!/usr/bin/env python3
"""Check on a stock OpenCode that a conversation whose turns keep failing alerts the phone once, not for every repeated reminder.

Uses an empty home, a scripted model and a made-up phone on this computer. Usage: python3 updates_alerts_check.py <opencode program> [plugin folder]
"""
import base64, http.server, json, os, socket, socketserver, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request, uuid
from pathlib import Path
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec

BINARY, PLUGIN = Path(sys.argv[1]).resolve(), Path(sys.argv[2] if len(sys.argv) > 2 else Path(__file__).parent).resolve()
FAILED = []
# Runs after the role plugin and writes down what it left of each alert.
PROBE = """import { appendFileSync } from "node:fs";
export default { id: "test.probe", setup: (ctx) => ctx.experimental.push.hook("send", (event) => {
  appendFileSync(process.env.HOME + "/alerts", JSON.stringify([event.type, event.data?.outcome ?? event.body, event.skip]) + "\\n"); event.skip = true;
}) };"""


class Model(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        said = json.dumps([m for m in body["messages"] if m["role"] == "user"][-1:])
        if body.get("tools") and "worker job" not in said:
            FAILED.append("<task-updates>" in said)
            self.send_response(400); self.end_headers(); self.wfile.write(b'{"error":{"message":"bad"}}'); return
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        for delta, end in (({"role": "assistant", "content": "Harbor report."}, None), ({}, "stop")):
            self.wfile.write(("data: " + json.dumps({"id": "x", "object": "chat.completion.chunk", "created": 1, "model": "m", "choices": [{"index": 0, "delta": delta, "finish_reason": end}]}) + "\n\n").encode())
        self.wfile.write(b"data: [DONE]\n\n")


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True


model = Server(("127.0.0.1", 0), Model)
threading.Thread(target=model.serve_forever, daemon=True).start()
with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw, socket.socket() as free:
    home = Path(raw).resolve(); settings = home / ".config/opencode"; project = home / "project"; probe = home / "probe"
    for folder in (settings, project, probe): folder.mkdir(parents=True)
    (probe / "index.mjs").write_text(PROBE); (probe / "package.json").write_text('{"name":"probe","version":"1.0.0","exports":{".":"./index.mjs"}}')
    (settings / "opencode.json").write_text(json.dumps({"model": "p/m", "plugins": [
        {"package": str(PLUGIN), "options": {"updates": {"graceSeconds": {"needs_you": 1, "failed": 1, "stalled": 1, "result": 1}}}}, {"package": str(probe)}],
        "providers": {"p": {"name": "p", "package": "aisdk:@ai-sdk/openai-compatible", "settings": {"baseURL": f"http://127.0.0.1:{model.server_address[1]}/v1", "apiKey": "x"},
                            "models": {"m": {"name": "m", "limit": {"context": 100000, "output": 1000}}}}}}))
    free.bind(("127.0.0.1", 0)); port = free.getsockname()[1]; free.close()
    opencode = subprocess.Popen([BINARY, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=project, stdout=(home / "log").open("w"), stderr=subprocess.STDOUT, env={
        "PATH": os.environ["PATH"], "HOME": str(home), "OPENCODE_PASSWORD": "pw", "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"})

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
            time.sleep(.25)
        raise AssertionError(f"{what}\n{(home / 'log').read_text()[-2000:]}")

    def alerts(): return [json.loads(line) for line in (home / "alerts").read_text().splitlines()] if (home / "alerts").exists() else []

    try:
        until(lambda: {"unbound-role-selector", "test.probe"} <= {p["id"] for p in call("GET", f"/api/plugin?location[directory]={project}")["data"] if p["state"]["status"] == "active"}, "The plugins didn't start.")
        public = ec.generate_private_key(ec.SECP256R1()).public_key().public_bytes(serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)
        call("PUT", f"/api/experimental/push/device/{uuid.uuid4()}", {"callbackURL": "https://localhost:9/none", "expiresAt": int(time.time() * 1000) + 10**9, "publicKey": base64.b64encode(public).decode(), "platform": "ios", "name": "Test"})
        new = lambda **fields: call("POST", "/api/session", {"location": {"directory": str(project)}, "model": {"providerID": "p", "id": "m"}, **fields})["data"]["id"]
        main = new(title="Main")
        call("POST", f"/api/session/{main}/prompt", {"text": "hi"}); until(lambda: len(alerts()) == 1, "The first failure sent no alert.")
        call("POST", f"/api/session/{new(parentID=main, title='Harbor check', agent='general')}/prompt", {"text": "worker job"})
        until(lambda: len(alerts()) == 2, "The failed turn for the worker's report sent no alert.")
        until(lambda: sum(FAILED) >= 4, "The reminder wasn't repeated three times."); time.sleep(3)
        repeated = alerts()[2:]
        call("POST", f"/api/session/{main}/prompt", {"text": "Any news?"}); until(lambda: len(alerts()) > 2 + len(repeated), "The owner's next message sent no alert.")
        print("a message and a report that failed:", alerts()[:2], "\nrepeated reminders:", repeated, "\nthe owner's next message:", alerts()[-1])
        failed = [item for item in repeated if item[:2] == ["turn", "failed"]]
        assert not any(item[2] for item in alerts()[:2]) and len(failed) >= 4 and all(item[2] for item in failed) and not alerts()[-1][2], "Wrong alerts."
        print("One alert for each new failure and none for the repeats.")
    finally:
        opencode.kill(); opencode.wait()
