#!/usr/bin/env python3
"""Runs the example check from the tool's own description on stock OpenCode, with a made-up website and scripted models.

    python3 -B test_checks.py --opencode /path/to/opencode
"""
import argparse, base64, http.server, json, os, socket, socketserver, subprocess, sys, tempfile, threading, time
import urllib.error, urllib.request
from pathlib import Path

from test_background_2_6_6 import _ready, check, wait

HERE = Path(__file__).resolve().parent


class World:
    """One small server: the website, the owner's own model (muse) and the conversation's model (main)."""
    def __init__(self):
        self.page, self.loaded, self.calls, owner = "<style>x{}</style><p>Version 1</p>\n<i>Visitors: 10", True, [], self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def reply(self, kind, body):
                self.send_response(200); self.send_header("Content-Type", kind); self.end_headers(); self.wfile.write(body.encode())
            def do_GET(self):
                if self.path == "/news": return self.reply("text/plain", owner.page)
                self.reply("application/json", json.dumps({"models": [{"id": "muse", "loaded": owner.loaded}]}))
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                last = json.dumps(next(m["content"] for m in reversed(body["messages"]) if m["role"] == "user"))
                owner.calls.append((body["model"], last)); text = "Version 2 is out."
                if "how do I schedule" in last and body["messages"][-1]["role"] == "user":
                    call = {"tool_calls": [{"index": 0, "id": "call_1", "type": "function", "function": {"name": "execute", "arguments": json.dumps({"code": 'return await search({ namespace: "automation" })'})}}]}
                    return self.reply("text/event-stream", "".join(f"data: {json.dumps({'id': 'x', 'object': 'chat.completion.chunk', 'created': 1, 'model': 'm', 'choices': [{'index': 0, **c}]})}\n\n" for c in [{"delta": {"role": "assistant", **call}, "finish_reason": None}, {"delta": {}, "finish_reason": "tool_calls"}]) + "data: [DONE]\n\n")
                if body["model"] == "muse":
                    now = last.split("New:")[-1]
                    text = json.dumps({"matters": "Version 2" in now, "summary": "Version 2 is out." if "Version 2" in now else ""})
                chunks = [{"delta": {"role": "assistant", "content": text}, "finish_reason": None}, {"delta": {}, "finish_reason": "stop"}]
                self.reply("text/event-stream", "".join(f"data: {json.dumps({'id': 'x', 'object': 'chat.completion.chunk', 'created': 1, 'model': 'm', 'choices': [{'index': 0, **c}]})}\n\n" for c in chunks) + "data: [DONE]\n\n")
        self.server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler); self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
    def asked(self, name): return sum(model == name for model, _ in self.calls)


