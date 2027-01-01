"""Does a coordinator hand broad searching to Explore, and does the answer hold up?

Run on the OpenCode server:  OC_PASSWORD=... python3 explore_check.py http://127.0.0.1:4096 <scratch dir> provider/model [provider/model ...]
EXPLORE_MODEL=provider/model stands in for the owner's Explore model in the test folder (default: the model under test), so a
local model isn't loaded by accident. TIMES=3 repeats it. NOTE="..." puts a
sentence in the test project's AGENTS.md, to try a wording first. "search" needs a look across many files and should use Explore. "small"
is one known file and should not. Prints who did the look-ups. Deletes its own sessions and folder afterwards.
"""
import base64, json, os, shutil, subprocess, sys, time, urllib.parse, urllib.request
from pathlib import Path
from uuid import uuid4

from loaded_folders import unload

BASE, SCRATCH, MODELS = sys.argv[1].rstrip("/"), Path(sys.argv[2]), sys.argv[3:]
AUTH = "Basic " + base64.b64encode(f"opencode:{os.environ['OC_PASSWORD']}".encode()).decode()
LOOKUPS = {"read", "grep", "glob", "shell", "execute"}
SENDERS = {"billing/dunning": "mailer.send", "accounts/welcome": "deliver_mail", "reports/weekly": "smtp_post", "support/escalate": "notify_by_email"}
ASKS = {
    "search": "Which parts of this project send email to customers? They don't all call it the same thing. List each file, and tell me which ones skip the unsubscribe check. Don't change anything.",
    "small": "What port does config/server.json use?",
}


def call(method, path, body=None):
    request = urllib.request.Request(BASE + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                     headers={"authorization": AUTH, "content-type": "application/json"})
    with urllib.request.urlopen(request, timeout=60) as response: raw = response.read()
    return json.loads(raw) if raw else {}


children = lambda sid: call("GET", "/api/session?limit=50&parentID=" + urllib.parse.quote(sid))["data"]
messages = lambda sid: sorted(call("GET", f"/api/session/{sid}/message?limit=200")["data"], key=lambda m: m.get("time", {}).get("created", 0))
said = lambda sid: [" ".join(p.get("text", "") for p in m["content"] if p.get("type") == "text") for m in messages(sid) if m["type"] == "assistant"]
tools = lambda sid: [p.get("name") for m in messages(sid) if m["type"] == "assistant" for p in m["content"] if p.get("type") == "tool"]


def project(model):
    repo = SCRATCH / f"explore-{uuid4().hex[:8]}"
    for area in ["billing", "accounts", "reports", "support", "search", "catalog", "orders", "shipping"]:
        (repo / area).mkdir(parents=True)
        for i in range(8): (repo / area / f"part_{i}.py").write_text(f'"""{area} helper {i}."""\n\n\ndef step_{i}(rows):\n    return [row for row in rows if row.get("{area}_{i}")]\n')
    for number, (name, function) in enumerate(SENDERS.items()):
        check = "    if customer.unsubscribed:\n        return\n" if number % 2 == 0 else ""
        (repo / f"{name}.py").write_text(f"def run(customer, body):\n{check}    {function}(customer.address, body)\n")
    (repo / "config").mkdir(); (repo / "config/server.json").write_text('{"port": 8471}\n')
    (repo / "opencode.json").write_text(json.dumps({"agents": {"explore": {"model": os.environ.get("EXPLORE_MODEL", model)}}}))
    if os.environ.get("NOTE"): (repo / "AGENTS.md").write_text(os.environ["NOTE"] + "\n")
    subprocess.run(["git", "init", "-qb", "main", str(repo)], check=True)
    return repo


def case(model, kind):
    provider, name = model.split("/", 1); repo = project(model)
    sid = call("POST", "/api/session", {"title": "Explore check", "location": {"directory": str(repo)}, "model": {"providerID": provider, "id": name}})["data"]["id"]
    try:
        call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"}); started = time.time()
        call("POST", f"/api/session/{sid}/prompt", {"text": ASKS[kind], "id": "msg_" + str(uuid4()), "files": []})
        seen, still = None, time.time()
        while time.time() - started < 180 and time.time() - still < 20:
            state = json.dumps([messages(one) for one in [sid, *(kid["id"] for kid in children(sid))]])
            if state != seen: seen, still = state, time.time()
            time.sleep(2)
        kids, answer = children(sid), (said(sid) or [""])[-1]
        right = all(f"{one.split('/')[1]}" in answer for one in SENDERS) if kind == "search" else "8471" in answer
        explored = [kid for kid in kids if kid.get("agent") == "explore"]
        print(json.dumps({"model": model, "case": kind, "right": right, "as_wanted": bool(explored) == (kind == "search"),
                          "helpers": [{"agent": kid.get("agent"), "model": (kid.get("model") or {}).get("id"), "outcome": kid.get("outcome"), "lookups": sum(t in LOOKUPS for t in tools(kid["id"]))} for kid in kids],
                          "own_lookups": sum(t in LOOKUPS for t in tools(sid)), "seconds": round(still - started), "answer": answer[:400]}), flush=True)
    finally:
        for one in [*(kid["id"] for kid in children(sid)), sid]: call("POST", f"/api/session/{one}/interrupt", {}); call("DELETE", f"/api/session/{one}")
        time.sleep(1); unload(call, repo); shutil.rmtree(repo, ignore_errors=True)


for model in MODELS:
    for _ in range(int(os.environ.get("TIMES", "1"))):
        for kind in os.environ.get("ONLY", "search,small").split(","): case(model, kind)
