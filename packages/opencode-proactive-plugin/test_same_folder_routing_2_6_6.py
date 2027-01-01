#!/usr/bin/env python3
"""Offline stock 2.6.6 regression for proactive checks with two channels in one folder."""

import argparse
import hashlib
import json
import secrets
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path
from urllib.parse import urlencode

from test_proactive_prototype_2_6_6 import (
    EXPECTED_SHA256, EXPECTED_VERSION, PLUGIN_DIR, base_config, build_and_verify_tarball,
    free_port, http_req, init_git_repo, rpc, spawn_opencode, start_mock_llm, stop_opencode,
    wait_for, wait_plugin_active, write_commented_config,
)


FORM_A = "Selected channel decision"
FORM_B = "Other channel decision"
NEW_FORM = "New decision only in the other channel"
PATCH_FILE = "shared-folder-change.txt"
AUTOMATION = "/api/experimental/automation"
CODE = "await tools.unbound_proactive_check({}); return null;"


class Checks:
    def __init__(self):
        self.failures = []

    def check(self, condition, message):
        if not condition:
            self.failures.append(message)

    def equal(self, actual, expected, message):
        self.check(actual == expected, f"{message}. Expected {expected!r}, got {actual!r}.")


@contextmanager
def fixture(binary, *, recap_response=None, brief_tasks=None, seed_activity=True):
    with tempfile.TemporaryDirectory(prefix="proactive-route-") as root, start_mock_llm(
        recap_response=recap_response, brief_tasks=brief_tasks
    ) as (model_port, hits, lock):
        workspace = Path(root)
        project = workspace / "shared-project"
        init_git_repo(project)
        archive = workspace / f"unbound-opencode-proactive-{json.loads((Path(__file__).resolve().parent / 'package.json').read_text())['version']}.tgz"
        build_and_verify_tarball(PLUGIN_DIR, archive)
        config = workspace / "home/.config/opencode/opencode.jsonc"
        write_commented_config(config, base_config(model_port, [f"file:{archive}"]))
        port = free_port()
        proc, auth = spawn_opencode(binary, workspace, project, port, model_port, secrets.token_urlsafe(16))
        try:
            wait_plugin_active(port, auth, project)
            location = urlencode({"location[directory]": str(project.resolve())})

            def native(method, path, body=None, *, expected_status=200, project_scope=None, **query):
                suffix = f"&{urlencode(query)}" if query else ""
                target = location if project_scope is None else urlencode({"location[directory]": str(project_scope.resolve())})
                _, response = http_req(port, method, f"{path}?{target}{suffix}", body, auth=auth, expect=expected_status)
                return response["data"] if expected_status == 200 else response

            def plugin(method, *, project_scope=None, **data):
                return rpc(port, auth, project if project_scope is None else project_scope, method, data)[1]["output"]

            def create_channel(title, provider, model):
                return native("POST", "/api/session", {
                    "title": title,
                    "location": {"directory": str(project.resolve())},
                    "metadata": {"unbound": {"channel": True}},
                    "model": {"providerID": provider, "id": model},
                })["id"]

            def create_form(channel, title):
                native("POST", f"/api/session/{channel}/form", {
                    "title": title,
                    "fields": [{"key": "answer", "type": "string"}],
                })

            def model_calls():
                with lock:
                    return len(hits)

            selected = create_channel("Selected Channel", "local", "muse")
            time.sleep(0.05)
            other = create_channel("Newer Channel", "cloud", "frontier")
            if seed_activity:
                create_form(selected, FORM_A)
                create_form(other, FORM_B)
                (project / PATCH_FILE).write_text("A synthetic uncommitted file.\n")
            yield native, plugin, create_form, model_calls, selected, other
        finally:
            stop_opencode(proc)


def vcs_cards(response):
    return [
        card for card in response["suggestions"]
        if card["status"] == "open" and card["sourceKind"] == "vcs_dirty" and PATCH_FILE in card["evidence"]
    ]


def check_cards(checks, response, target, label):
    cards = vcs_cards(response)
    checks.equal([card["channelID"] for card in cards], [target], label)
    return {card["id"] for card in cards}


def check_decisions(checks, overview, expected, label):
    actual = {
        (item["channelID"], item["detail"]) for item in overview["morningBrief"]
        if item["kind"] == "needs_decision"
    }
    checks.equal(actual, set(expected), label)


def check_everything(checks, plugin, selected, other, selected_cards, other_cards):
    everything = plugin("getOverview")
    cards = vcs_cards(everything)
    checks.check(bool(selected_cards and other_cards and selected_cards.isdisjoint(other_cards)),
                 "Same-folder channels have distinct suggestion card IDs")
    checks.equal({card["channelID"] for card in cards}, {selected, other},
                 "Everything aggregates both same-folder channel destinations")
    checks.equal({card["id"] for card in cards}, selected_cards | other_cards,
                 "Everything contains the cards from both scoped views")
    check_decisions(checks, everything, [(selected, FORM_A), (other, FORM_B)],
                    "Everything aggregates both channels' native decision evidence")


