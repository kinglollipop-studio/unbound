#!/usr/bin/env python3
"""The named link producer loaded by isolated stock OpenCode 2.6.7."""
import argparse
import base64
import hashlib
import http.server
import json
import os
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

HERE = Path(__file__).resolve().parent
STOCK = "e92f7128630d206bd32ae5a8e9adfed106b1c97082ffdc591e742ae6a396d34f"
PASSWORD = "named-stock-fixture"
TOKEN = "named-fixture-owner-token-" + "a" * 24
VISITOR = "https://share.example.invalid"
IDENTITY = "b41187a2-ed45-49ca-b161-e8c36da975fb"
ENTRY = "index.html"
EVENT = "rpc.unbound.named-links.visitorCommentsChanged"


def until(predicate, reason, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(.05)
    raise AssertionError(reason)


def watch_events(port, directory, events, ready):
    auth = "Basic " + base64.b64encode(f"opencode:{PASSWORD}".encode()).decode()
    query = urllib.parse.urlencode({"location[directory]": str(directory)})
    req = urllib.request.Request(f"http://127.0.0.1:{port}/api/event?{query}",
                                 headers={"Authorization": auth, "Accept": "text/event-stream"})
    with urllib.request.urlopen(req, timeout=25) as response:
        ready.set()
        for line in response:
            if line.startswith(b"data:"):
                packet = json.loads(line[5:])
                event = packet.get("payload", packet)
                if event.get("type") == EVENT:
                    events.append(event)


def digest(entry, files):
    def sha(text):
        return hashlib.sha256(text.encode()).hexdigest()
    manifest = "".join(sorted(name.encode().hex() + ":" + sha(text) + "\n"
                              for name, text in files.items()))
    return sha(sha(entry) + "\n" + manifest)


def call(port, method, url, data=None, authorized=True):
    auth = {"Authorization": "Basic " + base64.b64encode(f"opencode:{PASSWORD}".encode()).decode()}
    req = urllib.request.Request(f"http://127.0.0.1:{port}{url}",
                                 data=None if data is None else json.dumps(data).encode(), method=method,
                                 headers={"Content-Type": "application/json", **(auth if authorized else {})})
    try:
        with urllib.request.urlopen(req, timeout=14) as response:
            return response.status, None if response.status == 204 else json.load(response)
    except urllib.error.HTTPError as error:
        return error.code, error.read().decode()


def available(port):
    for _ in range(100):
        try:
            if call(port, "GET", "/api/info")[0] == 200:
                return
        except (OSError, TimeoutError):
            pass
        time.sleep(.1)
    raise AssertionError("Isolated OpenCode did not start")


def git_fixture(project, *args):
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-c", "user.name=Fixture",
                    "-c", "user.email=fixture@example.org", "-C", str(project), *map(str, args)],
                   check=True, capture_output=True)


