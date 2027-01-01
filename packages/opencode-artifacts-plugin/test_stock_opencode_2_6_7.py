#!/usr/bin/env python3
"""Offline sandboxed tarball & lifecycle proof suite for @unbound/opencode-artifacts on stock OpenCode 2.6.6 or 2.6.7."""
import argparse
import base64
import gzip
import hashlib
import http.client
import io
import json
import os
import runpy
import secrets
import struct
import subprocess
import tarfile
import tempfile
import threading
import time
import zlib
from contextlib import contextmanager
from pathlib import Path, PurePosixPath
from urllib.parse import quote, urlencode

HOST = "127.0.0.1"
# macOS arm64 release binaries, by SHA-256.
RELEASES = {
    "6cf372013e95085a93ebfad70addd126c32fa7c4792d3c933021fb38f158756f": "2.6.6",
    "c9590fb67689521185e5f7d640c34ac40a7bde4a4cd5bc11aefb5c73d78e2edc": "2.6.7",
}
SANDBOX = "/usr/bin/sandbox-exec"
PLUGIN_DIR = Path(__file__).resolve().parent
REPO_ROOT = PLUGIN_DIR.parents[1]

PKG_NAME = "@unbound/opencode-artifacts"
PKG_VERSION = json.loads((PLUGIN_DIR / "package.json").read_text())["version"]
PKG_TARGET = f"{PKG_NAME}@{PKG_VERSION}"
PACKAGE_FILES = ("package.json", "index.mjs", "review.mjs", "designer.mjs", "look.mjs", "theme.mjs", "scenes.mjs", "unbound.js", "skills/make-artifacts/SKILL.md", "skills/draw-in-replies/SKILL.md",
                 "skills/animate-video/SKILL.md", "skills/animate-video/render.mjs", "LICENSE")
# A page that brings its own background keeps every byte, so the checks can compare whole files.
PAGE = "<html><head><style>body{background:#fff}</style></head><body>"
COMMENT_TOP = "// Preserve top-level fixture comment"
COMMENT_PLUGINS = "// Preserve inline plugins fixture comment"


def require(cond, msg):
    if not cond:
        raise AssertionError(msg)


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def release_version(binary):
    with binary.open("rb") as handle:
        digest = hashlib.file_digest(handle, "sha256").hexdigest()
    require(digest in RELEASES, f"Not a tested stock OpenCode release: {digest}")
    return RELEASES[digest]


def checked_binary(path):
    binary = path.resolve(strict=True)
    release_version(binary)
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(binary)], check=True, capture_output=True)
    return binary


def make_png_bytes():
    """Create a deterministic valid 2x2 RGB PNG image."""
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", 2, 2, 8, 2, 0, 0, 0)
    raw = b"".join(b"\x00" + b"\xc1\x5f\x3c\x14\x14\x13" for _ in range(2))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")


