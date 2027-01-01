#!/usr/bin/env python3
"""An agent deletes an artifact in stock OpenCode 2.6.7, and its public page has to go too. Publishes nowhere."""
import base64, http.server, json, os, socket, socketserver, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
PLUGIN = """
import fs from "node:fs/promises"
import { deleting, remembering } from %(domain)s
const note = (words) => fs.appendFile(%(log)s, words + "\\n")
export default { id: "fixture.public", async setup(ctx) {
  const base = { id: "fixture", name: "Fixture", capabilities: ["static"], audiences: ["public"], defaultAudience: "public", prompt: "Fixture", destination: async () => "fixture",
    create: async (input) => { await note("create " + input.id); return { url: "https://example.com/" + input.id, receipt: { n: input.id } } },
    update: async (id, input) => { await note("update " + id); return { url: "https://example.com/" + id, receipt: input.receipt } },
    delete: async (id) => { await note("delete " + id); if (await fs.stat(%(log)s + ".offline").then(() => true, () => false)) throw new Error("offline") } }
  await ctx.experimental.artifact.transform((editor) => editor.add(remembering(base, ctx.storage)))
  await ctx.tool.hook("execute.after", deleting(ctx))
} }
"""


def main(opencode):
    seen, wanted, last = [], {}, []

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_): pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["content-length"])))
            seen.append(body)
            names = {tool["function"]["name"] for tool in body.get("tools", [])}
            if names and body["messages"][-1]["role"] != "tool":
                name = "opencode_artifact_delete" if "opencode_artifact_delete" in names else "execute"
                given = {"id": wanted["id"]} if name != "execute" else {"code": "return await tools.opencode.artifact_delete(%s)" % json.dumps({"id": wanted["id"]})}
                call = {"index": 0, "id": "call_%d" % len(seen), "type": "function", "function": {"name": name, "arguments": json.dumps(given)}}
                chunks = ({"delta": {"role": "assistant", "tool_calls": [call]}, "finish_reason": None}, {"delta": {}, "finish_reason": "tool_calls"})
            else:
                chunks = ({"delta": {"role": "assistant", "content": "Fine"}, "finish_reason": None}, {"delta": {}, "finish_reason": "stop"})
            data = "".join("data: " + json.dumps({"id": "x", "object": "chat.completion.chunk", "created": 1, "model": "m", "choices": [{"index": 0, **chunk}]}) + "\n\n" for chunk in chunks) + "data: [DONE]\n\n"
            self.send_response(200); self.send_header("content-type", "text/event-stream"); self.end_headers(); self.wfile.write(data.encode())

    class Server(socketserver.ThreadingTCPServer): daemon_threads = True
    server = Server(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw:
        root = Path(raw).resolve(); home, folder, log, plugin = root / "home", root / "project", root / "log", root / "plugin"
        for path in (folder, plugin, home / ".config/opencode", root / "tmp"): path.mkdir(parents=True)
        log.touch()
        (plugin / "package.json").write_text(json.dumps({"name": "fixture-public", "version": "1.0.0", "type": "module", "exports": {".": "./index.mjs", "./server": "./index.mjs"}}))
        (plugin / "index.mjs").write_text(PLUGIN % {"domain": json.dumps(str(HERE / "domain.ts")), "log": json.dumps(str(log))})
        model = {"package": "@opencode/ai/providers/openai-compatible", "settings": {"baseURL": f"http://127.0.0.1:{server.server_address[1]}/v1", "apiKey": "fixture"},
                 "models": {"m": {"name": "Fixture", "capabilities": {"tools": True}}}}
        (home / ".config/opencode/opencode.json").write_text(json.dumps({
            "plugins": [f"file://{plugin}"], "experimental": {"artifacts": True}, "model": "fixture/m", "providers": {"fixture": model},
            "permissions": [{"action": "*", "resource": "*", "effect": "allow"}, {"action": "artifact_publish", "resource": "*:public", "effect": "ask"}]}))
        with socket.socket() as s: s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]
        env = {"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(root / "tmp"), "OPENCODE_PASSWORD": "fixture-only", "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"}
        auth = "Basic " + base64.b64encode(b"opencode:fixture-only").decode()

        def call(method, path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", None if body is None else json.dumps(body).encode(), {"authorization": auth, "content-type": "application/json"}, method=method)
            try:
                with urllib.request.urlopen(request, timeout=20) as reply: return json.loads(reply.read() or b"null")
            except urllib.error.HTTPError as error: last[:] = [error.read().decode()[:400]]; return {"status": error.code, "body": last[0]}

        def until(test, what, seconds=40):
            end = time.time() + seconds
            while time.time() < end:
                try:
                    if value := test(): return value
                except OSError: pass
                time.sleep(0.2)
            raise AssertionError(f"Timed out: {what}\n{last}\n{log.read_text()}\n" + (root / "out").read_text()[-3000:])

        with (root / "out").open("w") as out:
            process = subprocess.Popen([opencode, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=folder, env=env, stdout=out, stderr=subprocess.STDOUT)
        try:
            place, base = f"location%5Bdirectory%5D={folder}", "/api/experimental/artifacts"
            def make(body):
                return until(lambda: (made := call("POST", f"{base}?{place}", body)) and made.get("data", {}).get("id"), "make")
            original = make({"title": "Plan", "entry": "index.html", "files": {"index.html": "<h1>Plan</h1>"}, "provider": "local", "visibility": "local"})
            public = make({"title": "Plan", "entry": "index.html", "provider": "fixture", "visibility": "public",
                           "files": {"index.html": "<h1>Plan</h1>", "0-unbound-copy.json": json.dumps({"of": original, "look": "x"})}})
            other = make({"title": "Other", "entry": "index.html", "files": {"index.html": "<h1>Other</h1>"}, "provider": "fixture", "visibility": "public"})
            wanted["id"] = original
            session = call("POST", "/api/session", {"location": {"directory": str(folder)}})["data"]["id"]
            call("POST", f"/api/session/{session}/prompt", {"text": "Delete the plan."})
            told = until(lambda: next((m for body in seen for m in body["messages"] if m["role"] == "tool"), None), "the delete")
            assert "taken down too" in json.dumps(told), told
            assert f"delete {public}" in log.read_text(), log.read_text()
            assert call("GET", f"{base}/{public}").get("status") == 404, "OpenCode still lists the public page."
            assert call("GET", f"{base}/{original}").get("status") == 404, "The artifact is still there."
            assert call("GET", f"{base}/{other}").get("data"), "Another public page went too."

            # A link the owner took down earlier isn't reported as online.
            original = make({"title": "Plan", "entry": "index.html", "files": {"index.html": "<h1>Plan</h1>"}, "provider": "local", "visibility": "local"})
            public = make({"title": "Plan", "entry": "index.html", "provider": "fixture", "visibility": "public",
                           "files": {"index.html": "<h1>Plan</h1>", "0-unbound-copy.json": json.dumps({"of": original, "look": "x"})}})
            call("DELETE", f"{base}/{public}"); wanted["id"] = original
            session = call("POST", "/api/session", {"location": {"directory": str(folder)}})["data"]["id"]
            call("POST", f"/api/session/{session}/prompt", {"text": "Delete the second plan."})
            told = until(lambda: next((m for body in seen for m in body["messages"] if m["role"] == "tool" and original in json.dumps(m)), None), "the second delete")
            assert "still online" not in json.dumps(told), told

            # When the page can't be taken down, the agent hears it, and nothing pretends otherwise.
            original = make({"title": "Plan", "entry": "index.html", "files": {"index.html": "<h1>Plan</h1>"}, "provider": "local", "visibility": "local"})
            public = make({"title": "Plan", "entry": "index.html", "provider": "fixture", "visibility": "public",
                           "files": {"index.html": "<h1>Plan</h1>", "0-unbound-copy.json": json.dumps({"of": original, "look": "x"})}})
            Path(f"{log}.offline").touch(); wanted["id"] = original
            session = call("POST", "/api/session", {"location": {"directory": str(folder)}})["data"]["id"]
            call("POST", f"/api/session/{session}/prompt", {"text": "Delete the plan again."})
            until(lambda: any("still online" in json.dumps(m) and public in json.dumps(m) for body in seen for m in body["messages"] if m["role"] == "tool"), "the warning")
        finally:
            process.terminate(); process.wait(10)
    print("PASS: the public page went with its artifact, and another one stayed.")


if __name__ == "__main__":
    main(sys.argv[1])
