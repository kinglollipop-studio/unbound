#!/usr/bin/env python3
"""Stock OpenCode regression fixture for model-settings reloads with a manual pick.

A slow external plugin can leave stock's agent catalog premature while the
global config still sets build/general to old and the default to new. The
fallback plugin must not treat that reload as a settings change and move a
conversation the owner manually switched to manual.

Cases: plain restart, an unrelated plugin option save, and an invalid config
then restored byte-for-byte while stock publishes a document omission. The
control deliberately changes the configured agent model and expects it to win.
No outside requests; all paths and homes are temporary.
"""
import argparse, base64, http.server, json, os, re, shutil, socket, sqlite3, subprocess, sys, tempfile, threading, time
import urllib.error, urllib.parse, urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
PROVIDER = "fixture"
PASSWORD = "fixture-settings-routing-only"
MODELS = ["old", "new", "manual", "newer"]
MODEL_LIMIT = {"context": 65536, "output": 2048}
CAPABILITIES = {"tools": True, "input": ["text"], "output": ["text"]}


def text_content(value):
    if isinstance(value, str):
        return value
    if isinstance(value, list):
        return "\n".join(part.get("text", "") for part in value if isinstance(part, dict))
    return ""


class Provider(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        if self.path.endswith("/models"):
            raw = json.dumps({"object": "list", "data": [{"id": name} for name in MODELS]}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
            return
        self.send_error(404)

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        try:
            body = json.loads(raw)
        except ValueError:
            self.send_error(400)
            return
        if not self.path.endswith("/chat/completions"):
            self.send_error(404)
            return
        messages = body.get("messages") or []
        latest = messages[-1] if messages else {}
        text = text_content(latest.get("content")) if isinstance(latest, dict) else ""
        model = body.get("model")
        with self.server.lock:
            index = len(self.server.calls) + 1
            self.server.calls.append({"index": index, "model": model, "role": latest.get("role"), "latest": text[:300]})
        streaming = bool(body.get("stream"))

        def chunk(data, reason=None):
            return json.dumps({
                "id": "chatcmpl-fixture-%d" % index, "object": "chat.completion.chunk",
                "created": int(time.time()), "model": model,
                "choices": [{"index": 0, "delta": data, "finish_reason": reason}],
            })

        delta = {"role": "assistant", "content": "Fixture reply."}
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream" if streaming else "application/json")
        self.end_headers()
        try:
            if streaming:
                for part in (chunk(delta), chunk({}, "stop"), "[DONE]"):
                    self.wfile.write(("data: " + part + "\n\n").encode())
                    self.wfile.flush()
            else:
                self.wfile.write(json.dumps({
                    "id": "chatcmpl-fixture-%d" % index, "object": "chat.completion",
                    "created": int(time.time()), "model": model,
                    "choices": [{"index": 0, "message": delta, "finish_reason": "stop"}],
                }).encode())
        except (BrokenPipeError, ConnectionResetError):
            pass


class ProviderServer(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Provider)
        self.lock = threading.Lock()
        self.calls = []


def wait_for(operation, description, seconds=30, interval=0.08):
    deadline = time.monotonic() + seconds
    last = None
    while time.monotonic() < deadline:
        try:
            value = operation()
            if value:
                return value
        except Exception as error:
            last = error
        time.sleep(interval)
    raise AssertionError("timed out waiting for %s%s" % (description, ": %s" % last if last else ""))


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2) + "\n")


def model_config(name):
    return {"name": name.capitalize(), "limit": MODEL_LIMIT, "capabilities": CAPABILITIES}


def role(model):
    return {"model": PROVIDER + "/" + model}


class Server:
    def __init__(self, binary, root, home, project, log_path):
        self.binary, self.root, self.home, self.project, self.log_path = binary, root, home, project, log_path
        self.process, self.port, self.log = None, None, None

    def start(self):
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            self.port = sock.getsockname()[1]
        env = {
            "HOME": str(self.home), "PATH": os.environ.get("PATH", "/usr/bin:/bin"), "TMPDIR": str(self.root),
            "XDG_CONFIG_HOME": str(self.home / ".config"),
            "XDG_DATA_HOME": str(self.home / ".local" / "share"),
            "XDG_STATE_HOME": str(self.home / ".local" / "state"),
            "OPENCODE_PASSWORD": PASSWORD, "OPENCODE_DISABLE_AUTOUPDATE": "1",
            "OPENCODE_DISABLE_MODELS_FETCH": "1", "NO_COLOR": "1",
        }
        self.log = open(self.log_path, "ab")
        self.process = subprocess.Popen(
            [str(self.binary), "serve", "--hostname", "127.0.0.1", "--port", str(self.port)],
            cwd=self.project, env=env, stdout=self.log, stderr=subprocess.STDOUT,
        )
        deadline = time.monotonic() + 45
        while time.monotonic() < deadline and self.process.poll() is None:
            try:
                self.api("GET", "/api/session?limit=1")
                return
            except Exception:
                time.sleep(0.12)
        raise AssertionError("stock OpenCode did not start; log tail:\n" + self.log_tail())

    def stop(self):
        if self.process is not None and self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(10)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(5)
        if self.log is not None:
            self.log.close()
            self.log = None

    def log_tail(self, limit=4000):
        try:
            return self.log_path.read_text(errors="replace")[-limit:]
        except OSError:
            return ""

    def api(self, method, path, body=None, query=None, timeout=20):
        url = "http://127.0.0.1:%d%s" % (self.port, path)
        if query:
            url += "?" + urllib.parse.urlencode(query)
        data = None if body is None else json.dumps(body).encode()
        request = urllib.request.Request(url, method=method, data=data, headers={
            "Authorization": "Basic " + base64.b64encode(("opencode:" + PASSWORD).encode()).decode(),
            "Content-Type": "application/json",
        })
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with opener.open(request, timeout=timeout) as response:
            raw = response.read()
            return json.loads(raw) if raw else None