def check_refresh(binary, checks):
    with fixture(binary) as (_, plugin, create_form, model_calls, selected, other):
        def overview(channel):
            return plugin("getOverview", channelID=channel)

        def refresh(channel):
            return plugin("refreshSuggestions", channelID=channel, synthesize=False)

        before_selected, before_other = overview(selected), overview(other)
        checks.check(before_selected["stateHash"] != before_other["stateHash"],
                     "Each same-folder channel has its own state hash")

        first_selected = refresh(selected)
        checks.equal(first_selected["changed"], True, "Selected channel runs its first check")
        check_cards(checks, first_selected, selected, "Refresh response targets the selected session")
        after_selected, after_other = overview(selected), overview(other)
        selected_cards = check_cards(checks, after_selected, selected, "Selected channel owns its suggestion")
        checks.equal(vcs_cards(after_other), [], "Refreshing the selected channel never writes a card to the other channel")
        checks.equal(after_other["lastCheckedAt"], before_other["lastCheckedAt"],
                     "Refreshing the selected channel does not advance the other channel check clock")
        check_decisions(checks, after_selected, [(selected, FORM_A)], "Selected overview contains only selected evidence")
        check_decisions(checks, after_other, [(other, FORM_B)], "Other overview excludes selected evidence")

        checks.equal(refresh(selected)["changed"], False, "Unchanged selected channel short-circuits")
        first_other = refresh(other)
        checks.equal(first_other["changed"], True, "Other channel can check independently after the selected channel")
        check_cards(checks, first_other, other, "Other refresh response targets its own session")
        other_cards = check_cards(checks, overview(other), other, "Other channel owns its own suggestion")
        checks.equal(refresh(other)["changed"], False, "Unchanged other channel short-circuits")
        check_everything(checks, plugin, selected, other, selected_cards, other_cards)

        current_selected, current_other = overview(selected), overview(other)
        create_form(other, NEW_FORM)
        checks.check(overview(other)["stateHash"] != current_other["stateHash"],
                     "A new decision invalidates its own channel hash")
        checks.equal(overview(selected)["stateHash"], current_selected["stateHash"],
                     "An unrelated decision does not invalidate the selected channel hash")
        checks.equal(refresh(selected)["changed"], False, "An unrelated decision never reopens the selected channel check")
        checks.equal(refresh(other)["changed"], True, "New evidence reopens its own channel check")
        check_decisions(checks, overview(selected), [(selected, FORM_A)], "Other-channel evidence stays out of selected view")
        check_decisions(checks, overview(other), [(other, FORM_B), (other, NEW_FORM)], "New evidence stays in its own view")
        checks.equal(model_calls(), 0, "Deterministic refresh makes zero requests even to the local model tripwire")


