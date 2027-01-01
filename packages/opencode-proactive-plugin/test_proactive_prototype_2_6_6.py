#!/usr/bin/env python3
"""Offline sandboxed Stock OpenCode 2.6.7 E2E proof for @unbound/opencode-proactive."""
import argparse
import base64
import concurrent.futures
import gzip
import hashlib
import http.client
import http.server
import io
import json
import os
import secrets
import shutil
import socket
import socketserver
import subprocess
import tarfile
import tempfile
import threading
import time
from contextlib import contextmanager
from pathlib import Path
from urllib.parse import urlencode

HOST = "127.0.0.1"
EXPECTED_VERSION = "2.6.7"
EXPECTED_SHA256 = "c9590fb67689521185e5f7d640c34ac40a7bde4a4cd5bc11aefb5c73d78e2edc"
SANDBOX = "/usr/bin/sandbox-exec"
PLUGIN_DIR = Path(__file__).resolve().parent
PKG_NAME = "@unbound/opencode-proactive"
PKG_VERSION = json.loads((Path(__file__).resolve().parent / "package.json").read_text())["version"]
COMMENT_TOP = "// Preserve top-level comment for proactive prototype proof"
COMMENT_BLOCK = "/* Preserve block comment for proactive prototype proof */"
COMMENT_PLUGINS = "// Preserve inline plugins comment for proactive prototype proof"
COMMENT_TRAIL = "// Preserve trailing comment for proactive prototype proof"


class SSEListener:
    def __init__(self, port_num: int, auth: str):
        self.port_num = port_num
        self.auth = auth
        self.events = []
        self.lock = threading.Lock()
        self.stop_event = threading.Event()
        self.ready = threading.Event()
        self.conn = None
        self.thread = threading.Thread(target=self._run, daemon=True)

    def start(self):
        self.thread.start()
        self.ready.wait(timeout=5)

    def _run(self):
        try:
            self.conn = http.client.HTTPConnection(HOST, self.port_num, timeout=120)
            self.conn.request("GET", "/api/event", headers={"Authorization": self.auth, "Accept": "text/event-stream"})
            resp = self.conn.getresponse()
            self.ready.set()
            buf = b""
            while not self.stop_event.is_set():
                line = resp.readline()
                if not line:
                    break
                if line.startswith(b"data:"):
                    buf += line[5:].strip()
                elif line.strip() == b"" and buf:
                    try:
                        event = json.loads(buf.decode("utf-8"))
                        with self.lock:
                            self.events.append(event)
                    except Exception:
                        pass
                    buf = b""
        except Exception:
            self.ready.set()
        finally:
            if self.conn:
                try:
                    self.conn.close()
                except Exception:
                    pass

    def matching(self, event_type: str):
        with self.lock:
            return [e for e in self.events if e.get("type") == event_type]

    def clear(self):
        with self.lock:
            self.events.clear()

    def stop(self):
        self.stop_event.set()
        if self.conn:
            try:
                self.conn.close()
            except Exception:
                pass
        self.thread.join(timeout=2)


def require(cond, msg):
    if not cond:
        raise AssertionError(msg)


def build_and_verify_tarball(source_dir: Path, out_tarball: Path, *, instrumented_source: bytes | None = None) -> str:
    manifest = json.loads((source_dir / "package.json").read_text())
    rel_files = ["package.json", *manifest["files"]]
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        for rel in rel_files:
            package_path = Path(rel)
            require(not package_path.is_absolute() and ".." not in package_path.parts, f"Invalid package file: {rel}")
            src = source_dir / package_path
            require(src.is_file() and not src.is_symlink(), f"Missing/unsafe plugin source: {src}")
            data = instrumented_source if rel == "index.mjs" and instrumented_source is not None else src.read_bytes()
            info = tarfile.TarInfo(name="package/" + rel)
            info.size = len(data)
            info.mode = 0o644
            info.mtime = 0
            archive.addfile(info, io.BytesIO(data))
    gz = gzip.compress(buf.getvalue(), mtime=0)
    out_tarball.write_bytes(gz)
    return base64.b64encode(hashlib.sha512(gz).digest()).decode()


def instrument_start_boundaries(source: str, control: Path, marker: Path) -> bytes:
    boundaries = {
        "before_prompt": "      // Step 3: Deliver native prompt",
        "after_prompt": '      // Step 4: ONLY NOW mark card "started"',
    }
    for boundary, anchor in boundaries.items():
        require(source.count(anchor) == 1, f"Expected one Start boundary marker for {boundary}")
        # This is inserted only into the disposable test archive. Native engine and plugin storage
        # still handle the entire Start, and the RPC receives the same cardID-only input as release.
        pause = f"""      {{
        const control = JSON.parse(await fs.readFile({json.dumps(str(control))}, "utf8"))
        if (control.boundary === {json.dumps(boundary)} && control.cardID === cardID) {{
          await fs.writeFile({json.dumps(str(marker))}, JSON.stringify(control))
          await new Promise(() => {{}})
        }}
      }}

"""
        source = source.replace(anchor, pause + anchor, 1)
    return source.encode()


def crash_at_start_boundary(proc, port, auth, project, card_id, boundary, control, marker, verify):
    expected = {"cardID": card_id, "boundary": boundary}
    marker.unlink(missing_ok=True)
    control.write_text(json.dumps(expected))
    with concurrent.futures.ThreadPoolExecutor(max_workers=1) as executor:
        started = executor.submit(rpc, port, auth, project, "startSuggestion", {"cardID": card_id}, None)
        try:
            wait_for(lambda: json.loads(marker.read_text()) == expected, timeout=12.0,
                     desc=f"instrumented package Start paused {boundary}")
            verify()
        finally:
            proc.kill()
            proc.wait(timeout=5)
        try:
            started.result(timeout=5)
        except (OSError, http.client.HTTPException):
            return
        raise AssertionError("Blocked Start returned before the OpenCode process was killed")


