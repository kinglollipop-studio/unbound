#!/usr/bin/env python3
"""Verify the Unbound help tarball on an isolated stock OpenCode 2.7.0 server."""
import argparse
import base64
import hashlib
import json
import os
import runpy
import secrets
import signal
import subprocess
import tarfile
import tempfile
import threading
from contextlib import contextmanager
from pathlib import Path
from urllib.parse import urlencode

SOURCE_DIR = Path(__file__).resolve().parent
REPO = SOURCE_DIR.parents[1]
PACK = runpy.run_path(str(SOURCE_DIR / "pack.py"))
GENERATE = runpy.run_path(str(SOURCE_DIR / "generate.py"))
OFFLINE = runpy.run_path(str(REPO / "scripts/test_opencode_offline.py"))
FIXTURE = runpy.run_path(str(REPO / "packages/opencode-artifacts-plugin/test_stock_opencode_2_6_7.py"))
HOST = "127.0.0.1"
PLUGIN_ID = "unbound.help"
SKILL_ID = "unbound-help"
RELEASES = {
    "bf3ddd8cf109662af4653847461b6e557dc3cf5b1595af72bfea8dbc837f9f6a": "2.7.0",
}
SANDBOX = "/usr/bin/sandbox-exec"
TEST_DESCRIPTION = GENERATE["SKILL_DESCRIPTION"]


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def release_version(binary):
    with binary.open("rb") as handle:
        digest = hashlib.file_digest(handle, "sha256").hexdigest()
    require(digest in RELEASES, f"Not a tested stock OpenCode release: {digest}")
    return RELEASES[digest]


@contextmanager
def start_opencode(binary, workspace, project_dir, version, model_port):
    """Run stock OpenCode with an isolated home and no owner credentials in the environment."""
    listener = OFFLINE["port"]()
    password = secrets.token_urlsafe(32)
    auth = "Basic " + base64.b64encode(f"opencode:{password}".encode()).decode()
    home = workspace / "home"
    tmp = workspace / "tmp"
    env = {
        "HOME": str(home), "USER": "fixture", "LOGNAME": "fixture", "LANG": "en_US.UTF-8",
        "PATH": "/usr/bin:/bin", "TMPDIR": str(tmp), "SHELL": "/bin/sh", "ENV": "/dev/null",
        "XDG_CONFIG_HOME": str(home / ".config"), "XDG_DATA_HOME": str(home / ".xdg-data"),
        "XDG_CACHE_HOME": str(home / ".xdg-cache"), "XDG_STATE_HOME": str(home / ".xdg-state"),
        "OPENCODE_PASSWORD": password, "OPENCODE_DISABLE_AUTOUPDATE": "1",
        "OPENCODE_DISABLE_MODELS_FETCH": "1", "OPENCODE_DISABLE_DEFAULT_PLUGINS": "1",
        "OPENCODE_DISABLE_CLAUDE_CODE": "1",
    }
    args = ["serve", "--stdio", "--hostname", HOST, "--port", str(listener)]
    cmd = [str(binary), *args]
    if os.path.exists(SANDBOX):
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
            policy += f'(allow file-read-metadata (literal "{parent}"))\n'
        cmd = [
            SANDBOX, "-D", f"WORKSPACE={workspace}", "-D", f"STOCK={binary}",
            "-D", f"OWNER_HOME={Path.home().resolve()}", "-D", f"CHECKOUT={REPO}",
            "-D", f"model_port={model_port}",
            "-p", policy, str(binary), *args,
        ]
    startup_file = workspace / "startup.json"
    stderr_file = workspace / "server.log"
    with startup_file.open("wb") as stdout, stderr_file.open("wb") as stderr:
        proc = subprocess.Popen(cmd, cwd=project_dir, env=env, stdin=subprocess.PIPE,
                                stdout=stdout, stderr=stderr, start_new_session=True)
        try:
            def started():
                require(proc.poll() is None, f"OpenCode exited early: {stderr_file.read_text(errors='replace')[-2000:]}")
                try:
                    info = json.loads(startup_file.read_text())
                    return info.get("url", "").rstrip("/") == f"http://{HOST}:{listener}"
                except json.JSONDecodeError:
                    return False
            OFFLINE["wait_for"](started, "OpenCode startup", seconds=25)
            _, info = FIXTURE["http_req"](listener, "GET", "/api/info", auth=auth)
            require(info.get("version") == version, f"Unexpected version: {info}")
            yield listener, auth
        finally:
            try:
                proc.stdin.close()
            except Exception:
                pass
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                for sig in (signal.SIGTERM, signal.SIGKILL):
                    if proc.poll() is not None:
                        break
                    try:
                        os.killpg(proc.pid, sig)
                    except (ProcessLookupError, PermissionError):
                        pass
                    try:
                        proc.wait(timeout=5)
                        break
                    except subprocess.TimeoutExpired:
                        continue
                else:
                    raise RuntimeError("Stock OpenCode fixture did not stop")


