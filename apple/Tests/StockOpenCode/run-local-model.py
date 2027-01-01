#!/usr/bin/env python3
"""Isolated stock OpenCode 2.7 smoke for account-free local discovery and a first reply."""
import argparse
import base64
import contextlib
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile
import threading
import time
from urllib.parse import urlencode

class Fixture(BaseHTTPRequestHandler):
    def reply(self, value, status=200):
        data = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass

    details = {"parent_model": "", "format": "gguf", "family": "smoke", "families": ["smoke"],
               "parameter_size": "4B", "quantization_level": "Q4_K_M"}

    def do_GET(self):
        if self.path == "/ollama/api/tags":
            return self.reply({"models": [{"name": "fixture-chat", "model": "fixture-chat",
                                           "modified_at": "2026-01-01T00:00:00Z", "size": 100,
                                           "digest": "ignored", "details": self.details}]})
        if self.path == "/lmstudio/api/v1/models":
            return self.reply({"models": [{"type": "llm", "publisher": "Fixture", "key": "fixture/lm-model",
                                           "display_name": "LM Studio Fixture", "architecture": "llama",
                                           "quantization": None, "size_bytes": 1, "params_string": None,
                                           "loaded_instances": [{"id": "fixture/lm-model", "config": {"context_length": 8192}}],
                                           "max_context_length": 8192, "format": "gguf",
                                           "capabilities": {"vision": False, "trained_for_tool_use": True}}]})
        if self.path == "/omlx/v1/models":
            return self.reply({"data": [{"id": "fixture-mlx", "object": "model"}]})
        return self.reply({}, 404)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/ollama/api/show":
            return self.reply({"details": self.details, "model_info": {"smoke.context_length": 32768},
                               "capabilities": ["completion", "tools"]})
        if self.path not in ("/ollama/v1/chat/completions", "/lmstudio/v1/chat/completions", "/omlx/v1/chat/completions"):
            return self.reply({}, 404)
        self.server.received.append((self.path, body["model"]))
        def chunk(delta, finish):
            return "data: " + json.dumps({"id": "fixture-completion", "object": "chat.completion.chunk",
                                         "created": 0, "model": body["model"], "choices": [
                                             {"index": 0, "delta": delta, "finish_reason": finish}]}) + "\n\n"
        result = (chunk({"role": "assistant", "content": "Reply from the local fixture."}, None)
                  + chunk({}, "stop") + "data: [DONE]\n\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(result)))
        self.end_headers()
        self.wfile.write(result)

def wait_for(action, label):
    for _ in range(80):
        try:
            value = action()
            if value:
                return value
        except OSError:
            pass
        time.sleep(0.25)
    raise AssertionError(label)

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--opencode", type=Path, required=True, help="Path to stock OpenCode 2.7.0")
args = parser.parse_args()
with contextlib.ExitStack() as stack:
    root = Path(stack.enter_context(tempfile.TemporaryDirectory(dir=os.getenv("TMPDIR")))).resolve()
    binary = args.opencode.resolve(strict=True)
    local = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Fixture))
    local.received = []
    thread = threading.Thread(target=local.serve_forever, daemon=True)
    thread.start()
    stack.callback(local.shutdown)
    url = f"http://127.0.0.1:{local.server_port}"
    conf = root / "config" / "opencode"
    conf.mkdir(parents=True)
    project = root / "project"
    project.mkdir()
    config = conf / "opencode.json"
    config.write_text(json.dumps({"providers": {
        "ollama": {"settings": {"baseURL": url + "/ollama/v1"}},
        "lmstudio": {"settings": {"baseURL": url + "/lmstudio/v1"}},
        "vllm": {"settings": {"baseURL": url + "/missing-vllm/v1"}},
    }}))
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    # Do not inherit the caller's home, account variables, API keys or cloud model setup.
    password = secrets.token_urlsafe(32)
    env = {"PATH": "/usr/bin:/bin", "HOME": str(root), "XDG_CONFIG_HOME": str(root / "config"),
           "XDG_DATA_HOME": str(root / "data"), "XDG_STATE_HOME": str(root / "state"),
           "XDG_CACHE_HOME": str(root / "cache"), "OPENCODE_PASSWORD": password,
           "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_FREE_MODELS": "1",
           "OPENCODE_DISABLE_DEFAULT_PLUGINS": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1",
           "OPENCODE_DISABLE_CLAUDE_CODE": "1"}
    log = stack.enter_context((root / "server.log").open("w+"))
    process = subprocess.Popen([binary, "serve", "--hostname", "127.0.0.1", "--port", str(port),
                                "--log-level", "debug", "--print-logs"], cwd=project, env=env, stdout=log, stderr=log)
    def stop():
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(4)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
    stack.callback(stop)
    auth = "Basic " + base64.b64encode(f"opencode:{password}".encode()).decode()
    def request(path, body=None, method=None, directory=project, params=None, content_type="application/json"):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=8)
        query = {"location[directory]": str(directory)} if directory else {}
        query.update(params or {})
        headers = {"Authorization": auth}
        if body is not None:
            headers["Content-Type"] = content_type
        try:
            conn.request(method or ("POST" if body is not None else "GET"), path + ("?" + urlencode(query) if query else ""), body, headers)
            response = conn.getresponse()
            raw = response.read()
            if path == "/api/info" and response.status == 503:
                return {}  # The listener can open before OpenCode is ready.
            assert response.status < 300, (path, response.status, raw[:400])
            return json.loads(raw) if raw else {}
        finally:
            conn.close()
    def options():
        models = request("/api/model")
        assert models["location"]["directory"] == str(project)
        return {(item["providerID"], item["id"]) for item in models["data"] if item["enabled"]}
    try:
        assert wait_for(lambda: request("/api/info", directory=None), "OpenCode didn't start")["version"] == "2.7.0"
        wait_for(lambda: ("ollama", "fixture-chat") in options(), "stock Ollama discovery didn't find fixture-chat")
        wait_for(lambda: ("lmstudio", "fixture/lm-model") in options(), "stock LM Studio discovery didn't find its fixture")
        assert not any(x[0] in ("vllm", "claude-agent", "openai") for x in options())
        cfg = json.loads(config.read_text())
        cfg["providers"]["omlx"] = {
            "name": "oMLX", "package": "@opencode/ai/providers/openai-compatible",
            "settings": {"baseURL": url + "/omlx/v1"}, "discovery": {"format": "openai"}}
        request("/api/experimental/fs/write", json.dumps(cfg).encode(), directory=conf,
                params={"path": "opencode.json"}, content_type="application/octet-stream")
        assert json.loads(config.read_text()) == cfg
        wait_for(lambda: ("omlx", "fixture-mlx") in options(), "stock OpenAI discovery didn't find fixture-mlx after live edit")
        providers = request("/api/provider")["data"]
        assert {p["id"]: p["settings"]["baseURL"] for p in providers if p["id"] in ("omlx", "ollama", "lmstudio")
                and p["activation"] == "enabled"} == {"ollama": url + "/ollama/v1", "omlx": url + "/omlx/v1", "lmstudio": url + "/lmstudio/v1"}
        for provider, model in (("ollama", "fixture-chat"), ("lmstudio", "fixture/lm-model"), ("omlx", "fixture-mlx")):
            session = request("/api/session", json.dumps({"directory": str(project), "title": "Account-free fixture"}))
            session = session.get("data", session)
            route = "/api/session/" + session["id"]
            request(route + "/model", json.dumps({"model": {"providerID": provider, "id": model}}))
            saved = request(route)
            assert saved.get("data", saved)["model"]["providerID"] == provider
            request(route + "/prompt", json.dumps({"text": "Say hello from the local model."}))
            wait_for(lambda: (f"/{provider}/v1/chat/completions", model) in local.received,
                     "first prompt didn't reach the explicitly selected fixture")
            wait_for(lambda: "Reply from the local fixture." in json.dumps(request(route + "/message")),
                     "selected local model did not reply")
        print("PASS: stock Ollama, LM Studio and oMLX discovery; unreachable provider excluded; native config edit confirmed; each selected model replied.")
    except Exception:
        log.seek(0)
        for line in log:
            if any(word in line for word in ("WARN", "ERROR")):
                print(line.strip())
        raise
