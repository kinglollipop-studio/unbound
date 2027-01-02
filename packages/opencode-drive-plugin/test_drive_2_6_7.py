#!/usr/bin/env python3
"""Runs the plugin on stock OpenCode 2.6.7 with a fake Google and a scripted model. It makes no outside requests."""
import argparse, base64, http.server, json, os, socket, subprocess, sys, tempfile, threading, time, urllib.error, urllib.parse, urllib.request
from pathlib import Path
from uuid import uuid4

HERE = Path(__file__).resolve().parent
KEY = {"client_id": "123-abc.apps.googleusercontent.com", "client_secret": "GOCSPX-abcdefghijk"}
FOLDER = "application/vnd.google-apps.folder"
# Stands in for Google's command line tool and keeps its files in a folder.
CLI = r'''#!/usr/bin/env node
const fs = require("fs"), path = require("path"), dir = path.dirname(process.argv[1]) + "/drive"
fs.mkdirSync(dir, { recursive: true })
const [, , , command, ...rest] = process.argv
const flags = Object.fromEntries(rest.map((item) => { const [, name, value] = item.match(/^--(\w+)(?:=([\s\S]*))?$/); return [name, value ?? true] }))
if (flags.title === "stall.bin") return setTimeout(() => console.log("{}"), 7000)
if (flags.title === "pause-drain.txt" && fs.existsSync(dir + "/pause-drain")) {
  fs.writeFileSync(dir + "/drain-paused", "")
  for (let i = 0; i < 1000 && fs.existsSync(dir + "/pause-drain"); i++) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 10)
}
// Calls can overlap, and Google keeps them apart.
for (;;) { try { fs.mkdirSync(dir + "/lock"); break } catch { Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 5) } }
process.on("exit", () => fs.rmdirSync(dir + "/lock"))
const index = dir + "/index.json", files = fs.existsSync(index) ? JSON.parse(fs.readFileSync(index)) : []
function fail(text) { console.error("Using token from GWSCLI_OAUTH_TOKEN"); console.error(JSON.stringify({ content: [{ text, type: "text" }], isError: true })); process.exit(1) }
fs.appendFileSync(dir + "/calls.jsonl", JSON.stringify({ command, flags, token: process.env.GWSCLI_OAUTH_TOKEN, password: process.env.OPENCODE_SERVER_PASSWORD }) + "\n")
// Google takes an access for two seconds here, and an hour in real life.
if (!(Date.now() - process.env.GWSCLI_OAUTH_TOKEN?.match(/^token\d+-(\d+)$/)?.[1] < 2000) || fs.existsSync(dir + "/stale")) { fail("Request had invalid authentication credentials. Expected OAuth 2 access token.") }
if (fs.existsSync(dir + "/offline")) { console.error("Error: Drive MCP request failed: dial tcp: connection refused"); process.exit(1) }
if (fs.existsSync(dir + "/daily-quota")) fail("Quota exceeded for quota metric 'Daily Free Requests' and limit 'Requests per day'.")
const rateFile = dir + "/rate-after"
if (fs.existsSync(rateFile) && command === "create_file" && flags.filePath) {
  const left = Number(fs.readFileSync(rateFile, "utf8"))
  if (!Number.isFinite(left) || left <= 0) { console.error("Error: create_file (status 429): Too Many Requests"); process.exit(1) }
  fs.writeFileSync(rateFile, String(left - 1))
}
const saved = () => { fs.writeFileSync(index + ".new", JSON.stringify(files)); fs.renameSync(index + ".new", index) }
const done = (value) => { saved(); console.log(JSON.stringify(value)) }
const find = (id) => files.find((file) => file.id === id) ?? fail("File not found: " + id)
if (command === "create_file") {
  if (flags.parentId && flags.parentId !== "root") { const parent = files.find((item) => item.id === flags.parentId); if (!parent || parent.trashed) fail("File not found: " + flags.parentId) }
  const lost = fs.existsSync(dir + "/lost-reply") && (flags.title.startsWith("recover") || flags.title === "report.pdf")
  if (lost && (flags.title === "recover-absent.bin" || flags.title === "report.pdf")) fail("context deadline exceeded")
  const file = { id: "file" + (files.length + 1), title: flags.title, parentId: flags.parentId, mimeType: flags.contentMimeType, viewUrl: "https://drive.google.com/file" + (files.length + 1), versions: 1, createdTime: new Date().toISOString() }
  if (flags.title === "queued-trash.bin") file.trashed = true
  if (flags.filePath) fs.copyFileSync(flags.filePath, dir + "/" + file.id)
  files.push(file); if (lost) { saved(); fail("connection reset") }; const shown = { ...file }; if (flags.filePath && flags.title !== "empty-fixture.bin") { const real = fs.statSync(dir + "/" + file.id).size - (fs.existsSync(dir + "/short") || flags.title === "queued-short.bin" ? 1 : 0); shown.fileSize = String(real) }; done(shown)
} else if (command === "upload_file_revision") { const file = find(flags.fileId); file.versions++; fs.copyFileSync(flags.filePath, dir + "/" + file.id); done({ id: "revision" + file.versions }) }
else if (command === "get_file_metadata") {
  if (flags.fileId === "root") done({ id: fs.existsSync(dir + "/account") ? "other drive" : "drive", title: "My Drive", mimeType: "application/vnd.google-apps.folder" }), process.exit()
  const file = find(flags.fileId), content = dir + "/" + file.id
  // Google gives the size as text, and no checksum.
  done({ ...file, ...(fs.existsSync(content) && !file.omitSize && file.title !== "empty-fixture.bin" ? { fileSize: String(fs.statSync(content).size - (fs.existsSync(dir + "/short") || file.title === "queued-short.bin")) } : {}) })
}
else if (command === "download_file_content") {
  find(flags.fileId)
  if (fs.existsSync(dir + "/interrupted")) fs.writeFileSync(flags.destinationPath, "partial")
  else fs.copyFileSync(dir + "/" + flags.fileId, flags.destinationPath)
  if (fs.existsSync(dir + "/damaged")) fs.writeFileSync(flags.destinationPath, "?".repeat(fs.statSync(flags.destinationPath).size))
  done({})
}
else if (command === "update_file") { const file = find(flags.fileId); file.parentId = flags.parentId; done(file) }
else if (command === "search_files") {
  const value = (name) => flags.query.match(new RegExp(name + " = '((?:[^'\\\\]|\\\\.)*)'"))?.[1].replace(/\\(.)/g, "$1")
  const folders = flags.query.includes("mimeType = ")
  const fits = (name, actual) => value(name) === undefined || value(name) === actual
  const found = files.filter((file) => fits("title", file.title) && fits("parentId", file.parentId) && (file.mimeType === "application/vnd.google-apps.folder") === folders)
  if (flags.query.includes("createdTime >=")) {
    const from = flags.query.match(/createdTime >= '([^']+)'/)[1]
    done({ files: found.filter(file => file.createdTime >= from).map(file => ({ ...file, fileSize: String(fs.statSync(dir + "/" + file.id).size) })) })
    process.exit()
  }
  // Like Google: a short first page, whatever was asked for.
  const start = Number(flags.pageToken ?? 0)
  if (fs.existsSync(dir + "/long-list") && flags.query.includes("mimeType != ") && !flags.query.includes("title = ")) {
    done({ files: [], nextPageToken: String(start + 1) })
    process.exit()
  }
  done({ files: found.slice(start, start + 1), ...(start + 1 < found.length || (!start && found.length) ? { nextPageToken: String(start + 1) } : {}) })
}
'''


