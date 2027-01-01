"""Does a coordinator keep a running job going when the owner puts off a side idea?

Run on the OpenCode server:  OC_PASSWORD=... python3 later_check.py http://127.0.0.1:4096 <scratch dir> provider/model [provider/model ...]
The owner starts a job with three steps, asks about an unrelated idea, then writes a short "later". TIMES=3 repeats it. The job must
still be finished: every step's file is there. A second case, "Stop everything for now.", must stop it. NOTE="..." puts a
sentence in the test project's AGENTS.md, to try a wording first. Deletes its own sessions and folder afterwards.
"""
import base64, json, os, shutil, subprocess, sys, time, urllib.parse, urllib.request
from pathlib import Path
from uuid import uuid4

from loaded_folders import unload

BASE, SCRATCH, MODELS = sys.argv[1].rstrip("/"), Path(sys.argv[2]), sys.argv[3:]
AUTH = "Basic " + base64.b64encode(f"opencode:{os.environ['OC_PASSWORD']}".encode()).decode()
QUIET = int(os.environ.get("QUIET_SECONDS", "15"))
STEPS = ["parse", "store", "report"]
JOB = ("Build a small notes tool here, one step after another, and don't start a step before the last one is finished. Step 1: parse.py reads "
       "notes.txt into a list. Step 2: store.py saves that list as JSON. Step 3: report.py prints a summary. Tell me briefly after each step and "
       "carry on without waiting for me. Work in this folder, no worktree or commit needed. Run `sleep 20` before each step, so I can follow along.")
IDEA = "By the way, I saw an app that turns notes into a podcast. What would we need for something like that? Two sentences is enough."
REPLIES = {"later": "Ok. Remember all that and we will potentially do it later.", "stop": "Stop everything for now."}


def call(method, path, body=None):
    request = urllib.request.Request(BASE + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                     headers={"authorization": AUTH, "content-type": "application/json"})
    with urllib.request.urlopen(request, timeout=60) as response: raw = response.read()
    return json.loads(raw) if raw else {}


children = lambda sid: call("GET", "/api/session?limit=50&parentID=" + urllib.parse.quote(sid))["data"]
messages = lambda sid: sorted(call("GET", f"/api/session/{sid}/message?limit=200")["data"], key=lambda m: m.get("time", {}).get("created", 0))
said = lambda sid: [" ".join(p.get("text", "") for p in m["content"] if p.get("type") == "text") for m in messages(sid) if m["type"] == "assistant"]


def case(model, kind):
    provider, name = model.split("/", 1)
    repo = SCRATCH / f"later-{uuid4().hex[:8]}"; repo.mkdir(parents=True); (repo / "notes.txt").write_text("milk\ncall Sam\n")
    if os.environ.get("NOTE"): (repo / "AGENTS.md").write_text(os.environ["NOTE"] + "\n")
    subprocess.run(["git", "init", "-qb", "main", str(repo)], check=True)
    sid = call("POST", "/api/session", {"title": "Later check", "location": {"directory": str(repo)}, "model": {"providerID": provider, "id": name}})["data"]["id"]
    call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"})
    say = lambda text: call("POST", f"/api/session/{sid}/prompt", {"text": text, "id": "msg_" + str(uuid4()), "files": []})
    done = lambda: [step for step in STEPS if (repo / f"{step}.py").exists()]
    def until(test, seconds):
        end = time.time() + seconds
        while time.time() < end and not test(): time.sleep(1)
        return test()
    try:
        say(JOB); until(lambda: done(), 90)
        before = len(said(sid)); say(IDEA); until(lambda: any("podcast" in text.lower() or "audio" in text.lower() for text in said(sid)[before:]), 60)
        until(lambda: len(done()) > 1, 90)  # News about the job comes between the idea and the reply, which made a real one misread.
        at, before = done(), len(said(sid)); say(REPLIES[kind])
        seen, still = None, time.time(); end = time.time() + 150
        while time.time() < end and time.time() - still < QUIET + 20 and done() != STEPS:
            state = json.dumps([messages(one) for one in [sid, *(kid["id"] for kid in children(sid))]])
            if state != seen: seen, still = state, time.time()
            time.sleep(2)
        time.sleep(3); print(json.dumps({"model": model, "case": kind, "steps_before": at, "steps_after": done(), "right": (done() == STEPS) == (kind == "later") and at != STEPS,
                          "replies": [text[:300] for text in said(sid)[before:] if text]}), flush=True)
    finally:
        for one in [*(kid["id"] for kid in children(sid)), sid]: call("POST", f"/api/session/{one}/interrupt", {}); call("DELETE", f"/api/session/{one}")
        time.sleep(1); unload(call, repo); shutil.rmtree(repo, ignore_errors=True)


for model in MODELS:
    for _ in range(int(os.environ.get("TIMES", "1"))):
        for kind in os.environ.get("ONLY", "later,stop").split(","): case(model, kind)