def inspect_tarball(root, tarball):
    expected = root / "rebuild.tgz"
    integrity = PACK["build_and_verify_tarball"](SOURCE_DIR, expected, check_generated=True)
    require(expected.read_bytes() == tarball.read_bytes(), "The tested archive differs from a clean rebuild")
    with tarfile.open(tarball, "r:gz") as archive:
        require(archive.getnames() == ["package/" + name for name in PACK["PACKAGE_FILES"]], "Archive member order differs")
        for entry in archive.getmembers():
            require(entry.isfile() and entry.mode == 0o644 and entry.mtime == entry.uid == entry.gid == 0, "Archive metadata differs")
            require(archive.extractfile(entry).read() == (SOURCE_DIR / entry.name.removeprefix("package/")).read_bytes(), "Archive content differs")
    return "sha512-" + integrity


def skill_listing_lines(context):
    """Return the text around the unbound-help discovery entry in the last model request."""
    messages = json.loads(context)
    hits = []
    for message in messages:
        content = message.get("content")
        if not isinstance(content, str):
            continue
        if SKILL_ID in content and TEST_DESCRIPTION in content:
            index = content.index(SKILL_ID)
            start = content.rfind("\n", 0, index) + 1
            end = content.find(TEST_DESCRIPTION, index)
            end = content.find("\n", end + len(TEST_DESCRIPTION))
            if end == -1:
                end = len(content)
            hits.append(content[start:end])
    return hits


