#!/usr/bin/env python3
"""Stock 2.6.7 + production owner plugin code with disposable loopback transports."""
import base64
import hashlib
import http.server
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

HERE = Path(__file__).resolve().parent
SHA = "e92f7128630d206bd32ae5a8e9adfed106b1c97082ffdc591e742ae6a396d34f"
PLUGIN = """
import fs from "node:fs/promises"
import { existsSync } from "node:fs"
import { readNativeArtifact } from OWNER
import { installPublicOwner } from RUNTIME
import { guardedPublisher } from PUBLISHER
const setup = CONFIG
export default { id: "unbound.public-links", async setup(ctx) {
 try {
  await fs.appendFile(setup.pushes + ".setup", setup.label + " " + ctx.location.directory + "\\n")
  const native = readNativeArtifact(setup.native, setup.authorization)
  const authority = async (op, body) => {
    const r = await fetch(setup.control + "/" + op, { method: "POST", body: JSON.stringify(body) })
    if (!r.ok) throw Object.assign(new Error("Fixture control refused " + op), { status: r.status })
    const result = await r.json() ?? undefined
    if (op === "seal" && existsSync(setup.interrupt)) {
      await fs.writeFile(setup.sealed, JSON.stringify(body))
      await new Promise(() => {}) // the test kills this fixture before the provider can return to Stock
    }
    return result
  }
  authority.watch = () => new WebSocket(setup.control.replace(/^http:/, "ws:") + "/watch", {
    headers: { Authorization: "Bearer loopback-websocket-fixture" },
  })
  const push = ctx.experimental.push
  const observed = { ...ctx, experimental: { ...ctx.experimental, push: { hook: (...args) => push.hook(...args), send: async (data) => {
    await push.send(data)
    await fs.appendFile(setup.pushes, JSON.stringify(data) + "\\n")
  } } } }
  const runtime = await installPublicOwner(observed, { authority, native, identity: setup.native,
    clock: { now: () => Date.now() + (existsSync(setup.advance) ? 121_000 : 0), set: setTimeout, clear: clearTimeout },
  })
  // Registered after the plugin's own hook, so it sees what stock is about to seal for a phone.
  await push.hook("send", (event) => fs.appendFile(setup.pushes + ".hooked", JSON.stringify({ id: event.id, data: event.data }) + "\\n"))
  const make = async (input) => ({ url: input.guard.shell + "/", receipt: { script: input.guard.release } })
  const base = {
    id: "cloudflare", name: "Fixture", capabilities: ["static"], audiences: ["public"], defaultAudience: "public",
    prompt: "Loopback fixture", destination: async () => "fixture", create: make, update: (_, input) => make(input),
    delete: async () => fs.appendFile(setup.pushes, JSON.stringify({ cleanup: true }) + "\\n"),
  }
  const publisher = guardedPublisher(base, {
    authority, native, scope: ctx.location.directory, domain: "example.invalid", controlWorker: "fixture",
    storage: ctx.storage, wake: runtime.wake, namespace: runtime.namespace, review: runtime.review,
  })
  runtime.setCleanup(publisher.cleanup)
  await ctx.experimental.artifact.transform((editor) => editor.add(publisher))
  return runtime.dispose
 } catch (error) { await fs.appendFile(setup.errors, String(error.stack ?? error) + "\\n"); throw error }
} }
"""


