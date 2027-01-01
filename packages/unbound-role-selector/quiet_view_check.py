#!/usr/bin/env python3
"""Exercise the installed Apple unread predicate on disposable OpenCode 2.6.7."""
import argparse
import base64
import http.server
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.request

QUIET_REPLIES = {row["id"]: row for row in json.loads(
    (Path(__file__).resolve().parents[2] / "apple/Tests/StockOpenCode/quiet-replies.json").read_text())}
QUIET_REVIEW_CASES = ("inline-code-note", "fenced-code-note", "block-quote-note", "unclosed-failure")
QUIET_REVIEW_PROMPTS = {f"QUIET_REVIEW_{key}": "".join(QUIET_REPLIES[key]["parts"]) for key in QUIET_REVIEW_CASES}


class Model(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        last = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["messages"][-1]
        text = str(last.get("content"))
        if "FIXTURE_FAILURE" in text:
            self.send_response(400)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"error":{"message":"Intentional fixture failure","type":"invalid_request_error"}}')
            return
        if last["role"] != "tool" and "FIXTURE_QUESTION" in text:
            questions = [{"header": "Pick", "question": "Which one?", "options": [
                {"label": "First", "description": "One"}, {"label": "Second", "description": "Two"}]}]
            delta = {"tool_calls": [{"index": 0, "id": "call_question", "type": "function",
                                    "function": {"name": "question", "arguments": json.dumps({"questions": questions})}}]}
        else:
            answer = "Here is a visible reply." if "FIXTURE_VISIBLE" in text else "<quiet>No update.</quiet>"
            if "FIXTURE_SUFFIX" in text:
                answer = "I’ll check the logs.\n<quiet>No update.</quiet>"
            if "FIXTURE_WRAPPED_NEWS" in text or "FIXTURE_MIXED_NEWS" in text:
                answer = "Looked at the logs.\n<quiet>The backup failed; renew the key.</quiet>"
                if "FIXTURE_MIXED_NEWS" in text:
                    answer += "\n<quiet>No update.</quiet>"
            answer = next((value for marker, value in QUIET_REVIEW_PROMPTS.items() if marker in text), answer)
            delta = {"content": answer}
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for piece, finish in (({"role": "assistant", **delta}, None), ({}, "tool_calls" if "tool_calls" in delta else "stop")):
            chunk = {"id": "fixture", "object": "chat.completion.chunk", "created": 1, "model": "m",
                     "choices": [{"index": 0, "delta": piece, "finish_reason": finish}]}
            self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
        self.wfile.write(b"data: [DONE]\n\n")


def until(read, seconds=8):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        try:
            if value := read():
                return value
        except (urllib.error.URLError, ConnectionError):
            pass
        time.sleep(0.025)
    return None


