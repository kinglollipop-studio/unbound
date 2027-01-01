#!/usr/bin/env python3
"""Runs Hindsight's plugin on stock OpenCode 2.6.7, once by itself and once through this plugin, against a fake Hindsight and a scripted model."""
import argparse, base64, json, os, socket, subprocess, tempfile, threading, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
args = argparse.ArgumentParser(description=__doc__)
args.add_argument("--binary", required=True)
args.add_argument("--hindsight", required=True, type=lambda path: Path(path).resolve())
args = args.parse_args()
saved, asked, seen = {}, [], []


def text(message):
    content = message.get("content") or ""
    return content if isinstance(content, str) else "\n".join(part.get("text", "") for part in content)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def answer(self, body, kind="application/json"):
        self.send_response(200); self.send_header("content-type", kind); self.end_headers(); self.wfile.write(body.encode())

    def do_GET(self): self.answer('{"items":[],"banks":[],"results":[],"version":"0.10.1"}')
    do_PATCH = do_PUT = do_DELETE = do_GET

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"] or 0)) or "{}")
        if "/chat/completions" in self.path: return self.model(body)
        if self.path.endswith("/memories"):
            for item in body["items"]: saved.setdefault(item["document_id"], []).append(item)
        # Newer Hindsight servers take a conversation here, a few turns at a time.
        elif "/sessions/" in self.path: saved.setdefault(self.path, []).append(body)
        if "/recall" in self.path:
            asked.append(body); return self.answer('{"results":[{"id":"1","text":"The shed key is blue","type":"world"}]}')
        self.answer('{"operation_id":"op"}')

    def model(self, body):
        messages = body["messages"]; last = messages[-1]; seen.append(json.dumps(messages))
        user = next((text(one) for one in reversed(messages) if one["role"] == "user" and "PLEASE" in text(one)), "")
        tool = lambda name, **given: {"content": "On it.", "tool_calls": [{"index": 0, "id": f"call_{len(seen)}", "type": "function", "function": {"name": name, "arguments": json.dumps(given)}}]}
        if not body.get("tools"): delta = {"content": "Title"}
        elif last["role"] == "tool": delta = {"content": "WORKER-REPORT the shed costs 12" if "PLEASE count" in user else "MAIN-REPLY done"}
        elif "PLEASE count" in user: delta = tool("bash", command="echo WORKER-STEP", description="Count")
        elif "PLEASE hand" in user: delta = tool("subagent", agent="general", description="Shed", prompt="PLEASE count the shed prices")
        elif "PLEASE run" in user: delta = tool("bash", command="echo MAIN-STEP", description="Run")
        else: delta = {"content": "MAIN-REPLY done"}
        chunks = [{"delta": {"role": "assistant", **delta}, "finish_reason": None}, {"delta": {}, "finish_reason": "tool_calls" if "tool_calls" in delta else "stop"}]
        self.answer("".join("data: " + json.dumps({"id": "x", "object": "chat.completion.chunk", "model": "m", "choices": [{"index": 0, **chunk}]}) + "\n\n" for chunk in chunks) + "data: [DONE]\n\n", "text/event-stream")


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler); server.daemon_threads = True
threading.Thread(target=server.serve_forever, daemon=True).start()
fake = f"http://127.0.0.1:{server.server_port}"


