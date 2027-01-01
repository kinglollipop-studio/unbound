#!/usr/bin/env python3
"""Verify the NanoLize tarball with an offline stock OpenCode 2.6.6 session."""
import argparse
import json
import os
import platform
import os
import runpy
import sys
import tarfile
import tempfile
import threading
from pathlib import Path
from urllib.parse import urlencode

SOURCE_DIR = Path(__file__).resolve().parent
REPO = SOURCE_DIR.parents[1]
PACK = runpy.run_path(str(SOURCE_DIR / "pack.py"))
OFFLINE = runpy.run_path(str(REPO / "scripts/test_opencode_offline.py"))
FIXTURE = runpy.run_path(str(REPO / "packages/opencode-artifacts-plugin/test_stock_opencode_2_6_7.py"))
SKILLS = {"nano-code2video": "# Nano Code2Video", "nano-coding": "# Nano Coding"}
PLUGIN_ID = "unbound.nanolize"


def inspect_tarball(root, tarball):
    expected = root / "rebuild.tgz"
    integrity = PACK["build_and_verify_tarball"](SOURCE_DIR, expected)
    assert expected.read_bytes() == tarball.read_bytes(), "The tested archive differs from a clean rebuild"
    with tarfile.open(tarball, "r:gz") as archive:
        assert archive.getnames() == ["package/" + name for name in PACK["PACKAGE_FILES"]]
        for entry in archive.getmembers():
            assert entry.isfile() and entry.mode == 0o644 and entry.mtime == entry.uid == entry.gid == 0
            assert archive.extractfile(entry).read() == (SOURCE_DIR / entry.name.removeprefix("package/")).read_bytes()
    return "sha512-" + integrity


