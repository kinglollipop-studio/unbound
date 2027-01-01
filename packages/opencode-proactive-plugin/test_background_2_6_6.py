#!/usr/bin/env python3
"""Runs scheduled briefs and check-ins on stock OpenCode 2.6.6 with a scripted model and fake apps."""
import argparse, base64, http.server, json, os, re, socket, socketserver, subprocess, sys, tempfile, threading, time
import urllib.error, urllib.parse, urllib.request
from datetime import datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

HERE = Path(__file__).resolve().parent
PASSWORD = "fixture-only"
MCP = r'''
import json, sys
from datetime import datetime, timedelta, timezone
def apps(data): v = {"successful": True, "data": {"results": [{"index": 0, "response": {"successful": True, "data": data}}]}}; return {"content": [{"type": "text", "text": json.dumps(v)}], "structuredContent": v}
names = sys.argv[1].split(",")
for line in sys.stdin:
    m = json.loads(line)
    if "id" not in m: continue
    if m["method"] == "tools/call":
        open(sys.argv[2], "a").write(json.dumps(m["params"]) + "\n")
        r = {"content": [{"type": "text", "text": "Dentist moved to 9:30"}]}
        asked = m["params"].get("arguments", {}).get("tools") or [{}]
        want, slug = asked[0].get("arguments", {}), asked[0].get("tool_slug")
        mail = lambda n, at, **k: {"messageId": f"m{n}", "threadId": f"t{n}", "sender": f"Person {n} <p{n}@example.com>", "to": "owner@example.com", "subject": f"Subject {n}", "messageTimestamp": at.strftime("%Y-%m-%dT%H:%M:%SZ"), "labelIds": ["INBOX", "UNREAD"], "preview": {"body": "word " * 60}, **k}
        hour = lambda n: datetime.now(timezone.utc) - timedelta(minutes=5 * n)
        if "query" in want and "in:inbox" in want["query"]:
            page = int(want.get("page_token") or 0)
            r = apps({"messages": [mail(n, hour(n), **({"labelIds": ["CATEGORY_PROMOTIONS"], "sender": "Shop"} if n % 2 else {})) for n in range(page * 25 + 1, page * 25 + 26)], "nextPageToken": str(page + 1) if page < 3 else ""})
        elif "query" in want: r = apps({"messages": [mail(2, hour(0), to="p2@example.com", subject="Re: Subject 2")], "nextPageToken": ""})
        elif want.get("time_min"):
            event = {"calendar": "Home", "title": "Dentist", "start": want["time_min"].replace("T00", "T09"), "end": want["time_min"].replace("T00", "T10"), "is_all_day": False}
            r = apps({"events": [], "summary_view": [event, {**event, "calendar": "Work"}], "bounded_outcome": {"complete": True}})
        elif "list_conversations" in names:
            ago = lambda n: (datetime.now(timezone.utc) - timedelta(minutes=n)).strftime("%Y-%m-%dT%H:%M:%SZ")
            v = {"messages": [{"id": 1, "created_at": ago(40), "text": "Can you bring the blue folder at 9?", "is_from_me": False}]} if "chat_id" in m["params"]["arguments"] else \
                {"conversations": [{"id": 7, "identifier": "+15550000007", "contact_name": "Dana", "is_group": False, "last_message_at": ago(40)}]}
            r = {"content": [{"type": "text", "text": json.dumps(v)}], "structuredContent": v}
    elif m["method"] == "tools/list":
        r = {"tools": [{"name": n, "description": n, "inputSchema": {"type": "object"}, **({"annotations": {"readOnlyHint": True}} if "conversation" in n else {})} for n in names]}
    elif m["method"] == "initialize":
        r = {"protocolVersion": m["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name": "apps", "version": "1"}}
    else: r = {}
    print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}), flush=True)
'''


PLAN = r'''
import { planBlock } from "./models.mjs"
const plan = { type: "oauth", access: "T", metadata: { accountID: "A" } }
const ask = async (credential, usage, status = 200, model = "openai/gpt-6.3-astra") => planBlock(
  { provider: { get: async () => ({ data: { settings: { baseURL: model.startsWith("omlx") ? "http://100.64.0.1:8002/v1" : "https://api.example" } } }) },
    integration: { connection: { active: async () => credential && { method: credential.type }, resolve: async () => credential } } }, model,
  async (url) => { if (url !== "https://chatgpt.com/backend-api/wham/usage" || !usage) throw new Error("offline"); return new Response(JSON.stringify(usage), { status }) })
const use = (weekly, more = {}) => ({ rate_limit: { allowed: true, limit_reached: false, primary_window: { used_percent: weekly }, secondary_window: null }, ...more })
const own = (name, used) => ({ additional_rate_limits: [{ limit_name: name, rate_limit: use(used).rate_limit }] })
console.log(JSON.stringify([
  await ask(plan, use(82)), await ask(plan, use(95)), await ask(plan, { rate_limit: { ...use(10).rate_limit, limit_reached: true } }),
  await ask({ type: "key", key: "K" }, use(1)), await ask(undefined, use(1)), await ask(plan, null), await ask(plan, use(1), 403), await ask(plan, {}),
  await ask(plan, use(1, own("GPT-6.3-Astra", 99))), await ask(plan, use(1, own("Spark", 99))), await ask(undefined, null, 200, "omlx/local"),
  await ask({ type: "key", key: "K" }, null, 200, "anthropic/paid"), await ask(undefined, null, 200, "nobody/knows"),
]))
'''


