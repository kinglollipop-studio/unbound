#!/usr/bin/env python3
"""Run a private stock OpenCode 2.7.0 server with a pretend Google Drive for Drive preview pictures."""
import argparse
import base64
import http.server
import json
import os
import re
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path

HERE = Path(__file__).resolve()
REPO = HERE.parents[3]
KEY = {"client_id": "123-abc.apps.googleusercontent.com", "client_secret": "GOCSPX-abcdefghijk"}
FOLDER = "application/vnd.google-apps.folder"
PHOTO = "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"
CLIP = "AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAApDbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAF3AAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAACW10cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAF3AAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAUAAAAC0AAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAABdwAAAEAAABAAAAAAjlbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAAAyAAABLABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAAIkG1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAACFBzdGJsAAAAwHN0c2QAAAAAAAAAAQAAALBhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAUAAtABIAAAASAAAAAAAAAABFUxhdmM2MC4zMS4xMDIgbGlieDI2NAAAAAAAAAAAAAAAGP//AAAANmF2Y0MBZAAM/+EAGmdkAAys2UFBn58BEAAAAwAQAAADAyDxQplgAQAFaO+GcsD9+PgAAAAAEHBhc3AAAAABAAAAAQAAABRidHJ0AAAAAAAAEekAABHpAAAAGHN0dHMAAAAAAAAAAQAAAJYAAAIAAAAAFHN0c3MAAAAAAAAAAQAAAAEAAATAY3R0cwAAAAAAAACWAAAAAQAABAAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAoAAAAAAQAABAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAAAgAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAoAAAAAAQAABAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAAAgAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAoAAAAAAQAABAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAAAgAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAoAAAAAAQAABAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAAAgAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAoAAAAAAQAABAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAAAgAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAoAAAAAAQAABAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAAAgAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAoAAAAAAQAABAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAAAgAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAoAAAAAAQAABAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAAAgAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAoAAAAAAQAABAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAAAgAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAoAAAAAAQAABAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAAAgAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAoAAAAAAQAABAAAAAABAAAAAAAAAAEAAAIAAAAAAQAACgAAAAABAAAEAAAAAAEAAAAAAAAAAQAAAgAAAAABAAAKAAAAAAEAAAQAAAAAAQAAAAAAAAABAAACAAAAAAEAAAoAAAAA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"
PLAN = "JVBERi0xLjQKMSAwIG9iago8PCAvVHlwZSAvQ2F0YWxvZyAvUGFnZXMgMiAwIFIgPj4KZW5kb2JqCjIgMCBvYmoKPDwgL1R5cGUgL1BhZ2VzIC9LaWRzIFszIDAgUl0gL0NvdW50IDEgPj4KZW5kb2JqCjMgMCBvYmoKPDwgL1R5cGUgL1BhZ2UgL1BhcmVudCAyIDAgUiAvTWVkaWFCb3ggWzAgMCA1OTUgODQyXSAvUmVzb3VyY2VzIDw8IC9Gb250IDw8IC9GMSA0IDAgUiA+PiA+PiAvQ29udGVudHMgNSAwIFIgPj4KZW5kb2JqCjQgMCBvYmoKPDwgL1R5cGUgL0ZvbnQgL1N1YnR5cGUgL1R5cGUxIC9CYXNlRm9udCAvSGVsdmV0aWNhID4+CmVuZG9iago1IDAgb2JqCjw8IC9MZW5ndGggMjUwID4+CnN0cmVhbQpCVAovRjEgMjQgVGYKNjAgNzYwIFRkCihRdWFydGVybHkgcGxhbikgVGoKL0YxIDEyIFRmCjAgLTM0IFRkCigxLiBSZXZpZXcgdGhlIGZpZWxkIG5vdGVzIGFuZCBzaGFyZSB0aGUgbmV4dCBzdGVwcy4pIFRqCjAgLTIyIFRkCigyLiBLZWVwIHRoZSBwaWN0dXJlIGFuZCB2aWRlbyBwcmV2aWV3cyByZWFkeSBpbiBjaGF0LikgVGoKMCAtMjIgVGQKKDMuIE9wZW4gR29vZ2xlIERvY3MsIFNoZWV0cyBhbmQgU2xpZGVzIGFzIFBERi4pIFRqCkVUCmVuZHN0cmVhbQplbmRvYmoKeHJlZgowIDYKMDAwMDAwMDAwMCA2NTUzNSBmIAowMDAwMDAwMDA5IDAwMDAwIG4gCjAwMDAwMDAwNTggMDAwMDAgbiAKMDAwMDAwMDExNSAwMDAwMCBuIAowMDAwMDAwMjQxIDAwMDAwIG4gCjAwMDAwMDAzMTEgMDAwMDAgbiAKdHJhaWxlcgo8PCAvU2l6ZSA2IC9Sb290IDEgMCBSID4+CnN0YXJ0eHJlZgo2MTIKJSVFT0YK"