def main(binary: str, scoped_recovery=False, ancestry=False, legacy_upgrade=None, live_upgrade=(), contract=None):
    with open(binary, "rb") as file:
        assert hashlib.file_digest(file, "sha256").hexdigest() == SHA, "Wrong stock binary"
    records, comments, cursors, connections = {}, [], [], []
    claims, buckets = set(), set()
    exact = {"status": "unavailable"}
    checkpoint = "0"
    ending = threading.Event()

    class Control(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_): pass

        def do_GET(self):
            if self.path == "/watch":
                self.protocol_version = "HTTP/1.1"
                if self.headers.get("Authorization") != "Bearer loopback-websocket-fixture":
                    self.send_error(401)
                    return
                key = self.headers["Sec-WebSocket-Key"]
                accept = hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
                self.send_response(101)
                self.send_header("Connection", "Upgrade")
                self.send_header("Upgrade", "websocket")
                self.send_header("Sec-WebSocket-Accept", base64.b64encode(accept).decode())
                self.end_headers()
                connections.append("authenticated")
                self.close_connection = True
                last = -1
                try:
                    while not ending.is_set():
                        if len(comments) != last:
                            last = len(comments)
                            self.wfile.write(b"\x81\x07changed")
                            self.wfile.flush()
                        ending.wait(.1)
                except OSError:
                    pass
                return
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"{}")

        def do_POST(self):
            nonlocal checkpoint
            obj = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            op, status, output = self.path[1:], 200, {}
            assert not {"sourceUpdatedAt", "sourceDigest", "sourceVersion", "sourceWitness"}.intersection(obj), obj
            pub = obj.get("publicationID")
            if op == "reserve":
                if scoped_recovery and any(r["artifactID"] == obj["artifactID"] and r["state"] != "stopped" for r in records.values()):
                    status = 409
                else:
                    records[pub] = {**obj, "state": "reserved", "allowComments": False}
            elif op == "record":
                output = records.get(pub)
            elif op == "activate":
                assert records[pub]["sealed"] == obj["release"], obj
                records[pub].update(state="active", release=obj["release"], version=obj.get("version"))
            elif op == "claimUpdate":
                assert records[pub]["release"] == obj["previousRelease"], obj
            elif op == "seal":
                records[pub]["sealed"] = obj["release"]
            elif op == "discard" and scoped_recovery:
                assert obj["generation"] == records[pub]["generation"] and obj["release"] == records[pub]["release"]
                records[pub]["state"] = "stopped"
                output = {"discarded": True, "keepShell": False}
            elif op == "settings":
                output = {"allowComments": records[pub]["allowComments"], "release": records[pub]["release"]}
            elif op == "set":
                records[pub]["allowComments"] = obj["allowComments"]
                output = {"allowComments": obj["allowComments"]}
            elif op == "stop":
                assert obj["generation"] == records[pub]["generation"], obj
                records[pub]["state"] = "stopped"
                output = {"stopped": True}
            elif op == "list":
                output = {"comments": [c["comment"] for c in comments
                                       if c["artifactID"] == obj["artifactID"] and int(c["id"]) > int(obj.get("after", "0"))]}
            elif op == "commentExists":
                assert set(obj) == {"id", "release", "artifactID", "publicationID"}, obj
                output = {"exists": any(all(row[k] == value for k, value in obj.items()) for row in comments)}
            elif op == "readVisitorComment" and contract:
                target = {name: obj[name] for name in ("artifactID", "publicationID", "release")}
                row = next((row for row in comments if row["id"] == obj["commentID"] and
                            all(row[name] == value for name, value in target.items())), None)
                if not row or exact["status"] == "unavailable":
                    status = 404
                elif exact["status"] == "deleted":
                    output = {"status": "deleted"}
                else:
                    output = {"status": "current", "comment": row["comment"]}
            elif op == "feed":
                cursors.append(checkpoint)
                output = {"after": checkpoint, "events": [{k: row[k] for k in ("id", "artifactID", "publicationID", "release")}
                                      for row in comments if int(row["id"]) > int(checkpoint)]}
            elif op == "ackFeed":
                checkpoint = str(max(int(checkpoint), int(obj["id"])))
                output = {"after": checkpoint}
            elif op == "claimAlert":
                assert set(obj) == {"id", "release", "bucket"} and len(obj["bucket"]) == 64
                # A live upgrade checks which code sends each alert, so each comment may claim one.
                output = {"claimed": obj["id"] not in claims if live_upgrade else not claims and obj["bucket"] not in buckets}
                claims.add(obj["id"])
                if output["claimed"] and not live_upgrade:
                    buckets.add(obj["bucket"])
            else:
                status = 404
            self.send_response(status)
            self.end_headers()
            self.wfile.write(json.dumps(output).encode())

    control = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Control)
    threading.Thread(target=control.serve_forever, daemon=True).start()
    try:
        run_stock(binary, control.server_port, records, comments, cursors, connections, scoped_recovery, ancestry, legacy_upgrade,
                  live_upgrade, contract, exact)
    finally:
        ending.set()
        control.shutdown()
        control.server_close()


