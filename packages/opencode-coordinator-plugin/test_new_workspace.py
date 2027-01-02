#!/usr/bin/env python3
"""Start an empty workspace the way the Mac app does and check what a new user's conversations receive.

Uses a scripted model on this computer. Nothing leaves it, and no real account or profile is read."""
import argparse
import base64
import http.server
import json
import os
import re
import shlex
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
RESOURCES = HERE.parents[1] / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources"
STARTERS = ("unbound.artifacts", "unbound.coordinator", "unbound.fallback", "unbound.limits", "unbound.proactive",
            "unbound.onscreen")
PREFERENCE = "clockwork-violet"
PROJECT_NOTE = "paper-orbit"
OLDER_NOTE = "copper-fern"
SECOND_PROJECT_NOTE = "linen-apple"
LEGACY_NOTE = "tin-sparrow"
NOTE_MARKERS = (PREFERENCE, PROJECT_NOTE, OLDER_NOTE, SECOND_PROJECT_NOTE, LEGACY_NOTE)
sys.path.insert(0, str(HERE))
import pack  # noqa: E402


class Model(socketserver.ThreadingTCPServer):
    """Answers every turn. A prompt with DELEGATE starts a worker, DELETE tries to remove a folder,
    MEMORY prints how early Linux ends the command, and PROJECT makes a project with a repository.
    The note prompts save via a native tool and answer using only the saved notes in the system context."""
    daemon_threads = True

    def __init__(self):
        self.calls = []
        super().__init__(("127.0.0.1", 0), Handler)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.calls.append(body)
        last = body["messages"][-1]
        text = json.dumps(last) if last["role"] == "user" else ""
        system = system_text(body)
        call = None
        answer = "Ready."
        if body.get("tools") and "DELEGATE CUSTOM" in text:
            call = ("subagent", {"agent": "fixture-worker", "description": "Work by kind", "prompt": "CUSTOM-WORKER-JOB"})
        elif body.get("tools") and "DELEGATE" in text:
            call = ("subagent", {"agent": "general", "description": "Look around", "prompt": "WORKER-JOB"})
        elif body.get("tools") and "DELETE" in text:
            call = ("shell", {"command": "rm -rf keepsakes", "description": "Remove a folder"})
        elif body.get("tools") and "MEMORY" in text:
            call = ("shell", {"command": "/bin/cat /proc/self/oom_score_adj", "description": "Read a setting"})
        elif body.get("tools") and "PROJECT" in text:
            call = ("project_create", {"name": "Garden", "repositories": ["someone/Garden"]})
        elif body.get("tools") and "Remember these lasting preferences" in text:
            notes = re.search(r"^\s*- (.+/files/memory): what you know", system, re.MULTILINE)
            scope = re.search(r"^The project-note folder for Garden is (.+/projects/ses_[a-zA-Z0-9]+)/\.$", system, re.MULTILINE)
            if notes and scope:
                root = Path(notes[1])
                project = Path(scope[1])
                command = " && ".join([
                    f"/bin/mkdir -p {shlex.quote(str(project))}",
                    f"printf '%s\\n' {PREFERENCE} > {shlex.quote(str(root / 'preferences.md'))}",
                    f"printf '%s\\n' {PROJECT_NOTE} > {shlex.quote(str(project / 'garden-only.md'))}",
                ])
                call = ("shell", {"command": command, "description": "Save lasting preferences"})
        elif "Which preferences did I ask you to remember?" in text:
            retired = any('The context under "unbound-notes-general" no longer applies.' in str(m["content"])
                          for m in body["messages"] if m["role"] == "user")
            answer = (" ".join(value for value in NOTE_MARKERS if value in system and not retired)
                      or "No saved preferences.")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for delta, finish in (
            ({"role": "assistant", "tool_calls": [{"index": 0, "id": f"c{len(self.server.calls)}", "type": "function",
              "function": {"name": call[0], "arguments": json.dumps(call[1])}}]}, None) if call
            else ({"role": "assistant", "content": answer}, None),
            ({}, "tool_calls" if call else "stop"),
        ):
            chunk = {"id": "x", "object": "chat.completion.chunk", "created": 1, "model": "m",
                     "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
            self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
        self.wfile.write(b"data: [DONE]\n\n")


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (f": {detail}" if detail and not ok else ""), flush=True)
    check.failed += not ok