def check(name, passed, detail=None):
    print(("ok   " if passed else "FAIL ") + name + ("" if passed else f": {detail}")); check.failed += not passed
check.failed = 0


def until(read, seconds=20):
    end = time.time() + seconds
    while time.time() < end:
        if value := read(): return value
        time.sleep(.2)
    return read()


class Google(http.server.ThreadingHTTPServer):
    """Google's sign-in and Drive server, and the model."""
    daemon_threads = True
    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server_port}"; self.grants, self.plan, self.tools, self.largest, self.broken = [], None, [], 0, False
        threading.Thread(target=self.serve_forever, daemon=True).start()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *_): pass
    def answer(self, body, status=200, kind="application/json", headers={}):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status); self.send_header("content-type", kind); self.send_header("content-length", str(len(data)))
        for item in headers.items(): self.send_header(*item)
        self.end_headers(); self.wfile.write(data)
    def do_DELETE(self): self.answer({})
    def do_GET(self):
        url = self.server.url
        if "protected-resource" in self.path: return self.answer({"resource": url + "/mcp", "authorization_servers": [url + "/"]})
        if "authorization-server" in self.path or "openid" in self.path:
            return self.answer({"issuer": url + "/", "authorization_endpoint": url + "/auth", "token_endpoint": url + "/token", "response_types_supported": ["code"], "code_challenge_methods_supported": ["S256"], "token_endpoint_auth_methods_supported": ["client_secret_post", "client_secret_basic"]})
        self.answer({}, 405)
    def do_POST(self):
        owner = self.server; body = self.rfile.read(int(self.headers.get("content-length", 0)))
        if self.path == "/token":
            if owner.broken: return self.answer({"error": "server_error"}, 503)
            grant = dict(urllib.parse.parse_qsl(body.decode())); owner.grants.append(grant)
            return self.answer({"access_token": f"token{len(owner.grants)}-{int(time.time() * 1000)}", "token_type": "Bearer", "expires_in": 2, "refresh_token": grant.get("refresh_token", f"refresh{len(owner.grants)}")})
        data = json.loads(body)
        if self.path == "/mcp":
            if not (self.headers.get("authorization") or "").startswith("Bearer token"):
                return self.answer({}, 401, headers={"www-authenticate": f'Bearer resource_metadata="{owner.url}/.well-known/oauth-protected-resource/mcp"'})
            if "id" not in data: return self.answer(b"", 202)
            result = {"initialize": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "drive", "version": "1"}},
                      "tools/list": {"tools": [{"name": "search_files", "description": "Search", "inputSchema": {"type": "object", "properties": {}}}, {"name": "trash_file", "description": "Trash", "inputSchema": {"type": "object", "properties": {"fileId": {"type": "string"}}}}]},
                      "tools/call": {"content": [{"type": "text", "text": "Google did it"}]}}.get(data["method"])
            return self.answer({"jsonrpc": "2.0", "id": data["id"], **({"result": result} if result else {"error": {"code": -32601, "message": "no"}})})
        owner.largest = max(owner.largest, len(body)); tools = [tool["function"]["name"] for tool in data.get("tools", [])]
        if tools: owner.tools = tools
        call = owner.plan if tools and data["messages"][-1]["role"] != "tool" else None
        delta = {"tool_calls": [{"index": 0, "id": "call" + uuid4().hex[:8], "type": "function", "function": {"name": call[0], "arguments": json.dumps(call[1])}}]} if call else {"content": "Done"}
        chunks = [{"index": 0, "delta": {"role": "assistant", **delta}, "finish_reason": None}, {"index": 0, "delta": {}, "finish_reason": "tool_calls" if call else "stop"}]
        self.answer(("".join("data: " + json.dumps({"id": "x", "object": "chat.completion.chunk", "model": "m", "choices": [chunk]}) + "\n\n" for chunk in chunks) + "data: [DONE]\n\n").encode(), kind="text/event-stream")