def run(plugin):
    saved.clear(); asked.clear(); seen.clear()
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
        home, project = Path(folder, "home"), Path(folder, "project"); project.mkdir(); (home / ".config/opencode").mkdir(parents=True)
        for command in (["init", "-q"], ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "Start"]): subprocess.run(["git", "-C", project, *command], check=True)
        (home / ".config/opencode/opencode.json").write_text(json.dumps({
            "share": "disabled", "autoupdate": False, "model": "fixture/m", "permissions": [{"action": "*", "resource": "*", "effect": "allow"}],
            "providers": {"fixture": {"package": "@opencode/ai/providers/openai-compatible", "settings": {"baseURL": fake + "/v1", "apiKey": "x"},
                                      "models": {"m": {"name": "m", "capabilities": {"tools": True}, "limit": {"context": 100000, "output": 4000}}}}},
            "plugins": ["-opencode.provider.ollama", "-opencode.provider.lmstudio", "-opencode.provider.vllm", plugin]}))
        with socket.socket() as probe: probe.bind(("127.0.0.1", 0)); port = probe.getsockname()[1]
        env = {"PATH": os.environ["PATH"], "HOME": str(home), "OPENCODE_SERVER_PASSWORD": "x", "NO_PROXY": "127.0.0.1", "OPENCODE_DISABLE_MODELS_FETCH": "1",
               "HINDSIGHT_API_URL": fake, "HINDSIGHT_AUTO_INJECT": "recall", "HINDSIGHT_GIT_INGEST": "false", "HINDSIGHT_AUTO_UPDATE": "false"}
        log = open(Path(folder, "log"), "w")
        process = subprocess.Popen([args.binary, "serve", "--port", str(port)], cwd=project, env=env, stdout=log, stderr=log)

        def call(method, path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(),
                                             headers={"authorization": "Basic " + base64.b64encode(b"opencode:x").decode(), "content-type": "application/json"})
            with urllib.request.urlopen(request, timeout=60) as response: raw = response.read()
            return json.loads(raw) if raw else {}
        try:
            for _ in range(150):
                try: call("GET", "/api/session"); break
                except OSError: time.sleep(.2)
            main = call("POST", "/api/session", {"title": "Main", "location": {"directory": str(project)}})["data"]["id"]
            for words in ("PLEASE hand it out", "PLEASE run it"):
                call("POST", f"/api/session/{main}/prompt", {"text": words}); call("POST", f"/api/experimental/session/{main}/wait")
            workers = [one["id"] for one in call("GET", f"/api/session?parentID={main}")["data"] if one.get("parentID") == main]
            assert len(workers) == 1, workers
            find = lambda session: next((json.dumps(items) for name, items in saved.items() if session in name), "")
            for _ in range(40):
                if "MAIN-STEP" in find(main): break
                time.sleep(.25)
            time.sleep(2)
            alone = find(workers[0])
            call("POST", f"/api/session/{workers[0]}/prompt", {"text": "PLEASE use blue", "metadata": {"unbound.owner": True}}); call("POST", f"/api/experimental/session/{workers[0]}/wait")
            time.sleep(1)
            return find(main), alone, find(workers[0]), bool(asked) and any("shed key is blue" in one for one in seen)
        except Exception:
            print(Path(folder, "log").read_text()[-3000:]); raise
        finally:
            process.terminate(); process.wait(15)


runs = {"Hindsight alone": run({"package": args.hindsight.as_uri()}), "through this plugin": run({"package": HERE.as_uri(), "options": {"package": str(args.hindsight)}})}
for name, (main, worker, visited, recalled) in runs.items():
    print(f"{name}: main {len(main)} characters, worker {len(worker)}, worker the owner wrote to {len(visited)}")
    assert "PLEASE hand" in main and "MAIN-STEP" in main and "MAIN-REPLY" in main, main
    assert "PLEASE use blue" in visited and "WORKER-REPORT" in visited, visited
    assert recalled, "what Hindsight remembers didn't reach the model"
(main, worker, *_), (our_main, our_worker, our_visited, _) = runs.values()
# The reasons for this plugin: Hindsight saves the worker, and its report is missing in the main conversation's copy.
assert "WORKER-STEP" in worker and "WORKER-REPORT" not in main, (worker, main)
assert not our_worker and "Report from a worker" in our_main and "WORKER-REPORT" in our_main and "background-result" not in our_main, (our_worker, our_main)
assert "WORKER-STEP" not in our_visited, our_visited
print("ok")
