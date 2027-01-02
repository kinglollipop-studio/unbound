#!/usr/bin/env python3
"""Runs the plugin on stock OpenCode 2.6.7 against a fake ChatGPT, a fake Claude Code and scripted models."""
import argparse, base64, hashlib, http.server, json, os, socket, socketserver, ssl, struct, subprocess, sys, tempfile, threading, time, traceback
import urllib.error, urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
CLAUDE = r'''#!/usr/bin/env node
const lines = require("node:readline").createInterface({ input: process.stdin })
require("node:fs").appendFileSync(process.env.HOME + "/claude-calls", "x")
lines.on("line", (line) => {
  const { request, request_id } = JSON.parse(line)
  const usage = { rate_limits: { five_hour: { utilization: 34, resets_at: null }, seven_day: { utilization: 41, resets_at: null } } }
  console.log(JSON.stringify({ type: "control_response", response: { subtype: "success", request_id, response: request.subtype === "get_usage" ? usage : {} } }))
})
'''
# Sends ChatGPT's traffic to the fake one, and stands in for the phone, Proactive and the fallback plugin.
PROBE = r'''
import fs from "node:fs"
const o = { type: "object" }, dir = import.meta.dirname, state = () => JSON.parse(fs.readFileSync(dir + "/state.json", "utf8"))
export default { id: "test.probe", async setup(ctx) {
  await ctx.experimental.push.hook("send", (e) => { if (e.type === "plugin") fs.appendFileSync(dir + "/push.jsonl", JSON.stringify({ id: e.id, title: e.title, body: e.body, sessionID: e.sessionID }) + "\n"); e.skip = true })
  await ctx.session.hook("experimental.ws.handshake", (e) => { e.url = state().chatgpt.replace("http", "ws") + "/responses" }, { providerID: "openai" })
  await ctx.session.hook("model.request", (e) => { e.baseURL = state().chatgpt }, { providerID: "openai" })
  for (const providerID of ["openscale-plan", "openscale-plan-2"]) await ctx.session.hook("model.request", (e) => { e.baseURL = state().chatgpt + "/v1" }, { providerID })
  if (state().alone) return
  await ctx.rpc.register({ id: "unbound.proactive", methods: { getBackground: { input: o, output: o } }, events: {} }, { getBackground: async () => ({ quietNow: state().quiet, settings: { timeZone: "America/New_York" } }) })
  await ctx.rpc.register({ id: "unbound.fallback", methods: { getPauses: { input: o, output: o } }, events: {} }, { getPauses: async () => ({ pauses: state().pauses }) })
} }
'''


