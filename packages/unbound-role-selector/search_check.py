"""How well does a model search real code, and what does it use?

Run on the OpenCode server:  OC_PASSWORD=... python3 search_check.py http://127.0.0.1:4096 <scratch dir> <repository> agent=provider/model ...
Asks each agent and model five questions about this repository at COMMIT, whose answers are known, in a throwaway copy. For example
explore=local/some-model general=anthropic/some-model. Prints what was found, time and tokens, so the tokens a local model kept off
a paid plan can be compared. Check first that a local model is loaded and has room. Deletes its own sessions and copy afterwards.
"""
import base64, json, os, shutil, subprocess, sys, time, urllib.request
from pathlib import Path
from uuid import uuid4

from loaded_folders import unload

BASE, SCRATCH, REPO, WHO = sys.argv[1].rstrip("/"), Path(sys.argv[2]), sys.argv[3], [one.split("=", 1) for one in sys.argv[4:]]
AUTH = "Basic " + base64.b64encode(f"opencode:{os.environ['OC_PASSWORD']}".encode()).decode()
COMMIT, SECONDS = "ec8bd79412c8c80f136b9af7beb504af7419e6cc", int(os.environ.get("SECONDS_EACH", "240"))
ASKS = [
    ("Which source files in apple/OpenCodeKit save something to the Apple Keychain?", ["OCPairing.swift", "OCPushIdentity.swift"]),
    ("Which source file in apple/OpenCodeKit shows a web page inside the app so the owner can sign in?", ["OCSignIn.swift"]),
    ("Under packages, which file works out whether it is quiet hours now, and which other plugin asks for that before it alerts the owner?", ["background.mjs", "opencode-limits-plugin"]),
    ("Which source file in apple/OpenCodeKit talks to OpenCode's terminal API?", ["OCPty.swift"]),
    ("Unbound can read iMessages. Which file under workers does that, and which Swift file under apple/UnboundApp deals with the same helper program?", ["imessage_mcp.py", "MacTools/main.swift"]),
]


def call(method, path, body=None):
    request = urllib.request.Request(BASE + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                     headers={"authorization": AUTH, "content-type": "application/json"})
    with urllib.request.urlopen(request, timeout=60) as response: raw = response.read()
    return json.loads(raw) if raw else {}


def ask(repo, agent, model, question, wanted):
    provider, name = model.split("/", 1); name, _, variant = name.partition("#")
    reference = {"providerID": provider, "id": name, **({"variant": variant} if variant else {})}
    sid = call("POST", "/api/session", {"title": "Search check", "location": {"directory": str(repo)}, "agent": agent, "model": reference})["data"]["id"]
    try:
        call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"}); started = time.time()
        call("POST", f"/api/session/{sid}/prompt", {"text": question + " Give the file paths. Search only, change nothing.", "id": "msg_" + str(uuid4()), "files": []})
        session = {}
        while time.time() - started < SECONDS and not (session.get("time", {}).get("idle") and session.get("outcome")):
            time.sleep(1); session = call("GET", f"/api/session/{sid}")["data"]
        messages = [m for m in call("GET", f"/api/session/{sid}/message?limit=200")["data"] if m["type"] == "assistant"]
        messages.sort(key=lambda m: m.get("time", {}).get("created", 0))
        answer = next((text for m in reversed(messages) if (text := " ".join(p.get("text", "") for p in m["content"] if p.get("type") == "text").strip())), "")
        spent = [m.get("tokens") or {} for m in messages]; cache = lambda t: t.get("cache") or {}
        return {"found": sum(one in answer for one in wanted), "of": len(wanted), "outcome": session.get("outcome", "too slow"), "seconds": round(time.time() - started),
                "tools": sum(p.get("type") == "tool" for m in messages for p in m["content"]),
                "tokens_new": sum(t.get("input", 0) + cache(t).get("write", 0) for t in spent), "tokens_reread": sum(cache(t).get("read", 0) for t in spent),
                "tokens_out": sum(t.get("output", 0) + t.get("reasoning", 0) for t in spent), "answer": answer[:300]}
    finally:
        call("POST", f"/api/session/{sid}/interrupt", {}); call("DELETE", f"/api/session/{sid}")


repo = SCRATCH / f"search-{uuid4().hex[:8]}"; SCRATCH.mkdir(parents=True, exist_ok=True)
subprocess.run(["git", "clone", "-q", "--shared", "--no-checkout", REPO, str(repo)], check=True)
subprocess.run(["git", "-C", str(repo), "checkout", "-q", "--detach", COMMIT], check=True)
try:
    for agent, model in WHO:
        rows = []
        for question, wanted in ASKS:
            rows.append(ask(repo, agent, model, question, wanted)); print(json.dumps({"agent": agent, "model": model, "question": question[:60], **rows[-1]}), flush=True)
        print(json.dumps({"agent": agent, "model": model, "all_found": sum(row["found"] == row["of"] for row in rows), "questions": len(rows),
                          **{key: sum(row[key] for row in rows) for key in ("found", "of", "seconds", "tokens_new", "tokens_reread", "tokens_out")}}), flush=True)
finally: unload(call, repo); shutil.rmtree(repo, ignore_errors=True)
