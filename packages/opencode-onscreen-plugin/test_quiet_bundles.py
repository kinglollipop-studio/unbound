#!/usr/bin/env python3
"""Verify fresh bundle lifecycle and native project precedence in disposable profiles."""
import argparse
import base64
import hashlib
import io
import json
import os
from pathlib import Path
import socket
import subprocess
import tarfile
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

HERE = Path(__file__).resolve().parent
RESOURCES = HERE.parents[1] / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources"
IDS = ("onscreen", "proactive")
LEGACY = {
    "onscreen": ("0.1.2", "c2467ae9751d4527c56ac93ed34a647816ca36cc1dd3baaa99c64e973f22eab9"),
    "proactive": ("0.7.0", "0e7e423040494a215580e33967d4a835cb013954b61139cf7f2327c2c15e89b3"),
}


def verified_bundles():
    catalog = json.loads((RESOURCES / "stock-plugins.json").read_text())
    bundles = {}
    for name in IDS:
        root = HERE.parent / f"opencode-{name}-plugin"
        source = json.loads((root / "package.json").read_text())
        rows = [row for row in catalog if row["id"] == f"unbound.{name}"]
        assert len(rows) == 1, rows
        row = rows[0]
        version, digest = row["version"], row["bundleSHA256"]
        assert row["target"] == f"{source['name']}@{version}" and row["pin"] == version
        filename = f"unbound-opencode-{name}-{version}.tgz"
        data = (RESOURCES / filename).read_bytes()
        assert hashlib.sha256(data).hexdigest() == digest, filename
        # A source candidate can be ahead of the app pin. Verify the published
        # archive against its catalog, and keep the exact source check when versions match.
        matches_source = source["version"] == version
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
            manifest = json.load(archive.extractfile("package/package.json"))
            assert manifest["name"] == source["name"] and manifest["version"] == version, filename
            assert not any(manifest.get(key) for key in ("dependencies", "peerDependencies", "optionalDependencies"))
            files = source["files"] if matches_source else manifest["files"]
            expected = {f"package/{path}" for path in [*files, "package.json"]}
            for member in archive:
                assert member.isfile() and member.name in expected, member.name
                expected.remove(member.name)
                if matches_source:
                    assert archive.extractfile(member).read() == (root / member.name.removeprefix("package/")).read_bytes(), member.name
            assert not expected, expected
        bundles[name] = (version, f"private-packages/{version}-{digest}/{filename}", data)
        checked = "exact source files" if matches_source else f"catalog-pinned files (source is {source['version']})"
        print(f"PASS {filename}: {checked}, package identity and SHA-256 {digest}", flush=True)
    return bundles


