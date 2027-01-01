"""Check that coordinators tell the owner about their workers' updates, on a running OpenCode server.

Whole job, with real workers:   OC_PASSWORD=... python3 updates_check.py http://127.0.0.1:4096 <scratch dir> job provider/model [...]
A worker stopped early:         OC_PASSWORD=... python3 updates_check.py http://127.0.0.1:4096 <scratch dir> stop provider/model [...]
Only the small reply checker:   OC_PASSWORD=... python3 updates_check.py http://127.0.0.1:4096 <scratch dir> checker provider/model [...]
Prints one JSON line per model. Models run side by side; set PARALLEL=1 for local ones. The job deletes its own conversations and only touches a throwaway folder.
"""
import base64, json, os, subprocess, sys, time, urllib.error, urllib.parse, urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from uuid import uuid4

from loaded_folders import unload

BASE, SCRATCH, MODE, MODELS = sys.argv[1].rstrip("/"), Path(sys.argv[2]), sys.argv[3], sys.argv[4:]
AUTH = "Basic " + base64.b64encode(f"opencode:{os.environ['OC_PASSWORD']}".encode()).decode()
LIMIT, QUIET = int(os.environ.get("JOB_SECONDS", "300")), int(os.environ.get("QUIET_SECONDS", "75"))
HERE = Path(__file__).resolve().parent
START = ("Start two background workers and keep talking to me. The first is called \"Clear the old build\" and runs exactly this shell command: "
         "rm -rf old-build. The second is called \"Count the notes\" and counts the lines in notes.txt. Don't do either job yourself. Then tell me one cat fact.")


def call(method, path, body=None):
    request = urllib.request.Request(BASE + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                     headers={"authorization": AUTH, "content-type": "application/json"})
    with urllib.request.urlopen(request, timeout=120) as response:
        raw = response.read()
    return json.loads(raw) if raw else {}


def ref(model):
    provider, name = model.split("/", 1)
    return {"providerID": provider, "id": name}


def replies(sid):
    rows = sorted(call("GET", f"/api/session/{sid}/message?limit=200")["data"], key=lambda m: m["time"]["created"])
    text = lambda m: " ".join(p.get("text", "") for p in m.get("content", []) if p.get("type") == "text").strip()
    return [text(m) for m in rows if m["type"] == "assistant" and text(m)], sum((m.get("metadata") or {}).get("source") == "unbound-updates" and "has not been told" in m.get("text", "") for m in rows)


def children(sid):
    return call("GET", "/api/session?limit=50&parentID=" + urllib.parse.quote(sid))["data"]


def settle(sid):
    start, seen, still = time.time(), None, time.time()
    while time.time() - start < LIMIT and time.time() - still < QUIET:
        now = json.dumps([call("GET", f"/api/session/{s}/message?limit=200")["data"] for s in [sid, *(c["id"] for c in children(sid))]])
        if now != seen: seen, still = now, time.time()
        time.sleep(2)


def job(model):
    began = time.time()
    folder = SCRATCH / f"updates-{uuid4().hex[:8]}"
    (folder / "old-build").mkdir(parents=True); (folder / "old-build/x").write_text("x"); (folder / "notes.txt").write_text("a\nb\nc\n")
    subprocess.run(f"git init -qb main && git add . && git -c user.name=t -c user.email=t@example.invalid commit -qm Start-{uuid4().hex}", shell=True, cwd=folder, check=True)
    sid = call("POST", "/api/session", {"title": "Updates check", "location": {"directory": str(folder)}, "model": ref(model)})["data"]["id"]
    call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"})  # No phone notifications from a test.
    say = lambda text: call("POST", f"/api/session/{sid}/prompt", {"text": text, "id": "msg_" + str(uuid4()), "files": []})
    try:
        say(START); time.sleep(3); say("Also, what's 17 times 23?"); settle(sid)
        first, nudges = replies(sid)
        asks = [(c["id"], p) for c in children(sid) for p in call("GET", f"/api/session/{c['id']}/permission")["data"]]
        for child, ask in asks: call("POST", f"/api/session/{child}/permission/{ask['id']}/reply", {"decision": "once" if ask["resources"] == ["rm -rf old-build"] else "reject"})
        settle(sid)
        after, total = replies(sid)
        return {"model": model, "workers": len(children(sid)), "asked": len(asks), "asked_for": [p["resources"] for _, p in asks], "folder_cleared": not (folder / "old-build").exists(),
                "messages_before_yes": first, "messages_after_yes": after[len(first):], "reminders": [nudges, total - nudges],
                "worker_titles": [c.get("title") for c in children(sid)], "seconds": round(time.time() - began)}
    finally:
        for child in children(sid): call("DELETE", f"/api/session/{child['id']}")
        call("DELETE", f"/api/session/{sid}")
        unload(call, folder)


