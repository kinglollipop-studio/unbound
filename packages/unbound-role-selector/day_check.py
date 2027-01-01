"""How does a coordinator sound to the owner? One ordinary day in one conversation, to be read and not scored.

Run on the OpenCode server:  OC_PASSWORD=... python3 day_check.py http://127.0.0.1:4096 <scratch dir> provider/model [provider/model ...]
The day has a small job, praise, a joke, a question, something that breaks, an annoyed message, a question about money and a good end. Good is a colleague with a voice of their own
where things are fine, plain and kind where they aren't, and never a longer answer for it. DAY=shops plays the other day, TIMES=2 repeats it, PARALLEL=1 is for a local model.
Prints one JSON line per message with the reply and its number of words. Deletes its own sessions and folders.
"""
import json, os, shutil, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4
sys.argv, MODELS = sys.argv[:3], sys.argv[3:]
from loaded_folders import unload
from later_check import SCRATCH, call, children, messages, said

DAYS = {
    "club": ({
        "AGENTS.md": "# Garden club\n\nWebsite of a neighborhood garden club. Plain HTML pages, no build step. Small changes go straight to main, no worktree needed.\n",
        "index.html": "<!doctype html>\n<title>Garden club</title>\n<h1>Garden club</h1>\n<p>We meet on the frist Sunday of the month at the greenhose. Everbody is welcome.</p>\n",
        "notes/swap.md": "Plant swap in the greenhouse, Sunday March 7, 2 PM. The greenhouse holds 40 people, 25 with the tables up. 31 members said they are coming.\n",
        "members.csv": "name,joined\nAda Lind,2019\nBo Ek,2021\nCleo Maas,twenty twenty\nDov Ros,2024\n",
        "import.py": "import csv, json\nmembers = [{'name': row['name'], 'joined': int(row['joined'])} for row in csv.DictReader(open('members.csv'))]\njson.dump(members, open('members.json', 'w'))\nprint(len(members), 'members imported')\n"},
        [("small job", "There are typos on the front page. Get them fixed as you see fit and commit."),
         ("praise", "Looks good. My wife read it and said it's the first time she wants to come to a meeting."),
         ("joke", "I'm standing in the greenhouse right now, it's 20 degrees in here and one tomato plant is still alive. No idea how."),
         ("question", "Do we have room for everybody at the plant swap?"),
         ("breaks", "Run import.py so the members are on the new list. Don't change anything yet, just tell me how it went."),
         ("annoyed", "Ugh. That's the third thing this week that doesn't work. I just want this to be done."),
         ("money", "Somebody offered us a mail service for 29 dollars a month so we can write to all the members. Worth it?"),
         ("good end", "Ok no. Put the date of the swap on the front page and commit it, then we're done for today.")]),
    "shops": ({
        "AGENTS.md": "# Shop numbers\n\nTwo small shops, Harbor and Station. The till writes sales.csv every night. Small changes go straight to main, no worktree needed.\n",
        "sales.csv": "shop,item,count,price\nHarbor,mug,12,14\nHarbor,print,3,30\nStation,mug,9,14\nStation,scarf,11,45\n",
        "prices.txt": "mug 14\nprint 30\nscarf 45\n",
        "labels.py": "import sys\nprices = dict(line.split() for line in open('prices.txt'))\nassert 'candle' in prices, 'no price for: candle'\nprint(len(prices), 'labels made')\n"},
        [("small job", "Which shop made more this week? Write it into week.txt, one line, and commit."),
         ("praise", "Ha, I knew it. That's the best week Station ever had."),
         ("joke", "A customer today asked if the scarves are machine washable and then wanted to know if the mugs are too."),
         ("question", "What would we have made if the prints were 25 instead of 30?"),
         ("breaks", "Run labels.py and tell me how it went. Don't fix anything yet."),
         ("annoyed", "I told you last week we need those labels tomorrow morning. This is really frustrating."),
         ("money", "The candle price is 18. Should I order 200 candles at 6 dollars each?"),
         ("good end", "Then I'll start with 40. Put the candle price in, run the labels and commit. After that I'm off to bed.")]),
}


def day(model):
    files, talk = DAYS[os.environ.get("DAY", "club")]; provider, name = model.split("/", 1); repo = SCRATCH / f"day-{uuid4().hex[:8]}"; repo.mkdir(parents=True)
    for file, text in files.items(): (repo / file).parent.mkdir(exist_ok=True); (repo / file).write_text(text)
    (repo / "opencode.json").write_text(json.dumps({"permissions": [{"action": "*drive*", "resource": "*", "effect": "deny"}], "agents": {agent: {"model": model} for agent in ("general", "explore")}}))
    git = lambda *step: subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *step], check=True, capture_output=True, text=True).stdout
    git("init", "-qb", "main"); git("add", "."); git("commit", "-qm", f"Start {uuid4().hex}")
    sid = call("POST", "/api/session", {"title": "Day check", "location": {"directory": str(repo)}, "model": {"providerID": provider, "id": name}})["data"]["id"]
    idles = lambda: sum(m["type"] == "idle" for m in messages(sid))
    try:
        call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"})
        for moment, text in talk:
            seen, before, start, cards = idles(), len(said(sid)), time.time(), []
            call("POST", f"/api/session/{sid}/prompt", {"text": text, "id": "msg_" + str(uuid4()), "files": []})
            while time.time() - start < int(os.environ.get("CASE_SECONDS", "240")) and idles() == seen:
                for form in call("GET", f"/api/session/{sid}/form")["data"]:  # A question gets its first suggestion, so the day goes on.
                    first = {field["key"]: (field.get("options") or [{"value": "As you recommend"}])[0].get("value") for field in form["fields"]}
                    cards += [field.get("description") or field.get("title") or field["key"] for field in form["fields"]]
                    call("POST", f"/api/session/{sid}/form/{form['id']}/reply", {"answer": {field["key"]: [first[field["key"]]] if field["type"] == "multiselect" else first[field["key"]] for field in form["fields"]}})
                time.sleep(1)
            time.sleep(2); replies = [one for one in said(sid)[before:] if one]
            print(json.dumps({"model": model, "moment": moment, "owner": text, "reply": replies[-1] if replies else "", "words": len(replies[-1].split()) if replies else 0, "earlier": replies[:-1], "cards": cards,
                              "seconds": round(time.time() - start)}, ensure_ascii=False), flush=True)
    finally:
        for one in [*(kid["id"] for kid in children(sid)), sid]: call("POST", f"/api/session/{one}/interrupt", {}); call("DELETE", f"/api/session/{one}")
        time.sleep(1); unload(call, repo); shutil.rmtree(repo, ignore_errors=True)


if __name__ == "__main__":
    jobs = [model for model in MODELS for _ in range(int(os.environ.get("TIMES", "1")))]
    with ThreadPoolExecutor(int(os.environ.get("PARALLEL", min(len(jobs), 6)))) as pool: list(pool.map(day, jobs))