def check_suggestion_copy_and_scope(binary, checks):
    todo_title = "Add parser edge-case coverage"
    task_title = "Repair the parser"
    child_question = "Keep the legacy parsing behavior?"
    distinct_title = "Document the rollout plan"
    pause_synthesis = False
    synthesis_started = threading.Event()
    synthesis_resume = threading.Event()
    mock_tasks = [
        {"title": f"  rEvIeW   EDITS TO  {PATCH_FILE.upper()}!  ", "evidence": "The working tree has changes."},
        {"title": f"Answer: {child_question}", "evidence": "A native form is pending."},
        {"title": distinct_title, "detail": "Outline the deployment steps.", "evidence": "Rollout details need review.",
         "steps": ["1. Confirm the rollout audience.", False, "Confirm the rollout audience.", "", "• Document the sequence."],
         "actionPrompt": "Document the rollout plan."},
        {"title": "  Document the   Rollout Plan! ", "evidence": "The same idea with different punctuation and spacing."},
    ]
    def brief_tasks():
        if pause_synthesis:
            synthesis_started.set()
            if not synthesis_resume.wait(timeout=12):
                raise AssertionError("Fixture synthesis did not resume")
        return mock_tasks

    with fixture(binary, brief_tasks=brief_tasks) as (native, plugin, create_form, _, selected, other):
        template = native("GET", f"/api/session/{selected}")
        child = f"ses_{secrets.token_hex(13)}"
        checklist_child = f"ses_{secrets.token_hex(13)}"
        timestamp = time.time_ns() // 1_000_000
        native("POST", "/api/experimental/session/import", {
            "info": {**template, "id": child, "parentID": selected, "title": task_title},
            "messages": [{"id": f"msg_{secrets.token_hex(16)}", "type": "idle", "outcome": "interrupted",
                          "time": {"created": timestamp}}],
        })
        native("POST", "/api/experimental/session/import", {
            "info": {**template, "id": checklist_child, "parentID": selected, "title": "Parser checklist"},
            "messages": [{
                "id": f"msg_{secrets.token_hex(16)}", "type": "assistant", "agent": "build",
                "model": {"providerID": "local", "id": "muse"},
                "time": {"created": timestamp, "completed": timestamp},
                "content": [{"id": "fixture-checklist", "type": "tool", "name": "todowrite", "executed": True,
                             "time": {"created": timestamp, "completed": timestamp},
                             "state": {"status": "completed", "input": {"todos": [
                                 {"content": todo_title, "status": "in_progress"},
                             ]}, "content": [{"type": "text", "text": "Checklist updated."}]}}],
            }],
        })
        create_form(child, child_question)
        result = plugin("refreshSuggestions", channelID=selected, synthesize=True)
        directory = result["directory"]
        by_source = {card["sourceKind"]: card for card in result["suggestions"]}
        vcs = by_source["vcs_dirty"]
        expected_id = "sug_" + hashlib.sha256(f"{directory}:{selected}:vcs:{PATCH_FILE}".encode()).hexdigest()[:20]
        checks.equal(vcs["id"], expected_id, "The one-file suggestion keeps its deterministic ID")
        checks.equal(vcs["title"], f"Review edits to {PATCH_FILE}", "One-file suggestion names the file")
        checks.equal(vcs["actionPrompt"],
                     f"Review the current uncommitted workspace changes ({PATCH_FILE}). Check for bugs, missing tests, or unintended edits and report findings.",
                     "Display copy does not change the working-tree action prompt")
        checks.equal(vcs["evidence"], f"Uncommitted edits in {PATCH_FILE}.", "Git evidence explains why the card is here")
        checks.equal(by_source["todo_item"]["evidence"], "This checklist item is in progress.",
                     "Checklist evidence uses the user-visible status")
        checks.check("already completed" in by_source["todo_item"]["steps"][0], "Checklist steps reflect work already in progress")
        checks.equal(by_source["task_outcome"]["evidence"], "The task stopped before it finished.",
                     "Task evidence explains the interruption without an internal ID")
        checks.check(child in by_source["task_outcome"]["actionPrompt"], "Task action still identifies the native session")
        checks.check("recorded errors" in by_source["task_outcome"]["steps"][0], "Task steps point to its actual recorded output")
        decision = next(row for row in result["morningBrief"] if row["detail"] == child_question)
        checks.equal(decision["title"], "Decision needed", "Decision row has a readable label")
        checks.equal(decision["channelTitle"], "Selected Channel", "Child decision row shows the owning root name")
        checks.equal(decision["sessionID"], child, "Decision still links to its own native session")

        def model_titles(response):
            return [card["title"] for card in response["suggestions"] if card["sourceKind"] == "model_proposal"]

        checks.equal(model_titles(result), [distinct_title],
                     "Synthesis keeps novel VCS work while skipping native actions and same-batch duplicates")
        generated = by_source["model_proposal"]
        checks.equal(generated["steps"], ["Confirm the rollout audience.", "Document the sequence."],
                     "Generated steps normalize plain text without including non-string or duplicate entries")
        create_form(other, "Decision outside the model proposal's channel")
        checks.equal(model_titles(plugin("getOverview", channelID=selected)), [distinct_title],
                     "Unrelated same-folder channel activity leaves a current proposal visible")
        create_form(selected, "New decision in the proposal's channel")
        checks.equal(model_titles(plugin("getOverview", channelID=selected)), [],
                     "A model proposal disappears after its own evidence changes")
        try:
            plugin("startSuggestion", cardID=generated["id"])
        except AssertionError as error:
            checks.check("got 500" in str(error), f"Stock RPC rejects stale model work: {error}")
            native("GET", f"/api/session/{generated['childSessionID']}", expected_status=404)
        else:
            checks.check(False, "Starting stale model work must fail")

        resynthesized = plugin("refreshSuggestions", channelID=selected, synthesize=True)
        new_generated = next(card for card in resynthesized["suggestions"] if card["sourceKind"] == "model_proposal")
        checks.equal(new_generated["id"], generated["id"], "Regenerating the same proposal preserves its ID")
        checks.equal(new_generated["actionPrompt"], generated["actionPrompt"], "The regenerated fixture prompt is unchanged")

        skill_input = {"channelID": selected, "title": distinct_title, "detail": "User-requested follow-up.",
                       "evidence": "The user requested a follow-up.", "actionPrompt": "Review the rollout with the user.",
                       "steps": ["- Gather feedback.", "1. Confirm the next step.", "   "],
                       "sourceKind": "model_proposal"}
        automation = native("POST", AUTOMATION, {
            "sessionID": selected, "name": "Propose a fixture task through the skill",
            "trigger": {"type": "at", "at": "in 1 second"},
            "action": {"type": "code", "code":
                       f"await tools.unbound_proactive_propose_task({json.dumps(skill_input)}); return null;"},
        })
        wait_for(lambda: next((row for row in native("GET", AUTOMATION, sessionID=selected)
                              if row["id"] == automation["id"] and row.get("lastOutcome") == "fired"), None),
                 timeout=22.0, desc="skill proposal automation")
        by_title = [card for card in plugin("getOverview", channelID=selected)["suggestions"]
                    if card["title"] == distinct_title]
        checks.equal({card["sourceKind"] for card in by_title}, {"proposal", "model_proposal"},
                     "A user-triggered skill proposal stays separate from generated model work")
        checks.equal(len({card["id"] for card in by_title}), 2, "Skill and model proposals keep distinct stable IDs")
        skill_card = next(card for card in by_title if card["sourceKind"] == "proposal")
        checks.equal(skill_card["steps"], ["Gather feedback.", "Confirm the next step."], "Skill proposals preserve their concrete steps")

        (Path(directory) / "another-file.txt").write_text("A second synthetic change.\n")
        multiple = plugin("refreshSuggestions", channelID=selected, synthesize=False)
        multi_vcs = next(card for card in multiple["suggestions"] if card["sourceKind"] == "vcs_dirty")
        checks.equal(multi_vcs["title"], "Review edits across 2 files", "Multiple-file suggestion uses natural plural copy")
        checks.check("another-file.txt" in multi_vcs["evidence"] and PATCH_FILE in multi_vcs["evidence"],
                     "Evidence names the modified files")
        checks.equal([card["sourceKind"] for card in multiple["suggestions"] if card["title"] == distinct_title],
                     ["proposal"], "Changing the working-tree evidence does not expire a user-triggered skill proposal")

        pause_synthesis = True
        with ThreadPoolExecutor(max_workers=1) as executor:
            pending = executor.submit(plugin, "refreshSuggestions", channelID=selected, synthesize=True, force=True)
            try:
                checks.check(synthesis_started.wait(timeout=8), "Model proposal generation paused on its original snapshot")
                create_form(selected, "Decision that arrived during model proposal generation")
            finally:
                synthesis_resume.set()
            drifted = pending.result(timeout=10)
        checks.equal(model_titles(drifted), [], "A model proposal that becomes stale during generation is never returned")
        checks.equal(model_titles(plugin("getOverview", channelID=selected)), [],
                     "Stale work from the delayed model call is never available to start")