class Fixture:
    def __init__(self, binary, work, plugin, slow_plugins=(), plugin_options=None):
        self.binary, self.work = binary, work
        self.home = work / "home"
        self.project = work / "project-a"
        self.config_dir = self.home / ".config" / "opencode"
        self.config_dir.mkdir(parents=True)
        self.project.mkdir(parents=True)
        (self.project / "note.txt").write_text("Synthetic fixture file.\n")
        self.provider = ProviderServer()
        self.thread = threading.Thread(target=self.provider.serve_forever, daemon=True)
        self.thread.start()
        fallback = {"package": str(Path(plugin).resolve())}
        if plugin_options:
            fallback["options"] = plugin_options
        self.base = {
            "share": "disabled", "autoupdate": False,
            "permissions": [{"action": "*", "resource": "*", "effect": "allow"}],
            "providers": {
                PROVIDER: {
                    "name": "Fixture loopback", "package": "aisdk:@ai-sdk/openai-compatible",
                    "settings": {"baseURL": "http://127.0.0.1:%d/%s/v1" % (self.provider.server_port, PROVIDER),
                                 "apiKey": "fixture-not-a-secret"},
                    "models": {name: model_config(name) for name in MODELS},
                },
            },
            "plugins": [fallback, *({"package": str(Path(path).resolve())} for path in slow_plugins)],
            "model": PROVIDER + "/new",
            "agents": {"build": role("old"), "general": role("old")},
        }
        self.config = self.config_dir / "opencode.json"
        self.project_config = self.project / "opencode.jsonc"
        write_json(self.config, self.base)
        write_json(self.project_config, {})
        self.server = None

    def start(self):
        self.server = Server(self.binary, self.work, self.home, self.project, self.work / "server.log")
        self.server.start()

    def restart(self):
        self.server.stop()
        self.start()

    def close(self):
        if self.server is not None:
            self.server.stop()
        self.provider.shutdown()
        self.provider.server_close()
        self.thread.join(timeout=5)

    def where(self):
        return {"location[directory]": str(self.project)}

    def api(self, method, path, body=None, query=None):
        return self.server.api(method, path, body, {**self.where(), **(query or {})})

    def catalog(self):
        rows = self.api("GET", "/api/agent").get("data", [])
        return {row["id"]: (row.get("model") or {}).get("id") for row in rows if row.get("id") in ("build", "general")}

    def documents(self):
        rows = self.api("GET", "/api/config")
        return rows if isinstance(rows, list) else rows.get("data", [])

    def config_document_loaded(self):
        return any(row.get("type") == "document" and row.get("path") == str(self.config) and row.get("info")
                   for row in self.documents())

    def config_document_omitted(self):
        docs = self.documents()
        return bool(docs) and not any(row.get("type") == "document" and row.get("path") == str(self.config) for row in docs)

    def scope_states(self):
        database = next(self.home.rglob("opencode.db"), None)
        if database is None:
            return {}
        found = {}
        try:
            connection = sqlite3.connect("file:%s?mode=ro" % database, uri=True, timeout=2)
            try:
                tables = [row[0] for row in connection.execute("select name from sqlite_master where type='table'")]
                for table in tables:
                    columns = [row[1] for row in connection.execute('pragma table_info("%s")' % table.replace('"', '""'))]
                    if "key" not in columns or "value" not in columns:
                        continue
                    quoted = '"%s"' % table.replace('"', '""')
                    for key, value in connection.execute(
                            "select key,value from %s where key like ?" % quoted, ("%model-settings:scope%",)):
                        if str(self.project) in key:
                            try:
                                state = json.loads(value)
                            except (TypeError, ValueError):
                                continue
                            if isinstance(state, dict):
                                found[key] = state
            finally:
                connection.close()
        except sqlite3.Error:
            return {}
        return found

    def scope_matches(self, expected):
        for state in self.scope_states().values():
            routes = state.get("agents") or {}
            if all(((routes.get(name) or {}).get("model") or {}).get("id") == model for name, model in expected.items()):
                return True
        return False

    def wait_catalog(self, expected, description="catalog"):
        def check():
            models = self.catalog()
            return all(models.get(name) == model for name, model in expected.items())
        return wait_for(check, description)

    def wait_scope(self, expected, description="plugin routing state"):
        return wait_for(lambda: self.scope_matches(expected), description)

    def wait_reload(self, expected, before_scope=None):
        seen_incomplete = [False]

        def check():
            models = self.catalog()
            complete = all(models.get(name) == model for name, model in expected.items())
            if not complete:
                seen_incomplete[0] = True
            return complete and seen_incomplete[0]

        wait_for(check, "catalog reload to expose incomplete agents and settle on %s" % expected)
        if before_scope is not None:
            # A false route change shows up as new storage state; a fixed plugin
            # leaves its state alone. Give a pending event a bounded turn to land.
            deadline = time.monotonic() + 0.8
            while time.monotonic() < deadline and self.scope_states() == before_scope:
                time.sleep(0.08)
        else:
            self.wait_scope(expected)

    def wait_stable(self, condition, description, interval=0.12, rounds=3):
        for _ in range(rounds):
            if not condition():
                raise AssertionError("state changed while waiting for " + description)
            time.sleep(interval)

    def create_session(self, title="Main chat"):
        return self.api("POST", "/api/session", {"title": title})["data"]["id"]

    def session(self, session):
        return self.api("GET", "/api/session/%s" % session)["data"]

    def switch_model(self, session, model):
        self.api("POST", "/api/session/%s/model" % session, {"model": {"providerID": PROVIDER, "id": model}})

    def latest_selection(self, session):
        rows = self.api("GET", "/api/session/%s/message" % session,
                        query={"type": "model-switched", "order": "desc", "limit": "1"}).get("data", [])
        return ((rows[0].get("model") or {}).get("id") if rows else None)

    def wait_selection(self, session, model):
        return wait_for(lambda: self.latest_selection(session) == model, "latest model selection %s" % model)

    def prompt(self, session, marker):
        self.api("POST", "/api/session/%s/prompt" % session, {"text": marker + " go"})

    def wait_call(self, marker):
        def find():
            with self.provider.lock:
                return next((dict(row) for row in self.provider.calls if marker in (row.get("latest") or "")), None)
        return wait_for(find, "provider request for %s" % marker)

    def wait_finished(self, session):
        wait_for(lambda: self.session(session).get("outcome") == "succeeded", "session to finish")


