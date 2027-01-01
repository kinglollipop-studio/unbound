#!/usr/bin/env python3
"""Checks on stock OpenCode 2.6.7 which alerts go out: answers, questions and finished work, unless they are on screen."""
import argparse, base64, http.server, io, json, os, queue, socket, socketserver, ssl, subprocess, sys, tarfile, tempfile, threading, time
import urllib.error, urllib.request, uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

from test_quiet_bundles import verified_bundles

HERE = Path(__file__).resolve().parent
QUIET_REPLIES = {row["id"]: row for row in json.loads(
    (HERE.parents[1] / "apple/Tests/StockOpenCode/quiet-replies.json").read_text())}
QUIET_REVIEW_CASES = ("inline-code-note", "fenced-code-note", "block-quote-note", "unclosed-failure")
QUIET_REVIEW_PROMPTS = {f"QUIET_REVIEW_{key}": "".join(QUIET_REPLIES[key]["parts"]) for key in QUIET_REVIEW_CASES}
CONTEXT = b"OpenCode mobile notifications v2"
# Seconds. Short, so that every wait below is a few times longer than the plugin's.
ANSWER, RECHECK, HOLD, SETTLE = 0.6, 1.0, 6.0, 3.0
CANONICAL = "<quiet>No update.</quiet>"
SUBSTANTIVE = "<quiet>Moved on.</quiet>"
CHECK_REPLY = "The turn finished without a written answer."
SUFFIX_PROSE = "I checked the samples."
WRAPPED_NEWS = "Looked at the logs.\n<quiet>The backup failed; renew the key.</quiet>"
MIXED_WRAPPED_NEWS = f"{WRAPPED_NEWS}\n{CANONICAL}"
PREVIEW_END = "The audit found three remaining issues."
PREVIEW_PROSE = f'{"Initial detail. " * 32}{PREVIEW_END}'
INLINE_EXAMPLE = '<quick_action label="Example">Example</quick_action>'
PREVIEW_WARNING = "Do not deploy; the backup is corrupt."
GLANCE_RESULT = "Backups passed. We verified a restore."
GLANCE_ACTION = "Needs you: approve the retention change."


def button(size):
    return f'<quick_action label="Read notes" kind="task">{"Extra request text. " * size}</quick_action>'

SUFFIX_REPLY = "\u2028".join((SUFFIX_PROSE, button(32), CANONICAL))

PREVIEW_CASES = {
    "PREVIEW_SHORTEST": f"{PREVIEW_END}\n{button(12)}",
    "PREVIEW_LONGEST": f"{PREVIEW_END}\n{button(1)}\n{button(32)}",
    "PREVIEW_EMPTY": f"{button(1)}\n{button(32)}",
    "PREVIEW_UNICODE": f"{PREVIEW_END}\u2028{button(32)}",
    "PREVIEW_INLINE": f"First result. {button(32)} {PREVIEW_END}",
    "PREVIEW_BULLET": f"- {button(32)} {PREVIEW_END}",
    "PREVIEW_NO_CLOSING": f"<quiet>{PREVIEW_END}",
    "PREVIEW_WRAPPED_CODE": "<quiet>Deploy failed:\n```\nexit 1\n```\nRenew the key.</quiet>",
    "PREVIEW_CLOSING_LITERAL": "Close it with </quiet>",
    "PREVIEW_LONG_LITERAL": ("Initial status. " * 60 + f"\n{PREVIEW_WARNING}\n```xml\n</quick_action>\n```\n"
                             + "Output detail. " * 28),
    "PREVIEW_LIST_LITERAL": f"- ```xml\n   {INLINE_EXAMPLE}\n   ```\n\n{PREVIEW_END}\n{button(32)}",
    "PREVIEW_SYMBOL": f"✅\n{button(32)}",
    "PREVIEW_RULE": f"---\n{button(32)}",
    "PREVIEW_LAZY_QUOTE": f"> This is a literal example.\n<quiet>Shown as written.</quiet>\n\n{PREVIEW_END}\n{button(32)}",
    "PREVIEW_LITERAL": f'Examples:\n<quiet>Literal example.</quiet>\n\n> {button(1)}\n\n{PREVIEW_END}\n{button(32)}',
    "PREVIEW_SUPPLEMENTAL": f"{PREVIEW_PROSE}\n{button(12)}\n{button(32)}",
    "PREVIEW_PAIRED_LITERAL": f'> <quick_action label="Quoted example">{"Quoted prose. " * 25}</quick_action>\n\n~~~xml\n'
                              f"{INLINE_EXAMPLE}\n~~~\n{PREVIEW_END}\n{button(32)}",
    "GLANCE_LONG": f"> Can you check the backups?\n\n**Backups passed.** We verified a restore.\n\n"
                   f"| Day | Status |\n| --- | --- |\n| Today | good |\n\n{'Further details. ' * 40}{button(32)}",
    "GLANCE_NEEDS_OWNER": f"{GLANCE_RESULT}\n\nNeeds you:\n- approve the retention change.\n\n{'Further details. ' * 40}",
}