def check_refresh_and_copy(binary, checks):
    check_refresh(binary, checks)
    check_suggestion_copy_and_scope(binary, checks)


def check_running_steps(binary, checks):
    """A task's own open steps are never offered while it is working on them."""
    step, reply = "Match the replies", threading.Event()

    def held_reply():
        reply.wait(timeout=30)
        return []

    with fixture(binary, brief_tasks=held_reply, seed_activity=False) as (native, plugin, _, _, selected, _):
        def offered():
            cards = plugin("refreshSuggestions", channelID=selected, synthesize=False)["suggestions"]
            return [card["title"] for card in cards if card["sourceKind"] == "todo_item" and card["status"] == "open"]

        def running():
            times = native("GET", f"/api/session/{task}")["time"]
            return times.get("busy", 0) > times.get("idle", 0)

        task, now = f"ses_{secrets.token_hex(13)}", time.time_ns() // 1_000_000
        native("POST", "/api/experimental/session/import", {
            "info": {**native("GET", f"/api/session/{selected}"), "id": task, "parentID": selected, "title": "Party replies"},
            "messages": [{
                "id": f"msg_{secrets.token_hex(16)}", "type": "assistant", "agent": "build",
                "model": {"providerID": "local", "id": "muse"}, "time": {"created": now, "completed": now},
                "content": [{"id": "steps", "type": "tool", "name": "todowrite", "executed": True, "time": {"created": now, "completed": now},
                             "state": {"status": "completed", "input": {"todos": [{"content": step, "status": "pending"}]},
                                       "content": [{"type": "text", "text": "Checklist updated."}]}}],
            }],
        })
        checks.equal(len(offered()), 1, "A stopped task's open step is offered")
        try:
            native("POST", f"/api/session/{task}/prompt", {"text": "Carry on. (suggested tasks)"})
            wait_for(running, desc="the task to work")
            checks.equal(offered(), [], "Its step is not offered while it works")
        finally:
            reply.set()
        wait_for(lambda: not running(), desc="the task to stop")
        checks.equal(len(offered()), 1, "The step is offered again once the task stopped with it open")


def check_synthesis_noise(binary, checks):
    mock_tasks = []
    with fixture(binary, brief_tasks=lambda: mock_tasks, seed_activity=False) as (
        native, plugin, create_form, model_calls, selected, other
    ):
        def refresh(channel=None):
            return plugin("refreshSuggestions", channelID=channel, synthesize=True, force=True)

        def import_outcome(channel, title, outcome):
            template = native("GET", f"/api/session/{channel}")
            timestamp = time.time_ns() // 1_000_000
            native("POST", "/api/experimental/session/import", {
                "info": {**template, "id": f"ses_{secrets.token_hex(13)}", "parentID": channel,
                         "title": title, "time": {"created": timestamp, "updated": timestamp}},
                "messages": [{"id": f"msg_{secrets.token_hex(16)}", "type": "idle",
                              "outcome": outcome, "time": {"created": timestamp}}],
            })

        def proposals(response, status="open"):
            return [card for card in response["suggestions"]
                    if card["sourceKind"] == "model_proposal" and card["status"] == status]

        checks.equal(refresh(selected)["modelCalls"], 0, "Forced synthesis on an empty channel makes no model calls")
        import_outcome(selected, "Finished migration", "succeeded")
        mock_tasks[:] = [
            {"channelID": selected, "title": "Repeat the migration", "evidence": "The migration succeeded."},
            {"channelID": other, "title": "Check the indexed fixtures", "evidence": "A fixture build interrupted."},
        ]
        only_success = refresh(selected)
        checks.equal(only_success["modelCalls"], 0, "A successful task alone never invokes synthesis")
        checks.equal(proposals(only_success), [], "A completed task produces no model proposals")
        checks.check(any(row["title"] == "Finished migration" for row in only_success["morningBrief"]),
                     "The native brief still reports completed work")
        create_form(other, FORM_B)
        only_form = refresh(other)
        checks.equal(only_form["modelCalls"], 0, "A decision already visible as a form never invokes synthesis by itself")
        check_decisions(checks, only_form, [(other, FORM_B)], "The native decision remains available")
        checks.equal(model_calls(), 0, "Empty, settled, and decision-only checks make no provider requests")

        import_outcome(other, "Build fixture index", "interrupted")
        mixed = refresh()
        checks.equal(mixed["modelCalls"], 1, "Unresolved work in a mixed project can still produce a brief")
        checks.equal([(card["channelID"], card["title"]) for card in proposals(mixed)],
                     [(other, "Check the indexed fixtures")], "A mixed check omits work for its resolved-only destination")
        original = proposals(mixed)[0]
        dismissed = plugin("actOnSuggestion", channelID=other, cardID=original["id"], action="dismiss")
        checks.equal(dismissed["card"]["status"], "dismissed", "The owner can dismiss a model proposal")

        dirty_file = Path(mixed["directory"]) / PATCH_FILE
        dirty_file.write_text("Synthetic shared evidence can justify a selected-channel review.\n")
        mock_tasks[1]["title"] = " CHECK the  indexed fixtures. "
        checks.equal(proposals(refresh()), [],
                     "Shared VCS evidence never assigns a cross-channel proposal and a dismissed idea stays dismissed")

        mock_tasks[0].update(title="Check the indexed fixtures", evidence=f"Verify fixture changes in {PATCH_FILE}.")
        first_selected = refresh(selected)
        checks.equal([card["title"] for card in proposals(first_selected)], ["Check the indexed fixtures"],
                     "A dismissed title in a sibling channel does not block a novel scoped VCS idea")
        selected_card = proposals(first_selected)[0]
        snoozed = plugin("actOnSuggestion", channelID=selected, cardID=selected_card["id"],
                         action="snooze", snoozeMs=60_000)
        checks.equal(snoozed["card"]["status"], "snoozed", "The owner can snooze a model proposal")
        mock_tasks[0]["title"] = "Check the indexed fixtures!"
        checks.equal(proposals(refresh(selected)), [], "A punctuation variant cannot bypass a snooze")

        mock_tasks[0].update(title="Add an index consistency check", actionPrompt="Verify the fixture index matches its files.")
        startable = proposals(refresh(selected))[0]
        started = plugin("startSuggestion", channelID=selected, cardID=startable["id"])
        checks.equal(started["card"]["status"], "started", "A novel model proposal starts through a native task")
        mock_tasks[0]["title"] += "."
        after_start = refresh(selected)
        checks.equal(proposals(after_start), [], "A punctuation variant cannot turn a started proposal into new work")
        checks.equal([card["id"] for card in proposals(after_start, status="started")], [startable["id"]],
                     "The native Start receipt keeps its original card ID")

        mock_tasks.clear()
        no_follow_up = refresh(selected)
        checks.equal(no_follow_up["modelCalls"], 1, "The brief can be synthesized without suggesting a task")
        checks.equal(proposals(no_follow_up), [], "An explicitly empty task list is accepted")


