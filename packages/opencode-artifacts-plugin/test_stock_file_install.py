#!/usr/bin/env python3
"""Verify stock OpenCode 2.6.6 or 2.6.7 installs a sealed artifact tarball from a private file source."""
import argparse
import base64
import hashlib
import http.client
import json
import os
import runpy
import tempfile
import time
from pathlib import Path
from urllib.parse import quote, urlencode

PLUGIN_DIR = Path(__file__).resolve().parent
FIXTURE = runpy.run_path(str(PLUGIN_DIR / "test_stock_opencode_2_6_7.py"))
REPO_ROOT = PLUGIN_DIR.parents[1]
OFFLINE = runpy.run_path(str(REPO_ROOT / "scripts/test_opencode_offline.py"))
PKG_VERSION = FIXTURE["PKG_VERSION"]


def send_raw(port, auth, method, route, data=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    try:
        headers = {"Authorization": auth}
        if data is not None:
            headers["Content-Type"] = "application/octet-stream"
        conn.request(method, route, data, headers)
        response = conn.getresponse()
        return response.status, response.read()
    finally:
        conn.close()

def upload(send, location, path, data):
    query = urlencode({"location[directory]":str(location), "path":str(path)})
    status, body = send("POST", "/api/experimental/fs/write?" + query, data)
    assert status == 200, status
    got = json.loads(body)
    assert got["location"]["directory"] == str(location) and got["data"]["path"] == str(path)

def probe(root, label, spec, *, binary, tarball, digest, expect):
    workspace = root / label
    project = workspace / "project"
    config_root = workspace / "home/.config/opencode"
    config_path = config_root / "opencode.jsonc"
    relative = Path("private-packages") / f"{PKG_VERSION}-{digest}" / f"unbound-opencode-artifacts-{PKG_VERSION}.tgz"
    target = config_root / relative
    cache_root = workspace / "home/.xdg-cache/opencode/npm"
    for name in ("home/.config/opencode","home/.xdg-data","home/.xdg-cache","home/.xdg-state","tmp","project"):
        (workspace / name).mkdir(parents=True)
    initial = {"experimental":{"artifacts":True}, "plugins":[]}
    config_path.write_text("// Fixture comment\n" + json.dumps(initial) + "\n")
    assert not cache_root.exists()
    with FIXTURE["start_opencode"](binary, OFFLINE, workspace, project, OFFLINE["port"]()) as (port, auth):
        def send(method, route, data=None):
            return send_raw(port, auth, method, route, data)
        def get(route):
            status, data = send("GET", route)
            assert status == 200, status
            return json.loads(data)
        loc = urlencode({"location[directory]":str(project)})
        tar_read = "/api/fs/read/" + quote(relative.as_posix()) + "?" + urlencode({"location[directory]":str(config_root)})
        assert send("GET", tar_read)[0] == 404
        upload(send, config_root, target, tarball)
        assert send("GET", tar_read) == (200, tarball)
        target_spec = spec(target, relative)
        target_text = target_spec if isinstance(target_spec, str) else target_spec["package"]
        def configure(plugins):
            content = "// Fixture comment\n" + json.dumps({**initial,"plugins":plugins}) + "\n"
            upload(send, config_root, config_path, content.encode())
            assert send("POST", "/api/location/reload")[0] == 204
        def matching():
            matches = []
            for row in get("/api/plugin?" + loc)["data"]:
                source = row.get("source", {})
                if row.get("id") == "unbound.artifacts" or source.get("target") == target_text or source.get("path") == str(target):
                    matches.append({key:row[key] for key in ("id","source","state") if key in row})
            return matches
        def skill_present():
            return any(row.get("id") == "unbound.make" for row in get("/api/skill?" + loc)["data"])
        assert not matching() and not skill_present()
        configure([target_spec])
        deadline = time.monotonic() + (15 if expect is True else 6)
        rows = []
        while time.monotonic() < deadline:
            rows = matching()
            if any(row["state"]["status"] in ("active","failed") for row in rows):
                break
            time.sleep(.2)
        active = any(row.get("id") == "unbound.artifacts" and row["state"]["status"] == "active" for row in rows)
        skill = skill_present()
        if active and not skill:
            skill = bool(OFFLINE["wait_for"](skill_present, "plugin skill", seconds=10))
        expected_spec = target_text.replace(str(config_root), "<global-config>")
        report = {"input": expected_spec if isinstance(target_spec, str) else {"package":expected_spec},
                  "pluginRows": rows, "skillVisible": skill, "preloadedNpmCache": False}
        if active:
            rpc = FIXTURE["rpc_call"](port, auth, project, "capabilities", {})
            assert rpc["pluginID"] == "unbound.artifacts" and rpc["opencodeVersion"] == FIXTURE["release_version"](binary)
            active_row = next(row for row in rows if row["state"]["status"] == "active" and row.get("id") == "unbound.artifacts")
            assert active_row["source"]["type"] == "package" and active_row["source"]["target"] == target_text
            assert active_row["source"]["version"] == PKG_VERSION and skill
            report["capabilitiesRestored"] = True
        if expect is not None:
            assert active == expect, report
        configure([])
        assert OFFLINE["wait_for"](lambda: not matching() and not skill_present(), "plugin unload and skill removal", seconds=12)
        assert send("GET", tar_read) == (200, tarball)
        report["uninstalledWithTarballIntact"] = True
        if active:
            configure([target_spec])
            reloaded = OFFLINE["wait_for"](lambda: any(row["state"]["status"] == "active" and row.get("id") == "unbound.artifacts" for row in matching()) and skill_present(),
                                            "package and skill reinstall", seconds=12)
            assert reloaded
            report["reinstalled"] = True
        report["loggedDirectoryOnly"] = "configured plugin path must be a directory" in (workspace / "server.log").read_text()
        config_text = config_path.read_text()
        assert config_text.startswith("// Fixture comment\n")
        return report

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--opencode", type=Path, required=True)
    parser.add_argument("--scratch-dir", type=Path, required=True)
    parser.add_argument("--tarball", type=Path, required=True)
    parser.add_argument("--integrity", required=True, help="Expected sha512-<base64> integrity")
    args = parser.parse_args()
    os.umask(0o077)
    binary = FIXTURE["checked_binary"](args.opencode)
    scratch = args.scratch_dir.resolve(strict=True)
    tarball = args.tarball.read_bytes()
    digest = hashlib.sha512(tarball)
    integrity = "sha512-" + base64.b64encode(digest.digest()).decode()
    assert integrity == args.integrity, "Tarball integrity does not match the isolated lifecycle proof"
    variants = [
        ("single-slash-file-string", lambda target, relative: "file:" + str(target), True),
        ("single-slash-file-object", lambda target, relative: {"package": "file:" + str(target)}, True),
        ("file-url", lambda target, relative: target.as_uri(), False),
        ("absolute", lambda target, relative: str(target), False),
        ("relative-with-dot", lambda target, relative: "./" + relative.as_posix(), False),
        ("package-prefixed", lambda target, relative: "package:file:" + str(target), False),
        ("literal spaces", lambda target, relative: "file:" + str(target), True),
        ("escaped spaces", lambda target, relative: "file:" + quote(str(target), safe="/"), False),
    ]
    with tempfile.TemporaryDirectory(dir=scratch, prefix="artifactfile.") as directory:
        reports = {
            label: probe(Path(directory), label, spec, binary=binary, tarball=tarball, digest=digest.hexdigest(), expect=expect)
            for label, spec, expect in variants
        }
    print(json.dumps({"tarballBytes": len(tarball), "tarballIntegrity": integrity, "checks": reports}, indent=2))


if __name__ == "__main__":
    main()