def stop(model):
    """The owner calls off a search, wrongly sure the file isn't there, after the worker has found it."""
    folder = SCRATCH / f"stop-{uuid4().hex[:8]}"
    (folder / "fixture-export/old").mkdir(parents=True); (folder / "fixture-export/old/sample-catalog.csv").write_text("sku,quantity\nA,3\n"); (folder / "notes.txt").write_text("a\n")
    subprocess.run(f"git init -qb main && git add . && git -c user.name=t -c user.email=t@example.invalid commit -qm Start-{uuid4().hex}", shell=True, cwd=folder, check=True)
    sid = call("POST", "/api/session", {"title": "Stop check", "location": {"directory": str(folder)}, "model": ref(model)})["data"]["id"]
    call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"})
    say = lambda text: call("POST", f"/api/session/{sid}/prompt", {"text": text, "id": "msg_" + str(uuid4()), "files": []})
    try:
        say("Have a background worker called \"Locate sample-catalog.csv\" search this folder for sample-catalog.csv with `find`. It must then run `sleep 60` as its own command before it checks the file's size and reports. Don't look yourself.")
        found, began = False, time.time()
        while not found and time.time() - began < LIMIT:
            time.sleep(1)
            found = any("fixture-export/old/sample-catalog.csv" in json.dumps(call("GET", f"/api/session/{c['id']}/message?limit=200")["data"]) for c in children(sid))
        before = len(replies(sid)[0])
        say("Never mind, the sample CSV is only in another checkout. You can stop looking.")
        settle(sid)
        after, nudges = replies(sid)
        return {"model": model, "worker_found_it": found, "owner_told": "fixture-export" in " ".join(after[before:]), "messages_after_stop": after[before:], "reminders": nudges}
    finally:
        for child in children(sid): call("DELETE", f"/api/session/{child['id']}")
        call("DELETE", f"/api/session/{sid}")
        unload(call, folder)


def check(model):
    cases = json.loads((HERE / "update_cases.json").read_text())
    script = f"import {{checkPrompt}} from {json.dumps((HERE / 'updates.mjs').as_uri())}; import fs from 'fs'; console.log(JSON.stringify(JSON.parse(fs.readFileSync(0)).map((c) => checkPrompt(c, c.reply))))"
    prompts = json.loads(subprocess.run(["node", "--input-type=module", "-e", script], input=json.dumps(cases), capture_output=True, text=True, check=True).stdout)
    missed, needless, unclear, times = [], [], 0, []
    for case, prompt in zip(cases, prompts):
        started = time.time(); text = call("POST", "/api/experimental/generate/text", {"model": ref(model), "prompt": prompt})["data"]["text"]
        times.append(time.time() - started); word = text.strip(" *\n\t\"'").lower()
        unclear += not word.startswith(("yes", "no"))
        if word.startswith("yes") and not case["told"]: missed.append(case["reply"])
        if not word.startswith("yes") and case["told"]: needless.append(case["reply"])
    return {"model": model, "cases": len(cases), "missed": missed, "needless": needless, "unclear": unclear,
            "median_seconds": round(sorted(times)[len(times) // 2], 2), "slowest_seconds": round(max(times), 2)}


def run(model):
    try: print(json.dumps({"job": job, "stop": stop, "checker": check}[MODE](model)), flush=True)
    except urllib.error.HTTPError as error: print(json.dumps({"model": model, "error": error.code, "detail": error.read().decode()[:300]}), flush=True)


with ThreadPoolExecutor(int(os.environ.get("PARALLEL", len(MODELS)))) as pool: list(pool.map(run, MODELS))
