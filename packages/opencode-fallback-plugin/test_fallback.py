#!/usr/bin/env python3
"""Makes scripted models fail on stock OpenCode 2.6.7 and checks that the conversation carries on."""
import argparse, base64, http.server, json, os, re, socket, socketserver, subprocess, sys, tempfile, threading, time
import urllib.error, urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
CAPACITY_ERROR = {"error": {
    "message": "The model is temporarily at capacity. Retry after the Retry-After interval with backoff.",
    "type": "rate_limit_error", "code": "model_at_capacity", "status": 429,
}}
DEEPSEEK = "deepseek/deepseek-v4.1-flash"
PLAN_MODELS = ("openscale-plan", "openscale-plan-2", "openscale")
UNIT = r'''
import { fallbackFor, isAboutConversation, isOpenScalePlan, isPrivateHost, mergeSettings, reasonFor, refOf, restFor, shouldWait } from "./index.mjs"
import { combine, isPlanLimit, keepsGoing, question } from "./pause.mjs"
const base = { fallback: "a/default", agents: { explore: "b/own#high", plan: "off" }, planLimit: "ask" }
const bad = (patch) => { try { mergeSettings(base, patch); return false } catch { return true } }
const wait = (type, attempt, delay = 2000, retry = true) => shouldWait({ attempt, decision: { retry, delay }, error: { type } })
const checks = {
  own: fallbackFor(base, "explore").variant === "high" && fallbackFor(base, "explore").id === "own",
  inherit: fallbackFor(base, "build").id === "default", off: fallbackFor(base, "plan") === null,
  proactive: fallbackFor(base, "proactive") === null, prototype: fallbackFor(base, "constructor").id === "default",
  slash: refOf("omlx/org/model").id === "org/model" && refOf("nope") === null,
  clear: !("explore" in mergeSettings(base, { agents: { explore: null } }).agents),
  invalid: bad({ fallback: "x" }) && bad({ agents: { build: 3 } }) && bad({ planLimit: "yes" }),
  hosts: ["localhost", "127.0.0.1", "100.104.1.2", "192.168.1.4", "172.20.0.1", "studio.local", "a.b.ts.net", "[::1]", "[fd7a::1]"].every(isPrivateHost)
    && !["api.openai.com", "100.20.1.1", "172.40.0.1", "8.8.8.8", "fd.example.com"].some(isPrivateHost),
  wait: wait("provider.internal", 2) && !wait("provider.internal", 3) && !wait("provider.rate-limit", 2, 90000) && !wait("provider.quota", 2) && !wait("provider.internal", 2, 0, false),
  limits: ["provider.quota", "provider.chatgpt-limit", "provider.go-limit"].every((type) => isPlanLimit({ type })) && !["provider.rate-limit", "provider.internal", undefined].some((type) => isPlanLimit({ type })),
  google: ((used, other) => isPlanLimit(used, "google-ai-plan") && !isPlanLimit(other, "google-ai-plan") && isPlanLimit(other, "openai") && reasonFor(other, "google-ai-plan") === "failed" && reasonFor(used, "google-ai-plan") === "limit")(
    { type: "provider.quota", message: "You've reached your monthly Google AI Ultra allowance in third-party apps." }, { type: "provider.quota", message: "This model or feature isn't available on the Google AI Ultra plan." }),
  reading: combine(null, null).reached === undefined && combine({ reached: false, checkedAt: 1 }, { at: 2, until: 9 }, 5).reached && !combine({ reached: false, checkedAt: 3 }, { at: 2, until: 9 }, 5).reached
    && !combine({ reached: false, checkedAt: 1 }, { at: 2, until: 4 }, 5).reached && combine({ reached: true, hasCredits: true }, { at: 2, until: 9 }, 5).hasCredits === false
    && combine({ reached: false, checkedAt: 3 }, { at: 2, holdUntil: 6, until: 9 }, 5).reached && !combine({ reached: false, checkedAt: 7 }, { at: 2, holdUntil: 6, until: 9 }, 8).reached,
  question: ((form) => form.title === "Your weekly ChatGPT allowance is used up" && form.fields[0].options.map((o) => o.value).join() === "switch,wait,credits" && form.fields[0].description.endsWith("resets on Saturday at 4:59 PM."))(
    question({ limit: { name: "ChatGPT", label: "weekly ChatGPT allowance", resetAt: Date.UTC(2026, 11, 26, 21, 59), hasCredits: true }, target: { name: "X" }, timeZone: "America/New_York" }))
    && question({ limit: {}, provider: "p" }).fields[0].options.map((o) => o.value).join() === "wait",
  exempt: keepsGoing(["/a/b"], { location: { directory: "/a/b/c" } }) && keepsGoing(["id"], { projectID: "id" }) && !keepsGoing(["/a/b"], { location: { directory: "/a/bc" } })
    && !keepsGoing(["global", "/", "", null], { projectID: "global", location: { directory: "/a" } }) && !keepsGoing([], {}),
  rests: restFor({ error: { type: "provider.chatgpt-limit" } }) === 3600000 && restFor({ error: { type: "provider.auth" } }) === 600000
    && [[1000, 120000], [300000, 300000], [9000000, 3600000]].every(([delay, rest]) => restFor({ error: { type: "provider.rate-limit", status: 429 }, decision: { retry: true, delay } }) === rest),
  hosted: ((lost) => shouldWait(lost(3), true) && !shouldWait(lost(4), true) && !shouldWait(lost(2), false) && restFor(lost(4), "p", true) === 120000 && restFor(lost(2), "p", false) === 600000)(
    (attempt) => ({ attempt, decision: { retry: true, delay: 2000 }, error: { type: "provider.transport", message: "Connection timed out" } })),
  conversation: isAboutConversation({ type: "provider.invalid-request", status: 400 }) && !isAboutConversation({ type: "provider.invalid-request", status: 404 }) && !isAboutConversation({ type: "provider.auth" }),
  reasons: reasonFor({ type: "provider.internal", message: "Insufficient memory" }) === "memory" && reasonFor({ type: "provider.chatgpt-limit" }) === "limit" && reasonFor({ type: "provider.auth" }) === "sign_in",
  plans: isOpenScalePlan("openscale-plan", null) && isOpenScalePlan("openscale-plan-2", "sk-openscale-plan-fixture")
    && !isOpenScalePlan("openscale", "sk-openscale-payg-fixture") && !isOpenScalePlan("openscale-plan-2", "fixture"),
}
console.log(JSON.stringify(checks))
'''
def google(allowance):
    """Google's own answer. OpenCode turns it into a used-up quota, also when the plan never included the model."""
    return 429, {"error": {"code": 429, "status": "RESOURCE_EXHAUSTED", "message": "You exceeded your current quota.", "details": [
        {"@type": "type.googleapis.com/google.rpc.QuotaFailure", "violations": [{"quotaId": "RequestsPerMonth", "quotaValue": allowance}]},
        {"@type": "type.googleapis.com/google.rpc.RetryInfo", "retryDelay": "273600s"}]}}


ERRORS = {
    "quota": (429, {"error": {"type": "usage_limit_reached", "message": "The usage limit has been reached"}}),
    "openuncensored": (402, {"error": {"type": "insufficient_quota", "code": "insufficient_quota", "message": "Insufficient credits"}}),
    "second": (429, {"error": {"type": "insufficient_quota", "code": "insufficient_quota", "message": "You exceeded your current quota"}}),
    "google-ai-plan": google("0"),
    "memory": (507, {"error": {"message": "Insufficient memory to load model"}}),
    "picky": (400, {"error": {"message": "Invalid value in this conversation"}}),
    "signin": (401, {"error": {"message": "bad key"}}),
    "missing": (404, {"error": {"message": "model not found"}}),
    "context": (400, {"error": {"code": "context_length_exceeded", "message": "This model's maximum context length is 8192 tokens."}}),
}


# Lets a test make every storage call of the plugin fail.
BREAKABLE = """async setup(real) {
    const { existsSync } = await import("node:fs")
    const ctx = Object.create(real, { storage: { value: new Proxy({}, { get: (_, name) => async (...input) => {
      if (existsSync(%s)) throw new Error("forced")
      return real.storage[name](...input)
    } }) } })"""


