#!/usr/bin/env python3
"""Runs the watch for forgotten work on stock OpenCode with scripted models. --role is the coordinator plugin's folder."""
import argparse, base64, http.server, json, os, re, socket, socketserver, subprocess, sys, tempfile, threading, time
import urllib.error, urllib.request
from datetime import datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

from test_background_2_6_6 import _public_key

HERE = Path(__file__).resolve().parent
PASSWORD = "fixture-only"


class Model:
    """main plays every conversation; judge answers the watch."""
    def __init__(self):
        self.calls, self.verdict, self.fail, self.hang = [], "PROBLEM", False, threading.Event()
        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def do_GET(self): self.send_error(404)

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                last = json.dumps(next((m["content"] for m in reversed(body["messages"]) if m["role"] == "user"), ""))
                owner.calls.append((body["model"], last))
                judge = body["model"] == "judge"
                if (owner.fail and "Title" not in last and not judge) or (judge and owner.verdict is None):
                    self.send_response(400); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(b'{"error":{"message":"Scripted failure"}}'); return
                if "HANG" in last and body.get("tools"): owner.hang.wait(60)
                weak = judge and "stopped here, and nothing is running" in last
                text = ("PROBLEM" if "half of it" in last else "FINE") if weak else owner.verdict if judge else "The task called Hanging worker went quiet; I looked into it." if "task-updates" in last else \
                    "The upload is running. I'll check back in ten minutes." if "PROMISE" in last else "<quiet>One piece is in, two are still running.</quiet>" if "PIECE" in last else "Should I book it?" if "QUESTION" in last else "I have half of it." if "HALF" in last else "Done."
                # LEDGER <base64> makes the model send exactly that to the ledger tool.
                plan = body.get("tools") and body["messages"][-1]["role"] != "tool" and re.search(r"LEDGER (\S+?)[\"\\]", last + '"')
                delta = {"tool_calls": [{"index": 0, "id": "call_1", "type": "function", "function": {"name": "ledger", "arguments": base64.b64decode(plan[1]).decode()}}]} if plan else {"content": text}
                self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
                try:
                    for choice in ({"delta": {"role": "assistant", **delta}, "finish_reason": None}, {"delta": {}, "finish_reason": "tool_calls" if plan else "stop"}):
                        self.wfile.write(f"data: {json.dumps({'id': 'x', 'object': 'chat.completion.chunk', 'created': 1, 'model': 'm', 'choices': [{'index': 0, **choice}]})}\n\n".encode())
                    self.wfile.write(b"data: [DONE]\n\n")
                except OSError: pass
        self.server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (f": {detail}" if not ok else ""), flush=True)
    check.failed += not ok
check.failed = 0


