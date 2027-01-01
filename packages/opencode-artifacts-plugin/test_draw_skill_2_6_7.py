#!/usr/bin/env python3
"""Installs the built package in stock OpenCode 2.6.7 and checks what a model learns about drawing in replies."""
import base64, http.server, json, os, runpy, socket, socketserver, subprocess, sys, tempfile, threading, time, urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
PACKAGE = runpy.run_path(str(HERE / "test_stock_opencode_2_6_7.py"))
SAYS = "Show a small chart, drawing or interactive piece inside a reply."


def main(opencode):
    asked = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_): pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["content-length"])))
            asked.append(body)
            tools = {tool["function"]["name"] for tool in body.get("tools", [])}
            if "skill" in tools and body["messages"][-1]["role"] != "tool":
                call = {"index": 0, "id": "call_1", "type": "function", "function": {"name": "skill", "arguments": json.dumps({"id": "unbound.draw"})}}
                chunks = ({"delta": {"role": "assistant", "tool_calls": [call]}, "finish_reason": None}, {"delta": {}, "finish_reason": "tool_calls"})
            else:
                chunks = ({"delta": {"role": "assistant", "content": "Fine"}, "finish_reason": None}, {"delta": {}, "finish_reason": "stop"})
            data = "".join("data: " + json.dumps({"id": "x", "object": "chat.completion.chunk", "created": 1, "model": "m", "choices": [{"index": 0, **chunk}]}) + "\n\n" for chunk in chunks) + "data: [DONE]\n\n"
            self.send_response(200); self.send_header("content-type", "text/event-stream"); self.end_headers(); self.wfile.write(data.encode())

    class Server(socketserver.ThreadingTCPServer): daemon_threads = True
    server = Server(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw:
        root = Path(raw).resolve(); home, folder = root / "home", root / "project"
        for path in (folder, home / ".config/opencode", root / "tmp"): path.mkdir(parents=True)
        archive = root / f"unbound-opencode-artifacts-{PACKAGE['PKG_VERSION']}.tgz"
        PACKAGE["build_and_verify_tarball"](HERE, archive)
        model = {"package": "@opencode/ai/providers/openai-compatible", "settings": {"baseURL": f"http://127.0.0.1:{server.server_address[1]}/v1", "apiKey": "fixture"},
                 "models": {"m": {"name": "Fixture", "capabilities": {"tools": True}}}}
        (home / ".config/opencode/opencode.json").write_text(json.dumps({"plugins": [f"file:{archive}"], "model": "fixture/m", "providers": {"fixture": model}}))
        with socket.socket() as s: s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]
        env = {"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(root / "tmp"), "OPENCODE_PASSWORD": "fixture-only", "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"}
        auth = "Basic " + base64.b64encode(b"opencode:fixture-only").decode()

        def call(method, path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", None if body is None else json.dumps(body).encode(), {"authorization": auth, "content-type": "application/json"}, method=method)
            with urllib.request.urlopen(request, timeout=20) as reply: return json.loads(reply.read() or b"null")

        def until(test, seconds=40):
            end = time.time() + seconds
            while time.time() < end:
                try:
                    if value := test(): return value
                except OSError: pass
                time.sleep(0.2)
            raise AssertionError("Timed out.\n" + (root / "out").read_text()[-3000:])

        with (root / "out").open("w") as out:
            process = subprocess.Popen([opencode, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=folder, env=env, stdout=out, stderr=subprocess.STDOUT)
        try:
            place = f"location%5Bdirectory%5D={folder}"
            skills = until(lambda: {row["id"]: row for row in call("GET", f"/api/skill?{place}")["data"] if row["id"].startswith("unbound.")})
            assert set(skills) == {"unbound.make", "unbound.draw", "unbound.animate"}, skills.keys()
            assert (Path(skills["unbound.animate"]["path"]).parent / "render.mjs").is_file(), "The video skill came without its script."
            session = call("POST", "/api/session", {"location": {"directory": str(folder)}})["data"]["id"]
            call("POST", f"/api/session/{session}/prompt", {"text": "Would a counter fit?"})
            result = until(lambda: next((m for body in asked for m in body["messages"] if m["role"] == "tool"), None))
            first = json.dumps(next(body for body in asked if body.get("tools")))
            assert SAYS in first, "The model isn't told that it can draw."
            assert "An HTML file in the project is not an artifact" in first, "The model isn't told how artifacts are made."
            assert "html visual" in json.dumps(result), f"The skill didn't open: {json.dumps(result)[:600]}"
            assert "not to stand in for an artifact or show review captures" in json.dumps(result)
        finally:
            process.terminate(); process.wait(10)
    print("PASS: the model is told it can draw, and the skill opens.")


if __name__ == "__main__":
    main(sys.argv[1])
