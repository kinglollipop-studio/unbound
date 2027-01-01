#!/usr/bin/env python3
"""Exercise mockup reviews against a disposable stock OpenCode 2.6.7."""
import argparse
import base64
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import runpy
import secrets
import subprocess
import sys
import tempfile
import threading
from urllib.parse import urlencode

HERE = Path(__file__).resolve().parent
REVISION = runpy.run_path(str(HERE / "test_stock_revision_integrity.py"))
LIFECYCLE = REVISION["LIFECYCLE"]
OFFLINE = REVISION["OFFLINE"]
LINUX_267 = "e92f7128630d206bd32ae5a8e9adfed106b1c97082ffdc591e742ae6a396d34f"
FILES = {"index.html": "<div>Main</div>", "alternate.html": "<div>Alternate</div>"}
OPTIONS = [{"label": "Main", "path": "index.html"}, {"label": "Alternate", "path": "alternate.html"}]


@contextmanager
def server(binary, workspace, project, model_port):
    if sys.platform == "darwin":
        with LIFECYCLE["start_opencode"](binary, OFFLINE, workspace, project, model_port) as connection:
            yield connection
        return

    port = OFFLINE["port"]()
    password = secrets.token_hex(24)
    auth = "Basic " + base64.b64encode(f"opencode:{password}".encode()).decode()
    home = workspace / "home"
    env = {
        "HOME": str(home), "PATH": "/usr/bin:/bin", "TMPDIR": str(workspace / "tmp"),
        **{f"XDG_{key}_HOME": str(home / suffix) for key, suffix in (
            ("CONFIG", ".config"), ("DATA", ".xdg-data"), ("CACHE", ".xdg-cache"), ("STATE", ".xdg-state"),
        )},
        "OPENCODE_PASSWORD": password, "OPENCODE_DISABLE_AUTOUPDATE": "1",
        "OPENCODE_DISABLE_MODELS_FETCH": "1", "OPENCODE_DISABLE_DEFAULT_PLUGINS": "1",
        "OPENCODE_DISABLE_CLAUDE_CODE": "1",
    }
    with (workspace / "server.log").open("wb") as log:
        child = subprocess.Popen([str(binary), "serve", "--stdio", "--hostname", "127.0.0.1", "--port", str(port)],
                                 env=env, cwd=project, stdin=subprocess.PIPE, stdout=log, stderr=log,
                                 start_new_session=True)
        try:
            def ready():
                assert child.poll() is None, "Stock fixture exited during startup"
                try:
                    status, info = LIFECYCLE["http_req"](port, "GET", "/api/info", auth=auth, expect=None)
                    return info if status == 200 else None
                except OSError:
                    return None
            assert OFFLINE["wait_for"](ready, "stock OpenCode", seconds=20)["version"] == "2.6.7"
            yield port, auth
        finally:
            child.stdin.close()
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                OFFLINE["stop_child"](child)