def run(binary, role, proactive, onscreen=None):
    with tempfile.TemporaryDirectory() as raw, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Model) as model:
        threading.Thread(target=model.serve_forever, daemon=True).start()
        home = Path(raw)
        config, project = home / ".config/opencode", home / "project"
        config.mkdir(parents=True)
        project.mkdir()
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            port = listener.getsockname()[1]
        (config / "service.json").write_text(json.dumps({"hostname": "127.0.0.1", "port": port, "password": "fixture"}))
        stack = [{"package": role.resolve().as_uri(), "options": {"quietLines": True, "quietView": True,
                 "finish": False, "ledger": False, "memory": False, "places": False, "projects": False,
                 "repositories": False, "alerts": False, "updates": False}}]
        if onscreen:
            stack.append({"package": onscreen.resolve().as_uri(), "options": {"quietLines": True}})
        if proactive:
            stack.append({"package": proactive.resolve().as_uri()})
        settings = {"model": "p/m", "providers": {"p": {"name": "Fixture", "package": "aisdk:@ai-sdk/openai-compatible",
            "settings": {"baseURL": f"http://127.0.0.1:{model.server_port}/v1", "apiKey": "fixture"},
            "models": {"m": {"name": "Fixture", "capabilities": {"tools": True},
                             "limit": {"context": 200000, "output": 1000}}}}}}
        env = {"HOME": raw, "PATH": os.environ["PATH"], "OPENCODE_PASSWORD": "fixture",
               "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"}
        log_path = home / "log"

        def api(method, path, body=None, root="data"):
            headers = {"Authorization": "Basic " + base64.b64encode(b"opencode:fixture").decode(),
                       "Content-Type": "application/json"}
            req = urllib.request.Request(f"http://127.0.0.1:{port}/api{path}", method=method, headers=headers,
                                         data=None if body is None else json.dumps(body).encode())
            with urllib.request.urlopen(req, timeout=5) as res:
                return json.loads(res.read() or b"{}").get(root)

        def stop(proc):
            proc.terminate()
            try:
                proc.wait(8)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()

        def start(plugins):
            (config / "opencode.json").write_text(json.dumps(dict(settings, plugins=plugins)))
            with log_path.open("a") as log:
                proc = subprocess.Popen([binary, "serve", "--service"], cwd=project, env=env, stdout=log, stderr=log)
            def loaded():
                rows = api("GET", f"/plugin?location[directory]={project}")
                ids = {row["id"] for row in rows if row["state"]["status"] == "active"}
                return not plugins or {"unbound-role-selector", *({"unbound.proactive"} if proactive else set()),
                                       *({"unbound.onscreen"} if onscreen else set())} <= ids
            if not until(loaded, 20):
                stop(proc)
                raise AssertionError(log_path.read_text()[-4000:])
            return proc

        get = lambda sid: api("GET", f"/session/{sid}")
        clock = lambda sid, name: get(sid)["time"].get(name, 0)
        view = lambda sid, idle: api("POST", f"/session/{sid}/view", {"idle": idle})
        mark = lambda sid, metadata: api("PATCH", f"/session/{sid}", {"metadata": metadata})

        def prompt(sid, text, source=None, resume=True, **metadata):
            if source is None:
                api("POST", f"/session/{sid}/prompt", {"text": text})
            else:
                api("POST", f"/session/{sid}/synthetic", {"text": text, "metadata": {"source": source, **metadata}, "resume": resume})

        def end(sid, previous):
            at = until(lambda: (n if (n := clock(sid, "idle")) > previous else 0))
            assert at, f"no new idle after {previous}"
            return at

        def quiet(sid, ledger=False):
            previous = clock(sid, "idle")
            if ledger:
                prompt(sid, "Ledger context, not an owner request.", "unbound-ledger", resume=False)
            prompt(sid, "FIXTURE_QUIET", "codemode")
            return end(sid, previous)

        def seed():
            sid = api("POST", "/session", {"location": {"directory": str(project)}})["id"]
            prompt(sid, "FIXTURE_VISIBLE")
            read = end(sid, 0)
            view(sid, read)
            return sid, read

        def dot(sid):
            row = get(sid)
            clocks = row["time"]
            return clocks.get("idle", 0) > clocks.get("viewed", 0) or (
                (row.get("metadata") or {}).get("unbound.unread", -1) >= clocks.get("idle", clocks["created"]))

        checks = []
        def verify(name, good):
            print(("PASS " if good else "FAIL ") + name, flush=True)
            checks.append(bool(good))

        # Genuine stock turns while the receipt path is disabled; no fixture database edits.
        proc = start([])
        try:
            gap, _ = seed()
            for _ in range(38):
                quiet(gap)
            assert dot(gap)
        finally:
            stop(proc)
        proc = start(stack)
        try:
            def unread(sid, clocks=None):
                clocks = get(sid)["time"] if clocks is None else clocks
                return api("POST", f"/rpc/unbound.quiet-view/unread?location[directory]={project}", {"input": {"sessions": [{
                    "id": sid, "idle": clocks.get("idle", 0), "viewed": clocks.get("viewed", 0)
                }]}}, root="output")

            never_seen = api("POST", "/session", {"location": {"directory": str(project)}})["id"]
            prompt(never_seen, "FIXTURE_QUIET", "unbound-wrap-up")
            end(never_seen, 0)
            verify("the first native page can prove an unopened root has no visible reply",
                   until(lambda: not dot(never_seen), 2) and unread(never_seen) == {never_seen: "quiet"})
            for source in ("unbound-wrap-up", "unbound-finish", "unbound-updates"):
                muted, read = seed()
                prompt(muted, "FIXTURE_QUIET", source)
                end(muted, read)
                verify(f"no visible content after {source} is not unread",
                       until(lambda: not dot(muted), 2) and unread(muted) == {muted: "quiet"})
            direct, read = seed()
            api("POST", f"/session/{direct}/prompt", {"text": "FIXTURE_QUIET"})
            end(direct, read)
            verify("the exact routine marker contains no unfolded reply even after an owner input",
                   until(lambda: not dot(direct), 2) and unread(direct) == {direct: "quiet"})
            ahead, read = seed()
            prompt(ahead, "FIXTURE_QUIET", "unbound-look-ahead")
            end(ahead, read)
            verify("a Proactive ledger look-ahead with only the routine reply leaves no dot",
                   until(lambda: not dot(ahead), 2))
            visible_handoff, read = seed()
            sender, _ = seed()
            api("POST", f"/session/{visible_handoff}/prompt", {
                "text": "FIXTURE_VISIBLE", "metadata": {"unbound.from": {"kind": "agent", "sessionID": sender},
                                                      "sessionOrigin": {"sessionID": sender}}})
            end(visible_handoff, read)
            earlier = get(visible_handoff)["time"]
            prompt(visible_handoff, "FIXTURE_QUIET", "unbound-look-ahead")
            end(visible_handoff, read)
            verify("a real handoff answer stays unread through a later exact quiet look-ahead",
                   not until(lambda: not dot(visible_handoff), 0.3) and clock(visible_handoff, "viewed") == read
                   and unread(visible_handoff) == {visible_handoff: "visible"} and unread(visible_handoff, earlier) == {})
            protected, read = seed()
            prompt(protected, "FIXTURE_VISIBLE", "unbound-look-ahead")
            end(protected, read)
            verify("a look-ahead that produced actual prose is not silently read",
                   not until(lambda: not dot(protected), 0.3) and clock(protected, "viewed") == read)
            asked, read = seed()
            prompt(asked, "FIXTURE_QUESTION", "unbound-look-ahead")
            form = until(lambda: api("GET", f"/session/{asked}/form"))
            assert form
            verify("the read-only badge query sees a pending card without a new ending",
                   unread(asked) == {asked: "visible"})
            api("POST", f"/session/{asked}/form/{form[0]['id']}/reply", {"answer": {"q0": "First"}})
            end(asked, read)
            verify("a look-ahead question remains unread even after its card is answered",
                   not until(lambda: not dot(asked), 0.3) and clock(asked, "viewed") == read)
            clean, read = seed()
            mark(clean, {"kept": "yes", "unbound.unread": read - 1})
            last = quiet(clean, ledger=True)
            verify("ledger context plus quiet work leaves no dot", until(lambda: not dot(clean), 2))
            print(f"Fixture observed the receipt by {int(time.time() * 1000) - last} ms after idle.", flush=True)
            verify("an expired manual mark is not rewritten", get(clean)["metadata"].get("unbound.unread") == read - 1)
            headers = {"Authorization": "Basic " + base64.b64encode(b"opencode:fixture").decode(),
                       "Content-Type": "application/json"}
            request = urllib.request.Request(
                f"http://127.0.0.1:{port}/api/rpc/unbound.quiet-view/ownerViews?location[directory]={project}",
                headers=headers, data=json.dumps({"input": {"sessions": [{"id": clean, "viewed": last}]}}).encode())
            with urllib.request.urlopen(request, timeout=5) as reply:
                verify("the synthetic view did not replace the owner's real visit", json.load(reply)["output"] == {clean: read})
            for _ in range(6):
                quiet(clean)
            verify("consecutive turns do not require waiting for each view receipt", until(lambda: not dot(clean), 2))
            previous = clock(clean, "idle")
            prompt(clean, "FIXTURE_SUFFIX", "subagent")
            end(clean, previous)
            verify("a terminal quiet suffix folds the final background prose for the dot",
                   until(lambda: not dot(clean), 2))
            substantive, read = seed()
            prompt(substantive, "FIXTURE_WRAPPED_NEWS", "subagent")
            end(substantive, read)
            verify("substantive wrapped background news keeps its unread dot",
                   not until(lambda: not dot(substantive), 0.3) and clock(substantive, "viewed") == read)
            mixed, read = seed()
            prompt(mixed, "FIXTURE_MIXED_NEWS", "subagent")
            end(mixed, read)
            quiet(mixed)
            verify("a routine footer cannot mark substantive wrapped news or the following quiet turn read",
                   not until(lambda: not dot(mixed), 0.5) and clock(mixed, "viewed") == read)
            for key in QUIET_REVIEW_CASES:
                reviewed, read = seed()
                prompt(reviewed, f"QUIET_REVIEW_{key}", "subagent")
                end(reviewed, read)
                visible = QUIET_REPLIES[key]["alert"]
                verify(f"shared contract unread: {key}",
                       (not until(lambda: not dot(reviewed), 0.5) and clock(reviewed, "viewed") == read)
                       if visible else until(lambda: not dot(reviewed), 2))
            previous = clock(clean, "idle")
            prompt(clean, "FIXTURE_SUFFIX")
            end(clean, previous)
            verify("the same suffix in an owner’s turn does not suppress unread",
                   not until(lambda: not dot(clean), 0.3))
            for source, state in (("subagent", "error"), ("subagent", "cancelled"), ("unbound-updates", None),
                                  ("unbound-result-return", None), ("unbound-wrap-up", None)):
                protected, read = seed()
                prompt(protected, "FIXTURE_SUFFIX", source, **({"state": state} if state else {}))
                end(protected, read)
                quiet(protected)
                verify(f"the suffix after {source} {state or 'note'} cannot clear unread",
                       not until(lambda: not dot(protected), 0.3) and clock(protected, "viewed") == read)
            quiet(gap)
            verify("more than a page of missed quiet receipts is recoverable", until(lambda: not dot(gap), 2))
            for case in ("manual mark", "visible reply", "failure", "question"):
                sid, read = seed()
                if case == "manual mark":
                    mark(sid, {"kept": "yes", "unbound.unread": read})
                    assert dot(sid)
                elif case == "visible reply":
                    prompt(sid, "FIXTURE_VISIBLE", "subagent")
                    end(sid, read)
                elif case == "failure":
                    prompt(sid, "FIXTURE_FAILURE", "subagent")
                    end(sid, read)
                    assert get(sid)["outcome"] == "failed"
                else:
                    prompt(sid, "FIXTURE_QUESTION", "subagent")
                    form = until(lambda: api("GET", f"/session/{sid}/form"))
                    assert form and clock(sid, "viewed") == read
                    api("POST", f"/session/{sid}/form/{form[0]['id']}/reply", {"answer": {"q0": "First"}})
                    end(sid, read)
                for _ in range(3):
                    quiet(sid)
                verify(case + " survives later quiet turns", not until(lambda: not dot(sid), 0.3) and clock(sid, "viewed") == read)
                if case == "manual mark":
                    mark(sid, {"kept": "yes"})
                    view(sid, clock(sid, "idle"))
                    quiet(sid)
                    verify("the owner's read clears the mark and later quiet remains clear",
                           until(lambda: not dot(sid), 2) and get(sid)["metadata"] == {"kept": "yes"})
            external, read = seed()
            form = api("POST", f"/session/{external}/form", {
                "title": "Outside the transcript", "fields": [{"key": "choice", "type": "string",
                    "title": "Pick", "options": [{"value": "one", "label": "One"}, {"value": "two", "label": "Two"}]}]})
            api("POST", f"/session/{external}/form/{form['id']}/reply", {"answer": {"choice": "one"}})
            quiet(external)
            verify("an external card that disappears before the ending preserves its dot", not until(lambda: not dot(external), 0.3))
            card_before_restart, card_read = seed()
            other_form = api("POST", f"/session/{card_before_restart}/form", {
                "title": "Outside the transcript", "fields": [{"key": "answer", "type": "string"}]})
            api("POST", f"/session/{card_before_restart}/form/{other_form['id']}/reply", {"answer": {"answer": "OK"}})
            stop(proc)
            proc = start(stack)
            quiet(external)
            verify("the same card is still protected after restart", not until(lambda: not dot(external), 0.3) and clock(external, "viewed") == read)
            quiet(card_before_restart)
            verify("a card before restart protects the first quiet ending even when there is no earlier unread ending",
                   not until(lambda: not dot(card_before_restart), 0.3) and clock(card_before_restart, "viewed") == card_read)
            assert all(checks), "unread contract failed"
        except BaseException:
            print(log_path.read_text()[-4000:])
            raise
        finally:
            stop(proc)
            model.shutdown()


if __name__ == "__main__":
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("opencode")
    args.add_argument("--role", type=Path, default=Path(__file__).resolve().parent)
    args.add_argument("--proactive", type=Path)
    args.add_argument("--onscreen", type=Path)
    options = args.parse_args()
    assert subprocess.check_output([options.opencode, "--version"], text=True).strip().removeprefix("opencode v") == "2.6.7"
    run(options.opencode, options.role, options.proactive, options.onscreen)