class Models:
    """One address per model name. `calls` counts the turns each one received."""
    def __init__(self):
        self.calls, self.healthy, self.ports = {}, set(), {}
        self.capacity_attempts = []
        self.capacity_duration = 0
        self.capacity_after_tool_call = False
        self.placement_attached = {}
        self.placement_release = threading.Event()
        self.placement_no_headers = threading.Event()
        self.placement_busy_left = 0

    def serve(self, name):
        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_): pass

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                if body.get("tools") or name == "paid-model": owner.calls[name] = owner.calls.get(name, 0) + 1
                count, mode = owner.calls.get(name, 0), "good" if name in owner.healthy or (name == "picky" and "REFUSE" not in json.dumps(body)) else name
                if mode in ERRORS or (mode == "blip" and count == 1) or (mode == "later" and count <= 3) or mode == "broken":
                    status, error = ERRORS.get(mode, (500, {"error": {"message": "boom"}}))
                    self.send_response(status); self.send_header("Content-Type", "application/json"); self.end_headers()
                    self.wfile.write(json.dumps(error).encode()); return
                if mode == "gone" or (mode == "lost" and count == 1): self.connection.shutdown(socket.SHUT_RDWR); return
                if mode == "silent": time.sleep(20); return
                last = json.dumps(body["messages"][-1]) if body["messages"][-1]["role"] == "user" else ""
                if name == "openscale-plan-2" and "PLACEMENT_STOP_BEFORE_HEADERS" in last:
                    owner.placement_no_headers.set()
                    owner.placement_release.wait(35)
                    return
                if name == "openscale-plan-2" and body.get("tools") and body["messages"][-1]["role"] == "tool" and owner.placement_busy_left:
                    owner.placement_busy_left -= 1
                    self.send_response(429); self.send_header("Content-Type", "application/json")
                    self.send_header("Retry-After", "1"); self.end_headers()
                    self.wfile.write(json.dumps({"error": {"type": "rate_limit_error", "code": "plan_slots_busy", "message": "All fixture slots are busy"}}).encode())
                    return
                self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()

                def send(delta, finish=None):
                    chunk = {"id": "x", "object": "chat.completion.chunk", "created": 1, "model": "m", "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
                    if finish and "FILL" in json.dumps(body["messages"][-1]): chunk["usage"] = {"prompt_tokens": 199500, "completion_tokens": 1, "total_tokens": 199501}
                    self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode()); self.wfile.flush()
                if name in PLAN_MODELS and "HOLDPLACEMENT" in last and body.get("tools"):
                    send({"role": "assistant"})
                    owner.placement_attached[name] = owner.placement_attached.get(name, 0) + 1
                    owner.placement_release.wait(25)
                if name in PLAN_MODELS and body.get("tools") and body["messages"][-1]["role"] == "tool":
                    duration = owner.capacity_duration
                    now = int(self.headers.get("x-fixture-time", 0))
                    owner.capacity_attempts.append(now)
                    if now < abs(duration):
                        error = CAPACITY_ERROR if duration >= 0 else {
                            "error": {**CAPACITY_ERROR["error"], "code": "rate_limit_exceeded"},
                        }
                        self.wfile.write(f"data: {json.dumps(error)}\n\n".encode())
                        return
                if mode == "cut":
                    send({"role": "assistant", "content": "Half an ans"}); time.sleep(0.2); self.connection.shutdown(socket.SHUT_RDWR); return
                if "DELEGATEPLACEMENT" in last:
                    input = {"agent": "general", "description": "Placement worker", "prompt": "RUN"}
                    if "EXPLICIT" in last: input["model"] = f"openscale-plan/{DEEPSEEK}#low"
                    if "PLAN_TWO" in last: input["model"] = f"openscale-plan-2/{DEEPSEEK}#low"
                    if followup := re.search(r"REUSE:(ses_[\w]+)", last):
                        input["sessionID"] = followup[1]
                        input["prompt"] = "Follow up"
                    if "CHANGE_PROVIDER" in last: input["model"] = "good/m"
                    if "BADLAUNCH" in last: input["description"] = "Reject native fixture launch"
                    if "STOPCASE" in last: input["prompt"] = "PLACEMENT_STOP_BEFORE_HEADERS"
                    call = ("subagent", input)
                elif "DELEGATE" in last:
                    call = ("subagent", {"agent": "explore", "description": "look", "prompt": "LOOK"})
                else:
                    call = ("shell", {"command": ("sleep 1.5; " if "RUN sleep" in last else "") + "echo x >> ran.txt", "description": "run"}) if "RUN" in last else None
                if call:
                    send({"role": "assistant", "tool_calls": [{"index": 0, "id": f"c{count}", "type": "function", "function": {"name": call[0], "arguments": json.dumps(call[1])}}]})
                    send({}, "tool_calls")
                    if name in PLAN_MODELS and owner.capacity_after_tool_call:
                        owner.capacity_after_tool_call = False
                        self.wfile.write(f"data: {json.dumps(CAPACITY_ERROR)}\n\n".encode())
                        return
                elif mode == "filtered": send({"role": "assistant", "content": ""}); send({}, "content_filter")
                else: send({"role": "assistant", "content": f"Answer from {name}"}); send({}, "stop")
                self.wfile.write(b"data: [DONE]\n\n")

        class Server(socketserver.ThreadingTCPServer): daemon_threads = True
        server = Server(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.ports[name] = server.server_address[1]


def check(name, ok, detail=""):
    print(f"{time.time() - check.start:5.1f}s " + ("PASS " if ok else "FAIL ") + name + (f": {detail}" if detail and not ok else ""), flush=True)
    check.failed += not ok
check.failed, check.start = 0, time.time()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--opencode", required=True)
    parser.add_argument("--only", choices=["capacity", "refill", "placement", "placement-bare"])
    parser.add_argument("--placement-archive", type=Path, help="Run the placement fixture against a pristine private archive")
    args = parser.parse_args()
    if args.placement_archive is not None and args.only != "placement":
        parser.error("--placement-archive requires --only placement")
    if args.only:
        scenario(args.opencode, args.only, args.placement_archive)
        sys.exit(bool(check.failed))
    unit = json.loads(subprocess.run(["node", "--input-type=module", "-e", UNIT], cwd=HERE, check=True, capture_output=True, text=True).stdout)
    for name, ok in unit.items(): check(f"rule: {name}", ok)
    with ThreadPoolExecutor() as pool: list(pool.map(lambda part: scenario(args.opencode, part), ("moves", "returns", "pauses", "capacity", "refill", "placement")))
    print(f"{check.failed} failed"); sys.exit(bool(check.failed))


def scenario(opencode, part, placement_archive=None):
    """Use short waits in the recovery and plan-pause fixtures."""
    quick = part in ("returns", "pauses", "refill")
    models = Models()
    for name in ("good", "other", "chat", "blip", "broken", "silent", "cut", "filtered", "openai", "later", "lost", "gone", *ERRORS): models.serve(name)
    if part in ("capacity", "placement", "placement-bare"):
        for name in PLAN_MODELS: models.serve(name)
        models.serve("paid-model")
    with socket.socket() as s: s.bind(("127.0.0.1", 0)); models.ports["refused"] = s.getsockname()[1]
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw:
        root = Path(raw).resolve(); project, home, plan = root / "files", root / "home", root / "plan"
        for path in (project, home / ".config/opencode", root / "tmp", root / "probe", root / "paid"): path.mkdir(parents=True)
        plan.write_text("{}")
        plugin = HERE
        if quick:
            plugin = root / "plugin"; plugin.mkdir()
            for file in ("package.json", "index.mjs", "pause.mjs", "worker-placement.mjs"): (plugin / file).write_text((HERE / file).read_text())
            for file, old, new in (("index.mjs", "const RETRY_AFTER = 10 * MINUTE", "const RETRY_AFTER = 2000"), ("index.mjs", "async setup(ctx) {", BREAKABLE % json.dumps(str(root / "break"))), ("pause.mjs", "const CHECK_EVERY = 5_000", "const CHECK_EVERY = 1000")):
                source = (plugin / file).read_text(); assert source.count(old) == 1; (plugin / file).write_text(source.replace(old, new))
        if part == "placement" and placement_archive is None:
            import shutil
            plugin = root / "plugin"
            plugin.mkdir()
            for filename in ("package.json", "index.mjs", "pause.mjs", "worker-placement.mjs"):
                shutil.copy2(HERE / filename, plugin / filename)
            index = plugin / "index.mjs"
            source = index.read_text()
            assert source.count("async setup(ctx) {") == 1
            state = plugin / "worker-placement.mjs"
            with state.open("a") as fixture:
                fixture.write("""
export function placementFixture(input) {
  if (input.action === "status") return { launches: launches.size, open: open.size }
  if (input.leaveReservation) launches.set("fixture-restart", { providerID: OPENSCALE_BACKUP, until: Date.now() + 120000 })
  if (input.broken) open[Symbol.iterator] = () => { throw new Error("fixture counter failure") }
  else delete open[Symbol.iterator]
  return { ok: true }
}
""")
            index.write_text(source.replace("async setup(ctx) {", BREAKABLE % json.dumps(str(root / "break")))
                .replace("import { isPlacedWorker", "import { placementFixture, isPlacedWorker")
                .replace("getFallbacks: objects,", "getFallbacks: objects, placementFixture: objects,")
                .replace("getFallbacks: readSettings,", "getFallbacks: readSettings, placementFixture: async (input) => placementFixture(input),"))
        (root / "probe/package.json").write_text(json.dumps({"name": "probe", "version": "1.0.0", "type": "module", "exports": {".": "./index.mjs", "./server": "./index.mjs"}}))
        # Stands in for the plugin that reads plan limits.
        (root / "probe/index.mjs").write_text('import fs from "node:fs"\nconst o = { type: "object" }\nexport default { id: "test.probe", async setup(ctx) {'
            ' await ctx.rpc.register({ id: "unbound.limits", methods: { getLimits: { input: o, output: o } }, events: {} },'
            f' {{ getLimits: async ({{ provider }}) => JSON.parse(fs.readFileSync({json.dumps(str(plan))}, "utf8"))[provider] ?? {{ reached: null }} }}) }} }}\n')
        if part == "placement":
            probe = root / "probe/index.mjs"
            probe.write_text(probe.read_text().replace("async setup(ctx) {", """async setup(ctx) {
              await ctx.tool.hook("execute.before", (event) => {
                if (event.tool === "subagent" && event.input?.description === "Reject native fixture launch")
                  event.input = { ...event.input, model: "bad-fixture/not-a-model" }
              })
            """))
        if part == "capacity":
            probe = root / "probe/index.mjs"
            probe.write_text(probe.read_text().replace("async setup(ctx) {", """async setup(ctx) {
              // Keep the native attempt count and feed the selected waits to the fixture clock.
              const time = new Map()
              const plans = new Set(["openscale-plan", "openscale-plan-2", "openscale"])
              await ctx.session.hook("retry", (event) => {
                if (!event.decision.retry || !plans.has(event.model?.providerID)) return
                time.set(event.sessionID, (time.get(event.sessionID) ?? 0) + event.decision.delay)
                event.decision = { retry: true, delay: 0 }
              })
              await ctx.session.hook("http.request", (event) => {
                event.request.headers.set("x-fixture-time", String(time.get(event.sessionID) ?? 0))
              })
            """))
        def provider(name, address=None):
            settings = {"baseURL": f"http://{address or f'{"0.0.0.0" if name in ("lost", "gone") else "127.0.0.1"}:{models.ports[name]}'}/v1", "apiKey": "fixture"}
            if name == "silent": settings["headerTimeout"] = 1500
            return {"name": name, "package": "aisdk:@ai-sdk/openai-compatible", "settings": settings, "models": {"m": {"name": name, "capabilities": {"tools": True}, "limit": {"context": 200000, "output": 1000}}}}
        providers = {name: provider(name) for name in models.ports}
        if part in ("capacity", "placement", "placement-bare"):
            providers["openscale-plan"]["models"][DEEPSEEK] = providers["openscale-plan"]["models"].pop("m")
            providers["openscale-plan"]["settings"]["apiKey"] = "sk-openscale-plan-home-fixture"
            for name, key in (("openscale-plan-2", "sk-openscale-plan-fixture"), ("openscale", "sk-openscale-payg-fixture")):
                providers[name] = provider(name)
                providers[name]["models"][DEEPSEEK] = providers[name]["models"].pop("m")
                providers[name]["settings"]["apiKey"] = key
        if part in ("placement", "placement-bare"):
            for name in PLAN_MODELS[:2]:
                key = root / (name + ".key")
                key.write_text(providers[name]["settings"]["apiKey"])
                providers[name]["settings"]["apiKey"] = "{file:" + str(key) + "}"
        providers["good"]["models"]["m"]["variants"] = [{"id": "medium"}]
        providers["asleep"] = provider("asleep", "10.255.255.1:8002")
        options = {"keepGoing": [str(root / "paid")], "waitForOpenScaleCapacity": part in ("capacity", "placement"), "placeOpenScaleWorkers": part == "placement"}
        if part == "placement":
            options = {"waitForOpenScaleCapacity": True, "placeOpenScaleWorkers": True}
        placement_pin = f"file:{placement_archive.resolve(strict=True)}" if placement_archive else f"file://{plugin}"
        agents = {"explore": {"model": "refused/m"}, "proactive": {"mode": "primary"}}
        if part in ("placement", "placement-bare"):
            agents["general"] = {"model": f"openscale-plan/{DEEPSEEK}#low"}
        plugin_entries = [f"file://{plugin}", f"file://{root / 'probe'}"] if part == "placement-bare" else [{"package": placement_pin, "options": options}, f"file://{root / 'probe'}"]
        (home / ".config/opencode/opencode.json").write_text(json.dumps({
            "plugins": plugin_entries, "model": "broken/m" if quick else "chat/m", "providers": providers,
            "agents": agents}))
        if part == "moves":
            (project / "opencode.json").write_text(json.dumps({"agents": {"reviewer": {"mode": "primary"}}}))
        def free():
            with socket.socket() as s: s.bind(("127.0.0.1", 0)); return s.getsockname()[1]
        port = free()
        start = lambda: subprocess.Popen([opencode, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=project,
            env={"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(root / "tmp"), "OPENCODE_PASSWORD": "fixture-only",
                 "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"},
            stdout=(root / "out").open("a"), stderr=subprocess.STDOUT)
        process = start()
        # The parts run side by side, so another one's server can take the port first. OpenCode then ends at once.
        for _ in range(5):
            try: process.wait(3)
            except subprocess.TimeoutExpired: break
            port = free(); process = start()
        auth = "Basic " + base64.b64encode(b"opencode:fixture-only").decode()

        def call(method, path, body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(),
                headers={"Authorization": auth, "Content-Type": "application/json"})
            try: text = urllib.request.urlopen(request, timeout=30).read(); return json.loads(text) if text else None
            except urllib.error.HTTPError as error: return {"error": error.read().decode()[:300]}
            except OSError as error: return {"error": str(error)}
        rpc = lambda method, body=None, folder=project: (call("POST", f"/api/rpc/unbound.fallback/{method}?location[directory]={folder}", {"input": body or {}}) or {}).get("output")
        messages = lambda sid: call("GET", f"/api/session/{sid}/message").get("data", [])[::-1]
        answers = lambda sid: ["".join(c.get("text", "") for c in m["content"]) for m in messages(sid) if m["type"] == "assistant"]
        switches = lambda sid: [(m.get("previous", {}).get("providerID"), m["model"]["providerID"]) for m in messages(sid) if m["type"] == "model-switched"]
        reasons = lambda sid: [c["reason"] for c in rpc("getChanges", {"sessionID": sid})["changes"]]

        def chat(model=None, agent=None, folder=project):
            body = {"title": "Test", "location": {"directory": str(folder)}}
            if model: body["model"] = {"providerID": model, "id": "m"}
            if agent: body["agent"] = agent
            return call("POST", "/api/session", body)["data"]["id"]

        def ask(sid, text="hello", seconds=20):
            idle = sum(m["type"] == "idle" for m in messages(sid)); start = time.time()
            call("POST", f"/api/session/{sid}/prompt", {"text": text})
            while time.time() - start < seconds and sum(m["type"] == "idle" for m in messages(sid)) == idle: time.sleep(0.1)
            return time.time() - start
        def ready():
            for _ in range(100):
                states = {p["id"]: p["state"] for p in (call("GET", f"/api/plugin?location[directory]={project}") or {}).get("data", [])}
                if "unbound.fallback" in states and "test.probe" in states: break
                time.sleep(0.2)
            return states

        def restart():
            nonlocal process
            process.terminate(); process.wait(10); process = start(); ready()
        try:
            states = ready()
            check("the plugin loads", "fail" not in json.dumps(states.get("unbound.fallback", "failed")), states.get("unbound.fallback"))

            if part == "placement":
                placement(models, project, ask, call, rpc, messages, answers, switches, restart, root / "out", inject=placement_archive is None)
                return
            if part == "placement-bare":
                placement_bare(models, project, ask, call, rpc, messages, answers, switches, restart, root / "out")
                return
            if part == "refill": refill(models, plan, project, chat, ask, call, rpc, messages, answers, switches, reasons, restart, home / ".config/opencode/opencode.json"); return
            if part == "returns": recovery(models, chat, ask, call, rpc, answers, switches, reasons); return
            if part == "pauses": pauses(models, plan, project, chat, ask, call, rpc, messages, answers, switches, reasons, restart, home / ".config/opencode/opencode.json"); return
            if part == "capacity":
                capacity(models, project, chat, ask, call, rpc, messages, answers, switches, restart, home / ".config/opencode/opencode.json")
                return

            sid = chat("signin"); ask(sid)
            check("nothing changes until a fallback is chosen", not switches(sid) and models.calls.get("good") is None, messages(sid))
            time.sleep(0.2)
            saved = rpc("updateFallbacks", {"settings": {"fallback": "good/m", "agents": {"explore": "other/m", "plan": "off"}}, "expectedRevision": 0})
            check("settings are saved", saved and saved["ok"] and saved["revision"] == 1 and rpc("getFallbacks")["settings"]["agents"]["explore"] == "other/m", saved)
            other = root / "elsewhere"; other.mkdir(); elsewhere = {}
            for _ in range(50):
                elsewhere = rpc("getFallbacks", folder=other) or {}
                if elsewhere: break
                time.sleep(0.2)
            check("every folder shares the settings", elsewhere.get("revision") == 1, elsewhere)
            check("an outdated save is refused", rpc("updateFallbacks", {"settings": {"fallback": None}, "expectedRevision": 0}) == {"ok": False, "error": "settings_conflict"})

            expected = {"memory": "memory", "signin": "sign_in", "missing": "failed", "broken": "failed", "refused": "unreachable", "asleep": "unreachable", "silent": "unreachable", "cut": "failed"}
            results = {}
            def run(name): sid = chat(name); results[name] = (sid, ask(sid))
            threads = [threading.Thread(target=run, args=(name,)) for name in expected]
            for thread in threads: thread.start()
            for thread in threads: thread.join()
            for name, reason in expected.items():
                sid, took = results[name]
                # This model is already resting from the first check.
                want = "resting" if name == "signin" else reason
                check(f"{name}: the fallback answers the same message", answers(sid)[-1:] == ["Answer from good"] and switches(sid) == [(name, "good")] and reasons(sid) == [want]
                      and sum(m["type"] == "user" for m in messages(sid)) == 1, [answers(sid), switches(sid), reasons(sid)])
            check("a sleeping computer is noticed quickly", results["asleep"][1] < 8, results["asleep"][1])

            sid = chat("blip"); ask(sid)
            check("one hiccup doesn't change the model", not switches(sid) and answers(sid)[-1:] == ["Answer from blip"], [switches(sid), answers(sid)])
            # 0.0.0.0 reaches this computer, but doesn't look like a private address.
            sid = chat("lost"); ask(sid)
            check("a hosted service may drop one connection", not switches(sid) and answers(sid)[-1:] == ["Answer from lost"], [reasons(sid), answers(sid)])
            sid = chat("gone"); ask(sid, seconds=40)
            check("when it keeps failing, the fallback answers", reasons(sid) == ["unreachable"] and answers(sid)[-1:] == ["Answer from good"] and models.calls["gone"] == 3, [reasons(sid), answers(sid), models.calls.get("gone")])
            sid = chat("context"); ask(sid)
            check("a full conversation is left to compaction", not switches(sid), switches(sid))
            sid = chat("filtered"); ask(sid)
            check("a declined answer isn't sent to another model", not switches(sid), switches(sid))

            change = rpc("getChanges", {"sessionID": results["memory"][0]})["changes"][0]
            check("a change names both models", (change["fromName"], change["toName"]) == ("memory", "good"), change)
            before = models.calls["broken"]; sid = chat("broken"); ask(sid)
            check("a model known to fail is skipped", models.calls["broken"] == before and reasons(sid) == ["resting"] and answers(sid) == ["Answer from good"], [reasons(sid), answers(sid)])
            sid = chat("missing", "plan"); ask(sid)
            check("an agent can have its fallback off", not switches(sid), switches(sid))

            sid = chat("chat"); ask(sid, "DELEGATE")
            child = call("GET", f"/api/session?parentID={sid}")["data"][0]["id"]
            # It runs in the background, so the chat can end first.
            for _ in range(80):
                if any(answers(child)): break
                time.sleep(0.1)
            check("a subagent uses its own fallback and the chat keeps its model", answers(child)[-1:] == ["Answer from other"] and not switches(sid), [answers(child), switches(sid)])
            sid = chat(); ask(sid)
            check("a healthy chat is left alone", answers(sid) == ["Answer from chat"] and not switches(sid), answers(sid))

            sid = chat("picky"); ask(sid, "REFUSE"); ask(sid)
            check("a conversation its model refuses stays on the fallback", reasons(sid) == ["failed"] and answers(sid) == ["Answer from good"] * 2, [reasons(sid), answers(sid)])
            sid = chat("picky"); ask(sid)
            check("the same model still works in other conversations", not switches(sid) and answers(sid) == ["Answer from picky"], [switches(sid), answers(sid)])
            sid = chat("broken"); ask(sid); models.healthy.add("broken")
            call("POST", f"/api/session/{sid}/model", {"model": {"providerID": "broken", "id": "m"}}); ask(sid); ask(sid)
            check("a resting model the owner picks is tried and kept", reasons(sid) == ["resting"] and answers(sid) == ["Answer from good", "Answer from broken", "Answer from broken"], [reasons(sid), answers(sid)])
            models.healthy.discard("broken"); before = models.calls["broken"]; ask(sid)
            check("if it still fails, the fallback takes over again", reasons(sid) == ["resting", "failed"] and answers(sid)[-1:] == ["Answer from good"], [reasons(sid), answers(sid)])

            models.healthy.add("signin"); call("POST", f"/api/session/{(sid := chat('chat'))}/model", {"model": {"providerID": "signin", "id": "m"}})
            busy = threading.Thread(target=ask, args=(sid, "RUN sleep")); busy.start(); time.sleep(0.8)
            check("a resting model picked in any chat gets a try", not reasons(sid) and models.calls["signin"] > 1, [reasons(sid), models.calls["signin"]])
            models.healthy.discard("signin"); failing = chat("signin"); ask(failing); models.healthy.add("signin"); busy.join()
            time.sleep(0.3); later = chat("signin"); ask(later); (project / "ran.txt").unlink()
            check("a good answer anywhere ends the wait", answers(failing) == ["Answer from good"] and answers(later) == ["Answer from signin"] and not reasons(later), [reasons(failing), answers(failing), answers(sid), reasons(later), answers(later)])

            sid = chat("openai"); ask(sid, "RUN")
            check("ChatGPT is used while the plan has allowance", not switches(sid) and (project / "ran.txt").read_text() == "x\n", switches(sid))

            first, second = chat("missing", "reviewer"), chat("missing", "reviewer")
            settings = rpc("getFallbacks")
            unsupported = call("POST", f"/api/rpc/unbound.fallback/unknownMethod?location[directory]={project}", {"input": {}})
            check("stock reports unsupported RPC methods without an output", "rpc.method_not_found" in unsupported.get("error", ""), unsupported)
            scope = rpc("updateProjectFallbacks", {"projectSessionID": first, "expectedRevision": 0,
                        "settings": {"agents": {"reviewer": "other/m"}}}, folder=other)
            check("stock RPC saves a project-only agent using the root's location",
                  scope and scope.get("ok") and scope["projectSessionID"] == first and scope["projectAgents"] == {"reviewer": "other/m"}
                  and scope["settings"] == settings["settings"], scope)
            ask(first); ask(second)
            check("stock sessions in the same folder keep independent backups",
                  answers(first)[-1:] == ["Answer from other"] and answers(second)[-1:] == ["Answer from good"],
                  [answers(first), answers(second)])
            check("the scoped save leaves legacy settings unchanged", rpc("getFallbacks") == settings)
            worktree_backups(root, home, call, rpc, ask, answers, switches)
        finally:
            process.terminate(); process.wait(10)
            if check.failed: print((root / "out").read_text()[-2000:])


def placement(models, project, ask, call, rpc, messages, answers, switches, restart, log, inject):
    home, backup = PLAN_MODELS[:2]
    pressure = project.parent / "pressure"
    pressure.mkdir()
    holders = []

    def chat(provider=home, folder=project, variant=None):
        return call("POST", "/api/session", {
            "title": "Placement fixture", "location": {"directory": str(folder)},
            "model": {"providerID": provider, "id": DEEPSEEK, **({"variant": variant} if variant else {})},
        })["data"]["id"]

    def fill(provider, count=16):
        ids = [chat(provider, pressure) for _ in range(count)]
        holders.extend(ids)
        with ThreadPoolExecutor() as pool:
            list(pool.map(lambda sid: call("POST", f"/api/session/{sid}/prompt", {"text": "HOLDPLACEMENT"}), ids))
        deadline = time.monotonic() + 8
        while models.placement_attached.get(provider, 0) < count and time.monotonic() < deadline:
            time.sleep(.05)
        check(f"{count} {provider} HTTP streams are open in another folder", models.placement_attached.get(provider) == count, models.placement_attached)

    def worker_of(root):
        for turn in messages(root):
            for part in turn.get("content", []):
                metadata = part.get("state", {}).get("metadata") or part.get("metadata") or {}
                if metadata.get("sessionID"):
                    return metadata["sessionID"]
        children = (call("GET", f"/api/session/{root}/children") or {}).get("data", [])
        return children[0]["id"] if children else None

    root, locked, saturated, released = chat(variant="high"), chat(backup), chat(), chat()
    saved = rpc("updateProjectFallbacks", {"projectSessionID": root, "settings": {"agents": {"general": f"{home}/{DEEPSEEK}#low"}}})
    check("the project has a valid ordinary fallback to plan 1", saved and saved.get("ok"), saved)
    def on_plan(owner, expected, text="DELEGATEPLACEMENT"):
        ask(owner, text)
        sid = worker_of(owner)
        return sid and call("GET", f"/api/session/{sid}")["data"]["model"]["providerID"] == expected

    def facility(method, data=None):
        result = rpc("placementFixture", {"action": method, **(data or {})})
        assert result is not None
        return result

    def placement_count():
        pattern = r"\d{4}-\d\d-\d\dT[\d:.]+Z unbound\.fallback\.openscale-spill openscale-plan=\d+ openscale-plan-2=\d+"
        import re
        lines = [line for line in log.read_text().splitlines() if "openscale-spill" in line]
        check("spill logs have only time and plan counts", all(re.search(pattern + r"$", line) for line in lines), lines)
        return len(lines)

    configured = rpc("updateFallbacks", {"settings": {"fallback": "good/m"}})
    check("a distinct ordinary failure fallback is present in the fixture", configured and configured.get("ok"), configured)
    try:
        fill(home)
        models.placement_busy_left = 1
        ask(root, "DELEGATEPLACEMENT_EXPLICIT")
        sid = worker_of(root)
        actual = sid and call("GET", f"/api/session/{sid}")["data"]["model"]
        check("a native subagent is born on the backup at its configured effort while home is full",
              actual and actual["providerID"] == backup and actual.get("variant") == "low", [actual, messages(root)])
        if not sid:
            return
        deadline = time.monotonic() + 9
        while not any(m["type"] == "idle" for m in messages(sid)) and time.monotonic() < deadline:
            time.sleep(.05)
        check("the native worker calls its shell tool once without a model-change message",
              answers(sid)[-1:] == [f"Answer from {backup}"] and not switches(sid) and
              (project / "ran.txt").exists() and (project / "ran.txt").read_text().splitlines() == ["x"],
              messages(sid))
        check("a plan-slots 429 does not send the placed worker back to plan 1",
              models.placement_busy_left == 0 and answers(sid)[-1:] == [f"Answer from {backup}"] and not switches(sid))
        check("the main chat was never switched", not switches(root) and call("GET", f"/api/session/{root}")["data"]["model"]["providerID"] == home)
        check("a project on plan 2 is never sent to plan 1", on_plan(locked, backup, "DELEGATEPLACEMENT_PLAN_TWO"))
        check("one completed spill emits one short count line", placement_count() == 1)
        saved = rpc("updateProjectFallbacks", {"projectSessionID": saturated, "settings": {"agents": {"general": f"{backup}/{DEEPSEEK}"}}})
        check("a second project opted into the backup", saved and saved.get("ok"), saved)
        fill(backup, 15)
        broken_launch = chat()
        ask(broken_launch, "DELEGATEPLACEMENT_BADLAUNCH")
        check("a failed native launch made no child and logged no spill", not worker_of(broken_launch) and placement_count() == 1)
        stopped_root = chat()
        check("a failed launch freed the last backup reservation", on_plan(stopped_root, backup, "DELEGATEPLACEMENT_STOPCASE"))
        stopped = worker_of(stopped_root)
        check("the stopped worker reached the provider without response headers", bool(stopped) and models.placement_no_headers.wait(5))
        ask(saturated, "DELEGATEPLACEMENT")
        child = worker_of(saturated)
        check("an eligible new worker uses home when both plans look full", child and call("GET", f"/api/session/{child}")["data"]["model"]["providerID"] == home, messages(saturated))
        if stopped:
            call("POST", f"/api/session/{stopped}/interrupt", {})
        deadline = time.monotonic() + 4
        while stopped and time.monotonic() < deadline and not any(t["type"] == "idle" for t in messages(stopped)): time.sleep(.05)
        check("a stopped request before HTTP headers frees the final backup slot", on_plan(chat(), backup))
        if inject:
            facility("counter", {"broken": True})
            try:
                check("a broken counter leaves the child on home", on_plan(chat(), home, "DELEGATEPLACEMENT_EXPLICIT"))
            finally:
                facility("counter", {"broken": False})
            (project.parent / "break").touch()
            try:
                check("a failed plugin settings read leaves the child on home", on_plan(chat(), home, "DELEGATEPLACEMENT_EXPLICIT"))
            finally:
                (project.parent / "break").unlink()
        off = rpc("updateFallbacks", {"settings": {"placeOpenScaleWorkers": False}})
        check("one settings write switches off placement without a reload",
              off and off.get("ok") and on_plan(chat(), home, "DELEGATEPLACEMENT_EXPLICIT"))
        ask(root, f"DELEGATEPLACEMENT_EXPLICIT REUSE:{sid}")
        check("repeating the plan 1 model in a native follow-up keeps the same placed child on plan 2 while off",
              worker_of(root) == sid and call("GET", f"/api/session/{sid}")["data"]["model"]["providerID"] == backup and not switches(sid))
        on = rpc("updateFallbacks", {"settings": {"placeOpenScaleWorkers": True}})
        check("startup routing can be resumed with the same settings write", on and on.get("ok") and on_plan(chat(), backup))
        other = call("POST", "/api/session", {"title": "Non-plan coordinator", "location": {"directory": str(project)},
                     "model": {"providerID": "chat", "id": "m"}})["data"]["id"]
        check("a main chat on another provider can spill its configured plan 1 worker", on_plan(other, backup))
        check("the main chat on another provider is unchanged", not switches(other))
    finally:
        models.placement_release.set()
    deadline = time.monotonic() + 8
    while holders and time.monotonic() < deadline:
        holders = [holder for holder in holders if not any(m["type"] == "idle" for m in messages(holder))]
        if holders: time.sleep(.05)
    check("the load streams have all closed", not holders, len(holders))
    saved = rpc("updateProjectFallbacks", {"projectSessionID": released, "settings": {"agents": {"general": f"{backup}/{DEEPSEEK}"}}})
    check("the new project opted into the backup before choosing", saved and saved.get("ok"), saved)
    ask(released, "DELEGATEPLACEMENT")
    next_child = worker_of(released)
    check("new workers prefer home after the response streams close",
          next_child and call("GET", f"/api/session/{next_child}")["data"]["model"]["providerID"] == home, messages(released))
    ask(sid)
    check("the placed worker stays on backup after home has room",
          answers(sid)[-1:] == [f"Answer from {backup}"] and not switches(sid), messages(sid))
    saved = rpc("updateProjectFallbacks", {"projectSessionID": root, "settings": {"agents": {"general": "good/m"}}})
    check("the project can also have an ordinary fallback to another provider", saved and saved.get("ok"), saved)
    models.placement_busy_left = 1
    good_before = models.calls.get("good", 0)
    ask(sid, "RUN")
    check("a plan-slots 429 does not send the placed worker to another provider either",
          models.placement_busy_left == 0 and answers(sid)[-1:] == [f"Answer from {backup}"] and not switches(sid)
          and models.calls.get("good", 0) == good_before)
    if inject:
        facility("counter", {"leaveReservation": True})
        check("the isolated server has a reservation before restart", facility("status")["launches"] > 0)
    restart()
    if inject:
        check("a restart clears outstanding process reservations", facility("status") == {"launches": 0, "open": 0})
    check("the same settings survive restart and a new worker still prefers home", on_plan(chat(), home))
    check("the placed worker keeps its persisted start model after restart",
          call("GET", f"/api/session/{sid}")["data"]["model"]["providerID"] == backup and not switches(sid))
    ask(root, f"DELEGATEPLACEMENT_EXPLICIT REUSE:{sid}")
    check("a repeat of the home model after restart still keeps the worker on its placement",
          call("GET", f"/api/session/{sid}")["data"]["model"]["providerID"] == backup and not switches(sid))
    ask(root, f"DELEGATEPLACEMENT_CHANGE_PROVIDER REUSE:{sid}")
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline and answers(sid)[-1:] != ["Answer from good"]:
        time.sleep(.05)
    actual = call("GET", f"/api/session/{sid}")["data"]["model"]
    check("a real provider change still goes through to the same existing child",
          worker_of(root) == sid and actual["providerID"] == "good" and answers(sid)[-1:] == ["Answer from good"],
          [actual, switches(sid), messages(root)[-3:], messages(sid)[-4:]])
    placement_count()


def placement_bare(models, project, ask, call, rpc, messages, answers, switches, restart, log):
    home, backup = PLAN_MODELS[:2]
    pressure = project.parent / "pressure"
    pressure.mkdir()
    holders = []

    def chat(provider=home):
        return call("POST", "/api/session", {
            "title": "Bare placement fixture", "location": {"directory": str(project)},
            "model": {"providerID": provider, "id": DEEPSEEK},
        })["data"]["id"]

    def fill(provider, count=16):
        ids = [chat(provider) for _ in range(count)]
        holders.extend(ids)
        with ThreadPoolExecutor() as pool:
            list(pool.map(lambda sid: call("POST", f"/api/session/{sid}/prompt", {"text": "HOLDPLACEMENT"}), ids))
        deadline = time.monotonic() + 8
        while models.placement_attached.get(provider, 0) < count and time.monotonic() < deadline:
            time.sleep(.05)
        check(f"{count} {provider} HTTP streams are open in another folder", models.placement_attached.get(provider) == count, models.placement_attached)

    def worker_of(root):
        for turn in messages(root):
            for part in turn.get("content", []):
                metadata = part.get("state", {}).get("metadata") or part.get("metadata") or {}
                if metadata.get("sessionID"):
                    return metadata["sessionID"]
        children = (call("GET", f"/api/session/{root}/children") or {}).get("data", [])
        return children[0]["id"] if children else None

    def idle(sid, seconds=10):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline and not any(m["type"] == "idle" for m in messages(sid)):
            time.sleep(.05)

    def launch(text="DELEGATEPLACEMENT_EXPLICIT"):
        owner = chat()
        ask(owner, text)
        sid = worker_of(owner)
        model = call("GET", f"/api/session/{sid}")["data"]["model"] if sid else None
        if sid:
            idle(sid)
        return owner, sid, model

    initial = rpc("getFallbacks") or {}
    check("bare install reports worker placement off",
          initial.get("settings", {}).get("placeOpenScaleWorkers") is False, initial)
    configured = rpc("updateFallbacks", {"settings": {"fallback": "good/m"}})
    check("bare install keeps placement off after an ordinary settings patch",
          configured and configured.get("ok") and configured.get("settings", {}).get("placeOpenScaleWorkers") is False, configured)
    try:
        fill(home)
        off_owner, off_child, off_model = launch()
        check("placement off leaves a new worker on plan 1",
              off_child and off_model["providerID"] == home, [off_model, messages(off_owner)])
        enabled = rpc("updateFallbacks", {"settings": {"placeOpenScaleWorkers": True}})
        check("bare install accepts enabling placement through settings",
              enabled and enabled.get("ok") and enabled.get("settings", {}).get("placeOpenScaleWorkers") is True and
              rpc("getFallbacks", {}).get("settings", {}).get("placeOpenScaleWorkers") is True, enabled)
        on_owner, placed, placed_model = launch()
        check("enabled placement starts a new worker on plan 2",
              placed and placed_model["providerID"] == backup and placed_model.get("variant") == "low", [placed_model, messages(on_owner)])
        if not placed:
            return
        check("the placed worker answers on plan 2 without a model-change message",
              answers(placed)[-1:] == [f"Answer from {backup}"] and not switches(placed), messages(placed))
        disabled = rpc("updateFallbacks", {"settings": {"placeOpenScaleWorkers": False}})
        check("bare install turns placement off through settings",
              disabled and disabled.get("ok") and disabled.get("settings", {}).get("placeOpenScaleWorkers") is False, disabled)
        again_owner, again_child, again_model = launch()
        check("placement off makes no new reroutes",
              again_child and again_model["providerID"] == home, [again_model, messages(again_owner)])
        ask(on_owner, f"DELEGATEPLACEMENT_EXPLICIT REUSE:{placed}")
        idle(placed)
        check("a placed worker keeps its placement after opt-out",
              worker_of(on_owner) == placed and call("GET", f"/api/session/{placed}")["data"]["model"]["providerID"] == backup and not switches(placed),
              messages(on_owner))
    finally:
        models.placement_release.set()
    deadline = time.monotonic() + 8
    while holders and time.monotonic() < deadline:
        holders = [holder for holder in holders if not any(m["type"] == "idle" for m in messages(holder))]
        if holders: time.sleep(.05)
    check("the bare fixture load streams have all closed", not holders, len(holders))


def capacity(models, project, chat, ask, call, rpc, messages, answers, switches, restart, config):
    parent = chat("good")
    rpc("updateFallbacks", {"settings": {"fallback": "paid-model/m"}})
    def worker(provider_id="openscale-plan"):
        return call("POST", "/api/session", {"title": "Capacity fixture", "parentID": parent, "agent": "general",
                    "model": {"providerID": provider_id, "id": DEEPSEEK}})["data"]["id"]

    for minutes in (2, 10, 15, 20, 0, -2):
        models.capacity_after_tool_call = minutes == 0
        models.capacity_duration = minutes * 60_000
        models.capacity_attempts.clear()
        paid_before = models.calls.get("paid-model", 0)
        sid = worker()
        ask(sid, "RUN")
        turns = messages(sid)
        times = models.capacity_attempts[:]
        output = project / "ran.txt"
        side_effects = output.read_text().splitlines() if output.exists() else []
        output.unlink(missing_ok=True)
        label = "capacity in the same stream as a tool call" if minutes == 0 else f"{minutes} minutes"
        expected_answer = ["Answer from paid-model"] if minutes < 0 else ["Answer from openscale-plan"]
        if minutes == 20:
            errors = [m["error"] for m in turns if m["type"] == "idle" and m.get("outcome") == "failed"]
            gaps = [later - earlier for earlier, later in zip(times, times[1:])]
            check("20 minutes: native attempts stop with the capacity error",
                  len(times) == 11 and gaps[:6] == sorted(set(gaps[:6]))
                  and 900_000 <= times[-1] < 960_000 and len(errors) == 1
                  and errors[0]["type"] == "provider.rate-limit" and errors[0]["status"] == 200, [times, errors])
        else:
            check(f"{label}: answers on the expected model", answers(sid)[-1:] == expected_answer
                  and (minutes < 0 or times and 0 < times[-1] and minutes * 60_000 <= times[-1] < minutes * 60_000 + 160_000),
                  [times, answers(sid), switches(sid)])
        if minutes >= 0:
            check(f"{label}: neither switches nor replays completed work",
                  not switches(sid) and models.calls.get("paid-model", 0) == paid_before and side_effects == ["x"]
                  and sum(m["type"] == "user" for m in turns) == 1 and not any(m["type"] == "synthetic" for m in turns),
                  [switches(sid), side_effects, models.calls, [m["type"] for m in turns]])
        else:
            check("a different OpenScale rate-limit code still uses the configured fallback",
                  switches(sid) == [("openscale-plan", "paid-model")] and side_effects == ["x"], switches(sid))

    # A second OpenScale Unlimited plan waits the same way.
    models.capacity_after_tool_call = False
    models.capacity_duration = 120_000
    models.capacity_attempts.clear()
    paid_before = models.calls.get("paid-model", 0)
    sid = worker("openscale-plan-2")
    ask(sid, "RUN")
    times = models.capacity_attempts[:]
    output = project / "ran.txt"
    side_effects = output.read_text().splitlines() if output.exists() else []
    output.unlink(missing_ok=True)
    check("second plan: waits and answers on the plan",
          answers(sid)[-1:] == ["Answer from openscale-plan-2"] and times and 120_000 <= times[-1] < 280_000
          and not switches(sid) and models.calls.get("paid-model", 0) == paid_before and side_effects == ["x"],
          [times, answers(sid), switches(sid), side_effects])

    # Pay-as-you-go OpenScale keeps its configured fallback when the model is at capacity.
    models.capacity_attempts.clear()
    paid_before = models.calls.get("paid-model", 0)
    sid = worker("openscale")
    ask(sid, "RUN")
    side_effects = output.read_text().splitlines() if output.exists() else []
    output.unlink(missing_ok=True)
    check("pay-as-you-go OpenScale uses the configured fallback",
          answers(sid)[-1:] == ["Answer from paid-model"] and switches(sid) == [("openscale", "paid-model")]
          and models.calls.get("paid-model", 0) == paid_before + 1 and side_effects == ["x"],
          [times, answers(sid), switches(sid), side_effects])

    settings = json.loads(config.read_text())
    del settings["plugins"][0]["options"]["waitForOpenScaleCapacity"]
    config.write_text(json.dumps(settings))
    restart()
    models.capacity_duration = 120_000
    sid = worker()
    ask(sid, "RUN")
    check("with the option omitted, the identical capacity error uses the configured fallback",
          switches(sid) == [("openscale-plan", "paid-model")] and answers(sid)[-1:] == ["Answer from paid-model"], switches(sid))


def worktree_backups(root, home, call, rpc, ask, answers, switches):
    """Move a native child to a real Git worktree, whose config hides the root's reviewer."""
    repo = root / "worktree-project"
    repo.mkdir()
    config = repo / "opencode.json"
    git_env = {"PATH": os.environ["PATH"], "HOME": str(home), "GIT_CONFIG_NOSYSTEM": "1"}

    def git(*args):
        subprocess.run(["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", *args],
                       cwd=repo, env=git_env, check=True, capture_output=True)

    def reviewer(hidden):
        config.write_text(json.dumps({"agents": {"reviewer": {"mode": "primary", "hidden": hidden}}}))

    git("init", "--quiet", "--initial-branch=main")
    reviewer(True)
    git("add", "opencode.json")
    git("commit", "--quiet", "-m", "Fixture")
    reviewer(False)

    coordinator = call("POST", "/api/session", {"title": "Worktree root", "location": {"directory": str(repo)}})["data"]
    worktree = call("POST", "/api/worktree", {"projectID": coordinator["projectID"],
                    "directory": str(root), "name": "worker-checkout"})["directory"]

    def reviewer_at(folder):
        # The first request opens the location; its configured agents can arrive afterwards.
        deadline = time.monotonic() + 8
        while True:
            result = call("GET", f"/api/agent/reviewer?location[directory]={folder}")
            if result.get("data"):
                return result["data"]
            if time.monotonic() >= deadline:
                raise AssertionError(f"Reviewer was not loaded at {folder}: {result}")
            time.sleep(0.1)

    check("the linked worktree has a different reviewer visibility setting",
          reviewer_at(repo)["hidden"] is False and reviewer_at(worktree)["hidden"] is True)
    project_id = coordinator["id"]
    legacy = rpc("getFallbacks")

    def choose(value, revision):
        return rpc("updateProjectFallbacks", {"projectSessionID": project_id, "expectedRevision": revision,
                   "settings": {"agents": {"reviewer": value}}}, folder=Path(worktree))

    def moved_worker():
        child = call("POST", "/api/session", {"parentID": project_id, "title": "Worker", "agent": "reviewer",
                     "model": {"providerID": "missing", "id": "m"}})["data"]["id"]
        move = call("POST", f"/api/session/{child}/move", {"directory": worktree})
        session = call("GET", f"/api/session/{child}")["data"]
        check("stock move keeps the worker's native parent in its new worktree",
              move is None and session["parentID"] == project_id and session["location"]["directory"] == worktree, [move, session])
        return child

    saved = choose("other/m", 0)
    check("stock accepts a backup for the reviewer at the root", saved and saved.get("ok"), saved)
    first = moved_worker()
    ask(first)
    check("the moved worker uses its root's backup", switches(first) == [("missing", "other")] and
          answers(first)[-1:] == ["Answer from other"], [switches(first), answers(first)])

    off = choose("off", 1)
    second = moved_worker()
    ask(second)
    check("the moved worker honors its root's off setting", off and off.get("ok") and not switches(second), [off, switches(second)])

    cleared = choose(None, 2)
    third = moved_worker()
    ask(first)
    ask(third)
    check("reset affects future failover but keeps a worker already using its backup",
          cleared and cleared.get("ok") and cleared["projectAgents"] == {} and cleared["revision"] == 3
          and answers(first)[-2:] == ["Answer from other", "Answer from other"] and answers(third)[-1:] == ["Answer from good"],
          [cleared, answers(first), answers(third)])
    check("saving, disabling and clearing project backups preserves the legacy settings", rpc("getFallbacks") == legacy)


def recovery(models, chat, ask, call, rpc, answers, switches, reasons):
    rpc("updateFallbacks", {"settings": {"fallback": "good/m"}})
    sid = chat(); ask(sid)
    check("a chat on the default model is covered", answers(sid)[-1:] == ["Answer from good"], [answers(sid), switches(sid)])
    models.healthy.add("broken"); time.sleep(2.2); ask(sid)
    check("the chat returns to its model after it recovers", answers(sid)[-1:] == ["Answer from broken"] and reasons(sid) == ["failed", "recovered"], [answers(sid), reasons(sid)])
    ask(sid)
    check("it then stays there", len(reasons(sid)) == 2 and answers(sid)[-1:] == ["Answer from broken"], reasons(sid))

    effort = chat("missing"); ask(effort)
    call("POST", f"/api/session/{effort}/model", {"model": {"providerID": "good", "id": "m", "variant": "medium"}})
    time.sleep(2.2); ask(effort)
    current = call("GET", f"/api/session/{effort}")["data"]["model"]
    check("stock keeps an effort picked on the same fallback model", current == {"providerID": "good", "id": "m", "variant": "medium"}
          and "recovered" not in reasons(effort) and answers(effort)[-2:] == ["Answer from good", "Answer from good"],
          [current, reasons(effort), answers(effort)])

    sid = chat("missing"); ask(sid)
    call("POST", f"/api/session/{sid}/model", {"model": {"providerID": "other", "id": "m"}}); time.sleep(2.2); ask(sid)
    check("a model the owner picks afterwards is kept", answers(sid)[-1:] == ["Answer from other"] and len(reasons(sid)) == 1, [answers(sid), reasons(sid)])

    rpc("updateFallbacks", {"settings": {"fallback": "signin/m"}})
    sid = chat("missing"); ask(sid)
    check("if both fail, the error is shown and nothing loops", len(switches(sid)) == 1 and models.calls["signin"] == 1, [switches(sid), models.calls])


def refill(models, plan, project, chat, ask, call, rpc, messages, answers, switches, reasons, restart, config):
    def until(test, seconds=8):
        end = time.time() + seconds
        while time.time() < end:
            if test(): return True
            time.sleep(0.1)
        return False
    forms = lambda sid: (call("GET", f"/api/session/{sid}/form") or {}).get("data", [])
    paused = lambda: {p["sessionID"]: p["state"] for p in rpc("getPauses")["pauses"]}
    def card(sid, old=()):
        found = [f for f in forms(sid) if f["id"] not in old]
        return found[0] if found else None
    def wait_card(sid, old=()):
        until(lambda: card(sid, old) is not None)
        return card(sid, old)
    def reply(sid, form, value):
        if form: call("POST", f"/api/session/{sid}/form/{form['id']}/reply", {"answer": {"q0": value}})
    def ids(sid): return {f["id"] for f in forms(sid)}
    def begin(model, text="hello"):
        sid = chat(model); threading.Thread(target=ask, args=(sid, text, 60), daemon=True).start(); return sid
    sent = lambda model: models.calls.get(model, 0)

    rpc("updateFallbacks", {"settings": {"fallback": "good/m"}})
    models.healthy.discard("openuncensored"); models.healthy.discard("second")

    # Empty credit provider refuses; the card uses credit words, not a reset.
    before = sent("openuncensored"); sid = begin("openuncensored")
    form = wait_card(sid)
    text = json.dumps(form or {})
    options = (form or {}).get("fields", [{}])[0].get("options", [])
    labels = [o.get("label", "") for o in options]
    title = (form or {}).get("fields", [{}])[0].get("title", "")
    check("a credit refusal asks in credit words", form is not None and "out of credits" in title.lower()
          and "still" not in title.lower() and "reset" not in text.lower() and "allowance" not in text.lower()
          and any("topped up" in label.lower() for label in labels) and sent("openuncensored") == before + 1,
          [title, labels, sent("openuncensored") - before])
    seen = ids(sid); reply(sid, form, "wait"); until(lambda: paused().get(sid) == "waiting")

    # A new message tries once; still empty -> the card says it was refused again.
    before = sent("openuncensored")
    threading.Thread(target=ask, args=(sid, "again", 60), daemon=True).start()
    form2 = wait_card(sid, seen)
    title2 = (form2 or {}).get("fields", [{}])[0].get("title", "")
    desc2 = (form2 or {}).get("fields", [{}])[0].get("description", "")
    check("a new message tries once and says it is still out", form2 is not None and "still out of credits" in title2.lower()
          and "refused again" in desc2.lower() and sent("openuncensored") == before + 1,
          [title2, desc2, sent("openuncensored") - before])
    # Picking "I've topped up, try again" sends once more and asks again when still empty.
    if form2: seen.add(form2["id"])
    before = sent("openuncensored")
    reply(sid, form2, "retry")
    form3 = wait_card(sid, seen)
    title3 = (form3 or {}).get("fields", [{}])[0].get("title", "")
    check("the card retry sends once and reports another refusal", form3 is not None and "still out of credits" in title3.lower()
          and sent("openuncensored") == before + 1, [title3, sent("openuncensored") - before])
    if form3: seen.add(form3["id"])
    reply(sid, form3, "wait"); until(lambda: paused().get(sid) == "waiting")

    # Refill: a new message goes through and works; the old wait is gone.
    models.healthy.add("openuncensored"); before = sent("openuncensored")
    ask(sid, "after refill")
    check("after a refill a new message goes through", answers(sid)[-1:] == ["Answer from openuncensored"]
          and sent("openuncensored") == before + 1 and not any(f.get("sessionID") == sid for f in forms(sid)),
          [answers(sid), sent("openuncensored") - before])
    # Empty again: the owner is asked again (no leftover wait stops the chat silently).
    models.healthy.discard("openuncensored"); sid2 = begin("openuncensored")
    form4 = wait_card(sid2)
    title4 = (form4 or {}).get("fields", [{}])[0].get("title", "")
    check("when credit runs out again the owner is asked again", form4 is not None and "out of credits" in title4.lower(), title4)
    reply(sid2, form4, "wait"); until(lambda: paused().get(sid2) == "waiting")

    # Several conversations wait on one provider; a probe that works wakes all of them, but not another provider.
    models.healthy.discard("openuncensored")
    first = begin("openuncensored"); second_chat = begin("openuncensored"); other = begin("second")
    cards = [(first, wait_card(first)), (second_chat, wait_card(second_chat)), (other, wait_card(other))]
    for chat_sid, form in cards:
        reply(chat_sid, form, "wait")
    until(lambda: paused().get(first) == "waiting" and paused().get(second_chat) == "waiting" and paused().get(other) == "waiting")
    models.healthy.add("openuncensored")
    ask(first, "refilled")
    woke = until(lambda: answers(second_chat)[-1:] == ["Answer from openuncensored"], 12)
    check("a successful probe wakes every waiting conversation on that provider", answers(first)[-1:] == ["Answer from openuncensored"]
          and woke and paused().get(second_chat) != "waiting", [answers(first), answers(second_chat), paused()])
    check("another provider's hold stays until its own refill", paused().get(other) == "waiting" and not any(answers(other)), [paused(), answers(other)])
    models.healthy.add("second")
    ask(other, "second refilled")
    check("the other provider works again after its own refill", answers(other)[-1:] == ["Answer from second"] and paused().get(other) != "waiting", [answers(other), paused()])


def pauses(models, plan, project, chat, ask, call, rpc, messages, answers, switches, reasons, restart, config):
    def limit(reached, provider="openai", **more):
        plan.write_text(json.dumps({provider: {"name": "ChatGPT", "label": "weekly ChatGPT allowance", "reached": reached, "checkedAt": time.time() * 1000, "hasCredits": True, **more}}))
    sent = lambda name="openai": models.calls.get(name, 0)
    forms = lambda sid: (call("GET", f"/api/session/{sid}/form") or {}).get("data", [])
    paused = lambda: {p["sessionID"]: p["state"] for p in rpc("getPauses")["pauses"]}
    ran = lambda: (project / "ran.txt").read_text().count("x") if (project / "ran.txt").exists() else 0

    def until(test, seconds=8):
        end = time.time() + seconds
        while time.time() < end:
            if test(): return True
            time.sleep(0.1)
        return False

    def begin(text="hello", model="openai", agent=None):
        sid = chat(model, agent); threading.Thread(target=ask, args=(sid, text, 60), daemon=True).start(); return sid

    def answer(sid, value):
        if not until(lambda: forms(sid)): return check("a question is open", False, [value, messages(sid)])
        call("POST", f"/api/session/{sid}/form/{forms(sid)[0]['id']}/reply", {"answer": {"q0": value}})

    def renew(): limit(False); time.sleep(1.5)

    rpc("updateFallbacks", {"settings": {"fallback": "good/m"}})
    limit(None); sid = chat("openai"); ask(sid)
    check("unknown usage pauses nothing", answers(sid) == ["Answer from openai"], answers(sid))

    limit(True); before = sent(); first = begin(); held = until(lambda: forms(first)); time.sleep(1.5)
    form = forms(first)[0]["fields"][0] if held else {}
    check("at 100% the chat asks and sends nothing", held and sent() == before and paused() == {first: "asking"}, [held, sent() - before, paused()])
    check("it offers the fallback, waiting and credits", [o["value"] for o in form.get("options", [])] == ["switch", "wait", "credits"] and form["options"][0]["label"] == "Switch to good", form)
    answer(first, "switch"); until(lambda: any(answers(first)))
    check("switching answers the same message", answers(first)[-1:] == ["Answer from good"] and sent() == before and reasons(first) == ["limit"] and not paused(), [answers(first), sent() - before, reasons(first), paused()])
    ask(first)
    check("the next message stays on the fallback", answers(first)[-1:] == ["Answer from good"] and len(switches(first)) == 1, [answers(first), switches(first)])
    limit(False); ask(first)
    check("the chat returns after the reset", answers(first)[-1:] == ["Answer from openai"] and reasons(first) == ["limit", "recovered"], [answers(first), reasons(first)])

    before = sent(); sid = chat("openai", folder=project.parent / "paid"); limit(True); ask(sid)
    check("a project set to keep going isn't paused", answers(sid) == ["Answer from openai"] and sent() == before + 1 and not forms(sid), [answers(sid), sent() - before])
    renew(); limit(True); before = sent(); sid = begin(); answer(sid, "credits"); until(lambda: any(answers(sid))); ask(sid)
    check("credits are used only after that answer", answers(sid) == ["Answer from openai"] * 2 and sent() == before + 2 and not forms(sid), [answers(sid), sent() - before])

    renew(); limit(True); before = sent(); sid = begin(); answer(sid, "wait"); stopped = until(lambda: paused().get(sid) == "waiting"); time.sleep(3)
    check("waiting stops the chat and sends nothing", stopped and sent() == before and not forms(sid), [paused(), sent() - before, forms(sid)])
    restart(); time.sleep(2)
    check("a restart keeps it waiting", paused().get(sid) == "waiting" and sent() == before, paused())
    limit(False); until(lambda: answers(sid)[-1:] == ["Answer from openai"])
    check("it carries on by itself after the reset", answers(sid)[-1:] == ["Answer from openai"] and not paused(), [answers(sid), paused()])

    renew(); limit(True); before = sent(); sid = begin(); answer(sid, "wait"); until(lambda: paused().get(sid) == "waiting"); time.sleep(1)
    threading.Thread(target=ask, args=(sid, "again", 60), daemon=True).start()
    check("a new message while waiting asks again", until(lambda: forms(sid)) and sent() == before, forms(sid))
    call("POST", f"/api/session/{sid}/interrupt", {})
    check("Stop in the app closes the question", until(lambda: not forms(sid) and not paused()) and sent() == before, [forms(sid), paused()])

    sid = begin(); until(lambda: forms(sid)); before = sent(); restart()
    check("a restart asks again", until(lambda: forms(sid)) and sent() == before, [paused(), sent() - before])
    renew()
    check("the question closes when the plan is available", until(lambda: answers(sid)[-1:] == ["Answer from openai"], 30) and not forms(sid), [answers(sid), forms(sid)])

    limit(True); one = begin(); two = begin(); until(lambda: forms(one) and forms(two)); before = sent()
    config.write_text(config.read_text() + "\n"); saved = json.loads(config.read_text()); saved["agents"]["extra"] = {"description": "x"}; config.write_text(json.dumps(saved)); time.sleep(3)
    check("saving the settings file keeps one question open", len(forms(one)) == 1 and sent() == before, [forms(one), messages(one)])
    answer(one, "switch"); both = until(lambda: answers(one)[-1:] == answers(two)[-1:] == ["Answer from good"])
    check("one answer covers the project's other chats", both and not forms(two), [answers(one), answers(two), forms(two)])
    ask(one, "more"); call("POST", f"/api/session/{one}/model", {"model": {"providerID": "openai", "id": "m"}}); renew(); limit(True); before = sent()
    call("POST", f"/api/session/{one}/compact", {}); asked = until(lambda: forms(one))
    check("compacting asks as well", asked and sent() == before, [asked, sent() - before, messages(one)[-2:]])
    if asked: answer(one, "switch"); check("and compacts with the fallback", until(lambda: any(m["type"] == "compaction" and m.get("status") != "running" for m in messages(one))) and sent() == before, messages(one)[-3:])
    renew(); full = chat("openai"); ask(full, "FILL"); limit(True); before = sent()
    threading.Thread(target=ask, args=(full, "next", 60), daemon=True).start(); answer(full, "switch")
    done = until(lambda: answers(full)[-1:] == ["Answer from good"] and any(m["type"] == "compaction" and m.get("reason") == "manual" and m["status"] != "running" for m in messages(full)))
    check("a full chat compacts and answers on the fallback", done and sent() == before, messages(full)[2:])
    renew()

    # The plan runs out while a command runs. The command must not run again.
    before = ran(); threading.Timer(0.8, lambda: limit(True)).start(); sid = begin("RUN sleep"); answer(sid, "switch"); until(lambda: answers(sid)[-1:] == ["Answer from good"])
    check("work done before the limit isn't repeated", ran() == before + 1 and answers(sid)[-1:] == ["Answer from good"], [ran() - before, answers(sid)])

    renew(); rpc("updateFallbacks", {"settings": {"agents": {"explore": "other/m"}}})
    limit(True, "refused"); sid = begin("DELEGATE", "chat")
    asked = until(lambda: forms(sid)); answer(sid, "switch"); until(lambda: answers(sid)[-1:] == ["Answer from chat"])
    child = call("GET", f"/api/session?parentID={sid}")["data"][0]["id"]
    until(lambda: any(answers(child)))
    check("a subagent asks in the main chat", asked and answers(child)[-1:] == ["Answer from other"] and not switches(sid), [answers(child), switches(sid), messages(child)])

    limit(None); before = sent("quota"); sid = begin(model="quota"); asked = until(lambda: forms(sid))
    values = [o["value"] for o in forms(sid)[0]["fields"][0]["options"]] if asked else None
    check("a refusal for a used-up plan asks too, without credits", values == ["retry", "switch", "wait"] and sent("quota") == before + 1, [values, sent("quota") - before, messages(sid)])
    answer(sid, "switch"); until(lambda: answers(sid)[-1:] == ["Answer from good"])
    check("and can switch", answers(sid)[-1:] == ["Answer from good"], answers(sid))

    limit(True); before = sent(); sid = chat("openai", "proactive"); ask(sid)
    check("Proactive skips a run without a fallback of its own", not any(answers(sid)) and not forms(sid) and sent() == before, [answers(sid), sent() - before])
    rpc("updateFallbacks", {"settings": {"agents": {"proactive": "other/m"}}}); sid = chat("openai", "proactive"); ask(sid)
    check("and uses its own without asking", answers(sid)[-1:] == ["Answer from other"] and not forms(sid) and sent() == before, [answers(sid), messages(sid)])

    limit(None); sid = chat("google-ai-plan"); ask(sid)
    check("a model that Google's plan leaves out isn't a used-up plan", answers(sid)[-1:] == ["Answer from good"] and not forms(sid) and reasons(sid) == ["failed"], [answers(sid), reasons(sid), messages(sid)])
    ERRORS["google-ai-plan"] = google("1000")
    time.sleep(2.5); before = sent("google-ai-plan"); sid = begin(model="google-ai-plan"); asked = until(lambda: forms(sid))
    check("Google's used-up allowance asks", asked and sent("google-ai-plan") == before + 1, [sent("google-ai-plan") - before, answers(sid), messages(sid)])
    answer(sid, "switch"); until(lambda: answers(sid)[-1:] == ["Answer from good"])

    rpc("updateFallbacks", {"settings": {"planLimit": "fallback"}}); limit(True); before = sent(); sid = chat("openai"); ask(sid)
    check("'Use the fallback' switches without asking", answers(sid) == ["Answer from good"] and sent() == before, [answers(sid), sent() - before])
    rpc("updateFallbacks", {"settings": {"planLimit": "continue"}}); sid = chat("openai"); ask(sid)
    check("'Keep going' never pauses", answers(sid) == ["Answer from openai"], answers(sid))

    rpc("updateFallbacks", {"settings": {"planLimit": "ask"}}); limit(None); broken = project.parent / "break"

    broken.touch(); sid = chat("openai"); ask(sid)
    check("an error in the plugin doesn't hold up a message", answers(sid)[-1:] == ["Answer from openai"], messages(sid))
    sid = chat("later"); ask(sid, seconds=40)
    check("nor OpenCode's own retries", answers(sid)[-1:] == ["Answer from later"] and not switches(sid), messages(sid))
    limit(True); before = sent(); sid = begin(); time.sleep(1.5); broken.unlink(); asked = until(lambda: forms(sid), 15)
    check("but at 100% nothing is sent, and it asks once it works again", asked and sent() == before, [asked, sent() - before, messages(sid)])
    answer(sid, "switch"); until(lambda: answers(sid)[-1:] == ["Answer from good"])
    check("and that answer works", answers(sid)[-1:] == ["Answer from good"], messages(sid))


if __name__ == "__main__": main()