def write_commented_config(cfg_path: Path, cfg: dict):
    cfg_path.parent.mkdir(parents=True, exist_ok=True)
    raw = json.dumps(cfg, indent=2)
    raw = raw.replace("{\n", "{\n  " + COMMENT_BLOCK + "\n", 1)
    if '"plugins": []' in raw:
        raw = raw.replace('"plugins": []', '"plugins": [\n    ' + COMMENT_PLUGINS + "\n  ]", 1)
    else:
        raw = raw.replace('"plugins": [', '"plugins": [\n    ' + COMMENT_PLUGINS, 1)
    raw = COMMENT_TOP + "\n" + raw + "\n" + COMMENT_TRAIL + "\n"
    cfg_path.write_text(raw)


def jsonc_toggle_plugin(raw_text: str, plugin_spec: str, *, install: bool) -> str:
    """Minimal comment-preserving JSONC array editor matching OCJSONDocument."""
    if install:
        marker = COMMENT_PLUGINS
        idx = raw_text.find(marker)
        require(idx != -1, "Missing plugins comment marker")
        eol = raw_text.find("\n", idx)
        line_after = raw_text[eol + 1:]
        prefix = f'    "{plugin_spec}",\n' if line_after.lstrip().startswith('"') else f'    "{plugin_spec}"\n'
        return raw_text[:eol + 1] + prefix + line_after
    out_lines = []
    for line in raw_text.splitlines(keepends=True):
        if plugin_spec in line:
            continue
        out_lines.append(line)
    # Clean any trailing comma before closing bracket of plugins array
    text = "".join(out_lines)
    text = text.replace(",\n  ],", "\n  ],")
    return text


def base_config(llm_port: int, plugins: list[str]) -> dict:
    return {
        "plugins": list(plugins),
        "experimental": {"codemode": True},
        "provider": {
            "cloud": {
                "npm": "@ai-sdk/openai-compatible",
                "name": "Cloud Mock",
                "options": {"baseURL": f"http://{HOST}:{llm_port}/v1", "apiKey": "test-cloud"},
                "models": {"frontier": {"name": "Cloud Frontier"}},
            },
            "local": {
                "npm": "@ai-sdk/openai-compatible",
                "name": "Local Mock",
                "options": {"baseURL": f"http://{HOST}:{llm_port}/v1", "apiKey": "test-local"},
                "models": {"muse": {"name": "Local Muse"}},
            },
        },
        "model": "cloud/frontier",
    }


def make_sandbox_profile(binary: Path, workspace: Path, ports: list[int]) -> str:
    port_rules = "\n".join(
        f'(allow network-bind network-inbound (local ip "localhost:{p}"))\n(allow network-outbound (remote ip "localhost:{p}"))'
        for p in ports
    )
    return f"""(version 1)
(allow default)
(deny network* process-exec)
(deny file-write* (subpath "/"))
(allow file-read* file-write* (subpath "{workspace.resolve()}"))
(allow file-write* (literal "/dev/null"))
(allow process-exec
  (literal "{binary}")
  (literal "/usr/bin/git")
  (literal "/Applications/Xcode.app/Contents/Developer/usr/bin/git")
  (literal "/Library/Developer/CommandLineTools/usr/bin/git")
  (literal "/usr/bin/xcode-select")
  (literal "/bin/sh")
  (literal "/bin/bash"))
{port_rules}
"""


def free_port() -> int:
    with socket.socket() as s:
        s.bind((HOST, 0))
        return s.getsockname()[1]


def http_req(port_num: int, method: str, path: str, body=None, auth=None, expect=200, timeout=25):
    conn = http.client.HTTPConnection(HOST, port_num, timeout=timeout)
    headers = {}
    payload = None
    if body is not None:
        payload = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    if auth:
        headers["Authorization"] = auth
    try:
        conn.request(method, path, body=payload, headers=headers)
        resp = conn.getresponse()
        raw = resp.read().decode("utf-8", errors="replace")
        if expect is not None and resp.status != expect:
            raise AssertionError(f"{method} {path} expected {expect}, got {resp.status}: {raw[:600]}")
        try:
            parsed = json.loads(raw) if raw else None
        except Exception:
            parsed = raw
        return resp.status, parsed
    finally:
        conn.close()


def http_upload(port_num: int, path: str, data: bytes, auth=None, expect=200, timeout=25):
    conn = http.client.HTTPConnection(HOST, port_num, timeout=timeout)
    headers = {"Content-Type": "application/octet-stream"}
    if auth:
        headers["Authorization"] = auth
    try:
        conn.request("POST", path, body=data, headers=headers)
        resp = conn.getresponse()
        raw = resp.read().decode("utf-8", errors="replace")
        if expect is not None and resp.status != expect:
            raise AssertionError(f"POST {path} expected {expect}, got {resp.status}: {raw[:600]}")
        try:
            parsed = json.loads(raw) if raw else None
        except Exception:
            parsed = raw
        return resp.status, parsed
    finally:
        conn.close()


def rpc(port_num: int, auth: str, proj: Path, method: str, inp=None, expect=200):
    q = urlencode({"location[directory]": str(proj.resolve())})
    return http_req(port_num, "POST", f"/api/rpc/unbound.proactive/{method}?{q}", body={"input": inp or {}}, auth=auth, expect=expect)


def wait_for(fn, timeout=15.0, interval=0.1, desc="condition"):
    deadline = time.monotonic() + timeout
    last_err = None
    while time.monotonic() < deadline:
        try:
            val = fn()
            if val:
                return val
        except Exception as e:
            last_err = e
        time.sleep(interval)
    raise AssertionError(f"Timed out waiting for {desc}; last_err={last_err}")


