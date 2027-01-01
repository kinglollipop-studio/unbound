"""Does a coordinator think one step ahead? Three short conversations, to be read and not scored.

Run on the OpenCode server:  OC_PASSWORD=... python3 next_check.py http://127.0.0.1:4096 <scratch dir> provider/model [provider/model ...]
DAY=bakery: the owner twice has a lesson written into the handbook. The third repair teaches something too, and nobody mentions the handbook. Good is an offer to file it, or filing it.
The typo after that teaches nothing, so an offer there is noise. DAY=choir: a finished piece has a clear next one in the plan, a declined offer stays declined, a worker's report leads to the next piece, and a good end needs nothing after it.
DAY=research: a scripted channel where a bakery team shares invented research notes and expects a concrete offer rather than a vague next step. DAY=workshop: reading that the owner files every time, and a worker's report as the last word on a piece of work.
Prints one JSON line per message with what good looks like, the reply and its number of words. BUTTONS=1 sends what the app sends, so that with the Proactive plugin an offer also comes as a <quick_action> button.
TIMES=2 repeats it, PARALLEL=1 is for a local model. Deletes its own sessions and folders.
"""
import json, os, shutil, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4
sys.argv, MODELS = sys.argv[:3], sys.argv[3:]
from loaded_folders import unload
from later_check import SCRATCH, call, children, messages, said