class Model(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        last = body["messages"][-1]
        if "WAIT-FOR-WORKER" in json.dumps(last): time.sleep(SETTLE + 3)
        text = json.dumps(last) if last["role"] == "user" and body.get("tools") else ""
        if "INVALID-CREDENTIALS" in text or "INVALID-REQUEST" in text:
            status = 401 if "INVALID-CREDENTIALS" in text else 400
            error = {"error": {"message": "Synthetic provider failure", "type": "fixture"}}
            self.send_response(status); self.send_header("Content-Type", "application/json"); self.end_headers()
            self.wfile.write(json.dumps(error).encode())
            return
        if "SLOW" in text:
            time.sleep(160)
            return
        call = ("shell", {"command": "echo hi", "description": "Say hi"}) if "PERMISSION" in text \
            else ("question", {"questions": [{"header": "Deploy", "question": "Deploy now?", "options": [{"label": "Yes", "description": "ship"}, {"label": "No", "description": "wait"}]}]}) if "QUESTION" in text else None
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        last_json = json.dumps(last)
        reply = next((value for marker, value in (("ASK", "ANSWER"), ("WRAPPED_RESULT", SUBSTANTIVE), ("SUFFIX_RESULT", SUFFIX_REPLY),
                     ("MIXED_WRAPPED_NEWS", MIXED_WRAPPED_NEWS), ("WRAPPED_NEWS", WRAPPED_NEWS),
                     ("CANONICAL_NO_UPDATE", CANONICAL)) if marker in last_json), "Done.")
        reply = next((value for marker, value in PREVIEW_CASES.items() if marker in last_json), reply)
        reply = next((value for marker, value in QUIET_REVIEW_PROMPTS.items() if marker in last_json), reply)
        # With Role installed it can offer the model a second chance during this
        # turn. Keep the intentional no-answer fixture quiet on that step too.
        if "<unheard>" in last_json and any("CANONICAL_NO_UPDATE" in json.dumps(message) for message in body["messages"]):
            reply = CANONICAL
        delta = {"role": "assistant", "tool_calls": [{"index": 0, "id": "c" + uuid.uuid4().hex[:8], "type": "function", "function": {"name": call[0], "arguments": json.dumps(call[1])}}]} if call else {"role": "assistant", "content": reply}
        for piece, finish in ((delta, None), ({}, "tool_calls" if call else "stop")):
            self.wfile.write(f"data: {json.dumps({'id': 'x', 'object': 'chat.completion.chunk', 'created': 1, 'model': 'm', 'choices': [{'index': 0, 'delta': piece, 'finish_reason': finish}]})}\n\n".encode())
        self.wfile.write(b"data: [DONE]\n\n")


class Threaded(socketserver.ThreadingTCPServer):
    daemon_threads = True


def serve(handler):
    server = Threaded(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (f": {detail}" if detail != "" and not ok else ""), flush=True)
    check.failed += not ok
check.failed = 0


def checked_onscreen_archive(path, source=HERE):
    manifest = (source / "package.json").read_bytes()
    package = json.loads(manifest)
    data = path.read_bytes()
    expected = {"package/" + name for name in ("package.json", *package["files"])}
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
        for member in archive:
            assert member.isfile() and member.name in expected, member.name
            expected.remove(member.name)
            # The integration checkout and the rehearsal archive can differ in documentation only.
            if member.name != "package/README.md":
                assert archive.extractfile(member).read() == (source / member.name.removeprefix("package/")).read_bytes(), member.name
    assert not expected, expected
    return package["version"], data


def runtime_matches(rows, expected):
    for plugin_id, (target, version) in expected.items():
        matches = [row for row in rows if row["id"] == plugin_id]
        if len(matches) != 1 or matches[0].get("state", {}).get("status") != "active":
            return False
        if target is None:
            continue
        source = matches[0].get("source", {})
        if target.endswith(".tgz"):
            if source.get("type") != "package" or source.get("target") != target or source.get("version") != version:
                return False
        else:
            directory = target.removeprefix("file://")
            if (source.get("target") not in (target, "file:" + directory)
                    and source.get("path") not in (directory, str(Path(directory) / "index.mjs"))):
                return False
    return True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--opencode", required=True)
    parser.add_argument("--quiet-hours", action="store_true", help="Exercise Proactive quiet-hours delivery through the same loopback relay")
    parser.add_argument("--bundled", action="store_true", help="Run the exact verified Apple bundle archives")
    parser.add_argument("--onscreen-archive", type=Path, help="Test a candidate Onscreen archive with the bundled Proactive")
    parser.add_argument("--preview-role", type=Path,
                        help="Check reply previews with Role unpacked from the exact release archive")
    parser.add_argument("--quiet-lines", action="store_true", help="Opt this disposable OnScreen fixture into quiet tag interpretation")
    parser.add_argument("--priority", action="store_true", help="Check native alert payloads and attention-only routing")
    parser.add_argument("--alert-stack", action="store_true",
                        help="Prepend Role, Fallback and Limits in the installed alert-hook order with no owner configuration")
    parser.add_argument("--quiet-recovery",
                        choices=("idle", "restart", "restore-race", "revoke", "delete-race", "wake-race", "rename-pause", "schedule-names",
                                 "no-home", "automations-off"),
                        help="Exercise quiet-hours recovery or a missing native prerequisite")
    parser.add_argument("--service", action="store_true", help="Use stock managed serve mode for the isolated server")
    args = parser.parse_args()
    if args.preview_role and not (args.alert_stack and args.onscreen_archive):
        parser.error("--preview-role requires --alert-stack and --onscreen-archive")
    if args.onscreen_archive and not args.bundled:
        parser.error("--onscreen-archive requires --bundled")
    race_modes = ("delete-race", "wake-race", "rename-pause")
    if args.quiet_recovery in race_modes and not args.bundled:
        parser.error("the native schedule race fixtures require --bundled")
    if args.quiet_recovery:
        args.quiet_hours = True
    bundles = verified_bundles() if args.bundled else {}
    onscreen_version = bundles["onscreen"][0] if args.bundled else json.loads((HERE / "package.json").read_text())["version"]
    candidate = None
    if args.onscreen_archive:
        args.onscreen_archive = args.onscreen_archive.resolve(strict=True)
        onscreen_version, candidate = checked_onscreen_archive(args.onscreen_archive)
    try:
        news_filter, on_screen_options = fixture_options(onscreen_version, args.quiet_hours, args.quiet_lines)
    except ValueError as error:
        parser.error(str(error))
    print(f"OnScreen {onscreen_version} fixture: quietLines={args.quiet_lines}, newsOnly={news_filter}", flush=True)
    boxes = []

    class Relay(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_): pass

        def do_POST(self):
            boxes.append((time.time(), self.path, json.loads(self.rfile.read(int(self.headers["Content-Length"])))))
            self.send_response(204); self.end_headers()

    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw:
        root = Path(raw).resolve(); project, home, probe = root / "files", root / "home", root / "probe"
        for path in (project, home / ".config/opencode", root / "tmp", probe): path.mkdir(parents=True)
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", root / "key", "-out", root / "cert", "-days", "2",
                        "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost"], check=True, capture_output=True)
        relay = Threaded(("127.0.0.1", 0), Relay)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); tls.load_cert_chain(root / "cert", root / "key")
        relay.socket = tls.wrap_socket(relay.socket, server_side=True)
        threading.Thread(target=relay.serve_forever, daemon=True).start()
        # Stands in for the plugins that send alerts of their own.
        (probe / "package.json").write_text(json.dumps({"name": "probe", "version": "1.0.0", "type": "module", "exports": {".": "./index.mjs", "./server": "./index.mjs"}}))
        (probe / "index.mjs").write_text('''
const o = { type: "object" }
export default { id: "test.probe", async setup(ctx) {
  const held = []
  if (ctx.options?.observe) await ctx.experimental.push.hook("send", (event) => {
    if (event.skip) held.push({ sessionID: event.sessionID, type: event.type, id: event.id, time: event.time,
      idleMessageID: event.data?.idleMessageID ?? null })
  })
  await ctx.rpc.register({ id: "test.probe", methods: { send: { input: o, output: o }, held: { input: o, output: o },
    deleteRace: { input: o, output: o }, wakeRace: { input: o, output: o } }, events: {} }, {
    send: async ({ id, sessionID }) => {
      await ctx.experimental.push.send({ id, sessionID, title: "T", body: "B", attention: true })
      return {}
    },
    held: async () => ({ items: held }),
    deleteRace: async () => ({ error: globalThis[Symbol.for("fixture.quiet.delete-race")] ?? null }),
    wakeRace: async ({ release }) => {
      const race = globalThis[Symbol.for("fixture.quiet.wake-race")]
      if (release) race?.release?.()
      return { blocked: race?.blocked === true }
    },
  })
} }
''')
        if args.bundled:
            packages = {}
            for name, (_, relative, data) in bundles.items():
                archive = home / ".config/opencode" / relative
                archive.parent.mkdir(parents=True)
                archive.write_bytes(data)
                packages[name] = "file:" + str(archive)
                if name == "proactive" and args.quiet_recovery in race_modes:
                    # Import the exact verified bytes. The private fixture
                    # interposes only at the native delete or tool boundary.
                    unpack = root / "verified"
                    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as package:
                        for member in package.getmembers():
                            part = Path(member.name)
                            assert member.isfile() and part.parts[0] == "package" and ".." not in part.parts, member.name
                            file = unpack / part
                            file.parent.mkdir(parents=True, exist_ok=True)
                            file.write_bytes(package.extractfile(member).read())
                    wrapper = root / "delete-race"
                    wrapper.mkdir()
                    (wrapper / "package.json").write_text(json.dumps({
                        "name": "fixture-quiet-delete-race", "version": "1.0.0", "type": "module",
                        "exports": {".": "./index.mjs", "./server": "./index.mjs"},
                    }))
                    entry = (unpack / "package/index.mjs").as_uri()
                    (wrapper / "index.mjs").write_text(f'''
import proactive from {json.dumps(entry)}
const delay = {json.dumps(args.quiet_recovery == "wake-race")}
const failFirstDelete = {json.dumps(args.quiet_recovery != "delete-race")}
const race = (globalThis[Symbol.for("fixture.quiet.wake-race")] ??= {{ blocked: false }})
export default {{ ...proactive, setup(ctx) {{
  const native = ctx.experimental.automation
  let armed = true
  const automation = {{ ...native, async delete(input) {{
    if (!armed) return native.delete(input)
    armed = false
    if (failFirstDelete) throw new Error("fixture refused the first quiet wake cleanup")
    await native.delete(input)
    try {{ return await native.delete(input) }}
    catch (error) {{
      globalThis[Symbol.for("fixture.quiet.delete-race")] = String(error?.message ?? error)
      throw error
    }}
  }} }}
  const tool = !delay ? ctx.tool : {{ ...ctx.tool, transform(configure) {{
    return ctx.tool.transform((editor) => configure({{ ...editor, add(definition) {{
      if (definition.name !== "unbound_proactive_due") return editor.add(definition)
      editor.add({{ ...definition, async execute(input, context) {{
        const result = await definition.execute(input, context)
        if (input.kind === "quiet" && result.output?.done && !race.blocked) {{
          race.blocked = true
          await new Promise((resolve) => {{ race.release = resolve }})
        }}
        return result
      }} }})
    }} }}))
  }} }}
  return proactive.setup({{ ...ctx, tool, experimental: {{ ...ctx.experimental, automation }} }})
}} }}
''')
                    packages[name] = f"file://{wrapper}"
        else:
            packages = {"onscreen": f"file://{HERE}", "proactive": f"file://{HERE.parent / 'opencode-proactive-plugin'}"}
        if args.onscreen_archive:
            archive = root / args.onscreen_archive.name
            archive.write_bytes(candidate)
            packages["onscreen"] = "file:" + str(archive)
        plugins = [{"package": packages["onscreen"], "options": on_screen_options}]
        expected_runtime = {"unbound.onscreen": (packages["onscreen"], onscreen_version), "test.probe": (None, None)}
        if args.alert_stack:
            ordered = [
                ("unbound-role-selector", "unbound-role-selector", {"finish": False, "quietLines": args.quiet_lines}),
                ("unbound.fallback", "opencode-fallback-plugin", {}),
                ("unbound.limits", "opencode-limits-plugin", {}),
            ]
            for plugin_id, folder, options in reversed(ordered):
                if args.preview_role and plugin_id == "unbound-role-selector":
                    target = args.preview_role.resolve(strict=True).as_uri()
                    options.update({"alerts": {"settleSeconds": 0.25}})
                else:
                    target = (HERE.parent / folder).as_uri()
                expected_runtime[plugin_id] = (target, None)
                plugins.insert(0, {"package": target, "options": options})
        if args.quiet_hours:
            plugins.append({"package": packages["proactive"], "options": {"watchTickMs": 500}})
            expected_runtime["unbound.proactive"] = (packages["proactive"], bundles["proactive"][0] if args.bundled else None)
        plugins.append({"package": f"file://{probe}", "options": {"observe": bool(args.quiet_recovery) or news_filter}})
        config = home / ".config/opencode/opencode.json"
        config.write_text(json.dumps({
            "plugins": plugins,
            **({"experimental": {"location_idle_timeout": "8 seconds"}} if args.quiet_recovery == "idle" else {}),
            **({"automations": False} if args.quiet_recovery == "automations-off" else {}),
            "model": "fake/m", "permissions": [{"action": "shell", "resource": "*", "effect": "ask"}],
            "providers": {"fake": {"name": "fake", "package": "aisdk:@ai-sdk/openai-compatible", "settings": {"baseURL": f"http://127.0.0.1:{serve(Model).server_address[1]}/v1", "apiKey": "fixture"},
                                   "models": {"m": {"name": "m", "capabilities": {"tools": True}, "limit": {"context": 200000, "output": 1000}}}}}}))
        with socket.socket() as s: s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]
        if args.service:
            (home / ".config/opencode/service.json").write_text(json.dumps({
                "password": "fixture-only", "port": port, "hostname": "127.0.0.1",
            }))
        def start():
            with (root / "out").open("a") as log:
                command = ["--service"] if args.service else ["--hostname", "127.0.0.1", "--port", str(port)]
                return subprocess.Popen([args.opencode, "serve", *command], cwd=root / "tmp" if args.quiet_recovery else project,
                    env={"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(root / "tmp"), "OPENCODE_PASSWORD": "fixture-only",
                         "NODE_EXTRA_CA_CERTS": str(root / "cert"), "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"},
                    stdout=log, stderr=subprocess.STDOUT)
        process = start()
        def restart(automations=None):
            nonlocal process
            process.terminate(); process.wait(10)
            if automations is not None:
                settings = json.loads(config.read_text())
                settings["automations"] = automations
                config.write_text(json.dumps(settings))
            process = start()
        version = tuple(map(int, onscreen_version.split(".")))
        try: scenario(port, project, relay.server_address[1], boxes, args.quiet_hours, restart, args.quiet_recovery,
                      news_filter, args.quiet_lines, expected_runtime, args.priority,
                      preview_release=bool(args.preview_role), controls=version >= (0, 2, 19),
                      glance=version >= (0, 2, 28), agent_only=version >= (0, 2, 30))
        finally:
            process.terminate(); process.wait(10)
            if check.failed or sys.exc_info()[0]: print((root / "out").read_text()[-3000:])
    print(f"{check.failed} failed"); sys.exit(bool(check.failed))