CLI = r"""#!/usr/bin/env python3
import json, os, pathlib, shutil, sys
root = pathlib.Path(__file__).resolve().parent
store = root / "drive"
store.mkdir(exist_ok=True)
index = store / "index.json"
lock = store / "lock"
def load():
    return json.loads(index.read_text()) if index.exists() else []
def save(files):
    tmp = index.with_suffix(".new")
    tmp.write_text(json.dumps(files))
    os.replace(tmp, index)
def fail(text):
    print(json.dumps({"content": [{"type": "text", "text": text}], "isError": True}))
    sys.exit(1)
for _ in range(10000):
    try:
        lock.mkdir(); break
    except FileExistsError:
        import time; time.sleep(0.002)
command = sys.argv[2] if len(sys.argv) > 2 else "version"
flags = {}
for arg in sys.argv[3:]:
    if not arg.startswith("--"): continue
    body = arg[2:]
    if "=" in body:
        name, value = body.split("=", 1); flags[name] = value
    else:
        flags[body] = True
try:
    files = load()
    def find(file_id):
        for item in files:
            if item["id"] == file_id: return item
        fail("File not found: " + str(file_id))
    def done(value):
        save(files); print(json.dumps(value))
    if command == "version":
        print("fixture 1")
    elif command == "create_file":
        parent = flags.get("parentId")
        if parent and parent != "root":
            holder = find(parent)
            if holder.get("trashed"): fail("File not found: " + parent)
        file_id = "file" + str(len(files) + 1)
        file = {"id": file_id, "title": flags.get("title", "File"), "parentId": parent, "mimeType": flags.get("contentMimeType", "application/octet-stream"), "viewUrl": "https://drive.google.com/file/d/" + file_id + "/view", "createdTime": "2026-01-01T00:00:00Z"}
        source = flags.get("filePath")
        if source and os.path.isfile(source):
            shutil.copyfile(source, store / file_id)
            file["fileSize"] = str(os.path.getsize(store / file_id))
        files.append(file); done({**file})
    elif command == "get_file_metadata":
        file_id = flags.get("fileId")
        if file_id == "root": done({"id": "drive", "title": "My Drive", "mimeType": "application/vnd.google-apps.folder"})
        file = find(file_id)
        answer = {k: v for k, v in file.items() if k not in ("fileSize", "versions", "createdTime")}
        if (store / file["id"]).exists() and not file.get("mimeType", "").startswith("application/vnd.google-apps."):
            answer["fileSize"] = str((store / file["id"]).stat().st_size)
        done(answer)
    elif command == "download_file_content":
        file = find(flags.get("fileId"))
        source = store / file["id"]
        if not source.exists(): fail("File not found: " + file["id"])
        destination = pathlib.Path(flags.get("destinationPath"))
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, destination)
        done({})
    elif command == "search_files":
        query = flags.get("query", "")
        def quoted(name):
            match = re.search(name + r" = '((?:[^'\\\\]|\\\\.)*)'", query)
            return match.group(1).replace("\\\\", "\\").replace("\\'", "'") if match else None
        title, parent = quoted("title"), quoted("parentId")
        folder_query = "mimeType = " in query
        found = [f for f in files if (title is None or f["title"] == title) and (parent is None or f.get("parentId") == parent) and ((f.get("mimeType") == "application/vnd.google-apps.folder") == folder_query) and not f.get("trashed")]
        start = int(flags.get("pageToken", 0))
        more = start + 1 < len(found) or (start == 0 and found)
        done({"files": found[start:start + 1], **({"nextPageToken": str(start + 1)} if more else {})})
    elif command == "update_file":
        file = find(flags.get("fileId")); file["parentId"] = flags.get("parentId"); done(file)
    elif command == "upload_file_revision":
        file = find(flags.get("fileId")); done({"id": "revision" + str(int(time.time()))})
    else:
        done({})
finally:
    try: lock.rmdir()
    except Exception: pass
"""
CLI = CLI.replace("import json, os, pathlib, shutil, sys", "import json, os, pathlib, re, shutil, sys, time")