def wait(fn, seconds=20):
    end = time.time() + seconds
    while time.time() < end:
        value = fn()
        if value: return value
        time.sleep(0.2)
    return fn()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--opencode", required=True)
    parser.add_argument("--role", required=True)
    parser.add_argument("--bundle", type=Path, help="Run a Proactive package archive instead of the source directory")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw:
        root = Path(raw).resolve(); project, second, home = root / "files", root / "second", root / "home"
        for path in (project, second, home / ".config/opencode", root / "tmp", root / "probe"): path.mkdir(parents=True)
        for path in (project, second): subprocess.run(["git", "init", "-q", str(path)], check=True)
        pushes = root / "push.jsonl"
        (root / "probe/package.json").write_text(json.dumps({"name": "probe", "version": "1.0.0", "type": "module", "exports": {".": "./index.mjs", "./server": "./index.mjs"}}))
        (root / "probe/index.mjs").write_text('import fs from "node:fs"\nexport default { id: "test.probe", async setup(ctx) { await ctx.experimental.push.hook("send", (e) => {'
            f' fs.appendFileSync({json.dumps(str(pushes))}, JSON.stringify({{ type: e.type, id: e.id, title: e.title, body: e.body, sessionID: e.sessionID }}) + "\\n"); e.skip = true }}) }} }}\n')
        model = Model()
        provider = lambda url, models: {"name": "p", "package": "aisdk:@ai-sdk/openai-compatible", "settings": {"baseURL": url, "apiKey": "fixture"},
            "models": {n: {"name": n, "capabilities": {"tools": True}} for n in models}}
        url = f"http://127.0.0.1:{model.server.server_address[1]}/v1"
        limits = {"quiet": 5000, "tool": 5000, "failed": 2000, "cut": 1000, "promised": 3000, "worded": 14_000, "unseen": 25_000, "passed": 4000, "certain": 60_000, "schedule": 5000, "remind": {"after": [86_400_000], "gap": 1000}}
        proactive = "file:" + str(args.bundle.resolve(strict=True)) if args.bundle else f"file://{HERE}"
        (home / ".config/opencode/opencode.json").write_text(json.dumps({
            "plugins": [{"package": proactive, "options": {"watchLimits": limits, "watchTickMs": 1000}}, f"file://{root / 'probe'}",
                        {"package": f"file://{Path(args.role).resolve()}", "options": {"quietView": True, "updates": {"graceSeconds": {"needs_you": 1, "failed": 1, "result": 1, "stalled": 1}}}}],
            "model": "fix/main", "providers": {"fix": provider(url, ("main", "judge")), "openai": provider(url, ("paid",))}}))
        with socket.socket() as s: s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]
        # Role needs the managed loopback address to register owner-view provenance.
        (home / ".config/opencode/service.json").write_text(json.dumps({"hostname": "127.0.0.1", "port": port, "password": PASSWORD}))
        start = lambda: subprocess.Popen([args.opencode, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=project,
            env={"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(root / "tmp"), "OPENCODE_PASSWORD": PASSWORD, "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"},
            stdout=(root / "out").open("a"), stderr=subprocess.STDOUT)
        process = start()
        auth = "Basic " + base64.b64encode(f"opencode:{PASSWORD}".encode()).decode()

        def call(method, path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(),
                headers={"Authorization": auth, "Content-Type": "application/json"})
            try:
                raw = urllib.request.urlopen(request, timeout=30).read(); return json.loads(raw) if raw else None
            except urllib.error.HTTPError as error: return {"error": error.read().decode()[:300], "status": error.code}
        rpc = lambda method, body=None: call("POST", f"/api/rpc/unbound.proactive/{method}?location[directory]={project}", {"input": body or {}})
        settings = lambda **more: rpc("updateBackground", {"settings": more})["output"]
        new = lambda title, **more: call("POST", "/api/session", {"title": title, "location": {"directory": str(project)}, **more})["data"]["id"]
        prompt = lambda sid, text: call("POST", f"/api/session/{sid}/prompt", {"text": text})
        messages = lambda sid: call("GET", f"/api/session/{sid}/message")["data"]
        def mark_read(sid):
            idle = call("GET", f"/api/session/{sid}")["data"]["time"]["idle"]
            response = call("POST", f"/api/session/{sid}/view", {"idle": idle})
            assert not response or "error" not in response, response
            viewed = call("GET", f"/api/session/{sid}")["data"]["time"].get("viewed", 0)
            assert viewed >= idle, (idle, viewed)
        notes = lambda sid: [m for m in messages(sid) if m["type"] == "synthetic" and "task-updates" in m["text"]]
        phone = lambda: [p for p in map(json.loads, pushes.read_text().splitlines()) if p["id"].startswith("unbound")] if pushes.exists() else []
        judged = lambda: sum(name == "judge" and "stopped here, and nothing is running" not in text for name, text in model.calls)
        try:
            def ready():
                try: return "data" in (call("GET", "/api/session?limit=1") or {})
                except (urllib.error.URLError, ConnectionError): return None
            wait(ready)
            names = ("test.probe", "unbound.proactive", "unbound-role-selector")
            state = lambda: {p["id"]: p["state"]["status"] for p in call("GET", f"/api/plugin?location[directory]={project}")["data"] if p["id"] in names}
            wait(lambda: len(state()) == 3); check("all three plugins load", state() == dict.fromkeys(names, "active"), state())
            owner_views = call("POST", f"/api/rpc/unbound.quiet-view/ownerViews?location[directory]={project}", {"input": {"sessions": []}})
            assert owner_views.get("output") == {}, owner_views
            main_id = new("Everything", metadata={"unbound.sidebar": {"primary": True}})
            call("GET", f"/api/session?directory={second}"); call("GET", f"/api/plugin?location[directory]={second}")
            now = datetime.now(ZoneInfo("America/New_York")); hhmm = lambda minutes: (now + timedelta(minutes=minutes)).strftime("%H:%M")
            on = settings(enabled=True, model="fix/judge", quietOn=True, quietStart=hhmm(120), quietEnd=hhmm(240))
            check("one model does everything", on["ok"] and on["settings"]["watchOn"] and on["settings"]["model"] == "fix/judge", on)

            # Hooks only run for a registered phone. The probe stops every notification, so nothing reaches this address.
            call("PUT", "/api/experimental/push/device/0b0c6c3e-6a0f-4b1c-9a51-2f3c1c9d0a11", {"callbackURL": "https://127.0.0.1:9/x",
                "expiresAt": int(time.time() * 1000) + 86400000, "publicKey": _public_key(), "platform": "ios", "name": "fixture"})

            # A schedule that fails every time, checked at the end
            owner = new("Price watch"); made = call("POST", "/api/experimental/automation", {"sessionID": owner, "name": "New prices", "trigger": {"type": "every", "every": "15 seconds"}, "action": {"type": "code", "code": "throw new Error('The shop did not answer')"}})

            # A worker that hangs
            worker = new("Hanging worker", parentID=main_id); prompt(worker, "HANG")
            wait(lambda: notes(main_id), 30); time.sleep(8)
            found = notes(main_id)
            check("a silent worker reaches its coordinator once", len(found) == 1 and "Hanging worker" in found[0]["text"] and "no activity" in found[0]["text"], found)
            check("the local model was asked once", judged() == 1, judged())
            check("the phone stays silent when the coordinator knows", not phone(), phone())
            model.hang.set(); time.sleep(4)

            # A promise with nothing running
            promise = new("Release day"); prompt(promise, "PROMISE")
            wait(lambda: notes(promise), 25); time.sleep(6)
            check("a broken promise wakes its own chat once", len(notes(promise)) == 1, len(notes(promise)))
            model.verdict = "FINE"; before = judged()
            fine = new("Fine as it is"); prompt(fine, "PROMISE"); wait(lambda: judged() > before, 25); time.sleep(5)
            check("what the local model calls fine wakes nobody", not notes(fine) and judged() == before + 1, [len(notes(fine)), judged() - before])
            half, done = new("Odd ending"), new("Finished"); prompt(half, "HALF"); prompt(done, "Hello")
            wait(lambda: notes(half), 25); time.sleep(3)
            check("wording the rules don't know is left to the local model", len(notes(half)) == 1 and not notes(done), [len(notes(half)), len(notes(done))])
            model.verdict = None
            unsure = new("Judge is down"); prompt(unsure, "PROMISE")
            time.sleep(8); check("words alone wait while the local model is away", not notes(unsure))
            check("a finding passes when the local model stays away", wait(lambda: notes(unsure), 25))
            model.verdict = "PROBLEM"

            # Reading texts is a schedule in Everything, but it continues nothing there
            schedules = lambda: sorted(a["name"] for a in call("GET", "/api/experimental/automation")["data"] if a["sessionID"] == main_id)
            rpc("updateBackground", {"settings": {"textsOn": True}})
            check("a schedule that can't be made leaves the others as they were",
                  schedules() == ["Check-in", "Morning brief", "Quiet hours catch-up"], schedules())
            texts = call("POST", "/api/experimental/automation", {"sessionID": main_id, "name": "New texts", "trigger": {"type": "cron", "cron": "*/5 * * * *", "tz": "America/New_York"}, "action": {"type": "code", "code": 'return await tools.unbound_proactive_texts({ step: "start" })'}})
            prompt(main_id, "PROMISE")
            check("a broken promise in Everything is noticed while texts are read", "error" not in texts and wait(lambda: any("said it would continue" in m["text"] for m in notes(main_id)), 25), [texts, notes(main_id)])
            rpc("updateBackground", {"settings": {"textsOn": False}})

            # A message that ended in an error
            lost = new("Lost message"); model.fail = True; prompt(lost, "Move the dentist")
            wait(lambda: notes(lost), 25); told = wait(lambda: phone(), 25); time.sleep(5)
            # The coordinator plugin gives a reminder again when the turn that read it failed, at most three times. OpenCode's own "Failed" alerts aren't counted here.
            check("a failed turn is retried a few times, and the phone is told once", 1 <= len(notes(lost)) <= 4 and [p["title"] for p in phone()] == ["Lost message"], [len(notes(lost)), phone()])
            model.fail = False

            # A question nobody opened, and one that was read
            calls = len([1 for name, _ in model.calls if name == "main"])
            unread, read = new("Unread question"), new("Read question")
            for sid in (unread, read): prompt(sid, "QUESTION")
            asked_at = time.time()
            wait(lambda: any(m["type"] == "idle" for m in messages(read))); mark_read(read)
            time.sleep(8); check("an unread question waits while he is away", len(phone()) == 1, phone())
            elsewhere = new("Elsewhere"); prompt(elsewhere, "Hello")
            wait(lambda: len(phone()) > 1, 10); check("it comes sooner once he writes elsewhere", len(phone()) == 2 and time.time() - asked_at < 24, phone())
            time.sleep(4)
            check("an unread question goes to the phone once, without a paid model", [p["title"] for p in phone()] == ["Lost message", "Unread question"] and not notes(unread), phone())

            # Questions and approvals from another project share one reminder. An answer takes them off.
            mark_read(unread)
            def ask(title, path, body):
                sid = call("POST", "/api/session", {"title": title, "location": {"directory": str(second)}, "permissions": [{"action": "*", "resource": "*", "effect": "ask"}]})["data"]["id"]
                prompt(sid, "Hello"); wait(lambda: any(m["type"] == "idle" for m in messages(sid)))
                return sid, call("POST", f"/api/session/{sid}/{path}", body)["data"]["id"]
            approval, form = ask("Website", "permission", {"action": "bash", "resources": ["npm publish"]}), ask("Taxes", "form", {"title": "Pick", "mode": "form", "fields": [{"key": "x", "type": "string", "title": "Which account?"}]})
            time.sleep(1); prompt(elsewhere, "Hello"); wait(lambda: len(phone()) > 2, 12); time.sleep(4); shared = phone()[2:]
            check("two open requests in another project give one reminder", len(shared) == 1 and shared[0]["title"] == "2 things still need you" and shared[0]["body"].splitlines() == ["Website: approval for bash: npm publish", "Taxes: Which account?"] and shared[0]["sessionID"] == approval[0], shared)
            answered = (call("POST", f"/api/session/{approval[0]}/permission/{approval[1]}/reply", {"decision": "once"}), call("DELETE", f"/api/session/{form[0]}/form/{form[1]}?message=Not+now"))
            left = lambda: [call("GET", f"/api/session/{sid}/{kind}")["data"] for sid, kind in ((approval[0], "permission"), (form[0], "form"))]
            time.sleep(3); check("both are answered, and nothing more is sent", left() == [[], []] and len(phone()) == 3, [answered, left(), phone()[3:]])

            # Money, pause and switch
            paid = new("On a paid model", model={"providerID": "openai", "id": "paid"}); prompt(paid, "PROMISE"); before = judged(); time.sleep(18)
            check("a chat that could cost money is never woken, and a guess about it stays off the phone", not notes(paid) and len(phone()) == 3 and judged() == before, [len(notes(paid)), phone(), judged() - before])
            for name, off, back in (("the switch", {"watchOn": False}, {"watchOn": True}), ("pause", {"paused": True}, {"paused": False}), ("quiet hours", {"quietStart": hhmm(-60), "quietEnd": hhmm(60)}, {"quietStart": hhmm(120), "quietEnd": hhmm(240)})):
                settings(**off); before = len(model.calls), len(phone())
                silent = new(f"During {name}"); prompt(silent, "PROMISE"); wait(lambda: any(m["type"] == "idle" for m in messages(silent))); asked = judged(); time.sleep(8)
                check(f"{name} stops the watch", not notes(silent) and judged() == asked and len(phone()) == before[1])
                call("DELETE", f"/api/session/{silent}"); settings(**back)
            counts = rpc("getBackground")["output"]["watched"]
            check("the server keeps daily counts", sum(day["woke"] for day in counts.values()) >= 4 and sum(day["phone"] for day in counts.values()) >= 2, counts)
            (root / "key").write_text("fixture")
            replay = subprocess.run(["node", str(HERE / "watch-replay.mjs"), f"http://127.0.0.1:{port}", url, "judge", "low", "1"], env={"PATH": os.environ["PATH"], "OC_PASSWORD": PASSWORD, "KEY_FILE": str(root / "key")}, capture_output=True, text=True)
            result = json.loads(replay.stdout or "{}")
            check("the replay reads every conversation and prints only counts", result.get("sessions", 0) >= 9 and not result["unreadable"] and "Lost message" not in replay.stdout, [replay.stdout, replay.stderr[-500:]])

            # A schedule that keeps failing, and a chat that a restart cut off
            check("a schedule that keeps failing wakes its chat", wait(lambda: notes(owner), 40) and "The shop did not answer" in notes(owner)[0]["text"], [made, notes(owner)])
            time.sleep(8); check("it is told once", len(notes(owner)) == 1, len(notes(owner)))
            model.hang.clear(); cut = new("Cut off"); prompt(cut, "HANG"); wait(lambda: any("HANG" in text for _, text in model.calls[-3:]))
            team = new("Team"); helper = new("Helper", parentID=team); prompt(helper, "HANG helper"); wait(lambda: any("HANG helper" in text for _, text in model.calls)); time.sleep(1)
            process.terminate(); process.wait(timeout=15); model.hang.set(); before = len(phone()); process = start(); wait(ready); call("GET", f"/api/plugin?location[directory]={project}")
            check("a chat that a restart cut off is woken", wait(lambda: notes(cut), 40) and "restarted" in notes(cut)[0]["text"], notes(cut))
            check("and it goes on", wait(lambda: any(m["type"] == "idle" for m in messages(cut))) and len(phone()) == before, phone()[before:])
            check("a cut-off worker reaches its coordinator once", wait(lambda: notes(team), 40) and wait(lambda: any(m["type"] == "idle" for m in messages(team))) and "Helper" in notes(team)[0]["text"], notes(team))
            time.sleep(5); told = len(notes(team)); prompt(team, "PROMISE")
            check("the worker doesn't hide what its coordinator forgets later", told == 1 and wait(lambda: len(notes(team)) == 2, 25), [told, len(notes(team))])

            # A coordinator answers a worker's report with a line that the app hides. Its question before that still counts.
            ends = lambda sid: [m["time"]["created"] for m in messages(sid) if m["type"] == "idle"]
            def turn(sid, send): before = len(ends(sid)); send(); wait(lambda: len(ends(sid)) > before)
            piece = lambda sid: turn(sid, lambda: call("POST", f"/api/session/{sid}/synthetic", {"text": "PIECE", "metadata": {"source": "fixture"}, "resume": True}))
            before = len(phone()); trip = new("Trip"); turn(trip, lambda: prompt(trip, "QUESTION"))
            stopped = call("GET", f"/api/session/{trip}")["data"]["time"]["idle"]
            check("a turn's end has the same time in the chat and in its messages", stopped == ends(trip)[0], [stopped, ends(trip)])
            piece(trip); check("the coordinator hides its line", "<quiet>" in json.dumps(messages(trip)))
            turn(elsewhere, lambda: prompt(elsewhere, "Hello")); wait(lambda: len(phone()) > before, 15); time.sleep(3)
            check("a question behind a hidden line reaches the phone once, in its own words", [(p["title"], p["body"]) for p in phone()[before:]] == [("Trip", "Still needs you: Should I book it?")], phone()[before:])
            piece(trip); time.sleep(3); hotel = new("Hotel"); turn(hotel, lambda: prompt(hotel, "QUESTION")); time.sleep(1); turn(elsewhere, lambda: prompt(elsewhere, "Hello"))
            wait(lambda: len(phone()) > before + 1, 15); time.sleep(3); both = phone()[before + 1:]
            check("it stays on the list through more hidden lines", len(both) == 1 and both[0]["body"].splitlines() == ["Trip: Should I book it?", "Hotel: Should I book it?"], both)

            # What the ledger finds by looking ahead reaches its conversation once. Needs a coordinator plugin with a ledger.
            role = lambda name, body=None: call("POST", f"/api/rpc/unbound.role-selector/{name}?location[directory]={project}", {"input": body or {}})
            if "output" in role("getLookAhead"):
                aheads = lambda sid: [m for m in messages(sid) if m["type"] == "synthetic" and "look ahead" in m["text"]]
                shed = call("POST", "/api/session", {"title": "Shed", "location": {"directory": str(second)}, "metadata": {"unbound.sidebar": {"primary": True}}})["data"]["id"]
                before = len(phone()); turn(shed, lambda: prompt(shed, "LEDGER " + base64.b64encode(json.dumps({"ledgers": [{"text": "Shed", "steps": [{"text": "Prices"}, {"text": "Shed stands", "milestone": True, "due": time.strftime("%Y-%m-%d", time.localtime(time.time() + 86400))}]}]}).encode()).decode()))
                check("a date that comes close wakes the chat in its own project", wait(lambda: aheads(shed), 20) and "Still open before it" in aheads(shed)[0]["text"], [messages(shed)[-2:], role("getLookAhead")])
                time.sleep(6); check("once, and not on the phone", len(aheads(shed)) == 1 and role("getLookAhead")["output"]["items"] == [] and len(phone()) == before, [len(aheads(shed)), role("getLookAhead"), phone()[before:]])

                # What a chat wrote down as waiting for the owner counts like an open question, until the owner writes there.
                before = len(phone()); fence = new("Fence"); turn(fence, lambda: prompt(fence, "LEDGER " + base64.b64encode(json.dumps({"requests": [{"text": "Build the fence", "state": "waiting", "ask": "Pick the wood"}]}).encode()).decode()))
                turn(elsewhere, lambda: prompt(elsewhere, "Hello")); wait(lambda: any("Pick the wood" in p["body"] for p in phone()[before:]), 20); time.sleep(3)
                about = [p for p in phone()[before:] if "Pick the wood" in p["body"]]
                check("a line that waits in the ledger is reminded of once", len(about) == 1, [phone()[before:], role("getOpenRequests")])
                turn(fence, lambda: prompt(fence, "Hello")); time.sleep(5)
                check("it isn't told again once the owner wrote there", len([p for p in phone()[before:] if "Pick the wood" in p["body"]]) == 1, phone()[before:])
            else: print("SKIP the look ahead: this coordinator plugin has no ledger")
            check("no plugin errors", "unbound watch:" not in (root / "out").read_text())
        finally:
            model.hang.set(); process.terminate(); process.wait(timeout=10)
            if check.failed or sys.exc_info()[0]: print((root / "out").read_text()[-2500:])
    print("FAILED" if check.failed else "ALL PASSED"); sys.exit(bool(check.failed))


if __name__ == "__main__":
    main()
