#!/usr/bin/env python3
"""Check Code Mode input closers with a local scripted model and isolated profiles.

Usage: python3 codemode_end_check.py <opencode program>
"""

import base64
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

BODY = '  Café ${literal}\r\nlast line  '
CASES = {
    "commented": (BODY, "// END"),
    "valid": (BODY + "\r\n// END\r\n  after the comment", "END"),
}
OFFERED = {}


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        messages = request["messages"]
        user = next((message["content"] for message in reversed(messages) if message["role"] == "user"), "")
        if isinstance(user, list):
            user = "".join(part.get("text", "") for part in user)
        tools = [item["function"]["name"] for item in request.get("tools", [])]
        delta, finish = {"role": "assistant", "content": "Fixture complete."}, "stop"
        if user in CASES and tools and not any(message["role"] == "tool" for message in messages):
            OFFERED[user] = tools
            if "execute" in tools:
                body, end = CASES[user]
                code = f"// @input: draft <<'END'\r\n{body}\r\n{end}\r\nreturn inputs.draft;\n"
                delta = {"role": "assistant", "tool_calls": [{
                    "index": 0, "id": "call_fixture", "type": "function",
                    "function": {"name": "execute", "arguments": json.dumps({"code": code})},
                }]}
                finish = "tool_calls"
        chunks = (
            {"index": 0, "delta": delta, "finish_reason": None},
            {"index": 0, "delta": {}, "finish_reason": finish},
        )
        envelope = {"id": "fixture", "object": "chat.completion.chunk", "created": 1, "model": "m"}
        stream = "".join(f"data: {json.dumps({**envelope, 'choices': [choice]})}\n\n" for choice in chunks)
        data = (stream + "data: [DONE]\n\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def check(binary, home, model_port, with_plugin):
    settings = home / ".config/opencode"
    project = home / "project"
    settings.mkdir(parents=True)
    project.mkdir()
    config = {
        "model": "fixture/m", "small_model": "fixture/m", "enabled_providers": ["fixture"],
        "autoupdate": False, "share": "disabled",
        "experimental": {"full_codemode": True, "codemode_repl": False},
        "providers": {"fixture": {
            "package": "@opencode/ai/providers/openai-compatible", "name": "Fixture",
            "settings": {"baseURL": f"http://127.0.0.1:{model_port}/v1", "apiKey": "fixture"},
            "models": {"m": {"name": "m", "capabilities": {"tools": True}, "limit": {"context": 100000, "output": 1000}}},
        }},
    }
    if with_plugin:
        options = dict.fromkeys(("ledger", "dialogue", "approvals", "memory", "senders", "places", "projects",
                                 "repositories", "pictures", "overview", "finish", "alerts"), False)
        config["plugins"] = [{"package": Path(__file__).resolve().parent.as_uri(),
                              "options": {**options, "updates": {"enabled": False}}}]
    (settings / "opencode.json").write_text(json.dumps(config))
    env = {"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(home.parent),
           "OPENCODE_PASSWORD": "fixture", "OPENCODE_DISABLE_MODELS_FETCH": "1", "OPENCODE_DISABLE_AUTOUPDATE": "1"}
    with socket.socket() as free:
        free.bind(("127.0.0.1", 0))
        port = free.getsockname()[1]
    http = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def call(method, path, body=None, timeout=60):
        request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method,
                                         data=None if body is None else json.dumps(body).encode(),
                                         headers={"Authorization": "Basic " + base64.b64encode(b"opencode:fixture").decode(),
                                                  "Content-Type": "application/json"})
        try:
            with http.open(request, timeout=timeout) as response:
                raw = response.read()
            return json.loads(raw) if raw else None
        except urllib.error.HTTPError as error:
            raise RuntimeError(f"{method} {path}: HTTP {error.code}: {error.read()!r}") from error

    with tempfile.TemporaryFile(dir=home) as output:
        server = subprocess.Popen([binary, "serve", "--hostname", "127.0.0.1", "--port", str(port)],
                                  cwd=project, env=env, stdout=output, stderr=subprocess.STDOUT)
        try:
            where = urllib.parse.urlencode({"location[directory]": str(project)})
            deadline = time.monotonic() + 30
            while True:
                try:
                    plugins = call("GET", f"/api/plugin?{where}", timeout=3)["data"]
                    active = any(p["id"] == "unbound-role-selector" and p["state"]["status"] == "active" for p in plugins)
                    if active == with_plugin:
                        break
                    detail = f"unexpected plugin status: {plugins!r}"
                except (OSError, RuntimeError) as error:
                    detail = str(error)
                if server.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError(f"OpenCode profile did not become ready: {detail}")
                time.sleep(.2)
            for case in CASES if with_plugin else ("commented",):
                OFFERED.pop(case, None)
                session = call("POST", "/api/session", {"title": case, "location": {"directory": str(project)}})["data"]["id"]
                path = f"/api/session/{session}"
                call("POST", path + "/prompt", {"text": case})
                call("POST", f"/api/experimental/session/{session}/wait")
                rows = call("GET", path + "/message")["data"]
                states = [part["state"] for row in rows if row["type"] == "assistant"
                          for part in row["content"] if part["type"] == "tool" and part["name"] == "execute"]
                if len(states) != 1:
                    raise AssertionError(f"{case}: expected one execute call, got {states!r}; offered {OFFERED.get(case)!r}; messages {rows!r}")
                state = states[0]
                actual = "".join(part["text"] for part in state.get("content", []) if part["type"] == "text")
                failed = state["status"] == "error" or state.get("metadata", {}).get("error") is True
                expected, _ = CASES[case]
                if with_plugin and (failed or state["status"] != "completed" or actual != expected):
                    raise AssertionError(f"{case}: expected {expected!r}, got {actual!r}; state {state!r}")
                expected_error = 'input block "draft" has no closing END line'
                if not with_plugin and (not failed or expected_error not in actual):
                    raise AssertionError(f"{case}: expected {expected_error!r}, got {actual!r}; state {state!r}")
        except Exception as error:
            output.seek(0)
            detail = output.read()[-4000:].decode(errors="replace").strip()
            raise RuntimeError(f"{home.name} plugin: {error}\nOpenCode output:\n{detail}") from error
        finally:
            if server.poll() is None:
                server.kill()
            server.wait()


def main(binary):
    with tempfile.TemporaryDirectory(prefix="codemode-end-") as raw:
        root = Path(raw).resolve()
        with ThreadingHTTPServer(("127.0.0.1", 0), Model) as model:
            threading.Thread(target=model.serve_forever, daemon=True).start()
            try:
                check(binary, root / "without", model.server_port, False)
                check(binary, root / "with", model.server_port, True)
            finally:
                model.shutdown()
    print("PASS: the plugin repairs the commented closer and preserves valid input text; stock rejects the malformed block")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: python3 codemode_end_check.py <opencode program>")
    try:
        main(Path(sys.argv[1]).resolve())
    except (AssertionError, OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"FAIL: {error}")
