#!/usr/bin/env python3
"""Check review and requested images using the built package on stock OpenCode 2.6.7.

Usage: test_designer_2_6_7.py /path/to/opencode /path/to/chrome [/path/to/unbound-role-selector]
With the role plugin, it also checks that the coordinator is told to use the designer."""
import base64, http.server, json, os, re, runpy, socket, socketserver, subprocess, sys, tempfile, threading, time, urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
PACKAGE = runpy.run_path(str(HERE / "test_stock_opencode_2_6_7.py"))
PICTURES = {"phone-light.jpg", "phone-dark.jpg", "wide-light.jpg", "wide-dark.jpg"}
PAGE = '<!doctype html><html lang="en" data-tone="sage"><head><title>Van</title></head><body><header><h1>Six dogs a day pay for the van</h1></header><div style="min-width:1500px">Fixture overflow</div></body></html>'


def main(opencode, chrome, role=None):
    asked = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_): pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["content-length"])))
            asked.append(body)
            tools = {tool["function"]["name"] for tool in body.get("tools", [])}
            done = [m for m in body["messages"] if m["role"] == "tool"]
            use = None
            prompt = json.dumps(body["messages"])
            made = re.search(r"art_[A-Za-z0-9]{20,}", json.dumps(done))
            if "Does the van pay off?" in prompt and body["model"] == "m" and not done and "subagent" in tools:
                use = ("subagent", {"agent": "designer", "description": "Van page", "prompt": "Show whether the van pays off."})
            elif body["model"] == "d" or "Review the page:" in prompt:
                args = {"title": "Van", "files": {"index.html": PAGE}}
                if not done:
                    use = ("opencode_artifact_create", args) if "opencode_artifact_create" in tools else ("execute", {"code": "return await tools.opencode.artifact_create(" + json.dumps(args) + ")"})
                elif len(done) == 1 and made:
                    use = ("artifact_look", {"id": made.group(0)})
            elif "Make me a small PNG image." in prompt and not done:
                use = ("generate_image", {})
            if use:
                call = {"index": 0, "id": f"call_{len(asked)}", "type": "function", "function": {"name": use[0], "arguments": json.dumps(use[1])}}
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
        image = root / "image-fixture"
        image.mkdir()
        (image / "package.json").write_text(json.dumps({"name": "image-fixture", "type": "module", "exports": "./index.mjs"}))
        png = base64.b64encode(PACKAGE["make_png_bytes"]()).decode()
        (image / "index.mjs").write_text("""
          export default { id: "fixture.image", async setup(ctx) {
            await ctx.tool.transform(editor => editor.add({
              name: "generate_image", description: "Return a fixture image.", options: { codemode: false },
              input: { type: "object", properties: { path: { type: "string" } }, additionalProperties: false },
              execute: async () => ({ content: [
                { type: "text", text: "Fixture PNG" },
                { type: "file", mime: "image/png", name: "requested.png", uri: "data:image/png;base64,IMAGE_DATA" },
              ] }),
            }))
          } }
        """.replace("IMAGE_DATA", png))
        model = {"package": "@opencode/ai/providers/openai-compatible", "settings": {"baseURL": f"http://127.0.0.1:{server.server_address[1]}/v1", "apiKey": "fixture"},
                 "models": {"m": {"name": "Fixture", "capabilities": {"tools": True, "input": ["text", "image"]}}, "d": {"name": "Designer", "variants": [{"id": "high", "body": {"reasoning_effort": "high"}}], "capabilities": {"tools": True, "input": ["text", "image"]}}}}
        (home / ".config/opencode/opencode.json").write_text(json.dumps({"plugins": [{"package": f"file:{archive}", "options": {"chrome": chrome}}, image.as_uri()] + ([{"package": f"file:{role}", "options": {"designer": True}}] if role else []), "model": "fixture/m", "agents": {"designer": {"model": "fixture/d#high"}}, "experimental": {"artifacts": True, "session_asset": True}, "providers": {"fixture": model}}))
        with socket.socket() as s: s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]
        assert port != 4096
        env = {"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(root / "tmp"), "OPENCODE_PASSWORD": "fixture-only", "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"}
        auth = "Basic " + base64.b64encode(b"opencode:fixture-only").decode()

        def call(method, path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", None if body is None else json.dumps(body).encode(), {"authorization": auth, "content-type": "application/json"}, method=method)
            with urllib.request.urlopen(request, timeout=25) as reply:
                content = reply.read()
                return content if reply.headers.get_content_type() == "text/html" else json.loads(content or b"null")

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
            agent = until(lambda: next((row for row in call("GET", f"/api/agent?{place}")["data"] if row["id"] == "designer" and row.get("system") and row.get("model")), None))
            assert agent["mode"] == "subagent" and agent["model"]["id"] == "d" and "artifact_look" in agent["system"], json.dumps(agent)[:800]
            def session(parent=None):
                body = {"parentID": parent} if parent else {"location": {"directory": str(folder)}}
                data = call("POST", "/api/session", body)["data"]
                assert data.get("parentID") == parent
                return data["id"]

            def prompt(sid, text):
                start = len(asked)
                call("POST", f"/api/session/{sid}/prompt", {"text": text})
                call("POST", f"/api/experimental/session/{sid}/wait")
                return asked[start:]

            def assets(sid):
                return call("GET", f"/api/experimental/session/{sid}/asset?type=image")["data"]

            def last_tool_turn(turns):
                return json.dumps(next(body["messages"] for body in reversed(turns)
                                       if any(m["role"] == "tool" for m in body["messages"])))

            main = session()
            main_text = last_tool_turn(prompt(main, "Review the page: main"))
            assert "Van" in main_text and "reaches past the right edge" in main_text
            main_images = assets(main)
            assert not main_images, f"The main conversation received {len(main_images)} review images."
            assert "data:image/jpeg;base64," not in main_text and not any(name in main_text for name in PICTURES)
            assert "worker or the designer" in main_text
            print("PASS: main chat gets the title and layout faults, with no review pictures.")

            worker = session(main)
            worker_text = last_tool_turn(prompt(worker, "Review the page: worker"))
            assert "reaches past the right edge" in worker_text
            assert worker_text.count("data:image/jpeg;base64,") == 4
            assert all(name in worker_text for name in PICTURES)
            assert len(assets(worker)) == 4
            print("PASS: a worker using the same agent and model gets four review pictures.")

            design = session()
            turns = prompt(design, "Does the van pay off?")
            seen = until(lambda: next((body for body in asked if body["model"] == "d" and "image_url" in json.dumps(body["messages"])), None))
            assert seen.get("reasoning_effort") == "high", "The effort chosen for the designer is lost."
            text = json.dumps(seen["messages"])
            assert text.count("data:image/jpeg;base64,") == 4
            if role:
                lead = json.dumps([body["messages"] for body in turns if body["model"] == "m"])
                assert "have the `designer` agent make an artifact" in lead, lead[:3000]
                assert "have the `designer` agent" not in text, "The designer is told to hand its page to itself."
            assert all(name in text for name in PICTURES) and "Open the make-artifacts skill" in text
            artifact = re.search(r"art_[A-Za-z0-9]{20,}", text).group(0)
            owner = call("GET", f"/api/experimental/artifacts/{artifact}?{place}")["data"]["info"]["sessionID"]
            assert call("GET", f"/api/session/{owner}")["data"]["parentID"] == design
            view = call("GET", f"/api/experimental/artifacts/{artifact}/view/")
            assert b"Six dogs a day pay for the van" in view
            assert not assets(design), "The designer's review pictures leaked into the parent session."
            print("PASS: the designer uses its own model, gets four pictures, and its page loads via the native view endpoint.")

            explicit = session()
            image_text = last_tool_turn(prompt(explicit, "Make me a small PNG image."))
            assert "data:image/png;base64," in image_text and "requested.png" in image_text
            assert len(assets(explicit)) == 1
            print("PASS: an explicitly requested image from another tool is still attached in the main chat.")

        finally:
            process.terminate(); process.wait(10)


if __name__ == "__main__":
    main(*sys.argv[1:4])