class Services:
    """ChatGPT's usage page and replies, and an ordinary paid model that can refuse."""
    def __init__(self):
        self.percent, self.reply, self.reads, self.sockets, self.usage, self.refusal = 40, None, 0, 0, 200, None
        self.week = int(time.time()) + 3 * 86400
        self.pace_prompts, self.pace_results = {}, {}
        self.plan_delay = 0.35
        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def log_message(self, *_): pass

            def answer(self, status, body, kind="application/json", headers={}):
                data = body if isinstance(body, bytes) else json.dumps(body).encode()
                self.send_response(status); self.send_header("content-type", kind); self.send_header("content-length", str(len(data)))
                for item in headers.items(): self.send_header(*item)
                self.end_headers(); self.wfile.write(data)

            def do_GET(self):
                if self.path == "/usage":
                    owner.reads += 1
                    if self.headers["authorization"] != "Bearer fixture-access": return self.answer(401, {})
                    full = owner.percent >= 100
                    return self.answer(owner.usage, {"plan_type": "pro", "rate_limit": {"allowed": not full, "limit_reached": full, "primary_window": {"used_percent": owner.percent, "limit_window_seconds": 604800, "reset_at": owner.week}, "secondary_window": None}, "credits": {"has_credits": True, "unlimited": False, "balance": "2247.61"}})
                if self.headers.get("upgrade", "").lower() != "websocket": return self.answer(404, {})
                owner.sockets += 1
                key = base64.b64encode(hashlib.sha1((self.headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
                self.send_response(101); self.send_header("upgrade", "websocket"); self.send_header("connection", "Upgrade"); self.send_header("sec-websocket-accept", key); self.end_headers()
                self.close_connection = True
                while True:
                    head = self.rfile.read(2)
                    if len(head) < 2 or head[0] & 15 == 8: return
                    size = head[1] & 127
                    if size > 125: size = int.from_bytes(self.rfile.read(2 if size == 126 else 8), "big")
                    self.rfile.read(4 + size)
                    if head[0] & 15 not in (0, 1) or not head[0] & 128: continue
                    for event in owner.events(): self.frame(json.dumps(event).encode())

            def frame(self, data):
                size = bytes([len(data)]) if len(data) < 126 else b"\x7e" + struct.pack(">H", len(data))
                self.wfile.write(b"\x81" + size + data); self.wfile.flush()

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["content-length"])))
                if self.path == "/responses":
                    if owner.refusal: return self.answer(429, owner.refusal)
                    text = "".join(f"event: {event['type']}\ndata: {json.dumps(event)}\n\n" for event in owner.events()[1:])
                    return self.answer(200, text.encode(), "text/event-stream", {"x-codex-primary-used-percent": str(owner.reply or owner.percent), "x-codex-primary-window-minutes": "10080", "x-codex-primary-reset-at": str(owner.week)})
                if owner.refusal and body.get("tools"): return self.answer(429, owner.refusal)
                plan = "deepseek" in str(body.get("model", ""))
                if plan: time.sleep(owner.plan_delay)
                delta, finish = owner.pace_turn(body) or ({"content": "Plan reply" if plan else "Fine"}, "stop")
                chunks = ({"delta": {"role": "assistant", **delta}, "finish_reason": None}, {"delta": {}, "finish_reason": finish})
                usage = {"prompt_tokens": 1_000_000, "completion_tokens": 200_000, "total_tokens": 1_200_000, "prompt_tokens_details": {"cached_tokens": 500_000}} if plan else None
                payload = "".join(f"data: {json.dumps({'id': 'x', 'object': 'chat.completion.chunk', 'created': 1, 'model': body.get('model', 'm'), 'choices': [{'index': 0, **chunk}], **({'usage': usage} if usage and chunk.get('finish_reason') else {})})}\n\n" for chunk in chunks) + "data: [DONE]\n\n"
                self.answer(200, payload.encode(), "text/event-stream")

        class Server(socketserver.ThreadingTCPServer): daemon_threads = True
        server = Server(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.address = f"http://127.0.0.1:{server.server_address[1]}"

    def pace_turn(self, body):
        if not body.get("tools"): return
        messages = body.get("messages", [])
        last = next((i for i in reversed(range(len(messages))) if messages[i]["role"] == "user"), None)
        if last is None: return
        marker = next((role for role in ("leader", "worker", "other") if f"CHECK_FIXTURE_PACE_{role}" in str(messages[last]["content"])), None)
        if not marker: return
        outputs = [message["content"] for message in messages[last:] if message["role"] == "tool"]
        if outputs:
            self.pace_results[marker] = outputs[-1]
            return {"content": "Checked pace."}, "stop"
        self.pace_prompts[marker] = body
        code = """const matches = await search({ namespace: "unbound_limits" });
if (!matches.items.some((item) => item.path === "tools.unbound_limits.pace")) throw Error("Pace not discoverable");
return await tools.unbound_limits.pace({});"""
        call = {"index": 0, "id": "fixture-pace", "type": "function", "function": {"name": "execute", "arguments": json.dumps({"code": code})}}
        return {"tool_calls": [call]}, "tool_calls"

    def events(self):
        item = {"id": "msg_1", "type": "message", "role": "assistant", "status": "completed", "content": [{"type": "output_text", "text": "Hello", "annotations": []}]}
        base = {"id": "resp_1", "object": "response", "created_at": 1, "model": "gpt-6.3-astra"}
        return [
            {"type": "codex.rate_limits", "rate_limits": {"primary": {"used_percent": self.reply or self.percent, "window_minutes": 10080, "reset_at": self.week}}},
            {"type": "response.created", "response": {**base, "status": "in_progress", "output": []}},
            {"type": "response.output_item.added", "output_index": 0, "item": {**item, "status": "in_progress", "content": []}},
            {"type": "response.output_text.delta", "item_id": "msg_1", "output_index": 0, "content_index": 0, "delta": "Hello"},
            {"type": "response.output_item.done", "output_index": 0, "item": item},
            {"type": "response.completed", "response": {**base, "status": "completed", "output": [item], "usage": {"input_tokens": 5, "output_tokens": 1, "total_tokens": 6}}},
        ]


class SecureCredits:
    """An HTTPS API-key provider serving a common /v1/credits balance shape."""
    def __init__(self, folder):
        folder = Path(folder); folder.mkdir(parents=True, exist_ok=True)
        cert, key = folder / "cert.pem", folder / "key.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", str(key), "-out", str(cert),
                        "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.balance, self.authorization, self.requests = "8.42", None, []
        owner = self
        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def log_message(self, *_): pass
            def do_GET(self):
                owner.authorization = self.headers.get("authorization"); owner.requests.append(self.path)
                if self.path != "/v1/credits":
                    data = b'{"error":"not found"}'; status = 404
                else:
                    data = json.dumps({"balance": owner.balance}).encode(); status = 200
                self.send_response(status); self.send_header("content-type", "application/json"); self.send_header("content-length", str(len(data))); self.end_headers(); self.wfile.write(data)
        class Server(socketserver.ThreadingTCPServer): daemon_threads = True; allow_reuse_address = True
        self.server = Server(("127.0.0.1", 0), Handler)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); context.load_cert_chain(cert, key)
        self.server.socket = context.wrap_socket(self.server.socket, server_side=True)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.address, self.cert = f"https://127.0.0.1:{self.server.server_address[1]}", str(cert)
    def close(self):
        self.server.shutdown(); self.server.server_close()


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (f": {detail}" if not ok else ""), flush=True)
    check.failed += not ok
