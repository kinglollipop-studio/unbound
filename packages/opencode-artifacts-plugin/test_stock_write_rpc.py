#!/usr/bin/env python3
"""Exercise revision writes against an isolated stock OpenCode 2.6.7 server."""

import argparse
import base64
import hashlib
import json
import subprocess
import secrets
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Thread
from urllib.parse import urlencode
import runpy

from test_stock_opencode_2_6_7 import (
    HOST, PLUGIN_DIR, REPO_ROOT, PAGE, SSECollector, base_config, build_and_verify_tarball,
    create_session, http_req, make_png_bytes, require, rpc_call, send_prompt,
    wait_for_plugin, wait_idle, write_commented_config,
)

LINUX_2_6_7_SHA256 = "e92f7128630d206bd32ae5a8e9adfed106b1c97082ffdc591e742ae6a396d34f"


@contextmanager
def stock_server(binary, root, project, offline):
    port = offline["port"]()
    require(port != 4096, "Never use the production port for this fixture")
    home = root / "home"
    password = secrets.token_urlsafe(32)
    auth = "Basic " + base64.b64encode(f"opencode:{password}".encode()).decode()
    env = {"HOME": str(home), "TMPDIR": str(root / "tmp"), "PATH": "/usr/bin:/bin"}
    env["OPENCODE_PASSWORD"] = password
    env["XDG_CONFIG_HOME"] = str(home / ".config")
    env.update({f"XDG_{name}_HOME": str(home / f".xdg-{name.lower()}") for name in ("DATA", "CACHE", "STATE")})
    env.update({f"OPENCODE_DISABLE_{name}": "1" for name in ("AUTOUPDATE", "MODELS_FETCH", "DEFAULT_PLUGINS", "CLAUDE_CODE")})
    with (root / "server.log").open("w+b") as log:
        cmd = [str(binary), "serve", "--stdio", "--hostname", HOST, "--port", str(port)]
        with subprocess.Popen(cmd, cwd=project, env=env, stdout=log, stderr=log,
                              stdin=subprocess.PIPE, start_new_session=True) as process:
            try:
                def ready():
                    require(process.poll() is None, "Isolated stock server exited")
                    log.seek(0)
                    return f"http://{HOST}:{port}".encode() in log.read()

                offline["wait_for"](ready, "isolated stock server", seconds=20)
                require(http_req(port, "GET", "/api/info", auth=auth)[1]["version"] == "2.6.7", "Wrong stock version")
                yield port, auth
            finally:
                offline["stop_child"](process)


