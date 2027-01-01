#!/usr/bin/env python3
"""Check on a stock OpenCode that a broad "Always allow" doesn't cover sending a text. Nothing is run: it only asks OpenCode for permission.

Usage: python3 saved_answers_check.py <opencode program> [plugin folder, or "none" for OpenCode alone]
"""
import base64, json, os, socket, subprocess, sys, tempfile, time, urllib.error, urllib.request
from pathlib import Path

BINARY = Path(sys.argv[1]).resolve()
PLUGIN = None if sys.argv[2:] == ["none"] else Path(sys.argv[2] if len(sys.argv) > 2 else Path(__file__).parent).resolve()
RULES = [{"action": "*", "resource": "*", "effect": "allow"}] + [{"action": "shell", "resource": r, "effect": "ask"} for r in ("ssh *rm -*r*", "gh release*", "*imsg send*", "*osascript*Messages*send*")]
wrong = 0

with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as raw, socket.socket() as free:
    home = Path(raw).resolve(); settings = home / ".config/opencode"; settings.mkdir(parents=True)
    projects = [home / "one", home / "two"]
    for folder in projects:
        folder.mkdir(); (folder / "name").write_text(folder.name)
        for command in (["init", "-q"], ["add", "."], ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", folder.name]): subprocess.run(["git", "-C", folder, *command], check=True)
    (settings / "opencode.json").write_text(json.dumps({"permissions": RULES, "plugins": [{"package": str(PLUGIN)}] if PLUGIN else []}))
    free.bind(("127.0.0.1", 0)); port = free.getsockname()[1]; free.close()

    def start():
        return subprocess.Popen([BINARY, "serve", "--hostname", "127.0.0.1", "--port", str(port)], cwd=home, stdout=(home / "log").open("a"), stderr=subprocess.STDOUT, env={
            "PATH": os.environ["PATH"], "HOME": str(home), "OPENCODE_PASSWORD": "pw", "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1"})

    def call(method, path, body=None):
        request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(),
            headers={"Authorization": "Basic " + base64.b64encode(b"opencode:pw").decode(), "Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=60) as answer: text = answer.read()
        return json.loads(text) if text else None

    def ready():
        for folder in projects:
            end = time.time() + 60
            while True:
                try:
                    active = {p["id"] for p in call("GET", f"/api/plugin?location[directory]={folder}")["data"] if p["state"]["status"] == "active"}
                    agents = call("GET", f"/api/agent?location[directory]={folder}")["data"]
                    if (not PLUGIN or "unbound-role-selector" in active) and any(r["resource"] == "gh release*" for a in agents for r in a["permissions"]): break
                except (urllib.error.URLError, ConnectionError): pass
                if time.time() > end: raise AssertionError((home / "log").read_text()[-2000:])
                time.sleep(.25)

    def ask(session, command, save, reply=None):
        data = call("POST", f"/api/session/{session}/permission", {"action": "shell", "resources": [command], "save": [save]})["data"]
        if data["effect"] == "ask": call("POST", f"/api/session/{session}/permission/{data['id']}/reply", {"decision": reply or "once"}); time.sleep(.5)
        return data["effect"]

    def expect(what, got, want):
        global wrong
        wrong += got != want; print("ok   " if got == want else "WRONG", what, "->", got)

    opencode = start()
    try:
        ready()
        one, two = [call("POST", "/api/session", {"location": {"directory": str(folder)}, "title": folder.name})["data"]["id"] for folder in projects]
        delete, text, script = [(c, "ssh *") for c in ("ssh fixture.example rm -rf old", "ssh fixture.example imsg send --to x --text hi", """ssh fixture.example "osascript -e 'tell app \\"Messages\\" to send 1'" """.strip())]
        expect("an ssh delete, answered Always allow", ask(one, *delete, "always"), "ask")
        expect("the next ssh delete", ask(one, *delete), "allow")
        expect("reading texts over ssh", ask(one, "ssh fixture.example imsg chats", "ssh *"), "allow")
        expect("sending a text over ssh", ask(one, *text), "ask")
        expect("sending one through Messages", ask(one, *script), "ask")
        expect("sending a text, answered Always allow", ask(one, *text, "always"), "ask")
        expect("the next text", ask(one, *text), "allow")
        expect("the other way of sending", ask(one, *script), "ask")
        expect("sending a text in another project", ask(two, *text), "ask")
        opencode.terminate(); opencode.wait(); opencode = start(); ready()
        expect("after a restart: ssh delete", ask(one, *delete), "allow"); expect("after a restart: a text", ask(one, *text), "allow")
    finally:
        opencode.terminate(); opencode.wait()
sys.exit(bool(wrong))