def scenario(opencode, root):
    google = Google(); project = root / "Website"; second = root / "Second"; home = root / "home"
    for folder in (project, second, home / ".config/opencode"): folder.mkdir(parents=True)
    owner_original = project / ".drive-original/file"; owner_original.parent.mkdir(); owner_original.write_text("original")
    scratch = home / ".local/share/unbound"
    abandoned = [scratch / "drive-open/open-2147483647-AAAAAA", scratch / "drive-check/check-2147483647-AAAAAA", scratch / "drive-inline/inline-2147483647-AAAAAA"]
    for folder in abandoned: folder.mkdir(parents=True); (folder / "file").write_text("abandoned")
    stalled_open = second / ".drive-open-2147483647-AAAAAA"
    stalled_open.mkdir(); (stalled_open / "file").write_text("partial")
    inode = stalled_open.stat()
    (abandoned[0] / "destination.json").write_text(json.dumps({"folder": str(stalled_open), "dev": str(inode.st_dev), "ino": str(inode.st_ino)}))
    abandoned.append(stalled_open)
    legacy = scratch / "drive-check/check-BBBBBB"; legacy.mkdir(); (legacy / "file").write_text("abandoned")
    past = time.time() - 90000; os.utime(legacy, (past, past)); abandoned.append(legacy)
    cli = root / "gwscli"; cli.write_text(CLI); cli.chmod(0o755)
    (home / ".config/opencode/opencode.json").write_text(json.dumps({
        "autoupdate": False, "model": "fixture/m", "permissions": [{"action": "*", "resource": "*", "effect": "allow"}],
        "providers": {"fixture": {"package": "@opencode/ai/providers/openai-compatible", "settings": {"baseURL": google.url + "/v1", "apiKey": "f"}, "models": {"m": {"name": "m", "capabilities": {"tools": True}, "limit": {"context": 100000, "output": 4000}}}}},
        "plugins": [{"package": HERE.as_uri(), "options": {"address": google.url + "/mcp", "cli": str(cli), "tokenAddress": google.url + "/token", "idleMs": 1500, "avoid": ["Server backup"]}}]}))
    with socket.socket() as probe: probe.bind(("127.0.0.1", 0)); port = probe.getsockname()[1]
    env = {"PATH": os.environ["PATH"], "HOME": str(home), "OPENCODE_SERVER_PASSWORD": "f", "OPENCODE_PASSWORD": "f", "NO_PROXY": "127.0.0.1", "OPENCODE_DISABLE_MODELS_FETCH": "1", "OPENCODE_DISABLE_AUTOUPDATE": "1"}
    out = open(root / "out", "w"); process = subprocess.Popen([opencode, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=project, env=env, stdout=out, stderr=out)

    def call(method, path, body=None, folder=project):
        request = urllib.request.Request(f"http://127.0.0.1:{port}{path}?" + urllib.parse.urlencode({"location[directory]": str(folder)}), method=method, data=None if body is None else json.dumps(body).encode(),
                                         headers={"authorization": "Basic " + base64.b64encode(b"opencode:f").decode(), "content-type": "application/json"})
        try: raw = urllib.request.urlopen(request, timeout=20).read()
        except urllib.error.HTTPError as error: return {"status": error.code, "body": error.read()[:400].decode()}
        return json.loads(raw) if raw else {}
    def rpc(method, value={}, folder=project): return call("POST", "/api/rpc/unbound.drive/" + method, {"input": value}, folder).get("output")
    def make(title, folder=project, **more): return call("POST", "/api/session", {"title": title, "location": {"directory": str(folder)}, **more}, folder)["data"]["id"]
    def start(tool, value={}, folder=project, chat=None):
        google.plan = (tool, value); chat = chat or top[folder]
        call("POST", f"/api/session/{chat}/prompt", {"text": "go", "id": "msg_" + uuid4().hex, "files": []}, folder); return chat
    def finish(chat, folder=project):
        call("POST", f"/api/experimental/session/{chat}/wait", folder=folder)
        rows = call("GET", f"/api/session/{chat}/message", folder=folder)["data"]
        states = {part["id"]: part["state"] for row in rows for part in row.get("content", []) if isinstance(part, dict) and part.get("type") == "tool"}
        return next((state for name, state in states.items() if name not in seen and not seen.add(name)), {})
    def use(tool, value={}, folder=project, chat=None): return finish(start(tool, value, folder, chat), folder)
    def said(state): return json.dumps(state.get("content") or state.get("error") or state)
    def drive(): return json.loads((root / "drive/index.json").read_text())
    def row(title): return [item for item in drive() if item["title"] == title]
    def cli_calls(): return [json.loads(line) for line in (root / "drive/calls.jsonl").read_text().splitlines()]
    def edit(file, **values): (root / "drive/index.json").write_text(json.dumps([{**item, **(values if item["id"] == file else {})} for item in drive()]))
    top, seen = {}, set()

    try:
        until(lambda: process.poll() is None and _up(port))
        ready = until(lambda: rpc("status")); rpc("status", folder=second)
        check("starts without a key and without a connection", ready and ready["state"] == "setup" and call("GET", "/api/mcp")["data"] == [], ready)
        check("startup removes only abandoned transfer copies", until(lambda: not any(item.exists() for item in abandoned)) and owner_original.read_text() == "original")
        owner_original.unlink(); owner_original.parent.rmdir()
        top.update({project: make("Website"), second: make("Second", second)}); offline = root / "drive/offline"
        use("drive_connect_not_there"); check("only setup is offered before that", "drive_connect" in google.tools and "drive_save" not in google.tools, google.tools)

        chat = start("drive_connect")
        form = until(lambda: call("GET", f"/api/session/{chat}/form").get("data"))
        check("setup shows a form in the chat", form and [field["type"] for field in form[0]["fields"]] == ["external", "string", "string"], form)
        reply = call("POST", f"/api/session/{chat}/form/{form[0]['id']}/reply", {"answer": {"page": True, **KEY}})
        state = finish(chat)
        check("the form's answer is kept as the key", "The key is saved" in said(state), (reply, state))
        history = json.dumps(call("GET", f"/api/session/{chat}/message"))
        check("the secret isn't in the conversation", KEY["client_secret"] not in history)
        check("every open folder can sign in now", until(lambda: rpc("status")["state"] == "signIn" and rpc("status", folder=second)["state"] == "signIn" and "integrationID" in rpc("status")), (rpc("status"), rpc("status", folder=second)))
        check("a wrong file is refused with a reason", rpc("setKey", {"file": "{}"})["ok"] is False)
        rpc("removeKey"); check("the key can be removed", until(lambda: rpc("status")["state"] == "setup"))
        check("the app can give Google's file", rpc("setKey", {"file": json.dumps({"installed": KEY})}) == {"ok": True})

        integration = until(lambda: rpc("status").get("integrationID")); route = "/api/integration/" + urllib.parse.quote(integration, safe="")
        method = call("GET", route)["data"]["methods"][0]["id"]
        attempt = call("POST", route + "/connect/oauth", {"methodID": method})["data"]
        query = dict(urllib.parse.parse_qsl(urllib.parse.urlparse(attempt["url"]).query))
        check("Google is asked for the whole Drive with the owner's key", query["client_id"] == KEY["client_id"] and query["scope"].split()[0] == "https://www.googleapis.com/auth/drive", query)
        urllib.request.urlopen(query["redirect_uri"] + "?" + urllib.parse.urlencode({"code": "c", "state": query["state"], "iss": google.url + "/"}), timeout=10)
        check("signing in once covers every folder", until(lambda: rpc("status")["state"] == "connected" and rpc("status", folder=second)["state"] == "connected"), (rpc("status"), rpc("status", folder=second)))

        check("the main folder is made right after signing in, once", until(lambda: rpc("getFolder", {"owner": "main"})["state"] == "ready") and len(row("Unbound")) == 1, rpc("getFolder", {"owner": "main"}))
        video = project / "demo.mp4"; video.write_bytes(os.urandom(1 << 20) * 200); time.sleep(2.2)
        began = time.time(); state = use("drive_save", {"path": "demo.mp4"}); took = time.time() - began
        note = state.get("metadata", {}).get("unboundDrive", {})
        check(f"a 210 MB file is saved ({took:.1f} s)", "Saved demo.mp4 (210 MB)" in said(state) and note.get("folder") == "Website" and note.get("url"), state)
        rows = drive(); saved = rows[-1]
        check("it is in Unbound › Website", [(item["title"], item["mimeType"]) for item in rows] == [("Unbound", FOLDER), ("Website", FOLDER), ("demo.mp4", "video/mp4")] and saved["parentId"] == rows[1]["id"] and rows[0]["parentId"] == "root", rows)
        check("the model never received the file", google.largest < 200_000, google.largest)
        use("drive_save", {"path": "demo.mp4"})
        check("saving it again adds a version, not a copy", len(drive()) == 3 and drive()[2]["versions"] == 2, drive())
        use("drive_save", {"path": "demo.mp4", "name": "It's done.mp4", "folder": "Bob's clips"}); use("drive_save", {"path": "demo.mp4", "name": "It's done.mp4", "folder": "Bob's clips"})
        check("names with apostrophes work", len(drive()) == 5 and drive()[4]["versions"] == 2, drive())
        use("drive_save", {"path": str(video), "name": "x.mp4"}, second); use("drive_save", {"path": str(video), "name": "y.mp4"}, second)
        check("a project keeps one folder", len(row("Second")) == 1, drive())

        main, web = row("Unbound")[0]["id"], row("Website")[0]["id"]
        twin = make("Website"); use("drive_save", {"path": "demo.mp4", "name": "twin.mp4"}, chat=twin)
        check("another channel with the same name gets its own folder", row("twin.mp4")[0]["parentId"] == row("Website 2")[0]["id"], drive())
        small = project / "Report.pdf"; small.write_text("one")
        def save(name): (project / name).write_text("x"); return use("drive_save", {"path": name})
        edit(web, title="Client site"); edit(main, title="My files"); state = save("renamed.txt")
        check("it follows renamed folders", row("renamed.txt")[0]["parentId"] == web and "Client site" in said(state) and rpc("getFolder", {"owner": top[project]})["name"] == "Client site", state)
        edit(web, parentId="elsewhere"); save("moved.txt"); check("and a moved one", row("moved.txt")[0]["parentId"] == web and len(row("Client site")) == 1)

        edit(web, trashed=True); state = use("drive_save", {"path": "Report.pdf"}); before = len(drive())
        lost = rpc("getFolder", {"owner": top[project]})
        check("a folder in the trash is asked about, not replaced", "in the trash" in said(state) and "Ask the owner" in said(state) and state["metadata"]["unboundDrive"]["action"] == "waiting" and lost["state"] == "lost" and lost["inTrash"] and not row("Report.pdf"), (state, lost))
        small.unlink(); edit(web, trashed=False); state = save("restored.txt")
        check("restoring it is enough", row("restored.txt")[0]["parentId"] == web, state)
        with_id = json.loads((root / "drive/index.json").read_text()); (root / "drive/index.json").write_text(json.dumps([item for item in with_id if item["id"] != web] + [{"id": "other", "title": "Client site", "parentId": "elsewhere", "mimeType": FOLDER}]))
        state = save("deleted.txt"); check("a deleted folder offers the ones with its name", "ID other" in said(state) and not row("deleted.txt"), state)
        state = use("drive_folder", {"folder_id": "other"})
        check("the owner's choice sends everything that waited, even deleted files", row("deleted.txt") and row("Report.pdf") and row("Report.pdf")[0]["parentId"] == "other" and rpc("status")["waiting"] == 0, (state, rpc("status")))

        def report(month): (project / month).mkdir(exist_ok=True); (project / month / "monthly.pdf").write_text(month); return use("drive_save", {"path": month + "/monthly.pdf"})
        def contents(title): return sorted((root / "drive" / item["id"]).read_text() for item in drive() if item["title"].startswith(title))
        report("January"); first_call = len(cli_calls()); state = report("February")
        lookups = [call["flags"].get("query") for call in cli_calls()[first_call:] if call["command"] == "search_files"]
        check("one exact hit is enough to choose the next numbered name",
              sum(query.startswith("title = 'monthly.pdf'") for query in lookups) == 1, lookups)
        first_call = len(cli_calls()); report("February")
        revision = cli_calls()[first_call:]
        target_checks = [call for call in revision if call["command"] == "get_file_metadata"
                         and call["flags"]["fileId"] == row("monthly 2.pdf")[0]["id"]]
        check("a revision checks its target once before and once after the upload", len(target_checks) == 2, len(target_checks))
        check("another file with the same name gets its own", contents("monthly") == ["February", "January"] and row("monthly 2.pdf")[0]["versions"] == 2 and "monthly 2.pdf" in said(state) and row("monthly.pdf")[0]["id"] in said(state), (state, drive()))
        offline.write_text(""); report("March"); report("April"); check("and both wait while Drive can't be reached", rpc("status")["waiting"] == 2, rpc("status"))
        time.sleep(2.2); offline.unlink(); rpc("setFolder", {"owner": top[project], "id": "other"})
        check("and both arrive", until(lambda: rpc("status")["waiting"] == 0) and contents("monthly") == ["April", "February", "January", "March"], drive())

        offline.write_text(""); (project / "late.txt").write_text("1"); state = use("drive_save", {"path": "late.txt"}); (project / "late.txt").write_text("22"); use("drive_save", {"path": "late.txt"})
        check("a file waits while Drive can't be reached", "is kept safely" in said(state) and rpc("status")["waiting"] == 1, (state, rpc("status")))
        kept = state["metadata"]["unboundDrive"]["waiting"]; check("a newer copy replaces the waiting one", rpc("outcome", {"id": kept})["state"] == "gone")
        check("no folder is given up while offline", rpc("getFolder", {"owner": top[project]}).get("kind") == "offline", rpc("getFolder", {"owner": top[project]}))
        time.sleep(2.2); offline.unlink(); rpc("setFolder", {"owner": top[project], "id": "other"})
        check("it goes out by itself later", until(lambda: rpc("status")["waiting"] == 0) and (root / "drive" / row("late.txt")[0]["id"]).read_text() == "22", (rpc("status"), drive()))

        time.sleep(2.2); renewed = len(google.grants); google.broken = True; stale = root / "drive/stale"; stale.write_text(""); (project / "renew.txt").write_text("1"); state = use("drive_save", {"path": "renew.txt"}); google.broken = False; stale.unlink()
        check("a file waits when the sign-in can't be renewed", "is kept safely" in said(state) and len(google.grants) == renewed, state)
        time.sleep(2.2); state = use("drive_save", {"path": "renew.txt", "name": "hour later.txt"})
        check("saving works after Google's access has run out", len(row("hour later.txt")) == 1 and len(google.grants) > renewed, state)
        listed = rpc("listFolders", {"parent": "main"}); check("the app can list folders", {"Second", "Website 2"} == {item["name"] for item in listed["folders"]} and listed["parent"]["id"] == main, listed)
        made = rpc("makeFolder", {"parent": "main", "name": "Made in the app"}); check("the app can make a folder in the main one", made["ok"] and row("Made in the app")[0]["parentId"] == main, made)
        new = rpc("makeFolder", {"parent": "root", "name": "Everything Unbound"})["folder"]; state = rpc("setFolder", {"owner": "main", "id": new["id"], "gather": True})
        check("a new main folder can take the others along", state["moved"] == 3 and row("Second")[0]["parentId"] == row("Everything Unbound")[0]["id"], state)
        use("drive_save", {"path": "demo.mp4", "name": "own.mp4", "folder_id": main}); check("any other folder can be used once", row("own.mp4")[0]["parentId"] == main)
        rpc("setSaveFinished", {"on": False}); check("saving without being asked can be turned off", rpc("status")["saveFinished"] is False)
        child = make("Child", parentID=top[project])
        if call("GET", f"/api/session/{child}")["data"].get("parentID"): use("drive_save", {"path": "demo.mp4", "name": "child.mp4"}, chat=child); check("an agent saves to its project's folder", row("child.mp4")[0]["parentId"] == "other")
        else: print("skip an agent's own conversation can't be made through the API")

        state = use("drive_open", {"file_id": saved["id"]}, second)
        check("a file is copied to the project unchanged", (second / "demo.mp4").exists() and (second / "demo.mp4").read_bytes() == video.read_bytes(), state)
        use("drive_open", {"file_id": saved["id"]}, second)
        check("an existing file is never replaced", (second / "demo 2.mp4").exists() and not list(second.glob(".drive-*")), sorted(item.name for item in second.iterdir()))
        transfer = root / "drive" / saved["id"]
        with transfer.open("r+b") as fixture: fixture.truncate(4_200_000_000)
        interrupted = root / "drive/interrupted"; interrupted.touch()
        state = use("drive_open", {"file_id": saved["id"]}, second)
        interrupted.unlink()
        with transfer.open("r+b") as fixture: fixture.truncate(video.stat().st_size)
        check("an interrupted multi-gigabyte transfer never publishes a short file even if the CLI exits successfully",
              "4200000000 bytes" in said(state) and "7 bytes" in said(state) and not (second / "demo 3.mp4").exists() and not list(second.glob(".drive-*")), state)
        with transfer.open("r+b") as fixture: fixture.truncate(9_000_000_000_000)
        calls = (root / "drive/calls.jsonl").read_text().count('"command":"download_file_content"')
        state = use("drive_open", {"file_id": saved["id"]}, second)
        check("a download that won't fit never starts",
              "enough free space" in said(state) and calls == (root / "drive/calls.jsonl").read_text().count('"command":"download_file_content"'), state)
        with transfer.open("r+b") as fixture: fixture.truncate(video.stat().st_size)
        edit(saved["id"], omitSize=True)
        state = use("drive_open", {"file_id": saved["id"]}, second)
        edit(saved["id"], omitSize=False)
        check("a file without a reported size still opens, but isn't called verified", "size couldn't be checked" in said(state) and (second / "demo 3.mp4").is_file(), state)
        check("a missing file gives Google's reason", "not found" in said(use("drive_open", {"file_id": "none"})))
        check("a folder isn't uploaded", "Zip it" in said(use("drive_save", {"path": "."})))

        gone = project / "gone.txt"
        def remove(**more): return said(use("drive_save", {"path": "gone.txt", "delete_here": True, **more}))
        gone.write_text("keep me"); text = said(use("drive_save", {"path": "gone.txt"})); check("a plain save leaves the server's copy", gone.exists() and "deleted" not in text, text)
        text = remove(); check("the server's copy goes once Drive's is identical", not gone.exists() and "is deleted" in text and (root / "drive" / row("gone.txt")[0]["id"]).read_text() == "keep me", text)
        gone.write_text("keep me"); damaged = root / "drive/damaged"; damaged.write_text(""); text = remove(); damaged.unlink()
        check("not when Drive's has the same size but other contents", gone.read_text() == "keep me" and "Drive's copy isn't the same" in text and "NOT deleted" in text, text)
        short = root / "drive/short"; short.write_text(""); text = remove(); short.unlink()
        check("a file that arrived incomplete isn't called saved", gone.exists() and "isn't confirmed" in text and "Saved" not in text, text)
        time.sleep(2.2); offline.write_text(""); text = remove(); offline.unlink(); check("not while the file only waits", gone.exists() and "NOT deleted" in text, text)
        huge = project / "huge.bin"
        with huge.open("wb") as fixture: fixture.truncate(9_000_000_000_000)
        held = rpc("status")["waiting"]; offline.touch()
        text = said(use("drive_save", {"path": "huge.bin", "delete_here": True}))
        offline.unlink()
        check("if the waiting copy won't fit, the owner hears the original reason and that the original was not queued",
              "can't be reached" in text and "not queued" in text and huge.is_file() and rpc("status")["waiting"] == held, text)
        huge.unlink()
        rpc("setFolder", {"owner": top[project], "id": "other"}); until(lambda: rpc("status")["waiting"] == 0)
        check("nor after it was sent later", gone.exists() and rpc("status")["waiting"] == 0)
        (project / "link.txt").symlink_to(gone); text = said(use("drive_save", {"path": "link.txt", "delete_here": True})); check("a link and its file both stay", gone.exists() and (project / "link.txt").is_symlink() and "NOT deleted" in text, text)
        (root / "real").mkdir(); (root / "real/inside.txt").write_text("x"); (project / "linked").symlink_to(root / "real"); text = said(use("drive_save", {"path": "linked/inside.txt", "delete_here": True})); check("nor through a linked folder", (root / "real/inside.txt").exists() and "NOT deleted" in text, text)
        for month in ("one", "two"): (project / "same.txt").write_text(month); use("drive_save", {"path": "same.txt", "delete_here": True})
        check("a new file on a deleted one's path doesn't push it out", contents("same") == ["one", "two"] and not (project / "same.txt").exists(), drive())
        subprocess.run(["git", "init", "-q", str(project)], check=True); subprocess.run(["git", "-C", str(project), "add", "gone.txt"], check=True)
        text = remove(); check("a file in Git stays", gone.exists() and "Git" in text, text)
        (project / "export.txt").write_text("x"); text = said(use("drive_save", {"path": "export.txt", "delete_here": True})); check("one that Git doesn't keep may go", not (project / "export.txt").exists(), text)
        check("nothing is left from comparing", not list((home / ".local/share/unbound/drive-check").iterdir()))

        inline_bytes = os.urandom(1_200_000)
        (root / "drive/gdoc1").write_bytes(b"%PDF-1.4 synthetic document")
        (root / "drive/preview1").write_bytes(inline_bytes)
        (root / "drive/avoiddoc").write_bytes(b"private")
        extra = [
            {"id": "gdoc1", "title": "Plan notes", "parentId": "root", "mimeType": "application/vnd.google-apps.document", "viewUrl": "https://docs.google.com/document/d/gdoc1/edit"},
            {"id": "preview1", "title": "big.txt", "parentId": "root", "mimeType": "text/plain", "viewUrl": "https://drive.google.com/file/d/preview1/view"},
            {"id": "gfold1", "title": "Shared folder", "parentId": "root", "mimeType": FOLDER},
            {"id": "gone1", "title": "Gone.txt", "parentId": "root", "mimeType": "text/plain", "trashed": True},
            {"id": "avoid1", "title": "Server backup", "parentId": "root", "mimeType": FOLDER},
            {"id": "avoiddoc", "title": "Inside backup", "parentId": "avoid1", "mimeType": "text/plain"},
        ]
        (root / "drive/index.json").write_text(json.dumps([*drive(), *extra]))
        doc = rpc("fileInfo", {"id": "gdoc1"})
        check("a Google document is offered as a PDF named for it",
              doc.get("ok") and doc.get("mimeType") == "application/pdf" and doc.get("name") == "Plan notes" and doc.get("filename") == "Plan notes.pdf" and doc.get("url") and doc.get("account"), doc)
        calls_before = len(cli_calls())
        started = rpc("fileStart", {"id": "gdoc1"})
        export_calls = [call["flags"] for call in cli_calls()[calls_before:] if call["command"] == "download_file_content"]
        check("a document preview exports it as a PDF", started.get("ok") and started.get("size") == len(b"%PDF-1.4 synthetic document")
              and export_calls and export_calls[-1].get("exportMimeType") == "application/pdf", (started, export_calls))
        first = rpc("fileChunk", {"token": started["token"], "offset": 0, "length": 10})
        rest = rpc("fileChunk", {"token": started["token"], "offset": 10, "length": 100})
        import base64 as _b64
        check("preview chunks return the exact bytes", first.get("ok") and rest.get("ok")
              and _b64.b64decode(first["base64"]) + _b64.b64decode(rest["base64"]) == b"%PDF-1.4 synthetic document", (first, rest))
        check("the server keeps a preview copy only while it is read",
              any((home / ".local/share/unbound/drive-inline").iterdir()) and rpc("fileFinish", {"token": started["token"]}).get("done")
              and not list((home / ".local/share/unbound/drive-inline").iterdir()))
        info = rpc("fileInfo", {"id": "preview1"})
        check("an ordinary file reports its size, type and address",
              info.get("ok") and info.get("size") == len(inline_bytes) and info.get("mimeType") == "text/plain"
              and info.get("url") == "https://drive.google.com/file/d/preview1/view", info)
        started = rpc("fileStart", {"id": "preview1"})
        chunks = []
        offset = 0
        while offset < len(inline_bytes):
            piece = rpc("fileChunk", {"token": started["token"], "offset": offset, "length": 1_048_576})
            chunks.append(_b64.b64decode(piece["base64"])); offset += piece["length"]
        check("a large file arrives in bounded chunks", b"".join(chunks) == inline_bytes and started["size"] == len(inline_bytes), offset)
        rpc("fileFinish", {"token": started["token"]})
        check("a preview copy is removed when it finishes", not list((home / ".local/share/unbound/drive-inline").iterdir()))
        folder = rpc("fileInfo", {"id": "gfold1"})
        check("a folder link says it is a folder", folder.get("ok") is False and folder.get("kind") == "folder" and "folder" in folder.get("message", ""), folder)
        closed = rpc("fileInfo", {"id": "avoiddoc"})
        check("a file in an off-limits folder stays closed", closed.get("ok") is False and closed.get("kind") == "closed" and "off limits" in closed.get("message", ""), closed)
        missing = rpc("fileInfo", {"id": "gone1"})
        check("a trashed file says it is gone", missing.get("ok") is False and missing.get("kind") == "missing" and "trash" in missing.get("message", ""), missing)
        expired = rpc("fileChunk", {"token": "inline-1-AAAAAA", "offset": 0, "length": 1})
        check("an expired preview asks to be opened again", expired.get("ok") is False and "ended" in expired.get("message", ""), expired)

        backup = rpc("makeFolder", {"parent": "root", "name": "Nightly"})["folder"]["id"]; (root / "drive/index.json").write_text(json.dumps([*drive(), {"id": "backup", "title": "Server backup", "parentId": "root", "mimeType": FOLDER}])); edit(backup, parentId="backup")
        count = len(drive()); held = [said(use("drive_save", {"path": "demo.mp4", "folder_id": backup})), said(use("drive_folder", {"folder_id": backup})), rpc("setFolder", {"owner": "main", "id": backup})["message"], rpc("makeFolder", {"parent": backup, "name": "x"})["message"]]
        edit(row("own.mp4")[0]["id"], parentId=backup); inside = row("own.mp4")[0]["id"]
        held += [said(use("drive_save", {"path": "demo.mp4", "replaces": inside})), said(use("drive_open", {"file_id": inside}))]
        check("the server's backup is off limits to every tool", all("off limits" in item for item in held) and len(drive()) == count and row("own.mp4")[0]["versions"] == 1, held)
        home_now = row("Second")[0]; edit(home_now["id"], parentId=backup); count = len(drive()); state = use("drive_save", {"path": "demo.mp4", "name": "strayed.mp4"}, second)
        check("a project folder moved into it by hand isn't used", "off limits" in said(state) and len(drive()) == count, state); edit(home_now["id"], parentId=home_now["parentId"])
        def google_tool(file): return said(use("execute", {"code": f'return await tools["google-drive"].trash_file({{ fileId: "{file}" }})'}))
        blocked, allowed = google_tool(inside), google_tool(saved["id"])
        check("and to Google's own tools", "off limits" in blocked and "Google did it" in allowed, (blocked, allowed, google.tools))
        use("drive_save", {"path": "demo.mp4", "name": "own.mp4", "folder_id": main}); use("drive_save", {"path": "demo.mp4", "name": "own.mp4", "folder_id": main})
        check("elsewhere, a file with the same name is never taken for this one", len(row("own.mp4")) == 3)

        careful = make("Careful", second, permissions=[{"action": "external_directory", "resource": "*", "effect": "ask"}])
        start("drive_save", {"path": str(video), "name": "asked.mp4"}, second, careful)
        asked = until(lambda: call("GET", f"/api/session/{careful}/permission", folder=second).get("data"))
        check("a file outside the project asks where the owner wants that, with always allow", asked and asked[0]["action"] == "external_directory" and asked[0].get("save") == [str(project / "*")] and not row("asked.mp4"), asked)
        replied = call("POST", f"/api/session/{careful}/permission/{asked[0]['id']}/reply", {"decision": "always"}, second) if asked else None; finish(careful, second)
        again = use("drive_save", {"path": str(small if small.exists() else project / "late.txt"), "name": "again.txt"}, second, careful)
        check("and always allow holds", len(row("asked.mp4")) == 1 and len(row("again.txt")) == 1, (replied, again))

        swapped = root / "swapped.txt"; swapped.write_text("approved"); doubtful = make("Doubtful", second, permissions=[{"action": "edit", "resource": "*", "effect": "ask"}])
        start("drive_save", {"path": str(swapped), "delete_here": True}, second, doubtful)
        asked = until(lambda: call("GET", f"/api/session/{doubtful}/permission", folder=second).get("data"))
        swapped.unlink(); swapped.write_text("replaced"); call("POST", f"/api/session/{doubtful}/permission/{asked[0]['id']}/reply", {"decision": "once"}, second)
        state = finish(doubtful, second); check("a file replaced while the owner is asked stays", asked[0]["action"] == "edit" and swapped.exists() and "NOT deleted" in said(state), (asked, state))

        calls = [json.loads(line) for line in (root / "drive/calls.jsonl").read_text().splitlines()]
        check("an expired sign-in renews itself", any(grant.get("grant_type") == "refresh_token" for grant in google.grants) and not calls[-1]["token"].startswith("token1-"), google.grants)
        check("Google's tool gets nothing else from the server", all(item.get("password") is None for item in calls))
        check("the find tools stay out of the direct list or load by name", {"drive_save", "drive_open"} <= set(google.tools), google.tools)
        partner, both = make("Partner", second), rpc("makeFolder", {"parent": "main", "name": "Shared by two"})["folder"]["id"]
        for owner in (top[second], partner): rpc("setFolder", {"owner": owner, "id": both})
        shared = root / "shared.pdf"
        for text, chat in (("first", top[second]), ("second", partner), ("third", partner)): shared.write_text(text); use("drive_save", {"path": str(shared)}, second, chat)
        check("two projects with one folder never replace each other's files, even from one path", contents("shared") == ["first", "third"], drive())
        account = call("GET", route)["data"]["connections"][0]["id"]; call("DELETE", f"/api/credential/{account}")
        check("disconnecting keeps the key", until(lambda: rpc("status")["state"] == "signIn"), rpc("status"))
        state = use("drive_save", {"path": "demo.mp4"}); check("and the file waits for the sign-in", "need to sign in" in said(state) and rpc("status")["waiting"] >= 1, state)
        def sign_in():
            attempt = call("POST", route + "/connect/oauth", {"methodID": method})["data"]; query = dict(urllib.parse.parse_qsl(urllib.parse.urlparse(attempt["url"]).query))
            call("POST", route + f"/connect/oauth/{attempt['attemptID']}/complete", {"code": query["redirect_uri"] + "?" + urllib.parse.urlencode({"code": "c", "state": query["state"], "iss": google.url + "/"})})
            return attempt, query
        other = root / "drive/account"; other.write_text(""); versions = lambda: sum(item.get("versions", 0) for item in drive()); count = versions()
        attempt, query = sign_in()
        check("a phone can bring Google's answer back itself", attempt.get("mode") == "auto" and attempt.get("paste") is True and query["redirect_uri"].startswith("http://127.0.0.1:"), attempt)
        check("a waiting file never goes to another account", until(lambda: "another Google account" in (rpc("status").get("reason") or "")) and versions() == count, rpc("status"))
        account = call("GET", route)["data"]["connections"][0]["id"]; call("DELETE", f"/api/credential/{account}"); other.unlink(); sign_in()
        check("and goes out after signing in to its own", until(lambda: rpc("status")["state"] == "connected" and rpc("status")["waiting"] == 0) and versions() == count + 1, rpc("status"))
        def sign_out(): call("DELETE", f"/api/credential/{call('GET', route)['data']['connections'][0]['id']}"); until(lambda: rpc("status")["state"] == "signIn")
        sign_out(); offline.write_text(""); sign_in(); until(lambda: rpc("status")["state"] == "connected"); (project / "whose.txt").write_text("x"); state = use("drive_save", {"path": "whose.txt"})
        sign_out(); other.write_text(""); offline.unlink(); sign_in()
        check("nor when Google couldn't say yet whose sign-in it was", until(lambda: "isn't certain" in (rpc("status").get("reason") or "")) and not row("whose.txt"), (state, rpc("status")))
        use("drive_save", {"path": "whose.txt"}); check("saving it again sends it", len(row("whose.txt")) == 1 and rpc("status")["waiting"] == 0, (rpc("status"), drive()))
        (project / "empty-fixture.bin").touch()
        check("an acknowledged zero-byte file still saves when the default size is omitted",
              "Saved empty-fixture.bin (0 bytes)" in said(use("drive_save", {"path": "empty-fixture.bin"})))
        def lose_reply(name):
            fixture = project / name; fixture.write_text("invented")
            marker = root / "drive/lost-reply"; marker.touch()
            try: return use("drive_save", {"path": name})["metadata"]["unboundDrive"]["waiting"]
            finally: marker.unlink()
        def round_finished(item, state):
            rpc("setFolder", {"owner": top[project], "id": "other"})
            return until(lambda: rpc("outcome", {"id": item})["state"] == state)
        def notice(filename):
            notes = call("GET", f"/api/session/{top[project]}/inbox")["data"]
            return any(note.get("payload", {}).get("description") == "Google Drive upload needs attention"
                       and f"Google Drive: {filename}." in note["payload"]["text"]
                       and "may already be in Google Drive" in note["payload"]["text"] for note in notes)
        accepted = lose_reply("recover-found.bin")
        check("a name, size and time match after a lost reply is held, not counted as saved",
              round_finished(accepted, "held") and len(row("recover-found.bin")) == 1)
        rpc("resolveUpload", {"id": accepted, "decision": "discard"})
        missing = lose_reply("recover-absent.bin")
        check("a complete negative check lets the file go out once",
              round_finished(missing, "saved") and len(row("recover-absent.bin")) == 1)
        for month, content in (("jan", "january!"), ("feb", "february")):
            (project / month).mkdir(exist_ok=True); (project / month / "report.pdf").write_text(content)
        lost = root / "drive/lost-reply"; lost.touch()
        january = use("drive_save", {"path": "jan/report.pdf"})["metadata"]["unboundDrive"]["waiting"]
        lost.unlink()
        february = use("drive_save", {"path": "feb/report.pdf"})["metadata"]["unboundDrive"]["id"]
        check("January cannot claim February's newly saved file of the same name and size",
              round_finished(january, "held") and row("report.pdf")[0]["id"] == february)
        retry = rpc("resolveUpload", {"id": january, "decision": "retry"})
        check("the owner's Retry sends January as its own file without changing February's file",
              retry["state"] == "waiting" and until(lambda: rpc("outcome", {"id": january})["state"] == "saved")
              and len(row("report 2.pdf")) == 1 and (root / "drive" / row("report 2.pdf")[0]["id"]).read_text() == "january!"
              and row("report.pdf")[0]["id"] == february and (root / "drive" / february).read_text() == "february")
        for filename in ("queued-short.bin", "queued-trash.bin"):
            (project / filename).write_text("invented")
            offline.touch()
            queued = use("drive_save", {"path": filename})["metadata"]["unboundDrive"]["waiting"]
            offline.unlink()
            check(f"{filename} has a held card and warning, not an indefinite wait",
                  round_finished(queued, "held") and rpc("status")["held"] == 1 and until(lambda: notice(filename)))
            rpc("resolveUpload", {"id": queued, "decision": "discard"})
        held = lose_reply("recover-only-copy.bin")
        (project / "recover-only-copy.bin").unlink()
        check("a name and size match does not discard the only known full local copy",
              round_finished(held, "held") and rpc("status")["held"] == 1)
        check("the original conversation receives the held warning",
              until(lambda: notice("recover-only-copy.bin")))
        check("discard removes only the waiting copy",
              rpc("resolveUpload", {"id": held, "decision": "discard"})["state"] == "discarded" and len(row("recover-only-copy.bin")) == 1)
        # MARK: Request budget while draining the waiting queue
        budget_dir = root / "Budgets"; budget_dir.mkdir(); top[budget_dir] = make("Budgets", budget_dir)
        trigger_dir = root / "Trigger"; trigger_dir.mkdir(); top[trigger_dir] = make("Trigger", trigger_dir)
        until(lambda: (rpc("status", folder=budget_dir) or {}).get("state") == "connected" and (rpc("status", folder=trigger_dir) or {}).get("state") == "connected")
        (budget_dir / "budget-warm.txt").write_text("warm"); use("drive_save", {"path": "budget-warm.txt"}, budget_dir)
        (trigger_dir / "trigger-warm.txt").write_text("warm"); use("drive_save", {"path": "trigger-warm.txt"}, trigger_dir)
        trigger_folder = rpc("getFolder", {"owner": top[trigger_dir]}, trigger_dir)["id"]
        def budget_overhead():
            a = len(cli_calls()); rpc("setFolder", {"owner": top[trigger_dir], "id": trigger_folder}); time.sleep(.3); return len(cli_calls()) - a
        def budget_trigger(ready, seconds=30):
            a = len(cli_calls()); rpc("setFolder", {"owner": top[trigger_dir], "id": trigger_folder})
            until(ready, seconds); time.sleep(.4); return len(cli_calls()) - a
        def budget_queue(entries):
            if offline.exists(): offline.unlink()
            offline.touch()
            try:
                for entry in entries:
                    path, extra = entry if isinstance(entry, tuple) else (entry, {})
                    (budget_dir / path).write_text("budget " + path)
                    use("drive_save", {"path": path, **extra}, budget_dir)
            finally:
                if offline.exists(): offline.unlink()
        overhead = budget_overhead()
        check("the budget test can count one draining round", overhead > 0, overhead)
        budget_queue(["budget-one.txt"])
        n = budget_trigger(lambda: rpc("status")["waiting"] == 0) - overhead
        check("one new file has at most four requests including the first ancestry check", n <= 4 and len(row("budget-one.txt")) == 1, n)
        (budget_dir / "budget-warm.txt").write_text("warm again")
        offline.touch(); use("drive_save", {"path": "budget-warm.txt"}, budget_dir); offline.unlink()
        n = budget_trigger(lambda: rpc("status")["waiting"] == 0) - overhead
        check("a repeat save has at most five requests including the first ancestry check, and adds one version",
              n <= 5 and len(row("budget-warm.txt")) == 1 and row("budget-warm.txt")[0]["versions"] == 2, (n, row("budget-warm.txt")))
        budget_queue([("budget-other.txt", {"name": "budget-warm.txt"})])
        n = budget_trigger(lambda: rpc("status")["waiting"] == 0) - overhead
        check("a taken name gets a numbered name of its own", n <= 5 and len(row("budget-warm 2.txt")) == 1 and len(row("budget-warm.txt")) == 1, n)
        budget_queue([(f"budget-ev-{i:02d}.txt", {"folder": "Evidence"}) for i in range(50)])
        n = budget_trigger(lambda: rpc("status")["waiting"] == 0, 60) - overhead
        check("50 files in one folder cost at most 3 requests each while the queue drains",
              n <= 60 and len([item for item in drive() if item["title"].startswith("budget-ev-")]) == 50, n)
        big_list = root / "drive/long-list"
        budget_queue([f"big-folder-{i:02d}.txt" for i in range(6)])
        big_list.touch()
        first_call = len(cli_calls())
        budget_trigger(lambda: rpc("status")["waiting"] == 0, 12)
        big_list.unlink()
        listings = [call["flags"]["query"] for call in cli_calls()[first_call:] if call["command"] == "search_files"]
        check("an incomplete bulk listing spends at most six calls, then falls back to exact names",
              len([q for q in listings if "mimeType != " in q and "title = " not in q]) == 6
              and all(len(row(f"big-folder-{i:02d}.txt")) == 1 for i in range(6)), len(listings))
        (budget_dir / "now").mkdir(); (budget_dir / "later").mkdir()
        pause = root / "drive/pause-drain"
        paused = root / "drive/drain-paused"
        budget_queue([("pause-drain.txt", {"folder": "Overlap"}),
                      ("later/concurrent.txt", {"name": "overlap.txt", "folder": "Overlap"}),
                      *[(f"overlap-{i}.txt", {"folder": "Overlap"}) for i in range(4)]])
        pause.touch()
        try:
            rpc("setFolder", {"owner": top[trigger_dir], "id": trigger_folder})
            if not until(paused.exists, 5): raise RuntimeError("The fixture did not pause an active bulk drain")
            overlap_folder = row("Overlap")[0]["id"]
            check("the paused drain has a completed bulk name lookup",
                  any(call["command"] == "search_files" and call["flags"].get("query") ==
                      f"parentId = '{overlap_folder}' and mimeType != '{FOLDER}'" for call in cli_calls()))
            (budget_dir / "now/concurrent.txt").write_text("immediate")
            state = use("drive_save", {"path": "now/concurrent.txt", "name": "overlap.txt", "folder": "Overlap"}, budget_dir)
            check("an immediate save succeeds while a bulk drain is paused",
                  state.get("metadata", {}).get("unboundDrive", {}).get("action") == "saved", state)
        finally: pause.unlink(missing_ok=True)
        check("a drain numbers the queued name after an immediate save claims it",
              until(lambda: rpc("status")["waiting"] == 0) and len(row("overlap.txt")) == 1 and len(row("overlap 2.txt")) == 1,
              (len(row("overlap.txt")), len(row("overlap 2.txt"))))
        offline.touch(); (budget_dir / "recover-budget.bin").write_text("lost")
        lost_state = use("drive_save", {"path": "recover-budget.bin"}, budget_dir); offline.unlink()
        lost_id = lost_state["metadata"]["unboundDrive"]["waiting"]
        lost_marker = root / "drive/lost-reply"; lost_marker.touch()
        r1 = budget_trigger(lambda: len(row("recover-budget.bin")) == 1 and rpc("status")["waiting"] == 1) - overhead
        lost_marker.unlink()
        r2 = budget_trigger(lambda: rpc("outcome", {"id": lost_id})["state"] == "held") - overhead
        check("a lost reply is checked once, held, and not duplicated",
              r1 + r2 <= 5 and len(row("recover-budget.bin")) == 1 and rpc("outcome", {"id": lost_id})["state"] == "held", (r1, r2))
        rpc("resolveUpload", {"id": lost_id, "decision": "discard"})
        doomed_dir = root / "DoomedBudget"; doomed_dir.mkdir(); top[doomed_dir] = make("DoomedBudget", doomed_dir)
        until(lambda: (rpc("status", folder=doomed_dir) or {}).get("state") == "connected")
        (doomed_dir / "warm.txt").write_text("x"); use("drive_save", {"path": "warm.txt"}, doomed_dir)
        doomed_folder = row("DoomedBudget")[0]["id"]
        offline.touch(); (doomed_dir / "gone-budget.txt").write_text("gone")
        doomed_state = use("drive_save", {"path": "gone-budget.txt"}, doomed_dir); offline.unlink()
        doomed_wait = doomed_state["metadata"]["unboundDrive"]["waiting"]
        rows_now = drive(); removed = [item for item in rows_now if item["id"] == doomed_folder or item.get("parentId") == doomed_folder]
        (root / "drive/index.json").write_text(json.dumps([item for item in rows_now if item not in removed]))
        n = budget_trigger(lambda: rpc("outcome", {"id": doomed_wait})["state"] == "waiting"
                           and "deleted" in (rpc("outcome", {"id": doomed_wait}).get("reason") or "")) - overhead
        check("a deleted folder is asked about, not replaced",
              n <= 3 and len(row("gone-budget.txt")) == 0 and "deleted" in (rpc("outcome", {"id": doomed_wait}).get("reason") or ""),
              (n, rpc("outcome", {"id": doomed_wait})))
        (root / "drive/index.json").write_text(json.dumps([*drive(), *removed])); time.sleep(.2)
        budget_trigger(lambda: rpc("status")["waiting"] == 0)
        offline.touch()
        for i in range(5):
            (budget_dir / f"budget-r{i}.txt").write_text(f"r{i}"); use("drive_save", {"path": f"budget-r{i}.txt"}, budget_dir)
        offline.unlink()
        rate_marker = root / "drive/rate-after"; rate_marker.write_text("2")
        r1 = budget_trigger(lambda: rpc("status")["waiting"] == 3, 20) - overhead
        first_rows = [len(row(f"budget-r{i}.txt")) for i in range(5)]
        rate_marker.write_text("999")
        r2 = budget_trigger(lambda: rpc("status")["waiting"] == 0, 30) - overhead
        final_rows = [len(row(f"budget-r{i}.txt")) for i in range(5)]
        check("a refusal midway stops the round and resumes without duplicates",
              r1 + r2 <= 20 and first_rows == [1, 1, 0, 0, 0] and final_rows == [1, 1, 1, 1, 1],
              (r1, r2, first_rows, final_rows))
        rate_marker.unlink()
        if sys.platform.startswith("linux"):
            stalled = project / "stall.bin"; stalled.write_text("invented")
            text = said(use("drive_save", {"path": "stall.bin"}))
            check("a stalled CLI upload returns and is queued for a check before resending",
                  "stopped making progress" in text and "will check before sending" in text and stalled.read_text() == "invented", text)
        uploads = [call["flags"] for call in cli_calls() if call["command"] in ("create_file", "upload_file_revision")]
        demo = [flags for flags in uploads if flags.get("filePath") == str(video)]
        check("large uploads and revisions request 16 MiB chunks", bool(demo) and all(flags.get("uploadChunkSize") == "16777216" for flags in demo))
        check("small uploads leave the chunk size alone",
              any(flags.get("title") == "restored.txt" and "uploadChunkSize" not in flags for flags in uploads))
        daily = root / "drive/daily-quota"; daily.touch()
        first = len(cli_calls()); save("quota-1.txt")
        reached = len(cli_calls())
        second_save = save("quota-2.txt")
        check("the next save queues without sending another request after a daily quota refusal",
              reached == first + 1 and len(cli_calls()) == reached
              and second_save.get("metadata", {}).get("unboundDrive", {}).get("action") == "waiting"
              and "daily free requests" in said(second_save),
              (first, reached, len(cli_calls())))
    finally:
        process.terminate(); process.wait(10)
        if check.failed: print((root / "out").read_text()[-3000:])


def _up(port):
    try: socket.create_connection(("127.0.0.1", port), 1).close(); return True
    except OSError: return False


def main():
    parser = argparse.ArgumentParser(description=__doc__); parser.add_argument("--opencode", required=True); options = parser.parse_args()
    with tempfile.TemporaryDirectory() as root: scenario(options.opencode, Path(root).resolve())
    sys.exit(bool(check.failed))


main()
