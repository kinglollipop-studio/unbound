#!/usr/bin/env python3
"""Runs the plugin on stock OpenCode 2.6.7 with a pretend X and a scripted model. It makes no outside requests."""
import argparse, base64, http.server, json, os, socket, subprocess, sys, tempfile, threading, time, urllib.error, urllib.parse, urllib.request
from pathlib import Path
from uuid import uuid4

HERE = Path(__file__).resolve().parent
EPOCH = 1288834974657


def post_id(ago): return str((int((time.time() - ago) * 1000) - EPOCH) << 22)


def check(name, passed, detail=None):
    print(("ok   " if passed else "FAIL ") + name + ("" if passed else f": {detail}")); check.failed += not passed
check.failed = 0


def until(read, seconds=20):
    end = time.time() + seconds
    while time.time() < end:
        if value := read(): return value
        time.sleep(.2)
    return read()


class X(http.server.ThreadingHTTPServer):
    """X's API and MCP server, and the model."""
    daemon_threads = True
    def handle_error(self, *_): pass
    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server_port}"; self.plan, self.tools, self.asked, self.mcp, self.minted, self.posts, self.status, self.count = None, [], [], [], 0, [], 200, {"total_post_count": 70}
        threading.Thread(target=self.serve_forever, daemon=True).start()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *_): pass
    def answer(self, body, status=200, kind="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status); self.send_header("content-type", kind); self.send_header("content-length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_DELETE(self): self.answer({})
    def do_GET(self):
        owner = self.server; url = urllib.parse.urlparse(self.path); query = dict(urllib.parse.parse_qsl(url.query))
        if not url.path.startswith("/2/"): return self.answer({}, 405)
        owner.asked.append((url.path, query))
        if self.headers.get("authorization") not in ("Bearer good", "Bearer minted"): return self.answer({"detail": "Unauthorized"}, 401)
        if owner.status != 200: return self.answer({"detail": "slow down"}, owner.status)
        if query["query"] == "((": return self.answer({"errors": [{"message": "Bad parentheses"}]}, 400)
        if url.path.endswith("counts/recent"): return self.answer({"data": [], "meta": owner.count})
        new = [item for item in owner.posts if int(item["id"]) > int(query.get("since_id", 0))]; page = new[:int(query["max_results"])]
        self.answer({**({"data": page} if page else {}), "meta": {"result_count": len(page), **({"newest_id": page[0]["id"]} if page else {}), **({"next_token": "n"} if len(new) > len(page) else {})}})
    def do_POST(self):
        owner = self.server; body = self.rfile.read(int(self.headers.get("content-length", 0)))
        if self.path == "/oauth2/token":
            owner.minted += 1
            return self.answer({"token_type": "bearer", "access_token": "minted"} if self.headers["authorization"] == "Basic " + base64.b64encode(b"appkey:appsecret").decode() else {}, 200)
        data = json.loads(body)
        if self.path.startswith("/mcp"):
            if self.headers.get("authorization") not in ("Bearer good", "Bearer minted"): return self.answer({}, 401)
            if "id" not in data: return self.answer(b"", 202)
            if data["method"] == "tools/call": owner.mcp.append((self.path, data["params"]["arguments"]))
            schema = {"type": "object", "properties": {"query": {"type": "string"}, "max_results": {"type": "integer", "minimum": 5, "maximum": 100}}}
            found = {"data": [{"id": "77", "text": "from X"}], "includes": {"users": [{"id": "8", "username": "someone"}]}}
            result = {"initialize": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "xmcp", "version": "1"}},
                      "tools/list": {"tools": [{"name": "search_posts_all", "description": "Search", "inputSchema": schema}]},
                      "tools/call": {"content": [{"type": "text", "text": json.dumps(found)}]}}.get(data["method"])
            return self.answer({"jsonrpc": "2.0", "id": data["id"], **({"result": result} if result else {"error": {"code": -32601, "message": "no"}})})
        tools = [tool["function"]["name"] for tool in data.get("tools", [])]
        if tools: owner.tools = tools
        # OpenCode adds its own message after a tool result when the tools changed meanwhile.
        last = next(row for row in reversed(data["messages"]) if not (row["role"] == "user" and "<system-update>" in str(row["content"])))
        call = owner.plan if tools and last["role"] != "tool" else None
        delta = {"tool_calls": [{"index": 0, "id": "call" + uuid4().hex[:8], "type": "function", "function": {"name": call[0], "arguments": json.dumps(call[1])}}]} if call else {"content": "Done"}
        chunks = [{"index": 0, "delta": {"role": "assistant", **delta}, "finish_reason": None}, {"index": 0, "delta": {}, "finish_reason": "tool_calls" if call else "stop"}]
        self.answer(("".join("data: " + json.dumps({"id": "x", "object": "chat.completion.chunk", "model": "m", "choices": [chunk]}) + "\n\n" for chunk in chunks) + "data: [DONE]\n\n").encode(), kind="text/event-stream")