def check(value, message):
    if not value:
        raise RuntimeError(message)


def until(read, seconds=40):
    end = time.time() + seconds
    while time.time() < end:
        try:
            value = read()
            if value: return value
        except Exception:
            pass
        time.sleep(0.25)
    return read()


class Google(http.server.ThreadingHTTPServer):
    daemon_threads = True
    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server_port}"
        self.plan = []
        self.grants = 0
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
        owner = self.server
        body = self.rfile.read(int(self.headers.get("content-length", 0)))
        if self.path == "/token":
            grant = dict(urllib.parse.parse_qsl(body.decode())); owner.grants += 1
            return self.answer({"access_token": f"token{owner.grants}-{int(time.time() * 1000)}", "token_type": "Bearer", "expires_in": 3600, "refresh_token": grant.get("refresh_token", "refresh")})
        data = json.loads(body)
        if self.path == "/mcp":
            if not (self.headers.get("authorization") or "").startswith("Bearer token"):
                return self.answer({}, 401, headers={"www-authenticate": f'Bearer resource_metadata="{owner.url}/.well-known/oauth-protected-resource/mcp"'})
            if "id" not in data: return self.answer(b"", 202)
            result = {"initialize": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "drive", "version": "1"}},
                      "tools/list": {"tools": [{"name": "search_files", "description": "Search", "inputSchema": {"type": "object", "properties": {}}}]},
                      "tools/call": {"content": [{"type": "text", "text": "Google did it"}]}}.get(data["method"])
            return self.answer({"jsonrpc": "2.0", "id": data["id"], **({"result": result} if result else {"error": {"code": -32601, "message": "no"}})})
        tools = [tool["function"]["name"] for tool in data.get("tools", [])]
        call = owner.plan.pop(0) if tools and owner.plan else None
        delta = {"tool_calls": [{"index": 0, "id": "call" + uuid.uuid4().hex[:8], "type": "function", "function": {"name": call[0], "arguments": json.dumps(call[1])}}]} if call else {"content": "The field notes are ready."}
        chunks = [{"index": 0, "delta": {"role": "assistant", **delta}, "finish_reason": None}, {"index": 0, "delta": {}, "finish_reason": "tool_calls" if call else "stop"}]
        self.answer(("".join("data: " + json.dumps({"id": "x", "object": "chat.completion.chunk", "model": "m", "choices": [chunk]}) + "\n\n" for chunk in chunks) + "data: [DONE]\n\n").encode(), kind="text/event-stream")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--opencode", default="")
    parser.add_argument("--root", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--env", required=True)
    parser.add_argument("--assets")
    parser.add_argument("--only-video", action="store_true")
    options = parser.parse_args()
    if options.assets:
        assets = Path(options.assets); assets.mkdir(parents=True, exist_ok=True)
        (assets / "Photo.png").write_bytes(base64.b64decode(PHOTO))
        (assets / "Clip.mp4").write_bytes(base64.b64decode(CLIP))
        (assets / "Plan.pdf").write_bytes(base64.b64decode(PLAN))
        return
    root = Path(options.root).resolve(); root.mkdir(parents=True, exist_ok=True)
    output = Path(options.output).resolve(); output.mkdir(parents=True, exist_ok=True)
    project = root / "Website"; home = root / "home"; drive = root / "drive"
    for folder in (project, home / ".config/opencode", drive): folder.mkdir(parents=True, exist_ok=True)
    (project / "Photo.png").write_bytes(base64.b64decode(PHOTO))
    (project / "Clip.mp4").write_bytes(base64.b64decode(CLIP))
    (drive / "gdoc1").write_bytes(base64.b64decode(PLAN))
    cli = root / "gwscli"; cli.write_text(CLI); cli.chmod(0o755)
    google = Google()
    index = [{"id": "gdoc1", "title": "Plan notes", "parentId": "root", "mimeType": "application/vnd.google-apps.document", "viewUrl": "https://docs.google.com/document/d/gdoc1/edit"}]
    (drive / "index.json").write_text(json.dumps(index))
    config = {"autoupdate": False, "model": "fixture/m", "permissions": [{"action": "*", "resource": "*", "effect": "allow"}],
              "providers": {"fixture": {"package": "@opencode/ai/providers/openai-compatible", "settings": {"baseURL": google.url + "/v1", "apiKey": "f"}, "models": {"m": {"name": "m", "capabilities": {"tools": True}, "limit": {"context": 100000, "output": 4000}}}}},
              "plugins": [{"package": (REPO / "packages/opencode-drive-plugin").as_uri(), "options": {"address": google.url + "/mcp", "cli": str(cli), "tokenAddress": google.url + "/token", "idleMs": 30000}}]}
    (home / ".config/opencode/opencode.json").write_text(json.dumps(config))
    with socket.socket() as probe: probe.bind(("127.0.0.1", 0)); port = probe.getsockname()[1]
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin:/usr/sbin:/sbin"), "HOME": str(home), "OPENCODE_SERVER_PASSWORD": "f", "OPENCODE_PASSWORD": "f", "NO_PROXY": "127.0.0.1", "OPENCODE_DISABLE_MODELS_FETCH": "1", "OPENCODE_DISABLE_AUTOUPDATE": "1", "TMPDIR": str(home / "tmp")}
    (home / "tmp").mkdir(exist_ok=True)
    log = (root / "opencode.log").open("w")
    process = subprocess.Popen([options.opencode, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=project, env=env, stdout=log, stderr=log)
    def request(method, path, body=None, folder=project, timeout=20):
        url = f"http://127.0.0.1:{port}{path}?" + urllib.parse.urlencode({"location[directory]": str(folder)})
        req = urllib.request.Request(url, method=method, data=None if body is None else json.dumps(body).encode(),
                                     headers={"authorization": "Basic " + base64.b64encode(b"opencode:f").decode(), "content-type": "application/json"})
        try: raw = urllib.request.urlopen(req, timeout=timeout).read()
        except urllib.error.HTTPError as error: return {"status": error.code, "body": error.read()[:400].decode()}
        return json.loads(raw) if raw else {}
    def rpc(method, value=None):
        return request("POST", "/api/rpc/unbound.drive/" + method, {"input": value or {}}).get("output")
    def rows(session):
        return request("GET", f"/api/session/{session}/message").get("data", [])
    capture_lock = threading.Lock()
    class Control(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def log_message(self, *_): pass
        def do_POST(self):
            data = self.rfile.read(int(self.headers.get("content-length", 0)))
            name = re.sub(r"[^A-Za-z0-9_.-]", "_", self.path.removeprefix("/capture/"))
            with capture_lock:
                (output / (name + ".png")).write_bytes(data)
            self.send_response(204); self.send_header("content-length", "0"); self.end_headers()
    control = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Control)
    threading.Thread(target=control.serve_forever, daemon=True).start()
    def stop(*_):
        raise SystemExit
    signal.signal(signal.SIGTERM, stop); signal.signal(signal.SIGINT, stop)
    try:
        until(lambda: rpc("status"), 60)
        saved = request("POST", "/api/rpc/unbound.drive/setKey", {"input": {"file": json.dumps({"installed": KEY})}})
        check(isinstance(saved, dict) and isinstance(saved.get("output"), dict) and saved["output"].get("ok"), "Could not set the fixture key: " + json.dumps(saved)[:500])
        integration = until(lambda: (rpc("status") or {}).get("integrationID"), 20)
        route = "/api/integration/" + urllib.parse.quote(integration, safe="")
        method = request("GET", route)["data"]["methods"][0]["id"]
        attempt = request("POST", route + "/connect/oauth", {"methodID": method})["data"]
        query = dict(urllib.parse.parse_qsl(urllib.parse.urlparse(attempt["url"]).query))
        urllib.request.urlopen(query["redirect_uri"] + "?" + urllib.parse.urlencode({"code": "c", "state": query["state"], "iss": google.url + "/"}), timeout=10)
        until(lambda: (rpc("status") or {}).get("state") == "connected", 30)
        until(lambda: (rpc("getFolder", {"owner": "main"}) or {}).get("state") == "ready", 20)
        session = request("POST", "/api/session", {"title": "Website", "location": {"directory": str(project)}})["data"]["id"]
        request("PATCH", f"/api/session/{session}", {"metadata": {"unbound.sidebar": {"primary": True, "order": 0, "icon": "folder", "color": "teal"}}})
        google.plan = ([("drive_save", {"path": "Clip.mp4"})] if options.only_video
                       else [("drive_save", {"path": "Photo.png"}), ("drive_save", {"path": "Clip.mp4"}), ("drive_open", {"file_id": "gdoc1"})])
        expected = 1 if options.only_video else 3
        request("POST", f"/api/session/{session}/prompt", {"text": "Show the field notes", "id": "msg_" + uuid.uuid4().hex, "files": []})
        def finished():
            parts = [part for row in rows(session) for part in row.get("content", []) if isinstance(part, dict) and part.get("type") == "tool"]
            return len([part for part in parts if part.get("state", {}).get("status") == "completed"]) >= expected
        until(finished, 60)
        check(finished(), "The fixture did not finish saving the Drive files.")
        invite = request("POST", "/api/pair", {})["code"]
        link = f"http://127.0.0.1:{port}/auth/connect/{invite}"
        secondInvite = request("POST", "/api/pair", {})["code"]
        secondLink = f"http://127.0.0.1:{port}/auth/connect/{secondInvite}"
        extra = ""
        if options.only_video:
            video = next((item for item in json.loads((drive / "index.json").read_text()) if item["title"] == "Clip.mp4"), {})
            extra = "OC_TEST_DRIVE_SESSION=" + session + "\nOC_TEST_DRIVE_VIDEO_ID=" + video.get("id", "") + "\n"
        Path(options.env).write_text("OC_TEST_DRIVE_PAIR=" + link + "\nOC_TEST_DRIVE_PAIR_2=" + secondLink + "\nOC_TEST_DRIVE_CAPTURE=http://127.0.0.1:" + str(control.server_port) + "/capture\n" + extra)
        while True: time.sleep(1)
    finally:
        control.shutdown()
        process.terminate()
        try: process.wait(10)
        except Exception: process.kill()
        log.close()


if __name__ == "__main__":
    main()