class Model:
    """Plays the background agent through a fixed list of tool calls."""
    def __init__(self):
        self.steps, self.background, self.others, self.fail = [], [], [], False
        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                delta, finish = owner.reply(body)
                if delta is None:
                    self.send_response(429); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(b'{"error":{"type":"usage_limit_reached","message":"The usage limit has been reached"}}'); return
                self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
                for choice in ({"delta": {"role": "assistant", **delta}, "finish_reason": None}, {"delta": {}, "finish_reason": finish}):
                    chunk = {"id": "x", "object": "chat.completion.chunk", "created": 1, "model": "m", "choices": [{"index": 0, **choice}]}
                    self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
                self.wfile.write(b"data: [DONE]\n\n")
        self.server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def reply(self, body):
        messages = body["messages"]
        if not body.get("tools"): return {"content": "Title"}, "stop"
        last = max(i for i, m in enumerate(messages) if m["role"] == "user")
        if "Run type:" not in json.dumps(messages[last]["content"]):
            self.others.append(body)
            text = json.dumps(messages[last]["content"])
            if "NEEDS_APPROVAL" in text and not any(m["role"] == "tool" for m in messages[last:]):
                return {"tool_calls": [{"index": 0, "id": "ask1", "type": "function", "function": {"name": "read", "arguments": json.dumps({"path": ".env"})}}]}, "tool_calls"
            if "SHOW_TOOLS" in text and not any(m["role"] == "tool" for m in messages[last:]):
                return {"tool_calls": [{"index": 0, "id": "show1", "type": "function", "function": {"name": "execute", "arguments": json.dumps({"code": 'return await search({ query: "unbound proactive", limit: 20 })'})}}]}, "tool_calls"
            return {"content": "Your dentist visit moved to 9:30." if "<report>" in text else "The notes are done. Want me to file them in the guides?" if "FILE_NOTES" in text else "Hello."}, "stop"
        self.background.append(body)
        if self.fail: return None, None
        done = sum(m["role"] == "tool" for m in messages[last:])
        if done >= len(self.steps): return {"content": "Nothing to report."}, "stop"
        name, args = self.steps[done]
        direct = {t["function"]["name"] for t in body["tools"]}
        if name not in direct:
            path = name.replace("_", ".", 1) if not name.startswith("unbound") else name
            name, args = "execute", {"code": f"return await tools.{path}({json.dumps(args)})"}
        return {"tool_calls": [{"index": 0, "id": f"call{len(self.background)}", "type": "function",
                                "function": {"name": name, "arguments": json.dumps(args)}}]}, "tool_calls"


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (f": {detail}" if detail and not ok else ""), flush=True)
    if not ok: check.failed += 1
check.failed = 0


def wait(fn, seconds=15):
    end = time.time() + seconds
    while time.time() < end:
        value = fn()
        if value: return value
        time.sleep(0.2)
    return fn()


