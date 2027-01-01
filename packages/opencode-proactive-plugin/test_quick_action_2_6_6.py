#!/usr/bin/env python3
"""Isolated native OpenCode 2.6.6 quick-action context proof."""
import argparse
import hashlib
import json
import secrets
import tempfile
import threading
from pathlib import Path
from urllib.parse import urlencode

import test_proactive_prototype_2_6_6 as stock

MARKER = "unbound.quickAction"
SIDEBAR = {"unbound.sidebar": {"icon": "number", "color": "gray", "order": 0}}
HINT = "A button is never filler"
FEW = "The owner wants few suggestions"
PREFERENCE = "Compare the cobalt swatches under indirect sunlight."
REPLY = '<quick_action kind="chat" label="Show the cobalt swatches">Show the cobalt swatches</quick_action>'
CHOICE_PROMPT = "Offer a concrete action, a deferral and a task for review."
CHOICE_REPLY = (
    'We can compare both swatches now, defer, or review a lighting test.\n\n'
    '<quick_action kind="chat" label="Compare both swatches">Compare both swatches</quick_action>\n'
    '<quick_action kind="chat" label="Leave them for later">Leave them for later</quick_action>\n'
    '<quick_action kind="task" label="Review a lighting test">Plan a swatch test under two light sources.</quick_action>'
)


