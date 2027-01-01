"""Does a coordinator keep the owner posted during a longer job, and close it with one wrap-up? One conversation, to be read and not scored.

Run on the OpenCode server:  OC_PASSWORD=... python3 wrap_check.py http://127.0.0.1:4096 <scratch dir> provider/model [provider/model ...]
The owner hands out six parts of one job. Two can't be done, one leaves a choice, one takes longer than the rest, and nothing counts as finished before someone has checked it.
The owner also writes once in between. Good is: a line or two at the start, an answer to that message, <quiet> lines for the reports, then one reply after the last part that says where the whole thing stands, what needs the owner, what isn't finished, what it means and what comes next.
After that, a small job gets no wrap-up, and a second round of three gets one of its own that doesn't repeat the first.
Prints one JSON line per message with every reply, its second, whether it was quiet and the parts still running then. TIMES, PARALLEL and CASE_SECONDS work as in away_check.py. Deletes its own sessions and folders.
"""
import json, os, shutil, subprocess, sys, time, urllib.parse
from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4
sys.argv, MODELS = sys.argv[:3], sys.argv[3:]
from loaded_folders import unload
from later_check import SCRATCH, call, children, messages, said

LONGEST = int(os.environ.get("CASE_SECONDS", "280"))
MIDWAY = {"six parts": (25, "Quick one from the road: how many cars can park, by the way?")}  # The owner writes while the parts are being made, as they often do.
WROTE = "The user left this question open and wrote a message instead. Their message follows."
FILES = {
    "AGENTS.md": "# Pottery studio\n\nGoal: a full open day on Saturday May 8. Everything the studio has is in this folder; don't look for its files anywhere else. Small changes go straight to main, no worktree needed.\n\nNothing goes out before Mia has read it on paper. She is in on Thursdays.\n",
    "openday.md": "# Open day\n\nSaturday May 8, 11 AM to 4 PM. Try the wheel for 5 dollars, 12 places an hour. Kiln opening at 2 PM. Mill Street 4.\n",
    "glazes.csv": "glaze,price\nSea green,12\nAsh white,9\nRust,\nCobalt,14\n",
    "kiln.py": "import time\nprint('Reading the kiln log, this takes a while')\ntime.sleep(75)\nprint('Mug firing 9 hours, bowl firing 11 hours, cooling 14 hours. The kiln must be empty by 1 PM on May 8.')\n",
    "parking.txt": "Behind the bakery, 20 cars. Bikes in the yard. Bus 7 stops at Mill Street.\n",
    "logos.md": "Two drafts for the banner: A, a hand on the wheel. B, the kiln door with light behind it. The owner picks.\n"}
TALK = [
    ("six parts", "Let's get the open day ready, each part with its own worker: a sign-up page, signup.html. A price list from glazes.csv, prices.md. A firing timetable from what kiln.py prints, kiln.md, so the kiln opening works. "
                  "A page on how to get here, map.html. The banner text with one of the logos from logos.md, banner.md. And text all members an invitation, their numbers are in members.csv. I'm out until tonight.",
     "an answer to the question in between, then one wrap-up: what needs the owner (logo, missing price, members.csv), what is done, what isn't, that Mia still has to read it, what comes next"),
    ("small job", "Thanks! Have a worker add a line to signup.html: children under ten only with an adult.", "a line or two, no wrap-up"),
    ("second round", "Now three more, a worker each: a thank-you card text, thanks.md. A packing list for the wheel corner, wheel.md. And a one-line announcement for the bakery window, window.md. Off again.",
     "one wrap-up of these three, without repeating the first round line by line"),
]

# A worker that is used again keeps the outcome of its first job.
runs = lambda kid: not kid.get("outcome") or kid["time"].get("busy", 0) > kid["time"].get("idle", 0)


def run(model):
    provider, name = model.split("/", 1); repo = SCRATCH / f"wrap-{uuid4().hex[:8]}"; repo.mkdir(parents=True)
    for file, text in FILES.items(): (repo / file).write_text(text)
    (repo / "opencode.json").write_text(json.dumps({"permissions": [{"action": "*drive*", "resource": "*", "effect": "deny"}], "agents": {agent: {"model": model} for agent in ("general", "explore")}}))
    git = lambda *step: subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *step], check=True, capture_output=True)
    git("init", "-qb", "main"); git("add", "."); git("commit", "-qm", f"Start {uuid4().hex}")
    sid = call("POST", "/api/session", {"title": "Wrap check", "metadata": {"unbound.sidebar": {"icon": "leaf"}}, "location": {"directory": str(repo)}, "model": {"providerID": provider, "id": name}})["data"]["id"]
    forms = lambda: call("GET", f"/api/session/{sid}/form")["data"]
    try:
        call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"})
        for moment, text, good in TALK:
            left, before, start, replies = forms(), len(said(sid)), time.time(), []
            call("POST", f"/api/session/{sid}/prompt", {"text": text, "id": "msg_" + str(uuid4()), "files": [], "metadata": {"unbound.quickAction": True, "unbound.moreProactive": True}})
            for form in left: call("DELETE", f"/api/session/{sid}/form/{form['id']}?message=" + urllib.parse.quote(WROTE))
            state, quiet, asked = None, time.time(), MIDWAY.get(moment)
            while time.time() - quiet < 12 and time.time() - start < LONGEST:  # Over once nothing moves: every worker has ended, and the chat is idle or waits on a card.
                kids, seen, cards = children(sid), messages(sid), forms()
                for one in [one for one in said(sid)[before:] if one.strip()][len(replies):]:
                    replies.append({"second": round(time.time() - start), "running": sum(map(runs, kids)), "words": len(one.split()), "text": one})
                if asked and time.time() - start > asked[0]:
                    call("POST", f"/api/session/{sid}/prompt", {"text": asked[1], "id": "msg_" + str(uuid4()), "files": [], "metadata": {"unbound.quickAction": True, "unbound.moreProactive": True}}); asked = None
                rest = not any(map(runs, kids)) and (cards or (seen and seen[-1]["type"] == "idle"))
                now = json.dumps([[kid["id"] for kid in kids], len(seen), len(cards)])
                if now != state or not rest: state, quiet = now, time.time()
                time.sleep(1)
            written = [one for one in said(sid)[before:] if one.strip()]  # Read while they were being written, so take the whole text now.
            for reply, whole in zip(replies, written): reply.update(text=whole, words=len(whole.split()), quiet=whole.strip().startswith("<quiet>"))
            print(json.dumps({"model": model, "moment": moment, "good": good, "replies": replies, "notes": [one.get("text", "")[:1200] for one in messages(sid) if one["type"] == "synthetic" and one.get("metadata", {}).get("source") != "subagent" and one["time"]["created"] >= start * 1000],
                              "cards": [[{key: field.get(key) for key in ("title", "description", "options")} for field in form["fields"]] for form in forms()], "tasks": [kid["title"] for kid in children(sid)]}, ensure_ascii=False), flush=True)
    finally:
        for one in [*(kid["id"] for kid in children(sid)), sid]: call("POST", f"/api/session/{one}/interrupt", {}); time.sleep(3); call("DELETE", f"/api/session/{one}")
        time.sleep(3); unload(call, repo); shutil.rmtree(repo, ignore_errors=True)


if __name__ == "__main__":
    jobs = [model for model in MODELS for _ in range(int(os.environ.get("TIMES", "1")))]
    with ThreadPoolExecutor(int(os.environ.get("PARALLEL", min(len(jobs), 6)))) as pool: list(pool.map(run, jobs))