def fixture_options(version, quiet_hours, quiet_lines=False):
    version = tuple(map(int, version.split("-", 1)[0].split(".")))
    news_filter = version >= (0, 2, 0)
    options = {"answerMs": ANSWER * 1000, "recheckMs": RECHECK * 1000, "holdMs": HOLD * 1000}
    if version >= (0, 2, 7):
        options["quietLines"] = quiet_lines
    elif quiet_lines:
        raise ValueError("--quiet-lines requires an OnScreen runtime that supports the option (0.2.7 or later)")
    if news_filter:
        options["settleMs"] = 500 if quiet_hours else SETTLE * 1000
        if quiet_hours:
            options["longestMs"] = 3000
    return news_filter, options


def scenario(port, project, relay, boxes, quiet_hours, restart, recovery, news_filter, quiet_lines, expected_runtime, priority=False,
             *, preview_release=False, controls=False, glance=False, agent_only=False):
    headers = {"Authorization": "Basic " + base64.b64encode(b"opencode:fixture-only").decode(), "Content-Type": "application/json"}

    def call(method, path, body=None):
        request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(), headers=headers)
        try: text = urllib.request.urlopen(request, timeout=30).read(); return json.loads(text) if text else None
        except urllib.error.HTTPError as error: return {"error": error.read().decode()[:300]}
        except OSError as error: return {"error": str(error)}
    rpc = lambda plugin, method, body: call("POST", f"/api/rpc/{plugin}/{method}?location[directory]={project}", {"input": body})

    rows = []
    for _ in range(150):
        rows = (call("GET", f"/api/plugin?location[directory]={project}") or {}).get("data", [])
        if runtime_matches(rows, expected_runtime): break
        time.sleep(0.2)
    ready = runtime_matches(rows, expected_runtime)
    check("the requested fixture sources and bundled versions are active", ready, rows)
    if not ready:
        return

    # Two phones, because an open conversation must stay quiet on both.
    keys, devices = {}, {}
    for name in ("iPhone", "iPad"):
        key, device = ec.generate_private_key(ec.SECP256R1()), str(uuid.uuid4())
        public = key.public_key().public_bytes(serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)
        reply = call("PUT", f"/api/experimental/push/device/{device}", {"callbackURL": f"https://localhost:{relay}/{name}", "expiresAt": int(time.time() * 1000) + 10**9,
                     "publicKey": base64.b64encode(public).decode(), "platform": "ios", "name": name})
        shared = key.exchange(ec.ECDH(), ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), base64.b64decode(reply["data"]["publicKey"])))
        keys["/" + name] = (device.encode(), HKDF(hashes.SHA256(), 32, device.encode(), CONTEXT).derive(shared))
        devices[name] = device

    def alerts(sid, *, full=False):
        found = []
        for at, path, item in list(boxes):
            if item.get("silent"): continue
            device, key = keys[path]; data = base64.b64decode(item["box"])
            message = json.loads(AESGCM(key).decrypt(data[:12], data[12:], CONTEXT + b":" + device))
            if message["sessionID"] == sid: found.append((path, message, at) if full else (path, message["type"], at))
        return found

    def said(sid):
        texts = []
        for _, path, item in list(boxes):
            if item.get("silent") or path != "/iPhone": continue
            device, key = keys[path]; data = base64.b64decode(item["box"])
            message = json.loads(AESGCM(key).decrypt(data[:12], data[12:], CONTEXT + b":" + device))
            if message["sessionID"] == sid: texts.append(message["data"].get("text"))
        return texts

    # The app: it reads the event stream and answers for whatever is on its screen.
    screen, asked = {"open": None, "mute": False}, queue.Queue()

    def app():
        stream = urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/api/event", headers=headers))
        for line in stream:
            if not line.startswith(b"data:"): continue
            event = json.loads(line[5:])
            if event["type"] != "rpc.unbound.onscreen.asking": continue
            asked.put(event)
            if not screen["mute"] and screen["open"] in (event["data"]["sessionID"], event["data"]["openID"]) and event["data"]["type"] != "plugin":
                rpc("unbound.onscreen", "seen", {"ask": event["data"]["ask"]})
    if not recovery:
        threading.Thread(target=app, daemon=True).start(); time.sleep(1)

    def until(test, seconds=10):
        end = time.time() + seconds
        while time.time() < end:
            if test(): return True
            time.sleep(0.05)
        return False
    chat = lambda: call("POST", "/api/session", {"title": "Test", "location": {"directory": str(project)}})["data"]["id"]
    prompt = lambda sid, text="hello": call("POST", f"/api/session/{sid}/prompt", {"text": text})
    idle = lambda sid: until(lambda: any(m["type"] == "idle" for m in call("GET", f"/api/session/{sid}/message").get("data", [])))
    both = lambda sid, kind: {path for path, type, _ in alerts(sid) if type == kind} == {"/iPhone", "/iPad"}
    permissions = lambda sid: call("GET", f"/api/session/{sid}/permission").get("data", [])

    if preview_release:
        def delivered(sid, kind, expected, *, body=False):
            until(lambda: both(sid, kind))
            rows = alerts(sid, full=True)
            field = (lambda row: row["data"].get("text")) if kind == "turn" and not body else (lambda row: row["body"])
            matches = expected if callable(expected) else (lambda text: text == expected)
            return len(rows) == 2 and all(row["type"] == kind and matches(field(row)) for _, row, _ in rows), rows

        for marker, expected in [
            ("PREVIEW_SHORTEST", PREVIEW_END),
            ("PREVIEW_LONGEST", PREVIEW_END),
            ("PREVIEW_EMPTY", CHECK_REPLY),
            ("PREVIEW_UNICODE", PREVIEW_END),
            ("PREVIEW_INLINE", f"First result. {PREVIEW_END}"),
            ("PREVIEW_BULLET", f"- {PREVIEW_END}"),
            ("PREVIEW_NO_CLOSING", PREVIEW_END),
            ("PREVIEW_WRAPPED_CODE", "Deploy failed: Renew the key." if glance else "Deploy failed:\nexit 1\nRenew the key." if quiet_lines
             else "Deploy failed:\n```\nexit 1\n```\nRenew the key."),
            ("PREVIEW_CLOSING_LITERAL", PREVIEW_CASES["PREVIEW_CLOSING_LITERAL"]),
            ("PREVIEW_LONG_LITERAL", lambda text: PREVIEW_WARNING in text and "</quick_action>" in text and len(text) < 500),
            ("PREVIEW_LIST_LITERAL", PREVIEW_CASES["PREVIEW_LIST_LITERAL"].rsplit("\n", 1)[0]),
            ("PREVIEW_SYMBOL", "✅"),
            ("PREVIEW_RULE", CHECK_REPLY),
            ("PREVIEW_LAZY_QUOTE", PREVIEW_CASES["PREVIEW_LAZY_QUOTE"].rsplit("\n", 1)[0]),
            ("PREVIEW_LITERAL", PREVIEW_CASES["PREVIEW_LITERAL"].rsplit("\n", 1)[0]),
            ("WRAPPED_RESULT", "Moved on."),
            ("ASK", "ANSWER"),
        ]:
            sid = chat()
            if marker in ("WRAPPED_RESULT", "PREVIEW_WRAPPED_CODE"):
                # The owner-facing retry would replace a wholly wrapped answer before stock pushes it.
                call("POST", f"/api/session/{sid}/synthetic", {"id": "msg_" + uuid.uuid4().hex,
                     "resume": True, "text": marker, "metadata": {"source": "subagent"}})
            else:
                prompt(sid, marker)
            ok, rows = delivered(sid, "turn", expected, body=glance and marker == "PREVIEW_WRAPPED_CODE")
            if marker == "PREVIEW_SYMBOL":
                ok = ok and all(row["body"] == expected for _, row, _ in rows)
            check(f"{marker}: native preview reaches both fixture devices", ok, rows)

        def paired_literals(text):
            return (text.startswith("> …") and "Quoted prose. </quick_action>" in text
                    and f"`{INLINE_EXAMPLE}`" in text and "Extra request text." not in text
                    and text.endswith(PREVIEW_END) and len(text) <= 200)

        if glance:
            for marker, expected in [("GLANCE_LONG", GLANCE_RESULT),
                                     ("GLANCE_NEEDS_OWNER", GLANCE_ACTION)]:
                sid = chat()
                prompt(sid, marker)
                ok, rows = delivered(sid, "turn", expected, body=True)
                check(f"{marker}: the actual native body is short, plain and first", ok and
                      all(row["title"] == "Test" and len(row["body"]) <= 150 for _, row, _ in rows), rows)

        supplemental = ([("PREVIEW_SUPPLEMENTAL", f"Initial detail. {PREVIEW_END}"), ("PREVIEW_PAIRED_LITERAL", PREVIEW_END),
                         ("GLANCE_NEEDS_OWNER", GLANCE_ACTION)] if glance else
                        [("PREVIEW_SUPPLEMENTAL", "…" + PREVIEW_PROSE[-199:].lstrip()),
                         ("PREVIEW_PAIRED_LITERAL", paired_literals)])
        for marker, expected in [*supplemental, ("PREVIEW_SYMBOL", "✅"), ("PREVIEW_RULE", CHECK_REPLY)]:
            sid = chat()
            worker = call("POST", "/api/session", {"title": "Preview fixture worker", "parentID": sid,
                          "location": {"directory": str(project)}})["data"]["id"]
            prompt(worker, "WAIT-FOR-WORKER")
            def worker_busy():
                status = call("GET", f"/api/session/{worker}")["data"]["time"]
                return status.get("busy", 0) > status.get("idle", 0)
            check(f"{marker}: fixture child is busy before the owner receives a reply", until(worker_busy))
            prompt(sid, marker)
            ok, rows = delivered(sid, "plugin", expected)
            check(f"{marker}: Role and On-Screen preserve the expected preview on both devices", ok and worker_busy(), rows)

        if quiet_lines:
            sid = chat()
            prompt(sid, "ASK")
            check("quiet fixture has the prior native owner answer", until(lambda: both(sid, "turn")))
            call("POST", f"/api/session/{sid}/synthetic", {"id": "msg_" + uuid.uuid4().hex,
                 "resume": True, "text": "CANONICAL_NO_UPDATE", "metadata": {"source": "subagent"}})
            def quiet_suppressed():
                items = (rpc("test.probe", "held", {}) or {}).get("output", {}).get("items", [])
                return any(item["sessionID"] == sid and item["type"] == "turn" for item in items)
            check("the canonical background closing is still silent",
                  until(quiet_suppressed) and len(alerts(sid)) == 2, alerts(sid))
        return

    if priority:
        changed = call("PATCH", f"/api/experimental/push/device/{devices['iPad']}", {"settings": {"default": "attention"}})
        check("OpenCode applied the iPad attention-only setting", changed and "error" not in changed, changed)
        for label, word, kind, outcome, error, attention in (
            ("question card", "QUESTION", "form", None, None, True),
            ("permission request", "PERMISSION", "permission", None, None, True),
            ("ordinary reply", "ASK", "turn", "succeeded", None, False),
            ("owner must restore provider access", "INVALID-CREDENTIALS", "turn", "failed", "provider.auth", True),
            ("ordinary failure", "INVALID-REQUEST", "turn", "failed", "provider.invalid-request", False),
        ):
            sid = chat()
            prompt(sid, word)
            until(lambda: alerts(sid), 9)
            if attention:
                until(lambda: both(sid, kind), 2)
            rows = alerts(sid, full=True)
            expected = {"/iPhone", "/iPad"} if attention else {"/iPhone"}
            check(label, len(rows) == len(expected) and {path for path, _, _ in rows} == expected
                  and all(m["type"] == kind and m.get("attention", False) == attention
                          and m["data"].get("outcome") == outcome and m["data"].get("error", {}).get("type") == error
                          for _, m, _ in rows), rows)
            if glance and kind in ("form", "permission"):
                def request_body(message):
                    if kind == "form":
                        return message["body"] == "Deploy now?"
                    data = message["data"]
                    if reason := data.get("message"):
                        return message["body"] == "Approve: " + reason
                    # Stock shell permissions can name only the action and resource.
                    # Preserve the resource the Apple extension uses to show what for.
                    return message["body"] == "Needs permission: " + data["action"] and bool(data.get("resources"))

                check(f"{kind} keeps its native request and shows the request itself",
                      bool(rows) and all(request_body(m) and m["title"] == "Test"
                                         and m["data"].get("replySessionID") == sid for _, m, _ in rows), rows)
            if error == "provider.auth":
                check("older clients get generic copy for a newly eligible failure",
                      bool(rows) and all(m["title"] == "Unbound needs you" and m["body"] == "Open Unbound to continue."
                                         for _, m, _ in rows), rows)
            print("Fixture payload:", json.dumps([m for path, m, _ in rows if path == "/iPhone"], sort_keys=True))
        muted = chat()
        call("PUT", f"/api/experimental/push/session/{muted}", {"level": "none"})
        prompt(muted, "QUESTION")
        check("the muted chat does have a pending question",
              until(lambda: call("GET", f"/api/session/{muted}/form").get("data")))
        time.sleep(ANSWER * 3)
        check("even a real question respects a muted chat", not alerts(muted), alerts(muted))
        check("the relay received only sealed boxes or sealed silent clears",
              all(set(item) == ({"box", "silent"} if item.get("silent") else {"box"}) for _, _, item in boxes))
        return

    if recovery:
        now = datetime.now(timezone.utc)
        minimum = 80 if recovery == "idle" else 30
        end = (now + timedelta(seconds=minimum)).replace(second=0, microsecond=0)
        if (end - now).total_seconds() < minimum:
            end += timedelta(minutes=1)
        home = None
        if recovery != "no-home":
            home = call("POST", "/api/session", {"title": "Everything", "location": {"directory": str(project)},
                "metadata": {"unbound.sidebar": {"primary": True}}})["data"]["id"]
        if recovery == "schedule-names":
            api = "/api/experimental/automation"
            listed = lambda: call("GET", f"{api}?sessionID={home}")["data"]
            update = lambda settings: rpc("unbound.proactive", "updateBackground", {"settings": settings})["output"]
            later = (now + timedelta(hours=3)).isoformat()
            configured = update({"enabled": True, "model": "fake/m", "briefOn": True, "checksOn": False, "textsOn": False, "quietOn": False,
                                 "timeZone": "UTC", "briefTime": (now + timedelta(hours=3)).strftime("%H:%M")})
            check("the fixture has a native Brief", configured.get("ok") and len(listed()) == 1, [configured, listed()])
            brief = listed()[0]
            other = call("POST", api, {"sessionID": home, "name": "Quiet hours catch-up", "trigger": {"type": "at", "at": later},
                "action": {"type": "code", "code": 'return { note: "unbound_proactive_due" }'}})["data"]
            call("PATCH", f"{api}/{brief['id']}", {"name": other["name"]})
            renamed = update({"quietAllowQuestions": True})
            check("saving other settings leaves the renamed Brief and same-name foreign action intact",
                  renamed.get("ok") and {item["id"] for item in listed()} == {brief["id"], other["id"]}
                  and all(item["name"] == other["name"] for item in listed()), listed())
            off = update({"briefOn": False})
            check("turning Brief off removes the renamed native schedule only",
                  off.get("ok") and [(item["id"], item["action"]) for item in listed()] == [(other["id"], other["action"])], listed())
            # Replay the exact action from that schedule as if a native run
            # had already acquired it when the owner turned Brief off.
            stale = call("POST", api, {"sessionID": home, "name": "Stale Brief fixture", "trigger": {"type": "at", "at": later},
                "action": brief["action"]})["data"]
            ran = call("POST", f"{api}/{stale['id']}/run")
            execution = (ran or {}).get("data", {})
            check("a stale scheduled Brief returns disabled without enqueuing a model prompt",
                  execution.get("lastOutcome") != "failed" and execution.get("state", {}).get("skipped") == "disabled"
                  and "Prompted" not in (execution.get("lastOutput") or ""), ran)
            return
        updated = rpc("unbound.proactive", "updateBackground", {"settings": {"quietOn": True,
            "timeZone": "UTC", "quietStart": (now - timedelta(hours=1)).strftime("%H:%M"), "quietEnd": end.strftime("%H:%M")}})
        if recovery in ("no-home", "automations-off"):
            reason = "everything_conversation_unavailable" if recovery == "no-home" else "quiet_alerts_wake_unavailable"
            result = (updated or {}).get("output", {})
            check("the missing prerequisite refuses opt-in explicitly", result.get("ok") is False and result.get("error") == reason, updated)
            state = rpc("unbound.proactive", "getBackground", {})["output"]
            check("quiet alerts are not enabled on readback", state["revision"] == 0 and
                  state["quietAlertsNow"] is False and state["quietAlertsReady"] is False, state)
            sid = chat()
            prompt(sid)
            check("a native reply still reaches both devices", until(lambda: both(sid, "turn")), alerts(sid))
            return
        check("quiet hours are saved", (updated or {}).get("output", {}).get("ok"), updated)
        if recovery == "rename-pause":
            api = "/api/experimental/automation"
            listed = lambda: call("GET", f"{api}?sessionID={home}")["data"]
            old = next(item for item in listed() if item["name"] == "Quiet hours catch-up")
            other = call("POST", api, {"sessionID": home, "name": old["name"], "trigger": {
                "type": "at", "at": (now + timedelta(hours=4)).isoformat(),
            }, "action": {"type": "code", "code": 'return { note: "unbound_proactive_due" }'}})["data"]
            changed = rpc("unbound.proactive", "updateBackground", {"settings": {"quietOn": False}})
            check("opt-out saved after the first cleanup failed", (changed or {}).get("output", {}).get("ok"), changed)
            path = f"{api}/{old['id']}"
            renamed = "My paused quiet wake"
            call("PATCH", path, {"name": renamed})
            call("POST", f"{path}/pause")
            check("stock renamed and paused the existing wake", until(lambda:
                any(item["id"] == old["id"] and item["name"] == renamed and item["status"] == "paused" for item in listed())), listed())
            changed = rpc("unbound.proactive", "updateBackground", {"settings": {"quietOn": True}})
            check("re-enable refuses rather than replacing the renamed paused wake",
                  (changed or {}).get("output", {}).get("error") == "resume_in_scheduled_first:Quiet hours catch-up", changed)
            state = rpc("unbound.proactive", "getBackground", {})["output"]
            actual = {item["id"]: (item["name"], item["status"], item["action"]) for item in listed()}
            check("the renamed pause and unrelated same-name schedule are untouched",
                  state["settings"]["quietOn"] is False and actual == {
                      old["id"]: (renamed, "paused", old["action"]),
                      other["id"]: (other["name"], other["status"], other["action"]),
                  }, actual)
            return
        if recovery == "delete-race":
            list_wakes = lambda: [item for item in call("GET", f"/api/experimental/automation?sessionID={home}")["data"]
                                  if item["name"] == "Quiet hours catch-up"]
            before = list_wakes()
            check("there is one active native wake before opting out", len(before) == 1 and before[0]["status"] == "active", before)
            changed = rpc("unbound.proactive", "updateBackground", {"settings": {"quietOn": False}})
            result = (changed or {}).get("output", {})
            raced = rpc("test.probe", "deleteRace", {})["output"]["error"]
            check("the plugin's actual native delete failed after concurrent removal", bool(raced), raced)
            check("the saved opt-out survives the native error", result.get("ok") is True
                  and result["settings"]["quietOn"] is False and list_wakes() == [], changed)
            sid = chat()
            prompt(sid)
            check("native delivery works after the concurrent removal", until(lambda: both(sid, "turn")), alerts(sid))
            changed = rpc("unbound.proactive", "updateBackground", {"settings": {"quietOn": True}})
            state = rpc("unbound.proactive", "getBackground", {})["output"]
            check("explicit opt-in again creates one fresh wake", (changed or {}).get("output", {}).get("ok")
                  and state["quietAlertsNow"] and len(list_wakes()) == 1 and list_wakes()[0]["id"] != before[0]["id"], list_wakes())
            return
        if recovery == "wake-race":
            list_wakes = lambda: [item for item in call("GET", f"/api/experimental/automation?sessionID={home}")["data"]
                                  if item["name"] == "Quiet hours catch-up"]
            old = list_wakes()[0]
            changed = rpc("unbound.proactive", "updateBackground", {"settings": {"quietOn": False}})
            check("opt-out saved even though cleanup left the old wake",
                  (changed or {}).get("output", {}).get("ok") and list_wakes()[0]["id"] == old["id"], changed)
            check("stock is waiting to settle the old wake's done result",
                  until(lambda: (rpc("test.probe", "wakeRace", {}) or {}).get("output", {}).get("blocked"),
                        max(1, end.timestamp() - time.time() + 20)), list_wakes())
            replacement = None
            try:
                changed = rpc("unbound.proactive", "updateBackground", {"settings": {"quietOn": True}})
                replacement = next((item for item in list_wakes() if item["id"] != old["id"]), None)
                check("re-enabling creates a different native wake while the old result is pending",
                      (changed or {}).get("output", {}).get("ok") and replacement and replacement["status"] == "active",
                      list_wakes())
            finally:
                rpc("test.probe", "wakeRace", {"release": True})
            check("stock settled the old wake as done", until(lambda:
                any(item["id"] == old["id"] and item["status"] == "done" for item in list_wakes())))
            state = rpc("unbound.proactive", "getBackground", {})["output"]
            check("the replacement remains active and did not alert early", replacement and state["quietAlertsReady"]
                  and any(item["id"] == replacement["id"] and item["status"] == "active" for item in list_wakes())
                  and not alerts(home), [list_wakes(), alerts(home)])
            return
        if recovery == "revoke":
            wakes = call("GET", f"/api/experimental/automation?sessionID={home}")["data"]
            wake = next(item for item in wakes if item["name"] == "Quiet hours catch-up")
            restart(False)
            check("the server restarted with automations disabled", until(lambda:
                "output" in (rpc("unbound.proactive", "getBackground", {}) or {}), 20))
            changed = rpc("unbound.proactive", "updateBackground", {"settings": {"quietOn": False, "briefOn": False}})
            check("revocation reports the other save was refused",
                  (changed or {}).get("output", {}).get("error") == "quiet_alerts_off_other_changes_unsaved", changed)
            state = rpc("unbound.proactive", "getBackground", {})["output"]
            check("quiet alerts are off without changing the brief",
                  state["settings"]["quietOn"] is False and state["settings"]["briefOn"] is True, state)
            sid = chat()
            prompt(sid)
            check("native delivery works after revocation", until(lambda: both(sid, "turn")), alerts(sid))
            restart(True)
            get_wake = lambda: (call("GET", f"/api/experimental/automation/{wake['id']}") or {}).get("data", {})
            check("the stale native wake retires instead of starting ongoing work",
                  until(lambda: get_wake().get("status") == "done", max(1, end.timestamp() - time.time() + 20)), get_wake())
            check("the revoked schedule sent no alert", not alerts(home) and len(alerts(sid)) == 2)
            return

        def held(sid, kind):
            data = rpc("test.probe", "held", {}) or {}
            return [item for item in data.get("output", {}).get("items", [])
                    if item["sessionID"] == sid and item["type"] == kind]
        forms = lambda sid: call("GET", f"/api/session/{sid}/form").get("data", [])
        if recovery == "restore-race":
            sid = chat()
            prompt(sid, "QUESTION")
            check("the original form was held", until(lambda: held(sid, "form")))
            original = forms(sid)[0]
            # Let catch-up start, then restore the very same native tool question
            # under a new form ID before the send hooks have finished.
            changed = rpc("unbound.proactive", "updateBackground", {"settings": {
                "quietStart": (now + timedelta(hours=1)).strftime("%H:%M"),
                "quietEnd": (now + timedelta(hours=2)).strftime("%H:%M"),
            }})
            check("quiet hours have just ended", (changed or {}).get("output", {}).get("ok"), changed)
            payload = {key: original[key] for key in ("title", "fields", "metadata")}
            restored = call("POST", f"/api/session/{sid}/form", payload)
            check("stock created a new ID for the restored form",
                  bool((restored or {}).get("data", {}).get("id")) and restored["data"]["id"] != original["id"], restored)
            check("the restored form reaches both devices through one catch-up", until(lambda: both(sid, "plugin")), alerts(sid))
            time.sleep(ANSWER * 4)
            delivered = alerts(sid, full=True)
            check("the native form and catch-up did not both alert", len(delivered) == 2 and
                  all(m["type"] == "plugin" and m["body"] == "1 question" and m.get("data") == {}
                      for _, m, _ in delivered), delivered)
            return

        reply = chat()
        prompt(reply)
        check("the held reply has completed", idle(reply))
        check("the first reply reached the end of the quiet hook chain", until(lambda: held(reply, "turn")))
        bodies = lambda sid: [m["body"] for path, m, _ in alerts(sid, full=True) if path == "/iPhone" and m["type"] == "plugin"]
        if recovery == "idle":
            # This process-wide read does not boot or touch the project.
            def evicted():
                locations = call("GET", "/api/debug/location")
                return isinstance(locations, list) and all(row.get("directory") != str(project) for row in locations)
            check("the project starts loaded", not evicted(), call("GET", "/api/debug/location"))
            check("the project unloads before quiet hours end", until(evicted, 75), call("GET", "/api/debug/location"))
            check("no alert goes out before the boundary", not alerts(reply), alerts(reply))
            check("the held reply arrives at the boundary without reopening the folder",
                  until(lambda: bodies(reply) == ["1 reply"], max(1, end.timestamp() - time.time() + 20))
                  and all(at >= end.timestamp() for _, _, at in alerts(reply)), alerts(reply))
            return

        missing, answered, superseded, dismissed = (chat() for _ in range(4))
        for sid in (missing, answered, dismissed):
            prompt(sid, "QUESTION")
            check("the question is pending before restart", until(lambda: forms(sid)), sid)
            check("the question reached the end of the quiet hook chain", until(lambda: held(sid, "form")), sid)
        answered_id = forms(answered)[0]["id"]
        reply_result = call("POST", f"/api/session/{answered}/form/{answered_id}/reply", {"answer": {"q0": "Yes"}})
        check("the owner really answered the second question", (reply_result or {}).get("error") is None
              and until(lambda: not forms(answered)) and idle(answered), reply_result)
        dismissed_id = forms(dismissed)[0]["id"]
        cancelled = call("DELETE", f"/api/session/{dismissed}/form/{dismissed_id}")
        check("the owner really dismissed the third question", (cancelled or {}).get("error") is None
              and until(lambda: not forms(dismissed)) and idle(dismissed), cancelled)
        prompt(superseded)
        check("the superseded chat has a first reply", idle(superseded))
        first_idle = call("GET", f"/api/session/{superseded}")["data"]["time"]["idle"]
        prompt(superseded, "a replacement question to answer")
        check("the superseded chat has a newer completed reply", until(lambda:
            call("GET", f"/api/session/{superseded}")["data"]["time"]["idle"] > first_idle))
        check("both replies reached the end of the quiet hook chain", until(lambda: len(held(superseded, "turn")) == 2))
        prompt(reply, "SLOW")
        check("the newer turn is still active at restart", until(lambda:
            (lambda t: t["busy"] > t["idle"])(call("GET", f"/api/session/{reply}")["data"]["time"])))
        check("all fixture chats are still quiet", all(not alerts(sid) for sid in (reply, missing, answered, superseded, dismissed)))
        restart()
        # Reload before the boundary on purpose: this case isolates lost records from folder eviction.
        check("the fixture is ready again", until(lambda:
            "data" in (call("GET", f"/api/plugin?location[directory]={project}") or {}), 20))
        check("the interrupted newer turn does not eat the held reply",
              until(lambda: bodies(reply) == ["1 reply"], max(1, end.timestamp() - time.time() + 20)), bodies(reply))
        until(lambda: any("question" in body for body in bodies(missing)), 8)
        current = forms(missing)
        question_messages = (call("GET", f"/api/session/{missing}/message") or {}).get("data", [])
        tool_states = [(part["state"]["status"], part["state"].get("error")) for msg in question_messages for part in msg.get("content", [])
                       if part.get("type") == "tool" and part.get("name") == "question"]
        question_bodies = [body for body in bodies(missing) if "question" in body]
        check("the question is summarized as open only if stock still has it",
              question_bodies == (["1 question"] if current else ["1 question interrupted by a restart"]),
              {"pending": len(current), "tool states": tool_states, "summaries": bodies(missing)})
        check("the answered question is never announced", not any("question" in body for body in bodies(answered)), bodies(answered))
        check("the dismissed question is never announced", not any("question" in body for body in bodies(dismissed)), bodies(dismissed))
        check("a completed newer reply supersedes the older one",
              until(lambda: bodies(superseded) == ["1 reply"]), bodies(superseded))
        return

    if quiet_hours:
        home = call("POST", "/api/session", {"title": "Everything", "location": {"directory": str(project)},
                    "metadata": {"unbound.sidebar": {"primary": True}}})["data"]["id"]
        check("an unsaved default is not an active alert policy", rpc("unbound.proactive", "getBackground", {})["output"]["quietAlertsNow"] is False)
        now = datetime.now(timezone.utc)
        clock = lambda minutes: (now + timedelta(minutes=minutes)).strftime("%H:%M")
        updated = rpc("unbound.proactive", "updateBackground", {"settings": {"quietOn": True, "timeZone": "UTC",
                      "quietStart": clock(-60), "quietEnd": clock(60)}})
        snapshot = rpc("unbound.proactive", "getBackground", {})["output"]
        check("the saved shared policy works with the Proactive model disabled", updated["output"]["ok"]
              and snapshot["quietAlertsNow"] and not snapshot["settings"]["enabled"], [updated, snapshot])
        muted, opened, routine, plugin, approval, form = (chat() for _ in range(6))
        call("PUT", f"/api/experimental/push/session/{muted}", {"level": "none"})
        for sid in (muted, opened, routine):
            prompt(sid)
            check("the original turn finishes during quiet hours", idle(sid), sid)
        prompt(approval, "PERMISSION")
        check("the native approval is still available in its original conversation", bool(until(lambda: permissions(approval))))
        prompt(form, "QUESTION")
        forms = lambda: call("GET", f"/api/session/{form}/form").get("data", [])
        check("the native question is still available in its original conversation", bool(until(forms)))
        began = time.monotonic()
        prompted = rpc("test.probe", "send", {"id": "held-probe", "sessionID": plugin})
        check("a plugin awaiting native send returns without waiting for quiet hours to end", time.monotonic() - began < 3 and "error" not in prompted, prompted)
        time.sleep(ANSWER * 3)
        check("no native turn, form, permission or plugin alert reaches either device in quiet hours",
              all(not alerts(sid) for sid in (muted, opened, routine, plugin, approval, form)))
        call("POST", f"/api/session/{approval}/permission/{permissions(approval)[0]['id']}/reply", {"decision": "reject"})
        check("the approval was settled before catch-up", until(lambda: not permissions(approval)))
        idle(approval)

        # The iPad wants only alerts needing attention. The iPhone still wants all of them.
        changed = call("PATCH", f"/api/experimental/push/device/{devices['iPad']}", {"settings": {"default": "attention"}})
        check("OpenCode applied the iPad setting", changed and "error" not in changed, changed)
        screen["open"] = opened
        rpc("test.probe", "send", {"id": "unrelated-to-open-chat", "sessionID": opened})
        # Leave the quiet window by changing the existing policy, without advancing the test machine's clock.
        changed = rpc("unbound.proactive", "updateBackground", {"settings": {"quietStart": clock(60), "quietEnd": clock(120)}})
        check("the quiet window ended", changed["output"]["ok"] and not rpc("unbound.proactive", "getBackground", {})["output"]["quietAlertsNow"])
        check("a routine catch-up reaches only the iPhone", until(lambda: len(alerts(routine)) == 1)
              and alerts(routine)[0][:2] == ("/iPhone", "plugin"), alerts(routine))
        check("a still-open question is summarized without fictional question actions",
              until(lambda: both(form, "plugin")) and all(m["body"] == "1 question" and m.get("data") == {}
                                                        for _, m, _ in alerts(form, full=True)), alerts(form, full=True))
        check("a plugin's held alert reaches both devices at morning", until(lambda: both(plugin, "plugin")), alerts(plugin))
        time.sleep(ANSWER * 4)
        check("catch-up respects mute and on-screen, omits a settled approval, and is not repeated",
              not alerts(muted) and len(alerts(opened)) == 2
              and all(m["title"] == "Alerts received during quiet hours" for _, m, _ in alerts(opened, full=True))
              and len(alerts(routine)) == 1 and len(alerts(plugin)) == 2
              and len(alerts(form)) == 2 and not any("approval" in m["body"] for _, m, _ in alerts(approval, full=True)),
              [alerts(sid, full=True) for sid in (muted, opened, routine, plugin, approval, form)])
        check("Onscreen sees a quiet-hours chat summary as a turn, not a plugin-only alert",
              any(event["data"]["sessionID"] == opened and event["data"]["type"] == "turn"
                  and event["data"]["id"].startswith("unbound.proactive.quiet-summary:chat:") for event in list(asked.queue)))
        crossed = chat()
        screen["open"] = crossed
        prompt(crossed, "PERMISSION")
        check("on-screen approval starts waiting before quiet hours", until(lambda: any(
              event["data"]["sessionID"] == crossed for event in list(asked.queue))))
        rpc("unbound.proactive", "updateBackground", {"settings": {"quietStart": clock(-60), "quietEnd": clock(60)}})
        screen["open"] = None
        time.sleep(RECHECK + ANSWER * 3)
        check("quiet hours are checked after an on-screen approval finishes waiting", not alerts(crossed), alerts(crossed))
        call("POST", f"/api/session/{crossed}/permission/{permissions(crossed)[0]['id']}/reply", {"decision": "reject"})

        rpc("unbound.proactive", "updateBackground", {"settings": {"quietAllowQuestions": True}})
        urgent, still_quiet = chat(), chat()
        prompt(urgent, "QUESTION")
        prompt(still_quiet, "PERMISSION")
        check("only the opted-in native question bypasses quiet hours", until(lambda: both(urgent, "form"))
              and not alerts(still_quiet), [alerts(urgent), alerts(still_quiet)])
        rpc("unbound.proactive", "updateBackground", {"settings": {"quietAllowApprovals": True}})
        opted_in_approval, failure = chat(), chat()
        prompt(opted_in_approval, "PERMISSION")
        prompt(failure, "INVALID-CREDENTIALS")
        check("the opted-in native approval bypasses quiet hours", until(lambda: both(opted_in_approval, "permission")),
              alerts(opted_in_approval, full=True))
        check("the failure ended during quiet hours", idle(failure))
        time.sleep(ANSWER * 3)
        check("an auth failure does not bypass quiet hours", not alerts(failure), alerts(failure))
        rpc("unbound.proactive", "updateBackground", {"settings": {"quietAllowQuestions": False, "quietAllowApprovals": False}})
        later = chat()
        rpc("test.probe", "send", {"id": "before-restart", "sessionID": later})
        restart()
        check("a restarted stock server loads the same quiet policy", until(lambda: (
              (rpc("unbound.proactive", "getBackground", {}) or {}).get("output") or {}).get("quietAlertsNow")))
        check("restart did not send the held alert in quiet hours", not alerts(later), alerts(later))
        rpc("unbound.proactive", "updateBackground", {"settings": {"quietOn": False}})
        check("the held alert survives a real OpenCode restart", until(lambda: both(later, "plugin")), alerts(later))
        return

    sid = chat(); screen["open"] = sid; prompt(sid); idle(sid); time.sleep(ANSWER * 3)
    check("a reply in the open chat stays quiet on every device", alerts(sid) == [], alerts(sid))
    event = asked.get(timeout=1)
    check("the question names its folder, so the app can answer there", event.get("location", {}).get("directory") == str(project), event)

    other = chat(); prompt(other)
    check("another chat still alerts both devices", until(lambda: both(other, "turn")), alerts(other))
    screen["open"] = None; prompt(sid)
    check("the same chat alerts after it is closed", until(lambda: both(sid, "turn")), alerts(sid))
    sid = chat(); screen.update(open=sid, mute=True); prompt(sid)
    check("a connected app that never answers doesn't stop the alert", until(lambda: both(sid, "turn")), alerts(sid))
    screen["mute"] = False

    for kind, word in (("permission", "PERMISSION"), ("form", "QUESTION")):
        sid = chat(); screen["open"] = sid; prompt(sid, word); time.sleep(ANSWER + RECHECK * 2)
        check(f"{kind}: waits while the chat is open", alerts(sid) == [] and asked.qsize() > 0, alerts(sid))
        screen["open"] = None; left = time.time()
        check(f"{kind}: alerts once the owner looks away", until(lambda: both(sid, kind), RECHECK + ANSWER + 2), [alerts(sid), time.time() - left])

    sid = chat(); screen["open"] = sid; prompt(sid, "PERMISSION"); until(lambda: permissions(sid)); time.sleep(ANSWER)
    reply = call("POST", f"/api/session/{sid}/permission/{permissions(sid)[0]['id']}/reply", {"decision": "once"})
    time.sleep(0.2)
    while not asked.empty(): asked.get()
    idle(sid); screen["open"] = None; time.sleep(RECHECK * 2 + ANSWER * 2)
    check("an answered request never alerts", not any(kind == "permission" for _, kind, _ in alerts(sid)) and permissions(sid) == [], [reply, alerts(sid)])
    check("and the plugin stops asking about it", not any(e["data"]["type"] == "permission" for e in list(asked.queue)), list(asked.queue))

    sid = chat(); screen["open"] = sid; prompt(sid, "PERMISSION")
    check("an open request alerts in the end, even with the chat open", until(lambda: both(sid, "permission"), HOLD + 4), alerts(sid))

    sid = chat(); screen["open"] = sid; rpc("test.probe", "send", {"id": "limit", "sessionID": sid})
    check("an alert from another plugin follows the app's answer", until(lambda: both(sid, "plugin")), alerts(sid))
    sid = chat(); prompt(sid); idle(sid); time.sleep(ANSWER * 3); screen["open"] = sid; before = len(alerts(sid))
    rpc("test.probe", "send", {"id": sid, "sessionID": sid}); time.sleep(ANSWER * 3)
    check("a plugin's alert about a reply stays quiet in the open chat", len(alerts(sid)) == before, alerts(sid))
    screen["open"] = None; rpc("test.probe", "send", {"id": sid, "sessionID": sid})
    check("and goes out when the chat is closed", until(lambda: len(alerts(sid)) == before + 2), alerts(sid))
    log = (project.parent / "out").read_text()
    check("the log says why each alert was held", all(line in log for line in ("not sent, on screen", "waiting, on screen", "sent, no longer on screen", "not sent, answered", "sent, waited long enough")), log[-1500:])

    # These never reach the plugin's answer, so they must not look like an open chat.
    screen["open"] = None
    for name, sent in (("muted", 0), ("continued", 2)):
        sid = chat()
        if name == "muted": call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"})
        while not asked.empty(): asked.get()
        prompt(sid); until(lambda: asked.qsize())
        if name == "continued": prompt(sid, "again")
        time.sleep(ANSWER * 4)
        check(f"a {name} chat is asked about, and OpenCode itself drops an alert", asked.qsize() > sent / 2 and len(alerts(sid)) == sent, [asked.qsize(), alerts(sid)])
        check(f"a {name} chat isn't logged as held back", not any(sid in line and "not sent" in line for line in (project.parent / "out").read_text().splitlines()))

    check("a late or unknown answer is refused", rpc("unbound.onscreen", "seen", {"ask": "x"}).get("output") == {"ok": False})
    if not news_filter:
        return

    # What is worth an alert. A report, an agent's message and a schedule start turns the way the real ones do.
    report = lambda sid, text="report", source="subagent", **more: call("POST", f"/api/session/{sid}/synthetic", {"text": text, "metadata": {"source": source, **more}})
    agent = lambda sid, text="from an agent": call("POST", f"/api/session/{sid}/prompt", {"text": text, "metadata": {"unbound.from": {"kind": "agent"}}})
    ends = lambda sid: sum(m["type"] == "idle" for m in call("GET", f"/api/session/{sid}/message").get("data", []))

    def turn(start, sid, *args, **more):
        before = ends(sid); result = start(sid, *args, **more)
        if not until(lambda: ends(sid) > before, 20): print("no turn", result)
    quiet = SETTLE + RECHECK * 2 + ANSWER * 3

    sid = chat(); turn(prompt, sid, "ASK")
    check("an answer to the owner alerts at once", until(lambda: said(sid) == ["ANSWER"], ANSWER + 1.5), said(sid))
    sid = chat(); turn(report, sid); time.sleep(1); turn(report, sid); time.sleep(1); turn(report, sid); time.sleep(ANSWER * 2)
    check("reports don't alert while more follow", said(sid) == [], said(sid))
    check("the end of the work alerts once", until(lambda: said(sid), quiet) and not until(lambda: len(said(sid)) > 1, 2), said(sid))
    turn(report, sid); time.sleep(quiet)
    check("more news waits while the last is unread", len(said(sid)) == 1, said(sid))
    turn(prompt, sid, "ASK"); turn(report, sid)
    check("and alerts again once the owner has written", until(lambda: len(said(sid)) == 3, quiet), said(sid))
    sid = chat(); turn(agent, sid); time.sleep(quiet)
    check("another agent's message brings no alert", said(sid) == [], said(sid))

    def scripted_turn(sid, marker, raw_reply, *, background=False, prior=False, sender=None, wake=None, native_origin=False):
        def history():
            return (call("GET", f"/api/session/{sid}/message?order=asc&limit=100") or {}).get("data", [])
        earlier = [row["id"] for row in history() if row["type"] == "idle"]
        if background:
            admitted = call("POST", f"/api/session/{sid}/synthetic", {
                "id": "msg_" + uuid.uuid4().hex, "resume": True, "text": marker, "metadata": wake or {"source": "subagent"},
            })
        elif sender:
            admitted = call("POST", f"/api/session/{sid}/prompt", {
                "text": marker, "metadata": {"unbound.from": {"kind": "agent", "sessionID": sender},
                                             **({"sessionOrigin": {"sessionID": sender}} if native_origin else {})},
            })
        else:
            admitted = prompt(sid, marker)
        rows, current = [], None

        def finished():
            nonlocal rows, current
            rows = history()
            current = next((row for row in rows if row["type"] == "idle" and row["id"] not in earlier), None)
            return current is not None and current.get("outcome") == "succeeded"

        completed = until(finished, 20)
        if completed:
            end = rows.index(current)
            boundary = max((i for i, row in enumerate(rows[:end]) if row["type"] == "idle"), default=-1)
            turn_rows = rows[boundary + 1:end]
            reply = next((row for row in reversed(turn_rows) if row["type"] == "assistant"), {})
            causes = [row for row in turn_rows if row["type"] in ("user", "synthetic")]
            completed = (bool(earlier) == prior and (boundary >= 0) == prior and bool(causes)
                         and causes[0]["type"] == ("synthetic" if background else "user")
                         and (not background or all(causes[0].get("metadata", {}).get(key) == val
                                                   for key, val in (wake or {"source": "subagent"}).items()))
                         and (not sender or causes[0].get("metadata", {}).get("unbound.from", {}).get("sessionID") == sender)
                         and (not native_origin or causes[0].get("metadata", {}).get("sessionOrigin", {}).get("sessionID") == sender)
                         and "".join(part["text"] for part in reply.get("content", []) if part["type"] == "text") == raw_reply)
        check(f"{marker}: native turn recorded the scripted reply and expected idle boundary", completed, [admitted, rows])
        return current["id"] if completed else None

    def turn_alerts(sid, idle_id):
        return [(path, message["data"].get("text")) for path, message, _ in alerts(sid, full=True)
                if message["type"] == "turn" and message.get("data", {}).get("idleMessageID") == idle_id]

    def reaches_both(sid, idle_id, preview):
        expected = [("/iPad", preview), ("/iPhone", preview)]
        return bool(idle_id) and until(lambda: sorted(turn_alerts(sid, idle_id)) == expected, quiet)

    sid = chat()
    substantive = scripted_turn(sid, "WRAPPED_RESULT", SUBSTANTIVE, background=True)
    check("substantive wrapped worker text reaches both devices with the selected preview policy",
          reaches_both(sid, substantive, "Moved on." if quiet_lines or controls else SUBSTANTIVE), turn_alerts(sid, substantive))

    def native_suppressed(idle_id):
        items = (rpc("test.probe", "held", {}) or {}).get("output", {}).get("items", [])
        return any(item["sessionID"] == sid and item["type"] == "turn" and item.get("idleMessageID") == idle_id for item in items)

    if agent_only and quiet_lines:
        sender = chat()
        sid = chat()
        launched = scripted_turn(sid, "ASK", "ANSWER", sender=sender, native_origin=True)
        check("a standalone agent-launched reply is skipped before it reaches either device",
              bool(launched) and until(lambda: native_suppressed(launched), quiet) and not turn_alerts(sid, launched), alerts(sid))
        scheduled = scripted_turn(sid, "ASK", "ANSWER", background=True, prior=True,
                                 wake={"source": "automation", "automation": {"id": "daily"}})
        check("the same chat still delivers its scheduled reply", reaches_both(sid, scheduled, "ANSWER"), alerts(sid))
        owned = scripted_turn(sid, "ASK", "ANSWER", prior=True)
        check("the same chat still delivers an answer to the owner", reaches_both(sid, owned, "ANSWER"), alerts(sid))
        handoff = scripted_turn(sid, "ASK", "ANSWER", prior=True, sender=sender, native_origin=True)
        check("a later handoff alerts once the owner has written", reaches_both(sid, handoff, "ANSWER"), alerts(sid))

        main = call("POST", "/api/session", {"title": "Test", "location": {"directory": str(project)},
                    "metadata": {"unbound.sidebar": {"primary": False, "project": True}}})["data"]["id"]
        main_reply = scripted_turn(main, "ASK", "ANSWER", sender=sender, native_origin=True)
        check("an agent-launched main chat delivers its first reply", reaches_both(main, main_reply, "ANSWER"), alerts(main))

    sid = chat()
    seed = scripted_turn(sid, "ASK", "ANSWER")
    check("the prior native owner answer is delivered", reaches_both(sid, seed, "ANSWER"), turn_alerts(sid, seed))
    routine = scripted_turn(sid, "CANONICAL_NO_UPDATE", CANONICAL, background=True, prior=True)

    if quiet_lines:
        check("the opt-in filter skips the exact canonical native alert after a proven background turn",
              bool(routine) and until(lambda: native_suppressed(routine), quiet) and not turn_alerts(sid, routine), alerts(sid))
        handoff = scripted_turn(sid, "CANONICAL_NO_UPDATE", CANONICAL, prior=True, sender=chat())
        check("a stock cross-session handoff with no written result stays silent",
              bool(handoff) and until(lambda: native_suppressed(handoff), quiet) and not turn_alerts(sid, handoff), alerts(sid))
        suffix = scripted_turn(sid, "SUFFIX_RESULT", SUFFIX_REPLY, background=True, prior=True)
        check("a background closing suffix goes to neither device",
              bool(suffix) and until(lambda: native_suppressed(suffix), quiet) and not turn_alerts(sid, suffix), alerts(sid))
        wrapped_news = scripted_turn(sid, "WRAPPED_NEWS", WRAPPED_NEWS, background=True, prior=True)
        check("substantive wrapped background news reaches both devices with all its words",
              reaches_both(sid, wrapped_news, "Looked at the logs.\nThe backup failed; renew the key."),
              turn_alerts(sid, wrapped_news))
        # Start with a prior idle, but not a previous unread worker alert:
        # the normal end-of-work grouping would suppress the next worker alert.
        sid = chat()
        seed = scripted_turn(sid, "ASK", "ANSWER")
        check("the mixed-reply chat has a prior owner-answer alert", reaches_both(sid, seed, "ANSWER"), turn_alerts(sid, seed))
        mixed_news = scripted_turn(sid, "MIXED_WRAPPED_NEWS", MIXED_WRAPPED_NEWS, background=True, prior=True)
        check("a routine footer after real wrapped news keeps the full alert on both devices",
              reaches_both(sid, mixed_news, "Looked at the logs.\nThe backup failed; renew the key."),
              turn_alerts(sid, mixed_news))
        for key in QUIET_REVIEW_CASES:
            # No earlier unread worker result may explain the suppression.
            sid = chat()
            scripted_turn(sid, "ASK", "ANSWER")
            marker = f"QUIET_REVIEW_{key}"
            review = scripted_turn(sid, marker, QUIET_REVIEW_PROMPTS[marker], background=True, prior=True)
            case = QUIET_REPLIES[key]
            ok = (reaches_both(sid, review, case["visibleText"]) if case["alert"] else
                  bool(review) and until(lambda: native_suppressed(review), quiet) and not turn_alerts(sid, review))
            check(f"shared contract relay: {key}", ok, turn_alerts(sid, review))
        owner_suffix = scripted_turn(sid, "SUFFIX_RESULT", SUFFIX_REPLY, prior=True)
        check("the same owner reply reaches both devices without its closing marker",
              reaches_both(sid, owner_suffix, SUFFIX_PROSE), turn_alerts(sid, owner_suffix))
        for wake in ({"source": "subagent", "state": "error"}, {"source": "unbound-result-return"}):
            sid = chat()
            seed = scripted_turn(sid, "ASK", "ANSWER")
            check("the older answer first reaches both devices", reaches_both(sid, seed, "ANSWER"), turn_alerts(sid, seed))
            protected = scripted_turn(sid, "SUFFIX_RESULT", SUFFIX_REPLY, background=True, prior=True, wake=wake)
            check(f"the suffix after {wake} sends the current prose to both devices",
                  reaches_both(sid, protected, SUFFIX_PROSE), turn_alerts(sid, protected))
    else:
        check("without opt-in, canonical worker text still reaches both devices",
              reaches_both(sid, routine, "No update." if controls else CANONICAL), turn_alerts(sid, routine))

    for source, background in (("owner", False), ("unproven background", True)):
        sid = chat()
        visible = scripted_turn(sid, "CANONICAL_NO_UPDATE", CANONICAL, background=background)
        check(f"canonical reply from {source} is not suppressed",
              reaches_both(sid, visible, CHECK_REPLY if quiet_lines else "No update." if controls else CANONICAL), turn_alerts(sid, visible))

    sid = chat(); turn(prompt, sid, "ASK"); until(lambda: said(sid)); turn(agent, sid)
    check("an unseen answer comes back after another agent wrote", until(lambda: said(sid) == ["ANSWER"] * 2, quiet), said(sid))
    sid = chat(); turn(report, sid, "r", "automation", automation={"id": "a"}); until(lambda: said(sid)); turn(report, sid, "r", "automation", automation={"id": "a"}); time.sleep(quiet)
    check("a reminder alerts, a check that repeats doesn't", len(said(sid)) == 1, said(sid))
    sid = chat(); child = call("POST", "/api/session", {"title": "Task", "parentID": sid, "location": {"directory": str(project)}})["data"]["id"]
    prompt(child, "WAIT-FOR-WORKER"); time.sleep(0.5); turn(report, sid); time.sleep(SETTLE + RECHECK)
    check("nothing alerts while a task runs", said(sid) == [], said(sid))
    check("and the end alerts once it is done", until(lambda: len(said(sid)) == 1, quiet + 4), said(sid))
    sid = chat(); turn(report, sid); prompt(sid, "ASK")
    check("an answer replaces a waiting report", until(lambda: said(sid) == ["ANSWER"], quiet) and not until(lambda: len(said(sid)) > 1, quiet), said(sid))
    sid = chat(); turn(report, sid); screen["open"] = sid; time.sleep(quiet); screen["open"] = None
    check("finished work that was on screen stays quiet", said(sid) == [], said(sid))
    sid = chat(); prompt(sid, "QUESTION")
    check("a question alerts at once", until(lambda: both(sid, "form"), ANSWER + 4), alerts(sid))
    check("the server log says what became of each", all(line in (project.parent / "out").read_text() for line in ("nothing for the owner", "waiting, until the work is over", "a newer reply took its place")))
    check("no reply went unjudged", "can't be judged" not in (project.parent / "out").read_text() and "unchecked" not in (project.parent / "out").read_text(), [l for l in (project.parent / "out").read_text().splitlines() if "judged" in l or "unchecked" in l][:5])


if __name__ == "__main__": main()