def plain(content):
    if isinstance(content, str):
        return content
    return "\n".join(part.get("text", "") for part in content)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--opencode", required=True, type=Path)
    args = parser.parse_args()
    binary = args.opencode.resolve()
    with binary.open("rb") as stream:
        stock.require(hashlib.file_digest(stream, "sha256").hexdigest() == stock.EXPECTED_SHA256, "Unexpected engine hash")

    requests = []
    request_lock = threading.Lock()

    def fake_model(body, headers):
        req = {
            "sid": headers.get("x-opencode-session-id"),
            "stream": body.get("stream") is True,
            "system": "\n".join(plain(m["content"]) for m in body["messages"] if m["role"] in ("system", "developer")),
            "user": [plain(m["content"]) for m in body["messages"] if m["role"] == "user"],
            "wire": json.dumps(body),
        }
        with request_lock:
            requests.append(req)
        if CHOICE_PROMPT in req["user"] and "quick_action lines" in req["system"] and 'Use kind="task"' in req["system"]:
            return CHOICE_REPLY
        if HINT in req["system"] and req["user"].count(PREFERENCE) >= 2:
            return "We can compare them.\n\n" + REPLY
        return "Fixture reply."

    with tempfile.TemporaryDirectory(prefix="native-quick-action-") as tmp_dir:
        tmp = Path(tmp_dir)
        for rel in ("home/.xdg-data", "home/.config/opencode", "home/.xdg-state", "home/.xdg-cache"):
            (tmp / rel).mkdir(parents=True)
        project = tmp / "workspace"
        stock.init_git_repo(project)
        query = urlencode({"location[directory]": str(project)})
        archive = tmp / "unbound-proactive-quick-action.tgz"
        stock.build_and_verify_tarball(stock.PLUGIN_DIR, archive)

        with stock.start_mock_llm(turn_response=fake_model) as (model_port, _, _):
            config = stock.base_config(model_port, ["file:" + str(archive)])
            config["permission"] = "deny"
            stock.write_commented_config(tmp / "home/.config/opencode/opencode.jsonc", config)
            port = stock.free_port()
            proc, auth = stock.spawn_opencode(binary, tmp, project, port, model_port, secrets.token_urlsafe(16))

            def api(method, path, **kwargs):
                return stock.http_req(port, method, path, auth=auth, **kwargs)[1]

            def create(title, metadata=None, parent=None):
                body = {"location": {"directory": str(project)}, "model": {"providerID": "cloud", "id": "frontier"}}
                if title is not None:
                    body["title"] = title
                if metadata is not None:
                    body["metadata"] = metadata
                if parent is not None:
                    body["parentID"] = parent
                return api("POST", f"/api/session?{query}", body=body)["data"]

            def wait(sid):
                api("POST", f"/api/experimental/session/{sid}/wait", expect=204)

            def prompt(sid, text, *, mark=False, route="prompt", proactive=False):
                body = {"id": "msg_" + secrets.token_hex(16), "text": text}
                if mark:
                    body["metadata"] = {MARKER: True}
                    if proactive:
                        body["metadata"]["unbound.moreProactive"] = True
                if route == "synthetic":
                    body["description"] = "Fixture automation"
                    body["resume"] = True
                api("POST", f"/api/session/{sid}/{route}", body=body)
                wait(sid)

            def matching(sid, text):
                with request_lock:
                    return [req for req in requests if req["sid"] == sid and text in req["user"] and req["stream"]]

            def expect_request(sid, text, hinted):
                matches = matching(sid, text)
                stock.require(matches, f"No primary provider request for {text!r}")
                count = sum(HINT in req["system"] for req in matches)
                stock.require(count == int(hinted), f"Expected {int(hinted)} hinted requests for {text!r}, got {count}")
                stock.require(all(MARKER not in req["wire"] for req in matches), "Private client metadata reached provider")
                return matches

            try:
                stock.wait_plugin_active(port, auth, project)
                a = create("Swatch room", SIDEBAR)["id"]
                b = create("Material room", SIDEBAR)["id"]
                unrelated = create("Unrelated session")["id"]
                child = create("Worker", SIDEBAR, a)
                stock.require(child["parentID"] == a, "Fixture did not create a native child")
                prompt(a, PREFERENCE)
                expect_request(a, PREFERENCE, False)
                prompt(a, PREFERENCE)
                expect_request(a, PREFERENCE, False)
                final = "Can you suggest a next step?"
                with request_lock:
                    before = len(requests)
                prompt(a, final, mark=True)
                with request_lock:
                    stock.require(len(requests) == before + 1, "The marked turn must call the provider exactly once")
                good = expect_request(a, final, True)
                stock.require(len(good) == 1 and good[0]["user"].count(PREFERENCE) == 2, "Expected one generation to see the two repeated preferences")
                messages = api("GET", f"/api/session/{a}/message?limit=30")
                transcript = json.dumps(messages)
                stock.require(REPLY in transcript.replace('\\"', '"'), "Assistant's proposal text missing from native messages")
                stock.require("tool-call" not in transcript and "tool-result" not in transcript, "Unexpected tool invocation")

                stock.require(FEW in good[0]["system"], "The wish for few suggestions is missing")
                prompt(a, CHOICE_PROMPT, mark=True, proactive=True)
                choice = expect_request(a, CHOICE_PROMPT, True)
                stock.require(len(choice) == 1, "A three-choice offer should use one provider request")
                stock.require(FEW not in choice[0]["system"] and
                              "unbound.moreProactive" not in choice[0]["wire"], "Preference did not affect this turn only")
                messages = api("GET", f"/api/session/{a}/message?limit=5")["data"]
                stock.require(any(part.get("text") == CHOICE_REPLY for row in messages if row["type"] == "assistant"
                                  for part in row.get("content", [])), "The mixed chat and review choices did not persist as one reply")
                stock.require(not any(part.get("type") == "tool" for row in messages if row["type"] == "assistant"
                                      for part in row.get("content", [])), "Offering choices invoked a tool")

                other = "What should I try here?"
                prompt(b, other, mark=True)
                isolated = expect_request(b, other, True)
                stock.require(all(PREFERENCE not in req["wire"] for req in isolated), "Conversation context leaked between channels in the same directory")
                prompt(child["id"], "Worker prompt", mark=True)
                expect_request(child["id"], "Worker prompt", False)
                prompt(unrelated, "CLI prompt", mark=True)
                expect_request(unrelated, "CLI prompt", False)

                archived = create("Archived channel", SIDEBAR)["id"]
                api("PATCH", f"/api/session/{archived}", body={"archived": True}, expect=204)
                stock.require(api("GET", f"/api/session/{archived}")["data"]["time"].get("archived") is not None,
                              "Fixture did not archive the channel")
                prompt(archived, "Archived channel prompt", mark=True)
                expect_request(archived, "Archived channel prompt", False)

                fork = api("POST", f"/api/session/{a}/fork", body={})["data"]
                stock.require(fork.get("fork") and fork["metadata"].get("unbound.sidebar"), "Fixture did not produce a fork with copied sidebar metadata")
                prompt(fork["id"], "Fork prompt", mark=True)
                expect_request(fork["id"], "Fork prompt", False)

                api("POST", f"/api/session/{a}/generate", body={"prompt": "Auxiliary generation"})
                prompt(a, "Worker report", route="synthetic")
                stock.require(FEW not in expect_request(a, "Worker report", True)[0]["system"], "A worker's report must follow the owner's newest message")
                api("POST", f"/api/session/{a}/prompt", body={"id": "msg_" + secrets.token_hex(16), "text": "Another agent", "metadata": {"unbound.from": {"kind": "agent"}}})
                wait(a)
                expect_request(a, "Another agent", True)
                prompt(unrelated, "Report outside a channel", route="synthetic")
                expect_request(unrelated, "Report outside a channel", False)
                api("POST", f"/api/session/{a}/compact", body={"id": "msg_" + secrets.token_hex(16)})
                wait(a)
                prompt(a, "Report after compaction", route="synthetic")
                expect_request(a, "Report after compaction", True)
                prompt(a, "Unmarked new user turn")
                expect_request(a, "Unmarked new user turn", False)
                prompt(a, "Report after an unmarked turn", route="synthetic")
                expect_request(a, "Report after an unmarked turn", False)
                untitled = create(None, SIDEBAR)["id"]
                prompt(untitled, "Untitled channel prompt", mark=True)
                expect_request(untitled, "Untitled channel prompt", True)

                def title_requests():
                    with request_lock:
                        return [req for req in requests if req["sid"] == untitled and any("Reply with only the title." in message for message in req["user"])]

                title = stock.wait_for(title_requests, timeout=10, desc="native title request")
                stock.require(all(HINT not in req["system"] for req in title), "Title request received hint")
                with request_lock:
                    unexpected = [req for req in requests if HINT in req["system"] and req["sid"] not in (a, b, untitled)]
                    auxiliary = [req for req in requests if any("Auxiliary generation" in message for message in req["user"])]
                stock.require(not unexpected and auxiliary and all(HINT not in req["system"] for req in auxiliary), "Auxiliary generation got the quick-action instruction")
                print("PASS: one native generation; two prior preferences; sidebar/turn opt-in; worker reports and other agents; child, fork, archived, unrelated and auxiliary exclusions; title request and post-compaction turn; channel isolation; no tool invocation")
            finally:
                stock.stop_opencode(proc)


if __name__ == "__main__":
    main()
