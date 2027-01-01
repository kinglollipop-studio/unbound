#!/usr/bin/env python3
"""What happens to work under way when stock OpenCode reloads or restarts? A scripted model; prints one JSON line per event.
Usage: restart_check.py <opencode binary> [full]    ONLY=save-plugin,reload picks events.
On 2.6.7 a settings save keeps open questions, approvals, commands and replies. A location reload cancels questions and approvals.
A plain restart stops everything for good; with `serve --service` every conversation continues and its model has to ask again."""
import base64, http.server, json, os, signal, socket, socketserver, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

BIN, FULL = sys.argv[1], "full" in sys.argv
QUESTION = {"questions": [{"question": "Red or blue?", "header": "Colour", "options": [{"label": "Red", "description": "r"}, {"label": "Blue", "description": "b"}]}]}
SHELL = {"question": None, "approval": "touch approved.txt", "command": "sleep 9; echo finished", "stream": None}


class Model(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"]))); msgs = body["messages"]
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()

        def send(delta, finish=None):
            self.wfile.write(f"data: {json.dumps({'id': 'x', 'object': 'chat.completion.chunk', 'created': 1, 'model': 'm', 'choices': [{'index': 0, 'delta': delta, 'finish_reason': finish}]})}\n\n".encode()); self.wfile.flush()
        text = lambda m: m["content"] if isinstance(m.get("content"), str) else json.dumps(m.get("content"))
        last = msgs[-1]; users = [text(m) for m in msgs if m["role"] == "user"]; kind = next((k for k in SHELL if any(f"CASE {k}" in u for u in users)), None)
        again = "restarted" in " ".join(users[-1:])
        try:
            if not body.get("tools") or not kind: send({"role": "assistant", "content": "ok"}); send({}, "stop")
            elif last["role"] == "tool": send({"role": "assistant", "content": "TOOL RESULT: " + text(last)[:300]}); send({}, "stop")
            elif kind == "stream":
                for n in range(3 if again else 20): send({"role": "assistant", "content": f"{'again' if again else 'part'}{n} "}); time.sleep(0.5)
                send({"content": "END"}); send({}, "stop")
            else:
                command = SHELL[kind]
                name, args = ("question", QUESTION) if kind == "question" else ("execute", {"code": f"return await tools.shell({json.dumps({'command': command, 'description': 'run'})})"}) if FULL else ("shell", {"command": command, "description": "run"})
                send({"role": "assistant", "tool_calls": [{"index": 0, "id": f"c{time.time_ns()}", "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}]}); send({}, "tool_calls")
            self.wfile.write(b"data: [DONE]\n\n")
        except OSError: pass


class Server(socketserver.ThreadingTCPServer): daemon_threads = True
server = Server(("127.0.0.1", 0), Model); threading.Thread(target=server.serve_forever, daemon=True).start()


def scenario(event):
    service = event.startswith("service")
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw:
        root = Path(raw).resolve(); files, home = root / "home/files", root / "home"; config = home / ".config/opencode"; config.mkdir(parents=True); files.mkdir(); (root / "tmp").mkdir()
        settings = {"model": "p/m", "experimental": {"full_codemode": FULL}, "permissions": [{"action": "shell", "resource": "touch *", "effect": "ask"}],
                    "providers": {"p": {"name": "p", "package": "aisdk:@ai-sdk/openai-compatible", "settings": {"baseURL": f"http://127.0.0.1:{server.server_address[1]}/v1", "apiKey": "x"},
                                        "models": {"m": {"name": "m", "capabilities": {"tools": True}, "limit": {"context": 200000, "output": 1000}}}}}}
        (config / "opencode.json").write_text(json.dumps(settings))
        with socket.socket() as s: s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]
        if service: (config / "service.json").write_text(json.dumps({"password": "pw", "port": port, "hostname": "127.0.0.1"}))
        def start():
            return subprocess.Popen([BIN, "serve", *(["--service"] if service else ["--hostname", "127.0.0.1", "--port", str(port)])], cwd=files, stdout=(root / "out").open("a"), stderr=subprocess.STDOUT,
                env={"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(root / "tmp"), "OPENCODE_PASSWORD": "pw", "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"})
        def call(method, path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(),
                headers={"Authorization": "Basic " + base64.b64encode(b"opencode:pw").decode(), "Content-Type": "application/json"})
            try: text = urllib.request.urlopen(request, timeout=30).read(); return json.loads(text) if text else {}
            except urllib.error.HTTPError as error: return {"error": f"{error.code} {error.read().decode()[:200]}"}
            except OSError as error: return {"error": str(error)}
        def ready():
            for _ in range(150):
                if "data" in call("GET", "/api/session?limit=1"): return
                time.sleep(0.1)
            raise SystemExit((root / "out").read_text()[-2000:])
        where = f"location[directory]={files}"
        forms = lambda: call("GET", f"/api/form?{where}").get("data", [])
        asks = lambda sid: call("GET", f"/api/session/{sid}/permission").get("data", [])
        def view(sid):
            out = []
            for m in call("GET", f"/api/session/{sid}/message").get("data", [])[::-1]:
                if m["type"] == "assistant":
                    out.append("A:" + "|".join(c.get("text", "")[-140:] if c["type"] == "text" else f"[{c.get('name')} {c.get('state', {}).get('status')} {json.dumps(c.get('state', {}).get('error', ''))[:160]}]" for c in m["content"]) + (f" ERR {json.dumps(m['error'])[:120]}" if m.get("error") else ""))
                else: out.append(m["type"] + (":" + m["text"][:60] if m.get("text") else ""))
            return out
        process = start()
        try:
            ready(); call("GET", f"/api/plugin?{where}"); time.sleep(3); ids = {}
            for kind in SHELL:
                ids[kind] = call("POST", "/api/session", {"title": kind, "location": {"directory": str(files)}})["data"]["id"]
                call("POST", f"/api/session/{ids[kind]}/prompt", {"text": f"CASE {kind}"})
            for _ in range(100):
                if forms() and asks(ids["approval"]) and any("part" in v for v in view(ids["stream"])): break
                time.sleep(0.1)
            before = (len(forms()), len(asks(ids["approval"])))
            first = {f["id"] for f in forms()}
            if event == "reload": print(event, call("POST", "/api/location/reload"), flush=True)
            elif event == "save-plugin":
                for n in (1, 2): (root / f"plug{n}").mkdir(); (root / f"plug{n}/package.json").write_text('{"name":"t","version":"%d.0.0","type":"module","exports":{".":"./index.mjs"}}' % n); (root / f"plug{n}/index.mjs").write_text('export default { id: "t.t", async setup(ctx) { await ctx.session.hook("prompt", async () => {}) } }')
                for n in (1, 2): settings["plugins"] = [f"file://{root}/plug{n}"]; (config / "opencode.json").write_text(json.dumps(settings)); time.sleep(2)
            elif event == "save": settings["username"] = "x"; (config / "opencode.json").write_text(json.dumps(settings))
            else:
                process.send_signal(signal.SIGKILL if "crash" in event else signal.SIGTERM); process.wait(60); process = start(); ready()
            time.sleep(3)
            after = (len(forms()), len(asks(ids["approval"]))); same = {f["id"] for f in forms()} == first
            answered = [call("POST", f"/api/session/{ids['question']}/form/{f['id']}/reply", {"answer": {f["fields"][0].get("key", f["fields"][0].get("id")): "Blue"}}) for f in forms()]
            allowed = [call("POST", f"/api/session/{ids['approval']}/permission/{p['id']}/reply", {"decision": "once"}) for p in asks(ids["approval"])]
            time.sleep(10)
            print(json.dumps({"event": event, "full": FULL, "open_before": before, "open_after": after, "plugin": [p for p in call("GET", f"/api/plugin?{where}").get("data", []) if p["source"].get("type") == "local"], "same_question": same, "answered": answered, "allowed": allowed, "approved_ran": (files / "approved.txt").exists(),
                              **{kind: view(sid) for kind, sid in ids.items()}}), flush=True)
        finally: process.kill(); process.wait()


with ThreadPoolExecutor() as pool: list(pool.map(scenario, os.environ.get("ONLY", "reload,save,save-plugin,crash,restart,service-crash,service-restart").split(",")))
