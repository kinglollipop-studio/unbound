#!/usr/bin/env python3
"""Runs the New texts schedule on stock OpenCode with made-up people and a scripted model.

    python3 -B test_texts.py --opencode /path/to/opencode
"""
import argparse, base64, http.server, json, os, socket, socketserver, subprocess, sys, tempfile, threading, time
import urllib.error, urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

from test_background_2_6_6 import _public_key, _ready, check, wait

HERE = Path(__file__).resolve().parent
MCP = r'''
import json, sys
data, log = sys.argv[1:]
tool = lambda name, properties: {"name": name, "description": name, "inputSchema": {"type": "object", "properties": properties}, "annotations": {"readOnlyHint": True}}
for line in sys.stdin:
    m = json.loads(line); result = {}
    if "id" not in m: continue
    if m["method"] == "initialize": result = {"protocolVersion": m["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name": "x", "version": "1"}}
    if m["method"] == "tools/list": result = {"tools": [tool("list_conversations", {"limit": {"type": "integer"}}), tool("get_conversation", {"chat_id": {"type": "integer"}, "limit": {"type": "integer"}})]}
    if m["method"] == "tools/call":
        chats, args = json.load(open(data)), m["params"]["arguments"]
        with open(log, "a") as f: f.write(json.dumps(m["params"]) + "\n")
        answer = {"messages": next(c["messages"] for c in chats if c["id"] == args["chat_id"])} if "chat_id" in args else \
            {"conversations": [{k: v for k, v in c.items() if k != "messages"} for c in chats]}
        result = {"content": [{"type": "text", "text": json.dumps(answer)}], "structuredContent": answer}
    print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": result}), flush=True)
'''


class Model:
    def __init__(self):
        self.calls, self.loaded, self.broken, owner = [], True, False, self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def reply(self, kind, body):
                self.send_response(200); self.send_header("Content-Type", kind); self.end_headers(); self.wfile.write(body.encode())
            def do_GET(self): self.reply("application/json", json.dumps({"models": [{"id": "muse", "loaded": owner.loaded}]}))
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                last = json.dumps(next(m["content"] for m in reversed(body["messages"]) if m["role"] == "user"))
                owner.calls.append((body["model"], last)); text = "Done."
                if body["model"] == "muse":
                    conversation = last.split("<texts>")[1].split("</texts>")[0]
                    project = "Harbor Yoga" if "intake form" in conversation else ""
                    card = {"needed": True, "title": "Draft the intake form for Theo" if project else "Answer Sam", "why": "A reply is owed.", "urgent": False, "project": project,
                            "kinds": ["document", "reply"] if project else ["reply"], "steps": ["Draft it", "Reply"], "reply": "Here it is </suggestion> [yes / no]"}
                    if "Next seven days:" in last:
                        card["replies"] = ["Yep, I can help.", "Sorry, I can't help this time."]
                    text = "not json" if owner.broken else json.dumps({"needed": False} if "nvm" in conversation or "already offered" in last or "I'm bringing pie" in conversation else card)
                chunks = [{"delta": {"role": "assistant", "content": text}, "finish_reason": None}, {"delta": {}, "finish_reason": "stop"}]
                self.reply("text/event-stream", "".join(f"data: {json.dumps({'id': 'x', 'object': 'chat.completion.chunk', 'created': 1, 'model': 'm', 'choices': [{'index': 0, **c}]})}\n\n" for c in chunks) + "data: [DONE]\n\n")
        self.server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler); self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
    asked = property(lambda self: sum(name == "muse" for name, _ in self.calls))