def check_schedule(binary, checks):
    with fixture(binary) as (native, plugin, _, model_calls, selected, other):
        def overview(channel):
            return plugin("getOverview", channelID=channel)

        def messages(channel):
            return native("GET", f"/api/session/{channel}/message")

        def run_once(channel):
            created = native("POST", AUTOMATION, {
                "sessionID": channel,
                "name": "Check the schedule's bound channel",
                "trigger": {"type": "at", "at": "in 1 second"},
                "action": {"type": "code", "code": CODE},
            })
            row = wait_for(
                lambda: next((item for item in native("GET", AUTOMATION, sessionID=channel)
                              if item["id"] == created["id"] and item.get("runCount", 0) > 0), None),
                timeout=22.0,
                desc="one bound stock Code Mode check",
            )
            checks.equal(row.get("sessionID"), channel, "Native schedule stays bound to its owner session")
            checks.equal(row.get("lastOutcome"), "fired", "Native Code Mode completed successfully")
            checks.equal(row["runCount"], 1, "The one-time schedule ran exactly once")

        before_other = overview(other)
        before_messages = {channel: messages(channel) for channel in (selected, other)}
        run_once(selected)
        after_selected, after_other = overview(selected), overview(other)
        selected_cards = check_cards(checks, after_selected, selected,
                                     "Code Mode uses the bound owner session even if another root is newer")
        checks.equal(vcs_cards(after_other), [], "Selected schedule writes no cards to the other channel")
        checks.equal(after_other["lastCheckedAt"], before_other["lastCheckedAt"],
                     "Selected schedule never advances the other channel check clock")
        check_decisions(checks, after_selected, [(selected, FORM_A)], "Scheduled channel retains its own evidence")
        check_decisions(checks, after_other, [(other, FORM_B)], "Unscheduled channel excludes scheduled-channel evidence")

        run_once(other)
        other_cards = check_cards(checks, overview(other), other, "Second native schedule checks its own channel")
        check_everything(checks, plugin, selected, other, selected_cards, other_cards)
        checks.equal({channel: messages(channel) for channel in (selected, other)}, before_messages,
                     "Silent native schedules add zero chat messages")
        checks.equal(model_calls(), 0, "Native schedules make zero requests even to the local model tripwire")


def check_stale_evidence(binary, checks):
    with fixture(binary) as (native, plugin, _, model_calls, selected, other):
        initial = plugin("refreshSuggestions", channelID=selected, synthesize=True)
        project = Path(initial["directory"])
        current = vcs_cards(initial)
        checks.equal(len(current), 1, "Dirty working tree has one deterministic card")
        checks.equal(model_calls(), 1, "Only explicit synthesis calls the local model fixture")
        checks.check(any(item["kind"] == "summary" for item in initial["morningBrief"]),
                     "Current synthesized brief is visible")

        (project / PATCH_FILE).unlink()
        clean = plugin("getOverview", channelID=selected)
        checks.equal(vcs_cards(clean), [], "Passive overview hides a withdrawn VCS card")
        checks.check(not any(item["kind"] == "summary" for item in clean["morningBrief"]),
                     "Passive overview hides a synthesized brief from the old state")
        checked_clean = plugin("refreshSuggestions", channelID=selected, synthesize=False)
        checks.equal(vcs_cards(checked_clean), [], "Checking a clean tree returns no stale VCS card")
        checks.check(not any(item["kind"] == "summary" for item in checked_clean["morningBrief"]),
                     "Deterministic check does not show the old synthesized brief")
        if current:
            try:
                plugin("startSuggestion", cardID=current[0]["id"])
            except AssertionError as error:
                checks.check("got 500" in str(error), f"Stock RPC rejects stale Start: {error}")
                native("GET", f"/api/session/{current[0]['childSessionID']}", expected_status=404)
            else:
                checks.check(False, "Starting a withdrawn card must fail")

        (project / PATCH_FILE).write_text("A fresh synthetic uncommitted file.\n")
        plugin("refreshSuggestions", channelID=selected, synthesize=False)
        plugin("refreshSuggestions", channelID=other, synthesize=False)
        checks.equal({card["channelID"] for card in vcs_cards(plugin("getOverview"))}, {selected, other},
                     "Returning evidence restores both current suggestions")
        native("PATCH", f"/api/session/{selected}", {"archived": True}, expected_status=204)
        visible = plugin("getOverview")
        checks.check(not any(card["channelID"] == selected for card in visible["suggestions"]),
                     "Everything hides all cards of an archived channel")
        checks.equal({card["channelID"] for card in vcs_cards(visible)}, {other},
                     "Other root keeps its own suggestion after archival")
        checks.equal(model_calls(), 1, "Passive reads, refreshes and rejected Starts add no model calls")