def main():
    parser = argparse.ArgumentParser(); parser.add_argument("--opencode", required=True); args = parser.parse_args()
    world = World()
    example = subprocess.run(["node", "--input-type=module", "-e", f"import {{ EXAMPLE }} from {json.dumps(str(HERE / 'checks.mjs'))}; console.log(EXAMPLE)"], check=True, capture_output=True, text=True).stdout
    code = example.replace("https://example.com/news", f"{world.url}/news")
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw:
        root = Path(raw).resolve(); files, shop, home = root / "files", root / "shop", root / "home"
        for path in (files, shop, home / ".config/opencode", root / "tmp"): path.mkdir(parents=True)
        for path in (files, shop): subprocess.run(["git", "init", "-q", str(path)], check=True)
        (home / ".config/opencode/opencode.json").write_text(json.dumps({"plugins": [{"package": f"file://{HERE}", "options": {"checkTickMs": 1000, "checkLimits": {"gap": 1}}}], "model": "fix/main", "experimental": {"full_codemode": True},
            "providers": {"fix": {"name": "p", "package": "aisdk:@ai-sdk/openai-compatible", "settings": {"baseURL": world.url + "/v1", "apiKey": "fixture"}, "models": {n: {"name": n, "capabilities": {"tools": True}} for n in ("main", "muse")}}}}))
        with socket.socket() as s: s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]
        process = subprocess.Popen([args.opencode, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=files, stdout=(root / "out").open("w"), stderr=subprocess.STDOUT,
            env={"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(root / "tmp"), "OPENCODE_PASSWORD": "fixture-only", "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"})
        auth = "Basic " + base64.b64encode(b"opencode:fixture-only").decode()

        def call(method, path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(), headers={"Authorization": auth, "Content-Type": "application/json"})
            try: raw = urllib.request.urlopen(request, timeout=30).read(); return json.loads(raw) if raw else None
            except urllib.error.HTTPError as error: return {"error": error.read().decode()[:600]}
        rpc = lambda method, body=None, where=files: call("POST", f"/api/rpc/unbound.proactive/{method}?location[directory]={where}", {"input": body or {}}).get("output")
        loaded = lambda where: any(p["id"] == "unbound.proactive" and p["state"]["status"] == "active" for p in call("GET", f"/api/plugin?location[directory]={where}")["data"])
        new = lambda title, where, **sidebar: call("POST", "/api/session", {"title": title, "location": {"directory": str(where)}, "metadata": {"unbound.sidebar": {"order": 1, **sidebar}}})["data"]["id"]
        messages = lambda session: call("GET", f"/api/session/{session}/message")["data"]
        notes = lambda session: [m for m in messages(session) if m["type"] == "synthetic" and (m.get("metadata") or {}).get("source") == "unbound-check"]
        try:
            wait(lambda: _ready(call)); wait(lambda: loaded(files)); wait(lambda: loaded(shop))
            new("Everything", files, primary=True); chat = new("Shop", shop)
            made = call("POST", "/api/experimental/automation", {"sessionID": chat, "name": "Example news", "trigger": {"type": "every", "every": "1 hour"}, "action": {"type": "code", "code": code}})
            check("the example can be scheduled in a conversation", "data" in made, made)
            autos = lambda: {a["name"]: a for a in call("GET", "/api/experimental/automation")["data"]}
            def look():
                before = autos()["Example news"]["runCount"]
                call("POST", f"/api/experimental/automation/{made['data']['id']}/run"); wait(lambda: autos()["Example news"]["runCount"] > before); time.sleep(2.5)
                return autos()["Example news"]
            run = look()
            check("the first look only remembers the page", run["lastOutcome"] == "fired" and "Version 1" in str(run.get("state")) and not world.calls, run)
            look(); check("an unchanged page asks no model", not world.calls, world.calls)
            world.page = "<style>x{}</style><p>Version 1</p>\n<i>Visitors: 11"; off = look()
            check("while Proactive is off, the check tells the conversation itself", (world.asked("muse"), world.asked("main"), notes(chat)) == (0, 1, []), [off, world.calls])
            on = {"enabled": True, "model": "fix/muse", "quietOn": False, "briefOn": False, "checksOn": False, "watchOn": False, "textsOn": False}
            check("Proactive is turned on", rpc("updateBackground", {"settings": on})["ok"])
            world.page = "<style>x{}</style><p>Version 1</p>\n<i>Visitors: 12"; look()
            check("a change that doesn't matter asks only the background model", (world.asked("muse"), world.asked("main"), notes(chat)) == (1, 1, []), world.calls)
            world.loaded = False; world.page = "<p>Version 2</p>\n<i>Visitors: 12"; look()
            check("while the model isn't loaded, it isn't asked and the change waits", (world.asked("muse"), notes(chat)) == (1, []), world.calls)
            world.loaded = True; note = wait(lambda: notes(chat))
            check("then the conversation is woken once, with the news", len(note) == 1 and "In short: Version 2 is out." in note[0]["text"] and "Visitors" not in note[0]["text"].split("New:")[1], note)
            check("it answers with its own model", bool(wait(lambda: [m for m in messages(chat) if m["type"] == "assistant"])) and world.asked("main") == 2, world.calls)
            event = {"sessionID": chat, "source": "Webhook: builds", "watchFor": "Finished builds", "change": "Build 7 finished", "key": "7", "always": True}
            check("another plugin can hand over an event, from another folder", rpc("judgeChange", event) == {"status": "queued"} and rpc("judgeChange", event) == {"status": "duplicate"})
            wait(lambda: len(notes(chat)) == 2)
            check("an event that always matters skips the background model", len(notes(chat)) == 2 and world.asked("muse") == 2, world.calls)
            rpc("updateBackground", {"settings": {"paused": True}}); rpc("judgeChange", {**event, "key": "8"}); time.sleep(2.5)
            check("pause holds it back", len(notes(chat)) == 2)
            rpc("updateBackground", {"settings": {"paused": False}}); wait(lambda: len(notes(chat)) == 3)
            check("and it arrives afterwards", len(notes(chat)) == 3)
            def advice():
                start = time.time() * 1000
                call("POST", f"/api/session/{chat}/prompt", {"text": "how do I schedule something?"}); before = len(messages(chat))
                wait(lambda: len(messages(chat)) > before and all(m["time"].get("completed") for m in messages(chat) if m["type"] == "assistant")); time.sleep(1)
                return json.dumps([m for m in messages(chat) if m["type"] == "assistant" and m["time"]["created"] > start])
            shown = advice()
            check("an agent that looks up schedules reads the advice and the example", "Watching something regularly" in shown and "curl -fsSL" in shown, shown[-1500:])
            rpc("updateBackground", {"settings": {"enabled": False}}, shop); time.sleep(1); shown = advice()
            check("without Proactive the advice is gone", "automation" in shown and "Watching something regularly" not in shown, shown[-1500:])
            log = (root / "out").read_text(); check("no plugin error was logged", "unbound checks:" not in log, log[-800:])
        finally:
            process.terminate(); process.wait(timeout=15)
    print("FAILED" if check.failed else "ALL PASSED"); sys.exit(bool(check.failed))


if __name__ == "__main__":
    main()
