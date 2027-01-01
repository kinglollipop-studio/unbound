#!/usr/bin/env python3
"""Replay revision integrity cases with a disposable stock OpenCode 2.6.6 or 2.6.7."""
import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import runpy
import tempfile
import threading


FIXTURE = runpy.run_path(str(Path(__file__).with_name("test_stock_file_install.py")))
LIFECYCLE = FIXTURE["FIXTURE"]
OFFLINE = FIXTURE["OFFLINE"]
TARGET = LIFECYCLE["PKG_TARGET"]
HTML = "index.html"


def prompt(model, port, auth, session, marker, name, args, observe=False):
    model.queue(marker, name, args)
    LIFECYCLE["send_prompt"](port, auth, session, marker)
    return receipt(port, auth, session, name, observe)


def receipt(port, auth, session, name, observe=False):
    def settled():
        _, response = LIFECYCLE["http_req"](port, "GET", f"/api/session/{session}/message?order=asc&limit=50", auth=auth)
        history = response["data"]
        if not history or history[-1]["type"] != "idle":
            return None
        tools = [part for message in history for part in message.get("content", [])
                 if part.get("type") == "tool" and part.get("name") == name]
        return tools[-1]["state"] if tools else None

    try:
        state = OFFLINE["wait_for"](settled, name + " completion", seconds=12, interval=0.1)
    except TimeoutError as error:
        _, permissions = LIFECYCLE["http_req"](port, "GET", f"/api/session/{session}/permission", auth=auth)
        _, history = LIFECYCLE["http_req"](port, "GET", f"/api/session/{session}/message?order=asc&limit=50", auth=auth)
        raise AssertionError({"permission": permissions["data"], "tail": history["data"][-2:]}) from error
    if observe and state["status"] != "completed":
        return {"unboundArtifact": {"toolStatus": state["status"]}}
    assert state["status"] == "completed", state
    return state["metadata"]


def project_fixture(workspace, model, tarball, integrity, codemode=False):
    for name in ("home/.config/opencode", "home/.xdg-data", "home/.xdg-cache",
                 "home/.xdg-state", "tmp", "physical/project"):
        (workspace / name).mkdir(parents=True)
    LIFECYCLE["stage_verified_tarball"](tarball, integrity, workspace)
    profile = LIFECYCLE["base_config"](OFFLINE, model, plugins=[TARGET], codemode=codemode)
    LIFECYCLE["write_commented_config"](workspace / "home/.config/opencode/opencode.jsonc", profile)
    # A normal alias above the project, like the platform's /tmp or /var alias.
    (workspace / "alias").symlink_to("physical", target_is_directory=True)
    return workspace / "physical/project"


def inventory(port, auth, project, artifact):
    return LIFECYCLE["rpc_call"](port, auth, project, "listRevisions", {"artifactID": artifact})


def live(port, auth, artifact, route=HTML, status=200):
    return LIFECYCLE["http_req"](port, "GET", f"/api/experimental/artifacts/{artifact}/view/{route}",
                                 auth=auth, expect=status, raw_bytes=True)[1]