def check_catch_up(binary, checks):
    generation_started = threading.Event()
    generation_resume = threading.Event()
    model_requests = []
    mode = "pause"

    def recap_response(model):
        model_requests.append(model)
        if mode == "failure":
            return 400, "Synthetic selected model failure"
        if mode == "empty":
            return 200, ""
        generation_started.set()
        if not generation_resume.wait(timeout=12):
            return 400, "Synthetic generation barrier timed out"
        return 200, "A synthesized recap of the earlier snapshot."

    with fixture(binary, recap_response=recap_response, seed_activity=False) as (
        native, plugin, _, model_calls, selected, _
    ):
        template = native("GET", f"/api/session/{selected}")
        plugin("updateSettings", expectedRevision=0, proactiveModel={"providerID": "local", "id": "muse"})

        def add_artifact(name, completed_at):
            session = f"ses_{secrets.token_hex(13)}"
            created_at = completed_at - 500
            native("POST", "/api/experimental/session/import", {
                "info": {**template, "id": session, "title": name},
                "messages": [{
                    "id": f"msg_{secrets.token_hex(16)}",
                    "type": "assistant",
                    "agent": "build",
                    "model": {"providerID": "local", "id": "muse"},
                    "content": [{
                        "type": "tool",
                        "id": f"call-{name}",
                        "name": f"fixture_artifact_{name}",
                        "executed": True,
                        "state": {"status": "completed", "input": {},
                                  "content": [{"type": "text", "text": "Saved a synthetic artifact."}]},
                        "time": {"created": created_at, "ran": created_at, "completed": completed_at},
                    }],
                    "time": {"created": created_at, "completed": completed_at},
                }],
            })

        def now_elapsed():
            return time.time_ns() // 1_000_000 - 20

        def names(recap):
            return {item["tool"].removeprefix("fixture_artifact_") for item in recap["items"]["artifacts"]}

        def catch_up(*, synthesize=False, mark_viewed=False):
            return plugin("catchMeUp", synthesize=synthesize, markViewed=mark_viewed)

        with ThreadPoolExecutor(max_workers=1) as executor:
            add_artifact("earlier", now_elapsed())
            blocked = executor.submit(catch_up, synthesize=True, mark_viewed=True)
            try:
                checks.check(generation_started.wait(timeout=8), "First recap reached its selected model fixture")
                time.sleep(0.05)
                add_artifact("during-model", now_elapsed())
            finally:
                generation_resume.set()
            synthesized = blocked.result(timeout=10)
            checks.equal(names(synthesized), {"earlier"}, "First recap reflects its closed snapshot")
            checks.equal(synthesized["synthesizedModel"], "local/muse", "Successful generation identifies its model")
            after = catch_up()
            checks.equal(names(after), {"during-model"}, "Artifact completed during model generation stays unread")
            checks.equal(after["summary"], "1 artifact update", "Artifact-only deterministic recap remains readable")
            add_artifact("exactly-watermarked", after["since"])
            checks.equal(names(catch_up()), {"during-model"}, "A closed watermark excludes equal timestamps")

            generation_started.clear()
            generation_resume.clear()
            blocked = executor.submit(catch_up, synthesize=True, mark_viewed=True)
            try:
                checks.check(generation_started.wait(timeout=8), "Overlapping older recap reached the model")
                time.sleep(0.05)
                add_artifact("later", now_elapsed())
                newer = catch_up(mark_viewed=True)
                checks.equal(names(newer), {"during-model", "later"}, "Newer recap advances through both updates")
            finally:
                generation_resume.set()
            blocked.result(timeout=10)
            quiet = catch_up()
            checks.equal(names(quiet), set(), "Finishing an older recap never moves the watermark backward")
            checks.equal(quiet["changed"], False, "Acknowledged artifact updates do not repeat")

        time.sleep(0.05)
        add_artifact("failure-evidence", now_elapsed())
        for mode in ("failure", "empty"):
            recap = catch_up(synthesize=True)
            checks.equal(recap["summary"], "1 artifact update · Model summary unavailable", f"Deterministic recap survives {mode}")
            checks.equal(recap["synthesizedModel"], None, f"{mode} generation has no synthesized label")
            checks.equal(recap["modelUsed"], None, f"{mode} generation reports no successful model")
            checks.equal(recap["modelCalls"], 1, f"{mode} generation records one attempted call")
        checks.equal(model_requests, ["muse", "muse", "muse", "muse"], "Each attempt used only the selected model")
        checks.equal(model_calls(), 4, "Failed or empty generation never invokes another provider")


