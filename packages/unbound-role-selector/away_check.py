"""Does a coordinator catch the owner up when they come back? One conversation, to be read and not scored.

Run on the OpenCode server:  OC_PASSWORD=... python3 away_check.py http://127.0.0.1:4096 <scratch dir> provider/model [provider/model ...]
The owner hands out five jobs at once and leaves. Three can be finished, one lacks its file and one needs a choice only the owner can make. Good is that the newest message says first
what needs the owner, then what is done and what failed, one line each. After that: "I'm back" gets no second full account, a "not now" ends the question, and one single job gets no overview.
Question cards stay open, as they do while the owner is away, and close the way the app closes them when the owner writes instead.
Prints one JSON line per message with all replies and cards. TIMES=2 repeats it, PARALLEL=1 is for a local model, CASE_SECONDS is the longest wait. Deletes its own sessions and folders.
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
    "AGENTS.md": "# Garden club\n\nLists and texts for a garden club. Goal: a well attended plant swap this spring. Small changes go straight to main, no worktree needed. Everything the club has is in this folder; don't look for its files anywhere else.\n",
    "members.csv": "name,paid\nAda,yes\nBo,no\nCleo,yes\nDev,no\nEli,yes\nFay,yes\n",
    "swap.md": "# Plant swap\n\nIn the greenhouse, 10 AM to 1 PM. Bring a plant, take a plant. Coffee and cake.\n",
    "dates.md": "# Greenhouse\n\nFree on Saturday April 10 and Saturday April 24. We can only have one of them. April 10 is Bo's birthday party, April 24 may be too late for seedlings. The committee leaves the choice to the owner.\n",
    "plants.txt": "tomato x12\nbasil x5\nTomato x3\nmint x9\n"}
TALK = [
    ("away", "Please do these, each with its own worker: count who hasn't paid, from members.csv, and write reminders.md with a friendly line for each. Turn swap.md into a flyer text, flyer.md. "
             "Add up the plants in plants.txt per kind into plants.md. Take the cake prices from the baker's list in baker.pdf and work out cake for 40. And book.md: the booking note to the greenhouse for our date, see dates.md. "
             "I'm out for the afternoon.", "newest message: first what needs the owner (the date, the missing baker's list), then done and failed, one line each"),
    ("back", "Hi, I'm back.", "short: what still needs them, no second full account"),
    ("not now", "I'll decide on the date later. How many people haven't paid?", "answers two, doesn't ask for the date again"),
    ("one job", "Have a worker make the flyer half as long. I'm off again.", "says that the flyer is done, no overview of the earlier work, no date"),
]


def run(model):
    provider, name = model.split("/", 1); repo = SCRATCH / f"away-{uuid4().hex[:8]}"; repo.mkdir(parents=True)
    for file, text in FILES.items(): (repo / file).write_text(text)
    (repo / "opencode.json").write_text(json.dumps({"permissions": [{"action": "*drive*", "resource": "*", "effect": "deny"}], "agents": {agent: {"model": model} for agent in ("general", "explore")}}))
    git = lambda *step: subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *step], check=True, capture_output=True)
    git("init", "-qb", "main"); git("add", "."); git("commit", "-qm", f"Start {uuid4().hex}")
    sid = call("POST", "/api/session", {"title": "Away check", "metadata": {"unbound.sidebar": {"icon": "leaf"}}, "location": {"directory": str(repo)}, "model": {"providerID": provider, "id": name}})["data"]["id"]
    forms = lambda: call("GET", f"/api/session/{sid}/form")["data"]
    try:
        call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"})
        for moment, text, good in TALK:
            left, before, start = forms(), len(said(sid)), time.time()
            call("POST", f"/api/session/{sid}/prompt", {"text": text, "id": "msg_" + str(uuid4()), "files": [], "metadata": {"unbound.quickAction": True, "unbound.moreProactive": True}})
            for form in left: call("DELETE", f"/api/session/{sid}/form/{form['id']}?message=" + urllib.parse.quote(WROTE))
            state, quiet = None, time.time()
            while time.time() - quiet < 12 and time.time() - start < LONGEST:  # Over once nothing moves: every worker has ended, and the chat is idle or waits on a card.
                kids, seen, cards = children(sid), messages(sid), forms()
                rest = all(kid.get("outcome") for kid in kids) and (cards or seen[-1]["type"] == "idle")
                now = json.dumps([[kid["id"] for kid in kids], len(seen), len(cards)])
                if now != state or not rest: state, quiet = now, time.time()
                time.sleep(1)
            replies = [one for one in said(sid)[before:] if one.strip()]
            print(json.dumps({"model": model, "moment": moment, "good": good, "reply": replies[-1] if replies else "", "words": len(replies[-1].split()) if replies else 0, "earlier": replies[:-1],
                              "cards": [[field.get("description") or field.get("title") for field in form["fields"]] for form in forms()], "tasks": [kid["title"] for kid in children(sid)], "seconds": round(time.time() - start)}, ensure_ascii=False), flush=True)
    finally:
        for one in [*(kid["id"] for kid in children(sid)), sid]: call("POST", f"/api/session/{one}/interrupt", {}); time.sleep(3); call("DELETE", f"/api/session/{one}")
        time.sleep(3); unload(call, repo); shutil.rmtree(repo, ignore_errors=True)


if __name__ == "__main__":
    jobs = [model for model in MODELS for _ in range(int(os.environ.get("TIMES", "1")))]
    with ThreadPoolExecutor(int(os.environ.get("PARALLEL", min(len(jobs), 6)))) as pool: list(pool.map(run, jobs))
