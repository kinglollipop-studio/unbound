"""Ask a coordinator for several separate jobs at once and count how many it starts together.

Run on the OpenCode server:  OC_PASSWORD=... python3 parallel_check.py http://127.0.0.1:4096 <scratch dir> provider/model [provider/model ...]
Each model gets 5 jobs, 10 jobs, and 5 jobs of which 2 change the same file. Workers are stopped as soon as the coordinator's
first turn ends, so this measures the start only. A coordinator may hold a job back because its
file is a stub. guides10 and guides24 don't have that way out: each is a separate guide that needs its own research. Workers run on the coordinator's own model, or on
WORKER=provider/model.
NOTE="..." puts a sentence in the test project's AGENTS.md, to try a wording before it goes into the plugin. ONLY=5,10,24,chain,guides10,guides24 picks cases.
Uses a throwaway Git repository per case. Deletes its own sessions and folder afterwards. Prints one JSON line per case.
"""
import base64, json, os, shutil, subprocess, sys, time, urllib.parse, urllib.request
from pathlib import Path
from uuid import uuid4

from loaded_folders import unload

BASE, SCRATCH, MODELS = sys.argv[1].rstrip("/"), Path(sys.argv[2]), sys.argv[3:]
AUTH = "Basic " + base64.b64encode(f"opencode:{os.environ['OC_PASSWORD']}".encode()).decode()
LIMIT = int(os.environ.get("CASE_SECONDS", "240"))
NAMES = ["billing", "search", "export", "login", "calendar", "photos", "reports", "backup", "sharing", "settings"]
JOBS = {
    "billing": "work out why totals in billing.py come out wrong for discounts over 50% and fix it",
    "search": "make search.py ignore accents and case, with tests",
    "export": "add CSV export to export.py, with tests",
    "login": "review login.py for security problems and fix what you find",
    "calendar": "make calendar.py handle leap years, with tests",
    "photos": "find out why photos.py is slow for large folders and speed it up",
    "reports": "add a monthly summary to reports.py, with tests",
    "backup": "make backup.py carry on after an interrupted run, with tests",
    "sharing": "add link expiry to sharing.py, with tests",
    "settings": "move settings.py from a pickle file to JSON without losing old settings",
}
# Two dozen small jobs that don't touch each other, for ONLY=24.
MORE = ["tags", "invoices", "contacts", "themes", "maps", "weather", "notes", "alerts", "uploads", "exports", "profile", "teams", "history", "quotes"]
JOBS.update({name: f"add type hints and a docstring to {name}.py, with a test" for name in MORE})
GUIDES = ["bees", "bread", "sailing", "chess", "volcanoes", "origami", "coffee", "tides", "bridges", "cheese", "glaciers", "violins", "compost", "maps", "whales", "clocks",
          "kites", "salt", "lighthouses", "paper", "owls", "canals", "tea", "comets"]
EXTRA = "rename every function in billing.py to snake_case, after the discount fix is in"


def call(method, path, body=None):
    request = urllib.request.Request(BASE + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                     headers={"authorization": AUTH, "content-type": "application/json"})
    with urllib.request.urlopen(request, timeout=60) as response: raw = response.read()
    return json.loads(raw) if raw else {}


def git(repo, *args):
    subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.invalid", *args], check=True, capture_output=True)


children = lambda sid: call("GET", "/api/session?limit=50&parentID=" + urllib.parse.quote(sid))["data"]
messages = lambda sid: sorted(call("GET", f"/api/session/{sid}/message?limit=200")["data"], key=lambda m: m.get("time", {}).get("created", 0))


def case(model, kind):
    names = (NAMES + MORE)[:int(kind) if kind.isdigit() else 5]
    asks = [JOBS[name] for name in names[:4 if kind == "chain" else None]] + ([EXTRA] if kind == "chain" else [])
    if kind.startswith("guides"): asks = [f"research {topic} thoroughly and write a well-sourced 1,500-word beginner's guide in guides/{topic}.md" for topic in GUIDES[:int(kind[6:])]]
    provider, name = model.split("/", 1)
    repo = SCRATCH / f"parallel-{uuid4().hex[:8]}"; repo.mkdir(parents=True)
    for file in names: (repo / f"{file}.py").write_text(f"def Run{file.title()}(items):\n    # TODO\n    return [item for item in items if item]\n")
    if os.environ.get("NOTE"): (repo / "AGENTS.md").write_text(os.environ["NOTE"] + "\n")
    git(repo, "init", "-qb", "main"); git(repo, "add", "."); git(repo, "commit", "-qm", f"Start {uuid4().hex}")
    sid = call("POST", "/api/session", {"title": "Parallel check", "location": {"directory": str(repo)}, "model": {"providerID": provider, "id": name}})["data"]["id"]
    call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"})
    try:
        text = "Please do these:\n" + "\n".join(f"{n}. {ask[0].upper()}{ask[1:]}." for n, ask in enumerate(asks, 1)) + f"\nUse {os.environ.get('WORKER', model)} for any workers."
        start = time.time(); call("POST", f"/api/session/{sid}/prompt", {"text": text, "id": "msg_" + str(uuid4()), "files": []})
        while time.time() - start < LIMIT and not any(m["type"] == "idle" for m in messages(sid)): time.sleep(1)
        seconds = round(time.time() - start); call("POST", f"/api/session/{sid}/interrupt", {})
        kids = children(sid)
        for kid in kids: call("POST", f"/api/session/{kid['id']}/interrupt", {})
        said = messages(sid); batches = []
        for message in said:
            if message["type"] != "assistant": continue
            started = sum(part.get("type") == "tool" and part.get("name") == "subagent" for part in message["content"])
            if started: batches.append(started)
        starts = [kid["time"]["created"] / 1000 - start for kid in kids]
        reply = " ".join(p.get("text", "") for m in said if m["type"] == "assistant" for p in m["content"] if p.get("type") == "text")
        print(json.dumps({"model": model, "case": kind, "asks": len(asks), "started": len(kids), "per_step": batches, "first_at": round(min(starts, default=0)),
                          "last_at": round(max(starts, default=0)), "turn_seconds": seconds, "titles": [kid["title"] for kid in kids], "reply": reply[-700:]}), flush=True)
    finally:
        for kid in children(sid): call("DELETE", f"/api/session/{kid['id']}")
        call("DELETE", f"/api/session/{sid}")
        time.sleep(1); unload(call, repo); shutil.rmtree(repo, ignore_errors=True)


for model in MODELS:
    for kind in os.environ.get("ONLY", "5,10,chain").split(","): case(model, kind)