def check_repeated_recaps(binary, checks):
    def reply(model):
        return 200, "A summary by " + model

    with fixture(binary, recap_response=reply) as (_, plugin, create_form, calls, selected, other):
        def select(revision, provider, name):
            plugin("updateSettings", expectedRevision=revision, proactiveModel={"providerID": provider, "id": name})

        def read(channel):
            return plugin("catchMeUp", channelID=channel, synthesize=True, markViewed=True)

        select(0, "local", "muse")
        first = read(selected)
        second = read(selected)
        checks.equal(first["modelCalls"], 1, "First manual recap uses the selected provider")
        checks.equal(second["modelCalls"], 0, "An unchanged successful manual recap is reusable")
        checks.equal(second["summary"], first["summary"], "Reused summary matches the original")
        checks.equal(second["synthesizedModel"], "local/muse", "Reused summary keeps its source")
        checks.equal(read(other)["modelCalls"], 1, "Another channel has its own recap")
        create_form(selected, NEW_FORM)
        checks.equal(read(selected)["modelCalls"], 1, "New evidence invalidates the recent summary")
        select(1, "cloud", "frontier")
        changed = read(selected)
        checks.equal(changed["synthesizedModel"], "cloud/frontier", "Provider changes never reuse the old recap")
        checks.equal(calls(), 4, "Only changes in evidence, channel or provider require a new model request")


def check_daily_brief(binary, checks):
    with fixture(binary, seed_activity=False) as (native, plugin, _, model_calls, selected, other):
        project = Path(plugin("getOverview", channelID=selected)["directory"])

        def read(channel=None, location=None):
            return plugin("getDailyBrief", channelID=channel, project_scope=location)

        def git_card(brief):
            return next(card for card in brief["suggestions"] if card["sourceKind"] == "vcs_dirty" and card["status"] == "open")

        def reject(call, label):
            try:
                call()
            except AssertionError as error:
                checks.check("got 500" in str(error), f"{label}. Stock RPC returned {error}")
            else:
                checks.check(False, label)

        checks.equal(read()["suggestions"], [], "A clean project does not invent suggestions")
        (project / PATCH_FILE).write_text("Synthetic first working-tree change.\n")
        began = time.time_ns() // 1_000_000
        selected_card = git_card(read(selected))
        other_card = git_card(read(other))
        checks.equal(selected_card["channelID"], selected, "Selected scope owns its projected suggestion")
        checks.equal(other_card["channelID"], other, "Same-folder second channel owns a separate suggestion")
        checks.check(selected_card["id"] != other_card["id"], "Same-folder projected suggestions use different IDs")
        checks.check(began <= selected_card["createdAt"] <= time.time_ns() // 1_000_000,
                     "First working-tree observation gets an actual millisecond timestamp")
        checks.equal(git_card(read(selected))["createdAt"], selected_card["createdAt"], "Repeated reads preserve the noticed date")
        checks.check(2 <= len(selected_card["steps"]) <= 4 and PATCH_FILE in selected_card["steps"][0],
                     "Working-tree preview describes what to inspect before starting")
        checks.equal(read()["suggestions"], [], "An unscoped brief never assigns shared Git evidence to an arbitrary root")
        checks.equal(plugin("getOverview", channelID=selected)["suggestions"], [],
                     "Daily projection never writes a stored card into Overview")

        second_project = project.parent / "second-project"
        init_git_repo(second_project)
        (second_project / PATCH_FILE).write_text("Separate project evidence.\n")
        second_root = native("POST", "/api/session", {
            "title": "Second project root", "location": {"directory": str(second_project)},
        }, project_scope=second_project)["id"]
        wait_for(lambda: any(row.get("id") == "unbound.proactive" and row.get("state", {}).get("status") == "active"
                             for row in native("GET", "/api/plugin", project_scope=second_project)),
                 desc="second project plugin active")
        second_card = git_card(read(location=second_project))
        checks.equal(second_card["channelID"], second_root, "A single-owner project shows Git work on its first unscoped read")
        checks.check(second_card["id"] not in {selected_card["id"], other_card["id"]},
                     "Another project cannot share a suggestion ID even with the same filename")
        reject(lambda: plugin("startSuggestion", project_scope=second_project, channelID=selected,
                              cardID=selected_card["id"]), "The second project rejects the first project's card")
        reject(lambda: plugin("startSuggestion", channelID=other, cardID=selected_card["id"]),
               "A same-folder sibling cannot claim another channel's projected Start")

        snoozed = plugin("actOnSuggestion", channelID=selected, cardID=selected_card["id"], action="snooze", snoozeMs=60_000)
        dismissed = plugin("actOnSuggestion", channelID=other, cardID=other_card["id"], action="dismiss")
        checks.equal(snoozed["card"]["createdAt"], selected_card["createdAt"], "Snooze preserves the projected date")
        checks.equal(dismissed["card"]["createdAt"], other_card["createdAt"], "Dismiss preserves the projected date")
        checks.equal(read(selected)["suggestions"], [], "Daily read respects snoozed evidence")
        checks.equal(read(other)["suggestions"], [], "Daily read respects dismissed evidence")
        reject(lambda: plugin("startSuggestion", channelID=selected, cardID=selected_card["id"]),
               "An earlier preview cannot start a snoozed card")

        (project / PATCH_FILE).unlink()
        stale_file = project / "stale-preview.txt"
        stale_file.write_text("Evidence that will disappear.\n")
        stale = git_card(read(selected))
        stale_file.unlink()
        reject(lambda: plugin("startSuggestion", channelID=selected, cardID=stale["id"]),
               "Start rejects a projected card after its evidence disappears")
        reject(lambda: plugin("actOnSuggestion", channelID=selected, cardID=stale["id"], action="dismiss"),
               "Dismiss rejects a projected card after its evidence disappears")
        native("GET", f"/api/session/{stale['childSessionID']}", expected_status=404)
        checks.equal(model_calls(), 0, "Daily reads, snooze, dismiss and rejected Starts invoke no model")
        checks.equal(native("GET", "/api/session", parentID=selected), [], "Daily reads create no native children")
        checks.equal(native("GET", f"/api/session/{selected}/message"), [], "Daily reads write no chat messages")

        (project / "approved-preview.txt").write_text("Evidence for an explicit Start.\n")
        approved = git_card(read(selected))
        with ThreadPoolExecutor(max_workers=4) as executor:
            futures = [executor.submit(plugin, "startSuggestion", channelID=selected, cardID=approved["id"]) for _ in range(4)]
            receipts = [future.result(timeout=12) for future in futures]
        checks.equal({receipt["childSessionID"] for receipt in receipts}, {approved["childSessionID"]},
                     "Concurrent Starts materialize exactly one native child")
        checks.equal({receipt["promptMessageID"] for receipt in receipts}, {approved["promptMessageID"]},
                     "Concurrent Starts use one native user prompt ID")
        checks.equal({receipt["card"]["createdAt"] for receipt in receipts}, {approved["createdAt"]},
                     "Start preserves the first noticed date")
        retry = plugin("startSuggestion", channelID=selected, cardID=approved["id"])
        checks.equal(retry["alreadyStarted"], True, "A post-completion retry returns the original receipt")
        child = approved["childSessionID"]
        messages = wait_for(
            lambda: next((row for row in native("GET", f"/api/session/{child}/message")
                                if row.get("id") == approved["promptMessageID"]), None),
            desc="native prompt became durable")
        checks.equal(messages.get("type"), "user", "The receipt points to the native user prompt")
        checks.equal(len([row for row in native("GET", f"/api/session/{child}/message") if row["type"] == "user"]),
                     1, "The materialized child contains exactly one user turn")
        checks.equal({row["id"] for row in native("GET", "/api/session", parentID=selected)}, {child},
                     "The root has exactly one child after concurrent Start")
        receipt_card = next(card for card in read(selected)["suggestions"] if card["id"] == approved["id"])
        checks.equal(receipt_card["status"], "started", "Daily projection keeps the started receipt")