check.failed = 0


def until(test, seconds=12):
    end = time.time() + seconds
    while time.time() < end:
        if test(): return True
        time.sleep(0.1)
    return False


def scenario(opencode, alone=False):
    services = Services()
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw:
        root = Path(raw).resolve(); folders = [root / "one", root / "two"]; home, probe, plugin, usage = root / "home", root / "probe", root / "plugin", root / "usage"
        for path in (*folders, home / ".config/opencode", home / ".local/share/opencode", root / "tmp", probe, plugin, usage): path.mkdir(parents=True)
        secure = SecureCredits(root / "tls")
        for name in ("package.json", "readers.mjs", "claude.mjs", "routerplus.mjs", "pace.mjs", "plan-usage.mjs", "live.mjs"): (plugin / name).write_text((HERE / name).read_text())
        for name in ("package.json", "index.mjs", "count.mjs", "prices.mjs"): (usage / name).write_text((HERE.parent / "opencode-usage-plugin" / name).read_text())
        credits_source = (HERE / "provider-credits.mjs").read_text()
        credits_old = "export function createCredits({ fetchImpl = fetch, now = Date.now } = {}) {"
        assert credits_source.count(credits_old) == 1, credits_old
        # Route the fixture's public HTTPS hostname to the local TLS server, like a DNS entry.
        credits_new = (f"const __fixtureFetch = (url, init) => fetch(String(url).replace('https://custom-https.example', '{secure.address}'), init)\n"
                       "export function createCredits({ fetchImpl = __fixtureFetch, now = Date.now } = {}) {")
        (plugin / "provider-credits.mjs").write_text(credits_source.replace(credits_old, credits_new))
        source = (HERE / "index.mjs").read_text()
        # Short waits, and the fake usage page.
        for old, new in (("https://chatgpt.com/backend-api/wham/usage", f"{services.address}/usage"), ("const TICK = 20 * SECOND", "const TICK = 400"), ("const FRESH = 20 * SECOND", "const FRESH = 1500"),
                         ("const GRACE = 20 * SECOND", "const GRACE = 3000"), ("const PATIENCE = 5 * SECOND", "const PATIENCE = 2000")):
            assert source.count(old) == 1, old; source = source.replace(old, new)
        (plugin / "index.mjs").write_text(source)
        (probe / "package.json").write_text(json.dumps({"name": "probe", "version": "1.0.0", "type": "module", "exports": {".": "./index.mjs", "./server": "./index.mjs"}}))
        (probe / "index.mjs").write_text(PROBE)
        state = {"chatgpt": services.address, "quiet": False, "pauses": [], "alone": alone}
        def tell(**change): state.update(change); (probe / "new.json").write_text(json.dumps(state)); os.replace(probe / "new.json", probe / "state.json")
        tell()
        (root / "claude").write_text(CLAUDE); (root / "claude").chmod(0o755)
        (home / ".local/share/opencode/auth.json").write_text(json.dumps({"openai": {"type": "oauth", "refresh": "fixture-refresh", "access": "fixture-access", "expires": int(time.time() * 1000) + 86400000, "accountId": "fixture"}}))
        paid = {"package": "@opencode/ai/providers/openai-compatible", "settings": {"baseURL": services.address + "/v1", "apiKey": "fixture"}, "models": {"m": {"name": "Paid", "capabilities": {"tools": True}}}}
        https = {"package": "@opencode/ai/providers/openai-compatible", "settings": {"baseURL": "https://custom-https.example/v1", "apiKey": "fixture-https-key"}, "models": {"m": {"name": "Secure", "capabilities": {"tools": True}}}}
        remote_http = {"package": "@opencode/ai/providers/openai-compatible", "settings": {"baseURL": "http://remote.example/v1", "apiKey": "fixture-remote-key"}, "models": {"m": {"name": "Remote", "capabilities": {"tools": True}}}}
        deepseek = "deepseek/deepseek-v4.1-flash"
        plan_model = {"modelID": deepseek, "name": "DeepSeek", "cost": {"input": 0.06, "output": 0.24, "cache": {"read": 0.003}}, "capabilities": {"tools": True}}
        plan_providers = {
            name: {"name": label, "package": "@opencode/ai/providers/openai-compatible",
                   "settings": {"baseURL": "https://api.openscale.so/v1", "apiKey": key},
                   "models": {deepseek: json.loads(json.dumps(plan_model))}}
            for name, label, key in (("openscale-plan", "OpenScale Unlimited", "sk-openscale-plan-fixture"),
                                     ("openscale-plan-2", "OpenScale 2", "sk-openscale-plan-fixture-2"))
        }
        def config_text(extra=None):
            providers = {"paid": paid, "remote-http": remote_http, "custom-https": https, **(extra or {})}
            return json.dumps({"plugins": [{"package": f"file://{plugin}", "options": {"openScaleAgents": {"openscale-plan": 16, "openscale-plan-2": 8}}}, f"file://{usage}", f"file://{probe}"], "model": "openai/gpt-6.3-astra", "experimental": {"codemode": True}, "providers": providers})
        (home / ".config/opencode/opencode.json").write_text(config_text({"openai": {"settings": {"transport": "http"}}} if alone else None))
        with socket.socket() as s: s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]
        env = {"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(root / "tmp"), "OPENCODE_PASSWORD": "fixture-only", "OPENCODE_CLAUDE_PATH": str(root / "claude"), "NODE_EXTRA_CA_CERTS": secure.cert, "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"}
        start = lambda: subprocess.Popen([opencode, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=folders[0], env=env, stdout=(root / "out").open("a"), stderr=subprocess.STDOUT)
        process = start()
        auth = "Basic " + base64.b64encode(b"opencode:fixture-only").decode()

        def call(method, path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(), headers={"Authorization": auth, "Content-Type": "application/json"})
            try: text = urllib.request.urlopen(request, timeout=30).read(); return json.loads(text) if text else None
            except urllib.error.HTTPError as error: return {"error": error.read().decode()[:300]}
            except OSError as error: return {"error": str(error)}
        rpc = lambda method, body=None, folder=folders[0]: (call("POST", f"/api/rpc/unbound.limits/{method}?location[directory]={folder}", {"input": body or {}}) or {}).get("output") or {}
        usage_rpc = lambda method, body=None, folder=folders[0]: (call("POST", f"/api/rpc/unbound.usage/{method}?location[directory]={folder}", {"input": body or {}}) or {}).get("output") or {}
        limits = lambda **more: rpc("getLimits", {"provider": "openai", "model": "gpt-6.3-astra", **more})
        phone = lambda: [json.loads(line) for line in (probe / "push.jsonl").read_text().splitlines()] if (probe / "push.jsonl").exists() else []
        titles = lambda: [alert["title"] for alert in phone()]
        messages = lambda sid: call("GET", f"/api/session/{sid}/message")["data"][::-1]

        def plan_rows():
            return {row["provider"]: row for row in rpc("listLimits", {"fresh": True, "timeZone": "America/New_York"}).get("balances", []) if row.get("provider", "").startswith("openscale-plan")}

        def chat(provider="openai", model="gpt-6.3-astra", folder=folders[0], **more):
            return call("POST", "/api/session", {"title": "Test", "location": {"directory": str(folder)}, "model": {"providerID": provider, "id": model}, **more})["data"]["id"]

        def ask(sid, text="hello"):
            idle = sum(m["type"] == "idle" for m in messages(sid))
            call("POST", f"/api/session/{sid}/prompt", {"text": text})
            until(lambda: sum(m["type"] == "idle" for m in messages(sid)) > idle, 20)
            return "".join(part.get("text", "") for m in messages(sid) if m["type"] == "assistant" for part in m["content"])
        def read(percent):
            """What the usage page says from now on, and one fresh look at it."""
            services.percent = percent; services.reply = None; time.sleep(1.6); return limits(fresh=True)
        try:
            ready = until(lambda: limits().get("state") == "ok", 40)
            check("the ChatGPT plan is read by itself", ready and limits()["reached"] is False and limits()["hasCredits"] is True and limits()["label"] == "weekly ChatGPT allowance", [limits(), call("GET", f"/api/plugin?location[directory]={folders[0]}"), call("GET", "/api/integration/openai")])
            window = rpc("listLimits")["providers"][0]["windows"][0]
            pace = window.get("pace", {})
            check("a known window returns pace alongside existing meter fields", window["percent"] == 40 and pace.get("average") == {"status": "lasts-to-reset"} and pace.get("recent") == {"status": "unknown"}, window)
            sid = chat(); main_chat = chat(folder=folders[1], metadata={"unbound.sidebar": {"primary": True}}); chat()
            device = {"callbackURL": "https://127.0.0.1:9/x", "expiresAt": int(time.time() * 1000) + 86400000, "publicKey": public_key(), "platform": "ios", "name": "fixture"}
            registered = call("PUT", "/api/experimental/push/device/0b0c6c3e-6a0f-4b1c-9a51-2f3c1c9d0a11", device)
            check("a phone is registered", "error" not in (registered or {}), registered)
            until(lambda: rpc("listLimits", folder=folders[1]))

            if not alone:
                leader = chat("paid", "m")
                worker = chat("paid", "m", parentID=leader)
                other = chat("paid", "m", folder=folders[1])
                child_row = call("GET", f"/api/session/{worker}")["data"]
                other_row = call("GET", f"/api/session/{other}")["data"]
                check("the fixture has a child and a separate project location", child_row.get("parentID") == leader and
                    [child_row["location"]["directory"], other_row["location"]["directory"]] == list(map(str, folders)))
                reads = services.reads
                for role, session in (("leader", leader), ("worker", worker), ("other", other)):
                    ask(session, f"CHECK_FIXTURE_PACE_{role}")
                prompts = services.pace_prompts.values()
                results = services.pace_results
                check("pace is searchable, not a direct or described tool in the model prompt", len(prompts) == 3 and all(
                    "unbound_limits_pace" not in [tool["function"]["name"] for tool in prompt["tools"]] and
                    "Read subscription usage, resets" not in json.dumps(prompt) for prompt in prompts),
                    [[tool["function"]["name"] for tool in prompt["tools"]] for prompt in prompts])
                check("a coordinator, child, and second project use the same meter without another service read", services.reads == reads and
                    set(results) == {"leader", "worker", "other"} and all(item == results["leader"] for item in results.values()) and
                    "40% used" in str(results["leader"]) and "avg lasts to reset, recent unknown" in str(results["leader"]),
                    {"reads_before": reads, "reads_after": services.reads, "results": results})
                if "leader" in results: print(f"PACE TOOL {results['leader']}", flush=True)

            if alone:
                services.reply = 96; answer = ask(sid)
                check("a reply over HTTP updates the limit", answer == "Hello" and limits()["state"] == "near" and services.sockets == 0, [answer, limits(), services.sockets])
                check("alerts work without the other plugins", until(lambda: titles() == ["ChatGPT is at 96%"]), titles())
                services.percent, services.reply = 100, None; services.refusal = {"error": {"type": "usage_limit_reached", "message": "The usage limit has been reached", "plan_type": "pro", "resets_at": services.week}}
                ask(sid)
                check("a refused message shows the plan is used up", until(lambda: titles()[1:] == ["ChatGPT is used up"]) and limits()["resetAt"] == services.week * 1000, [titles(), limits()])
                return

            reads = services.reads; services.reply = 96
            answer = ask(sid)
            check("a reply updates the limit at once, without another request", answer == "Hello" and services.sockets == 1 and limits()["state"] == "near" and services.reads == reads, [answer, services.sockets, limits(), services.reads, reads])
            check("the 95% alert is sent", until(phone) and phone()[0]["title"] == "ChatGPT is at 96%" and phone()[0]["sessionID"] == main_chat and "resets" in phone()[0]["body"], phone())
            services.reply = 97; ask(sid); read(98); time.sleep(2)
            check("it is sent once, with two folders open", titles() == ["ChatGPT is at 96%"], titles())

            tell(quiet=True); full = read(100); time.sleep(5)
            check("quiet hours hold the 100% alert", full["reached"] is True and full["resetAt"] == services.week * 1000 and len(phone()) == 1, [full, titles()])
            tell(quiet=False)
            check("it goes out afterwards", until(lambda: titles()[1:] == ["ChatGPT is used up"]), titles())
            process.terminate(); process.wait(10)
            if not alone:
                (home / ".config/opencode/opencode.json").write_text(config_text(plan_providers))
            process = start()
            until(lambda: limits().get("reached") is True, 40); time.sleep(5)
            check("a restart doesn't repeat alerts", len(phone()) == 2, titles())
            if not alone:
                plan_chat = chat("openscale-plan", deepseek)
                history_chat = chat("openscale-plan", deepseek)
                until(lambda: rpc("listLimits", {"fresh": True, "timeZone": "America/New_York"}).get("balances"), 20)
                services.plan_delay = 1.2
                call("POST", f"/api/session/{plan_chat}/prompt", {"text": "run on the flat plan"})
                mid_row = {}
                def live_omitted():
                    usage = (plan_rows().get("openscale-plan") or {}).get("usage")
                    if not usage: return False
                    mid_row.update(usage)
                    return "today" in usage and "live" not in usage
                saw_omitted = until(live_omitted, 6)
                until(lambda: any(m["type"] == "idle" for m in messages(plan_chat)), 20)
                answer = "".join(part.get("text", "") for m in messages(plan_chat) if m["type"] == "assistant" for part in m["content"])
                services.plan_delay = 0.35
                check("live agent counts are omitted on OpenCode 2.6.7", saw_omitted, mid_row)
                check("a flat plan answers through its provider", "Plan reply" in answer, answer)
                now = int(time.time() * 1000)
                def old_message(mid, at, tokens):
                    return {"id": mid, "type": "assistant", "model": {"providerID": "openscale-plan", "id": deepseek}, "tokens": tokens,
                            "time": {"created": at, "firstToken": at + 9000, "completed": at + 9100}}
                imported = usage_rpc("importHistory", {"sessionID": history_chat, "messages": [
                    old_message("msg_plan_week", now - 3 * 86400000, {"input": 500_000, "output": 0, "reasoning": 0, "cache": {"read": 0, "write": 0}}),
                    old_message("msg_plan_old", now - 8 * 86400000, {"input": 9_000_000, "output": 0, "reasoning": 0, "cache": {"read": 0, "write": 0}}),
                ]})
                check("older flat-plan history comes in through the usage RPC", imported.get("ok") is True, imported)
                until(lambda: (plan_rows().get("openscale-plan") or {}).get("usage", {}).get("last7Days", {}).get("answers") == 2, 20)
                rows = plan_rows()
                print("PLAN ROWS " + json.dumps(rows), flush=True)
                check("flat plans show server-counted use and wait after a restart",
                      set(rows) == {"openscale-plan", "openscale-plan-2"}
                      and rows["openscale-plan"]["usage"]["counted"] == "server"
                      and rows["openscale-plan"]["usage"]["timeZone"] == "America/New_York"
                      and rows["openscale-plan"]["usage"]["today"]["answers"] == 1
                      and rows["openscale-plan"]["usage"]["today"]["tokens"] > 0
                      and rows["openscale-plan"]["usage"]["today"]["costUsd"] > 0
                      and rows["openscale-plan"]["usage"]["last7Days"]["answers"] == 2
                      and rows["openscale-plan"]["usage"]["last7Days"]["tokens"] == rows["openscale-plan"]["usage"]["today"]["tokens"] + 500_000
                      and rows["openscale-plan"]["usage"]["wait"]["samples"] == 1
                      and rows["openscale-plan"]["usage"]["wait"]["minutes"] == 15
                      and 200 <= rows["openscale-plan"]["usage"]["wait"]["averageMs"] <= 5000
                      and "live" not in rows["openscale-plan"]["usage"]
                      and rows["openscale-plan-2"]["usage"]["today"] == {"answers": 0, "tokens": 0, "costUsd": 0}
                      and rows["openscale-plan-2"]["usage"]["last7Days"] == {"answers": 0, "tokens": 0, "costUsd": 0}
                      and "live" not in rows["openscale-plan-2"]["usage"]
                      and "wait" not in rows["openscale-plan-2"]["usage"],
                      rows)
            tell(pauses=[{"provider": "openai", "state": "waiting"}]); time.sleep(1); tell(pauses=[])
            services.week += 7 * 86400; read(1)
            check("a reset is announced", until(lambda: len(phone()) == 3) and phone()[2]["title"] == "ChatGPT is available again" and "carried on" in phone()[2]["body"], phone())

            tell(pauses=[{"provider": "openai", "state": "asking"}]); read(100); time.sleep(4)
            check("a chat that is already asking replaces the 100% alert", len(phone()) == 3, titles())
            tell(pauses=[]); read(1); until(lambda: len(phone()) == 4)
            before = len(phone()); saved = rpc("updateSettings", {"alerts": False}); read(97); time.sleep(1.5)
            check("alerts can be switched off", saved == {"ok": True, "alerts": False} and rpc("listLimits")["alerts"] is False and len(phone()) == before, titles())
            rpc("updateSettings", {"alerts": True}); read(1)

            reads = services.reads; [limits(fresh=True) for _ in range(10)]
            check("asking often doesn't ask ChatGPT often", services.reads - reads <= 1, services.reads - reads)
            services.usage = 503; down = read(1); services.usage = 200
            check("if ChatGPT's page is down, the last reading stands", down["state"] == "ok", down)

            services.refusal = {"error": {"type": "insufficient_quota", "code": "insufficient_quota", "message": "You exceeded your current quota"}}
            before = len(phone()); paid_chat = chat("paid", "m"); ask(paid_chat); services.refusal = None; time.sleep(1.5)
            listed = rpc("listLimits", {"fresh": True, "timeZone": "America/New_York"})
            check("an API key isn't shown as a plan", [row["provider"] for row in listed["providers"]] == ["openai"] and len(phone()) == before, listed)
            balances = {row["provider"]: row for row in listed.get("balances", [])}
            check("a local provider costs nothing and gets no balance row", "paid" not in balances and set(balances) == {"remote-http", "custom-https", "openscale-plan", "openscale-plan-2"}, listed.get("balances"))
            check("a public non-HTTPS provider gets a plain not-offered row", balances["remote-http"]["kind"] == "not-offered" and balances["remote-http"]["note"] and balances["remote-http"]["checkedAt"], balances.get("remote-http"))
            secure_row = balances.get("custom-https", {})
            check("an HTTPS API-key provider shows its credit balance", secure_row.get("kind") == "credit" and secure_row.get("balance") == {"left": 8.42, "currency": "USD"} and secure_row.get("state") == "ok" and secure_row.get("checkedAt") and secure.authorization == "Bearer fixture-https-key", [secure_row, secure.authorization, secure.requests])
            secure.balance = "12.00"
            refilled = {row["provider"]: row for row in rpc("listLimits", {"fresh": True})["balances"]}.get("custom-https", {})
            check("reopening the page shows a refill", refilled.get("balance") == {"left": 12, "currency": "USD"}, refilled)
            check("a provider without a plan is unknown", rpc("getLimits", {"provider": "paid", "model": "m"})["reached"] is None)

            call("POST", "/api/integration/claude-agent/connect/external", {"methodID": "claude-login"})
            def claude(): return next((row for row in rpc("listLimits", {"fresh": True})["providers"] if row["provider"] == "claude-agent"), {})
            check("a newly connected plan appears by itself", until(lambda: [window["percent"] for window in claude().get("windows", [])] == [34, 41]), claude())
            services.percent = 55
            credential = call("GET", "/api/integration/openai")["data"]["connections"][0]["id"]
            call("DELETE", f"/api/credential/{credential}")
            check("a plan that is disconnected goes away", until(lambda: "openai" not in [row["provider"] for row in rpc("listLimits")["providers"]], 15), rpc("listLimits"))
        finally:
            process.terminate(); process.wait(10)
            secure.close()
            if check.failed: print((root / "out").read_text()[-3000:])


def public_key():
    """A valid P-256 point. Nothing is ever delivered to it."""
    run = subprocess.run(["node", "-e", "const e=require('crypto').createECDH('prime256v1');e.generateKeys();console.log(e.getPublicKey('base64'))"], check=True, capture_output=True, text=True)
    return run.stdout.strip()


def run(opencode, alone):
    try: scenario(opencode, alone)
    except Exception: traceback.print_exc(); check.failed += 1


def main():
    parser = argparse.ArgumentParser(); parser.add_argument("--opencode", required=True); args = parser.parse_args()
    runs = [threading.Thread(target=run, args=(args.opencode, alone)) for alone in (False, True)]
    for thread in runs: thread.start()
    for thread in runs: thread.join()
    print(f"{check.failed} failed"); sys.exit(bool(check.failed))


if __name__ == "__main__": main()
