#!/usr/bin/env python3
"""Drive one long conversation through automatic compaction on stock OpenCode with a scripted model.

Run:  python3 compaction_check.py <opencode binary> [--plugin <package dir>] [--no-plugin] [--turns N] [--restart N]
Uses a throwaway profile and folder, and no network. Prints what the model could still read word for word after
each compaction, whether the summary request could reuse the prompt cache, and how long a turn waited for a summary.
"""
import argparse, base64, json, os, re, socket, subprocess, tempfile, threading, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

WINDOW, SUMMARY_SECONDS = 100_000, 2
ASK = "summary that will be given to another agent"
UPDATE = "Update the existing checkpoint"
CHECKPOINT = "<conversation-checkpoint>"


def text_of(message):
    content = message.get("content") or ""
    return content if isinstance(content, str) else "\n".join(part.get("text", "") for part in content)


class Model(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.log = []

    def answer(self, body):
        messages = body["messages"]
        last = text_of(messages[-1])
        summary = ASK in last or UPDATE in last
        size = len(json.dumps(messages) + json.dumps(body.get("tools", []))) // 4
        if not body.get("tools") and not summary:
            return {"content": "Title"}, "stop", size
        self.log.append({"at": time.time(), "summary": summary, "body": body, "tokens": size})
        if summary:
            time.sleep(SUMMARY_SECONDS)
            return {"content": "## Objective\n- Keep the garden project going.\n\n## Next Move\n1. Continue."}, "stop", size
        if messages[-1]["role"] == "tool":
            turn = max(map(int, re.findall(r"OWNER-(\d+)-", json.dumps(messages))), default=0)
            return {"content": f"REPLY-{turn}-END Noted, and the check passed."}, "stop", size
        call = {"index": 0, "id": f"call_{len(self.log)}", "type": "function", "function": {
            "name": "shell", "arguments": json.dumps({"command": "seq 100000 102200", "description": "Check"})}}
        return {"tool_calls": [call]}, "tool_calls", size


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def handle(self):
        try: super().handle()
        except ConnectionError: pass  # A restart cuts off a running summary.

    def do_GET(self):
        self.send_response(404); self.end_headers()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        delta, finish, size = self.server.answer(body)
        self.send_response(200); self.send_header("content-type", "text/event-stream"); self.end_headers()
        usage = {"prompt_tokens": size, "completion_tokens": 50, "total_tokens": size + 50}
        for chunk in ({"choices": [{"index": 0, "delta": {"role": "assistant", **delta}, "finish_reason": None}]},
                      {"choices": [{"index": 0, "delta": {}, "finish_reason": finish}], "usage": usage}):
            self.wfile.write(f"data: {json.dumps({'id': 'x', 'object': 'chat.completion.chunk', 'model': 'm', **chunk})}\n\n".encode())
        self.wfile.write(b"data: [DONE]\n\n")


def shared(before, after):
    """Share of the summary request that repeats the start of the normal request before it, which a cache can reuse."""
    flat = lambda body: json.dumps(body.get("tools", [])) + json.dumps(body["messages"])[:-1]
    a, b = flat(before), flat(after)
    same = next((i for i, pair in enumerate(zip(a, b)) if pair[0] != pair[1]), min(len(a), len(b)))
    return round(same / len(b), 3)


def run(binary, plugin, turns, restart):
    with tempfile.TemporaryDirectory(prefix="compaction-") as folder, Model() as model:
        threading.Thread(target=model.serve_forever, daemon=True).start()
        root = Path(folder); project = root / "project"; home = root / "home"
        project.mkdir(); (home / ".config/opencode").mkdir(parents=True)
        (home / ".config/opencode/opencode.json").write_text(json.dumps({
            "share": "disabled", "autoupdate": False, "model": "fixture/m",
            "permissions": [{"action": "*", "resource": "*", "effect": "allow"}],
            "providers": {"fixture": {"package": "@opencode/ai/providers/openai-compatible", "settings": {
                "baseURL": f"http://127.0.0.1:{model.server_port}/v1", "apiKey": "fixture"},
                "models": {"m": {"name": "m", "capabilities": {"tools": True}, "limit": {"context": WINDOW, "output": 4000}}}}},
            "plugins": [f"-opencode.provider.{name}" for name in ("ollama", "lmstudio", "vllm")]
                       + ([{"package": plugin.resolve().as_uri()}] if plugin else []),
        }))
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0)); port = probe.getsockname()[1]
        env = {"PATH": os.environ["PATH"], "HOME": str(home), "OPENCODE_SERVER_PASSWORD": "fixture", "NO_PROXY": "127.0.0.1",
               "OPENCODE_FLAGS": "compaction_jobs,sqlite_fts,todo", "OPENCODE_DISABLE_MODELS_FETCH": "1"}
        log = open(root / "server.log", "w")
        start_server = lambda: subprocess.Popen([str(binary), "serve", "--port", str(port)], cwd=project, env=env, stdout=log, stderr=log)
        server = start_server()
        auth = "Basic " + base64.b64encode(b"opencode:fixture").decode()

        def call(method, path, body=None, timeout=60):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method,
                                             data=None if body is None else json.dumps(body).encode(),
                                             headers={"authorization": auth, "content-type": "application/json"})
            with urllib.request.urlopen(request, timeout=timeout) as response:
                raw = response.read()
            return json.loads(raw) if raw else {}

        def ready():
            for _ in range(150):
                try: return call("GET", "/api/session")
                except OSError: time.sleep(0.2)

        try:
            ready()
            sid = call("POST", "/api/session", {"title": "Garden", "location": {"directory": str(project)}})["data"]["id"]
            waits = []
            for turn in range(1, turns + 1):
                if turn == restart:
                    server.terminate(); server.wait(10); server = start_server(); ready()
                start = time.time()
                call("POST", f"/api/session/{sid}/prompt", {"text": f"OWNER-{turn}-END Please check bed {turn} by {turn} PM."})
                call("POST", f"/api/experimental/session/{sid}/wait")
                waits.append(time.time() - start)
                time.sleep(0.2)
            rows = []
            for after in range(0, 10_000, 200):  # Every page of the stored conversation.
                page = call("GET", f"/api/session/{sid}/message?limit=200" + (f"&cursor={cursor}" if after else ""))
                rows += page["data"]; cursor = page.get("cursor", {}).get("next")
                if not cursor: break
            return report(model.log, rows, waits, sid, turns)
        except Exception:
            print((root / "server.log").read_text()[-3000:]); raise
        finally:
            server.terminate(); server.wait(10)


