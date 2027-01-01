#!/usr/bin/env python3
"""Check on a stock OpenCode that main conversations and tasks each receive their own instructions exactly once.

Runs the given program with an empty home and a scripted model on this computer, so it costs nothing and touches no settings.
Usage: python3 test_stock.py <opencode program> [plugin folder]
"""
import base64, http.server, json, os, socket, socketserver, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request
from pathlib import Path

BINARY, PLUGIN = Path(sys.argv[1]).resolve(), Path(sys.argv[2] if len(sys.argv) > 2 else __file__).resolve()
PLUGIN = PLUGIN.parent if PLUGIN.is_file() else PLUGIN
GLOBAL, PROJECT = "Fixture global instructions use teal envelopes.", "Fixture project instructions use brass clips."
REQUESTS = []


class Model(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def do_POST(self):
        REQUESTS.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        for delta, end in (({"role": "assistant", "content": "Fixture receipt."}, None), ({}, "stop")):
            chunk = {"id": "x", "object": "chat.completion.chunk", "created": 1, "model": "m", "choices": [{"index": 0, "delta": delta, "finish_reason": end}]}
            self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
        self.wfile.write(b"data: [DONE]\n\n")


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True


def content(message):
    return message["content"] if isinstance(message.get("content"), str) else "\n".join(part.get("text", "") for part in message.get("content") or [])


def main():
    model = Server(("127.0.0.1", 0), Model)
    threading.Thread(target=model.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw, socket.socket() as free:
        home = Path(raw).resolve() / "home"; settings = home / ".config/opencode"; project = home / "project"
        settings.mkdir(parents=True); project.mkdir()
        (settings / "AGENTS.md").write_text(GLOBAL + "\n"); (project / "AGENTS.md").write_text(PROJECT + "\n")
        (settings / "opencode.json").write_text(json.dumps({"model": "p/m", "plugins": [{"package": str(PLUGIN)}], "providers": {"p": {
            "name": "p", "package": "aisdk:@ai-sdk/openai-compatible", "settings": {"baseURL": f"http://127.0.0.1:{model.server_address[1]}/v1", "apiKey": "x"},
            "models": {"m": {"name": "m", "limit": {"context": 100000, "output": 1000}}}}}}))
        env = {"PATH": os.environ["PATH"], "HOME": str(home), "OPENCODE_PASSWORD": "fixture", "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"}
        version = subprocess.run([BINARY, "--version"], env=env, capture_output=True, text=True, timeout=60).stdout.strip()
        free.bind(("127.0.0.1", 0)); port = free.getsockname()[1]; free.close()
        log = Path(raw) / "log"
        opencode = subprocess.Popen([BINARY, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=project, stdout=log.open("w"), stderr=subprocess.STDOUT, env=env)

        def call(method, path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(),
                headers={"Authorization": "Basic " + base64.b64encode(b"opencode:fixture").decode(), "Content-Type": "application/json"})
            with urllib.request.urlopen(request, timeout=60) as answer: text = answer.read()
            return json.loads(text) if text else None

        def until(check, what):
            for _ in range(120):
                try:
                    if found := check(): return found
                except (urllib.error.URLError, ConnectionError): pass
                time.sleep(.25)
            raise AssertionError(f"{what}\n{log.read_text()[-2000:]}")

        where = f"location[directory]={project}"
        def plugin(): return [item for item in call("GET", f"/api/plugin?{where}")["data"] if item["id"] == "unbound-role-selector" and item["state"]["status"] == "active"]
        try:
            assert len(until(plugin, "The role selector didn't start.")) == 1
            texts = call("POST", f"/api/rpc/unbound.role-selector/getInstructions?{where}", {"input": {}})["output"]
            # The plugin adds the model's own habits between its texts, so each text is looked for by its headings.
            headings = {role: [line for line in texts[role].splitlines() if line.startswith("#")] for role in ("coordinator", "worker")}
            only = {role: [line for line in lines if line not in headings["worker" if role == "coordinator" else "coordinator"]] for role, lines in headings.items()}
            assert all(only.values()), "Each role needs headings of its own."

            parent = None
            for label, role in (("main conversation", "coordinator"), ("task", "worker"), ("task of a task", "worker")):
                body = {"title": f"Fixture {label}", "model": {"providerID": "p", "id": "m"}, **({"parentID": parent} if parent else {"location": {"directory": str(project)}})}
                parent = call("POST", "/api/session", body)["data"]["id"]
                prompt = f"Send the fixture receipt for the {label}."
                call("POST", f"/api/session/{parent}/prompt", {"text": prompt})
                sent = until(lambda: [item for item in REQUESTS if item.get("tools") and prompt in content([m for m in item["messages"] if m["role"] == "user"][-1])], f"No request for the {label}.")
                system = "\n".join(content(m) for m in sent[0]["messages"] if m["role"] == "system").splitlines()
                for line in only[role]: assert system.count(line) == 1, f"{label}: {line!r} arrived {system.count(line)} times"
                for line in only["worker" if role == "coordinator" else "coordinator"]: assert line not in system, f"{label}: got {line!r} of the other role"
                for line in (GLOBAL, PROJECT): assert "\n".join(system).count(line) == 1, f"{label}: {line!r}"
                print(f"OpenCode {version}: the {label} got the {role} instructions once, and both AGENTS.md files.", flush=True)
                call("POST", f"/api/experimental/session/{parent}/wait")
        finally:
            opencode.kill(); opencode.wait()


if __name__ == "__main__":
    main()