def probe(root, binary, tarball, model):
    project = root / "project"
    collision = root / "collision"
    config = root / "home/.config/opencode/opencode.jsonc"
    cache = root / "home/.xdg-cache/opencode/npm"
    for name in ("home/.xdg-data", "home/.xdg-cache", "home/.xdg-state", "tmp", "project", "collision"):
        (root / name).mkdir(parents=True)
    (project / "opencode.json").write_text('{"experimental":{"artifacts":false}}\n')
    (collision / "opencode.json").write_text('{"experimental":{"artifacts":true}}\n')
    FIXTURE["write_commented_config"](config, FIXTURE["base_config"](OFFLINE, model, plugins=[], codemode=False))
    initial = config.read_bytes()

    with start_opencode(binary, root, project, release_version(binary), model.server_port) as (port, auth):
        def req(method, route, **kwargs):
            return FIXTURE["http_req"](port, method, route, auth=auth, **kwargs)[1]

        def get(route, directory=project, **kwargs):
            location = urlencode({"location[directory]": str(directory)})
            result = req("GET", f"{route}?{location}", **kwargs)
            if not kwargs.get("raw_bytes"):
                require(result.get("location", {}).get("directory") == str(directory), f"Wrong scope for {route}")
            return result

        # An unrecognized plain `directory` key can return the default
        # project's data with HTTP 200. Check both the echoed scope and a
        # project-only feature (artifacts are enabled only in the neighbor).
        old_query = urlencode({"directory": str(collision)})
        wrong = req("GET", f"/api/mcp?{old_query}")
        require(wrong["location"]["directory"] == str(project), "Legacy query no longer demonstrates the default scope")
        for route in ("/api/mcp", "/api/mcp/resource", "/api/integration", "/api/plugin", "/api/skill",
                      "/api/experimental/artifacts"):
            get(route, collision)
        req("GET", "/api/experimental/artifacts", expect=403)

        def installed():
            rows = [
                row for row in get("/api/plugin")["data"]
                if row["id"] == PLUGIN_ID or row.get("source", {}).get("target") == spec
            ]
            require(not any(row["state"]["status"] == "failed" for row in rows), rows)
            return next((row for row in rows if row["state"]["status"] == "active"), None)

        def skills(directory=project):
            return {row["id"]: row for row in get("/api/skill", directory)["data"] if row["id"] == SKILL_ID}

        def prompt(marker, *, call=None):
            sid, _ = FIXTURE["create_session"](port, auth, project, marker)
            if call is not None:
                name, args = call
                model.queue(marker, name, args)
            FIXTURE["send_prompt"](port, auth, sid, marker)
            return FIXTURE["wait_idle"](port, auth, sid, OFFLINE, min_messages=2)

        before = "HELP_BEFORE_PROMPT"
        prompt(before)
        before_context = model.context(before)
        require(not skill_listing_lines(before_context) and SKILL_ID not in skills(), "Help leaked before install")

        target = config.parent / "private-packages" / PACK["ARCHIVE_NAME"]
        spec = "file:" + str(target)
        target.parent.mkdir()
        target.write_bytes(tarball.read_bytes())
        FIXTURE["edit_plugins_preserving_comments"](config, add=spec)
        req("POST", "/api/location/reload", expect=204)
        active = OFFLINE["wait_for"](installed, "help plugin active", seconds=15)
        require(active["id"] == PLUGIN_ID, active)
        require(active["source"]["target"] == spec and active["source"]["type"] == "package", active)
        require(active["source"]["version"] == PACK["PKG_VERSION"], active)
        rows = OFFLINE["wait_for"](
            lambda: rows if len(rows := skills()) == 1 else None, "unbound-help skill", seconds=10
        )
        row = rows[SKILL_ID]
        require(row.get("name") == SKILL_ID and row.get("autoinvoke") is not False, row)
        require(row.get("description") == TEST_DESCRIPTION, row)

        after = "HELP_AFTER__PROMPT"
        prompt(after)
        after_context = model.context(after)
        require("# Unbound help" not in after_context, "Skill body was sent before invocation")
        listings = skill_listing_lines(after_context)
        require(len(listings) == 1, f"Expected one skill listing, got {len(listings)}")
        overhead = {
            "skillListingCharacters": len(listings[0]),
            "contextCharactersAdded": len(after_context) - len(before_context),
            "descriptionCharacters": len(TEST_DESCRIPTION),
        }
        # The bundled description is already 2,022 characters; stock OpenCode
        # adds the skill tags and indentation around it.
        require(overhead["skillListingCharacters"] < 2200, f"Skill listing is too large for ordinary chats: {overhead}")

        marker = "NATIVE_INVOKE_HELP"
        history = prompt(marker, call=("skill", {"id": SKILL_ID}))
        part = next(part for row in history for part in row.get("content", [])
                    if part.get("type") == "tool" and part.get("name") == "skill")
        require(part["state"]["status"] == "completed", part)
        require(model.tool_result(marker, "# Unbound help"), "Invocation did not return the skill body")
        base = Path(row["path"]).parent
        require(base.is_relative_to(cache), f"Skill loaded outside the cold package cache: {base}")
        require(model.tool_result(marker, str(base)), "Missing native skill base directory")
        require((base / "references/start-mac.md").read_bytes() == (SOURCE_DIR / "skills/unbound-help/references/start-mac.md").read_bytes(), "Unexpected staged reference content")
        content = get(f"/api/experimental/skill/{SKILL_ID}/file/SKILL.md", raw_bytes=True).decode()
        original = (SOURCE_DIR / "skills/unbound-help/SKILL.md").read_text(encoding="utf-8")
        require(content.endswith(original.split("\n---\n", 1)[1].lstrip()), "Skill file served differently")
        for relative in ("references/start-mac.md", "references/notifications.md", "references/recap.md", "manifest.json"):
            staged = base / relative
            data = (SOURCE_DIR / "skills/unbound-help" / relative).read_bytes()
            require(staged.read_bytes() == data, f"Changed staged resource: {relative}")
            require(model.tool_result(marker, str(base)), "Skill output must tell the agent the base directory for references")
            read_marker = "NATIVE_READ_" + relative.replace("/", "_").replace(".", "_")
            prompt(read_marker, call=("read", {"path": str(staged)}))
            require(model.tool_result(read_marker, data.decode("utf-8").splitlines()[0]), f"Native read failed: {relative}")

        FIXTURE["edit_plugins_preserving_comments"](config, remove=spec)
        req("POST", "/api/location/reload", expect=204)
        require(OFFLINE["wait_for"](lambda: not installed() and not skills(), "help removed", seconds=12), "Help did not unload")
        require(config.read_bytes() == initial, "Removal changed untouched JSONC bytes")
        require(target.read_bytes() == tarball.read_bytes(), "Removal changed the original package archive")
        gone = "HELP_GONE_PROMPT"
        prompt(gone)
        require(not skill_listing_lines(model.context(gone)), "Skill listing stayed after removal")
        return overhead


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--opencode", required=True, type=Path)
    parser.add_argument("--scratch-dir", required=True, type=Path)
    parser.add_argument("--tarball", required=True, type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    binary = args.opencode.resolve(strict=True)
    version = release_version(binary)
    scratch = args.scratch_dir.resolve(strict=True)
    tarball = args.tarball.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="helpproof.", dir=scratch) as name, OFFLINE["Models"]() as model:
        root = Path(name)
        integrity = inspect_tarball(root, tarball)
        worker = threading.Thread(target=model.serve_forever, daemon=True)
        worker.start()
        try:
            overhead = probe(root, binary, tarball, model)
        finally:
            model.shutdown()
            worker.join()
    print(json.dumps({
        "version": version, "plugin": PLUGIN_ID, "skill": SKILL_ID,
        "tarballIntegrity": integrity, "ordinaryChatOverhead": overhead,
        "verified": [
            "deterministic archive", "native project scope", "cold install", "lazy discovery", "native skill invocation",
            "reference and manifest reads from skill base directory", "removal", "JSONC and archive preservation",
        ],
    }, indent=2))


if __name__ == "__main__":
    main()