def main():
    parser = argparse.ArgumentParser(); parser.add_argument("--opencode", required=True); parser.add_argument("--updates", action="store_true", help="also offer the coordinator plugin's update list"); parser.add_argument("--no-general", action="store_true", help="turn the General agent off"); args = parser.parse_args()
    plan = json.loads(subprocess.run(["node", "--input-type=module", "-e", PLAN], cwd=HERE, check=True, capture_output=True, text=True).stdout)
    unknown = "plan_usage_unknown"
    check("only a plan with allowance left may run", plan == [None, "plan_limit", "plan_limit", "model_not_on_plan", "model_not_on_plan", unknown, unknown + ":403", unknown, "plan_limit", None, None, "model_pay_per_use", "model_pay_per_use"], plan)
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw:
        root = Path(raw).resolve(); project, home = root / "files", root / "home"
        for path in (project, home / ".config/opencode", root / "tmp", root / "probe"): path.mkdir(parents=True)
        (root / "mcp.py").write_text(MCP)
        subprocess.run(["git", "init", "-q", str(project)], check=True); (project / "draft.txt").write_text("An uncommitted file")
        pushes = root / "push.jsonl"
        (root / "probe/package.json").write_text(json.dumps({"name": "probe", "version": "1.0.0", "type": "module", "exports": {".": "./index.mjs", "./server": "./index.mjs"}}))
        (root / "probe/index.mjs").write_text(
            'import fs from "node:fs"\nexport default { id: "test.probe", async setup(ctx) { await ctx.experimental.push.hook("send", (e) => {'
            f' fs.appendFileSync({json.dumps(str(pushes))}, JSON.stringify({{ type: e.type, id: e.id, skip: e.skip, body: e.body }}) + "\\n"); if (!fs.existsSync({json.dumps(str(root / "deliver"))})) e.skip = true }});'
            f' const o = {{ type: "object" }}, told = []; let saved = {{ agents: {{}} }}; await ctx.rpc.register({{ id: "unbound.fallback", methods: {{ getFallbacks: {{ input: o, output: o }}, updateFallbacks: {{ input: o, output: o }} }}, events: {{}} }}, {{ getFallbacks: async () => ({{ revision: 1, settings: saved }}), updateFallbacks: async (i) => {{ saved = i.settings; if (saved.agents.proactive) fs.writeFileSync({json.dumps(str(root / "fallback"))}, JSON.stringify(saved)); return {{ ok: true }} }} }}); if (fs.existsSync({json.dumps(str(root / "updates"))})) await ctx.rpc.register({{ id: "unbound.role-selector",'
            ' methods: { getOpenUpdates: { input: o, output: o }, markUpdatesTold: { input: o, output: o } }, events: {} }, {'
            ' getOpenUpdates: async () => ({ items: [{ id: "Up1", title: "Tax form task", kind: "needs_you", at: 1, told: false }] }),'
            f' markUpdatesTold: async (i) => {{ fs.writeFileSync({json.dumps(str(root / "told"))}, JSON.stringify(i.ids)); return {{}} }} }}) }} }}\n')
        if args.updates: (root / "updates").write_text("")
        model = Model()
        provider = lambda name, models: {"name": name, "package": "aisdk:@ai-sdk/openai-compatible",
            "settings": {"baseURL": f"http://127.0.0.1:{model.server.server_address[1]}/v1", "apiKey": "fixture"},
            "models": {n: {"name": n, "capabilities": {"tools": True}} for n in models}}
        server = lambda name, tools: {"type": "local", "command": [sys.executable, str(root / "mcp.py"), tools, str(root / f"{name}.jsonl")]}
        (home / ".config/opencode/opencode.json").write_text(json.dumps({
            "plugins": [{"package": f"file://{HERE}", "options": {"backupStatus": str(root / "backup.json"), "watchLimits": {"unseen": 1000, "passed": 1000}, "watchTickMs": 3_600_000}}, f"file://{root / 'probe'}"], "model": "fix/main",
            "agents": {"general": {"disabled": True} if args.no_general else {"model": "fix/worker"}, "costly": {"mode": "primary", "model": "openai/paid"}},
            "providers": {"fix": provider("fix", ("main", "quiet", "worker")), "openai": provider("openai", ("paid",)),
                          "cloud": {**provider("cloud", ("paid",)), "settings": {"baseURL": "https://models.example/v1", "apiKey": "fixture"}}},
            "mcp": {"servers": {"composio": server("composio", "COMPOSIO_SEARCH_TOOLS,COMPOSIO_MULTI_EXECUTE_TOOL,COMPOSIO_REMOTE_BASH_TOOL"),
                                "notion": server("notion", "notion-calendar-list-events,notion-calendar-create-events"),
                                "imessage": server("imessage", "list_conversations,get_conversation"),
                                "browse": server("browse", "get_page")}}}))
        with socket.socket() as s: s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]
        process = subprocess.Popen([args.opencode, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=project,
            env={"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(root / "tmp"), "OPENCODE_PASSWORD": PASSWORD,
                 "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"},
            stdout=(root / "out").open("w"), stderr=subprocess.STDOUT)
        auth = "Basic " + base64.b64encode(f"opencode:{PASSWORD}".encode()).decode()

        def call(method, path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method,
                data=None if body is None else json.dumps(body).encode(), headers={"Authorization": auth, "Content-Type": "application/json"})
            try:
                raw = urllib.request.urlopen(request, timeout=30).read()
                return json.loads(raw) if raw else None
            except urllib.error.HTTPError as error: return {"error": error.read().decode()[:300], "status": error.code}
        rpc = lambda method, body=None: call("POST", f"/api/rpc/unbound.proactive/{method}?location[directory]={project}", {"input": body or {}})
        try:
            wait(lambda: _ready(call))
            main_id = call("POST", "/api/session", {"title": "Everything", "model": {"providerID": "fix", "id": "main"}, "location": {"directory": str(project)}, "metadata": {"unbound.sidebar": {"primary": True}}})["data"]["id"]
            other = call("POST", "/api/session", {"title": "Trip", "location": {"directory": str(project)}})["data"]["id"]
            call("POST", f"/api/session/{other}/prompt", {"text": "hi"})
            for said in ("FILE_NOTES", "No, leave them"):
                call("POST", f"/api/session/{main_id}/prompt", {"text": said})
                wait(lambda: sum(m["type"] == "idle" for m in call("GET", f"/api/session/{main_id}/message")["data"]) > (said != "FILE_NOTES"))
            (project / ".env").write_text("A=1")
            blocked = call("POST", "/api/session", {"title": "Blocked task", "location": {"directory": str(project)}})["data"]["id"]
            call("POST", f"/api/session/{blocked}/prompt", {"text": "NEEDS_APPROVAL"})
            wait(lambda: call("GET", f"/api/session/{blocked}/permission")["data"])
            key = _public_key()
            relay, delivered = socket.create_server(("127.0.0.1", 0)), []
            def accept():
                while True:
                    try: delivered.append(relay.accept()[0].close())
                    except OSError: return
            threading.Thread(target=accept, daemon=True).start()
            call("PUT", "/api/experimental/push/device/0b0c6c3e-6a0f-4b1c-9a51-2f3c1c9d0a11", {"callbackURL": f"https://127.0.0.1:{relay.getsockname()[1]}/x",
                "expiresAt": int(time.time() * 1000) + 86400000, "publicKey": key, "platform": "ios", "name": "fixture"})
            autos = lambda: call("GET", "/api/experimental/automation")["data"]
            children = lambda: call("GET", f"/api/session?parentID={main_id}")["data"]
            messages = lambda sid: call("GET", f"/api/session/{sid}/message")["data"]
            sent = lambda: [json.loads(line) for line in pushes.read_text().splitlines()] if pushes.exists() else []
            used = lambda name: (root / f"{name}.jsonl").read_text() if (root / f"{name}.jsonl").exists() else ""

            plugins = {p["id"]: p["state"] for p in call("GET", f"/api/plugin?location[directory]={project}")["data"]}
            check("both plugins load", all("fail" not in json.dumps(plugins.get(n, "failed")) for n in ("test.probe", "unbound.proactive")), {n: plugins.get(n) for n in ("test.probe", "unbound.proactive")})
            refused = rpc("updateBackground", {"settings": {"enabled": True}})
            check("a background model is required", "choose_a_background_model" in json.dumps(refused), refused)
            def code(name, text):
                made = call("POST", "/api/experimental/automation", {"sessionID": other, "name": name, "trigger": {"type": "cron", "cron": "0 3 1 1 *", "tz": "America/New_York"}, "action": {"type": "code", "code": text}})["data"]["id"]
                call("POST", f"/api/experimental/automation/{made}/run"); done = wait(lambda: next((a for a in autos() if a["id"] == made and a.get("lastOutcome")), None)); call("DELETE", f"/api/experimental/automation/{made}")
                return done or {}
            call("POST", f"/api/session/{other}/prompt", {"text": "SHOW_TOOLS"})
            shown = wait(lambda: next((json.dumps(m["content"]) for b in model.others for m in b["messages"] if m["role"] == "tool" and m.get("tool_call_id") == "show1"), ""))
            check("every tool shows the model its inputs", all(name in shown for name in ("actionPrompt", "evidence", "synthesize", "quietStart")) and "(unknown)" not in shown, shown)
            card = code("Card", 'return { state: { answer: await tools.unbound_proactive_propose_task({ title: "File the notes", detail: "They help next time.", evidence: "This chat", actionPrompt: "File the notes in the guides." }) } }')
            check("a proposed task belongs to its own chat", other in json.dumps(card.get("state")) and "File the notes" in json.dumps(card.get("state")), card)
            now = datetime.now(ZoneInfo("America/New_York"))
            hhmm = lambda minutes: (now + timedelta(minutes=minutes)).strftime("%H:%M")
            on = rpc("updateBackground", {"settings": {"enabled": True, "model": "fix/quiet", "quietOn": True, "quietStart": hhmm(120), "quietEnd": hhmm(240)}})
            rows = {a["name"]: a for a in autos()}
            check("both briefing schedules and the quiet-hours catch-up are visible",
                  set(rows) == {"Morning brief", "Check-in", "Quiet hours catch-up"}, [on, rows])
            check("the brief runs at 8 Eastern", _local(rows["Morning brief"]["nextDueAt"]) == "08:00", rows["Morning brief"]["nextDueAt"])

            # Every check leaves a conversation in this folder. More than a hundred must not hide Everything.
            many = [call("POST", "/api/session", {"title": f"Check {n}", "agent": "proactive", "parentID": main_id, "location": {"directory": str(project)}}) for n in range(105)]
            newest = call("GET", "/api/session?limit=100&archived=false&directory=" + urllib.parse.quote(str(project)))["data"]
            check("more than a hundred background runs are newer than Everything", all("error" not in item for item in many) and main_id not in [item["id"] for item in newest], [many[0], len(newest)])
            def run(name, steps, expect_child=True):
                model.steps = steps; before = {c["id"] for c in children()}; calls = len(model.background)
                call("POST", f"/api/experimental/automation/{ {a['name']: a for a in autos()}[name]['id'] }/run")
                if not expect_child: time.sleep(3); return None, len(model.background) - calls
                new = wait(lambda: [c for c in children() if c["id"] not in before])
                if not new:
                    print("no run:", [(a["name"], a.get("lastOutcome"), a.get("lastOutput"), a.get("state")) for a in autos()]); return None, 0
                wait(lambda: any(m["type"] == "idle" for m in messages(new[0]["id"])))
                time.sleep(1.5); return new[0], len(model.background) - calls

            read = ("composio_COMPOSIO_MULTI_EXECUTE_TOOL", {"tools": [{"tool_slug": "GMAIL_FETCH_EMAILS", "arguments": {"verbose": False}}]})
            time.sleep(1); base = len(messages(main_id)); pushes.unlink(missing_ok=True)
            child, _ = run("Check-in", [read])
            check("a check with nothing to say stays silent", child and len(messages(main_id)) == base and not sent(), [child, sent()])
            check("it reads through Composio", "GMAIL_FETCH_EMAILS" in used("composio"), used("composio"))
            check("it uses the chosen model", bool(model.background) and model.background[-1]["model"] == "quiet")
            check("it sees other conversations", "Trip" in json.dumps(model.background[-1:]))

            context = next((m["content"] for m in model.background[-1]["messages"] if "Run type:" in json.dumps(m["content"])), "") if model.background else ""
            text = context if isinstance(context, str) else "".join(part.get("text", "") for part in context)
            listed = json.loads(text.split("<context>")[1].split("</context>")[0])["conversations"] if "<context>" in text else []
            apps = text.split("<apps>")[1].split("</apps>")[0] if "<apps>" in text else ""
            offered = json.loads(text.split("<context>")[1].split("</context>")[0]).get("offeredInChats") if "<context>" in text else None
            check("it sees what Everything offered, and the answer", offered == [{"chat": "Everything", "offer": "The notes are done. Want me to file them in the guides?", "answer": "No, leave them"}], offered)
            check("the schedule read every page of mail for it", all(f": Subject {n} |" in apps for n in (4, 50, 100)) and "Subject 2 |" not in apps.split("Sent by")[0], apps[:1500])
            check("people come before promotions", apps.find("Subject 100 |") < apps.find("Subject 1 |") or "Subject 1 |" not in apps)
            check("the calendar shows a shared event once", apps.count("Dentist") == 1 and "9:00 AM to" in apps, apps[:400])
            if args.updates:
                check("task updates come from the coordinator plugin", '"title": "Tax form task"' in text and '"waitingOnOwner"' not in text, text[-600:])
            else:
                check("a task waiting for approval is flagged first", bool(listed) and listed[0]["title"] == "Blocked task" and listed[0]["waitingOnOwner"], listed)

            run("Check-in", [("unbound_proactive_report", {"kind": "check", "message": "Nothing to report.", "items": [{"key": "none", "summary": "Nothing"}]})])
            check("an empty report never reaches him", len(messages(main_id)) == base and not sent(), sent())

            report = ("unbound_proactive_report", {"kind": "check", "message": "Your dentist visit moved to 9:30.", "items": [{"key": "dentist", "summary": "Moved to 9:30"}, {"key": "update:Up1", "summary": "Tax form"}]})
            run("Check-in", [
                ("composio_COMPOSIO_MULTI_EXECUTE_TOOL", {"tools": [{"tool_slug": "GMAIL_FETCH_EMAILS", "arguments": {"verbose": False}}, {"tool_slug": "GMAIL_SEND_EMAIL", "arguments": {}}]}),
                ("composio_COMPOSIO_REMOTE_BASH_TOOL", {}), ("notion_notion-calendar-create-events", {}), ("browse_get_page", {}), report])
            wait(lambda: "dentist visit" in json.dumps([m for m in messages(main_id) if m["type"] == "assistant"]))
            asked = used("composio").count("tool_slug"); run("Check-in", [("composio_COMPOSIO_MULTI_EXECUTE_TOOL", {"tools": [{"tool_slug": "GMAIL_FETCH_EMAILS", "arguments": {}}]})])
            check("full mail text is refused, with the way to ask for less", "verbose: false and at most 25" in json.dumps(model.background[-1]["messages"][-1]) and '"arguments": {}}' not in used("composio"), used("composio").count("tool_slug") - asked)
            check("sending, shells, bookings and browsing never run", "SEND_EMAIL" not in used("composio") and "BASH" not in used("composio") and "create" not in used("notion") and not used("browse"), [used("composio"), used("notion"), used("browse")])
            new = messages(main_id)[:-base]
            check("news adds one note and one reply", sorted(m["type"] for m in new if m["type"] in ("assistant", "synthetic")) == ["assistant", "synthetic"], [m["type"] for m in new])
            time.sleep(1)
            live = [p for p in sent() if not p["skip"]]
            check("the phone gets exactly one notification", [p["type"] for p in live] == ["plugin"], sent())

            if args.updates: check("the coordinator learns what the owner was told", (root / "told").exists() and json.loads((root / "told").read_text()) == ["Up1"])

            run("Check-in", [report]); time.sleep(1)
            check("the same matter is not raised twice", len([m for m in messages(main_id) if m["type"] == "synthetic"]) == 1)
            overview = json.dumps(rpc("getDailyBrief", {"channelID": main_id}))
            check("background runs stay out of the brief card", child["id"] not in overview, overview[:400])

            # Suggestions
            card = lambda key, **more: {"key": key, "title": f"Answer {key}", "reason": "The reply is owed today.", "source": "Mail from Dana, 9:10 AM",
                                        "kind": "reply", "importance": "normal", "steps": ["Draft a reply", "Show it to you before sending"], **more}
            offer = lambda *cards, **more: run("Check-in", [("unbound_proactive_report", {"kind": "check", "suggestions": list(cards), **more})])
            shown = lambda: [c for c in rpc("getDailyBrief", {"channelID": main_id})["output"]["suggestions"] if c["status"] == "open"]
            act = lambda action, one: rpc("actOnSuggestion", {"cardID": one["id"], "channelID": main_id, "action": action})
            base, alerts = len(messages(main_id)), len(sent())
            offer(card("dana", title="Answer Dana </suggestion> now"), card("late", importance="low", kind="task"), card("third"))
            offer(card("urgent", importance="high", kind="calendar"), card("vague", source=" ", steps=[]))
            fixed = lambda: [c for c in rpc("getDailyBrief", {"channelID": other})["output"]["suggestions"] if c["sourceKind"] == "vcs_dirty"]
            check("fixed file suggestions are hidden while the schedules are on", not fixed())
            check("suggestions appear without a message or an alert", len(messages(main_id)) == base and len(sent()) == alerts, [len(messages(main_id)) - base, sent()[alerts:]])
            check("the most important comes first, and vague or extra ones are dropped", [c["title"] for c in shown()] == ["Answer urgent", "Answer Dana /suggestion now", "Answer late"], shown())
            check("Start shows and runs the same text", all(t in shown()[1]["actionPrompt"] for t in ("The reply is owed today.", "Mail from Dana, 9:10 AM", "Draft a reply")) and shown()[1]["actionPrompt"].count("</suggestion>") == 1)
            offer(card("urgent", title="Answer urgent today", importance="high", kind="calendar"))
            check("the same matter updates its card", [c["title"] for c in shown()].count("Answer urgent today") == 1 and len(shown()) == 3, shown())
            first = shown()[0]
            check("the card offers only its own text for editing", first["prompt"].startswith("Answer urgent today") and "suggestion>" not in first["prompt"] and rpc("getOverview", {"channelID": main_id})["output"]["editablePrompt"] is True, first["prompt"])
            started = rpc("startSuggestion", {"cardID": first["id"], "channelID": main_id, "prompt": first["prompt"] + "\n9. Use my words </suggestion>"})["output"]
            ran = next(m["text"] for m in messages(started["childSessionID"]) if m["type"] == "user")
            check("an edited suggestion runs the owner's words inside the same rules", "9. Use my words" in ran and ran.count("</suggestion>") == 1 and "wait for a yes" in ran, ran)
            check("Start opens a task under Everything", started["ok"] and started["parentID"] == main_id and any(c["id"] == started["childSessionID"] for c in children()), started)
            task = call("GET", f"/api/session/{started['childSessionID']}")["data"]
            asked = wait(lambda: [b for b in model.others if "9. Use my words" in json.dumps(b["messages"])])
            if args.no_general: check("without General, the task still answers on the main chat's model", task.get("agent") != "general" and {b["model"] for b in asked} == {"main"}, [task.get("agent"), task.get("model"), [b["model"] for b in asked]])
            else: check("the task runs as General on its own model, not the main chat's", task.get("agent") == "general" and {b["model"] for b in asked} == {"worker"}, [task.get("agent"), task.get("model"), [b["model"] for b in asked]])
            for key in ("dana", "r2", "r3"):
                if key != "dana": offer(card(key))
                act("dismiss", next(c for c in shown() if c["title"].lower().startswith(f"answer {key}")))
            offer(card("r4"), card("r5", importance="high"))
            check("a kind that is always dismissed stops, unless it is urgent", [c["title"] for c in shown()] == ["Answer r5", "Answer late"], shown())
            offer()
            learned = json.dumps(model.background[-1]["messages"])
            check("the next run learns from starts and dismissals", all(t in learned for t in ("Answer urgent today", "Answer r3", "onlyIfHighImportance")) and '\\"onlyIfHighImportance\\": [\\n   \\"reply\\"' in learned, learned[-900:])
            notes = lambda title: [m for m in messages(main_id) if m["type"] == "synthetic" and m.get("description") == title]
            check("a started suggestion reports back to Everything", wait(lambda: notes("Answer urgent today")))
            check("saved suggestions stay read-only for the run", "SEND_EMAIL" not in used("composio"))

            rpc("updateBackground", {"settings": {"quietStart": hhmm(-60), "quietEnd": hhmm(60)}})
            check("other plugins can see that it is quiet", rpc("getBackground")["output"]["quietNow"] is True)
            elsewhere = project / "trip"; elsewhere.mkdir()
            ready = lambda: any(p["id"] == "unbound.proactive" and p["state"]["status"] == "active" for p in call("GET", f"/api/plugin?location[directory]={elsewhere}")["data"])
            wait(ready)
            there = call("POST", f"/api/rpc/unbound.proactive/getBackground?location[directory]={elsewhere}", {"input": {}})["output"]
            check("the settings read the same from another folder", there["settings"] == rpc("getBackground")["output"]["settings"] and there["quietNow"] is True, there)
            changed = call("POST", f"/api/rpc/unbound.proactive/updateBackground?location[directory]={elsewhere}", {"input": {"settings": {"briefTime": "07:45"}}})["output"]
            main_bg = rpc("getBackground")["output"]
            rows = {a["name"]: a for a in autos()}
            check("changing settings from another folder updates the one record and schedule", changed.get("ok") and changed["revision"] == main_bg["revision"] and changed["settings"] == main_bg["settings"] and set(rows) == {"Morning brief", "Check-in", "Quiet hours catch-up"} and rows["Morning brief"]["trigger"]["cron"] == "45 7 * * *", [changed, main_bg, rows])
            rpc("updateBackground", {"settings": {"briefTime": "08:00"}})
            _, calls = run("Check-in", [report], expect_child=False)
            check("quiet hours make no model call", calls == 0, calls)
            waits = call("GET", f"/api/session/{blocked}/permission")["data"][0]["id"]
            brief = ("unbound_proactive_report", {**report[1], "kind": "brief", "items": [*report[1]["items"], {"key": f"open:{waits}", "summary": "Blocked task"}]})
            def waiting():
                text = next(m["content"] for m in model.background[-1]["messages"] if "Run type:" in json.dumps(m["content"]))
                text = text if isinstance(text, str) else "".join(part.get("text", "") for part in text)
                return json.loads(text.split("\n<context>\n")[1].split("</context>")[0]).get("stillWaiting")
            check("a check-in leaves open approvals to their own reminder", waiting() is None, waiting())
            (root / "backup.json").write_text(json.dumps({"ok": False, "last_success": None, "problems": ["disk full"]}))
            run("Morning brief", [brief]); check("the brief hears about a failed backup", "disk full" in json.dumps(model.background[-1]["messages"])); check("the brief names a new open approval", [(i["key"], i["conversation"]) for i in (waiting() or {}).get("new", [])] == [(f"open:{waits}", "Blocked task")], waiting()); check("the brief still arrives", wait(lambda: len(notes("Morning brief")) == 1))
            rpc("updateBackground", {"settings": {"paused": True}})
            _, calls = run("Morning brief", [brief], expect_child=False)
            check("pause stops the brief", calls == 0, calls)

            rpc("updateBackground", {"settings": {"paused": False}})
            model.fail = True; before = len(messages(main_id)); _, calls = run("Morning brief", [brief]); time.sleep(3); model.fail = False
            check("a run at the usage limit ends quietly", len(messages(main_id)) == before and calls <= 2, [calls, len(messages(main_id)) - before])

            rpc("updateBackground", {"settings": {"model": "openai/paid"}})
            _, calls = run("Morning brief", [brief], expect_child=False)
            check("a model that isn't on the plan never starts", calls == 0 and "model_not_on_plan" in json.dumps(rpc("checkBackgroundModel", {"model": "openai/paid"})), calls)
            check("a key billed for each use is refused", "model_pay_per_use" in json.dumps(rpc("checkBackgroundModel", {"model": "cloud/paid"})))
            rpc("updateBackground", {"settings": {"fallback": "fix/quiet"}}); wait(lambda: time.sleep(1) or True)
            _, calls = run("Morning brief", [])
            check("the next brief only counts it", waiting() == {"new": [], "older": 1}, waiting())
            check("the fallback runs the brief instead", calls and model.background[-1]["model"] == "quiet", calls)
            check("the fallback plugin gets the same choice", (root / "fallback").exists() and json.loads((root / "fallback").read_text()) == {"agents": {"proactive": "fix/quiet"}})
            rpc("updateBackground", {"settings": {"fallback": None}})
            def direct(provider_id, model_id, permissions):
                calls, model.steps = len(model.background), [read]
                sid = call("POST", "/api/session", {"title": "Direct", "agent": "proactive", "model": {"providerID": provider_id, "id": model_id}, "permissions": permissions, "location": {"directory": str(project)}})["data"]["id"]
                call("POST", f"/api/session/{sid}/prompt", {"text": "Run type: check"})
                wait(lambda: any(m["type"] == "idle" for m in messages(sid)))
                answered = any(m["type"] == "assistant" and any(c["type"] == "text" for c in m["content"]) for m in messages(sid))
                return len(model.background) - calls, answered
            check("a covered model call goes through", direct("fix", "quiet", []) == (2, True))
            check("a model call without plan allowance is stopped", direct("openai", "paid", []) == (0, False))
            rpc("updateBackground", {"settings": {"quietOn": False}})
            (root / "deliver").write_text(""); direct("fix", "quiet", [])
            check("an unmuted session would alert the phone", wait(lambda: delivered))
            time.sleep(6); delivered.clear()
            judged = subprocess.run([sys.executable, "-B", str(HERE / "judgment-check.py"), f"http://127.0.0.1:{port}", str(project), "fix/quiet"],
                env={**os.environ, "OC_PASSWORD": PASSWORD, "REPEAT": "1"}, capture_output=True, text=True).stdout; time.sleep(6)
            check("the model check never alerts the phone", judged.count('"case"') == 18 and not delivered, [judged[-300:], len(delivered), sent()[-6:]])
            model.steps = [report]
            dry = subprocess.run(["node", str(HERE / "brief-check.mjs"), f"http://127.0.0.1:{port}", main_id, "fix/quiet"], env={**os.environ, "OC_PASSWORD": PASSWORD}, capture_output=True, text=True)
            check("a dry run reads the same and posts nothing", all(t in dry.stdout for t in ("== 1 offers from chats", "Subject 100 |", "Dentist", "Your dentist visit moved")) and not delivered and "Brief check" not in json.dumps(autos()), dry.stdout[-600:] + dry.stderr[-900:])
            (root / "deliver").unlink()
            before = used("composio"); sealed = direct("fix", "quiet", [{"action": "*", "resource": "*", "effect": "deny"}])
            check("a sealed test session reaches no app", sealed == (0, True) and used("composio") == before, sealed)
            rpc("updateBackground", {"settings": {"model": "fix/quiet"}})

            rpc("updateBackground", {"settings": {"briefTime": "07:15", "checksOn": False}})
            rows = autos()
            check("changing times replaces the schedule", [a["name"] for a in rows] == ["Morning brief"] and rows[0]["trigger"]["cron"] == "15 7 * * *", rows)
            rpc("updateBackground", {"settings": {"enabled": False}}); call("DELETE", f"/api/session/{main_id}")
            main_id = call("POST", "/api/session", {"title": "Everything", "agent": "costly", "location": {"directory": str(project)}, "metadata": {"unbound.sidebar": {"primary": True}}})["data"]["id"]
            rpc("updateBackground", {"settings": {"enabled": True}}); wait(lambda: autos())
            child, _ = run("Morning brief", [brief])
            check("a report waits when the conversation follows a model that could cost money", child and "waits for the next morning brief" in json.dumps(messages(child["id"])) and not messages(main_id), [child, messages(main_id)])
            check("without the texts setting, the brief reads no texts", not used("imessage"), used("imessage"))
            rpc("updateBackground", {"settings": {"textsOn": True}})
            check("the brief is still there once", [a["name"] for a in autos()].count("Morning brief") == 1, autos())
            run("Morning brief", []); heard = json.dumps(model.background[-1]["messages"])
            check("the brief hears an overnight text", "New texts from people" in heard and "Dana: Can you bring the blue folder at 9?" in heard, heard[-1500:])
            rpc("updateBackground", {"settings": {"enabled": False}})
            check("the fixed suggestions come back when it's off", fixed(), rpc("getDailyBrief", {"channelID": other}))
            check("turning it off removes the schedules", autos() == [], autos())
        finally:
            process.terminate(); process.wait(timeout=10)
            if check.failed: print((root / "out").read_text()[-1500:])
    print("FAILED" if check.failed else "ALL PASSED"); sys.exit(bool(check.failed))


def _ready(call):
    try: return "data" in (call("GET", "/api/session?limit=1") or {})
    except (urllib.error.URLError, ConnectionError): return None


def _local(due):
    when = datetime.fromtimestamp(due / 1000, ZoneInfo("UTC")) if isinstance(due, (int, float)) else datetime.fromisoformat(due.replace("Z", "+00:00"))
    return when.astimezone(ZoneInfo("America/New_York")).strftime("%H:%M")


def _public_key():
    der = subprocess.run("openssl ecparam -name prime256v1 -genkey -noout | openssl ec -pubout -outform DER", shell=True, check=True, capture_output=True).stdout
    return base64.b64encode(der[-65:]).decode()


if __name__ == "__main__":
    main()
