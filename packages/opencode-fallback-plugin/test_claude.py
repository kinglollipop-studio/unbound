"""Checks the pause for Claude plans on stock OpenCode, with the real Claude Code and a fake Anthropic server.

Claude Code sends its own requests, so OpenCode's request address doesn't stop them.
python3 test_claude.py --opencode PATH --claude PATH
"""
import argparse, base64, http.server, json, os, socket, subprocess, sys, tempfile, threading, time, urllib.request
from pathlib import Path
from test_fallback import BREAKABLE, HERE, check


class Models(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    claude = good = 0
    def log_message(self, *_): pass

    def reply(self, body, kind="application/json"):
        self.send_response(200); self.send_header("Content-Type", kind); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

    def do_HEAD(self): self.reply(b"")
    do_GET = do_HEAD

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        if "chat/completions" in self.path:
            Models.good += 1
            chunk = lambda delta, finish=None: "data: " + json.dumps({"id": "x", "object": "chat.completion.chunk", "created": 1, "model": "m", "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}) + "\n\n"
            return self.reply((chunk({"role": "assistant", "content": "Answer from good"}) + chunk({}, "stop") + "data: [DONE]\n\n").encode(), "text/event-stream")
        if not self.path.split("?")[0].endswith("/messages"): return self.reply(b'{"input_tokens": 5}')
        Models.claude += 1
        message = {"id": "msg_1", "type": "message", "role": "assistant", "model": body.get("model"), "content": [], "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 5, "output_tokens": 1}}
        text = {"type": "text", "text": "Answer from Claude"}
        if not body.get("stream"): return self.reply(json.dumps({**message, "content": [text], "stop_reason": "end_turn"}).encode())
        events = [{"type": "message_start", "message": message}, {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text["text"]}}, {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 4}}, {"type": "message_stop"}]
        self.reply("".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events).encode(), "text/event-stream")


def main():
    parser = argparse.ArgumentParser(); parser.add_argument("--opencode", required=True); parser.add_argument("--claude", required=True); args = parser.parse_args()
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Models); threading.Thread(target=server.serve_forever, daemon=True).start()
    address = f"http://127.0.0.1:{server.server_port}"
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw:
        root = Path(raw).resolve(); project, home, plan, broken = root / "files", root / "home", root / "plan", root / "break"
        for path in (project, home / ".config/opencode", home / ".claude", root / "plugin", root / "probe"): path.mkdir(parents=True)
        # A copy with a short check, whose storage can be made to fail.
        for file in ("package.json", *(name for name in json.loads((HERE / "package.json").read_text())["files"] if name.endswith(".mjs"))): (root / "plugin" / file).write_text((HERE / file).read_text())
        for file, old, new in (("pause.mjs", "const CHECK_EVERY = MINUTE / 2", "const CHECK_EVERY = 1000"), ("index.mjs", "async setup(ctx) {", BREAKABLE % json.dumps(str(broken)))):
            source = (root / "plugin" / file).read_text(); assert source.count(old) == 1; (root / "plugin" / file).write_text(source.replace(old, new))
        (root / "probe/package.json").write_text(json.dumps({"name": "probe", "version": "1.0.0", "type": "module", "exports": {".": "./index.mjs", "./server": "./index.mjs"}}))
        (root / "probe/index.mjs").write_text('import fs from "node:fs"\nconst o = { type: "object" }\nexport default { id: "test.probe", async setup(ctx) {'
            ' await ctx.rpc.register({ id: "unbound.limits", methods: { getLimits: { input: o, output: o } }, events: {} },'
            f' {{ getLimits: async ({{ provider }}) => provider === "claude-agent" ? JSON.parse(fs.readFileSync({json.dumps(str(plan))}, "utf8")) : {{ reached: null }} }}) }} }}\n')
        (home / ".config/opencode/opencode.json").write_text(json.dumps({"plugins": [f"file://{root / 'plugin'}", f"file://{root / 'probe'}"], "providers": {
            "good": {"name": "good", "package": "aisdk:@ai-sdk/openai-compatible", "settings": {"baseURL": f"{address}/v1", "apiKey": "fixture"}, "models": {"m": {"name": "good", "capabilities": {"tools": True}}}},
            "claude-agent": {"settings": {"baseURL": address, "apiKey": "fixture"}, "models": {"opus": {"name": "Opus"}}}}}))
        with socket.socket() as s: s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]

        def limit(reached): plan.write_text(json.dumps({"name": "Claude", "label": "5-hour Claude allowance", "reached": reached, "checkedAt": time.time() * 1000, "hasCredits": True}))
        limit(False)
        process = subprocess.Popen([args.opencode, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=project, stdout=(root / "out").open("w"), stderr=subprocess.STDOUT,
            env={"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(root), "OPENCODE_PASSWORD": "fixture-only", "OPENCODE_CLAUDE_PATH": args.claude,
                 "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"})
        auth = "Basic " + base64.b64encode(b"opencode:fixture-only").decode()

        def call(method, path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(), headers={"Authorization": auth, "Content-Type": "application/json"})
            try: text = urllib.request.urlopen(request, timeout=30).read(); return json.loads(text) if text else None
            except OSError as error: return {"error": str(error)}
        messages = lambda sid: call("GET", f"/api/session/{sid}/message").get("data", [])[::-1]
        answers = lambda sid: ["".join(c.get("text", "") for c in m["content"]) for m in messages(sid) if m["type"] == "assistant"]
        forms = lambda sid: (call("GET", f"/api/session/{sid}/form") or {}).get("data", [])

        def until(test, seconds=30):
            end = time.time() + seconds
            while time.time() < end:
                if test(): return True
                time.sleep(0.1)
            return False

        def prompt(sid, text="hello"): call("POST", f"/api/session/{sid}/prompt", {"text": text})

        def opened():
            """A conversation in which Claude Code already runs."""
            limit(False); time.sleep(1.5)
            sid = call("POST", "/api/session", {"title": "Test", "location": {"directory": str(project)}, "model": {"providerID": "claude-agent", "id": "opus"}})["data"]["id"]
            prompt(sid); until(lambda: any(answers(sid))); return sid

        def answer(sid, value): call("POST", f"/api/session/{sid}/form/{forms(sid)[0]['id']}/reply", {"answer": {"q0": value}})

        try:
            until(lambda: {"unbound.fallback", "test.probe"} <= {p["id"] for p in (call("GET", f"/api/plugin?location[directory]={project}") or {}).get("data", [])})
            call("POST", f"/api/rpc/unbound.fallback/updateFallbacks?location[directory]={project}", {"input": {"settings": {"fallback": "good/m"}}})
            sid = opened(); check("Claude answers while the plan has allowance", answers(sid) == ["Answer from Claude"], messages(sid))

            for value, expected, uses in (("switch", "Answer from good", 0), ("credits", "Answer from Claude", 1)):
                sid = opened(); before = Models.claude; limit(True); prompt(sid)
                asked = until(lambda: forms(sid)); time.sleep(1); held = Models.claude == before
                answer(sid, value); done = until(lambda: len(answers(sid)) == 2 and answers(sid)[-1])
                check(f"{value}: asks, and Claude gets {uses} requests", asked and held and done and answers(sid)[-1] == expected and Models.claude == before + uses, [asked, held, Models.claude - before, messages(sid)])

            sid = opened(); before = Models.claude; limit(True); prompt(sid); until(lambda: forms(sid)); answer(sid, "wait"); time.sleep(3)
            check("wait: nothing is sent", Models.claude == before and len(answers(sid)) < 3, [Models.claude - before, messages(sid)])
            limit(False); check("wait: it carries on after the reset", until(lambda: Models.claude > before and answers(sid)[-1] == "Answer from Claude"), messages(sid))

            sid = opened(); before, good = Models.claude, Models.good; limit(True); call("POST", f"/api/session/{sid}/compact", {}); asked = until(lambda: forms(sid))
            if asked: answer(sid, "switch")
            done = until(lambda: Models.good > good)
            check("compacting asks and uses the fallback", asked and done and Models.claude == before, [asked, Models.claude - before, messages(sid)])

            sid = opened(); before = Models.claude; limit(True); broken.touch(); prompt(sid); time.sleep(1.5); broken.unlink(); asked = until(lambda: forms(sid))
            check("an error in the plugin spends nothing, and it asks once it works again", asked and Models.claude == before, [asked, Models.claude - before, messages(sid)])
            if asked: answer(sid, "switch"); check("and that answer works", until(lambda: answers(sid)[-1] == "Answer from good") and Models.claude == before, messages(sid))
        finally: process.terminate(); process.wait(10); server.shutdown()
    print(f"{check.failed} failed"); sys.exit(bool(check.failed))


if __name__ == "__main__": main()