def slow_plugins(root, count, milliseconds):
    root.mkdir(parents=True, exist_ok=True)
    plugins = []
    for index in range(count):
        folder = root / ("slow-fixture-%d" % index)
        folder.mkdir()
        (folder / "package.json").write_text(json.dumps({
            "name": "slow-fixture-%d" % index, "version": "1.0.0", "type": "module", "main": "./index.mjs",
        }))
        (folder / "index.mjs").write_text(
            'export default { id: "slow-fixture-%d", async setup(ctx) { await ctx.storage.get("x"); '
            'await new Promise((resolve) => setTimeout(resolve, %d)) } }\n' % (index, milliseconds))
        plugins.append(folder)
    return plugins


def observe(fixture, session, marker):
    fixture.prompt(session, marker)
    call = fixture.wait_call(marker)
    fixture.wait_finished(session)
    return call.get("model")


def make_fixture(binary, root, plugin, slow=(), options=None):
    work = Path(tempfile.mkdtemp(prefix="case-", dir=root))
    fixture = Fixture(binary, work, plugin, slow, options)
    return fixture


def baseline(fixture):
    fixture.start()
    fixture.wait_catalog({"build": "old", "general": "old"})
    session = fixture.create_session()
    fixture.switch_model(session, "manual")
    fixture.wait_selection(session, "manual")
    return session


def case_restart(binary, root, plugin, slow):
    fixture = make_fixture(binary, root, plugin)
    try:
        session = baseline(fixture)
        fixture.server.stop()
        fixture.base["plugins"] = [fixture.base["plugins"][0], *({"package": str(path)} for path in slow)]
        write_json(fixture.config, fixture.base)
        fixture.start()
        fixture.wait_catalog({"build": "old", "general": "old"})
        fixture.wait_scope({"build": "old", "general": "old"})
        seen = observe(fixture, session, "CASE_RESTART")
        return "manual", seen
    finally:
        fixture.close()