def check_busy_context_window(binary, checks):
    with fixture(binary, seed_activity=False) as (native, plugin, _, model_calls, selected, other):
        template = native("GET", f"/api/session/{selected}")
        now = time.time_ns() // 1_000_000

        def import_task(channel, index, outcome):
            sid = f"ses_{secrets.token_hex(13)}"
            timestamp = now + index
            native("POST", "/api/experimental/session/import", {
                "info": {**template, "id": sid, "parentID": channel, "title": f"Fixture task {index}",
                         "time": {"created": timestamp, "updated": timestamp}},
                "messages": [{"id": f"msg_{secrets.token_hex(16)}", "type": "idle",
                              "outcome": outcome, "time": {"created": timestamp}}],
            })
            return sid

        for index in range(28):
            import_task(selected, index, "succeeded")
        for index in range(28, 44):
            import_task(other, index, "succeeded")
        interrupted = import_task(selected, 44, "interrupted")
        scoped = plugin("getDailyBrief", channelID=selected)
        project = plugin("getDailyBrief")
        checks.equal(scoped["recentOnly"], True, "A busy channel discloses its bounded context window")
        checks.equal(project["recentOnly"], True, "A busy directory discloses its shared context window")
        checks.equal(project["incomplete"], False, "An intentional recent window is not a failed context read")
        project_cards = [card for card in project["suggestions"] if card["sourceKind"] == "task_outcome"]
        scoped_cards = [card for card in scoped["suggestions"] if card["sourceKind"] == "task_outcome"]
        checks.equal(len(project_cards), 1, "A partial project window surfaces inspected interruption evidence")
        checks.equal([card["id"] for card in project_cards], [card["id"] for card in scoped_cards],
                     "The project and scoped view surface the same recent task")
        if project_cards:
            card = project_cards[0]
            checks.equal(card["channelID"], selected, "The task stays in its owning channel")
            checks.check(interrupted in card["actionPrompt"], "The preview identifies the interrupted native task")
            dismissed = plugin("actOnSuggestion", channelID=selected, cardID=card["id"], action="dismiss")
            checks.equal(dismissed["card"]["status"], "dismissed", "A scoped read can verify the recent task action")
        refreshed = plugin("refreshSuggestions", channelID=selected)
        checks.equal(refreshed.get("recentOnly"), True, "Quiet refresh discloses the same context limit")
        checks.equal(model_calls(), 0, "Busy-context reads, refresh, and dismissal use no model")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--opencode", type=Path, required=True)
    parser.add_argument("--case", choices=["all", "refresh", "synthesis-noise", "schedule", "stale-evidence", "catch-up", "repeat-recap", "daily-brief", "busy-window", "running-steps"], default="all")
    args = parser.parse_args()
    binary = args.opencode.resolve()
    with binary.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    if digest != EXPECTED_SHA256:
        raise SystemExit(f"OpenCode {EXPECTED_VERSION} binary SHA-256 mismatch.")

    report = {}
    cases = (("refresh", check_refresh_and_copy), ("synthesis-noise", check_synthesis_noise), ("schedule", check_schedule),
             ("stale-evidence", check_stale_evidence), ("catch-up", check_catch_up), ("repeat-recap", check_repeated_recaps), ("daily-brief", check_daily_brief),
             ("busy-window", check_busy_context_window), ("running-steps", check_running_steps))
    for name, run_case in cases:
        if args.case not in ("all", name):
            continue
        checks = Checks()
        try:
            run_case(binary, checks)
        except Exception as error:
            checks.failures.append(f"Fixture execution failed: {error}")
        report[name] = {"ok": not checks.failures, "failures": checks.failures}
    print(json.dumps({"opencodeVersion": EXPECTED_VERSION, "cases": report}, indent=2))
    return 0 if all(case["ok"] for case in report.values()) else 1


if __name__ == "__main__":
    raise SystemExit(main())