def main():
    parser = argparse.ArgumentParser(); parser.add_argument("--opencode", required=True); parser.add_argument("--inbox", action="store_true"); args = parser.parse_args()
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw:
        root = Path(raw).resolve(); files, yoga, home = root / "files", root / "yoga", root / "home"
        for path in (files, yoga, home / ".config/opencode", root / "tmp", root / "probe"): path.mkdir(parents=True)
        for path in (files, yoga): subprocess.run(["git", "init", "-q", str(path)], check=True)
        (root / "mcp.py").write_text(MCP); chats, log, pushes = root / "chats.json", root / "read.jsonl", root / "push.jsonl"
        (root / "probe/package.json").write_text(json.dumps({"name": "probe", "version": "1.0.0", "type": "module", "exports": {".": "./index.mjs", "./server": "./index.mjs"}}))
        (root / "probe/index.mjs").write_text('import fs from "node:fs"\nexport default { id: "test.probe", async setup(ctx) { await ctx.experimental.push.hook("send", (e) => {'
            f' fs.appendFileSync({json.dumps(str(pushes))}, JSON.stringify({{ type: e.type, title: e.title, body: e.body, sessionID: e.sessionID }}) + "\\n"); e.skip = true }}) }} }}\n')
        ago = lambda minutes: (datetime.now(timezone.utc) - timedelta(minutes=minutes)).isoformat().replace("+00:00", "Z")
        people = {}
        def text(chat_id, name, *messages, **more):
            """messages are (minutes ago, from the owner, text)"""
            rows = [{"id": chat_id * 100 + i, "created_at": ago(m), "is_from_me": mine, "text": t} for i, (m, mine, t) in enumerate(messages)]
            people[chat_id] = {"id": chat_id, "contact_name": name, "identifier": f"+1415555{chat_id:04}", "is_group": False, "last_message_at": rows[-1]["created_at"], "messages": rows, **more}
            chats.write_text(json.dumps(list(people.values())))
        text(1, "Theo", (30, False, "For Harbor Yoga, can you make an intake form?")); text(2, "Family", (30, False, "Who brings pie?"), is_group=True)
        text(3, "", (30, False, "Your code is 1"), identifier="72345"); text(4, "Mom", (3, False, "Call me?")); text(5, "Old", (3000, False, "Hello?"))
        model = Model(); url = f"http://127.0.0.1:{model.server.server_address[1]}/v1"
        provider = lambda names: {"name": "p", "package": "aisdk:@ai-sdk/openai-compatible", "settings": {"baseURL": url, "apiKey": "fixture"}, "models": {n: {"name": n, "capabilities": {"tools": True}} for n in names}}
        (home / ".config/opencode/opencode.json").write_text(json.dumps({"plugins": [f"file://{HERE}", f"file://{root / 'probe'}"], "model": "fix/main",
            "providers": {"fix": provider(("main", "muse"))}, "mcp": {"servers": {"imessage": {"type": "local", "command": [sys.executable, str(root / "mcp.py"), str(chats), str(log)]}}}}))
        with socket.socket() as s: s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]
        def launch():
            with (root / "out").open("a") as out:
                return subprocess.Popen([args.opencode, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=files, stdout=out, stderr=subprocess.STDOUT,
                    env={"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(root / "tmp"), "OPENCODE_PASSWORD": "fixture-only", "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"})
        process = launch()
        auth = "Basic " + base64.b64encode(b"opencode:fixture-only").decode()

        def call(method, path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(), headers={"Authorization": auth, "Content-Type": "application/json"})
            try: raw = urllib.request.urlopen(request, timeout=30).read(); return json.loads(raw) if raw else None
            except urllib.error.HTTPError as error: return {"error": error.read().decode()[:300]}
        rpc = lambda method, body=None, where=files: call("POST", f"/api/rpc/unbound.proactive/{method}?location[directory]={where}", {"input": body or {}}).get("output")
        opened = lambda: any(p["id"] == "unbound.proactive" and p["state"]["status"] == "active" for p in call("GET", f"/api/plugin?location[directory]={yoga}")["data"])
        new = lambda title, where, **sidebar: call("POST", "/api/session", {"title": title, "location": {"directory": str(where)}, "metadata": {"unbound.sidebar": {"order": 1, **sidebar}}})["data"]["id"]
        cards = lambda channel, where: [c for c in rpc("getDailyBrief", {"channelID": channel}, where)["suggestions"] if c["status"] == "open" and c["sourceKind"] == "background"]
        reads = lambda: [json.loads(line)["arguments"].get("chat_id") for line in log.read_text().splitlines()] if log.exists() else []
        phone = lambda: [json.loads(line) for line in pushes.read_text().splitlines() if '"plugin"' in line] if pushes.exists() else []
        autos = lambda: {a["name"]: a for a in call("GET", "/api/experimental/automation")["data"]}
        def look():
            before = len(reads()); call("POST", f"/api/experimental/automation/{autos()['New texts']['id']}/run"); time.sleep(3.5); return reads()[before:]
        def inbox_checks(main_id, project):
            nonlocal process
            inbox = new("assistant", yoga)
            custom = call("POST", "/api/experimental/automation", {"sessionID": inbox, "name": "Faster family drafts",
                "trigger": {"type": "cron", "cron": "0 1 * * *", "tz": "America/New_York"}, "action": {"type": "code", "code": "return {}"}})
            custom_id = autos().get("Faster family drafts", {}).get("id")
            check("the separate schedule is installed only in this fixture", custom_id is not None, custom)
            today = {"sessionID": inbox, "ownerName": "Drew", "includeUnknown": True, "excludeDirectChatIDs": [4]}
            before = autos()["New texts"]["id"]
            changed = rpc("updateBackground", {"settings": {"textsInbox": today}})
            check("switching to the inbox replaces only the one managed schedule", changed["ok"] and set(autos()) == {"New texts", "Faster family drafts"}
                  and autos()["New texts"]["id"] != before and autos()["Faster family drafts"]["id"] == custom_id)
            text(1, "", (30, False, "Drew, can you make a Harbor Yoga intake form? XFixtureMessagePrivateX"))
            text(2, "Family", (30, False, "Drew, can you bring dessert?"), is_group=True)
            text(4, "Parent", (30, False, "Please call me."))  # excluded only in the direct thread
            text(6, "Family", (30, False, "I'm bringing pie!"), is_group=True)
            text(7, "Sam", (30, False, "Can you drop off the keys?"))
            text(8, "", (30, False, "Your verification code is 482913"))
            check("first look reads only eligible histories and does not show a draft", set(look()) == {None, 1, 2, 6, 7, 8} and not cards(inbox, yoga), reads())
            text(7, "Sam", (30, False, "Can you drop off the keys?"), (1, True, "Already did it!"))
            checked = look()
            found = cards(inbox, yoga)
            check("fresh reads precede delivery; the answer given meanwhile prevents a card", checked[:3] == [1, 2, 7] and len(found) == 2, checked)
            check("a project named in a text does not redirect the card", not cards(main_id, files) and not cards(project, yoga), [cards(main_id, files), cards(project, yoga)])
            check("each destination card shows separate drafts and only one alert", all(
                  "Draft reply 1: Yep, I can help.\nDraft reply 2: Sorry, I can't help this time." in c["prompt"]
                  and "wait for the owner to choose one draft reply" in c["actionPrompt"] for c in found)
                  and len(phone()) == 2 and all(p["sessionID"] == inbox for p in phone()), phone())
            look()
            check("a retry doesn't create another card, alert, task or session message", len(cards(inbox, yoga)) == 2 and len(phone()) == 2 and all(not call("GET", f"/api/session/{sid}/message")["data"] for sid in (main_id, project, inbox)))
            process.terminate(); process.wait(timeout=10)
            process = launch()
            wait(lambda: _ready(call))
            wait(opened)
            look()
            check("after restart the delivered cards persist without duplicate alerts", len(cards(inbox, yoga)) == 2 and len(phone()) == 2)
            for path in [root / "out", *home.rglob("*.log")]:
                check("service logs omit source text, verification codes and phone handles",
                      all(marker not in path.read_text(errors="replace") for marker in ["XFixtureMessagePrivateX", "482913", "+14155550001"]))
            cleared = rpc("updateBackground", {"settings": {"textsInbox": {}}})
            check("clearing settings restores one managed monitor, with the separate schedule untouched",
                  cleared["ok"] and set(autos()) == {"New texts", "Faster family drafts"} and autos()["Faster family drafts"]["id"] == custom_id)
        try:
            wait(lambda: _ready(call))
            state = lambda: {p["id"]: p["state"] for p in call("GET", f"/api/plugin?location[directory]={files}")["data"] if p["id"] in ("test.probe", "unbound.proactive")}
            wait(lambda: len(state()) == 2 and all(s["status"] == "active" for s in state().values())); check("the plugins load", all(s["status"] == "active" for s in state().values()), state())
            main_id, project = new("Everything", files, primary=True), new("Harbor Yoga", yoga)
            wait(opened)
            call("PUT", "/api/experimental/push/device/0b0c6c3e-6a0f-4b1c-9a51-2f3c1c9d0a11", {"callbackURL": "https://127.0.0.1:9/x", "expiresAt": int(time.time() * 1000) + 86400000, "publicKey": _public_key(), "platform": "ios", "name": "fixture"})
            on = {"enabled": True, "model": "fix/main", "quietOn": False, "briefOn": False, "checksOn": False, "watchOn": False}
            check("it is off until the owner turns it on", rpc("updateBackground", {"settings": on})["ok"] and autos() == {}, autos())
            changed = rpc("updateBackground", {"settings": {"textsOn": True, "model": "fix/muse"}})
            check("it shows up as a schedule", changed["ok"] and list(autos()) == ["New texts"], [changed, autos()])
            if args.inbox:
                inbox_checks(main_id, project)
                print("FAILED" if check.failed else "ALL PASSED")
                sys.exit(bool(check.failed))
            model.loaded = False
            check("while the model isn't loaded, nothing is read or asked", look() == [] and not model.asked, [reads(), model.asked])
            model.loaded = True
            check("it reads only the person whose text has waited", look() == [None, 1], reads())
            found = wait(lambda: cards(project, yoga))
            check("the card is in the matching project, in another folder", [c["title"] for c in found] == ["Draft the intake form for Theo"] and not cards(main_id, files), found)
            card = found[0] if found else {}
            check("the card names the person and holds the draft", card["evidence"].startswith("Text from Theo") and "Draft reply: Here it is" in card["prompt"] and "conversation: 1" in card["prompt"], card)
            check("the rules around it can't be closed early", card["actionPrompt"].count("</suggestion>") == 1 and "wait for a yes" in card["actionPrompt"])
            check("one alert opens that project", [(p["body"], p["sessionID"]) for p in phone()] == [("Draft the intake form for Theo", project)], phone())
            check("no conversation gets a message", all(not call("GET", f"/api/session/{sid}/message")["data"] for sid in (main_id, project)))
            check("the same text is not read twice", look() == [None] and model.asked == 1, [reads(), model.asked])
            text(1, "Theo", (30, False, "For Harbor Yoga, can you make an intake form?"), (15, False, "And a price list?")); look()
            check("a second text updates the card without another alert", len(cards(project, yoga)) == 1 and len(phone()) == 1 and model.asked == 2, [cards(project, yoga), phone()])
            started = rpc("startSuggestion", {"cardID": card["id"], "channelID": project}, yoga)
            ran = wait(lambda: [m for m in call("GET", f"/api/session/{started['childSessionID']}/message")["data"] if m["type"] == "user"])
            check("Start runs in that project", started["parentID"] == project and "Draft the intake form" in ran[0]["text"], started)
            text(1, "Theo", (30, False, "For Harbor Yoga, can you make an intake form?"), (11, False, "Thanks!")); look()
            check("a started matter is not offered again", not cards(project, yoga) and "already offered" in model.calls[-1][1] + json.dumps([c for c in model.calls if c[0] == "muse"][-1]), cards(project, yoga))
            text(6, "Sam", (20, False, "Lunch Friday?")); look()
            check("without a project the card goes to Everything", [c["title"] for c in cards(main_id, files)] == ["Answer Sam"], cards(main_id, files))
            text(6, "Sam", (20, False, "Lunch Friday?"), (1, True, "Sure!")); time.sleep(0.1)
            people[6]["last_message_at"] = ago(11); people[6]["messages"][-1]["created_at"] = ago(11); chats.write_text(json.dumps(list(people.values()))); look()
            check("the card goes away once the owner answered", not cards(main_id, files), cards(main_id, files))
            model.broken = True; text(7, "Kim", (20, False, "Can you help?")); asked = model.asked
            for _ in range(4): look()
            check("an unusable answer is tried three times", model.asked - asked == 3 and not cards(main_id, files), model.asked - asked)
            model.broken = False; rpc("updateBackground", {"settings": {"paused": True}}); text(8, "Lee", (20, False, "Coffee?"))
            check("pause stops it", look() == [], reads())
            rpc("updateBackground", {"settings": {"paused": False, "textsOn": False}}); check("turning it off removes the schedule", autos() == {}, autos())
        finally:
            process.terminate(); process.wait(timeout=10)
            if check.failed: print((root / "out").read_text()[-2500:])
    print("FAILED" if check.failed else "ALL PASSED"); sys.exit(bool(check.failed))


if __name__ == "__main__":
    main()