check.failed = 0


def wait(read, seconds=40):
    end = time.time() + seconds
    while True:
        value = read()
        if value or time.time() > end:
            return value
        time.sleep(0.2)


def system_text(call):
    return "\n".join(m["content"] if isinstance(m["content"], str) else json.dumps(m["content"])
                     for m in call["messages"] if m["role"] == "system") if call else ""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--opencode", required=True)
    args = parser.parse_args()
    catalog = {row["id"]: row for row in json.loads((RESOURCES / "stock-plugins.json").read_text())}
    row = catalog["unbound.coordinator"]
    bundled = (RESOURCES / pack.archive_name()).read_bytes()
    check("the app's archive matches these sources", bundled == pack.pack())
    check("the app's checksum matches the archive", row["bundleSHA256"] == pack.hashlib.sha256(bundled).hexdigest())

    # Not in /tmp: the plugin lets a temporary folder be deleted without asking.
    model = Model()
    threading.Thread(target=model.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory(prefix=".new workspace ", dir=Path.home(), ignore_cleanup_errors=True) as raw:
        root = Path(raw).resolve()
        home, files = root / "home", root / "Files"
        profile = home / ".config/opencode"
        for folder in (profile, files, root / "tmp"):
            folder.mkdir(parents=True)
        plugins = []
        for name in STARTERS:
            item = catalog[name]
            archive = f"unbound-opencode-{name.split('.')[1]}-{item['version']}.tgz"
            target = profile / "private-packages" / f"{item['version']}-{item['bundleSHA256']}" / archive
            target.parent.mkdir(parents=True)
            target.write_bytes((RESOURCES / archive).read_bytes())
            plugins.append(f"file:{target}")
        settings = {
            "plugins": plugins, "permissions": json.loads((RESOURCES / "new-workspace-permissions.json").read_text()),
            "experimental": json.loads((RESOURCES / "new-workspace-experiments.json").read_text()),
            # Only the test needs a model.
            "model": "fixture/m",
            "agents": {"fixture-worker": {"mode": "subagent", "model": "fixture/custom"}},
            "providers": {"fixture": {"name": "Fixture", "package": "aisdk:@ai-sdk/openai-compatible",
                          "settings": {"baseURL": f"http://127.0.0.1:{model.server_address[1]}/v1", "apiKey": "fixture"},
                          "models": {
                              "m": {"name": "Fixture", "capabilities": {"tools": True}},
                              "custom": {"name": "Custom", "capabilities": {"tools": True}},
                          }}},
        }
        (profile / "opencode.jsonc").write_text(json.dumps(settings, indent=2))
        (profile / "AGENTS.md").write_bytes((RESOURCES / "new-workspace-instructions.md").read_bytes())
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        environment = {
            "HOME": str(home), "PATH": str(root / "nothing"), "TMPDIR": str(root / "tmp"), "LANG": "en_US.UTF-8", "SHELL": "/bin/bash",
            "XDG_CONFIG_HOME": str(home / ".config"), "XDG_DATA_HOME": str(home / ".local/share"),
            "XDG_STATE_HOME": str(home / ".local/state"), "XDG_CACHE_HOME": str(home / ".cache"),
            "OPENCODE_PASSWORD": "fixture", "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1",
        }
        log = open(root / "log", "wb")
        def start():
            return subprocess.Popen([args.opencode, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=files,
                                    env=environment, stdout=log, stderr=log, stdin=subprocess.DEVNULL)

        server = start()
        auth = "Basic " + base64.b64encode(b"opencode:fixture").decode()

        def api(path, data=None):
            request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", None if data is None else json.dumps(data).encode(),
                                             {"Authorization": auth, "Content-Type": "application/json"})
            with urllib.request.urlopen(request, timeout=20) as reply:
                return json.loads(reply.read() or b"null")

        def up():
            try:
                return api("/api/info")
            except (OSError, urllib.error.URLError):
                return None

        try:
            info = wait(up)
            print("OpenCode", info["version"])

            def active():
                rows = {p.get("id"): p for p in api("/api/plugin")["data"]}
                return all(rows.get(name, {}).get("state", {}).get("status") == "active" for name in STARTERS) and rows

            loaded = wait(active)
            check("the starting plugins load without Node, npm or Git", bool(loaded), api("/api/plugin"))
            source = loaded["unbound.coordinator"]["source"] if loaded else {}
            check("the active coordinator has the exact app bundle pin and path",
                  source.get("version") == row["pin"] and source.get("target") == plugins[STARTERS.index(row["id"])], source)

            def create(title, directory, sidebar=False):
                body = {"title": title, "location": {"directory": str(directory)}}
                if sidebar:
                    body["metadata"] = {"unbound.sidebar": {"project": True}}
                return api("/api/session", body)["data"]["id"]

            def say(text, directory=files, session=None):
                session = session or create("New user", directory)
                api(f"/api/session/{session}/prompt", {"text": text, "files": []})
                return session

            def request_with(marker):
                return next((c for c in model.calls if c.get("tools") and any(m["role"] == "user" and marker in json.dumps(m) for m in c["messages"])), None)

            say("DELEGATE this")
            instructions = (RESOURCES / "new-workspace-instructions.md").read_text().strip()
            for label, marker, heading, other in (
                ("coordinator", "DELEGATE this", "## Running this conversation", "## Doing the assignment"),
                ("worker", "WORKER-JOB", "## Doing the assignment", "## Running this conversation"),
            ):
                call = wait(lambda: request_with(marker))
                system = system_text(call)
                check(f"a {label} gets its own instructions once", system.count(heading) == 1 and other not in system)
                check(f"a {label} gets the starting AGENTS.md once", system.count(instructions) == 1)
                # Mask the fixture home before its parent so the suffix /home/
                # does not look like a path from someone else's setup.
                found = pack.PRIVATE.search(system.replace(str(home), "").replace(str(root), ""))
                check(f"a {label} sees nothing about another owner's setup", not found, found and found.group())

            coordinator = system_text(request_with("DELEGATE this"))
            expected = ("Choose the kind of agent for the job and leave `model` empty. "
                        "Name a model only when the owner asks for one for that job.")
            check("the coordinator chooses a kind and leaves the model unset unless asked", expected in coordinator)
            say("DELEGATE CUSTOM")
            custom = wait(lambda: request_with("CUSTOM-WORKER-JOB"))
            check("an owner-configured kind still reaches its own model without an explicit model in the call",
                  custom and custom.get("model") == "custom", custom and custom.get("model"))

            keep = files / "keepsakes"
            keep.mkdir()
            (keep / "photo.txt").write_text("only copy")
            session = say("DELETE it")
            asked = wait(lambda: [p for p in api("/api/permission/request")["data"] if p["sessionID"] == session])
            check("deleting files with no other copy asks first", bool(asked) and (keep / "photo.txt").exists())

            def output(session):
                parts = [part for m in api(f"/api/session/{session}/message?limit=50")["data"] if m["type"] == "assistant"
                         for part in m["content"] if part["type"] == "tool" and part["state"]["status"] in ("completed", "error")]
                return parts and parts[-1]["state"]

            if sys.platform == "linux":
                session = say("MEMORY")
                seen = json.dumps(wait(lambda: output(session)))
                check("Linux ends a command before OpenCode when memory runs out", "500" in seen, seen)

            # Stand-ins, so this needs no account. The login's own folder is `home`, as it is on a Mac.
            stand_ins = root / "nothing"
            stand_ins.mkdir()
            for name, script in (("gh", """echo '{"full_name":"someone/Garden","default_branch":"main"}'"""),
                                 ("git", '[ "$1" = clone ] && exec /bin/mkdir -p "$4/.git"\nexit 1')):
                (stand_ins / name).write_text(f"#!/bin/sh\n{script}\n")
                (stand_ins / name).chmod(0o755)
            session = say("PROJECT")
            seen = json.dumps(wait(lambda: output(session)))
            configs = list(files.glob("Projects/*/opencode.jsonc"))
            copy = files / "Repositories/github.com/someone/garden"
            check("a new project's repository goes in the workspace, where the app looks for it",
                  len(configs) == 1 and json.loads(configs[0].read_text())["references"]["Garden"]["path"] == str(copy)
                  and bool(wait((copy / ".git").exists)) and not (home / "Repositories").exists(), seen)

            garden, orchard = configs[0].parent, files / "Orchard"
            orchard.mkdir()
            session = next(row["id"] for row in api("/api/session")["data"]
                           if row["location"]["directory"] == str(garden))
            other = create("Garden", orchard, sidebar=True)  # A different project with the same sidebar title.
            note = home / ".local/share/opencode/files/memory/preferences.md"
            for folder, filename, text in (
                (session, "from-previous-version.md", OLDER_NOTE),
                (other, "orchard-only.md", SECOND_PROJECT_NOTE),
                ("garden", "name-only.md", LEGACY_NOTE),
            ):
                project_notes = note.parent / "projects" / folder
                project_notes.mkdir(parents=True)
                (project_notes / filename).write_text(text)
            say(f"Remember these lasting preferences: use {PREFERENCE} for all projects, and {PROJECT_NOTE} only in Garden.",
                session=session)

            def reply(session, exclude):
                return next((part["text"] for message in api(f"/api/session/{session}/message?limit=20")["data"]
                             if message["type"] == "assistant" and message["id"] not in exclude for part in message["content"]
                             if part["type"] == "text" and part["text"]), None)

            check("the first conversation saves a preference in OpenCode's native notes",
                  bool(wait(note.exists, 6)) and note.read_text().strip() == PREFERENCE)
            scoped_note = note.parent / "projects" / session / "garden-only.md"
            check("a project preference is saved under its native sidebar session ID",
                  scoped_note.exists() and scoped_note.read_text().strip() == PROJECT_NOTE)

            def recall(directory, expected, session=None):
                before = len(model.calls)
                exclude = {m["id"] for m in api(f"/api/session/{session}/message?limit=20")["data"]} if session else set()
                session = say("Which preferences did I ask you to remember?", directory, session)
                answer = wait(lambda: reply(session, exclude))
                calls = [call for call in model.calls[before:] if call.get("tools") and any(
                    m["role"] == "user" and "Which preferences did I ask you to remember?" in json.dumps(m)
                    for m in call["messages"])]
                contexts = [system_text(call) for call in calls]
                if expected == "No saved preferences." and exclude:
                    # OpenCode retains the cached prompt prefix and explicitly retires
                    # the old instruction entries. It does not rewrite conversation history.
                    in_scope = all(all(
                        any(f'The context under "{key}" no longer applies.' in str(m["content"])
                            for m in call["messages"] if m["role"] == "user")
                        for key in ("unbound-notes-general", "unbound-notes-project")) for call in calls)
                elif expected == "No saved preferences.":
                    in_scope = all(not any(value in context for value in NOTE_MARKERS) for context in contexts)
                else:
                    excluded_files = ("name-only.md", "orchard-only.md") if directory == garden else (
                        "name-only.md", "garden-only.md", "from-previous-version.md")
                    in_scope = all(
                        {value for value in NOTE_MARKERS if value in context} == set(expected.split())
                        and not any(name in context for name in excluded_files) for context in contexts)
                return answer == expected and bool(contexts) and in_scope

            garden_notes = f"{PREFERENCE} {PROJECT_NOTE} {OLDER_NOTE}"
            check("Garden uses its current and older session-ID notes, not the old name folder", recall(garden, garden_notes))
            check("the other Garden uses its own notes, not the first project's notes or filenames",
                  recall(orchard, f"{PREFERENCE} {SECOND_PROJECT_NOTE}"))
            server.terminate()
            server.wait(10)
            server = start()
            check("the same isolated workspace restarts", bool(wait(up)))
            returning = create("Another Garden chat", garden)
            check("a new Garden conversation uses its saved preferences after restart",
                  recall(garden, garden_notes, returning))
            server.terminate()
            server.wait(10)
            settings["experimental"]["home_memory"] = False
            (profile / "opencode.jsonc").write_text(json.dumps(settings, indent=2))
            server = start()
            check("the same workspace restarts with the user's memory opt-out", bool(wait(up)))
            check("turning off notes stops injection in a new conversation without deleting its files",
                  recall(garden, "No saved preferences.") and note.exists())
            check("turning off notes retires the old context in a previously loaded conversation",
                  recall(garden, "No saved preferences.", returning))
        except Exception:
            print((root / "log").read_text()[-3000:])
            raise
        finally:
            server.terminate()
            server.wait(10)
            log.close()
    print(f"{check.failed} failed")
    sys.exit(bool(check.failed))


if __name__ == "__main__":
    main()