def run(binary, bundles, scenario, legacy):
    with tempfile.TemporaryDirectory(prefix=f"quiet-bundles-{scenario}-") as temp:
        root = Path(temp).resolve()
        home, project, scratch = (root / name for name in ("home", "files", "tmp"))
        config = home / ".config/opencode"
        for directory in (config, project, scratch):
            directory.mkdir(parents=True)
        profile = config / "opencode.jsonc"
        other = {"package": "opencode.config.mcp", "options": {"comment": "untouched"}}
        patch = {}
        scope_test = scenario.startswith("scope-")
        starting = ["proactive"] if scope_test else []
        final = list(IDS)
        for plugin in starting:
            _, relative, data = legacy[plugin]
            archive = config / relative
            archive.parent.mkdir(parents=True)
            archive.write_bytes(data)
            patch[plugin] = f"file:{archive}"
        declarations = [patch[k] for k in starting] + [other]
        prior = "// Retain the owner's existing comments\n" + json.dumps({"plugins": declarations}, indent=2) + "\n"
        profile.write_text(prior)
        if scope_test:
            other_project = root / "other-project"
            other_project.mkdir()
            layer = {"scope-id": "-unbound.proactive", "scope-path": "-" + patch["proactive"],
                     "scope-archive": patch["proactive"]}[scenario]
            project_config = other_project / "opencode.jsonc"
            project_bytes = json.dumps({"plugins": [layer]}).encode()
            project_config.write_bytes(project_bytes)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        env = {"HOME": str(home), "TMPDIR": str(scratch), "PATH": os.environ["PATH"], "OPENCODE_PASSWORD": "fixture",
               "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"}
        auth = "Basic " + base64.b64encode(b"opencode:fixture").decode()

        def call(method, path, query=None, payload=None, raw=False):
            url = f"http://127.0.0.1:{port}{path}"
            if query:
                url += "?" + urllib.parse.urlencode(query)
            if raw:
                data = payload
            else:
                data = json.dumps(payload).encode() if payload is not None else None
            req = urllib.request.Request(url, method=method, data=data, headers={
                "Authorization": auth, "Content-Type": "application/octet-stream" if raw else "application/json",
            })
            try:
                with urllib.request.urlopen(req, timeout=6) as response:
                    body = response.read()
                    return body if raw and method == "GET" else (json.loads(body) if body else None)
            except (OSError, urllib.error.HTTPError, json.JSONDecodeError):
                return None

        def rpc(name, input=None):
            return call("POST", "/api/rpc/unbound.proactive/" + name, {"location[directory]": str(project)}, {"input": input or {}})

        def start():
            with (root / "server.log").open("ab") as log:
                return subprocess.Popen([binary, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=project,
                                        env=env, stdout=log, stderr=subprocess.STDOUT)

        def ready(versions, targets):
            for _ in range(100):
                result = call("GET", "/api/plugin", {"location[directory]": str(project)}) or {}
                rows = {r["id"]: r for r in result.get("data", [])}
                observed = {name: (rows.get("unbound." + name) or {}) for name in IDS}
                if "data" in result and all(observed[name].get("state", {}).get("status") == "active" and
                       observed[name]["source"]["target"] == targets[name] and
                       observed[name]["source"]["version"] == versions[name] for name in targets):
                    assert all(not observed[name] for name in IDS if name not in targets), observed
                    return
                time.sleep(0.1)
            raise AssertionError(f"wrong activation in {scenario}: {observed}")

        process = start()
        try:
            ready({name: legacy[name][0] for name in starting}, patch)
            if scope_test:
                alternate_scope = {"location[directory]": str(other_project)}
                config_scope = {"location[directory]": str(config)}
                documents = call("GET", "/api/config", alternate_scope)
                assert any(row.get("path") == str(project_config) and row["info"]["plugins"] == [layer] for row in documents)
                def observe(active, duplicates=()):
                    for _ in range(100):
                        result = call("GET", "/api/plugin", alternate_scope) or {}
                        rows = [(row.get("source", {}).get("target"), row["state"]) for row in result.get("data", [])
                                if row.get("id") == "unbound.proactive"]
                        running = {target for target, state in rows if state["status"] == "active"}
                        failed = {target for target, state in rows if "Duplicate plugin ID" in state.get("error", "")}
                        if "data" in result and running == set(active) and failed == set(duplicates):
                            return
                        time.sleep(0.1)
                    raise AssertionError((scenario, rows, active, duplicates))
                observe([] if scenario == "scope-id" else [patch["proactive"]])
                # Change the global package target but keep the exact bytes and plugin ID. This isolates
                # native target/ID precedence from any code changes in a fresh archive.
                path = str(config / "next" / Path(legacy["proactive"][1]).name)
                target = "file:" + path
                receipt = call("POST", "/api/experimental/fs/write", {**config_scope, "path": path},
                               legacy["proactive"][2], raw=True)
                assert receipt["data"]["path"] == path
                edited = prior.replace(json.dumps(patch["proactive"]), json.dumps(target), 1)
                write_path = {**config_scope, "path": "opencode.jsonc"}
                call("POST", "/api/experimental/fs/write", write_path, edited.encode(), raw=True)
                assert call("GET", "/api/fs/read/opencode.jsonc", config_scope, raw=True) == edited.encode()
                process.terminate()
                process.wait(10)
                process = start()
                ready({"proactive": legacy["proactive"][0]}, {"proactive": target})
                observe([] if scenario == "scope-id" else [target],
                        [patch["proactive"]] if scenario == "scope-archive" else [])
                assert project_config.read_bytes() == project_bytes
                outcome = {
                    "scope-id": "stable-ID opt-out stays off after a global repin",
                    "scope-path": "an old-path negative is not a plugin ID selector",
                    "scope-archive": "explicit old archive loses activation as a duplicate after a global repin",
                }[scenario]
                print(f"PASS {scenario}: {outcome}; project bytes unchanged", flush=True)
                return
            scope = {"location[directory]": str(config)}
            targets = {}
            for name in final:
                _, relative, data = bundles[name]
                dest = str(config / relative)
                receipt = call("POST", "/api/experimental/fs/write", {**scope, "path": dest}, data, raw=True)
                assert receipt["data"]["path"] == dest, receipt
                assert call("GET", "/api/fs/read/" + relative, scope, raw=True) == data
                targets[name] = "file:" + dest
            assert call("GET", "/api/fs/read/opencode.jsonc", scope, raw=True) == prior.encode()
            desired = [other, *[targets[name] for name in final]]
            edited = prior.replace("\n    }\n  ]", "\n    },\n    " + ",\n    ".join(json.dumps(t) for t in desired[1:]) + "\n  ]")
            assert json.loads(edited.split("\n", 1)[1])["plugins"] == desired, edited
            query = {**scope, "path": "opencode.jsonc"}
            # Discard the save receipt to exercise reconciliation by rereading, not rewriting.
            call("POST", "/api/experimental/fs/write", query, edited.encode(), raw=True)
            assert call("GET", "/api/fs/read/opencode.jsonc", scope, raw=True) == edited.encode()
            process.terminate()
            process.wait(10)
            process = start()
            ready({n: bundles[n][0] for n in final}, targets)
            loaded = call("GET", "/api/config", {"location[directory]": str(project)})
            assert any(row.get("path") == str(profile) and row["info"]["plugins"] == desired for row in loaded)
            snapshot = rpc("getBackground")["output"]
            assert snapshot["revision"] == 0 and not snapshot["quietAlertsNow"]
            assert not snapshot["settings"]["quietAllowQuestions"] and not snapshot["settings"]["quietAllowApprovals"]
            print("PASS fresh stage/readback, lost-receipt reconciliation, exact activation and hook order, no quiet hours saved yet", flush=True)

            removed = edited.replace(",\n    " + json.dumps(targets["proactive"]), "", 1)
            assert removed != edited
            assert json.loads(removed.split("\n", 1)[1])["plugins"] == [other, targets["onscreen"]]
            call("POST", "/api/experimental/fs/write", query, removed.encode(), raw=True)
            assert call("GET", "/api/fs/read/opencode.jsonc", scope, raw=True) == removed.encode()
            process.terminate()
            process.wait(10)
            process = start()
            ready({"onscreen": bundles["onscreen"][0]}, {"onscreen": targets["onscreen"]})
            assert profile.read_text() == removed
            print("PASS removal leaves Onscreen, unrelated plugin options and JSONC comments intact after restart", flush=True)
        finally:
            process.terminate()
            process.wait(10)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--opencode", required=True)
    parser.add_argument("--legacy", required=True, type=Path, help="Directory containing the two prior app release archives")
    parser.add_argument("--scope-only", action="store_true", help="Verify native project scope using the prior archives only")
    args = parser.parse_args()
    bundles = {} if args.scope_only else verified_bundles()
    legacy = {}
    for name, (version, digest) in LEGACY.items():
        filename = f"unbound-opencode-{name}-{version}.tgz"
        data = (args.legacy / filename).read_bytes()
        assert hashlib.sha256(data).hexdigest() == digest, filename
        legacy[name] = (version, f"private-packages/{version}-{digest}/{filename}", data)
    for scenario in (("scope-id", "scope-path", "scope-archive") if args.scope_only else ("fresh", "scope-id", "scope-path", "scope-archive")):
        run(args.opencode, bundles, scenario, legacy)


if __name__ == "__main__":
    main()