def report(log, rows, waits, sid, turns):
    result = {"compactions": sum(r["type"] == "compaction" and r["status"] == "completed" for r in rows),
              "stored_messages": sum(r["type"] == "user" for r in rows), "slowest_turn_s": round(max(waits), 1),
              "median_turn_s": round(sorted(waits)[len(waits) // 2], 1)}
    primary = [entry for entry in log if not entry["summary"]]
    result["cache_reuse"] = [max(shared(p["body"], s["body"]) for p in primary if p["at"] < s["at"]) for s in log if s["summary"]]
    checkpoints, seen = [], None
    for entry in primary:
        first = next((text_of(m) for m in entry["body"]["messages"] if text_of(m).startswith(CHECKPOINT)), None)
        if first is None or first == seen: continue
        seen = first
        whole = json.dumps(entry["body"]["messages"])
        # The ledger's note quotes a message's first words on purpose.
        said = re.sub("<ledger-note>.*?</ledger-note>", "", whole)
        now = max(map(int, re.findall(r"OWNER-(\d+)-", whole)))
        lost = lambda who: [n for n in range(1, now) if f"{who}-{n}-END" not in whole]
        checkpoints.append({"turn": now, "tokens": entry["tokens"], "owner_messages_lost": lost("OWNER"), "replies_lost": lost("REPLY"),
                            "repeated": [n for n in range(1, now) if said.count(f"OWNER-{n}-END") > 1]})
    result["after_compaction"] = checkpoints
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("opencode", type=Path)
    parser.add_argument("--plugin", type=Path, default=Path(__file__).resolve().parent)
    parser.add_argument("--no-plugin", action="store_true")
    parser.add_argument("--turns", type=int, default=30)
    parser.add_argument("--restart", type=int, help="restart OpenCode before this turn")
    args = parser.parse_args()
    print(json.dumps(run(args.opencode.resolve(), None if args.no_plugin else args.plugin, args.turns, args.restart), indent=1))