def main(binary, plugin_dir=HERE, also_public=False, worktree=False, cross_project=False, live_upgrade=None,
         contract=None, delete_retry=False):
    with open(binary, "rb") as file:
        assert hashlib.file_digest(file, "sha256").hexdigest() == STOCK
    def server_entry(package):
        package = Path(package).resolve(strict=True)
        manifest = json.loads((package / "package.json").read_text())
        assert manifest["name"] == "@unbound/opencode-named-links"
        export = manifest["exports"]["./server"]
        assert export in ("./owner-plugin.mjs", "./named/owner-plugin.mjs")
        found = (package / export).resolve(strict=True)
        assert found.is_relative_to(package)
        return found
    plugin_entry = server_entry(plugin_dir)
    with tempfile.TemporaryDirectory(prefix="named-stock.", dir="/tmp/opencode") as d:
        run = Path(d)
        home, project, other = (run / name for name in ("home", "Alderwick", "other"))
        for path in (home / ".config/opencode", project, other):
            path.mkdir(parents=True)
        main_directory = project
        if worktree:
            moved_directory = run / "moved-main"
            if cross_project:
                repository = run / "repository"
                repository.mkdir()
                moved_directory.mkdir()
            else:
                repository = main_directory
            for directory in (repository, other):
                git_fixture(directory, "init", "--quiet")
                git_fixture(directory, "commit", "--allow-empty", "--no-gpg-sign", "-m", f"Fixture {directory.name}")
            project = run / "worker-tree"
            git_fixture(repository, "worktree", "add", "-b", "fixture-worker", project)
            if not cross_project:
                git_fixture(repository, "worktree", "add", "-b", "fixture-moved", moved_directory)
        crt, key = run / "local.crt", run / "local.key"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1",
                        "-keyout", str(key), "-out", str(crt)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)

        wire, shares, comments, feed, sockets, model_calls = [], {}, {}, [], [], []
        checkpoint, claims = "0", set()
        exact_reader, deleted = threading.Event(), set()
        ending = threading.Event()
        failing_stops = threading.Event()
        delete_target = None
        delete_messages = []
        stop_attempts = []
        class Owner(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def reply(self, value, status=200):
                encoded = json.dumps(value).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Cache-Control", "private, no-store")
                self.send_header("Content-Length", str(len(encoded)))
                self.end_headers()
                self.wfile.write(encoded)

            def authorized(self):
                if self.headers.get("Authorization") != "Bearer " + TOKEN:
                    self.reply({}, 403)
                    return False
                return True

            def do_GET(self):
                if self.authorized():
                    if self.path == "/feedback/feed":
                        self.reply({"after": checkpoint, "events": [ev for ev in feed if int(ev["id"]) > int(checkpoint)]})
                        return
                    if self.path == "/feedback/watch":
                        self.protocol_version = "HTTP/1.1"
                        key = self.headers["Sec-WebSocket-Key"]
                        accept = hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
                        self.send_response(101)
                        self.send_header("Connection", "Upgrade")
                        self.send_header("Upgrade", "websocket")
                        self.send_header("Sec-WebSocket-Accept", base64.b64encode(accept).decode())
                        self.end_headers()
                        self.close_connection = True
                        sockets.append("authenticated")
                        last = -1
                        try:
                            while not ending.is_set():
                                if len(feed) != last:
                                    last = len(feed)
                                    self.wfile.write(b"\x81\x07changed")
                                    self.wfile.flush()
                                ending.wait(.05)
                        except OSError:
                            pass
                        return
                    wire.append(("GET", self.path, None))
                    _, _, share_id, *tail = self.path.split("/")
                    if tail == ["comments"]:
                        self.reply({"comments": [row for row in comments.get(share_id, {}).values()
                                                 if (share_id, row["id"]) not in deleted]})
                    elif len(tail) == 2 and tail[0] == "comments":
                        row = comments.get(share_id, {}).get(tail[1])
                        if (share_id, tail[1]) in deleted:
                            row = None
                        self.reply({"comment": row} if row else {}, status=200 if row else 404)
                    else:
                        share = shares.get(share_id)
                        self.reply({"share": share} if share else {}, status=200 if share else 404)

            def do_PUT(self):
                if not self.authorized():
                    return
                body = self.rfile.read(int(self.headers["Content-Length"])).decode()
                release = self.headers["X-Unbound-Release"]
                assert self.headers["If-None-Match"] == "*"
                assert self.headers["X-Unbound-Entry"] == ENTRY
                wire.append(("PUT", self.path, body))
                share_id = self.path.split("/")[2]
                shares[share_id] = {"id": share_id, "generation": IDENTITY, "stopped": False,
                                     "url": f"{VISITOR}/s/{IDENTITY}/",
                                     "release": release, "version": IDENTITY,
                                     "entry": ENTRY, "allowComments": False, "recipients": []}
                self.reply({"share": shares[share_id]})

            def do_PATCH(self):
                if not self.authorized():
                    return
                request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                row = comments.get(self.path.split("/")[2], {}).get(request["id"])
                if not row or any(row[field] != request[name] for field, name in
                                  (("generation", "publicationID"), ("release", "release"), ("state", "expectedState"))):
                    self.reply({}, status=409)
                    return
                row["state"] = request["state"]
                feed.append({"id": str(len(feed) + 1), "kind": "status", "shareID": self.path.split("/")[2],
                             "commentID": row["id"], "generation": row["generation"], "release": row["release"]})
                self.reply({"comment": row})

            def do_POST(self):
                nonlocal checkpoint
                if self.path.startswith("/v1/"):
                    if delete_target:
                        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                        tool = request["messages"][-1]
                        if tool["role"] == "tool":
                            delete_messages.append(tool)
                            chunks = ({"delta": {"role": "assistant", "content": "Deleted."}, "finish_reason": None},
                                      {"delta": {}, "finish_reason": "stop"})
                        else:
                            names = {item["function"]["name"] for item in request.get("tools", [])}
                            name = "opencode_artifact_delete" if "opencode_artifact_delete" in names else "execute"
                            args = {"id": delete_target}
                            if name == "execute":
                                args = {"code": "return await tools.opencode.artifact_delete(" + json.dumps(args) + ")"}
                            tool_call = {"index": 0, "id": "call_delete_fixture", "type": "function",
                                         "function": {"name": name, "arguments": json.dumps(args)}}
                            chunks = ({"delta": {"role": "assistant", "tool_calls": [tool_call]}, "finish_reason": None},
                                      {"delta": {}, "finish_reason": "tool_calls"})
                        frames = "".join("data: " + json.dumps({"id": "fixture", "object": "chat.completion.chunk",
                                        "created": 1, "model": "m", "choices": [{"index": 0, **chunk}]}) + "\n\n"
                                         for chunk in chunks) + "data: [DONE]\n\n"
                        data = frames.encode()
                        self.send_response(200)
                        self.send_header("Content-Type", "text/event-stream")
                        self.send_header("Content-Length", str(len(data)))
                        self.end_headers()
                        self.wfile.write(data)
                        return
                    model_calls.append(self.path)
                    self.reply({}, status=403)
                    return
                if not self.authorized():
                    return
                request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                if self.path == "/feedback/ack":
                    checkpoint = str(max(int(checkpoint), int(request["id"])))
                    self.reply({"after": checkpoint})
                elif self.path == "/feedback/claim":
                    id_, release = request["id"], request["release"]
                    assert any(row["id"] == id_ and row["release"] == release and row["kind"] == "created" for row in feed)
                    self.reply({"claimed": id_ not in claims})
                    claims.add(id_)
                elif exact_reader.is_set() and self.path.startswith("/shares/") and "/comments/" in self.path:
                    _, _, share_id, _, comment_id = self.path.split("/")
                    row = comments.get(share_id, {}).get(comment_id)
                    if not row or row["generation"] != request["publicationID"] or row["release"] != request["release"]:
                        self.reply({}, status=404)
                    elif (share_id, comment_id) in deleted:
                        self.reply({"status": "deleted"})
                    else:
                        self.reply({"status": "current", "comment": row})
                elif self.path.startswith("/shares/") and self.path.endswith("/manage"):
                    share = shares[self.path.split("/")[2]]
                    assert request["operation"] == "stop" and request["expectedVersion"] == share["version"]
                    stop_attempts.append((share["release"], request["expectedVersion"], failing_stops.is_set()))
                    if failing_stops.is_set():
                        self.reply({}, status=503)
                        return
                    share.update(stopped=True, allowComments=False)
                    del share["url"]
                    self.reply({"share": share})
                else:
                    self.reply({}, status=404)

        with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Owner) as owner:
            tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            tls.load_cert_chain(crt, key)
            owner.socket = tls.wrap_socket(owner.socket, server_side=True)
            thread = threading.Thread(target=owner.serve_forever)
            thread.start()
            try:
                with socket.socket() as reservation:
                    reservation.bind(("127.0.0.1", 0))
                    port = reservation.getsockname()[1]
                config = run / "named.json"
                config.write_text(json.dumps({"ownerOrigin": f"https://127.0.0.1:{owner.server_port}",
                                              "visitorOrigin": VISITOR, "ownerToken": TOKEN, "authorityID": IDENTITY}))
                config.chmod(0o600)
                pushes = run / "push.jsonl"
                pushes.touch()
                setups = run / "setups"
                setups.touch()
                hooked = run / "hooked.jsonl"
                hooked.touch()
                def fixture(name, entry):
                    directory = run / name
                    directory.mkdir()
                    (directory / "package.json").write_text(json.dumps({
                        "name": "named-stock-feedback-fixture", "version": "0.0.0", "type": "module",
                        "exports": {".": "./index.mjs", "./server": "./index.mjs"},
                    }))
                    (directory / "index.mjs").write_text(
                        f'import plugin from {json.dumps(entry.as_uri())}\n'
                        'import { appendFile } from "node:fs/promises"\n'
                        'export default { ...plugin, async setup(ctx) {\n'
                        f'  await appendFile({json.dumps(str(setups))}, {json.dumps(name + " ")} + ctx.location.directory + "\\n")\n'
                        '  const push = ctx.experimental.push\n'
                        '  const hook = (...args) => push.hook(...args)\n'
                        '  const dispose = await plugin.setup({ ...ctx, experimental: { ...ctx.experimental, push: { hook, send: async (payload) => {\n'
                        '    await push.send(payload)\n'
                        f'    await appendFile({json.dumps(str(pushes))}, JSON.stringify(payload) + "\\n")\n'
                        '  } } } })\n'
                        f'  await push.hook("send", (e) => appendFile({json.dumps(str(hooked))}, JSON.stringify({{ id: e.id, data: e.data }}) + "\\n"))\n'
                        '  return dispose\n'
                        '} }\n')
                    return directory
                fixture_plugin = fixture("plugin", plugin_entry)
                first_plugin = fixture("prior-plugin", server_entry(live_upgrade)) if live_upgrade else fixture_plugin
                origin = f"http://127.0.0.1:{port}"
                plugins = [{"package": first_plugin.as_uri(), "options": {"namedFile": str(config),
                            "openCodeOrigin": origin}}]
                if also_public:
                    peer = run / "public-peer"
                    peer.mkdir()
                    (peer / "package.json").write_text(json.dumps({
                        "name": "public-peer-fixture", "version": "0.0.0", "type": "module",
                        "exports": {".": "./index.mjs", "./server": "./index.mjs"},
                    }))
                    (peer / "index.mjs").write_text(f'export {{ default }} from {json.dumps((HERE / "fixture-public-peer.mjs").as_uri())}\n')
                    plugins.append({"package": peer.as_uri(), "options": {"openCodeOrigin": origin}})
                (home / ".config/opencode/opencode.json").write_text(json.dumps({
                    "plugins": plugins,
                    "experimental": {"artifacts": True}, "model": "fixture/m",
                    **({"permissions": [{"action": "*", "resource": "*", "effect": "allow"}]} if delete_retry else {}),
                    "providers": {"fixture": {"package": "@opencode/ai/providers/openai-compatible",
                        "settings": {"baseURL": f"https://127.0.0.1:{owner.server_port}/v1", "apiKey": "unused"},
                        "models": {"m": {"name": "Fixture", **({"capabilities": {"tools": True}} if delete_retry else {})}}}}}))
                env = {"HOME": str(home), "TMPDIR": str(run), "PATH": os.environ["PATH"],
                       "OPENCODE_PASSWORD": PASSWORD, "OPENCODE_DISABLE_AUTOUPDATE": "1",
                       "OPENCODE_DISABLE_MODELS_FETCH": "1", "OPENCODE_MODELS_URL": f"http://127.0.0.1:{port}/never",
                       "NODE_EXTRA_CA_CERTS": str(crt), "SSL_CERT_FILE": str(crt), "OPENCODE_LOG_LEVEL": "DEBUG"}
                log = run / "output.log"
                with log.open("w") as output:
                    process = subprocess.Popen([binary, "--print-logs", "serve", "--hostname", "127.0.0.1", "--port", str(port)],
                                               cwd=project, env=env, stdout=output, stderr=subprocess.STDOUT)
                try:
                    available(port)
                    def scoped(path, path_root=project):
                        return path + "?" + urllib.parse.urlencode({"location[directory]": str(path_root)})
                    def rpc(name, args, path_root=project, auth=True):
                        return call(port, "POST", scoped("/api/rpc/unbound.named-links/" + name, path_root), {"input": args}, auth)
                    def public_rpc(name, args):
                        return call(port, "POST", scoped("/api/rpc/unbound.public-links/" + name), {"input": args})
                    def activated(path_root):
                        deadline = time.monotonic() + 10
                        plugin = None
                        while time.monotonic() < deadline:
                            status, inventory = call(port, "GET", scoped("/api/plugin", path_root))
                            if status == 200:
                                plugin = next((row for row in inventory["data"] if row["id"] == "unbound.named-links"), None)
                                if plugin is not None:
                                    break
                            time.sleep(.1)
                        assert plugin and plugin["state"]["status"] == "active", plugin

                    activated(project)
                    activated(other)
                    events = []
                    event_ready = threading.Event()
                    event_thread = threading.Thread(target=watch_events, args=(port, project, events, event_ready), daemon=True)
                    event_thread.start()
                    assert event_ready.wait(10), "stock event stream did not attach"
                    until(lambda: sockets, "named feedback did not authenticate its watch")
                    assert rpc("namedLinkCapabilities", {}) == (200, {"output": {"available": True}})
                    assert rpc("namedLinkCapabilities", {}, auth=False)[0] == 401
                    assert not wire, "capability discovery must not contact the control Worker"
                    status, root = call(port, "POST", "/api/session", {"location": {"directory": str(main_directory)}})
                    assert status == 200, root
                    status, info = call(port, "POST", "/api/session", {"location": {"directory": str(main_directory if cross_project else project)},
                                             "parentID": root["data"]["id"]})
                    assert status == 200
                    assert info["data"]["parentID"] == root["data"]["id"]
                    if cross_project:
                        assert call(port, "POST", "/api/session/" + info["data"]["id"] + "/move",
                                    {"directory": str(project), "delivery": None}) == (204, None)
                        info = call(port, "GET", "/api/session/" + info["data"]["id"])[1]
                        assert info["data"]["parentID"] == root["data"]["id"]
                    status, control = call(port, "POST", "/api/session", {"location": {"directory": str(project)}})
                    assert status == 200
                    root_id, worker_id, control_id = root["data"]["id"], info["data"]["id"], control["data"]["id"]
                    assert len({root_id, worker_id, control_id}) == 3
                    if worktree:
                        locations = [call(port, "GET", scoped("/api/location", directory))
                                     for directory in (project, main_directory, moved_directory, other)]
                        assert all(status == 200 for status, _ in locations), locations
                        ids = [place["project"]["id"] for _, place in locations]
                        assert ids[1] == root["data"]["projectID"] and ids[0] == info["data"]["projectID"], locations
                        if cross_project:
                            assert ids[0] != ids[1] and ids[0] == control["data"]["projectID"], locations
                            assert not (main_directory / ".git").exists()
                        else:
                            assert ids[0] == ids[1] == ids[2], locations
                        assert ids[3] != ids[0], locations
                    files = {ENTRY: '<!doctype html><h1>Invented</h1><script src="extra.js"></script><script>fetch("data.json")</script>',
                             "extra.js": 'document.title="Invented extra"',
                             "data.json": json.dumps({"value": "Invented data " * 5100}),
                             "unreferenced.txt": "Do not include bytes outside the dependency graph"}
                    base = "/api/experimental/artifacts"
                    status, page = call(port, "POST", scoped(base), {"title": "Fall Budget", "provider": "local",
                                           "sessionID": info["data"]["id"], "entry": ENTRY, "files": files})
                    assert status == 200
                    aid = page["data"]["id"]
                    status, contents = call(port, "GET", base + "/" + aid)
                    assert status == 200 and contents["data"]["omitted"]["data.json"] == len(files["data.json"])
                    identity = {"artifactID": aid}
                    assert rpc("namedLinkState", identity, other) == (200, {
                        "output": {"problem": "Artifact location is not verified"}})
                    assert not wire
                    assert rpc("namedLinkState", identity) == (200, {"output": {}})
                    assert wire[-1][0] == "GET"
                    good = {**identity, "sourceUpdatedAt": page["data"]["time"]["updated"], "sourceDigest": digest(ENTRY, files)}
                    assert rpc("publishNamedLink", {**good, "sourceDigest": "a" * 64}) == (200, {
                        "output": {"problem": "The source bytes no longer match the review"}})
                    assert len(wire) == 1, "unconfirmed source reached owner ingress"
                    status, stored = rpc("publishNamedLink", good)
                    assert status == 200 and stored["output"].get("share"), stored
                    assert stored["output"]["share"]["url"] == f"{VISITOR}/s/{IDENTITY}/"
                    _, path, body = next(request for request in wire if request[0] == "PUT")
                    json_data = base64.b64encode(files["data.json"].encode()).decode()
                    assert "Invented extra" in body and json_data in body and 'src="extra.js"' not in body
                    assert files["unreferenced.txt"] not in body and "MessageChannel" in body
                    assert rpc("namedLinkComments", identity) == (200, {"output": {"comments": []}})
                    share_id = path.split("/")[2]
                    release = shares[share_id]["release"]
                    status, active = rpc("namedLinkState", identity)
                    assert status == 200 and active["output"]["share"] == {
                        **stored["output"]["share"], "sourceUpdatedAt": good["sourceUpdatedAt"],
                        "sourceDigest": good["sourceDigest"],
                    }, active
                    if also_public:
                        public_files = {ENTRY: "<h1>Reviewed public copy</h1>"}
                        status, prepared = public_rpc("preparePublicLink", {
                            **good, "entry": ENTRY, "bundleDigest": digest(ENTRY, public_files),
                        })
                        assert status == 200, prepared
                        intent = prepared["output"]["intent"]
                        entry = f"__unbound_release/{intent}/{ENTRY}"
                        status, public_page = call(port, "POST", scoped(base), {
                            "title": "Public fixture", "provider": "cloudflare", "visibility": "public",
                            "entry": entry, "files": {
                                entry: public_files[ENTRY], "0-unbound-copy.json": json.dumps({"of": aid, "intent": intent}),
                            },
                        })
                        assert status == 200, public_page
                        pair = {**identity, "publicationID": public_page["data"]["id"]}
                        def active_public():
                            status, response = public_rpc("shareSettings", pair)
                            if status == 200 and response["output"]["state"] == "active":
                                return response["output"]
                        public_active = until(active_public, "public fixture did not confirm its distinct release")
                        assert public_active["release"] != release
                        public_target = {**pair, "release": public_active["release"], "commentID": "1"}
                        target_status, public_destination = public_rpc("resolveVisitorCommentDestination", public_target)
                        assert target_status == 200, public_destination
                        verified = {"sessionID": root_id, "sourceSessionID": worker_id}
                        assert public_destination["output"] == verified, "public feedback must bind author and main"
                        assert public_active["sourceDigest"] == good["sourceDigest"]
                        assert public_active["sourceUpdatedAt"] == good["sourceUpdatedAt"]
                    if worktree:
                        move = "/api/session/" + root_id + "/move"
                        assert call(port, "POST", move, {"directory": str(moved_directory), "delivery": None}) == (204, None)
                        moved = call(port, "GET", "/api/session/" + root_id)[1]["data"]
                        assert moved["location"]["directory"] == str(moved_directory) and moved["projectID"] == ids[2], moved
                    edited_files = {**files, ENTRY: "<h1>New edit, not shared</h1>"}
                    status, edited = call(port, "PATCH", scoped(base + "/" + aid), {"files": edited_files})
                    assert status == 200 and edited["data"]["time"]["updated"] != good["sourceUpdatedAt"], edited
                    assert rpc("namedLinkState", identity) == (200, active), "unshared edits changed the named source witness"
                    if live_upgrade:
                        # One running server: the save must hand the feed to the new package.
                        assert "sessionID" not in rpc("resolveVisitorCommentDestination", {
                            **identity, "publicationID": IDENTITY, "release": release, "commentID": "1"}, other)[1]["output"]
                        until(lambda: f"prior-plugin {other}" in setups.read_text().splitlines(),
                              "prior plugin not installed at the second location", 30)
                        config_file = home / ".config/opencode/opencode.json"
                        pending = config_file.with_name("fixture-next.json")
                        pending.write_bytes(config_file.read_bytes().replace(first_plugin.as_uri().encode(),
                                                                            fixture_plugin.as_uri().encode()))
                        os.replace(pending, config_file)
                        def swapped():
                            rpc("namedLinkState", identity)
                            rpc("namedLinkState", identity, other)
                            return {f"plugin {project}", f"plugin {other}"} <= set(setups.read_text().splitlines())
                        until(swapped, "candidate plugin not installed at both locations", 40)
                        time.sleep(3)
                    sender = "verified@example.org"
                    comments[share_id] = {"1": {"id": "1", "generation": IDENTITY, "release": release,
                        "email": sender, "at": 1700000000000, "message": "Private fixture comment",
                        "state": "open", "entry": ENTRY,
                        "anchor": {"x": .25, "y": .2, "width": 390, "height": 844}}}
                    # Stock runs push hooks only while a phone is registered. This one's relay is unreachable.
                    registered = call(port, "PUT", "/api/experimental/push/device/7d0f6b59-2a0c-4f55-9c57-7a6f1d0e4b11", {
                        "callbackURL": "https://localhost:1/fixture", "expiresAt": int(time.time() * 1000) + 10**9,
                        "publicKey": "BGb23DN7qel5GKUu8ERm/uwRwcd+h/5a1Qmz3cZfYFnTyllq9vft3JZbLyXKbhlZhU4fX/ugz8ZYouSvf+FSuEI=",
                        "platform": "ios", "name": "Fixture"})
                    assert registered[0] == 200, registered
                    feed.append({"id": "1", "kind": "created", "shareID": share_id, "commentID": "1",
                                 "generation": IDENTITY, "release": release})
                    until(lambda: events, "named feedback did not reach the stock event stream")
                    until(lambda: pushes.stat().st_size, "named feedback did not submit the stock push")
                    status, listed = rpc("namedLinkComments", identity)
                    assert status == 200 and listed["output"].get("comments"), (listed, [(method, path) for method, path, _ in wire])
                    assert listed["output"]["comments"][0]["verifiedEmail"] == sender
                    target = {**identity, "publicationID": IDENTITY, "release": release, "commentID": "1"}
                    status, destination = rpc("resolveVisitorCommentDestination", target)
                    assert (status, destination) == (200, {
                        "output": {"sessionID": root_id, "sourceSessionID": worker_id}}), destination
                    assert rpc("resolveVisitorCommentDestination", {**target, "commentID": "987"})[1]["output"].get("sessionID") is None
                    assert rpc("resolveVisitorCommentDestination", {**target, "release": IDENTITY})[1]["output"].get("sessionID") is None
                    assert listed["output"]["comments"][0]["publicationID"] == IDENTITY
                    notice = json.loads(pushes.read_text().splitlines()[0])
                    marked = [json.loads(line) for line in until(lambda: hooked.read_text(), "no stock push hook ran").splitlines()]
                    assert marked == [{"id": notice["id"], "data": {"kind": "unbound.named-links.visitor.v1"}}], marked
                    tap = {"pushID": notice["id"], "sessionID": root_id}
                    retained = {k: v for k, v in listed["output"]["comments"][0].items() if k != "version"}
                    opened = {**tap, "artifactID": aid, "directory": str(project), "sourceSessionID": worker_id,
                              "comment": retained}
                    assert rpc("resolveVisitorAlert", tap) == (200, {"output": opened})
                    if contract:
                        def set_contract_state(state):
                            if state == "unavailable":
                                exact_reader.clear()
                            else:
                                exact_reader.set()
                            if state == "deleted":
                                deleted.add((share_id, "1"))
                            else:
                                deleted.discard((share_id, "1"))
                        contract(rpc, target, tap, listed["output"]["comments"][0], opened, set_contract_state)
                        set_contract_state("unavailable")
                    assert "status" not in rpc("readVisitorComment", target)[1]["output"], "missing authority support isn't deletion"
                    exact_reader.set()
                    assert rpc("readVisitorComment", target) == (200, {"output": {
                        "status": "current", "comment": listed["output"]["comments"][0]}})
                    deleted.add((share_id, "1"))
                    assert rpc("readVisitorComment", target) == (200, {"output": {"status": "deleted", "comment": None}})
                    assert "status" not in rpc("readVisitorComment", {**target, "release": IDENTITY})[1]["output"]
                    assert "status" not in rpc("readVisitorComment", target, other)[1]["output"]
                    assert rpc("resolveVisitorAlert", tap) == (200, {"output": {**tap, "artifactID": aid,
                        "directory": str(project), "sourceSessionID": worker_id,
                        "commentDeleted": True, "comment": None, "problem": None}})
                    deleted.clear()
                    assert rpc("resolveVisitorAlert", {**tap, "pushID": tap["pushID"] + "0"}) == (200, {"output": {}})
                    assert listed["output"]["comments"][0]["release"] == release
                    assert call(port, "GET", scoped(base + "/" + aid))[1]["data"]["info"]["sessionID"] == worker_id
                    if also_public:
                        assert public_rpc("shareSettings", pair) == (200, {"output": public_active})
                        assert public_rpc("resolveVisitorCommentDestination", public_target) == (200, destination)
                        print("Same artifact and exact stock main chat proved across public and named releases")
                    assert "sessionID" not in rpc("resolveVisitorCommentDestination", target, other)[1]["output"]
                    change = {**target, "expectedState": "open", "state": "done"}
                    assert rpc("setVisitorCommentState", change)[1]["output"]["comment"]["state"] == "done"
                    assert "comment" not in rpc("setVisitorCommentState", change)[1]["output"]
                    until(lambda: len(events) == 2, "done did not send the same change event")
                    for event in events:
                        assert event["data"] == identity, event
                        assert event["location"]["directory"] == str(project), event
                    payloads = [json.loads(line) for line in pushes.read_text().splitlines()]
                    assert len(payloads) == 1 and claims == {"1"}, (payloads, claims)
                    assert payloads[0]["sessionID"] == root_id
                    project_name = "moved-main" if cross_project else "Alderwick"
                    assert payloads[0]["title"] == f"Comment on Fall Budget · {project_name}", payloads
                    assert payloads[0]["body"] == "verified@example.org: Private fixture comment", payloads
                    if worktree:
                        assert call(port, "POST", move, {"directory": str(other), "delivery": None}) == (204, None)
                        moved = call(port, "GET", "/api/session/" + root_id)[1]["data"]
                        assert moved["location"]["directory"] == str(other) and moved["projectID"] == ids[3], moved
                        assert rpc("resolveVisitorCommentDestination", target) == (200, destination)
                        if also_public:
                            assert public_rpc("resolveVisitorCommentDestination", public_target) == (200, destination)
                        archive = "/api/session/" + worker_id
                        archive_status, archived = call(port, "PATCH", scoped(archive), {"archived": True})
                        assert archive_status in (200, 204), (archive_status, archived)
                        worker = call(port, "GET", archive)[1]["data"]
                        assert worker["time"].get("archived") is not None, worker
                        assert call(port, "GET", "/api/session/" + control_id)[1]["data"]["projectID"] == ids[0]
                        # Workers are archived all the time: the comment still reaches its main chat.
                        def reaches_main(why):
                            assert rpc("resolveVisitorCommentDestination", target) == (200, destination), why
                            assert rpc("resolveVisitorAlert", tap)[1]["output"].get("artifactID") == aid, why
                            if also_public:
                                assert public_rpc("resolveVisitorCommentDestination", public_target) == (200, destination), why
                        reaches_main("archived worker")
                        comments[share_id]["2"] = {**comments[share_id]["1"], "id": "2", "message": "After archiving"}
                        feed.append({"id": str(len(feed) + 1), "kind": "created", "shareID": share_id, "commentID": "2",
                                     "generation": IDENTITY, "release": release})
                        until(lambda: len(pushes.read_text().splitlines()) == 2,
                              "a comment on an archived worker's page sent no alert")
                        # An archived worker's folder is usually removed afterwards.
                        git_fixture(repository, "worktree", "remove", "--force", project)
                        assert not project.exists()
                        reaches_main("archived worker whose worktree is gone")
                        archive_status, _ = call(port, "PATCH", "/api/session/" + root_id, {"archived": True})
                        assert archive_status in (200, 204), archive_status
                        assert "sessionID" not in rpc("resolveVisitorCommentDestination", target)[1]["output"]
                        assert rpc("resolveVisitorAlert", tap) == (200, {"output": {}})
                        if also_public:
                            assert "sessionID" not in public_rpc("resolveVisitorCommentDestination", public_target)[1]["output"]
                        assert rpc("namedLinkComments", identity)[1]["output"]["comments"][0]["id"] == "1"
                        assert rpc("manageNamedLink", {**identity, "operation": "stop", "expectedVersion": active["output"]["share"]["version"]}) == (
                            200, {"output": {"stoppedVersion": active["output"]["share"]["version"]}})
                        assert rpc("namedLinkState", identity)[1]["output"].get("stoppedVersion") == active["output"]["share"]["version"]
                        print("Stock Git worktree: pinned main followed native ancestry across project moves; "
                              "an archived, removed worker still reached it; an archived main and an unrelated chat did not")
                    if delete_retry:
                        failing_stops.set()
                        delete_target = aid
                        status, response = call(port, "POST", "/api/session/" + control_id + "/prompt",
                                                {"text": "Delete the fixture artifact."})
                        assert status in (200, 204), response
                        warning = until(lambda: delete_messages, "agent did not see native delete result")
                        assert "couldn’t confirm that its link for specific people closed" in json.dumps(
                            warning, ensure_ascii=False), warning
                        assert call(port, "GET", base + "/" + aid)[0] == 404
                        assert stop_attempts and stop_attempts[0] == (release, IDENTITY, True), stop_attempts
                        assert not shares[share_id]["stopped"]
                        failing_stops.clear()
                        until(lambda: shares[share_id]["stopped"], "the durable retry did not close the deleted artifact's link")
                        assert stop_attempts[-1] == (release, IDENTITY, False), stop_attempts
                        print("Stock native delete closed its exact named release after an authority outage")
                    assert not model_calls, model_calls
                    assert TOKEN not in log.read_text()
                finally:
                    process.terminate()
                    process.wait(timeout=10)
            finally:
                ending.set()
                owner.shutdown()
                thread.join(timeout=5)
    print("Stock 2.6.7: reviewed bytes, stable release witness, verified main chat, comment CAS, two scoped events, one push, no model")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stock_binary")
    parser.add_argument("--plugin-dir", type=Path, default=HERE)
    parser.add_argument("--also-public", action="store_true", help="exercise both providers in the same stock fixture")
    parser.add_argument("--worktree", action="store_true", help="publish from a real Git worktree and move the main chat")
    parser.add_argument("--cross-project", action="store_true", help="move a native child of a plain-folder main into another repository")
    parser.add_argument("--live-upgrade", type=Path,
                        help="start on this prior package, then save the candidate without a restart")
    parser.add_argument("--delete-retry", action="store_true",
                        help="exercise native agent deletion and recovery after a temporary authority outage")
    args = parser.parse_args()
    if args.delete_retry and (args.worktree or args.cross_project):
        parser.error("--delete-retry requires the plain folder fixture")
    main(args.stock_binary, args.plugin_dir, args.also_public, args.worktree or args.cross_project, args.cross_project,
         args.live_upgrade, delete_retry=args.delete_retry)