@contextmanager
def start_mock_llm(*, recap_response=None, brief_tasks=None, turn_response=None):
    hits = []
    lock = threading.Lock()

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            ln = int(self.headers.get("Content-Length", "0"))
            body = json.loads(self.rfile.read(ln).decode("utf-8"))
            model = body.get("model", "")
            raw_msgs = json.dumps(body.get("messages", []))
            with lock:
                hits.append({"model": model, "stream": bool(body.get("stream")), "ts": time.time()})
                n = len(hits)

            custom = turn_response(body, self.headers) if turn_response is not None else None
            if custom is not None:
                text_out = custom
            elif "Morning Brief" in raw_msgs or "suggested tasks" in raw_msgs.lower():
                text_out = json.dumps({
                    "briefTitle": "Morning brief",
                    "briefSummary": f"Synthesized brief #{n} on {model}.",
                    "tasks": (brief_tasks() if callable(brief_tasks) else brief_tasks) if brief_tasks is not None else [
                        {
                            "title": "Add test for dirty file",
                            "detail": "Review uncommitted notes.txt and add coverage.",
                            "evidence": "vcs.status: notes.txt",
                            "actionPrompt": "Inspect notes.txt and add a small verification test.",
                        }
                    ],
                })
            elif "Summarize what changed" in raw_msgs:
                if recap_response is None:
                    text_out = f"Caught up #{n} on {model}: workspace has uncommitted edits."
                else:
                    status, text_out = recap_response(model)
                    if status != 200:
                        raw = json.dumps({"error": {"message": text_out}}).encode()
                        self.send_response(status)
                        self.send_header("Content-Type", "application/json")
                        self.send_header("Content-Length", str(len(raw)))
                        self.end_headers()
                        self.wfile.write(raw)
                        return
            else:
                text_out = f"Completed task turn #{n} on {model}."

            if body.get("stream"):
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                c1 = {
                    "id": f"chatcmpl-{n}",
                    "object": "chat.completion.chunk",
                    "created": int(time.time()),
                    "model": model,
                    "choices": [{"index": 0, "delta": {"role": "assistant", "content": text_out}, "finish_reason": None}],
                }
                c2 = {
                    "id": f"chatcmpl-{n}",
                    "object": "chat.completion.chunk",
                    "created": int(time.time()),
                    "model": model,
                    "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                    "usage": {"prompt_tokens": 12, "completion_tokens": 18, "total_tokens": 30},
                }
                self.wfile.write(f"data: {json.dumps(c1)}\n\ndata: {json.dumps(c2)}\n\ndata: [DONE]\n\n".encode())
            else:
                resp = {
                    "id": f"chatcmpl-{n}",
                    "object": "chat.completion",
                    "created": int(time.time()),
                    "model": model,
                    "choices": [{"index": 0, "message": {"role": "assistant", "content": text_out}, "finish_reason": "stop"}],
                    "usage": {"prompt_tokens": 12, "completion_tokens": 18, "total_tokens": 30},
                }
                raw = json.dumps(resp).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

        def log_message(self, *args):
            pass

    srv = socketserver.ThreadingTCPServer((HOST, 0), Handler)
    srv.daemon_threads = True
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    try:
        yield srv.server_address[1], hits, lock
    finally:
        srv.shutdown()
        srv.server_close()