def probe(root, binary, tarball, model):
    project = root / "project"
    collision = root / "collision"
    config = root / "home/.config/opencode/opencode.jsonc"
    cache = root / "home/.xdg-cache/opencode/npm"
    for name in ("home/.xdg-data", "home/.xdg-cache", "home/.xdg-state", "tmp", "project", "collision"):
        (root / name).mkdir(parents=True)
    local = collision / ".opencode/skills/nano-coding/SKILL.md"
    local.parent.mkdir(parents=True)
    local.write_text("---\nname: nano-coding\ndescription: Existing project skill.\n---\n# Project guidance\n")
    FIXTURE["write_commented_config"](config, FIXTURE["base_config"](OFFLINE, model, plugins=[], codemode=False))
    initial = config.read_bytes()

    with FIXTURE["start_opencode"](binary, OFFLINE, root, project, model.server_port) as (port, auth):
        def req(method, route, **kwargs):
            return FIXTURE["http_req"](port, method, route, auth=auth, **kwargs)[1]

        def get(route, directory=project, **kwargs):
            location = urlencode({"location[directory]": str(directory)})
            return req("GET", f"{route}?{location}", **kwargs)

        def installed():
            rows = [
                row for row in get("/api/plugin")["data"]
                if row["id"] == PLUGIN_ID or row.get("source", {}).get("target") == spec
            ]
            assert not any(row["state"]["status"] == "failed" for row in rows), rows
            return next((row for row in rows if row["state"]["status"] == "active"), None)

        def skills(directory=project):
            return {row["id"]: row for row in get("/api/skill", directory)["data"] if row["id"] in SKILLS}

        def prompt(marker, *, call=None):
            sid, _ = FIXTURE["create_session"](port, auth, project, marker)
            if call is not None:
                name, args = call
                model.queue(marker, name, args)
            FIXTURE["send_prompt"](port, auth, sid, marker)
            return FIXTURE["wait_idle"](port, auth, sid, OFFLINE, min_messages=2)

        target = config.parent / "private-packages" / PACK["ARCHIVE_NAME"]
        spec = "file:" + str(target)
        assert installed() is None and not skills() and not cache.exists()
        target.parent.mkdir()
        target.write_bytes(tarball.read_bytes())
        FIXTURE["edit_plugins_preserving_comments"](config, add=spec)
        req("POST", "/api/location/reload", expect=204)
        active = OFFLINE["wait_for"](installed, "NanoLize active", seconds=15)
        assert active["id"] == PLUGIN_ID
        assert active["source"]["target"] == spec and active["source"]["type"] == "package"
        assert active["source"]["version"] == PACK["PKG_VERSION"]
        rows = OFFLINE["wait_for"](
            lambda: rows if (rows := skills()).keys() == SKILLS.keys() else None, "both NanoLize skills", seconds=10
        )
        assert all(row["id"] == row["name"] and row.get("autoinvoke") is not False for row in rows.values())
        assert all(0 < len(row["description"]) <= 130 for row in rows.values())
        assert "always-on" not in rows["nano-coding"]["description"].lower()
        # A second location is initialized lazily. Wait for the project source
        # to be discoverable as well as the plugin, and check the effective skill.
        def project_wins():
            row = skills(collision).get("nano-coding")
            return row if row and row.get("description") == "Existing project skill." else None
        project_skill = OFFLINE["wait_for"](project_wins, "local Nano Coding skill takes precedence", seconds=5)
        assert Path(project_skill["path"]) == local
        for _ in range(3):
            assert project_wins() == project_skill, "The effective project source changed after discovery"

        boot = "NANOLIZE_UNRELATED_PROMPT"
        prompt(boot)
        context = model.context(boot)
        for name, heading in SKILLS.items():
            assert name in context and rows[name]["description"] in context, "Missing native discovery entry"
            assert heading not in context and "<skill_content name=" not in context, "Skill body was sent before invocation"

        for name, heading in SKILLS.items():
            marker = "NATIVE_INVOKE_" + name
            history = prompt(marker, call=("skill", {"id": name}))
            part = next(part for row in history for part in row.get("content", [])
                        if part.get("type") == "tool" and part.get("name") == "skill")
            assert part["state"]["status"] == "completed", part
            assert model.tool_result(marker, heading)
            base = Path(rows[name]["path"]).parent
            assert base.is_relative_to(cache), f"Skill loaded outside the cold package cache: {base}"
            assert model.tool_result(marker, str(base)), "Missing native skill base directory"
            original = (SOURCE_DIR / "skills" / name / "SKILL.md").read_text()
            content = get(f"/api/experimental/skill/{name}/file/SKILL.md", raw_bytes=True).decode()
            assert content.endswith(original.split("\n---\n", 1)[1].lstrip())
            if name == "nano-code2video":
                for file in PACK["VENDORED_FILES"]:
                    prefix = "skills/nano-code2video/"
                    if not file.startswith(prefix) or file.endswith("/SKILL.md"):
                        continue
                    path = base / file.removeprefix(prefix)
                    data = (SOURCE_DIR / file).read_bytes()
                    assert path.read_bytes() == data, f"Changed staged resource: {file}"
                    assert model.tool_result(marker, str(path)), f"Missing native resource listing: {file}"
                    read_marker = "NATIVE_READ_" + path.name
                    prompt(read_marker, call=("read", {"path": str(path)}))
                    assert model.tool_result(read_marker, data.decode().splitlines()[0]), f"Native read failed: {file}"

        FIXTURE["edit_plugins_preserving_comments"](config, remove=spec)
        req("POST", "/api/location/reload", expect=204)
        assert OFFLINE["wait_for"](lambda: not installed() and not skills(), "NanoLize removed", seconds=12)
        assert config.read_bytes() == initial, "Removal changed untouched JSONC bytes"
        assert target.read_bytes() == tarball.read_bytes(), "Removal changed the original package archive"
        after = "NANOLIZE_UNINSTALLED_PROMPT"
        prompt(after)
        assert all(name not in model.context(after) for name in SKILLS)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--opencode", required=True, type=Path)
    parser.add_argument("--scratch-dir", required=True, type=Path)
    parser.add_argument("--tarball", required=True, type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    if sys.platform != "darwin" or platform.machine() != "arm64" or not Path(FIXTURE["SANDBOX"]).is_file():
        parser.error("The stock smoke runner requires Apple silicon macOS with sandbox-exec.")
    binary = args.opencode.resolve(strict=True)
    if not binary.is_file() or not os.access(binary, os.X_OK) or FIXTURE["release_version"](binary) != "2.6.6":
        parser.error("Expected the executable stock macOS arm64 OpenCode 2.6.6 release.")
    FIXTURE["checked_binary"](binary)
    scratch = args.scratch_dir.resolve(strict=True)
    tarball = args.tarball.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="nanolizeproof.", dir=scratch) as name, OFFLINE["Models"]() as model:
        root = Path(name)
        integrity = inspect_tarball(root, tarball)
        worker = threading.Thread(target=model.serve_forever, daemon=True)
        worker.start()
        try:
            probe(root, binary, tarball, model)
        finally:
            model.shutdown()
            worker.join()
    print(json.dumps({"version": "2.6.6", "plugin": PLUGIN_ID, "skills": sorted(SKILLS),
                      "tarballIntegrity": integrity, "verified": [
                          "deterministic archive", "cold install", "lazy discovery", "project skill precedence",
                          "native skill and resource reads", "removal", "JSONC and archive preservation",
                      ]}, indent=2))


if __name__ == "__main__":
    main()
