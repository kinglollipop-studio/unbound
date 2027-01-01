#!/usr/bin/env python3
"""Does a question card that was held back still open when stock OpenCode restarts right after the refusal? A scripted model.
Usage: overview_restart_check.py <opencode binary> <this package's folder>    Prints one JSON line for each kind of stop."""
import base64, http.server, json, os, signal, socket, socketserver, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

BIN, PLUGIN = sys.argv[1:3]
QUESTION = {"questions": [{"question": "Red or blue?", "header": "Colour", "options": [{"label": "Red", "description": "r"}, {"label": "Blue", "description": "b"}]}]}
refused = {}


class Model(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        said = [message.get("content") if isinstance(message.get("content"), str) else json.dumps(message.get("content")) for message in body["messages"] if message["role"] != "system"]
        last, everything, case = said[-1], " ".join(said), self.path.split("/")[1]
        tools, text = [], "ok"
        if "worker job" in last: time.sleep(1 if "job 1" in last else 3); text = "Report."
        elif not body.get("tools"): pass
        elif "<open-card>" in last: tools = [("question", QUESTION)]
        elif "card isn't open yet" in last:
            refused[case] = refused.get(case, 0) + 1; time.sleep(4); text = "All is done and I need the colour from you. " * 5
        elif everything.count('state="completed"') + everything.count('state=\\"completed') >= 2 and "card isn't open yet" not in everything: tools = [("question", QUESTION)]
        elif last == "go": tools = [("subagent", {"agent": "general", "description": f"Job {n}", "prompt": f"worker job {n}", "background": True}) for n in (1, 2)]
        delta = {"role": "assistant", "tool_calls": [{"index": n, "id": f"c{time.time_ns()}{n}", "type": "function", "function": {"name": name, "arguments": json.dumps(args)}} for n, (name, args) in enumerate(tools)]} if tools else {"role": "assistant", "content": text}
        try:
            self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
            for part, finish in [(delta, None), ({}, "tool_calls" if tools else "stop")]:
                self.wfile.write(f"data: {json.dumps({'id': 'x', 'object': 'chat.completion.chunk', 'created': 1, 'model': 'm', 'choices': [{'index': 0, 'delta': part, 'finish_reason': finish}]})}\n\n".encode())
            self.wfile.write(b"data: [DONE]\n\n")
        except OSError: pass


class Server(socketserver.ThreadingTCPServer): daemon_threads = True
server = Server(("127.0.0.1", 0), Model); threading.Thread(target=server.serve_forever, daemon=True).start()


def scenario(case):
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw:
        root = Path(raw).resolve(); home = root / "home"; files = home / "files"; config = home / ".config/opencode"; config.mkdir(parents=True); files.mkdir(); (root / "tmp").mkdir()
        (config / "opencode.json").write_text(json.dumps({"model": "p/m", "plugins": [{"package": PLUGIN, "options": {}}], "providers": {"p": {"name": "p", "package": "aisdk:@ai-sdk/openai-compatible",
            "settings": {"baseURL": f"http://127.0.0.1:{server.server_address[1]}/{case}/v1", "apiKey": "x"}, "models": {"m": {"name": "m", "capabilities": {"tools": True}, "limit": {"context": 200000, "output": 1000}}}}}}))
        with socket.socket() as s: s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]
        (config / "service.json").write_text(json.dumps({"password": "pw", "port": port, "hostname": "127.0.0.1"}))

        def call(method, path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(),
                headers={"Authorization": "Basic " + base64.b64encode(b"opencode:pw").decode(), "Content-Type": "application/json"})
            try: text = urllib.request.urlopen(request, timeout=30).read(); return json.loads(text) if text else {}
            except OSError as error: return {"error": str(error)}

        def until(check, seconds=30):
            end = time.time() + seconds
            while not check() and time.time() < end: time.sleep(0.1)
            return bool(check())

        def start():
            process = subprocess.Popen([BIN, "serve", "--service"], cwd=files, stdout=(root / "out").open("a"), stderr=subprocess.STDOUT,
                env={"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(root / "tmp"), "OPENCODE_PASSWORD": "pw", "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"})
            until(lambda: "data" in call("GET", "/api/session?limit=1")); return process

        where = f"location[directory]={files}"
        process = start()
        try:
            until(lambda: call("GET", f"/api/agent?{where}").get("data")); time.sleep(2)
            chat = call("POST", "/api/session", {"title": "Main", "location": {"directory": str(files)}, "model": {"providerID": "p", "id": "m"}})["data"]["id"]
            call("POST", f"/api/session/{chat}/prompt", {"text": "go"})
            held = until(lambda: refused.get(case))
            if case != "none":
                time.sleep(1); process.send_signal(signal.SIGKILL if case == "crash" else signal.SIGTERM); process.wait(60); process = start()
            opened = until(lambda: call("GET", f"/api/form?{where}").get("data"))
            time.sleep(2)
            messages = call("GET", f"/api/session/{chat}/message").get("data", [])
            print(json.dumps({"stop": case, "held": held, "card_open": opened, "cards": len(call("GET", f"/api/form?{where}").get("data", [])), "asked_for_card": sum("<open-card>" in (m.get("text") or "") for m in messages),
                              "log": [line[:200] for line in (root / "out").read_text().splitlines() if "unbound" in line and "checker" not in line][-3:]}), flush=True)
        finally: process.kill(); process.wait()


with ThreadPoolExecutor() as pool: list(pool.map(scenario, ("none", "restart", "crash")))
