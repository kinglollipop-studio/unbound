#!/usr/bin/env python3
"""Runs the plugin on stock OpenCode 2.6.7: old chats, live steps, tasks, copies, restarts, deleted chats and prices."""
import argparse, base64, contextlib, http.server, json, os, socket, shutil, sqlite3, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
CATALOG = {"openai": {"models": {"astra": {"id": "astra", "name": "Astra", "release_date": "2026-01-01", "cost": {"input": 8, "output": 40, "cache_read": 0.4, "cache_write": 10, "tiers": [{"input": 16, "output": 60, "cache_read": 0.8, "cache_write": 20, "tier": {"type": "context", "size": 272000}}]}}}}}
OPENROUTER = {"data": [{"id": "publisher/fixture", "hugging_face_id": "publisher/Fixture-30B",
                        "pricing": {"prompt": "0.000001", "completion": "0.000002", "input_cache_read": "0.0000001"}}]}
DAY = 86400000
failed = 0


def check(name, ok, detail=""):
    global failed
    failed += not ok
    print(("PASS " if ok else "FAIL ") + name + ("" if ok else f": {detail}"), flush=True)


class Service(http.server.BaseHTTPRequestHandler):
    """A local model without a price, and the public price list."""
    protocol_version = "HTTP/1.1"
    def log_message(self, *_): pass

    def answer(self, body, kind):
        self.send_response(200); self.send_header("content-type", kind); self.send_header("content-length", str(len(body))); self.end_headers(); self.wfile.write(body)

    def do_GET(self): self.answer(json.dumps(OPENROUTER if self.path == "/api/v1/models" else CATALOG).encode(), "application/json")

    def do_POST(self):
        self.rfile.read(int(self.headers["content-length"]))
        chunks = [{"choices": [{"index": 0, "delta": {"role": "assistant", "content": "Fine"}, "finish_reason": None}]}, {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                  {"choices": [], "usage": {"prompt_tokens": 100, "completion_tokens": 7, "total_tokens": 107, "prompt_tokens_details": {"cached_tokens": 60}}}]
        self.answer(("".join(f"data: {json.dumps({'id': 'x', 'object': 'chat.completion.chunk', 'created': 1, 'model': 'muse', **chunk})}\n\n" for chunk in chunks) + "data: [DONE]\n\n").encode(), "text/event-stream")


def run(opencode, root):
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Service); threading.Thread(target=server.serve_forever, daemon=True).start()
    address = f"http://127.0.0.1:{server.server_address[1]}"
    home, one, two, three, gone = (root / name for name in ("home", "one", "two", "three", "gone"))
    plugin = root / "plugin"
    for path in (home / ".config/opencode", one, two, three, gone, plugin): path.mkdir(parents=True)
    for file in ("package.json", "count.mjs", "prices.mjs", "index.mjs"): (plugin / file).write_text((HERE / file).read_text())
    source = (plugin / "index.mjs").read_text()
    # Redirect exactly the public catalog URL to the fixture without adding a production URL override.
    source = f'''const stockFetch = globalThis.fetch
const fetch = (url, options) => stockFetch(url === "https://openrouter.ai/api/v1/models"
  ? {json.dumps(address + "/api/v1/models")} : url, options)
''' + source
    loaded = root / "loaded"
    assert source.count("async setup(ctx) {") == 1
    source = source.replace("async setup(ctx) {", f"async setup(ctx) {{\n    (await import('node:fs')).appendFileSync({json.dumps(str(loaded))}, ctx.location.directory + '\\n')")
    for old, new in (("const CHECK = 10 * SECOND", "const CHECK = 1 * SECOND"), ("const QUIET = 5 * SECOND", "const QUIET = 1 * SECOND")):
        assert source.count(old) == 1; source = source.replace(old, new)
    (plugin / "index.mjs").write_text(source)
    local = {"package": "@opencode/ai/providers/openai-compatible", "name": "Local server", "settings": {"baseURL": address + "/v1", "apiKey": "fixture"}, "models": {"muse": {"name": "Local model"}}}
    config = {"model": "local/muse", "providers": {"local": local}}
    with socket.socket() as s: s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]
    env = {"PATH": os.environ["PATH"], "HOME": str(home), "OPENCODE_PASSWORD": "fixture-only",
           "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_MODELS_URL": address,
           "UNBOUND_USAGE_OPENROUTER_MODELS": json.dumps({"local/muse": "publisher/Fixture-30B"})}
    auth = "Basic " + base64.b64encode(b"opencode:fixture-only").decode()

    def call(method, path, body=None):
        request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(), headers={"content-type": "application/json", "authorization": auth})
        try:
            with urllib.request.urlopen(request, timeout=30) as response: text = response.read()
        except urllib.error.HTTPError as error: raise RuntimeError(error.read().decode()[:500]) from None
        return json.loads(text) if text else None

    def usage(folder=one, **scope):
        return call("POST", f"/api/rpc/unbound.usage/getUsage?location[directory]={folder}", {"input": {"timeZone": "America/New_York", **scope}})["output"]

    def until(test, seconds=20):
        end = time.time() + seconds
        while time.time() < end:
            with contextlib.suppress(Exception):
                if test(): return True
            time.sleep(0.2)
        return False

    @contextlib.contextmanager
    def serve(active=True):
        (home / ".config/opencode/opencode.json").write_text(json.dumps({**config, "plugins": [plugin.as_uri()] if active else []}))
        process = subprocess.Popen([opencode, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=one, env=env, stdout=(root / "out").open("a"), stderr=subprocess.STDOUT)
        try:
            assert until(lambda: call("GET", f"/api/session?limit=1") is not None, 40), (root / "out").read_text()[-2000:]
            yield
        finally:
            process.terminate(); process.wait(20)

    def new(folder=one, **more): return call("POST", "/api/session", {"location": {"directory": str(folder)}, **more})["data"]
    def tokens(result): return sum(sum(used["tokens"]) for day in result["days"] for used in day["used"])
    def dollars(result): return round(sum(sum(used["cost"] or []) for day in result["days"] for used in day["used"]), 6)
    def steps(result): return sum(used["steps"] for day in result["days"] for used in day["used"])
    def ask(session): call("POST", f"/api/session/{session}/prompt", {"text": "Hello"})

    serial = 0
    def past(session, days, kind="assistant", model=("openai", "astra"), use=(100, 10, 1000, 50), **more):
        nonlocal serial
        serial += 1; at = noon - days * DAY + serial
        data = {"time": {"created": at, "completed": at}, "tokens": {"input": use[0], "output": use[1], "reasoning": 0, "cache": {"read": use[2], "write": use[3]}}, "cost": 0, **more}
        if kind == "assistant": data |= {"model": {"providerID": model[0], "id": model[1]}, "agent": "build", "content": []}
        db = sqlite3.connect(home / ".local/share/opencode/opencode.db", timeout=10)
        db.execute("insert into session_message values(?,?,?,?,?,?,?)", (f"msg_t{serial:08d}", session, kind, serial, at, at, json.dumps(data)))
        db.commit(); db.close()

    noon = int(time.time() * 1000) // DAY * DAY - DAY // 2
    # Chats from before the plugin.
    with serve(active=False):
        project, other = new(title="Project")["id"], new(title="Other")["id"]
        task = new(title="Task", parentID=project)["id"]; worker = new(title="Worker", parentID=task)["id"]
        for _ in range(45): past(project, 20)
        past(project, 3, use=(300000, 10, 0, 0))
        past(project, 2, kind="compaction", status="completed", reason="auto", summary="Short", use=(500, 20, 0, 0))
        past(task, 3); past(worker, 1, model=("local", "muse")); past(other, 5)
        elsewhere, homeless = new(three, title="Elsewhere")["id"], new(gone, title="Homeless")["id"]
        past(elsewhere, 4); past(homeless, 4)
    shutil.rmtree(gone)

    with serve():
        check("the plugin starts", until(usage), (root / "out").read_text()[-600:])
        for _ in range(2): subprocess.run([sys.executable, HERE / "import_history.py", "--url", f"http://127.0.0.1:{port}", "--directory", str(one), "--pause", "0"], env={**os.environ, "OPENCODE_PASSWORD": "fixture-only"}, check=True, stdout=subprocess.DEVNULL)
        check("the import starts no other folder", set(loaded.read_text().split()) == {str(one)}, loaded.read_text())
        check("it takes chats of other folders, also when the folder is gone", [tokens(usage(sessionID=item)) for item in (elsewhere, homeless)] == [1160, 1160])
        time.sleep(3)  # The first comparison.
        first = usage(sessionID=project)
        small = 100 * 8 + 10 * 40 + 1000 * 0.4 + 50 * 10
        expected = 47 * 1160 + 300010 + 520
        check("a project adds up its chat, tasks, workers and compaction", tokens(first) == expected and steps(first) == 49, (tokens(first), expected, steps(first)))
        check("cost uses cache prices and the price for long requests", dollars(first) == round((46 * small + 300000 * 16 + 10 * 60 + 500 * 8 + 20 * 40) / 1e6, 6), dollars(first))
        check("a local model has no maker price", [(m["provider"], m["name"], m["priced"]) for m in first["models"] if m["providerID"] == "local"] == [("Local server", "Local model", False)], first["models"])
        estimates = [(row["cost"], round(row["openRouterEstimate"], 8)) for day in first["days"] for row in day["used"]
                     if "openRouterEstimate" in row]
        check("the configured local estimate uses the public catalog and not the maker field", estimates == [(None, 0.00027)], estimates)
        check("days are the owner's days", [day["date"] for day in first["days"]] == [time.strftime("%Y-%m-%d", time.gmtime((noon - days * DAY) / 1000)) for days in (20, 3, 2, 1)], first["days"])
        check("every conversation has its own row, and the rows add up", {row["title"]: sum(day[0] for day in row["days"].values()) for row in first["tasks"]} == {"Project": 45 * 1160 + 300010 + 520, "Task": 1160, "Worker": 1160}, first["tasks"])
        check("one task can be asked for", tokens(usage(sessionID=task)) == 2320)
        check("another project stays apart, and all of them can be asked for", tokens(usage(sessionID=other)) == 1160 and tokens(usage()) == expected + 3 * 1160)

        until(lambda: usage(two))  # A second folder runs a second copy of the plugin.
        ask(task)  # A finished task also wakes its project, so this is two steps of 107 tokens.
        check("a live step is counted once with two folders open", until(lambda: tokens(usage(two, sessionID=project)) == expected + 214), tokens(usage(sessionID=project)))
        time.sleep(4)
        check("and stays counted once", tokens(usage(sessionID=project)) == expected + 214, tokens(usage(sessionID=project)))
        live = [used["tokens"] for day in usage(sessionID=task)["days"] for used in day["used"] if used["tokens"][2] == 60]
        check("cached tokens are kept apart", live == [[40, 7, 60, 0]], live)

        copy = call("POST", f"/api/session/{project}/fork", {})["data"]["id"]
        time.sleep(4)
        check("a copied chat starts with a total of zero", sum(call("GET", f"/api/session/{copy}")["data"]["tokens"][kind] for kind in ("input", "output")) == 0)
        check("a copied chat doesn't count its old messages again", tokens(usage(sessionID=copy)) == 0, tokens(usage(sessionID=copy)))

    with serve(active=False):
        ask(task)
        spent = lambda session: call("GET", f"/api/session/{session}")["data"]["tokens"]["output"]
        check("steps run while the plugin is off", until(lambda: spent(task) == 14 and spent(project) == 14), (spent(task), spent(project)))
    with serve():
        check("a restart catches up without counting twice", until(lambda: tokens(usage(sessionID=project)) == expected + 428, 30), tokens(usage(sessionID=project)))
        call("DELETE", f"/api/session/{task}")
        time.sleep(1)
        kept = usage(sessionID=project)
        check("a deleted task stays in the project, with its name", tokens(kept) == expected + 428 and "Task" in [row["title"] for row in kept["tasks"]], kept["tasks"])
    with serve():
        until(usage); time.sleep(4); check("also after a restart", tokens(usage(sessionID=project)) == expected + 428, tokens(usage(sessionID=project)))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--opencode", default="opencode")
    options = parser.parse_args()
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw: run(options.opencode, Path(raw).resolve())
    sys.exit(bool(failed))
