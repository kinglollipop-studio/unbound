#!/usr/bin/env python3
"""Check that stock OpenCode refuses a placeholder link and opens the corrected card.

Usage: python3 card_links_check.py <opencode program>
"""
import base64, http.server, json, os, socket, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request
from pathlib import Path

NOTE = "Use the real link or leave it out, then call question again. Don't mention this note."
BAD = "See [the reference](https://something.invalid/guide)."
GOOD = "See [the reference](https://www.iana.org/domains/reserved)."
FIRST, RETRY = "call_bad_link", "call_fixed_link"


def card(description, call_id):
    args = {"questions": [{"header": "Reference", "question": "Use this reference?", "options": [
        {"label": "Use it", "description": description},
        {"label": "Skip it", "description": "Continue without the reference."},
    ]}]}
    return {"tool_calls": [{"index": 0, "id": call_id, "type": "function",
                            "function": {"name": "question", "arguments": json.dumps(args)}}]}


def check(binary, root, model, evidence, retry):
    home, project = root / "home", root / "project"
    settings = home / ".config/opencode"
    settings.mkdir(parents=True)
    project.mkdir()
    (settings / "opencode.json").write_text(json.dumps({
        "model": "p/m",
        "permissions": [{"action": "question", "resource": "*", "effect": "allow"}],
        "plugins": [{"package": Path(__file__).resolve().parent.as_uri()}],
        "providers": {"p": {
            "name": "Fixture", "package": "@opencode/ai/providers/openai-compatible",
            "settings": {"baseURL": f"http://127.0.0.1:{model.server_port}/v1", "apiKey": "fixture"},
            "models": {"m": {"name": "Fixture", "capabilities": {"tools": True},
                             "limit": {"context": 100000, "output": 1000}}},
        }},
    }))
    env = {"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(root),
           "OPENCODE_PASSWORD": "fixture", "OPENCODE_DISABLE_AUTOUPDATE": "1",
           "OPENCODE_DISABLE_MODELS_FETCH": "1", "OPENCODE_DISABLE_GZIP": "1"}
    with socket.socket() as free:
        free.bind(("127.0.0.1", 0))
        port = free.getsockname()[1]
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    auth = "Basic " + base64.b64encode(b"opencode:fixture").decode()

    def call(method, path, body=None):
        request = urllib.request.Request(
            f"http://127.0.0.1:{port}{path}", method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={"Authorization": auth, "Content-Type": "application/json"},
        )
        try:
            with opener.open(request, timeout=10) as response:
                return json.loads(response.read() or "null")
        except urllib.error.HTTPError as error:
            raise AssertionError(f"{method} {path}: HTTP {error.code} {error.read().decode(errors='replace')}") from error

    with (root / "opencode-output").open("w+") as output:
        process = subprocess.Popen(
            [binary, "serve", "--hostname", "127.0.0.1", "--port", str(port)],
            cwd=project, env=env, stdout=output, stderr=subprocess.STDOUT,
        )

        def until(read, missing):
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline and process.poll() is None:
                try:
                    if value := read():
                        return value
                except (urllib.error.URLError, AssertionError) as error:
                    # It answers 503 until its services are up.
                    if isinstance(error, AssertionError) and "service_starting" not in str(error):
                        raise
                time.sleep(0.1)
            raise AssertionError(f"{missing} (OpenCode exit: {process.poll()})")

        try:
            until(lambda: call("GET", "/api/session?limit=1"), "OpenCode did not start.")
            session = call("POST", "/api/session", {
                "title": "Card link fixture", "location": {"directory": str(project)},
                "model": {"providerID": "p", "id": "m"},
            })["data"]["id"]
            path = f"/api/session/{session}"
            call("POST", f"{path}/prompt", {"text": "Ask whether to use the reference."})

            def refusal():
                forms = call("GET", f"{path}/form")["data"]
                assert not forms, f"A card opened before the corrected tool call: {forms}"
                return evidence.get("feedback")

            feedback = until(refusal, "The model did not receive a result for the placeholder link.")
            assert NOTE in feedback, f"The placeholder link returned the wrong result: {feedback}"
            retry.set()
            forms = until(lambda: call("GET", f"{path}/form")["data"], "The corrected card did not open.")
            assert len(forms) == 1, f"Expected one open card, got {forms}"
            opened = forms[0]
            assert opened.get("metadata", {}).get("tool", {}).get("id") == RETRY, f"Wrong card opened: {opened}"
            assert opened["fields"][0]["options"][0]["description"] == GOOD, f"Wrong link on the open card: {opened}"
        except Exception:
            output.seek(0)
            print(f"Model evidence: {evidence}\nOpenCode output:\n{output.read()[-4000:]}", file=sys.stderr)
            raise
        finally:
            retry.set()
            process.kill()
            process.wait()


def main(binary):
    evidence, retry = {}, threading.Event()

    class Model(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_): pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            tools = [item.get("function", {}).get("name") for item in body.get("tools", [])]
            evidence["tools"] = tools or evidence.get("tools", [])
            delta, finish = {"content": "Fixture receipt."}, "stop"
            if "question" in tools:
                feedback = [m.get("content") for m in body["messages"] if m.get("tool_call_id") == FIRST]
                if not evidence.get("sent_placeholder"):
                    evidence["sent_placeholder"] = BAD
                    delta, finish = card(BAD, FIRST), "tool_calls"
                elif feedback:
                    evidence["feedback"] = json.dumps(feedback)
                    # Let the check see that there is no pending card before sending the correction.
                    if retry.wait(35) and NOTE in evidence["feedback"] and not evidence.get("sent_correction"):
                        evidence["sent_correction"] = GOOD
                        delta, finish = card(GOOD, RETRY), "tool_calls"
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for part, end in (({"role": "assistant", **delta}, None), ({}, finish)):
                chunk = {"id": "fixture", "object": "chat.completion.chunk", "created": 1, "model": "m",
                         "choices": [{"index": 0, "delta": part, "finish_reason": end}]}
                self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
            self.wfile.write(b"data: [DONE]\n\n")

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Model) as model, tempfile.TemporaryDirectory() as raw:
        threading.Thread(target=model.serve_forever, daemon=True).start()
        try:
            check(binary, Path(raw).resolve(), model, evidence, retry)
        finally:
            model.shutdown()
    print("PASS: OpenCode refused the placeholder link with the expected note and opened only the corrected card.")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: python3 card_links_check.py <opencode program>")
    main(Path(sys.argv[1]).resolve())