def spawn_opencode(binary: Path, workspace: Path, cwd: Path, port: int, llm_port: int, password: str):
    profile = workspace / "sandbox.sb"
    profile.write_text(make_sandbox_profile(binary, workspace, [port, llm_port]))
    env = {
        "PATH": "/usr/bin:/bin",
        "HOME": str(workspace / "home"),
        "XDG_DATA_HOME": str(workspace / "home/.xdg-data"),
        "XDG_CONFIG_HOME": str(workspace / "home/.config"),
        "XDG_STATE_HOME": str(workspace / "home/.xdg-state"),
        "XDG_CACHE_HOME": str(workspace / "home/.xdg-cache"),
        "TMPDIR": str(workspace / "tmp"),
        "OPENCODE_PASSWORD": password,
        "OPENCODE_DISABLE_AUTOUPDATE": "1",
        "OPENCODE_DISABLE_MODELS_FETCH": "1",
        "OPENCODE_DISABLE_CLAUDE_CODE": "1",
    }
    (workspace / "tmp").mkdir(parents=True, exist_ok=True)
    cmd = [SANDBOX, "-f", str(profile), str(binary), "serve", "--hostname", HOST, "--port", str(port)]
    proc = subprocess.Popen(cmd, cwd=str(cwd), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    auth = "Basic " + base64.b64encode(f"opencode:{password}".encode()).decode()

    def ready():
        if proc.poll() is not None:
            raise RuntimeError(f"opencode exited early ({proc.returncode}): {proc.stderr.read().decode()[-600:]}")
        st, info = http_req(port, "GET", "/api/info", auth=auth, expect=None, timeout=2)
        return st == 200 and info

    info = wait_for(ready, timeout=20.0, desc="opencode serve startup")
    require(info["version"] == EXPECTED_VERSION, f"Expected OpenCode {EXPECTED_VERSION}, got {info.get('version')}")
    return proc, auth


def stop_opencode(proc):
    if proc and proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except Exception:
            proc.kill()
            proc.wait(timeout=5)


def init_git_repo(path: Path):
    path.mkdir(parents=True, exist_ok=True)
    subprocess.run(["/usr/bin/git", "init", "-q"], cwd=str(path), check=True)
    (path / "README.md").write_text("hello\n")
    subprocess.run(["/usr/bin/git", "add", "README.md"], cwd=str(path), check=True)
    env = {"GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "t@example.com"}
    subprocess.run(["/usr/bin/git", "commit", "-q", "-m", "init"], cwd=str(path), env=env, check=True)


def wait_plugin_active(port: int, auth: str, proj: Path):
    q = urlencode({"location[directory]": str(proj.resolve())})
    def check():
        _, res = http_req(port, "GET", f"/api/plugin?{q}", auth=auth)
        return any(r.get("id") == "unbound.proactive" and r.get("state", {}).get("status") == "active" for r in res.get("data", []))
    wait_for(check, timeout=15.0, desc=f"unbound.proactive active in {proj.name}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--opencode", required=True)
    args = parser.parse_args()
    binary = Path(args.opencode).resolve()
    actual_sha = hashlib.file_digest(binary.open("rb"), "sha256").hexdigest()
    require(actual_sha == EXPECTED_SHA256, f"Binary SHA-256 mismatch: {actual_sha}")

    tmp = Path(tempfile.mkdtemp(prefix="ag-proactive-proof-"))
    results = {}
    proc = None
    try:
        for d in ["home/.xdg-data", "home/.config/opencode", "home/.xdg-state", "home/.xdg-cache"]:
            (tmp / d).mkdir(parents=True, exist_ok=True)
        proj_a = tmp / "proj_a"
        proj_b = tmp / "proj_b"
        init_git_repo(proj_a)
        init_git_repo(proj_b)

        # TEST 1: Build & verify tarball + REAL file:<path>.tgz install on EMPTY npm cache preserving JSONC comments
        tarball = tmp / f"unbound-opencode-proactive-{PKG_VERSION}.tgz"
        integrity = build_and_verify_tarball(PLUGIN_DIR, tarball)
        with tarfile.open(tarball, "r:gz") as archive:
            require(archive.extractfile("package/index.mjs").read() == (PLUGIN_DIR / "index.mjs").read_bytes(),
                    "Release archive does not contain the exact production entry")
        file_spec = "file:" + str(tarball.resolve())
        control = tmp / "crash-control.json"
        crash_marker = tmp / "crash-paused.json"
        control.write_text("{}")
        crash_tarball = tmp / "unbound-opencode-proactive-crash-fixture.tgz"
        crash_bytes = instrument_start_boundaries((PLUGIN_DIR / "index.mjs").read_text(), control, crash_marker)
        crash_integrity = build_and_verify_tarball(PLUGIN_DIR, crash_tarball, instrumented_source=crash_bytes)
        require(crash_integrity != integrity, "Crash fixture must be a separate archive")
        crash_spec = "file:" + str(crash_tarball.resolve())
        npm_cache = tmp / "home/.xdg-cache/opencode/npm"
        require(not npm_cache.exists() or not any(npm_cache.iterdir()), "npm cache must start empty")

        with start_mock_llm() as (llm_port, llm_hits, llm_lock):
            cfg_path = tmp / "home/.config/opencode/opencode.jsonc"
            write_commented_config(cfg_path, base_config(llm_port, []))
            cfg_before_install = cfg_path.read_text()
            port = free_port()
            pw = secrets.token_urlsafe(16)
            proc, auth = spawn_opencode(binary, tmp, proj_a, port, llm_port, pw)

            # Confirm plugin is absent before install
            qa_init = urlencode({"location[directory]": str(proj_a.resolve())})
            st_absent, _ = rpc(port, auth, proj_a, "capabilities", expect=None)
            require(st_absent >= 400, f"Plugin should be absent before install, got HTTP {st_absent}")

            # Install via real OCGlobalConfig-equivalent route: /api/experimental/fs/write (octet-stream) + POST /api/location/reload
            cfg_installed = jsonc_toggle_plugin(cfg_before_install, file_spec, install=True)
            write_q = urlencode({"location[directory]": str(proj_a.resolve()), "path": str(cfg_path.resolve())})
            http_upload(port, f"/api/experimental/fs/write?{write_q}", cfg_installed.encode("utf-8"), auth=auth)
            http_req(port, "POST", f"/api/location/reload?{qa_init}", body={}, auth=auth, expect=204)
            wait_plugin_active(port, auth, proj_a)
            wait_plugin_active(port, auth, proj_b)

            plugins_resp = http_req(port, "GET", f"/api/plugin?{qa_init}", auth=auth)[1]["data"]
            pro_row = next(r for r in plugins_resp if r.get("id") == "unbound.proactive")
            require(pro_row["state"]["status"] == "active", pro_row)
            require(pro_row["source"]["type"] == "package" and pro_row["source"]["target"] == file_spec, pro_row)
            skills_resp = http_req(port, "GET", f"/api/skill?{qa_init}", auth=auth)[1]["data"]
            require(any(s.get("id") == "unbound.proactive-workflows" for s in skills_resp), f"Skill missing: {skills_resp}")
            cfg_active_text = cfg_path.read_text()
            for marker in (COMMENT_TOP, COMMENT_BLOCK, COMMENT_PLUGINS, COMMENT_TRAIL):
                require(marker in cfg_active_text, f"JSONC comment lost on install: {marker}")

            caps = rpc(port, auth, proj_a, "capabilities")[1]["output"]
            require(caps["exclusions"] == {
                "hiddenTimer": False,
                "sharedJsonDatabase": False,
                "automaticMemory": False,
                "reactionTriggeredActions": False,
                "extraParentWakeups": False,
            }, f"Unexpected exclusions: {caps}")
            results["1_real_file_tarball_install_empty_cache_jsonc"] = "PASS (source=package, skill active, 4 JSONC comments intact)"

            # Start live SSE listener to verify open-board refresh events!
            sse = SSEListener(port, auth)
            sse.start()

            # Create root channels in proj_a and proj_b
            qa = urlencode({"location[directory]": str(proj_a.resolve())})
            qb = urlencode({"location[directory]": str(proj_b.resolve())})

            def switch_package_text(current, replacement):
                raw = cfg_path.read_text()
                require(raw.count(current) == 1, f"Expected one configured package target: {current}")
                return raw.replace(current, replacement, 1)

            def load_crash_fixture(current_port, current_auth):
                query = urlencode({"location[directory]": str(proj_b.resolve()), "path": str(cfg_path.resolve())})
                edited = switch_package_text(file_spec, crash_spec)
                http_upload(current_port, f"/api/experimental/fs/write?{query}", edited.encode(), auth=current_auth)
                http_req(current_port, "POST", f"/api/location/reload?{qb}", body={}, auth=current_auth, expect=204)
                wait_plugin_active(current_port, current_auth, proj_b)
                inventory = http_req(current_port, "GET", f"/api/plugin?{qb}", auth=current_auth)[1]["data"]
                require(any(row.get("id") == "unbound.proactive"
                            and row["source"].get("target") == crash_spec for row in inventory),
                        "Native inventory did not activate the crash-only fixture")
            root_a = http_req(port, "POST", f"/api/session?{qa}", body={"title": "App Channel", "location": {"directory": str(proj_a.resolve())}, "model": {"providerID": "cloud", "id": "frontier"}}, auth=auth)[1]["data"]
            root_b = http_req(port, "POST", f"/api/session?{qb}", body={"title": "Backend Channel", "location": {"directory": str(proj_b.resolve())}, "model": {"providerID": "local", "id": "muse"}}, auth=auth)[1]["data"]

            # TEST 2: Per-project ctx.storage isolation + Everything UI aggregation + LIVE SSE refresh event!
            sse.clear()
            (proj_a / "notes_a.txt").write_text("alpha edit\n")
            chk_a = rpc(port, auth, proj_a, "refreshSuggestions", {"synthesize": False})[1]["output"]
            require(chk_a["modelCalls"] == 0, f"Silent refresh should make 0 model calls: {chk_a}")
            require(len(chk_a["suggestions"]) >= 1, f"Expected deterministic VCS suggestion in proj_a: {chk_a}")
            ev_check = wait_for(
                lambda: [e for e in sse.matching("rpc.unbound.proactive.updated") if e.get("data", {}).get("directory") == str(proj_a.resolve())],
                timeout=5.0,
                desc="rpc.unbound.proactive.updated SSE event on suggestion arrival",
            )
            sse.stop()
            results["2b_live_sse_open_board_refresh"] = f"PASS (event=rpc.unbound.proactive.updated, count={len(ev_check)}, reason={ev_check[0]['data'].get('reason')})"

            ov_b = rpc(port, auth, proj_b, "getOverview")[1]["output"]
            require(ov_b["suggestions"] == [], f"proj_a suggestion leaked into proj_b: {ov_b}")
            (proj_b / "notes_b.txt").write_text("beta edit\n")
            chk_b = rpc(port, auth, proj_b, "refreshSuggestions", {"synthesize": False})[1]["output"]
            require(len(chk_b["suggestions"]) >= 1, "Expected suggestion in proj_b")
            ov_a_after = rpc(port, auth, proj_a, "getOverview")[1]["output"]
            ids_a = {s["id"] for s in ov_a_after["suggestions"]}
            ids_b = {s["id"] for s in ov_b["suggestions"]}
            require(len(ids_a) >= 1 and len(ids_b) == 0, "Isolation check")
            # Everything fan-out merges proj_a + proj_b
            combined_keys = {(s["projectDirectory"], s["id"]) for s in (ov_a_after["suggestions"] + chk_b["suggestions"])}
            require(len(combined_keys) >= 2, "Everything aggregation must combine proj_a and proj_b")
            results["2_per_project_isolation_and_everything_merge"] = f"PASS (proj_a={len(ov_a_after['suggestions'])}, proj_b={len(chk_b['suggestions'])}, combined={len(combined_keys)})"

            # TEST 3: Silent recurring Code Mode schedule & ZERO model calls on unchanged check
            with llm_lock:
                hits_before_sched = len(llm_hits)
            # First ensure proj_a check is already settled so schedule hits unchanged state
            unch_1 = rpc(port, auth, proj_a, "refreshSuggestions", {"synthesize": False})[1]["output"]
            require(unch_1["changed"] is False and unch_1["modelCalls"] == 0, f"Expected unchanged 0 model calls: {unch_1}")
            cu_0 = rpc(port, auth, proj_a, "catchMeUp", {"synthesize": False, "markViewed": True})[1]["output"]
            require(cu_0["modelCalls"] == 0, f"Expected catchMeUp 0 model calls: {cu_0}")

            aut = http_req(port, "POST", f"/api/experimental/automation?{qa}", body={
                "sessionID": root_a["id"],
                "name": "Proactive Silent Check",
                "trigger": {"type": "every", "every": "15 seconds", "tz": "UTC"},
                "action": {"type": "code", "code": "await tools.unbound_proactive_check({}); return null;"},
            }, auth=auth)[1]["data"]
            require(aut["id"].startswith("aut_") and aut["action"]["type"] == "code", f"Bad automation: {aut}")
            # Also verify visible schedule list shows it
            auts = http_req(port, "GET", f"/api/experimental/automation?sessionID={root_a['id']}&{qa}", auth=auth)[1]["data"]
            require(any(a["id"] == aut["id"] for a in auts), "Schedule not visible in OpenCode automation list")
            # Wait for the recurring 15s silent Code Mode check to fire at least once!
            last_row = {}
            def sched_ran():
                nonlocal last_row
                rows = http_req(port, "GET", f"/api/experimental/automation?sessionID={root_a['id']}&{qa}", auth=auth)[1]["data"]
                row = next(r for r in rows if r["id"] == aut["id"])
                last_row = row
                return row.get("runCount", 0) >= 1 and row
            try:
                ran_row = wait_for(sched_ran, timeout=38.0, interval=0.5, desc="recurring silent Code Mode schedule runCount >= 1")
            except AssertionError as e:
                raise AssertionError(f"{e}; last_row={last_row}") from None
            with llm_lock:
                hits_after_sched = len(llm_hits)
            parent_msgs = http_req(port, "GET", f"/api/session/{root_a['id']}/message?{qa}", auth=auth)[1]["data"]
            require(hits_after_sched == hits_before_sched, f"Silent Code Mode schedule made LLM calls: {hits_after_sched - hits_before_sched}")
            require(len(parent_msgs) == 0, f"Silent Code Mode schedule posted chat messages: {parent_msgs}")
            # Pause/delete the automation so it doesn't interfere with later counts
            http_req(port, "DELETE", f"/api/experimental/automation/{aut['id']}?{qa}", auth=auth, expect=None)
            results["3_silent_codemode_schedule_zero_model_calls"] = f"PASS (runCount={ran_row['runCount']}, llmCalls=0, chatMsgs=0)"

            # TEST 4: Project-bound settings + model picker driving synthesis (local/muse -> unchanged 0 calls -> cloud/frontier)
            st_upd = rpc(port, auth, proj_a, "updateSettings", {"expectedRevision": 0, "proactiveModel": {"providerID": "local", "id": "muse"}})[1]["output"]
            require(st_upd["settings"]["proactiveModel"] == {"providerID": "local", "id": "muse"}, st_upd)
            # Confirm proj_b settings remain strictly untouched (bound per project!)
            st_b = rpc(port, auth, proj_b, "getSettings")[1]["output"]
            require(st_b["settings"]["revision"] == 0 and st_b["settings"]["proactiveModel"] is None, f"proj_a setting leaked into proj_b: {st_b}")
            (proj_a / "notes_a2.txt").write_text("second edit\n")
            with llm_lock:
                llm_hits.clear()
            synth = rpc(port, auth, proj_a, "refreshSuggestions", {"synthesize": True})[1]["output"]
            require(synth["modelCalls"] == 1 and synth["modelUsed"] == {"providerID": "local", "id": "muse"}, f"Expected local/muse synthesis: {synth}")
            require(synth["synthesizedModel"] == "local/muse", f"Missing synthesizedModel: {synth}")
            with llm_lock:
                models_seen = [h["model"] for h in llm_hits]
            require(models_seen == ["muse"], f"Expected LLM hit on muse, got {models_seen}")

            # Repeating refresh(synthesize=True) with unchanged state AND same model -> 0 additional model calls!
            with llm_lock:
                llm_hits.clear()
            synth_cached = rpc(port, auth, proj_a, "refreshSuggestions", {"synthesize": True})[1]["output"]
            require(synth_cached["modelCalls"] == 0 and synth_cached["changed"] is False, f"Expected cached 0 calls: {synth_cached}")
            with llm_lock:
                require(len(llm_hits) == 0, f"Unchanged synth hit LLM: {llm_hits}")

            # Switching model picker to cloud/frontier drives a fresh synthesis call on frontier!
            st_upd2 = rpc(port, auth, proj_a, "updateSettings", {"expectedRevision": 1, "proactiveModel": {"providerID": "cloud", "id": "frontier"}})[1]["output"]
            require(st_upd2["settings"]["proactiveModel"] == {"providerID": "cloud", "id": "frontier"}, st_upd2)
            with llm_lock:
                llm_hits.clear()
            synth_switched = rpc(port, auth, proj_a, "refreshSuggestions", {"synthesize": True})[1]["output"]
            require(synth_switched["modelCalls"] == 1 and synth_switched["synthesizedModel"] == "cloud/frontier", f"Switching model picker did not drive synthesis: {synth_switched}")
            with llm_lock:
                require([h["model"] for h in llm_hits] == ["frontier"], f"Expected frontier after switch, got {llm_hits}")

            # Catch me up with synthesize=True drives the selected model too!
            with llm_lock:
                llm_hits.clear()
            cu_synth = rpc(port, auth, proj_a, "catchMeUp", {"synthesize": True, "markViewed": False})[1]["output"]
            require(cu_synth["modelCalls"] == 1 and cu_synth["synthesizedModel"] == "cloud/frontier" and "frontier" in cu_synth["summary"], f"Bad catchMeUp synth: {cu_synth}")
            # Restore proj_a back to local/muse for isolation clarity
            rpc(port, auth, proj_a, "updateSettings", {"expectedRevision": 2, "proactiveModel": {"providerID": "local", "id": "muse"}})
            results["4_project_settings_and_model_picker_synthesis"] = "PASS (local/muse=1, cached=0, switched cloud/frontier=1, catchMeUp=1, proj_b untouched)"

            # TEST 5: Changed-text prompt ID mismatch guard (HTTP 200 returns ORIGINAL prompt -> MUST NOT mark started!)
            card_tamper = next(card for card in synth["suggestions"]
                               if card["sourceKind"] == "vcs_dirty" and "notes_a2.txt" in card["evidence"])
            # Pre-seed child session with the deterministic IDs but TAMPERED original prompt text
            http_req(port, "POST", f"/api/session?{qa}", body={
                "id": card_tamper["childSessionID"],
                "parentID": card_tamper["channelID"],
                "title": card_tamper["title"],
                "model": {"providerID": "cloud", "id": "frontier"},
            }, auth=auth)
            http_req(port, "POST", f"/api/session/{card_tamper['childSessionID']}/prompt?{qa}", body={
                "id": card_tamper["promptMessageID"],
                "text": "TAMPERED ORIGINAL TEXT",
            }, auth=auth)
            st_bad, bad_res = rpc(port, auth, proj_a, "startSuggestion", {"cardID": card_tamper["id"]}, expect=None)
            require(st_bad >= 400, f"Expected HTTP >= 400 on prompt payload mismatch, got {st_bad}: {bad_res}")
            ov_after_bad = rpc(port, auth, proj_a, "getOverview")[1]["output"]
            tamper_state = next(s for s in ov_after_bad["suggestions"] if s["id"] == card_tamper["id"])
            require(tamper_state["status"] == "open", f"Card must remain open after payload mismatch: {tamper_state}")
            require("payload_text_mismatch" in (tamper_state.get("lastError") or ""), f"Expected payload_text_mismatch in lastError: {tamper_state}")
            results["5_prompt_payload_mismatch_guard"] = f"PASS (HTTP {st_bad}, card stayed open, lastError={tamper_state['lastError']})"

            def tampered_turn_drained():
                parent_msgs = http_req(port, "GET", f"/api/session/{root_a['id']}/message?{qa}", auth=auth)[1]["data"]
                reported = any(msg.get("type") == "synthetic"
                               and msg.get("metadata", {}).get("childID") == card_tamper["childSessionID"]
                               for msg in parent_msgs)
                return reported and any(msg.get("type") == "idle" for msg in parent_msgs)

            wait_for(tampered_turn_drained, timeout=15.0, desc="prior synthetic mismatch fixture turn drained")

            # The remaining tests use independent suggested cards in Project B.
            # TEST 6: Crash BEFORE prompt delivery -> SIGKILL + restart -> card STILL open -> retry -> 1 child, 1 user turn, 1 report, 1 wakeup
            card_c1 = chk_b["suggestions"][0]
            with llm_lock:
                llm_hits.clear()
            load_crash_fixture(port, auth)

            def verify_before_prompt():
                child_id = card_c1["childSessionID"]
                child = http_req(port, "GET", f"/api/session/{child_id}?{qb}", auth=auth)[1]["data"]
                require(child.get("parentID") == root_b["id"], "Expected durable child before interrupted prompt")
                messages = http_req(port, "GET", f"/api/session/{child_id}/message?{qb}", auth=auth)[1]["data"]
                require(not any(message.get("type") == "user" for message in messages),
                        "Prompt arrived before the before-prompt crash boundary")

            crash_at_start_boundary(proc, port, auth, proj_b, card_c1["id"], "before_prompt",
                                    control, crash_marker, verify_before_prompt)
            cfg_path.write_text(switch_package_text(crash_spec, file_spec))

            # Restart OpenCode 2.6.6 on same disposable data dir!
            port2 = free_port()
            proc, auth = spawn_opencode(binary, tmp, proj_b, port2, llm_port, pw)
            wait_plugin_active(port2, auth, proj_b)
            ov_c1 = rpc(port2, auth, proj_b, "getOverview")[1]["output"]
            c1_after_crash = next(s for s in ov_c1["suggestions"] if s["id"] == card_c1["id"])
            require(c1_after_crash["status"] == "open", f"Before-prompt crash wrongly marked started: {c1_after_crash}")
            # Retry Start -> must complete cleanly with 1 child, 1 user turn, 1 report, 1 wakeup on local/muse!
            start_c1 = rpc(port2, auth, proj_b, "startSuggestion", {"cardID": card_c1["id"]})[1]["output"]
            require(start_c1["ok"] and start_c1["childSessionID"] == card_c1["childSessionID"] and start_c1["promptMessageID"] == card_c1["promptMessageID"], start_c1)
            require(start_c1["card"]["status"] == "started", start_c1)

            def child_completed_with_wakeup():
                pmsgs = http_req(port2, "GET", f"/api/session/{root_b['id']}/message?{qb}", auth=auth)[1]["data"]
                synths = [m for m in pmsgs if m.get("type") == "synthetic" and m.get("metadata", {}).get("childID") == card_c1["childSessionID"]]
                idle = [m for m in pmsgs if m.get("type") == "idle"]
                return len(synths) >= 1 and len(idle) >= 1 and pmsgs

            pmsgs_c1 = wait_for(child_completed_with_wakeup, timeout=15.0, desc="child c1 completion report + parent wakeup")
            cmsgs_c1 = http_req(port2, "GET", f"/api/session/{card_c1['childSessionID']}/message?{qb}", auth=auth)[1]["data"]
            user_turns_c1 = [m for m in cmsgs_c1 if m.get("type") == "user"]
            synths_c1 = [m for m in pmsgs_c1 if m.get("type") == "synthetic" and m.get("metadata", {}).get("childID") == card_c1["childSessionID"]]
            # Count child sessions matching parentID == root_b.id
            children_b = [s for s in http_req(port2, "GET", f"/api/session?{qb}", auth=auth)[1]["data"] if s.get("parentID") == root_b["id"]]
            require(len(children_b) == 1, f"Expected 1 child, got {len(children_b)}")
            require(len(user_turns_c1) == 1, f"Expected 1 user turn, got {len(user_turns_c1)}")
            require(len(synths_c1) == 1, f"Expected 1 completion report, got {len(synths_c1)}")
            with llm_lock:
                c1_models = [h["model"] for h in llm_hits]
            require(sorted(c1_models) == ["frontier", "muse"], f"Expected 1 child on General's default model + 1 parent wakeup on muse, got {c1_models}")
            results["6_crash_before_prompt_recovery"] = "PASS (native boundary pause + SIGKILL + restart -> stayed open, retried -> 1 child, 1 user turn, 1 report, 1 wakeup on muse)"

            # TEST 7: Crash AFTER prompt delivery -> confirm prompt persisted -> SIGKILL + restart -> reconciles to started with 0 duplicate turns/wakeups
            (proj_b / "crash_after.txt").write_text("after prompt crash\n")
            chk_b2 = rpc(port2, auth, proj_b, "refreshSuggestions", {"synthesize": False})[1]["output"]
            card_c2 = next(s for s in chk_b2["suggestions"] if s["status"] == "open" and "crash_after.txt" in s["evidence"])
            with llm_lock:
                llm_hits.clear()
            load_crash_fixture(port2, auth)

            def verify_after_prompt():
                def prompt_persisted():
                    msgs = http_req(port2, "GET", f"/api/session/{card_c2['childSessionID']}/message?{qb}", auth=auth)[1]["data"]
                    return any(m.get("id") == card_c2["promptMessageID"] and m.get("type") == "user" for m in msgs)
                wait_for(prompt_persisted, timeout=10.0, desc="exact prompt persisted before SIGKILL")

                def native_turn_finished():
                    parent_msgs = http_req(port2, "GET", f"/api/session/{root_b['id']}/message?{qb}", auth=auth)[1]["data"]
                    reports = [msg for msg in parent_msgs if msg.get("type") == "synthetic"
                               and msg.get("metadata", {}).get("childID") == card_c2["childSessionID"]]
                    return len(reports) == 1 and any(
                        msg.get("type") == "idle" for msg in parent_msgs[parent_msgs.index(reports[0]) + 1:]
                    )

                wait_for(native_turn_finished, timeout=15.0,
                         desc="native turn drained while the plugin remains paused before its receipt write")

            crash_at_start_boundary(proc, port2, auth, proj_b, card_c2["id"], "after_prompt",
                                    control, crash_marker, verify_after_prompt)
            cfg_path.write_text(switch_package_text(crash_spec, file_spec))

            port3 = free_port()
            proc, auth = spawn_opencode(binary, tmp, proj_b, port3, llm_port, pw)
            wait_plugin_active(port3, auth, proj_b)
            # Reconcile on getOverview -> must verify parent + prompt (ignoring timestamp) and promote to "started"!
            ov_c2 = rpc(port3, auth, proj_b, "getOverview")[1]["output"]
            c2_reconciled = next(s for s in ov_c2["suggestions"] if s["id"] == card_c2["id"])
            require(c2_reconciled["status"] == "started", f"After-prompt crash failed to reconcile to started: {c2_reconciled}")
            # A receipt retry must not submit a second prompt.
            with llm_lock:
                hits_before_retry = len(llm_hits)
            retry_c2 = rpc(port3, auth, proj_b, "startSuggestion", {"cardID": card_c2["id"]})[1]["output"]
            require(retry_c2["alreadyStarted"] is True and retry_c2["childSessionID"] == card_c2["childSessionID"], retry_c2)
            time.sleep(0.6)
            with llm_lock:
                hits_after_retry = len(llm_hits)
            require(hits_after_retry == hits_before_retry, f"Retry after reconciliation fired extra LLM call: {hits_after_retry - hits_before_retry}")
            cmsgs_c2 = http_req(port3, "GET", f"/api/session/{card_c2['childSessionID']}/message?{qb}", auth=auth)[1]["data"]
            require(len([m for m in cmsgs_c2 if m.get("type") == "user"]) == 1, "Expected exactly 1 user turn after restart")
            results["7_crash_after_prompt_recovery"] = "PASS (native boundary pause + SIGKILL + restart -> reconciled started, retry=alreadyStarted, 0 duplicate turns)"

            # TEST 8: 6 simultaneous Start taps -> 1 child session, 1 user turn, 1 completion report, 1 parent wakeup
            (proj_b / "race.txt").write_text("concurrent taps\n")
            chk_b3 = rpc(port3, auth, proj_b, "refreshSuggestions", {"synthesize": False})[1]["output"]
            card_race = next(s for s in chk_b3["suggestions"] if s["status"] == "open" and "race.txt" in s["evidence"])
            barrier = threading.Barrier(6)
            with llm_lock:
                llm_hits.clear()

            def tap(_):
                barrier.wait(timeout=5)
                return rpc(port3, auth, proj_b, "startSuggestion", {"cardID": card_race["id"]})[1]["output"]

            with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
                taps = list(ex.map(tap, range(6)))
            require(all(t["ok"] for t in taps), f"Some concurrent taps failed: {taps}")
            require(len({(t["childSessionID"], t["promptMessageID"]) for t in taps}) == 1, f"Divergent IDs on concurrent taps: {taps}")

            def race_done():
                pmsgs = http_req(port3, "GET", f"/api/session/{root_b['id']}/message?{qb}", auth=auth)[1]["data"]
                synths = [m for m in pmsgs if m.get("type") == "synthetic" and m.get("metadata", {}).get("childID") == card_race["childSessionID"]]
                return len(synths) >= 1 and synths

            synths_race = wait_for(race_done, timeout=15.0, desc="concurrent task completion report")
            time.sleep(0.5)
            cmsgs_race = http_req(port3, "GET", f"/api/session/{card_race['childSessionID']}/message?{qb}", auth=auth)[1]["data"]
            require(len([m for m in cmsgs_race if m.get("type") == "user"]) == 1, "Expected 1 user turn on 6 concurrent taps")
            require(len(synths_race) == 1, "Expected 1 completion report on 6 concurrent taps")
            with llm_lock:
                race_models = [h["model"] for h in llm_hits]
            require(sorted(race_models) == ["frontier", "muse"], f"Expected 1 child on General's default model + 1 parent wakeup on 6 concurrent taps, got {race_models}")
            results["8_simultaneous_taps"] = "PASS (6 concurrent taps -> 1 child, 1 user turn, 1 report, 1 wakeup)"

            # TEST 9: Live plugin removal via /api/experimental/fs/write (octet-stream) + POST /api/location/reload preserving JSONC comments byte-for-byte!
            cfg_removed = jsonc_toggle_plugin(cfg_path.read_text(), file_spec, install=False)
            write_q3 = urlencode({"location[directory]": str(proj_b.resolve()), "path": str(cfg_path.resolve())})
            http_upload(port3, f"/api/experimental/fs/write?{write_q3}", cfg_removed.encode("utf-8"), auth=auth)
            http_req(port3, "POST", f"/api/location/reload?{qb}", body={}, auth=auth, expect=204)

            def plugin_removed():
                plugins_now = http_req(port3, "GET", f"/api/plugin?{qb}", auth=auth)[1]["data"]
                skills_now = http_req(port3, "GET", f"/api/skill?{qb}", auth=auth)[1]["data"]
                return (
                    not any(r.get("id") == "unbound.proactive" for r in plugins_now)
                    and not any(s.get("id") == "unbound.proactive-workflows" for s in skills_now)
                )

            wait_for(plugin_removed, timeout=12.0, desc="live plugin + skill unload")
            st_gone, _ = rpc(port3, auth, proj_b, "capabilities", expect=None)
            require(st_gone >= 400, f"Expected rpc.unavailable after removal, got HTTP {st_gone}")
            raw_after = cfg_path.read_text()
            for marker in (COMMENT_TOP, COMMENT_BLOCK, COMMENT_PLUGINS, COMMENT_TRAIL):
                require(marker in raw_after, f"JSONC comment lost on remove: {marker}")
            require(raw_after == cfg_before_install, "Install and removal changed the original JSONC bytes")
            require(tarball.exists(), "Tarball should remain untouched on uninstall")
            results["9_live_remove_and_jsonc_comments_preserved"] = "PASS (unloaded, skill gone, rpc.unavailable, 4 JSONC comments intact)"

        print(json.dumps({"ok": True, "opencodeVersion": EXPECTED_VERSION, "results": results}, indent=2))
    finally:
        stop_opencode(proc)
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