def run_stock(binary, control_port, records, comments, cursors, connections, scoped_recovery=False, ancestry=False,
              legacy_upgrade=None, live_upgrade=(), contract=None, exact=None):
    scratch = os.environ.get("PUBLIC_LINK_TEST_TMPDIR", "/tmp/opencode")
    with tempfile.TemporaryDirectory(prefix="public-stock.", dir=scratch) as tmp:
        root = Path(tmp)
        home, project, other, plugin = (root / path for path in ("home", "Alderwick", "other", "plugin"))
        for path in (home / ".config/opencode", project, other, plugin, root / "tmp"):
            path.mkdir(parents=True)
        if ancestry:
            plain_main, moved_main = root / "plain-main", root / "moved-plain-main"
            plain_main.mkdir()
            moved_main.mkdir()
            git = ["git", "-c", "core.hooksPath=/dev/null", "-c", "user.name=Fixture",
                   "-c", "user.email=fixture@example.invalid", "-C", str(project)]
            subprocess.run([*git, "init", "--quiet"], check=True, capture_output=True)
            subprocess.run([*git, "commit", "--allow-empty", "--no-gpg-sign", "-m", "Fixture repo"],
                           check=True, capture_output=True)
            worker = root / "repo-worktree"
            subprocess.run([*git, "worktree", "add", "-b", "fixture-worker", str(worker)], check=True, capture_output=True)
            assert (worker / ".git").is_file() and not (plain_main / ".git").exists()
            project = worker
        pushes, log = root / "pushes.jsonl", root / "opencode.log"
        pushes.touch()
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        native = f"http://127.0.0.1:{port}"
        control = f"http://127.0.0.1:{control_port}"
        auth = "Basic " + base64.b64encode(b"opencode:fixture-only").decode()
        def fixture_plugin(directory, package):
            directory.mkdir(exist_ok=True)
            source = PLUGIN
            for label, value in {
                "OWNER": str(package / "public-owner.mjs"), "RUNTIME": str(package / "public-runtime.mjs"),
                "PUBLISHER": str(package / "guarded-publisher.mjs"),
                "CONFIG": dict(native=native, control=control, authorization=auth, pushes=str(pushes), errors=str(log),
                               interrupt=str(root / "interrupt"), sealed=str(root / "sealed"), advance=str(root / "advance"),
                               label=package.name),
            }.items():
                source = source.replace(label, json.dumps(value), 1)
            (directory / "index.mjs").write_text(source)
            (directory / "package.json").write_text(json.dumps({
                "name": "public-stock-test", "version": "0.0.0", "type": "module",
                "exports": {".": "./index.mjs", "./server": "./index.mjs"},
            }))
        fixture_plugin(plugin, HERE)
        prior = root / "prior-plugin"
        if legacy_upgrade:
            fixture_plugin(prior, legacy_upgrade)
        # One running server: each settings save replaces the plugin without a restart.
        steps = []
        for number, package in enumerate((*live_upgrade, HERE) if live_upgrade else ()):
            directory = root / f"live-{number}"
            fixture_plugin(directory, package)
            steps.append((package.name, directory))
        config_file = home / ".config/opencode/opencode.json"
        config_file.write_text(json.dumps({
            "plugins": [(steps[0][1] if steps else prior if legacy_upgrade else plugin).as_uri()], "experimental": {"artifacts": not scoped_recovery}, "model": "fixture/m",
            "providers": {"fixture": {"package": "@opencode/ai/providers/openai-compatible",
                                     "settings": {"baseURL": control + "/v1", "apiKey": "fixture"},
                                     "models": {"m": {"name": "Fixture"}}}},
            "permissions": [{"action": "*", "resource": "*", "effect": "allow"}],
        }))
        if scoped_recovery:
            (project / "opencode.json").write_text(json.dumps({"experimental": {"artifacts": True}}))
        env = {"PATH": os.environ["PATH"], "HOME": str(home), "TMPDIR": str(root / "tmp"),
               "OPENCODE_PASSWORD": "fixture-only", "OPENCODE_DISABLE_AUTOUPDATE": "1",
               "OPENCODE_DISABLE_MODELS_FETCH": "1", "OPENCODE_MODELS_URL": control, "OPENCODE_LOG_LEVEL": "DEBUG"}
        if network_shim := os.environ.get("PUBLIC_LINK_TEST_NETWORK_SHIM"):
            env.update(LD_PRELOAD=network_shim, FIXTURE_EGRESS_PORTS=f"{port},{control_port}", UV_USE_IO_URING="0")

        def call(method, path, body=None, authorized=True):
            headers = {"Content-Type": "application/json"}
            if authorized:
                headers["Authorization"] = auth
            req = urllib.request.Request(native + path, None if body is None else json.dumps(body).encode(), headers, method=method)
            try:
                with urllib.request.urlopen(req, timeout=12) as response:
                    data = response.read()
                    return response.status, json.loads(data) if data else None
            except urllib.error.HTTPError as error:
                return error.code, error.read().decode()

        def until(action, label, limit=35):
            until_time = time.monotonic() + limit
            while time.monotonic() < until_time:
                try:
                    if answer := action(): return answer
                except OSError:
                    pass
                time.sleep(.15)
            raise AssertionError(f"{label}\n{log.read_text()[-5000:]}")

        def start():
            with log.open("a") as out:
                process = subprocess.Popen([binary, "--print-logs", "serve", "--hostname", "127.0.0.1", "--port", str(port)],
                                           cwd=root if scoped_recovery else project, env=env, stdout=out, stderr=subprocess.STDOUT)
            return process

        def stop(process):
            process.terminate()
            process.wait(10)

        base = "/api/experimental/artifacts"
        loc = lambda directory: "?" + urllib.parse.urlencode({"location[directory]": directory})
        rpc = lambda name, payload, directory=project, authorized=True: call(
            "POST", "/api/rpc/unbound.public-links/" + name + loc(directory), {"input": payload}, authorized)
        made = lambda body: call("POST", base + loc(project), body)
        posted = lambda path: [json.loads(line) for line in pushes.read_text().splitlines() if path in line]
        def loaded(directory):
            status, response = call("GET", "/api/plugin" + loc(directory))
            return status == 200 and "unbound.public-links" in str(response)
        def digest(entry, files):
            sha = lambda value: hashlib.sha256(value.encode()).hexdigest()
            return sha(sha(entry) + "\n" + "".join(sorted(path.encode().hex() + ":" + sha(data) + "\n"
                                                        for path, data in files.items())))

        if scoped_recovery:
            def first_share(art):
                entry = "index.html"
                data = "<h1>Private project</h1>"
                content_digest = digest(entry, {entry: data})
                status, prepared = rpc("preparePublicLink", {
                    "artifactID": art["id"], "sourceUpdatedAt": art["time"]["updated"], "entry": entry,
                    "sourceDigest": content_digest, "bundleDigest": content_digest,
                })
                assert status == 200, prepared
                intent = prepared["output"]["intent"]
                path = f"__unbound_release/{intent}/{entry}"
                return {"title": "Scoped publication", "visibility": "public", "provider": "cloudflare", "entry": path,
                        "files": {path: data, "0-unbound-copy.json": json.dumps({"of": art["id"], "intent": intent})}}

            process = start()
            try:
                until(lambda: call("GET", "/api/info")[0] == 200, "fixture did not start")
                until(lambda: loaded(project), "project plugin unavailable", 15)
                assert call("GET", base + "/providers")[0] == 403
                status, local = made({"title": "Scoped source", "provider": "local", "visibility": "local",
                                      "files": {"index.html": "<h1>Private project</h1>"}})
                assert status == 200, local
                art = local["data"]
                body = first_share(art)
                (root / "interrupt").touch()
                def publish_until_killed():
                    try:
                        made(body)
                    except OSError:
                        pass  # Stock must not finish this request.
                request = threading.Thread(target=publish_until_killed, daemon=True)
                request.start()
                def sealed_publication():
                    path = root / "sealed"
                    try: return json.loads(path.read_text())
                    except (FileNotFoundError, json.JSONDecodeError): return None
                candidate = until(sealed_publication, "did not reach sealed-before-native-commit barrier", 10)["publicationID"]
                assert records[candidate]["state"] == "reserved" and records[candidate]["sealed"]
                assert call("GET", base + "/" + candidate)[0] == 403
                status, body = call("GET", base + "/" + candidate + loc(project))
                assert status == 404 and json.loads(body) == {
                    "_tag": "ArtifactNotFoundError", "artifactID": candidate, "message": f"Artifact not found: {candidate}",
                }, (status, body)
            finally:
                process.kill()
                process.wait(10)
            request.join(10)
            assert not request.is_alive()
            (root / "interrupt").unlink()
            (root / "advance").touch()
            process = start()
            try:
                until(lambda: loaded(project), "project plugin unavailable after restart", 15)
                until(lambda: records[candidate]["state"] == "stopped", "project-scoped recovery did not close the sealed candidate", 8)
                until(lambda: posted("cleanup"), "recovery did not retire the sealed candidate's resources", 8)
                assert call("GET", base + "/" + candidate + loc(project))[0] == 404
                (root / "advance").unlink()
                status, fresh = made(first_share(art))
                assert status == 200, fresh
                assert fresh["data"]["id"] != candidate
                pair = {"artifactID": art["id"], "publicationID": fresh["data"]["id"]}
                assert rpc("shareSettings", pair) == (200, {"output": {
                    "state": "active", "allowComments": False, "release": records[pair["publicationID"]]["release"],
                    "sourceUpdatedAt": art["time"]["updated"],
                    "sourceDigest": digest("index.html", {"index.html": "<h1>Private project</h1>"}),
                }})
                assert records[candidate]["state"] == "stopped"
            finally:
                stop(process)
            print("PASS: root artifacts off; project recovery retires a sealed interrupted first share, then permits a fresh share")
            return

        process = start()
        try:
            until(lambda: call("GET", "/api/info")[0] == 200, "fixture did not start")
            until(lambda: loaded(project), "public owner plugin unavailable", 15)
            provider = call("GET", base + "/providers" + loc(project))
            assert "cloudflare" in str(provider), (provider, log.read_text()[-4000:])
            main_directory = plain_main if ancestry else project
            status, s = call("POST", "/api/session", {"location": {"directory": str(main_directory)}})
            assert status == 200, s
            session_id = source_session = s["data"]["id"]
            if ancestry:
                status, child = call("POST", "/api/session", {"parentID": session_id,
                                                              "location": {"directory": str(plain_main)}})
                assert status == 200 and child["data"]["parentID"] == session_id, child
                source_session = child["data"]["id"]
                assert child["data"]["projectID"] == s["data"]["projectID"]
                move_author = "/api/session/" + source_session + "/move"
                assert call("POST", move_author, {"directory": str(project), "delivery": None}) == (204, None)
                moved_child = call("GET", "/api/session/" + source_session)[1]["data"]
                assert moved_child["parentID"] == session_id
                status, folder = call("GET", "/api/location" + loc(project))
                assert status == 200 and folder["directory"] == str(project)
                assert moved_child["projectID"] == folder["project"]["id"]
                assert moved_child["projectID"] != s["data"]["projectID"]
                print("Fixture: plain native main and moved linked-worktree author have different native project IDs", flush=True)
            status, a = made({"title": "Fall Budget", "sessionID": source_session, "files": {"index.html": "<h1>Original</h1>"}, "provider": "local"})
            assert status == 200, a
            art = a["data"]["id"]
            assert call("GET", base + "/" + art)[1]["location"]["directory"] == str(project)
            source_witness = {
                "sourceUpdatedAt": a["data"]["time"]["updated"],
                "sourceDigest": digest("index.html", {"index.html": "<h1>Original</h1>"}),
            }
            def reviewed(data, pub=None):
                request = {"artifactID": art, "sourceUpdatedAt": a["data"]["time"]["updated"], "entry": "index.html",
                           "sourceDigest": digest("index.html", {"index.html": "<h1>Original</h1>"}),
                           "bundleDigest": digest("index.html", {"index.html": data})}
                if pub:
                    existing = call("GET", base + "/" + pub)[1]
                    request.update(publicationID=pub, expectedPublicationEntry=existing["data"]["info"]["entry"])
                status, prepared = rpc("preparePublicLink", request)
                assert status == 200, (prepared, log.read_text()[-4500:])
                intent = prepared["output"]["intent"]
                entry = "__unbound_release/" + intent + "/index.html"
                return {"entry": entry, "files": {entry: data, "0-unbound-copy.json": json.dumps({"of": art, "intent": intent})}}
            bad = made({"title": "Unreviewed", "files": {"index.html": "no"}, "provider": "cloudflare", "visibility": "public"})
            assert bad[0] >= 400
            status, p = made({"title": "Fixture", **reviewed("<h1>Public</h1>"), "provider": "cloudflare", "visibility": "public"})
            assert status == 200, (p, log.read_text()[-6000:], [f.read_text()[-5000:] for f in home.glob(".local/share/opencode/log/*.log")])
            pub = p["data"]["id"]
            pair = {"artifactID": art, "publicationID": pub}
            assert rpc("shareSettings", pair) == (200, {"output": {
                "allowComments": False, "state": "active", "release": records[pub]["release"],
                **({} if legacy_upgrade or live_upgrade else source_witness),
            }})
            until(lambda: loaded(other), "public owner plugin unavailable at the other location", 15)
            until(lambda: connections == ["authenticated"], "expected one authenticated loopback WebSocket for both projects", 3)
            assert rpc("shareSettings", pair, other)[0] >= 400
            assert rpc("shareSettings", pair, authorized=False)[0] == 401
            assert rpc("setShareSettings", {**pair, "allowComments": True}) == (200, {"output": {"allowComments": True}})
            old_release = records[pub]["release"]
            def register_phone():
                # Stock runs push hooks only while a phone is registered. This one's relay is unreachable.
                device = "7d0f6b59-2a0c-4f55-9c57-7a6f1d0e4b11"
                registered = call("PUT", "/api/experimental/push/device/" + device, {
                    "callbackURL": "https://localhost:1/fixture", "expiresAt": int(time.time() * 1000) + 10**9,
                    "publicKey": "BGb23DN7qel5GKUu8ERm/uwRwcd+h/5a1Qmz3cZfYFnTyllq9vft3JZbLyXKbhlZhU4fX/ugz8ZYouSvf+FSuEI=",
                    "platform": "ios", "name": "Fixture"})
                assert registered[0] == 200, registered
            if legacy_upgrade:
                # The original publication/comment was created on stock with the prior exact package.
                comment = {"id": "1", "publicationID": pub, "author": "Guest", "text": "Fixture legacy",
                           "release": old_release, "entry": "index.html", "createdAt": "2026-12-27T00:00:00Z"}
                comments.append({**pair, "id": "1", "comment": comment, "release": old_release})
                destination = {**pair, "release": old_release, "commentID": "1"}
                previous_settings = config_file.read_bytes()
                assert previous_settings.count(prior.as_uri().encode()) == 1
                candidate_settings = previous_settings.replace(prior.as_uri().encode(), plugin.as_uri().encode())

                def check_existing(expected):
                    assert rpc("shareSettings", pair) == (200, {"output": {
                        "allowComments": True, "state": "active", "release": old_release,
                    }})
                    assert call("GET", base + "/" + pub)[1]["data"]["info"]["url"] == p["data"]["url"]
                    assert rpc("listVisitorComments", {"artifactID": art}) == (200, {"output": {"comments": [comment]}})
                    assert rpc("resolveVisitorCommentDestination", destination) == (200, {"output": expected})
                    opened = call("GET", "/api/session/" + expected["sessionID"])
                    assert opened[0] == 200 and opened[1]["data"]["id"] == session_id

                def save_fixture_config(new_bytes):
                    pending = config_file.with_name("fixture-next.json")
                    pending.write_bytes(new_bytes)
                    os.replace(pending, config_file)
                    assert config_file.read_bytes() == new_bytes

                old_destination = {"sessionID": session_id}
                new_destination = {"sessionID": session_id, "sourceSessionID": session_id}
                check_existing(old_destination)
                pushed = until(lambda: posted("unbound.public-links:"), "legacy comment did not submit a stock push")
                assert len(pushed) == 1 and pushed[0]["sessionID"] == session_id
                stop(process)
                process = None
                save_fixture_config(candidate_settings)
                process = start()
                until(lambda: loaded(project), "candidate plugin did not load from isolated settings")
                check_existing(new_destination)
                # A genuinely unassociated session in the same folder cannot inherit a legacy root.
                status, sibling = call("POST", "/api/session", {"location": {"directory": str(project)}})
                assert status == 200
                for author, expected in ((sibling["data"]["id"], {}), (session_id, new_destination)):
                    assert call("PATCH", base + "/" + art, {"sessionID": author,
                                                           "files": {"index.html": "<h1>Original</h1>"}})[0] == 200
                    assert rpc("resolveVisitorCommentDestination", destination) == (200, {"output": expected})
                stop(process)
                process = None
                save_fixture_config(previous_settings)
                process = start()
                until(lambda: loaded(project), "prior plugin did not load after inverse fixture save")
                check_existing(old_destination)
                assert len(posted("unbound.public-links:")) == 1
                print("PASS: real 0.2.7 publication and comment retained; native main opens after isolated 0.2.10 pin save and inverse")
                return
            if live_upgrade:
                setups = Path(str(pushes) + ".setup")
                def say(number):
                    comments.append({**pair, "id": number, "release": old_release, "comment": {
                        "id": number, "publicationID": pub, "author": "Guest", "text": f"Fixture comment {number}",
                        "release": old_release, "entry": "index.html", "createdAt": "2026-12-27T00:00:00Z"}})
                    return until(lambda: [p for p in posted("unbound.public-links:") if p["id"].endswith(":" + number)],
                                 "no alert for comment " + number, 30)[0]
                register_phone()
                say("1")
                for number, (label, directory) in enumerate(steps[1:], 2):
                    before = len(setups.read_text().splitlines())
                    pending = config_file.with_name("fixture-next.json")
                    pending.write_bytes(config_file.read_bytes().replace(steps[number - 2][1].as_uri().encode(),
                                                                        directory.as_uri().encode()))
                    os.replace(pending, config_file)
                    def installed():
                        loaded(project), loaded(other)
                        lines = setups.read_text().splitlines()[before:]
                        return {f"{label} {project}", f"{label} {other}"} <= set(lines)
                    until(installed, f"{label} not installed at both locations", 40)
                    time.sleep(3)
                    alert = say(str(number))
                assert (alert["title"], alert["body"]) == (f"Comment on Fall Budget · {project.name}",
                                                          f"Guest: Fixture comment {len(steps)}"), alert
                marked = until(lambda: [line for line in map(json.loads, Path(str(pushes) + ".hooked").read_text().splitlines())
                                        if line["id"] == alert["id"]], "no stock push hook ran", 10)
                assert marked == [{"id": alert["id"], "data": {"kind": "unbound.public-links.visitor.v1"}}], marked
                tap = {"pushID": alert["id"], "sessionID": session_id}
                status, opened = rpc("resolveVisitorAlert", tap)
                assert status == 200 and opened["output"]["artifactID"] == art, opened
                assert opened["output"]["comment"]["text"] == f"Fixture comment {len(steps)}", opened
                print("PASS: a settings save on a running server hands alerts to the new package")
                return
            stale = reviewed("<h1>Don't leak this stale update</h1>", pub)
            status, edited = call("PATCH", base + "/" + pub, reviewed("<h1>New content</h1>", pub))
            assert status == 200 and edited["data"]["url"] == p["data"]["url"], edited
            assert rpc("shareSettings", pair) == (200, {"output": {
                "allowComments": True, "state": "active", "release": records[pub]["release"], **source_witness,
            }})
            assert records[pub]["release"] != old_release
            assert call("PATCH", base + "/" + pub, stale)[0] >= 400
            assert call("GET", base + "/" + pub)[1]["data"]["info"]["entry"] == edited["data"]["entry"]
            if ancestry:
                move_main = "/api/session/" + session_id + "/move"
                assert call("POST", move_main, {"directory": str(moved_main), "delivery": None}) == (204, None)
                found = call("GET", "/api/session/" + session_id)[1]["data"]
                assert found["location"]["directory"] == str(moved_main) and not found.get("parentID")
                assert call("GET", "/api/session/" + source_session)[1]["data"]["parentID"] == session_id
            status, moved = call("POST", "/api/session", {"location": {"directory": str(project)}})
            assert status == 200
            assert call("PATCH", base + "/" + art, {"sessionID": moved["data"]["id"],
                                                     "files": {"index.html": "<h1>Later owner</h1>"}})[0] == 200
            assert rpc("shareSettings", pair) == (200, {"output": {
                "allowComments": True, "state": "active", "release": records[pub]["release"], **source_witness,
            }}), "a source edit must not change a release's receipt"
            comment = {"id": "1", "publicationID": pub, "author": "Guest", "text": "Can we move the date?",
                       "release": records[pub]["release"], "entry": "index.html", "createdAt": "2026-12-27T00:00:00Z"}
            register_phone()
            comments.append({**pair, "id": "1", "comment": comment, "release": comment["release"]})
            assert rpc("listVisitorComments", {"artifactID": art}) == (200, {"output": {"comments": [comment]}})
            destination = {**pair, "release": comment["release"], "commentID": "1"}
            state_change = {**destination, "expectedState": "open", "state": "done"}
            assert rpc("publicLinkCapabilities", {}) == (200, {"output": {"guardedPublish": True}})
            assert rpc("setVisitorCommentState", state_change, authorized=False)[0] == 401
            status, unsupported = rpc("setVisitorCommentState", state_change)
            assert status == 200 and set(unsupported["output"]) == {"problem"} and "unavailable" in unsupported["output"]["problem"]
            if ancestry:
                try:
                    routed = until(lambda: posted("unbound.public-links:"), "native ancestry alert was not submitted", 5)
                except AssertionError as error:
                    raise AssertionError("no native alert to the plain-folder ancestor of the worktree author") from error
                assert routed[0]["sessionID"] == session_id, routed
            assert rpc("resolveVisitorCommentDestination", destination) == (200, {"output": {"sessionID": session_id, "sourceSessionID": source_session}})
            assert rpc("resolveVisitorCommentDestination", {**destination, "commentID": "999"}) == (200, {"output": {}})
            assert rpc("resolveVisitorCommentDestination", destination, other)[0] >= 400
            push = until(lambda: posted("unbound.public-links:"), "no native push submission")
            assert len(push) == 1 and push[0]["sessionID"] == session_id, push
            project_name = "moved-plain-main" if ancestry else "Alderwick"
            assert push[0]["title"] == f"Comment on Fall Budget · {project_name}", push
            assert push[0]["body"] == "Guest: Can we move the date?", push
            hooked = Path(str(pushes) + ".hooked")
            marked = [json.loads(line) for line in until(lambda: hooked.read_text(), "no stock push hook ran").splitlines()]
            assert marked == [{"id": push[0]["id"], "data": {"kind": "unbound.public-links.visitor.v1"}}], marked
            tap = {"pushID": push[0]["id"], "sessionID": session_id}
            opened = {**tap, "artifactID": art, "directory": str(project), "sourceSessionID": source_session, "comment": comment}
            assert rpc("resolveVisitorAlert", tap) == (200, {"output": opened})
            if contract:
                contract(rpc, destination, tap, comment, opened, lambda state: exact.update(status=state))
                exact.update(status="unavailable")
            assert rpc("resolveVisitorAlert", {**tap, "pushID": tap["pushID"] + "0"}) == (200, {"output": {}})
            comments.append({**pair, "id": "2", "comment": {**comment, "id": "2"}, "release": comment["release"]})
            until(lambda: "1" in cursors, "second socket wake did not request replay after event one")
            assert len(posted("unbound.public-links:")) == 1, "Repeated feedback should not immediately alert the same chat"
            quiet_count = len(cursors)
            time.sleep(1)
            assert len(cursors) == quiet_count and connections == ["authenticated"], "idle feed unexpectedly polled or reconnected"
            active_release, generation = records[pub]["release"], records[pub]["generation"]
            # The live gate kept the earlier revision while native storage has the newer entry.
            records[pub]["release"] = old_release
            assert rpc("shareSettings", pair) == (200, {"output": {
                "allowComments": False, "state": "stopOnly", "generation": generation,
            }})
            assert rpc("stopPublicLink", {**pair, "generation": old_release})[0] >= 400
            assert rpc("stopPublicLink", {**pair, "generation": generation, "expectedRelease": old_release})[0] >= 400
            assert records[pub]["state"] == "active"
            assert rpc("stopPublicLink", {**pair, "generation": generation}) == (200, {"output": {"stopped": True}})
            records[pub]["release"] = active_release
            assert records[pub]["state"] == "stopped" and not posted("cleanup")
            assert rpc("shareSettings", pair) == (200, {"output": {"allowComments": False, "state": "closed"}})
            assert call("DELETE", base + "/" + pub)[0] == 204
            assert posted("cleanup")
            assert rpc("stopPublicLink", pair) == (200, {"output": {"stopped": True}})
            assert rpc("listVisitorComments", {"artifactID": art}) == (200, {"output": {"comments": [comment, {**comment, "id": "2"}]}})
            assert rpc("resolveVisitorCommentDestination", destination) == (200, {"output": {"sessionID": session_id, "sourceSessionID": source_session}})
            if ancestry:
                # Workers are archived all the time: the comment still reaches its main chat.
                def archive(session, value):
                    assert call("PATCH", "/api/session/" + session, {"archived": value})[0] in (200, 204)
                archive(source_session, True)
                assert call("GET", "/api/session/" + source_session)[1]["data"]["time"].get("archived") is not None
                reached = (200, {"output": {"sessionID": session_id, "sourceSessionID": source_session}})
                assert rpc("resolveVisitorCommentDestination", destination) == reached, "archived worker"
                assert rpc("resolveVisitorAlert", tap) == (200, {"output": opened}), "archived worker tap"
                archive(session_id, True)
                assert rpc("resolveVisitorCommentDestination", destination) == (200, {"output": {}}), "archived main"
                assert rpc("resolveVisitorAlert", tap) == (200, {"output": {}}), "archived main tap"
                archive(session_id, False)
            assert call("DELETE", "/api/session/" + (source_session if ancestry else session_id))[0] < 300
            result, answer = rpc("resolveVisitorCommentDestination", destination)
            if ancestry:
                assert result >= 400 or answer == {"output": {}}, (result, answer)
            else:
                assert (result, answer) == (200, {"output": {}})
            assert rpc("resolveVisitorAlert", tap) == (200, {"output": {}})
        finally:
            stop(process)
        cursors.clear()
        process = start()
        try:
            until(lambda: call("GET", "/api/info")[0] == 200, "fixture did not restart")
            until(lambda: loaded(project), "public owner plugin not loaded after restart", 15)
            assert rpc("listVisitorComments", {"artifactID": art})[0] == 200
            until(lambda: cursors, "no authenticated feed after restart")
            assert cursors[0] == "2" and len(posted("unbound.public-links:")) == 1, cursors
            until(lambda: len(connections) == 2, "feed did not reconnect once after server restart", 3)
        finally:
            stop(process)
    print("PASS: stock owner RPC, native locations, guarded publish/update/stop, native push submission and replay cursor")


if __name__ == "__main__":
    import argparse

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--scoped-recovery", action="store_true")
    modes.add_argument("--ancestry", action="store_true")
    modes.add_argument("--legacy-upgrade", type=Path, help="publish on this prior package, then save candidate pin and inverse")
    modes.add_argument("--live-upgrade", type=Path, nargs="+",
                       help="start on the first package, save each next one and then this tree without a restart")
    args = parser.parse_args()
    main(args.binary, args.scoped_recovery, args.ancestry,
         args.legacy_upgrade.resolve(strict=True) if args.legacy_upgrade else None,
         tuple(path.resolve(strict=True) for path in args.live_upgrade or ()))