def exercise(port, auth, project, model, offline, sse):
    q = urlencode({"location[directory]": str(project)})
    session, _ = create_session(port, auth, project, "RPC smoke")
    other = project.parent / "other"
    other.mkdir()
    other_session, _ = create_session(port, auth, other, "Other location")

    def call(method, **payload):
        return rpc_call(port, auth, project, method, payload)

    def bad(method, **payload):
        status, result = http_req(port, "POST", f"/api/rpc/unbound.artifacts/{method}?{q}",
                                  {"input": payload}, auth=auth, expect=None)
        require(status == 400, f"Expected a client error, got HTTP {status}: {result}")
        return result

    png = make_png_bytes()
    png64 = base64.b64encode(png).decode()
    v1 = PAGE + "<h1>First</h1></body></html>"
    v2 = PAGE + "<h1>Second</h1></body></html>"
    create = dict(sessionID=session, requestId="create-1", title="Isolated Make",
                  files={"index.html": {"text": v1}, "assets/logo.png": {"base64": png64}},
                  visibility="local")
    assert bad("createWithRevision", **{**create, "files": {"index.html": {"text": "a", "base64": "AA=="}}})["type"] == "rpc.invalid_input"
    assert bad("createWithRevision", **{**create, "files": {"index.html": {"base64": "not base64"}}})["type"] == "invalid_artifact_write"
    assert bad("createWithRevision", **{**create, "sessionID": other_session})["type"] == "invalid_artifact_write"
    public = {**create, "requestId": "native-provider-check", "visibility": "public"}
    refused = bad("createWithRevision", **public)
    assert refused["type"] == "native_artifact_write_failed" and bad("createWithRevision", **public) == refused
    with ThreadPoolExecutor(max_workers=2) as pool:
        first, duplicate = list(pool.map(lambda _: call("createWithRevision", **create), range(2)))
    artifact = first["artifactID"]
    require(first == duplicate and first["snapshotSaved"] and first["revision"] == 1, f"Bad create/retry: {first}, {duplicate}")
    live_path = f"/api/experimental/artifacts/{artifact}"
    require(http_req(port, "GET", f"{live_path}/view/assets/logo.png", auth=auth, raw_bytes=True)[1] == png, "Native binary changed")
    listed = http_req(port, "GET", f"/api/experimental/artifacts?{q}", auth=auth)[1]["data"]
    require([item["id"] for item in listed] == [artifact], f"Unexpected artifact count: {listed}")

    update = dict(sessionID=session, artifactID=artifact, requestId="update-1", title="Edited",
                  files={"index.html": {"text": v2}})
    changed = call("updateWithRevision", **update)
    require(changed == call("updateWithRevision", **update) and changed["snapshotSaved"] and changed["revision"] == 2,
            f"Bad update/retry: {changed}")
    require(http_req(port, "GET", f"{live_path}/view/assets/logo.png", auth=auth, raw_bytes=True)[1] == png, "Omitted native binary was not preserved")
    assert bad("updateWithRevision", sessionID=session, artifactID=artifact, requestId="no-files",
               title="Not applied")["type"] == "unsupported_artifact_write"
    require(http_req(port, "GET", live_path, auth=auth)[1]["data"]["info"]["title"] == "Edited", "Unsupported update changed title")

    # Binary replacement uses the same native folder publishing operation as Make.
    replacement64 = base64.b64encode(bytes(reversed(png))).decode()
    replace = dict(sessionID=session, artifactID=artifact, requestId="replace-1",
                   files={"index.html": {"text": v2}, "assets/logo.png": {"base64": replacement64}})
    replaced = call("updateWithRevision", **replace)
    require(replaced["snapshotSaved"] and replaced["revision"] == 3, f"Bad binary update: {replaced}")
    # The native folder replace must not silently drop an omitted file.
    bad("updateWithRevision", **{**replace, "requestId": "would-drop", "files": {
        "index.html": {"text": v2}, "new.bin": {"base64": "/wA="}}})
    require(http_req(port, "GET", f"{live_path}/view/assets/logo.png", auth=auth, raw_bytes=True)[1] == bytes(reversed(png)),
            "Binary update lost a native file")

    deleted_args = dict(sessionID=session, artifactID=artifact, requestId="delete-1")
    deleted = call("deleteWithRevision", **deleted_args)
    require(deleted == {"artifactID": artifact, "deleted": True, "revision": 3, "snapshotSaved": False}, f"Bad delete: {deleted}")
    http_req(port, "GET", live_path, auth=auth, expect=404)

    def actions():
        events = [event["data"] for event in sse.matching("rpc.unbound.artifacts.revisionRecorded")
                  if event["data"]["artifactID"] == artifact]
        return [event["action"] for event in events] if events and events[-1]["action"] == "delete" else None

    require(offline["wait_for"](actions, "create/update/delete revision events") == ["create", "update", "update", "delete"],
            "An RPC retry duplicated a Make event")

    _, untracked = http_req(port, "POST", f"/api/experimental/artifacts?{q}", {
        "sessionID": session, "title": "No Make history", "files": {"index.html": v1},
    }, auth=auth)
    untracked_id = untracked["data"]["id"]
    assert not call("listRevisions", artifactID=untracked_id)["found"]
    untracked_args = dict(sessionID=session, artifactID=untracked_id, requestId="untracked-delete")
    untracked_delete = call("deleteWithRevision", **untracked_args)
    require(untracked_delete == {"artifactID": untracked_id, "deleted": True, "snapshotSaved": False,
                                 "coverageGap": "archive_capture_unavailable"},
            f"Untracked delete failed to report the missing history: {untracked_delete}")
    http_req(port, "GET", f"/api/experimental/artifacts/{untracked_id}", auth=auth, expect=404)
    assert not call("listRevisions", artifactID=untracked_id)["found"]

    http_req(port, "POST", "/api/location/reload", auth=auth, expect=204)
    wait_for_plugin(port, auth, project, offline, present=True)
    for method, payload, receipt in (("createWithRevision", create, first), ("updateWithRevision", update, changed),
                                     ("updateWithRevision", replace, replaced), ("deleteWithRevision", deleted_args, deleted),
                                     ("deleteWithRevision", untracked_args, untracked_delete)):
        require(call(method, **payload) == receipt, f"{method} changed its receipt after plugin reload")
    history = call("listRevisions", artifactID=artifact)
    require(history["deleted"] and [r["revision"] for r in history["revisions"]] == [1, 2, 3], f"Bad history: {history}")
    for rev, page, binary in ((1, v1, png64), (2, v2, png64), (3, v2, replacement64)):
        old = call("getRevision", artifactID=artifact, revision=rev)
        require(old["found"] and old["files"]["index.html"] == page and
                old["binaryFiles"]["assets/logo.png"]["base64"] == binary, f"Wrong saved revision {rev}")

    # A successful native write cannot claim an unverified snapshot, even after retries.
    styled = call("createWithRevision", sessionID=session, requestId="style", title="Shared Look",
                  files={"index.html": {"text": "<h1>Look</h1>"}})
    styled_id = styled["artifactID"]
    styled_files = call("getRevision", artifactID=styled_id, revision=1)["files"]
    require("unbound.css" in styled_files and "unbound.css" in styled_files["index.html"], "RPC skipped the Make look")
    folder = call("listRevisions", artifactID=styled_id)["folderName"]
    (project / "Artifacts/Versions" / folder / "Revision 1/index.html").write_text("damaged test snapshot")
    styled_update = dict(sessionID=session, artifactID=styled_id, requestId="styled-update",
                         files={"index.html": {"text": v2}})
    gap = call("updateWithRevision", **styled_update)
    require(gap == call("updateWithRevision", **styled_update) and not gap["snapshotSaved"] and
            gap["coverageGap"] == "previous_revision_incomplete" and "revision" not in gap, f"Untruthful update: {gap}")
    require(http_req(port, "GET", f"/api/experimental/artifacts/{styled_id}/view/index.html",
                     auth=auth, raw_bytes=True)[1] == v2.encode(), "Native write did not land despite archive-only gap")
    deleted_gap = call("deleteWithRevision", sessionID=session, artifactID=styled_id, requestId="styled-delete")
    require(deleted_gap == {"artifactID": styled_id, "deleted": True, "snapshotSaved": False,
                            "coverageGap": "previous_revision_incomplete"}, f"Untruthful delete: {deleted_gap}")

    # The native model tool still uses the same archive path.
    model.queue("ORDINARY_MAKE", "opencode_artifact_create", {"title": "Ordinary Make", "files": {"index.html": v1}})
    send_prompt(port, auth, session, "ORDINARY_MAKE")
    history = wait_idle(port, auth, session, offline, min_messages=2)
    receipt = next(part["state"]["metadata"]["unboundArtifact"] for message in history
                   for part in message.get("content", []) if part.get("name") == "opencode_artifact_create")
    require(receipt["snapshotSaved"] and receipt["revision"] == 1, f"Ordinary Make lost capture: {receipt}")
    native_id = receipt["id"]
    for action, marker, args, expected_messages in (("update", "ORDINARY_EDIT", {"id": native_id, "files": {"index.html": v2}}, 4),
                                                     ("delete", "ORDINARY_DELETE", {"id": native_id}, 6)):
        name = f"opencode_artifact_{action}"
        model.queue(marker, name, args)
        send_prompt(port, auth, session, marker)
        history = wait_idle(port, auth, session, offline, min_messages=expected_messages)
        receipt = next(part["state"]["metadata"]["unboundArtifact"] for message in history
                       for part in message.get("content", []) if part.get("name") == name)
        require((receipt.get("revision") == 2 and receipt["snapshotSaved"]) if action == "update"
                else (receipt["deleted"] and receipt["latestRevision"] == 2), f"Ordinary Make lost {action} capture: {receipt}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--scratch", required=True, type=Path)
    args = parser.parse_args()
    binary = args.binary.resolve(strict=True)
    with binary.open("rb") as handle:
        require(hashlib.file_digest(handle, "sha256").hexdigest() == LINUX_2_6_7_SHA256, "Unexpected Linux stock binary")
    offline = runpy.run_path(str(REPO_ROOT / "scripts/test_opencode_offline.py"))
    with TemporaryDirectory(prefix="artifact-write-rpc.", dir=args.scratch) as scratch, offline["Models"]() as model:
        root = Path(scratch)
        project = root / "project"
        project.mkdir()
        (root / "tmp").mkdir()
        archive = root / "artifacts.tgz"
        build_and_verify_tarball(PLUGIN_DIR, archive)
        write_commented_config(root / "home/.config/opencode/opencode.jsonc",
                               base_config(offline, model, plugins=[f"file:{archive}"], codemode=False))
        thread = Thread(target=model.serve_forever, daemon=True)
        thread.start()
        try:
            with stock_server(binary, root, project, offline) as (port, auth):
                wait_for_plugin(port, auth, project, offline, present=True)
                sse = SSECollector(port, auth)
                sse.start()
                try:
                    exercise(port, auth, project, model, offline, sse)
                finally:
                    sse.stop()
        finally:
            model.shutdown()
            thread.join()
    print(json.dumps({"stock": "2.6.7", "revision_writes": "passed"}))


if __name__ == "__main__":
    main()