def cases(binary, workspace, model, tarball, integrity, drop_native_receipt=False):
    project = (workspace / "project").resolve()
    for path in (project, workspace / "home/.config/opencode", workspace / "tmp"):
        path.mkdir(parents=True)
    declaration = f"file:{tarball}"
    if drop_native_receipt:
        # Use the same sealed package and a disposable test shim that throws
        # once *after* a real stock native admission, before the plugin records it.
        package = LIFECYCLE["stage_verified_tarball"](tarball, integrity, workspace)
        shim = workspace / "drop-receipt"
        shim.mkdir()
        (shim / "package.json").write_text(json.dumps({
            "name": "fixture-review-receipt", "version": "0.0.0", "type": "module", "exports": "./index.mjs",
        }))
        (shim / "index.mjs").write_text(f"""
import plugin from {json.dumps((package / "index.mjs").as_uri())}
export default {{ ...plugin, async setup(ctx) {{
  await ctx.session.hook("prompt", (event) => {{
    if (event.metadata?.["unbound.owner"] === true)
      event.metadata = {{ ...event.metadata, "fixture.owner.stamp": event.messageID }}
  }})
  const dropped = new Set()
  const prompt = async (input) => {{
    const receipt = await ctx.session.prompt(input)
    if (!input.text.includes("“Two devices”") && !dropped.has(input.id)) {{
      dropped.add(input.id)
      throw new Error("fixture lost the native receipt")
    }}
    return receipt
  }}
  let lostReply = false
  const rpc = {{ ...ctx.rpc, register(def, handlers) {{
    if (!handlers.submitReview) return ctx.rpc.register(def, handlers)
    return ctx.rpc.register(def, {{ ...handlers, async submitReview(input, call) {{
      const result = await handlers.submitReview(input, call)
      if (!lostReply && input.choice === "Scenic" && result?.revisions?.some((row) => row.choice === "Scenic")) {{
        lostReply = true
        return call.error("review_unconfirmed", "fixture lost the reply after the decision was saved", {{}})
      }}
      return result
    }} }})
  }} }}
  return plugin.setup({{ ...ctx, session: {{ ...ctx.session, prompt }}, rpc }})
}} }}
""")
        declaration = shim.as_uri()
    config = LIFECYCLE["base_config"](OFFLINE, model, plugins=[declaration], codemode=False)
    LIFECYCLE["write_commented_config"](workspace / "home/.config/opencode/opencode.jsonc", config)
    with server(binary, workspace, project, model.server_port) as (port, auth):
        http = LIFECYCLE["http_req"]
        LIFECYCLE["wait_for_plugin"](port, auth, project, OFFLINE, present=True)

        def session(title):
            return LIFECYCLE["create_session"](port, auth, project, title)[0]

        owner = session("Original mockup conversation")

        def tool(marker, name, args, sid=owner, observe=False):
            model.queue(marker, name, args)
            prompt_id = LIFECYCLE["send_prompt"](port, auth, sid, marker)

            def finished():
                _, result = http(port, "GET", f"/api/session/{sid}/message?order=asc&limit=100", auth=auth)
                rows = result["data"]
                after = next((i + 1 for i, row in enumerate(rows) if row["id"] == prompt_id), len(rows))
                turn = rows[after:]
                if not turn or turn[-1]["type"] != "idle":
                    return None
                return next((part["state"] for row in turn for part in row.get("content", [])
                             if part.get("type") == "tool" and part.get("name") == name), None)

            state = OFFLINE["wait_for"](finished, f"{marker} {name}", seconds=12)
            if state["status"] != "completed" and observe:
                return state["status"]
            assert state["status"] == "completed", state
            return state["metadata"]

        def rpc(method, payload, fail=False):
            query = urlencode({"location[directory]": str(project)})
            status, body = http(port, "POST", f"/api/rpc/unbound.artifacts/{method}?{query}",
                                body={"input": payload}, auth=auth, expect=None)
            if fail:
                assert status == 400 and body["_tag"] == "RpcError" and body["type"] == fail, (status, body)
                return body
            assert status == 200, (status, body)
            return body["output"]

        prefix = "LOSS" if drop_native_receipt else "DIRECT"
        title = "Checkout mockup"
        artifact = tool(prefix + "_CREATE", "opencode_artifact_create", {"title": title, "files": FILES})["unboundArtifact"]
        aid = artifact["id"]
        assert artifact["snapshotSaved"]
        ident = {"artifactID": aid}
        assert rpc("getReview", ident)["revisions"] == []
        if not drop_native_receipt:
            other = session("Another conversation")
            rejected = tool(prefix + "_WRONG_SESSION", "artifact_request_review", {"id": aid}, sid=other, observe=True)
            assert rejected == "error", rejected
        tool(prefix + "_REQUEST", "artifact_request_review", {"id": aid, "options": OPTIONS})
        record, = rpc("getReview", ident)["revisions"]
        assert record["status"] == "pending" and record["sessionID"] == owner and record["options"] == OPTIONS
        approve = {**ident, "revision": 1, "updated": record["serverUpdatedTime"], "kind": "approve", "choice": "Alternate"}
        form_route = f"/api/session/{owner}/form"

        def waiting_forms():
            return http(port, "GET", form_route, auth=auth)[1]["data"]

        def native_question(question, named=True):
            approvals = ([
                {"label": "Main", "description": "Build the Main design as shown."},
                {"label": "Alternate", "description": "Build the Alternate design as shown."},
            ] if named else [{"label": "Approve", "description": "Build the mockup as shown."}])
            return {"questions": [{
                "header": "Mockup review", "question": question, "multiple": False, "options": approvals + [
                    {"label": "Ask for changes", "description": "Revise the mockup before building it."},
                ],
            }]}

        question = f"Build version 1 of Checkout mockup as shown?\n\nOpen mockup: /api/experimental/artifacts/{aid}/view/"
        assert record["question"] == question
        model.queue(prefix + "_QUESTION", "question", native_question(question))
        LIFECYCLE["send_prompt"](port, auth, owner, prefix + "_QUESTION")
        form, = OFFLINE["wait_for"](waiting_forms, "native review question", seconds=12)
        assert form["metadata"]["kind"] == "question" and form["fields"][0]["description"] == question

        if drop_native_receipt:
            rpc("submitReview", approve, fail="review_unconfirmed")
            assert rpc("getReview", ident)["revisions"][0]["status"] == "pending"
            assert waiting_forms()[0]["id"] == form["id"]
            rpc("submitReview", {**approve, "choice": "Main"}, fail="review_refused")
            rpc("submitReview", {**approve, "updated": approve["updated"] + 1}, fail="review_refused")
        approved = rpc("submitReview", approve)["revisions"][0]
        assert approved["status"] == "approved" and approved["choice"] == "Alternate"
        assert rpc("submitReview", approve)["revisions"][0] == approved
        OFFLINE["wait_for"](lambda: not waiting_forms(), "native review question to close", seconds=12)
        form = http(port, "GET", f"{form_route}/{form['id']}", auth=auth)[1]["data"]
        assert form["state"]["status"] == "cancelled"

        def user_message(decision):
            rows = LIFECYCLE["wait_idle"](port, auth, owner, OFFLINE)
            matches = [row for row in rows if row["id"] == decision["decisionID"]]
            assert len(matches) == 1, matches
            message = matches[0]
            assert message["type"] == "user" and message["metadata"]["unbound.owner"] is True
            return message

        approved_message = user_message(approved)
        reader_link = f" [Open mockup](/api/experimental/artifacts/{aid}/view/)"
        assert approved_message["text"] == (
            "I approve building version 1 of “Checkout mockup” using “Alternate” (alternate.html) as shown." + reader_link
        )
        if drop_native_receipt:
            # Advance the artifact while its review prompt is admitted but
            # still in the native inbox, blocked by a real stock question.
            revised = tool("LOSS_CREATE_STALE", "opencode_artifact_create",
                           {"title": "Revised mockup", "files": FILES})["unboundArtifact"]
            aid = revised["id"]
            tool("LOSS_REQUEST_STALE", "artifact_request_review", {"id": aid})
            old = rpc("getReview", {"artifactID": aid})["revisions"][0]
            decision = {"artifactID": aid, "revision": 1, "updated": old["serverUpdatedTime"], "kind": "approve"}
            model.queue("LOSS_STALE_QUESTION", "question", native_question(old["question"], named=False))
            LIFECYCLE["send_prompt"](port, auth, owner, "LOSS_STALE_QUESTION")
            blocked, = OFFLINE["wait_for"](waiting_forms, "review question blocking delivery")
            rpc("submitReview", decision, fail="review_unconfirmed")
            newer = rpc("updateWithRevision", {
                "artifactID": aid, "sessionID": owner, "requestId": "make-newer-during-review",
                "files": {name: {"text": content} for name, content in FILES.items()},
            })
            assert newer["revision"] == 2
            rpc("submitReview", decision, fail="review_unconfirmed")
            admitted, = http(port, "GET", f"/api/session/{owner}/inbox", auth=auth)[1]["data"]
            assert admitted["type"] == "user" and admitted["payload"]["metadata"]["unbound.owner"] is True
            query = urlencode({"message": "The owner's message was admitted; read it now."})
            http(port, "DELETE", f"{form_route}/{blocked['id']}?{query}", auth=auth, expect=204)
            message_route = f"/api/session/{owner}/message/{admitted['id']}"
            OFFLINE["wait_for"](lambda: http(port, "GET", message_route, auth=auth, expect=None)[0] == 200,
                                "promoted review receipt")
            LIFECYCLE["wait_idle"](port, auth, owner, OFFLINE)
            archive = rpc("submitReview", decision)
            assert archive["latestRevision"] == 2 and archive["revisions"][0]["status"] == "approved"
            assert archive["revisions"][0]["decisionID"] == admitted["id"]
            assert user_message(archive["revisions"][0])["text"] == (
                f"I approve building version 1 of “Revised mockup” as shown. [Open mockup](/api/experimental/artifacts/{aid}/view/)"
            )

            two_devices = tool("LOSS_TWO_DEVICES_CREATE", "opencode_artifact_create",
                               {"title": "Two devices", "files": FILES})["unboundArtifact"]["id"]
            tool("LOSS_TWO_DEVICES_REQUEST", "artifact_request_review", {"id": two_devices, "options": [
                {"label": "Scenic", "path": "index.html"}, {"label": "Compact", "path": "alternate.html"},
            ]})
            key = {"artifactID": two_devices}
            updated = rpc("getReview", key)["revisions"][0]["serverUpdatedTime"]
            scenic = {**key, "revision": 1, "updated": updated, "kind": "approve", "choice": "Scenic"}
            fault = rpc("submitReview", scenic, fail="review_unconfirmed")
            assert fault["message"] == "fixture lost the reply after the decision was saved"
            first_id = rpc("getReview", key)["revisions"][0]["decisionID"]
            compact = {**scenic, "choice": "Compact", "expectedDecisionID": first_id}
            current = rpc("submitReview", compact)["revisions"][0]
            compact_route = f"/api/session/{owner}/message/{current['decisionID']}"
            OFFLINE["wait_for"](lambda: http(port, "GET", compact_route, auth=auth, expect=None)[0] == 200,
                                "second device's native receipt")
            http(port, "POST", "/api/location/reload", auth=auth, expect=204)
            LIFECYCLE["wait_for_plugin"](port, auth, project, OFFLINE, present=True)
            retry = rpc("submitReview", scenic)
            assert retry["revisions"] == [current]
            assert retry["receipt"] == {
                "revision": 1, "updated": updated, "kind": "approve", "choice": "Scenic",
                "messageID": first_id, "superseded": True,
            }
            assert "receipt" not in rpc("getReview", key)
            rpc("submitReview", {**scenic, "expectedDecisionID": "msg_unrelated"}, fail="review_not_admitted")
            rows = LIFECYCLE["wait_idle"](port, auth, owner, OFFLINE)
            assert [row["id"] for row in rows if row.get("metadata", {}).get("unbound.owner")
                    and f"/{two_devices}/view/" in row.get("text", "")] == [first_id, current["decisionID"]]
            return

        comments = {"title": title + " · v1", "publication": aid,
                    "notes": [{"text": "Less dense", "part": {"path": "alternate.html"}}]}
        text = f"My comments on the artifact “Checkout mockup · v1” ({aid}):\n\n1. Checkout in alternate.html: Less dense"
        change = {**ident, "revision": 1, "updated": record["serverUpdatedTime"], "kind": "changes",
                  "expectedDecisionID": approved["decisionID"], "feedback": {
                      "text": text, "metadata": {"unbound.comments": comments, "unbound.owner": False, "ignored": True},
                  }}
        changed = rpc("submitReview", change)["revisions"][0]
        assert changed["status"] == "changes" and changed["decisionID"] != approved["decisionID"]
        feedback_message = user_message(changed)
        assert feedback_message["text"] == text
        assert feedback_message["metadata"] == {"unbound.comments": comments, "unbound.owner": True}

        update = tool(prefix + "_UPDATE", "opencode_artifact_update", {"id": aid, "files": FILES})["unboundArtifact"]
        assert update["revision"] == 2
        archived = rpc("getReview", ident)
        assert archived["latestRevision"] == 2 and archived["revisions"] == [changed]
        current = LIFECYCLE["rpc_call"](port, auth, project, "listRevisions", ident)["lastKnownServerUpdatedTime"]
        historical = rpc("submitReview", approve)
        assert historical["revisions"] == [changed]
        assert historical["receipt"]["messageID"] == approved["decisionID"] and historical["receipt"]["superseded"]
        rpc("submitReview", {**approve, "revision": 2, "updated": current}, fail="review_not_admitted")
        moveable = {**change, "expectedDecisionID": changed["decisionID"], "feedback": {
            "text": text.replace("Less dense", "More space above the headline"),
            "metadata": {"unbound.comments": {**comments, "notes": [
                {"text": "More space above the headline", "part": {"path": "alternate.html"}},
            ]}},
        }}
        assert rpc("submitReview", moveable, fail="review_not_admitted") == {
            "_tag": "RpcError", "type": "review_not_admitted",
            "message": "This mockup review is stale. Open the current version.", "data": {},
        }
        rpc("submitReview", {**moveable, "expectedDecisionID": approved["decisionID"]}, fail="review_not_admitted")
        assert rpc("getReview", ident) == archived
        tool(prefix + "_REQUEST_AGAIN", "artifact_request_review", {"id": aid, "options": OPTIONS})
        reviews = rpc("getReview", ident)
        assert reviews["latestRevision"] == 2 and reviews["revisions"][1]["status"] == "pending"
        # The Make preview can send a decision before the model asks its
        # stock question. When it arrives late the author must not get stuck.
        v2 = reviews["revisions"][1]
        early = rpc("submitReview", {**approve, "revision": 2, "updated": v2["serverUpdatedTime"]})["revisions"][1]
        assert early["status"] == "approved" and not waiting_forms()
        late = tool(prefix + "_LATE_QUESTION", "question", native_question(v2["question"]), observe=True)
        assert late == "error" and not waiting_forms(), late
        assert user_message(early)["text"] == (
            f"I approve building version 2 of “Checkout mockup” using “Alternate” (alternate.html) as shown."
            f" [Open mockup](/api/experimental/artifacts/{aid}/view/)"
        )
        retargeted = tool(prefix + "_OTHER_UPDATE", "opencode_artifact_update", {"id": aid, "files": FILES},
                          sid=other)["unboundArtifact"]
        assert retargeted["revision"] == 3
        rejected = tool(prefix + "_OTHER_REVIEW", "artifact_request_review", {"id": aid}, sid=other, observe=True)
        assert rejected == "error", rejected

        def typed_review(case, *, named=False, extra=False, text="LoOkS good!", owner_mark=True, accepted=False):
            sid = session("Typed mockup " + case)
            published = tool(case + "_CREATE", "opencode_artifact_create",
                             {"title": "Typed mockup " + case, "files": FILES}, sid=sid)["unboundArtifact"]
            request = {"id": published["id"], **({"options": OPTIONS} if named else {})}
            tool(case + "_REVIEW", "artifact_request_review", request, sid=sid)
            key = {"artifactID": published["id"]}
            pending = rpc("getReview", key)["revisions"][0]
            route = f"/api/session/{sid}/form"
            model.queue(case + "_QUESTION", "question", native_question(pending["question"], named))
            LIFECYCLE["send_prompt"](port, auth, sid, case + "_QUESTION")
            question, = OFFLINE["wait_for"](lambda: http(port, "GET", route, auth=auth)[1]["data"], "typed review form")
            if extra:
                http(port, "POST", route, {"title": "Another decision", "fields": [
                    {"key": "continue", "type": "boolean", "title": "Continue?"}
                ]}, auth=auth, expect=200)
            message_id = "msg_" + secrets.token_hex(16)
            status, receipt = http(port, "POST", f"/api/session/{sid}/prompt", {
                "id": message_id, "text": text, "metadata": {"unbound.owner": True} if owner_mark else {},
            }, auth=auth, expect=None)
            assert status in (200, 202) and receipt["data"]["id"] == message_id, (status, receipt)
            # Match the Apple composer: dismiss the question immediately after
            # confirming the native prompt, without changing the submitted text.
            close_query = urlencode({
                "message": "The user left this question open and wrote a message instead. Their message follows.",
            })
            status, result = http(port, "DELETE", f"{route}/{question['id']}?{close_query}", auth=auth, expect=None)
            assert status in (204, 409), (status, result)

            def delivered():
                status, result = http(port, "GET", f"/api/session/{sid}/message/{message_id}", auth=auth, expect=None)
                return result["data"] if status == 200 else None

            message = OFFLINE["wait_for"](delivered, "typed native message to reach the conversation", seconds=8)
            assert (message.get("metadata", {}).get("unbound.owner") is True) == owner_mark
            assert message["type"] == "user" and message["text"] == text
            if accepted:
                def approved_by_typing():
                    row = rpc("getReview", key)["revisions"][0]
                    return row if row["status"] == "approved" else None

                settled = OFFLINE["wait_for"](approved_by_typing, "typed review to settle", seconds=4)
                duplicate = rpc("submitReview", {
                    **key, "revision": 1, "updated": pending["serverUpdatedTime"], "kind": "approve",
                })["revisions"][0]
                assert duplicate == settled and settled["decisionID"] == message_id
            rows = LIFECYCLE["wait_idle"](port, auth, sid, OFFLINE)
            assert [row["id"] for row in rows if row.get("metadata", {}).get("unbound.owner")] == (
                [message_id] if owner_mark else []
            )
            return rpc("getReview", key)["revisions"][0], message_id

        typed, message_id = typed_review("MATCH_TYPED", accepted=True)
        assert typed["status"] == "approved" and typed["decisionID"] == message_id
        for case, control in (("AMBIGUOUS_TYPED", {"extra": True}), ("NAMED_TYPED", {"named": True}),
                              ("QUESTION_TYPED", {"text": "Looks good?"}), ("UNMARKED_TYPED", {"owner_mark": False})):
            untouched, _ = typed_review(case, **control)
            assert untouched["status"] == "pending" and "decisionID" not in untouched


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--opencode", required=True, type=Path)
    parser.add_argument("--scratch-dir", required=True, type=Path)
    parser.add_argument("--tarball-out", required=True, type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    binary = args.opencode.resolve(strict=True)
    if sys.platform == "darwin":
        binary = LIFECYCLE["checked_binary"](binary)
        assert LIFECYCLE["release_version"](binary) == "2.6.7"
    else:
        with binary.open("rb") as f:
            assert hashlib.file_digest(f, "sha256").hexdigest() == LINUX_267, "Not the verified stock 2.6.7 Linux release"
    with tempfile.TemporaryDirectory(dir=args.scratch_dir, prefix="mockup-stock.") as raw, OFFLINE["Models"]() as model:
        root = Path(raw).resolve()
        tarball = root / f"unbound-opencode-artifacts-{LIFECYCLE['PKG_VERSION']}.tgz"
        integrity = LIFECYCLE["build_and_verify_tarball"](HERE, tarball)
        repeat = root / "rebuild.tgz"
        assert LIFECYCLE["build_and_verify_tarball"](HERE, repeat) == integrity
        assert repeat.read_bytes() == tarball.read_bytes()
        worker = threading.Thread(target=model.serve_forever, daemon=True)
        worker.start()
        try:
            cases(binary, root / "direct", model, tarball, integrity)
            cases(binary, root / "lost", model, tarball, integrity, drop_native_receipt=True)
            with args.tarball_out.open("xb") as out:
                out.write(tarball.read_bytes())
        except Exception:
            for log in root.glob("*/server.log"):
                (args.scratch_dir / f"{log.parent.name}-review-failure.log").write_bytes(log.read_bytes())
            raise
        finally:
            model.shutdown()
            worker.join(timeout=5)
    print("PASS: mockup approval, bounded typed approval, early/late question closure, pinned changes, "
          "definitely unsent refusal, and durable retries after a version or decision change.")
    print(f"{args.tarball_out}: sha512-{integrity} ({args.tarball_out.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