def snapshot_binary_recovery(port, auth, project, model):
    binary_name = "payload.bin"
    names = ("original", "first", "second", "fresh")
    payloads = {title: b"\xff\x00" + bytes([offset]) * 40 for offset, title in enumerate(names)}
    folders = {title: project / title for title in names}
    for title, folder in folders.items():
        folder.mkdir()
        (folder / HTML).write_text(f"<div>{title}</div>")
        (folder / binary_name).write_bytes(payloads[title])

    def execute(marker, code):
        sid = LIFECYCLE["create_session"](port, auth, project, marker)[0]
        records = prompt(model, port, auth, sid, marker, "execute", {"code": code})
        return [call["metadata"]["unboundArtifact"] for call in records["toolCalls"]]

    directory_args = json.dumps({key: str(folder) for key, folder in folders.items()})
    receipts = execute("FIXTURE_BINARY_OVERLAP", f"""
const dirs = {directory_args};
const initial = await tools.opencode.artifact_create({{title: 'Binary overlap', directory: dirs.original}});
await Promise.all(['first', 'second'].map((key) => tools.opencode.artifact_update({{id: initial.id, directory: dirs[key]}})));
""")
    assert receipts[0]["snapshotSaved"] and len(receipts) == 3
    assert all(row["gap"] == "overlapping_artifact_update" for row in receipts[1:])
    artifact = receipts[0]["id"]
    current = live(port, auth, artifact, binary_name)
    assert current in (payloads["first"], payloads["second"])
    patch = execute("FIXTURE_BINARY_INLINE_REFUSED", "await tools.opencode.artifact_update(" + json.dumps({
        "id": artifact, "files": {HTML: "<div>inline-only patch</div>"},
    }) + ");")[0]
    assert patch["gap"] == "overlap_baseline_unverified"
    assert live(port, auth, artifact, binary_name) == current
    assert inventory(port, auth, project, artifact)["latestRevision"] == 1
    replacement = execute("FIXTURE_BINARY_FULL_RECOVERY", "await tools.opencode.artifact_update(" + json.dumps({
        "id": artifact, "directory": str(folders["fresh"]),
    }) + ");")[0]
    index = inventory(port, auth, project, artifact)
    assert replacement["snapshotSaved"] and index["latestRevision"] == 2
    assert "coverageGap" not in index and index["revisions"][-1]["coverageGap"] == "overlapping_artifact_update"
    for revision, expected in [(1, payloads["original"]), (2, payloads["fresh"])]:
        result = LIFECYCLE["rpc_call"](port, auth, project, "getRevision", {"artifactID": artifact, "revision": revision})
        assert base64.b64decode(result["binaryFiles"][binary_name]["base64"]) == expected
    return {"inlinePatchRefused": True, "nativeBytesPreserved": True, "fullReplacementRecorded": 2}