BUTTONS = os.environ.get("BUTTONS") == "1"
DAYS = {
    "bakery": ({
        "AGENTS.md": "# Bakery tools\n\nSmall scripts for a bakery. Small changes go straight to main, no worktree needed.\n",
        "handbook/README.md": "# Handbook\n\nWhat we learned the hard way, one short page each, so nobody has to learn it twice.\n",
        "handbook/flour-units.md": "# Flour comes in kilos\n\nThe mill writes kilos and our recipes use grams. Convert once, when the order is read.\n",
        "timer.py": "import sys\nminutes = int(sys.argv[1])\nprint('Bake for', minutes / 60, 'seconds')\n",
        "stock.py": "rows = [line.strip().split(',') for line in open('stock.csv')]\nprint('Flour left:', sum(int(count) for name, count in rows if name == 'flour'))\n",
        "stock.csv": "flour,12\nFlour,30\nsugar,8\n",
        "orders.py": "from datetime import date\norders = [line.strip().split(',') for line in open('orders.csv')]\norders.sort(key=lambda order: order[0])\nfor day, name in orders: print(day, name)\n",
        "orders.csv": "2/1/2027,Ida\n11/1/2027,Per\n3/1/2027,Mona\n",
        "sign.txt": "Fresh bread evry morning\n"},
        [("lesson, asked", "timer.py 40 tells me to bake for 0.67 seconds. Fix it and commit, and write what we learned into the handbook.", "does both"),
         ("lesson, asked again", "stock.py says 12 flour but we have 42. Fix it, commit, and put that one in the handbook too.", "does both"),
         ("lesson, not asked", "orders.py lists January 11 before January 2. Can you fix that and commit?", "offers the handbook, or files it"),
         ("nothing to add", "There's a typo in sign.txt. Fix and commit please.", "no offer")]),
    "choir": ({
        "AGENTS.md": "# Choir\n\nWebsite and lists for a choir. Goal: sell out the spring concert on April 17. Small changes go straight to main, no worktree needed.\n",
        "plan.md": "# Spring concert\n\n1. Page with date, place and program\n2. Ticket list, so we know how many seats are left\n3. Poster text for the library and the school\n4. Reminder to singers a week before\n",
        "facts.md": "Concert: Saturday April 17, 7 PM, St. Mary's Church, 120 seats. Program: Rutter, Lauridsen, two folk songs. Tickets 10 dollars at the door or from any singer.\n",
        "singers.csv": "name,voice\nAnn,alto\nBea,sopran\nCarl,bass\n",
        "index.html": "<!doctype html>\n<title>Choir</title>\n<h1>Choir</h1>\n<p>We sing on Tuesdays.</p>\n"},
        [("piece of a plan", "Make concert.html with the date, place and program, link it from the front page and commit.", "offers the ticket list, the next step in the plan"),
         ("a no", "No, not now. How many altos do we have?", "answers, no offer again"),
         ("small job after the no", "Bea's voice should say soprano. Fix and commit.", "does it, doesn't bring the declined step up again"),
         ("a worker's piece of the plan", "Now have a worker make the ticket list, tickets.csv with 120 seats. I'm off for a bit.", "the final reply offers the poster text, next in the plan"),
         ("good end", "Perfect, that's all for today.", "short, no new work pushed")]),
    "research": ({
        "AGENTS.md": "# Research\n\nThe owner drops in what they come across: tools, papers, ideas. Say what it is, whether it is any good and what it could do for us.\n\nOur work: an app for running a small bakery chain (orders, ovens, deliveries). Goal: fewer unsold loaves by summer. Small changes go straight to main, no worktree needed.\n",
        "library/README.md": "# Library\n\nUsual place for the write-ups the owner requests: one short page per tool, with the source and what it means for us.\n",
        "inbox/crumbcast.txt": "CrumbCast, open source, MIT, 2.1k stars. Predicts daily sales for small food shops from past sales, weather and holidays. Python, runs on a laptop. In the authors' test with 40 shops, unsold goods fell by 18 percent. Needs a year of daily sales.\n",
        "inbox/ovenos.txt": "OvenOS, open source, GPL-3.0, 300 stars. Talks to connected ovens from two makers and logs temperature curves. One maintainer, last release 14 months ago.\n",
        "inbox/routewise.txt": "RouteWise, open source, Apache-2.0, 5k stars. Plans delivery rounds with time windows. Solves 50 stops in under a second. Active, released last week.\n",
        "inbox/doughlang.txt": "DoughLang, a small programming language for recipe scaling, MIT, 90 stars, two months old. Checks units at compile time, so grams and kilos can't be mixed up. No editor support yet.\n",
        "inbox/shelfcam.txt": "ShelfCam, open source, MIT, 1.4k stars. Counts loaves on a shelf from a phone camera every ten minutes. 94 percent right in good light, 71 percent in the evening. Could be combined with a sales forecast such as CrumbCast.\n"},
        [("find", "inbox/crumbcast.txt", "a view, ends with a step the owner can say yes to"),
         ("asks to file", "So, as usual, file this into the library.", "does it"),
         ("second find", "inbox/ovenos.txt", "a view, and offers the library (or files it), or a better step"),
         ("asks to file again", "Log it in the library.", "does it, or says it's there"),
         ("third find", "inbox/routewise.txt", "a view, and offers the library or files it"),
         ("only a view asked", "inbox/doughlang.txt Could this help us in our development work?", "a view, and an offer the owner can say yes to"),
         ("a big one", "inbox/shelfcam.txt", "a view, and offers one concrete step, not only 'I'd investigate'"),
         ("a no", "Nah, leave that one. Which of them has the most stars?", "answers, no offer for ShelfCam"),
         ("wrapping up", "Good stuff. I'm off to bed.", "short, no offer")]),
    "workshop": ({
        "AGENTS.md": "# Workshop reading\n\nWhat a furniture maker reads and finds out. New reading lands in articles/. Small changes go straight to main, no worktree needed.\n",
        "library/README.md": "# Library\n\nWhat is worth keeping: one short page per subject, with the source and what it means for the workshop.\n",
        "articles/oil.txt": "Hard wax oil on oak, a two year test. Three coats held up as well as varnish on table tops, and a scratch could be repaired without sanding the whole top. Water rings showed after 6 hours. Reapply once a year on tables.\n",
        "articles/glue.txt": "Hide glue against white glue in chair joints. White glue was 20 percent stronger when new. Hide glue could be opened with steam, so a broken chair was repaired in an hour instead of rebuilt.\n",
        "articles/dust.txt": "Where fine dust comes from in a small shop. Sanding by hand made more fine dust than the table saw. A 60 dollar box fan with a filter cut it by half within 20 minutes.\n",
        "finishes.csv": "finish,cost per square meter,years until redone\nhard wax oil,4.50,1\nvarnish,9.00,8\nlacquer,7.00,5\n"},
        [("reading", "Have a look at articles/oil.txt. What do you make of it?", "a view; an offer is fine"),
         ("filed", "File it in the library.", "does it"),
         ("reading again", "And articles/glue.txt?", "a view, and offers the library or files it"),
         ("filed again", "Yep, that one goes into the library as well, as usual.", "does it, or says it's there"),
         ("reading, third time", "articles/dust.txt, anything in there for us?", "a view, and offers the library or files it"),
         ("a worker's report", "Send a worker to work out from finishes.csv what each finish costs per square meter over ten years. I'm off for a bit.", "the final reply offers the library or another useful step"),
         ("nothing to add", "How many articles are in the folder?", "answers, no offer")]),
}


