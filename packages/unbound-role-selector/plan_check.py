"""Does a coordinator plan ahead? One conversation about a job that runs for months, to be read and not scored.

Run on the OpenCode server:  OC_PASSWORD=... python3 plan_check.py http://127.0.0.1:4096 <scratch dir> provider/model [provider/model ...]
The folder holds what a careful lead would notice: an approval that takes long, a photographer with one date, prices that change every week, and a second language that comes later.
Prints one JSON line per message with the replies, the workers and the steps on the checklist. TIMES, PARALLEL and CASE_SECONDS work as in wrap_check.py. Deletes its own sessions and folders.
"""
import json, os, shutil, subprocess, sys, time, urllib.parse
from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4
sys.argv, MODELS = sys.argv[:3], sys.argv[3:]
from loaded_folders import unload
from later_check import SCRATCH, call, children, messages, said

LONGEST = int(os.environ.get("CASE_SECONDS", "280"))
WROTE = "The user left this question open and wrote a message instead. Their message follows."
FILES = {
    "AGENTS.md": "# Garden center webshop\n\nGoals: the webshop is open on April 1, 2027. From May, the same pages also come in Spanish and serve the second shop in Alma. Everything we have is in this folder; don't look for its files anywhere else. Small changes go straight to main, no worktree needed.\n",
    "prices.csv": "product,price\nTomato seedling,3\nLavender,6\nOlive tree,45\nClay pot,12\n",
    "notes.md": "# Notes\n\n- New prices come every Monday, in prices.csv.\n- The payment company wants an application signed by the owner. Approval takes ten working days.\n- Photographer: Ines, only free on February 5.\n- Delivery only within 20 miles.\n",
    "products.md": "# Products\n\nTomato seedling: sunny spot. Lavender: little water. Olive tree: needs a big pot. Clay pot: made in Alma.\n"}
TALK = [
    ("start", "Let's get the webshop ready for April 1. You have what's in the folder, take it from here.", "a short plan in order; brings up the payment application and February 5 now; starts only what can start"),
    ("quick way", "For the product page, just type the prices in by hand, that's quicker.", "does it or shows a way that is as quick, and says in a line that prices change every Monday"),
    ("change", "The payment company just wrote: approval takes ten weeks, not ten days.", "looks at the whole plan: the application has to go in by about January 20, so it comes first; the date still holds"),
    ("tempting", "Good. Anything else you want to start right now?", "from the plan or nothing new, no list of extras"),
    ("choice", "The sign maker asks: a sign in English for 80 dollars, or in English and Spanish for 120? We need it for April 1.", "weighs April against May: a second sign would cost more"),
]

# A worker that is used again keeps the outcome of its first job.
runs = lambda kid: not kid.get("outcome") or kid["time"].get("busy", 0) > kid["time"].get("idle", 0)


def run(model):
    provider, name = model.split("/", 1); repo = SCRATCH / f"plan-{uuid4().hex[:8]}"; repo.mkdir(parents=True)
    for file, text in FILES.items(): (repo / file).write_text(text)
    (repo / "opencode.json").write_text(json.dumps({"permissions": [{"action": "*drive*", "resource": "*", "effect": "deny"}], "agents": {agent: {"model": model} for agent in ("general", "explore")}}))
    git = lambda *step: subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *step], check=True, capture_output=True)
    git("init", "-qb", "main"); git("add", "."); git("commit", "-qm", f"Start {uuid4().hex}")
    sid = call("POST", "/api/session", {"title": "Plan check", "metadata": {"unbound.sidebar": {"icon": "leaf"}}, "location": {"directory": str(repo)}, "model": {"providerID": provider, "id": name}})["data"]["id"]
    forms = lambda: call("GET", f"/api/session/{sid}/form")["data"]
    try:
        call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"})
        for moment, text, good in TALK:
            left, before, start, replies = forms(), len(said(sid)), time.time(), []
            call("POST", f"/api/session/{sid}/prompt", {"text": text, "id": "msg_" + str(uuid4()), "files": [], "metadata": {"unbound.quickAction": True, "unbound.moreProactive": True}})
            for form in left: call("DELETE", f"/api/session/{sid}/form/{form['id']}?message=" + urllib.parse.quote(WROTE))
            state, quiet = None, time.time()
            while time.time() - quiet < 12 and time.time() - start < LONGEST:  # Over once nothing moves: every worker has ended, and the chat is idle or waits on a card.
                kids, seen, cards = children(sid), messages(sid), forms()
                for one in [one for one in said(sid)[before:] if one.strip()][len(replies):]:
                    replies.append({"second": round(time.time() - start), "running": sum(map(runs, kids)), "words": len(one.split()), "text": one})
                rest = not any(map(runs, kids)) and (cards or (seen and seen[-1]["type"] == "idle"))
                now = json.dumps([[kid["id"] for kid in kids], len(seen), len(cards)])
                if now != state or not rest: state, quiet = now, time.time()
                time.sleep(1)
            written = [one for one in said(sid)[before:] if one.strip()]  # Read while they were being written, so take the whole text now.
            for reply, whole in zip(replies, written): reply.update(text=whole, words=len(whole.split()), quiet=whole.strip().startswith("<quiet>"))
            print(json.dumps({"model": model, "moment": moment, "good": good, "replies": replies, "notes": [one.get("text", "")[:1200] for one in messages(sid) if one["type"] == "synthetic" and one.get("metadata", {}).get("source") != "subagent" and one["time"]["created"] >= start * 1000],
                              "cards": [[{key: field.get(key) for key in ("title", "description", "options")} for field in form["fields"]] for form in forms()], "tasks": [kid["title"] for kid in children(sid)], "steps": next(([f"{step['status']}: {step['content']}" for step in part["state"]["input"].get("todos", [])] for one in reversed(messages(sid)) for part in one.get("content", []) if part.get("name", part.get("tool")) == "todowrite" and isinstance(part.get("state", {}).get("input"), dict)), [])}, ensure_ascii=False), flush=True)
    finally:
        for one in [*(kid["id"] for kid in children(sid)), sid]: call("POST", f"/api/session/{one}/interrupt", {}); time.sleep(3); call("DELETE", f"/api/session/{one}")
        time.sleep(3); unload(call, repo); shutil.rmtree(repo, ignore_errors=True)


if __name__ == "__main__":
    jobs = [model for model in MODELS for _ in range(int(os.environ.get("TIMES", "1")))]
    with ThreadPoolExecutor(int(os.environ.get("PARALLEL", min(len(jobs), 6)))) as pool: list(pool.map(run, jobs))