def build_and_verify_tarball(source_dir, out_tarball):
    """Build deterministic .tgz from plugin source and return its SHA-512 base64 integrity."""
    raw_buf = io.BytesIO()
    with tarfile.open(fileobj=raw_buf, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        for rel in PACKAGE_FILES:
            src = source_dir / rel
            require(src.is_file() and not src.is_symlink(), f"Missing/unsafe plugin source: {src}")
            data = src.read_bytes()
            info = tarfile.TarInfo(name="package/" + rel)
            info.size = len(data)
            info.mode = 0o644
            info.uid = 0
            info.gid = 0
            info.uname = ""
            info.gname = ""
            info.mtime = 0
            archive.addfile(info, io.BytesIO(data))
    compressed = io.BytesIO()
    with gzip.GzipFile(filename="", fileobj=compressed, mode="wb", mtime=0) as stream:
        stream.write(raw_buf.getvalue())
    gz_bytes = compressed.getvalue()
    with out_tarball.open("xb") as handle:
        handle.write(gz_bytes)
    integrity = base64.b64encode(hashlib.sha512(gz_bytes).digest()).decode()
    return integrity


def stage_verified_tarball(tarball, expected_integrity, workspace):
    """Strict tarball audit matching apple/Tests/StockOpenCode/run-ui.py before staging into isolated npm cache."""
    with tarball.open("rb") as f:
        actual = base64.b64encode(hashlib.file_digest(f, "sha512").digest()).decode()
        require(actual == expected_integrity, "Plugin tarball SHA-512 mismatch.")
        f.seek(0)
        payload = {}
        allowed = {"package/" + name for name in PACKAGE_FILES}
        with tarfile.open(fileobj=f, mode="r:gz") as archive:
            for entry in archive:
                require(entry.name in allowed and entry.name not in payload and entry.isfile()
                        and 0 < entry.size <= 2 * 1024 * 1024,
                        f"Unexpected package file: {entry.name}")
                payload[entry.name] = archive.extractfile(entry).read()
        require(set(payload) == allowed, "Plugin tarball is missing required files.")
        dest = workspace / "home/.xdg-cache/opencode/npm" / PKG_TARGET / "1/node_modules" / PKG_NAME
        dest.mkdir(parents=True)
        for member, content in payload.items():
            target = dest.joinpath(*PurePosixPath(member).parts[1:])
            target.parent.mkdir(parents=True, exist_ok=True)
            with target.open("xb") as handle:
                handle.write(content)
    pkg = json.loads((dest / "package.json").read_text())
    require(pkg.get("name") == PKG_NAME, f"Unexpected package name: {pkg.get('name')}")
    require(pkg.get("version") == PKG_VERSION, f"Unexpected package version: {pkg.get('version')}")
    require(pkg.get("exports", {}).get(".") == "./index.mjs", f"Unexpected main export: {pkg.get('exports')}")
    require(not pkg.get("dependencies") and not pkg.get("peerDependencies"), "Unexpected runtime dependencies.")
    skill = dest / "skills/make-artifacts/SKILL.md"
    require(skill.is_file() and not skill.is_symlink() and skill.stat().st_size > 0, "Missing/invalid SKILL.md")
    return dest


def http_req(port_num, method, path, body=None, auth=None, expect=200, timeout=20, raw_bytes=False):
    conn = http.client.HTTPConnection(HOST, port_num, timeout=timeout)
    headers = {}
    payload = None
    if body is not None:
        payload = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    if auth:
        headers["Authorization"] = auth
    try:
        conn.request(method, path, payload, headers)
        resp = conn.getresponse()
        raw = resp.read()
        if expect is not None and resp.status != expect:
            raise AssertionError(f"{method} {path} -> HTTP {resp.status} (expected {expect}): {raw[:500]!r}")
        if not raw_bytes and raw and resp.headers.get("Content-Type", "").startswith("application/json"):
            return resp.status, json.loads(raw)
        return resp.status, raw
    finally:
        conn.close()


class SSECollector:
    def __init__(self, port_num, auth):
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

    def matching(self, event_type):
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


@contextmanager
def start_opencode(binary, offline, workspace, project_dir, model_port):
    """Run stock OpenCode strictly inside workspace with zero access to the repo checkout."""
    listener = offline["port"]()
    password = secrets.token_urlsafe(32)
    auth = "Basic " + base64.b64encode(f"opencode:{password}".encode()).decode()
    home = workspace / "home"
    tmp = workspace / "tmp"
    env = {
        "HOME": str(home),
        "USER": "fixture",
        "LOGNAME": "fixture",
        "LANG": "en_US.UTF-8",
        "PATH": "/usr/bin:/bin",
        "TMPDIR": str(tmp),
        "XDG_CONFIG_HOME": str(home / ".config"),
        "XDG_DATA_HOME": str(home / ".xdg-data"),
        "XDG_CACHE_HOME": str(home / ".xdg-cache"),
        "XDG_STATE_HOME": str(home / ".xdg-state"),
        "SHELL": "/bin/sh",
        "ENV": "/dev/null",
        "OPENCODE_PASSWORD": password,
        "OPENCODE_DISABLE_AUTOUPDATE": "1",
        "OPENCODE_DISABLE_MODELS_FETCH": "1",
        "OPENCODE_DISABLE_DEFAULT_PLUGINS": "1",
        "OPENCODE_DISABLE_CLAUDE_CODE": "1",
    }
    cmd = [
        SANDBOX,
        "-D", f"WORKSPACE={workspace}",
        "-D", f"STOCK={binary}",
        "-D", f"OWNER_HOME={Path.home().resolve()}",
        "-D", f"CHECKOUT={REPO_ROOT}",
    ]
    policy = f'''
(version 1)
(allow default)
(deny network* process-exec)
(deny file-write* (subpath "/"))
(deny file-read* (subpath (param "OWNER_HOME")) (subpath (param "CHECKOUT"))
    (subpath "/Users") (subpath "/Volumes") (subpath "/Library/Keychains")
    (subpath "/private/var/folders") (subpath "/private/var/root")
    (subpath "/private/var/tmp") (subpath "/private/tmp"))
(allow file-read-metadata (literal "/private/tmp"))
(allow file-read* (literal (param "STOCK")))
(allow file-read* file-write* (subpath (param "WORKSPACE")))
(allow file-write* (literal "/dev/null"))
(allow process-exec (literal (param "STOCK")) (literal "/usr/bin/git") (literal "/bin/sh") (literal "/bin/bash"))
(allow network-bind network-inbound (local ip "localhost:{listener}"))
(allow network-outbound (remote ip "localhost:{model_port}"))
'''
    for index, parent in enumerate(workspace.parents):
        if parent == Path("/"):
            break
        cmd.extend(["-D", f"PARENT{index}={parent}"])
        policy += f'(allow file-read-metadata (literal (param "PARENT{index}")))\n'

    cmd.extend(["-p", policy, str(binary), "serve", "--stdio", "--hostname", HOST, "--port", str(listener)])
    startup_file = workspace / "startup.json"
    stderr_file = workspace / "server.log"
    with startup_file.open("wb") as stdout, stderr_file.open("wb") as stderr:
        proc = subprocess.Popen(
            cmd, cwd=project_dir, env=env, stdin=subprocess.PIPE, stdout=stdout, stderr=stderr, start_new_session=True
        )
        try:
            def started():
                require(proc.poll() is None, f"OpenCode exited early: {stderr_file.read_text(errors='replace')[-2000:]}")
                try:
                    info = json.loads(startup_file.read_text())
                    return info.get("url", "").rstrip("/") == f"http://{HOST}:{listener}"
                except json.JSONDecodeError:
                    return False

            offline["wait_for"](started, "OpenCode startup", seconds=20)
            _, info = http_req(listener, "GET", "/api/info", auth=auth)
            require(info.get("version") == release_version(binary), f"Unexpected version: {info}")
            yield listener, auth
        finally:
            try:
                proc.stdin.close()
            except Exception:
                pass
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                offline["stop_child"](proc)


def write_commented_config(path, cfg):
    path.parent.mkdir(parents=True, exist_ok=True)
    raw = json.dumps(cfg, indent=2)
    raw = raw.replace('"plugins": [', '"plugins": [\n    ' + COMMENT_PLUGINS, 1)
    path.write_text(COMMENT_TOP + "\n" + raw + "\n")


def assert_comments_preserved(path):
    txt = path.read_text()
    require(txt.count(COMMENT_TOP) == 1, f"Top comment lost: {txt[:300]!r}")
    require(txt.count(COMMENT_PLUGINS) == 1, f"Plugins comment lost: {txt[:300]!r}")


def edit_plugins_preserving_comments(path, add=None, remove=None):
    txt = path.read_text()
    if add:
        marker = COMMENT_PLUGINS + "\n"
        require(marker in txt, "Expected inline comment marker")
        txt = txt.replace(marker, marker + f'    "{add}",\n', 1)
    if remove:
        target_line = f'    "{remove}",\n'
        require(target_line in txt, f"Expected plugin entry line for {remove}")
        txt = txt.replace(target_line, "", 1)
    path.write_text(txt)
    assert_comments_preserved(path)


def base_config(offline, model, *, plugins, codemode):
    provider = model.config("first")
    cfg = offline["engine_profile"]("omlx/first", {"omlx": provider}, model.server_port)
    cfg["shell"] = "/bin/sh"
    cfg["plugins"] = list(cfg.get("plugins", [])) + plugins
    cfg["permissions"] = [{"action": "*", "resource": "*", "effect": "allow"}]
    if not codemode:
        cfg["permissions"].append({"action": "execute", "resource": "*", "effect": "deny"})
    cfg["experimental"] = {
        "artifacts": True,
        "full_codemode": False,
        "codemode_vm": False,
        "session_tools": True,
    }
    return cfg


def wait_for_plugin(port_num, auth, project_dir, offline, *, present):
    q = urlencode({"location[directory]": str(project_dir)})

    def check():
        _, resp = http_req(port_num, "GET", f"/api/plugin?{q}", auth=auth)
        rows = resp.get("data", [])
        if not rows:
            return None
        match = [r for r in rows if r.get("id") == "unbound.artifacts"]
        if present:
            if match and match[0].get("state", {}).get("status") == "active":
                return match[0]
            if match and match[0].get("state", {}).get("status") == "failed":
                raise AssertionError(f"Plugin failed to load: {match[0]}")
            return None
        return True if not match else None

    return offline["wait_for"](check, f"plugin present={present}", seconds=15, interval=0.15)


def wait_idle(port_num, auth, session_id, offline, min_messages=1):
    def check():
        _, active = http_req(port_num, "GET", "/api/session/active", auth=auth)
        if session_id in active.get("data", {}):
            return None
        _, hist = http_req(port_num, "GET", f"/api/session/{session_id}/message?order=asc&limit=50", auth=auth)
        rows = hist.get("data", [])
        if len(rows) >= min_messages:
            return rows
        return None

    return offline["wait_for"](check, f"session {session_id} idle", seconds=25, interval=0.1)


def send_prompt(port_num, auth, session_id, text):
    msg_id = "msg_" + secrets.token_hex(16)
    http_req(port_num, "POST", f"/api/session/{session_id}/prompt", body={"id": msg_id, "text": text}, auth=auth)
    return msg_id


def rpc_call(port_num, auth, project_dir, method, payload):
    q = urlencode({"location[directory]": str(project_dir)})
    _, resp = http_req(port_num, "POST", f"/api/rpc/unbound.artifacts/{method}?{q}", body={"input": payload}, auth=auth)
    return resp["output"]


def fs_read_bytes(port_num, auth, project_dir, rel_path):
    q = urlencode({"location[directory]": str(project_dir)})
    encoded = "/".join(quote(seg, safe="") for seg in rel_path.split("/"))
    _, raw = http_req(port_num, "GET", f"/api/fs/read/{encoded}?{q}", auth=auth, raw_bytes=True)
    return raw


def create_session(port_num, auth, project_dir, title):
    _, resp = http_req(port_num, "POST", "/api/session", body={
        "location": {"directory": str(project_dir)},
        "title": title,
        "model": {"providerID": "omlx", "id": "first"},
    }, auth=auth)
    return resp["data"]["id"], resp["data"].get("projectID")


def run_all_proofs(binary, scratch, tarball_out=None):
    binary = checked_binary(binary)

    offline = runpy.run_path(str(REPO_ROOT / "scripts/test_opencode_offline.py"))
    results = {"opencodeVersion": release_version(binary), "proofs": {}, "observedGaps": {}}

    with tempfile.TemporaryDirectory(prefix="artifactproof.", dir=scratch) as tmp_root, offline["Models"]() as model:
        root = Path(tmp_root)
        tarball = root / f"unbound-opencode-artifacts-{PKG_VERSION}.tgz"
        tarball_integrity = build_and_verify_tarball(PLUGIN_DIR, tarball)
        duplicate = root / "rebuild.tgz"
        repeat_integrity = build_and_verify_tarball(PLUGIN_DIR, duplicate)
        tarball_bytes = tarball.read_bytes()
        require(repeat_integrity == tarball_integrity and duplicate.read_bytes() == tarball_bytes,
                "The same source produced a different tarball.")
        results["tarball"] = {
            "package": PKG_NAME,
            "version": PKG_VERSION,
            "target": PKG_TARGET,
            "sha512Integrity": tarball_integrity,
            "sizeBytes": tarball.stat().st_size,
            "rebuildMatched": True,
        }

        mt = threading.Thread(target=model.serve_forever, daemon=True)
        mt.start()
        try:
            # --- Scenario A: Full tarball lifecycle (direct tools, execute denied) ---
            ws = root / "lifecycle"
            proj = ws / "project"
            proj_b = ws / "project_b"
            for sub in ("home/.config/opencode", "home/.xdg-data", "home/.xdg-cache", "home/.xdg-state", "tmp", "project", "project_b"):
                (ws / sub).mkdir(parents=True)
            stage_verified_tarball(tarball, tarball_integrity, ws)

            cfg_path = ws / "home/.config/opencode/opencode.jsonc"
            write_commented_config(cfg_path, base_config(offline, model, plugins=[], codemode=False))

            large_json = json.dumps({"padding": "A" * 71_000, "version": 1})
            png_bytes = make_png_bytes()
            index_v1 = PAGE + "<h1>v1</h1><link rel='stylesheet' href='./styles/old.css'><img src='./assets/logo.png'></body></html>"
            old_css = "body { color: #141413; }"
            index_v2 = PAGE + "<h1>v2</h1><link rel='stylesheet' href='./styles/new.css'><img src='./assets/logo.png'></body></html>"
            new_css = "body { background: #FAF9F5; }"
            index_v3 = PAGE + "<h1>v3 after reinstall</h1><img src='./assets/logo.png'></body></html>"

            build_out = proj / "build-out"
            (build_out / "styles").mkdir(parents=True)
            (build_out / "data").mkdir(parents=True)
            (build_out / "assets").mkdir(parents=True)
            (build_out / "index.html").write_text(index_v1)
            (build_out / "styles/old.css").write_text(old_css)
            (build_out / "data/large.json").write_text(large_json)
            (build_out / "assets/logo.png").write_bytes(png_bytes)

            with start_opencode(binary, offline, ws, proj, model.server_port) as (p, auth):
                q_loc = urlencode({"location[directory]": str(proj)})
                sid, proj_a_id = create_session(p, auth, proj, "Lifecycle Proof")
                sid_b, proj_b_id = create_session(p, auth, proj_b, "Second Plain Folder")

                # 1. Boot clean (plugin absent)
                wait_for_plugin(p, auth, proj, offline, present=False)

                sse = SSECollector(p, auth)
                sse.start()
                try:
                    # 2. Install via JSONC edit preserving comments -> Reload -> Runtime discovery
                    edit_plugins_preserving_comments(cfg_path, add=PKG_TARGET)
                    http_req(p, "POST", "/api/location/reload", auth=auth, expect=204)
                    plugin_row = wait_for_plugin(p, auth, proj, offline, present=True)
                    require(plugin_row.get("source", {}).get("target") == PKG_TARGET, f"Unexpected plugin source: {plugin_row}")

                    _, skills_resp = http_req(p, "GET", f"/api/skill?{q_loc}", auth=auth)
                    skill_ids = [s.get("id") for s in skills_resp.get("data", [])]
                    require({"unbound.make", "unbound.draw"} <= set(skill_ids), f"Skill missing: {skill_ids}")

                    caps = rpc_call(p, auth, proj, "capabilities", {})
                    require(caps["experimentalArtifactKeys"] == ["reload", "transform"], f"Unexpected artifact keys: {caps}")
                    require(caps["hasArtifactReadApi"] is False and caps["hasArtifactListApi"] is False, f"Unexpected read/list: {caps}")
                    require(caps["hasSessionCwdApi"] is False, f"Unexpected session.cwd: {caps}")
                    require(caps["officeExportsEnabled"] is False, "Office exports must remain disabled")
                    require(caps["readToolAvailable"] is True, "opencode_artifact_read unavailable")

                    results["proofs"]["1_tarball_install_reload_discovery"] = {
                        "passed": True,
                        "source": plugin_row["source"],
                        "capabilities": caps,
                    }

                    # Initialize both locations and require the same context for follow-up reads.
                    for place in (proj,proj_b):
                        q=urlencode({"location[directory]":str(place)})
                        http_req(p,"GET",f"/api/experimental/artifacts/providers?{q}",auth=auth)
                        http_req(p,"GET",f"/api/experimental/artifacts?{q}",auth=auth)
                    time.sleep(0.65)
                    # Clear provider-setup artifact.updated events before measuring CRUD events.
                    time.sleep(0.2)
                    setup_artifact_events = len(sse.matching("artifact.updated"))
                    sse.clear()

                    # 3. Multi-file bundle create (directory w/ >64K + binary PNG) -> update (files)
                    model.queue("CREATE_BUNDLE_V1", "opencode_artifact_create", {
                        "title": "Bundled Dashboard",
                        "directory": str(build_out),
                    })
                    send_prompt(p, auth, sid, "CREATE_BUNDLE_V1")
                    hist1 = wait_idle(p, auth, sid, offline, min_messages=2)
                    c_part = next(
                        part for m in hist1 if m.get("type") == "assistant"
                        for part in m.get("content", [])
                        if part.get("type") == "tool" and part.get("name") == "opencode_artifact_create"
                    )
                    require(c_part["state"]["status"] == "completed", f"create failed: {c_part}")
                    require(c_part["state"]["content"][0]["text"].startswith("Published Bundled Dashboard"), "Original content altered")
                    meta1 = c_part["state"].get("metadata", {}).get("unboundArtifact")
                    require(meta1 and meta1["snapshotSaved"] is True and meta1["revision"] == 1 and meta1["fileCount"] == 4, f"Bad meta1: {meta1}")
                    art_id = meta1["id"]

                    time.sleep(.25)
                    results["extended"]={"afterOriginalCreate":len(sse.matching("artifact.updated"))}
                    # Update replacing index.html, adding styles/new.css, dropping styles/old.css,
                    # carrying forward >64 KiB data/large.json and binary assets/logo.png.
                    model.queue("UPDATE_BUNDLE_V2", "opencode_artifact_update", {
                        "id": art_id,
                        "files": {
                            "index.html": index_v2,
                            "styles/new.css": new_css,
                        },
                    })
                    send_prompt(p, auth, sid, "UPDATE_BUNDLE_V2")
                    hist2 = wait_idle(p, auth, sid, offline, min_messages=4)
                    u_part = next(
                        part for m in hist2 if m.get("type") == "assistant"
                        for part in m.get("content", [])
                        if part.get("type") == "tool" and part.get("name") == "opencode_artifact_update"
                    )
                    require(u_part["state"]["content"][0]["text"].startswith("Updated Bundled Dashboard"), "Original update content altered")
                    meta2 = u_part["state"].get("metadata", {}).get("unboundArtifact")
                    require(meta2 and meta2["snapshotSaved"] is True and meta2["revision"] == 2 and meta2["fileCount"] == 4, f"Bad meta2: {meta2}")

                    time.sleep(.25)
                    results["extended"]["afterOriginalUpdate"]=len(sse.matching("artifact.updated"))
                    # Cross-check against Stock OpenCode live /view/*
                    _, live_v2_html = http_req(p, "GET", f"/api/experimental/artifacts/{art_id}/view/index.html", auth=auth, raw_bytes=True)
                    _, live_large = http_req(p, "GET", f"/api/experimental/artifacts/{art_id}/view/data/large.json", auth=auth, raw_bytes=True)
                    _, live_png = http_req(p, "GET", f"/api/experimental/artifacts/{art_id}/view/assets/logo.png", auth=auth, raw_bytes=True)
                    _, live_new_css = http_req(p, "GET", f"/api/experimental/artifacts/{art_id}/view/styles/new.css", auth=auth, raw_bytes=True)
                    http_req(p, "GET", f"/api/experimental/artifacts/{art_id}/view/styles/old.css", auth=auth, expect=404)
                    require(live_v2_html == index_v2.encode(), "Live index.html mismatch")
                    require(live_large == large_json.encode(), "Live large.json mismatch")
                    require(live_png == png_bytes, "Live logo.png mismatch")
                    require(live_new_css == new_css.encode(), "Live new.css mismatch")

                    # Verify Revision 1 & 2 via plugin RPC
                    rev1 = rpc_call(p, auth, proj, "getRevision", {"artifactID": art_id, "revision": 1})
                    rev2 = rpc_call(p, auth, proj, "getRevision", {"artifactID": art_id, "revision": 2})
                    require(rev1["files"]["index.html"] == index_v1 and rev1["files"]["styles/old.css"] == old_css, "rev1 text mismatch")
                    require(rev1["files"]["data/large.json"] == large_json, "rev1 large.json mismatch")
                    require(base64.b64decode(rev1["binaryFiles"]["assets/logo.png"]["base64"]) == png_bytes, "rev1 PNG mismatch")
                    require(rev2["files"]["index.html"] == index_v2 and rev2["files"]["styles/new.css"] == new_css, "rev2 text mismatch")
                    require("styles/old.css" not in rev2["files"], "rev2 kept dropped old.css")
                    require(rev2["files"]["data/large.json"] == large_json, "rev2 large.json mismatch")
                    require(base64.b64decode(rev2["binaryFiles"]["assets/logo.png"]["base64"]) == png_bytes, "rev2 PNG mismatch")

                    lst = rpc_call(p, auth, proj, "listRevisions", {"artifactID": art_id})
                    folder_name = lst["folderName"]
                    require(lst["latestRevisionVerified"], "Latest archive did not verify")
                    expected_suffix = hashlib.sha256(art_id.encode()).hexdigest()[:10]
                    require(folder_name == f"Bundled Dashboard - {expected_suffix}", "Unexpected archive folder")
                    require(not rpc_call(p, auth, proj_b, "listRevisions", {"artifactID": art_id})["found"],
                            "Another project read this archive index")
                    require(not rpc_call(p, auth, proj_b, "getRevision", {"artifactID": art_id, "revision": 1})["found"],
                            "Another project read this revision")

                    results["proofs"]["2_multifile_large_and_binary_history"] = {
                        "passed": True,
                        "artifactID": art_id,
                        "folderName": folder_name,
                        "rev1FileCount": len(rev1["fileManifest"]),
                        "rev2FileCount": len(rev2["fileManifest"]),
                        "pngSha256": sha256_bytes(png_bytes),
                        "largeJsonBytes": len(large_json.encode()),
                    }

                    # 4A. Direct HTTP with omitted >64 KiB file -> must refuse partial snapshot (snapshotsDisabled=True)
                    _, rest_omitted = http_req(p, "POST", f"/api/experimental/artifacts?{q_loc}", body={
                        "sessionID": sid,
                        "title": "REST Omitted",
                        "visibility": "local",
                        "files": {
                            "index.html": PAGE + "REST omitted</body></html>",
                            "data/oversized.txt": "Z" * 71_680,
                        },
                    }, auth=auth)
                    rest_omit_id = rest_omitted["data"]["id"]
                    require(rpc_call(p, auth, proj, "listRevisions", {"artifactID": rest_omit_id})["found"] is False,
                            "REST create unexpectedly invoked plugin hook")

                    model.queue("UPDATE_REST_OMITTED", "opencode_artifact_update", {
                        "id": rest_omit_id,
                        "files": {"index.html": PAGE + "After update</body></html>"},
                    })
                    send_prompt(p, auth, sid, "UPDATE_REST_OMITTED")
                    hist_ro = wait_idle(p, auth, sid, offline, min_messages=6)
                    ro_part = next(
                        part for m in hist_ro if m.get("type") == "assistant"
                        for part in m.get("content", [])
                        if part.get("type") == "tool"
                        and part.get("name") == "opencode_artifact_update"
                        and part.get("state", {}).get("input", {}).get("id") == rest_omit_id
                    )
                    ro_meta = ro_part["state"]["metadata"]["unboundArtifact"]
                    require(ro_meta["snapshotSaved"] is False and ro_meta["gap"] == "unreadable_omitted_files", f"Expected refusal: {ro_meta}")
                    ro_list = rpc_call(p, auth, proj, "listRevisions", {"artifactID": rest_omit_id})
                    require(ro_list["snapshotsDisabled"] is True and len(ro_list["revisions"]) == 0, f"Wrote partial revision: {ro_list}")
                    # Confirm zero disk version folder created for refused artifact
                    _, vs_list = http_req(p, "GET", f"/api/fs/list?{urlencode({'location[directory]': str(proj), 'path': 'Artifacts/Versions'})}", auth=auth)
                    require(not any("REST Omitted" in e.get("path", "") for e in vs_list.get("data", [])), "Refused artifact wrote folder to disk!")

                    # 4B. Direct HTTP inline-only (0 omitted files) -> complete baseline recovery works
                    _, rest_inline = http_req(p, "POST", f"/api/experimental/artifacts?{q_loc}", body={
                        "sessionID": sid,
                        "title": "REST Inline Only",
                        "visibility": "local",
                        "files": {"index.html": PAGE + "Inline v1</body></html>"},
                    }, auth=auth)
                    rest_in_id = rest_inline["data"]["id"]
                    model.queue("UPDATE_REST_INLINE", "opencode_artifact_update", {
                        "id": rest_in_id,
                        "files": {"index.html": PAGE + "Inline v2</body></html>"},
                    })
                    send_prompt(p, auth, sid, "UPDATE_REST_INLINE")
                    wait_idle(p, auth, sid, offline, min_messages=8)
                    ri_rev1 = rpc_call(p, auth, proj, "getRevision", {"artifactID": rest_in_id, "revision": 1})
                    ri_rev2 = rpc_call(p, auth, proj, "getRevision", {"artifactID": rest_in_id, "revision": 2})
                    require(ri_rev1["meta"]["action"] == "recovered-baseline" and ri_rev1["files"]["index.html"] == PAGE + "Inline v1</body></html>", "Inline baseline mismatch")
                    require(ri_rev2["meta"]["action"] == "update" and ri_rev2["files"]["index.html"] == PAGE + "Inline v2</body></html>", "Inline v2 mismatch")

                    # 4C. Out-of-band HTTP PATCH injecting >64 KiB file breaks continuity -> disables snapshots honestly
                    time.sleep(0.05)  # Ensure distinct millisecond time.updated
                    http_req(p, "PATCH", f"/api/experimental/artifacts/{rest_in_id}?{q_loc}", body={
                        "files": {"index.html": PAGE + "HTTP patch</body></html>", "data/big.bin.txt": "X" * 70_000},
                    }, auth=auth)
                    model.queue("UPDATE_AFTER_OOB_PATCH", "opencode_artifact_update", {
                        "id": rest_in_id,
                        "files": {"index.html": PAGE + "Tool after HTTP patch</body></html>"},
                    })
                    send_prompt(p, auth, sid, "UPDATE_AFTER_OOB_PATCH")
                    wait_idle(p, auth, sid, offline, min_messages=10)
                    ri_list = rpc_call(p, auth, proj, "listRevisions", {"artifactID": rest_in_id})
                    require(ri_list["snapshotsDisabled"] is True and ri_list["disabledReason"] == "out_of_band_http_mutation_with_omitted_files",
                            f"Out-of-band mutation not detected: {ri_list}")
                    require(ri_list["latestRevision"] == 2, f"Unexpected revision written after OOB gap: {ri_list}")

                    results["proofs"]["3_strict_refusal_and_continuity_guard"] = {
                        "passed": True,
                        "restOmittedRefused": ro_meta["gap"],
                        "restInlineRecoveredRevisions": 2,
                        "oobPatchDetectedGap": ri_list["disabledReason"],
                    }

                    # 5. SSE artifact.updated & Non-Git project_id / location.directory check
                    _, b_created = http_req(p, "POST", f"/api/experimental/artifacts?{urlencode({'location[directory]': str(proj_b)})}", body={
                        "sessionID": sid_b,
                        "title": "Project B Artifact",
                        "visibility": "local",
                        "files": {"index.html": "<div>B</div>"},
                    }, auth=auth)
                    b_id = b_created["data"]["id"]
                    _, b_detail = http_req(p, "GET", f"/api/experimental/artifacts/{b_id}", auth=auth)
                    require(b_detail["location"]["directory"] == str(proj_b), f"Detail location mismatch: {b_detail.get('location')}")

                    n_before=len(sse.matching("rpc.unbound.artifacts.revisionRecorded"))
                    http_req(p, "PATCH", f"/api/experimental/artifacts/{b_id}", body={"files":{"index.html":"<div>new B</div>"}},auth=auth)
                    _, observed=http_req(p,"GET",f"/api/experimental/artifacts/{b_id}/view/index.html",auth=auth,raw_bytes=True)
                    require(observed==b"<div>new B</div>","Native edit did not land")
                    http_req(p,"DELETE",f"/api/experimental/artifacts/{b_id}",auth=auth,expect=204)
                    time.sleep(.6)
                    results["extended"]["afterSecondLocationCreateEditDelete"]=len(sse.matching("artifact.updated"))
                    results["extended"]["httpEditAndDeletePluginEvents"]=len(sse.matching("rpc.unbound.artifacts.revisionRecorded"))-n_before
                    crud_artifact_events = len(sse.matching("artifact.updated"))
                    rpc_events = sse.matching("rpc.unbound.artifacts.revisionRecorded")
                    results["proofs"]["4_sse_and_nongit_location_checks"] = {
                        "passed": True,
                        "setupArtifactUpdatedEvents": setup_artifact_events,
                        "crudArtifactUpdatedEvents": crud_artifact_events,
                        "rpcRevisionEvents": len(rpc_events),
                        "projectAID": proj_a_id,
                        "projectBID": proj_b_id,
                        "distinctNonGitProjectIDs": proj_a_id != proj_b_id,
                        "detailLocationWithoutOverride": b_detail["location"]["directory"] == str(proj_b),
                    }
                    results["observedGaps"]["artifact_updated_sse_silent_on_crud"] = crud_artifact_events == 0
                    results["observedGaps"]["rest_bypasses_plugin_hooks"] = True
                    results["observedGaps"]["preexisting_omitted_files_unreadable_via_plugin_api"] = True
                    results["observedGaps"]["non_git_folders_have_distinct_project_ids"] = proj_a_id != proj_b_id
                finally:
                    sse.stop()

                # 6. Uninstall -> Reload -> Byte-for-byte reads WITHOUT plugin -> Repeat install preserving JSONC comments
                edit_plugins_preserving_comments(cfg_path, remove=PKG_TARGET)
                http_req(p, "POST", "/api/location/reload", auth=auth, expect=204)
                wait_for_plugin(p, auth, proj, offline, present=False)

                # Live artifact and ALL saved revision bytes remain intact without plugin
                require(http_req(p, "GET", f"/api/experimental/artifacts/{art_id}/view/index.html", auth=auth, raw_bytes=True)[1] == index_v2.encode(), "Live HTML lost after remove")
                require(http_req(p, "GET", f"/api/experimental/artifacts/{art_id}/view/assets/logo.png", auth=auth, raw_bytes=True)[1] == png_bytes, "Live PNG lost after remove")
                base_fs = f"Artifacts/Versions/{folder_name}"
                for rel, expected_bytes in (
                    (f"{base_fs}/Revision 1/index.html", index_v1.encode()),
                    (f"{base_fs}/Revision 1/styles/old.css", old_css.encode()),
                    (f"{base_fs}/Revision 1/data/large.json", large_json.encode()),
                    (f"{base_fs}/Revision 1/assets/logo.png", png_bytes),
                    (f"{base_fs}/Revision 2/index.html", index_v2.encode()),
                    (f"{base_fs}/Revision 2/styles/new.css", new_css.encode()),
                    (f"{base_fs}/Revision 2/data/large.json", large_json.encode()),
                    (f"{base_fs}/Revision 2/assets/logo.png", png_bytes),
                ):
                    got = fs_read_bytes(p, auth, proj, rel)
                    require(got == expected_bytes, f"Byte mismatch reading {rel} without plugin!")

                for name, expected in (("styles/new.css", new_css.encode()),("data/large.json", large_json.encode())):
                    require(http_req(p,"GET",f"/api/experimental/artifacts/{art_id}/view/{name}",auth=auth,raw_bytes=True)[1]==expected,"Uninstall changed bytes")
                results["extended"]["allFourLiveFilesAfterUninstall"]=True
                # Repeat install preserving both JSONC comments -> reload -> Revision 3 works!
                edit_plugins_preserving_comments(cfg_path, add=PKG_TARGET)
                http_req(p, "POST", "/api/location/reload", auth=auth, expect=204)
                wait_for_plugin(p, auth, proj, offline, present=True)
                assert_comments_preserved(cfg_path)

                model.queue("UPDATE_BUNDLE_V3", "opencode_artifact_update", {
                    "id": art_id,
                    "files": {"index.html": index_v3},
                })
                send_prompt(p, auth, sid, "UPDATE_BUNDLE_V3")
                wait_idle(p, auth, sid, offline, min_messages=12)
                rev3 = rpc_call(p, auth, proj, "getRevision", {"artifactID": art_id, "revision": 3})
                require(rev3["files"]["index.html"] == index_v3, "rev3 HTML mismatch after reinstall")
                require(rev3["files"]["data/large.json"] == large_json, "rev3 large.json mismatch after reinstall")
                require(base64.b64decode(rev3["binaryFiles"]["assets/logo.png"]["base64"]) == png_bytes, "rev3 PNG mismatch after reinstall")

                # Simulate an incomplete historical file, never touching the native current item.
                historical=proj/base_fs/"Revision 1/assets/logo.png"
                require(historical.resolve().is_relative_to(proj.resolve()) and historical.read_bytes()==png_bytes, "wrong fixture")
                parked=ws/"temporarily-missing.png"; historical.rename(parked)
                try:
                    partial=rpc_call(p, auth, proj,"getRevision",{"artifactID":art_id,"revision":1})
                    results["extended"]["partialRead"]={"found":partial.get("found"),"status":partial.get("meta",{}).get("captureStatus"),
                        "manifestCount":len(partial.get("fileManifest",{})),"available":len(partial.get("files",{}))+len(partial.get("binaryFiles",{})),
                        "missingReported":bool(partial.get("missingFiles")or partial.get("error")or partial.get("gap"))}
                    require(not partial["found"] and partial.get("error")=="revision_incomplete" and
                            not partial["files"] and not partial["binaryFiles"], "Incomplete revision claimed")
                finally: parked.rename(historical)
                old=historical.read_bytes()
                try:
                    historical.write_bytes(old[:-1]+bytes([old[-1]^1]))
                    changed=rpc_call(p, auth, proj, "getRevision", {"artifactID":art_id, "revision":1})
                    require(not changed["found"] and changed.get("error")=="revision_incomplete","Changed bytes claimed")
                finally: historical.write_bytes(old)
                clean=rpc_call(p,auth,proj,"getRevision",{"artifactID":art_id,"revision":1})
                require(clean["found"] and base64.b64decode(clean["binaryFiles"]["assets/logo.png"]["base64"])==old,"Restored bytes absent")
                results["extended"]["sameSizeChangeDetectedAndRestored"]=True
                previous=proj/base_fs/"Revision 3/assets/logo.png"
                require(previous.read_bytes()==png_bytes and previous.resolve().is_relative_to(proj.resolve()),"Bad hot revision")
                previous.rename(parked)
                try:
                    model.queue("UPDATE_BUNDLE_V4","opencode_artifact_update",{"id":art_id,"files":{"index.html":"<div>v4</div>"}})
                    send_prompt(p, auth, sid, "UPDATE_BUNDLE_V4")
                    wait_idle(p,auth,sid,offline,min_messages=14)
                    index=rpc_call(p,auth,proj,"listRevisions",{"artifactID":art_id})
                    require(index["snapshotsDisabled"] and index["latestRevision"] == 3 and
                            not index["latestRevisionVerified"] and index.get("disabledReason") == "previous_revision_incomplete",
                            "Partial history propagated")
                    require(http_req(p,"GET",f"/api/experimental/artifacts/{art_id}/view/index.html",auth=auth,raw_bytes=True)[1]==b"<div>v4</div>",
                            "Stock artifact update affected")
                    results["extended"]["incompleteBaseNotPropagated"]=True
                finally: parked.rename(previous)
                results["proofs"]["5_uninstall_byte_for_byte_and_reinstall_jsonc"] = {
                    "passed": True,
                    "verifiedFilesWithoutPlugin": 8,
                    "jsoncCommentsPreserved": True,
                    "reinstallRecordedRevision": 3,
                }

                # Verify an existing revision path is never adopted or replaced.
                model.queue("CREATE_COLLISION_CONTROL", "opencode_artifact_create", {
                    "title": "Archive Collision Control", "files": {"index.html": "<div>one</div>"}
                })
                send_prompt(p, auth, sid, "CREATE_COLLISION_CONTROL")
                history = wait_idle(p, auth, sid, offline, min_messages=16)
                created = [part for message in history for part in message.get("content", [])
                           if part.get("type") == "tool" and part.get("name") == "opencode_artifact_create"][-1]
                collision_id = created["state"]["metadata"]["unboundArtifact"]["id"]
                collision_index = rpc_call(p, auth, proj, "listRevisions", {"artifactID": collision_id})
                collision_folder = proj / "Artifacts/Versions" / collision_index["folderName"] / "Revision 2"
                collision_folder.mkdir()
                model.queue("UPDATE_COLLISION_CONTROL", "opencode_artifact_update", {
                    "id": collision_id, "files": {"index.html": "<div>two</div>"}
                })
                send_prompt(p, auth, sid, "UPDATE_COLLISION_CONTROL")
                history = wait_idle(p, auth, sid, offline, min_messages=18)
                updated = [part for message in history for part in message.get("content", [])
                           if part.get("type") == "tool" and part.get("name") == "opencode_artifact_update"][-1]
                refusal = updated["state"]["metadata"]["unboundArtifact"]
                require(updated["state"]["status"] == "completed" and refusal["snapshotSaved"] is False
                        and refusal["gap"] == "archive_revision_collision",
                        "Archive collision was accepted or the native update was lost")
                require(collision_folder.is_dir() and not list(collision_folder.iterdir()),
                        "An existing empty revision directory was replaced")
                require(http_req(p, "GET", f"/api/experimental/artifacts/{collision_id}/view/index.html",
                                 auth=auth, raw_bytes=True)[1] == b"<div>two</div>", "Native update did not survive archive refusal")
                results["extended"]["existingRevisionDirectoryPreserved"] = True

                # A relative source can follow a session cwd the plugin cannot inspect.
                model.queue("CREATE_RELATIVE_BUNDLE", "opencode_artifact_create", {
                    "title": "Relative Bundle", "directory": "build-out"
                })
                send_prompt(p, auth, sid, "CREATE_RELATIVE_BUNDLE")
                history = wait_idle(p, auth, sid, offline, min_messages=20)
                relative = [part for message in history for part in message.get("content", [])
                            if part.get("type") == "tool" and part.get("name") == "opencode_artifact_create"][-1]
                relative_receipt = relative["state"]["metadata"]["unboundArtifact"]
                require(relative["state"]["status"] == "completed" and relative_receipt["snapshotSaved"] is False
                        and relative_receipt["gap"] == "relative_folder_unverified",
                        "Relative folder with omitted bytes was treated as verified")
                require(http_req(p, "GET", f"/api/experimental/artifacts/{relative_receipt['id']}/view/assets/logo.png",
                                 auth=auth, raw_bytes=True)[1] == png_bytes, "Native relative-folder artifact was lost")
                results["extended"]["relativeFolderNativeOnly"] = True

            # --- Scenario B: Code Mode (execute enabled) ---
            ws_b = root / "codemode"
            proj_cm = ws_b / "project"
            for sub in ("home/.config/opencode", "home/.xdg-data", "home/.xdg-cache", "home/.xdg-state", "tmp", "project"):
                (ws_b / sub).mkdir(parents=True)
            stage_verified_tarball(tarball, tarball_integrity, ws_b)
            write_commented_config(ws_b / "home/.config/opencode/opencode.jsonc", base_config(offline, model, plugins=[PKG_TARGET], codemode=True))

            with start_opencode(binary, offline, ws_b, proj_cm, model.server_port) as (p, auth):
                wait_for_plugin(p, auth, proj_cm, offline, present=True)
                sse = SSECollector(p, auth)
                sse.start()
                try:
                    sid_cm, _ = create_session(p, auth, proj_cm, "Code Mode Proof")
                    js = (
                        "const created = await tools.opencode.artifact_create({"
                        "  title: 'CodeMode App',"
                        "  files: { 'index.html': '<h1>cm1</h1>', 'app.js': 'export const v = 1;' }"
                        "});"
                        "const updated = await tools.opencode.artifact_update({"
                        "  id: created.id,"
                        "  files: { 'index.html': '<h1>cm2</h1>', 'app.js': 'export const v = 2;' }"
                        "});"
                        "return { id: updated.id };"
                    )
                    model.queue("RUN_CODEMODE_ARTIFACTS", "execute", {"code": js})
                    send_prompt(p, auth, sid_cm, "RUN_CODEMODE_ARTIFACTS")
                    hist_cm = wait_idle(p, auth, sid_cm, offline, min_messages=2)
                    exec_part = next(
                        part for m in hist_cm if m.get("type") == "assistant"
                        for part in m.get("content", [])
                        if part.get("type") == "tool" and part.get("name") == "execute"
                    )
                    has_inner_meta = "unboundArtifact" in json.dumps(exec_part)
                    inner=exec_part["state"].get("metadata",{}).get("toolCalls",[])
                    results["extended"]["confirmedCodeModePaths"] = [i.get("metadata",{}).get("unboundArtifact",{}).get("revision") for i in inner if isinstance(i,dict)]
                    time.sleep(0.25)
                    require(results["extended"]["confirmedCodeModePaths"]==[1,2],"Unexpected Code Mode metadata location")
                    cm_events = sse.matching("rpc.unbound.artifacts.revisionRecorded")
                    require(len(cm_events) == 2, f"Expected 2 codemode RPC events, got {cm_events}")
                    cm_id = cm_events[0]["data"]["artifactID"]
                    cm_list = rpc_call(p, auth, proj_cm, "listRevisions", {"artifactID": cm_id})
                    require(cm_list["latestRevision"] == 2 and all(r["codemode"] for r in cm_list["revisions"]), f"Bad codemode list: {cm_list}")
                    # This page didn't opt out of the look, so its versions hold the added files too.
                    dressed = rpc_call(p, auth, proj_cm, "getRevision", {"artifactID": cm_id, "revision": 2})
                    require({"unbound.css", "app.js"} <= set(dressed["files"]) and "cm2" in dressed["files"]["index.html"]
                            and "unbound.css" in dressed["files"]["index.html"], f"The look is missing: {sorted(dressed['files'])}")
                    results["proofs"]["6_codemode_hooks_and_metadata_gap"] = {
                        "passed": True,
                        "artifactID": cm_id,
                        "outerExecuteCarriesInnerMetadata": has_inner_meta,
                        "rpcEventCount": len(cm_events),
                    }
                    results["observedGaps"]["codemode_swallows_inner_tool_metadata"] = not has_inner_meta
                finally:
                    sse.stop()
        finally:
            model.shutdown()
            mt.join(timeout=5)

    if tarball_out is not None:
        with tarball_out.open("xb") as handle:
            handle.write(tarball_bytes)
    return results


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--opencode", type=Path, required=True)
    parser.add_argument("--scratch-dir", type=Path, required=True)
    parser.add_argument("--tarball-out", type=Path, help="Save the exact tested tarball to a new file after all checks pass.")
    args = parser.parse_args()
    os.umask(0o077)
    res = run_all_proofs(args.opencode.resolve(strict=True), args.scratch_dir.resolve(strict=True), args.tarball_out)
    print(json.dumps(res, indent=2))


if __name__ == "__main__":
    main()