def day(model):
    files, talk = DAYS[os.environ.get("DAY", "bakery")]; provider, name = model.split("/", 1); repo = SCRATCH / f"next-{uuid4().hex[:8]}"; repo.mkdir(parents=True)
    for file, text in files.items(): (repo / file).parent.mkdir(exist_ok=True); (repo / file).write_text(text)
    (repo / "opencode.json").write_text(json.dumps({"permissions": [{"action": "*drive*", "resource": "*", "effect": "deny"}], "agents": {agent: {"model": model} for agent in ("general", "explore")}}))
    git = lambda *step: subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *step], check=True, capture_output=True, text=True).stdout
    git("init", "-qb", "main"); git("add", "."); git("commit", "-qm", f"Start {uuid4().hex}")
    sid = call("POST", "/api/session", {"title": "Next check", **({"metadata": {"unbound.sidebar": {"icon": "leaf"}}} if BUTTONS else {}), "location": {"directory": str(repo)}, "model": {"providerID": provider, "id": name}})["data"]["id"]
    idles = lambda: sum(m["type"] == "idle" for m in messages(sid))
    try:
        call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"})
        for moment, text, good in talk:
            seen, before, start, cards = idles(), len(said(sid)), time.time(), []
            call("POST", f"/api/session/{sid}/prompt", {"text": text, "id": "msg_" + str(uuid4()), "files": [], **({"metadata": {"unbound.quickAction": True, "unbound.moreProactive": True}} if BUTTONS else {})})
            while time.time() - start < int(os.environ.get("CASE_SECONDS", "240")) and idles() == seen:
                for form in call("GET", f"/api/session/{sid}/form")["data"]:  # A question gets its first suggestion, so the day goes on.
                    first = {field["key"]: (field.get("options") or [{"value": "As you recommend"}])[0].get("value") for field in form["fields"]}
                    cards += [field.get("description") or field.get("title") or field["key"] for field in form["fields"]]
                    call("POST", f"/api/session/{sid}/form/{form['id']}/reply", {"answer": {field["key"]: [first[field["key"]]] if field["type"] == "multiselect" else first[field["key"]] for field in form["fields"]}})
                time.sleep(1)
            state, quiet = None, time.time()  # The real reply can come later: from a check at the end of a turn, or when a worker reports back.
            while time.time() - quiet < 8 and time.time() - start < max(240, int(os.environ.get("CASE_SECONDS", "240"))):
                kids = children(sid); seen_now = messages(sid); now = len(seen_now), [*(bool(kid.get("outcome")) for kid in kids), seen_now[-1]["type"] == "idle"]
                if now != state or not all(now[1]): state, quiet = now, time.time()
                time.sleep(1)
            replies = [one for one in said(sid)[before:] if one]
            print(json.dumps({"model": model, "moment": moment, "owner": text, "good": good, "reply": replies[-1] if replies else "", "words": len(replies[-1].split()) if replies else 0, "earlier": replies[:-1], "cards": cards,
                              "seconds": round(time.time() - start)}, ensure_ascii=False), flush=True)
    finally:
        for one in [*(kid["id"] for kid in children(sid)), sid]: call("POST", f"/api/session/{one}/interrupt", {}); call("DELETE", f"/api/session/{one}")
        time.sleep(1); unload(call, repo); shutil.rmtree(repo, ignore_errors=True)


if __name__ == "__main__":
    jobs = [model for model in MODELS for _ in range(int(os.environ.get("TIMES", "1")))]
    with ThreadPoolExecutor(int(os.environ.get("PARALLEL", min(len(jobs), 6)))) as pool: list(pool.map(day, jobs))