def case_option_save(binary, root, plugin, slow):
    fixture = make_fixture(binary, root, plugin, slow, {"placeOpenScaleWorkers": True})
    try:
        fixture.start()
        fixture.wait_catalog({"build": "old", "general": "old"})
        fixture.wait_scope({"build": "old", "general": "old"})
        session = fixture.create_session()
        fixture.switch_model(session, "manual")
        fixture.wait_selection(session, "manual")
        before = fixture.scope_states()
        fixture.base["plugins"][0]["options"] = {"placeOpenScaleWorkers": True, "waitForOpenScaleCapacity": True}
        write_json(fixture.config, fixture.base)
        fixture.wait_reload({"build": "old", "general": "old"}, before)
        seen = observe(fixture, session, "CASE_OPTION")
        return "manual", seen
    finally:
        fixture.close()


def case_invalid_restore(binary, root, plugin, slow):
    fixture = make_fixture(binary, root, plugin, slow)
    try:
        fixture.start()
        fixture.wait_catalog({"build": "old", "general": "old"})
        fixture.wait_scope({"build": "old", "general": "old"})
        session = fixture.create_session()
        fixture.switch_model(session, "manual")
        fixture.wait_selection(session, "manual")
        exact = fixture.config.read_bytes()
        before = fixture.scope_states()
        fixture.config.write_bytes(exact[:-5])
        wait_for(lambda: fixture.config_document_omitted() and not all(
            fixture.catalog().get(name) == model for name, model in {"build": "old", "general": "old"}.items()),
                 "stock to publish the document omission and incomplete agents")
        fixture.wait_stable(lambda: fixture.config_document_omitted() and fixture.config.read_bytes() == exact[:-5],
                            "invalid config and document omission")
        fixture.config.write_bytes(exact)
        fixture.wait_reload({"build": "old", "general": "old"}, before)
        fixture.wait_stable(fixture.config_document_loaded, "restored document to load")
        seen = observe(fixture, session, "CASE_INVALID")
        return "manual", seen
    finally:
        fixture.close()


def case_control(binary, root, plugin):
    fixture = make_fixture(binary, root, plugin)
    try:
        session = baseline(fixture)
        fixture.server.stop()
        fixture.base["agents"] = {"build": role("newer"), "general": role("newer")}
        write_json(fixture.config, fixture.base)
        fixture.start()
        fixture.wait_catalog({"build": "newer", "general": "newer"})
        fixture.wait_scope({"build": "newer", "general": "newer"})
        seen = observe(fixture, session, "CASE_CONTROL")
        return "newer", seen
    finally:
        fixture.close()


def main():
    parser = argparse.ArgumentParser(description="Stock regression fixture for model-settings reloads")
    parser.add_argument("--opencode", default=os.environ.get("STOCK_OPENCODE") or shutil.which("opencode"),
                        help="stock OpenCode 2.7.0 binary (default: STOCK_OPENCODE or PATH)")
    parser.add_argument("--plugin", default=str(HERE), help="unpacked opencode-fallback-plugin directory")
    parser.add_argument("--slow-plugins", type=int, default=2, help="slow external fixture plugins")
    parser.add_argument("--slow-ms", type=int, default=800, help="delay in each slow external plugin")
    parser.add_argument("--tmp", help="parent for temporary fixture folders")
    args = parser.parse_args()
    binary = Path(args.opencode).resolve() if args.opencode else None
    if binary is None or not binary.is_file():
        raise SystemExit("stock OpenCode binary is required; pass --opencode or set STOCK_OPENCODE")
    plugin = Path(args.plugin).resolve()
    if not (plugin / "package.json").is_file():
        raise SystemExit("plugin package is missing: %s" % plugin)
    root = Path(tempfile.mkdtemp(prefix="unbound-settings-routing-stock-", dir=args.tmp))
    slow = slow_plugins(root / "slow-plugins", args.slow_plugins, args.slow_ms)
    cases = [
        ("plain restart", lambda: case_restart(binary, root, plugin, slow)),
        ("unrelated plugin option save", lambda: case_option_save(binary, root, plugin, slow)),
        ("invalid config then restored exact bytes", lambda: case_invalid_restore(binary, root, plugin, slow)),
        ("control: deliberate agent model change", lambda: case_control(binary, root, plugin)),
    ]
    failures = 0
    print("fixture:", root, flush=True)
    for name, run in cases:
        try:
            expected, seen = run()
        except Exception as error:
            failures += 1
            print("FAIL %s: fixture error: %s" % (name, error), flush=True)
            continue
        if seen == expected:
            print("PASS %s: provider saw %s" % (name, seen), flush=True)
        else:
            failures += 1
            print("FAIL %s: provider saw %s, expected %s" % (name, seen, expected), flush=True)
    if failures:
        print("%d case(s) failed on this plugin; fixture kept at %s" % (failures, root), flush=True)
        return 1
    shutil.rmtree(root, ignore_errors=True)
    print("all cases passed", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