def scenario(opencode, root, full):
    x = X(); project, second, home = root / "Project", root / "Second", root / "home"
    for folder in (project, second, home / ".config/opencode"): folder.mkdir(parents=True)
    (home / ".config/opencode/opencode.json").write_text(json.dumps({
        "autoupdate": False, "model": "fixture/m", "permissions": [{"action": "*", "resource": "*", "effect": "allow"}], "experimental": {"full_codemode": full},
        "providers": {"fixture": {"package": "@opencode/ai/providers/openai-compatible", "settings": {"baseURL": x.url + "/v1", "apiKey": "f"}, "models": {"m": {"name": "m", "capabilities": {"tools": True}, "limit": {"context": 200000, "output": 8000}}}}},
        "plugins": [{"package": HERE.as_uri(), "options": {"address": x.url}}]}))
    with socket.socket() as probe: probe.bind(("127.0.0.1", 0)); port = probe.getsockname()[1]
    env = {"PATH": os.environ["PATH"], "HOME": str(home), "OPENCODE_SERVER_PASSWORD": "f", "OPENCODE_PASSWORD": "f", "NO_PROXY": "127.0.0.1", "OPENCODE_DISABLE_MODELS_FETCH": "1", "OPENCODE_DISABLE_AUTOUPDATE": "1"}
    out = open(root / "out", "w"); process = None

    def boot():
        nonlocal process
        process = subprocess.Popen([opencode, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=project, env=env, stdout=out, stderr=out)
        until(lambda: _up(port)); until(lambda: isinstance(call("GET", "/api/integration/x-api").get("data"), dict))
    def call(method, path, body=None, folder=project):
        request = urllib.request.Request(f"http://127.0.0.1:{port}{path}?" + urllib.parse.urlencode({"location[directory]": str(folder)}), method=method, data=None if body is None else json.dumps(body).encode(),
                                         headers={"authorization": "Basic " + base64.b64encode(b"opencode:f").decode(), "content-type": "application/json"})
        try: raw = urllib.request.urlopen(request, timeout=15).read()
        except urllib.error.HTTPError as error: return {"status": error.code, "body": error.read()[:600].decode()}
        return json.loads(raw) if raw else {}
    def make(folder=project): return call("POST", "/api/session", {"title": "Chat", "location": {"directory": str(folder)}}, folder)["data"]["id"]
    def start(tool, value, chat, folder=project):
        x.plan = (tool, value); call("POST", f"/api/session/{chat}/prompt", {"text": "go", "id": "msg_" + uuid4().hex, "files": []}, folder)
    def finish(chat, folder=project):
        call("POST", f"/api/experimental/session/{chat}/wait", folder=folder)
        rows = call("GET", f"/api/session/{chat}/message", folder=folder)["data"]
        states = {part["id"]: part["state"] for row in rows for part in row.get("content", []) if isinstance(part, dict) and part.get("type") == "tool"}
        return next((state for name, state in states.items() if name not in seen and not seen.add(name)), {})
    def run(code, folder=project):
        chat = chats[folder]; start("execute", {"code": code}, chat, folder); state = finish(chat, folder)
        text = "".join(part.get("text", "") for part in state.get("content") or [] if isinstance(part, dict)) or json.dumps(state)
        try: return json.loads(text)
        except ValueError: return text
    def new(search="from:someone", since=None, folder=project): return run(f"return await tools.x_new_posts({json.dumps({'search': search, **({'since_id': since} if since else {})})})", folder)
    def answer(chat, value):
        form = until(lambda: call("GET", f"/api/session/{chat}/form").get("data"))
        return form[0], call("POST", f"/api/session/{chat}/form/{form[0]['id']}/reply", {"answer": value})
    def server(folder=project): return next((item for item in call("GET", "/api/mcp", folder=folder)["data"] if item["name"] == "x-api"), None)
    def connected(folder=project): return (server(folder) or {}).get("status", {}).get("status") == "connected"
    seen = set()

    try:
        boot(); chats = {project: make(), second: make(second)}
        check("nothing is asked of X without a key", server() is None and not x.asked and not x.minted, server())
        check("a check says that X isn't connected", "isn't connected" in str(new()))
        method = call("GET", "/api/integration/x-api")["data"]
        check("the app's own page for keys can connect it", method["name"] == "X" and method["methods"][0]["type"] == "key", method)

        start("x_settings", {}, chats[project]); form, reply = answer(chats[project], {"limit": 1}); state = finish(chats[project])
        check("the form sets the limit, never asks for the key, and says where it goes", [item["key"] for item in form["fields"]] == ["limit"] and "$1.00 a month" in json.dumps(state) and "Settings, Connections" in json.dumps(state), (form, reply, state))
        call("POST", "/api/integration/x-api/connect/key", {"key": "good"})
        check("the key isn't in the conversation", '"good"' not in json.dumps(call("GET", f"/api/session/{chats[project]}/message")))
        check("X's own server is there in every folder", until(lambda: connected() and connected(second)), (server(), server(second)))

        x.status = 429; busy = new(); x.status = 200
        check("a first call that fails sets no mark, so the cost is still named later", busy["status"] == "unavailable" and "newest_id" not in busy, busy)
        x.count = {"total_tweet_count": 7}; older = new(); x.count = {}; unknown = new(); x.count = {"total_post_count": 70}
        check("the cost is read under either name, or unknown", older["week"] == 7 and older["monthly_cost"] == "$0.15" and unknown["monthly_cost"] == "unknown" and "week" not in unknown, (older, unknown))
        first = new(); mark = first["newest_id"]
        check("the first call reads no posts and names the cost", first["status"] == "started" and first["posts"] == [] and first["week"] == 70 and first["monthly_cost"] == "$1.50" and x.asked[-1][0] == "/2/tweets/counts/recent", first)
        quiet = new(since=mark); check("nothing new", quiet["status"] == "ok" and quiet["posts"] == [] and int(quiet["newest_id"]) >= int(mark), quiet)
        x.posts = [{"id": post_id(ago), "text": f"post {ago} " + "x" * 600} for ago in range(1, 4)]
        found = new(since=mark)
        check("new posts come oldest first, and short", [item["text"][:6] for item in found["posts"]] == ["post 3", "post 2", "post 1"] and found["newest_id"] == x.posts[0]["id"] and not found["skipped"] and len(json.dumps(found)) < 8000, found)
        check("they aren't read again", new(since=found["newest_id"])["posts"] == [] and x.asked[-1][1]["since_id"] == found["newest_id"], x.asked[-1])
        x.posts = [{"id": post_id(ago / 10), "text": "y" * 600} for ago in range(1, 40)]
        many = new(since=mark); check("a flood is cut off and said so", len(many["posts"]) == 15 and many["skipped"] and len(json.dumps(many)) < 8000, len(json.dumps(many)))
        stale = new(since=post_id(9 * 86400)); check("an old mark still works", stale["status"] == "ok" and stale["skipped"] and "start_time" in x.asked[-1][1] and "since_id" not in x.asked[-1][1], (stale, x.asked[-1]))
        check("a wrong search says why", "Bad parentheses" in str(new("((")))
        x.status = 429; busy = new(since=mark); x.status = 200
        check("a busy X isn't an error", busy["status"] == "unavailable" and busy["newest_id"] == mark, busy)

        reply = run('return await tools["x-api"].search_posts_all({ query: "a" })')
        check("X's own tools work, read-only and with a small page", "from X" in json.dumps(reply) and x.mcp[-1] == ("/mcp?read_only=true", {"query": "a", "max_results": 10}), (reply, x.mcp))
        before = len(x.mcp); refused = run('return await tools["x-api"].search_posts_all({ query: "a", max_results: 100 })', second)
        check("a call that could pass the limit isn't made, in any folder", "monthly limit" in str(refused) and len(x.mcp) == before, refused)

        start("x_settings", {}, chats[project]); form, _ = answer(chats[project], {"limit": 0.1}); finish(chats[project])
        spent = form["fields"][0]["description"]
        # 3 counts, 3 + 15 posts, 1 post and 1 person from X's own server; the old mark returned the same 15.
        check("the form shows what was spent", "$0.12 is used" in spent, spent)
        asked = len(x.asked); capped = new(since=mark); again = new(since=mark)
        check("a check over the limit stops without an error", capped["status"] == "limit_reached" and capped["newest_id"] == mark and capped["since"] == again["since"] and len(x.asked) == asked, (capped, again))

        process.terminate(); process.wait(10); boot(); until(connected)
        check("the limit and the key outlive a restart", new(since=mark)["status"] == "limit_reached" and connected(), server())

        start("x_settings", {}, chats[project]); answer(chats[project], {"limit": 50}); finish(chats[project])
        call("POST", "/api/integration/x-api/connect/key", {"key": "appkey:appsecret"})
        check("an app's key and secret work too, asked for once", until(lambda: x.minted == 1) and until(connected) and new(since=mark)["status"] == "ok" and x.minted == 1, (x.minted, server()))
        # The way a shared check runs: OpenCode's own schedule, a script, no model.
        code = 'const r = await tools.x_new_posts({ search: "from:a", since_id: state?.newest_id }); return { state: { newest_id: r.newest_id, seen: r.posts.length } }'
        made = call("POST", "/api/experimental/automation", {"sessionID": chats[project], "name": "X", "trigger": {"type": "cron", "cron": "0 3 1 1 *"}, "action": {"type": "code", "code": code}}).get("data", {})
        def fire():
            count = len(x.asked); call("POST", f"/api/experimental/automation/{made.get('id')}/run"); until(lambda: len(x.asked) > count); time.sleep(1); return x.asked[-1]
        x.posts = []; one = fire(); x.posts = [{"id": post_id(0), "text": "new"}]; two = fire(); three = fire()
        check("a schedule marks its start, then reads only what is new", one[0].endswith("counts/recent") and two[0].endswith("search/recent") and three[1].get("since_id") == x.posts[0]["id"], (made, one, two, three))

        call("POST", "/api/integration/x-api/connect/key", {"key": "wrong"})
        check("a wrong key is named", until(lambda: "didn't accept the key" in str(new(since=mark))), new(since=mark))

        call("POST", "/api/integration/x-api/connect/key", {"key": "appkey\nmistyped"}); start("x_settings", {}, chats[project]); answer(chats[project], {"limit": 1}); state = finish(chats[project])
        check("a mistyped secret is reported", "didn't accept the key" in json.dumps(state), state)
        call("POST", "/api/integration/x-api/connect/key", {"key": "appkey\nappsecret"})
        start("x_settings", {}, chats[project]); answer(chats[project], {"limit": 1}); state = finish(chats[project])
        check("a key and secret pasted as two lines work", "$1.00 a month" in json.dumps(state) and "accept" not in json.dumps(state), state)
        check("and connects X", until(connected), server())
        for row in call("GET", "/api/integration/x-api")["data"]["connections"]: call("DELETE", f"/api/credential/{row['id']}")
        check("removing the key disconnects X", until(lambda: "isn't connected" in str(new(since=mark))), new(since=mark))
    finally:
        process.terminate(); process.wait(10)
        if check.failed: print((root / "out").read_text()[-3000:])


def _up(port):
    try: socket.create_connection(("127.0.0.1", port), 1).close(); return True
    except OSError: return False


def main():
    parser = argparse.ArgumentParser(description=__doc__); parser.add_argument("--opencode", required=True); parser.add_argument("--mode", choices=["standard", "full"]); options = parser.parse_args()
    if options.mode:
        with tempfile.TemporaryDirectory() as root: scenario(options.opencode, Path(root).resolve(), options.mode == "full")
        sys.exit(bool(check.failed))
    runs = [(mode, subprocess.Popen([sys.executable, "-B", __file__, "--opencode", options.opencode, "--mode", mode], stdout=subprocess.PIPE, text=True)) for mode in ("standard", "full")]
    for mode, run in runs: print(f"{mode} code mode\n{run.communicate()[0]}")
    sys.exit(any(run.returncode for _, run in runs))


main()