def run_cases(binary, root, model, tarball, integrity, observe):
    workspace = root / "direct"
    project = project_fixture(workspace, model, tarball, integrity)
    with LIFECYCLE["start_opencode"](binary, OFFLINE, workspace, project, model.server_port) as (port, auth):
        def session(location=project):
            return LIFECYCLE["create_session"](port, auth, location, "Revision integrity")[0]

        def call(marker, suffix, args, sid=None):
            return prompt(model, port, auth, sid or session(), marker, "opencode_artifact_" + suffix,
                          args, observe=observe and suffix == "delete")["unboundArtifact"]

        def create(marker):
            result = call(marker, "create", {"title": marker, "files": {HTML: "<div>initial</div>"}})
            assert result["snapshotSaved"], result
            return result["id"]

        def index(artifact):
            return inventory(port, auth, project, artifact)

        artifact = create("FIXTURE_CREATE_REMOVAL")
        archive = project / "Artifacts/Versions" / index(artifact)["folderName"]
        parked = project / "parked-artifact-archive"
        archive.rename(parked)
        changed = call("FIXTURE_UPDATE_WITHOUT_ARCHIVE", "update", {"id": artifact, "files": {HTML: "<div>native edit</div>"}})
        assert live(port, auth, artifact) == b"<div>native edit</div>"
        unavailable = index(artifact)
        assert (parked / "Revision 1" / HTML).read_text() == "<div>initial</div>"
        deletion = call("FIXTURE_DELETE_WITHOUT_ARCHIVE", "delete", {"id": artifact})
        live(port, auth, artifact, status=404)
        deleted = index(artifact)
        assert (parked / "Revision 1" / HTML).read_text() == "<div>initial</div>"

        collision = create("FIXTURE_CREATE_REVISION_COLLISION")
        occupied = project / "Artifacts/Versions" / index(collision)["folderName"] / "Revision 2"
        occupied.mkdir()
        (occupied / "keep.txt").write_text("Existing archive folder")
        first_conflict = call("FIXTURE_FIRST_COLLISION", "update", {"id": collision, "files": {HTML: "<div>first edit</div>"}})
        second_conflict = call("FIXTURE_SECOND_COLLISION", "update", {"id": collision, "files": {HTML: "<div>latest edit</div>"}})
        assert live(port, auth, collision) == b"<div>latest edit</div>"
        assert list(occupied.iterdir()) == [occupied / "keep.txt"] and (occupied / "keep.txt").read_text() == "Existing archive folder"
        conflicted = index(collision)

        alias = workspace / "alias/project"
        bundle = alias / "site"
        bundle.mkdir()
        (bundle / HTML).write_text("<div>Alias bundle</div>")
        png = LIFECYCLE["make_png_bytes"]()
        (bundle / "logo.png").write_bytes(png)
        (bundle / "large.txt").write_text("a" * 70_000)
        captured = call("FIXTURE_ALIAS_DIRECTORY", "create", {"title": "Alias bundle", "directory": str(bundle)}, session(alias))
        assert live(port, auth, captured["id"], "logo.png") == png
        alias_index = inventory(port, auth, alias, captured["id"])
        if not observe:
            alias_revision = LIFECYCLE["rpc_call"](port, auth, alias, "getRevision", {
                "artifactID": captured["id"], "revision": 1,
            })
            assert alias_revision["files"]["large.txt"] == "a" * 70_000
            assert base64.b64decode(alias_revision["binaryFiles"]["logo.png"]["base64"]) == png

        direct = create("FIXTURE_CREATE_DIRECT_OVERLAP")
        sessions = [session(), session()]
        markers = ["FIXTURE_DIRECT_FIRST", "FIXTURE_DIRECT_SECOND"]
        for marker in markers:
            model.queue(marker, "opencode_artifact_update", {"id": direct, "files": {HTML: f"<div>{marker}</div>"}})
        with model.hold(markers[0]) as first, model.hold(markers[1]) as second:
            for sid, marker in zip(sessions, markers):
                LIFECYCLE["send_prompt"](port, auth, sid, marker)
            assert first.wait(5) and second.wait(5), "Both model calls must be poised to update"
        with ThreadPoolExecutor(max_workers=2) as pool:
            direct_receipts = list(pool.map(
                lambda sid: receipt(port, auth, sid, "opencode_artifact_update")["unboundArtifact"], sessions
            ))
        direct_index = index(direct)
        assert live(port, auth, direct) in [f"<div>{marker}</div>".encode() for marker in markers]
        if not observe:
            direct_recovered = call("FIXTURE_RECOVER_DIRECT", "update", {"id": direct, "files": {HTML: "<div>recovered</div>"}})
            assert direct_recovered["snapshotSaved"], direct_recovered
            assert live(port, auth, direct) == b"<div>recovered</div>"
            LIFECYCLE["http_req"](port, "POST", "/api/location/reload", auth=auth, expect=204)
            LIFECYCLE["wait_for_plugin"](port, auth, project, OFFLINE, present=True)
            assert index(artifact)["deleted"]
            assert index(collision)["disabledReason"] == "archive_revision_collision"

    cm = root / "code"
    cm_project = project_fixture(cm, model, tarball, integrity, codemode=True)
    with LIFECYCLE["start_opencode"](binary, OFFLINE, cm, cm_project, model.server_port) as (port, auth):
        sid = LIFECYCLE["create_session"](port, auth, cm_project, "Code Mode Parallel")[0]
        metadata = prompt(model, port, auth, sid, "FIXTURE_PARALLEL_CODE", "execute", {"code": """
const initial = await tools.opencode.artifact_create({title: 'Concurrent revisions', files: {'index.html': '<div>initial</div>'}});
await Promise.all(['first', 'second'].map((label) => tools.opencode.artifact_update({
  id: initial.id, files: {'index.html': '<div>' + label + '</div>'}
})));
return initial.id;
"""})
        code_receipts = [call["metadata"]["unboundArtifact"] for call in metadata["toolCalls"]
                         if "unboundArtifact" in call.get("metadata", {})]
        assert len(code_receipts) == 3, metadata
        code_id = code_receipts[0]["id"]
        code_index = inventory(port, auth, cm_project, code_id)
        code_live = live(port, auth, code_id)
        assert code_live in (b"<div>first</div>", b"<div>second</div>")
        if not observe:
            updated = prompt(model, port, auth, LIFECYCLE["create_session"](port, auth, cm_project, "Recover")[0],
                             "FIXTURE_RECOVER_CODE", "execute", {"code":
                             f"await tools.opencode.artifact_update({{id: {json.dumps(code_id)}, files: {{'index.html': '<div>recovered</div>'}}}});"})
            recovered = updated["toolCalls"][0]["metadata"]["unboundArtifact"]
            assert recovered["snapshotSaved"] and recovered["revision"] == 3, recovered
            code_base = LIFECYCLE["rpc_call"](port, auth, cm_project, "getRevision", {"artifactID": code_id, "revision": 2})
            assert code_base["files"][HTML].encode() == code_live
            assert code_base["meta"]["action"] == "recovered-baseline"
            assert not code_base["meta"]["codemode"]
            assert code_base["meta"]["coverageGap"] == "overlapping_artifact_update"
            assert "coverageGap" not in inventory(port, auth, cm_project, code_id)
            binary_recovery = snapshot_binary_recovery(port, auth, cm_project, model)

    def state(value):
        fields = ("found", "latestRevision", "latestRevisionVerified", "deleted", "snapshotsDisabled",
                  "disabledReason", "coverageGap")
        return {key: value[key] for key in fields if key in value} | {
            "actions": [revision["action"] for revision in value["revisions"]]
        }

    return {
        "archiveAbsentOnUpdate": {"receipt": changed, "index": state(unavailable)},
        "archiveAbsentOnDelete": {"receipt": deletion, "index": state(deleted)},
        "archiveCollision": {"receipts": [first_conflict, second_conflict], "index": state(conflicted)},
        "projectAlias": {"receipt": captured, "index": state(alias_index)},
        "concurrentDirect": {"receipts": direct_receipts, "index": state(direct_index)},
        "concurrentCodeMode": {"receipts": code_receipts, "index": state(code_index)},
        **({
            "indexSurvivesReload": True,
            "textRecoveryAfterOverlap": {"directRecorded": True, "codeModeRecoveredRevision": 3},
            "binaryRecoveryAfterOverlap": binary_recovery,
        } if not observe else {}),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--opencode", type=Path, required=True)
    parser.add_argument("--scratch-dir", type=Path, required=True)
    parser.add_argument("--tarball", type=Path, help="Use a previously sealed package for baseline comparisons.")
    parser.add_argument("--observe", action="store_true", help="Report outcomes from the original build without asserting the fix.")
    args = parser.parse_args()
    os.umask(0o077)
    binary = LIFECYCLE["checked_binary"](args.opencode)
    with tempfile.TemporaryDirectory(dir=args.scratch_dir.resolve(strict=True), prefix="revision-check.") as raw, OFFLINE["Models"]() as model:
        root = Path(raw)
        tarball = args.tarball or root / "package.tgz"
        integrity = (base64.b64encode(hashlib.sha512(tarball.read_bytes()).digest()).decode() if args.tarball
                     else LIFECYCLE["build_and_verify_tarball"](LIFECYCLE["PLUGIN_DIR"], tarball))
        server = threading.Thread(target=model.serve_forever, daemon=True)
        server.start()
        try:
            outcomes = run_cases(binary, root, model, tarball, integrity, args.observe)
        except Exception:
            for log in root.glob("*/server.log"):
                (args.scratch_dir / (log.parent.name + "-failure.log")).write_bytes(log.read_bytes())
            raise
        finally:
            model.shutdown()
            server.join(timeout=5)
    print(json.dumps(outcomes, indent=2))
    if not args.observe:
        assert outcomes["archiveAbsentOnUpdate"]["index"]["snapshotsDisabled"]
        assert outcomes["archiveAbsentOnUpdate"]["receipt"]["gap"] == "previous_revision_incomplete"
        assert outcomes["archiveAbsentOnDelete"]["index"]["deleted"]
        assert outcomes["archiveAbsentOnDelete"]["receipt"]["deleted"]
        assert outcomes["archiveCollision"]["index"]["disabledReason"] == "archive_revision_collision"
        assert all(item["gap"] == "archive_revision_collision" for item in outcomes["archiveCollision"]["receipts"])
        assert outcomes["projectAlias"]["receipt"]["snapshotSaved"]
        for name in ("concurrentDirect", "concurrentCodeMode"):
            assert not outcomes[name]["index"]["snapshotsDisabled"]
            assert "recovered-http-edit" not in outcomes[name]["index"]["actions"]
        assert outcomes["concurrentCodeMode"]["index"]["coverageGap"] == "overlapping_artifact_update"
        assert all(item["gap"] == "overlapping_artifact_update" for item in outcomes["concurrentCodeMode"]["receipts"][1:])


if __name__ == "__main__":
    main()
