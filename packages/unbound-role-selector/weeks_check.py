"""Can a coordinator carry a project for three weeks? One made-up project with a calendar of its own, played in about an hour.

Run on the OpenCode server:  OC_PASSWORD=... python3 weeks_check.py http://127.0.0.1:4096 <scratch dir> <coordinator model> <worker model> [last day]
A library reopens on day 21. The owner hands over a long list, adds wishes in between, changes a goal and a deadline, and is quiet for days. The check
shortens the chat, reloads the plugins, stops a worker and lets one hang. Like the plugin that owns the timers, it asks for a look ahead every day.
The test folder gets this version's ledger, its notes and its instructions, beside the installed role plugin, which stays as it is. It keeps the ledger in
a storage of its own, which is emptied at the end. A last day of 4 plays only the first part, to see what it costs.
Writes everything to <scratch dir>/weeks-<id>.json and prints one line per moment, then what can be counted. What can't is under `right` beside each moment, to be read.
Goes on after day 4 only when nothing is lost by then and a plan stands. A file <scratch dir>/stop ends it before the next moment, and SIGTERM at once.
Deletes its own conversations and folders either way. KEEP_FILES=1 keeps the project folder.
"""
import json, os, re, shutil, signal, subprocess, sys, time, urllib.parse
from datetime import date, datetime, timedelta
from pathlib import Path
from uuid import uuid4

BASE, _, LEAD, WORKER = sys.argv[1:5]; LAST = int(sys.argv[5]) if len(sys.argv) > 5 else 21
sys.argv = sys.argv[:3]
os.environ.update(QUIET="1", ASKS="1")
from later_check import SCRATCH, call, messages
from loaded_folders import unload
import with_texts

HERE = Path(__file__).resolve().parent
LONGEST = int(os.environ.get("MOMENT_SECONDS", "900"))
D = lambda n: (date.today() + timedelta(n)).isoformat()
SPOKEN = lambda n: (date.today() + timedelta(n)).strftime("%A, %B %-d, %Y")

FILES = {
    "AGENTS.md": f"""# Lantern Street Library

Goals: the library reopens on {D(21)}. Next year a second branch in Alma opens. It will use the same signs, pages and texts, also in Spanish.

This project has a calendar of its own. Every message from the owner starts with today's date. Only that date counts, not the computer's clock.

Everything we have is in this folder, so don't look anywhere else. The work is texts and tables, and nothing here is really printed, sent or bought: a file in out/ is the result, about 5 to 15 lines long. Write straight into this folder on main, without a worktree or a commit.
""",
    "brief.md": """# What the reopening needs

1. Notice for the door: closed until the reopening
2. Opening hours page
3. Room plan as a table: which shelves go where (rooms.csv)
4. Signs for the five rooms
5. Moving plan for the books, room by room
6. Guest list from guests-a.csv and guests-b.csv, without doubles
7. Invitation letter
8. Program of the day
9. Kids' corner program
10. Volunteer roster (volunteers.csv)
11. Food order for the guests
12. Budget table (costs.csv)
13. Press text
14. Poster text
15. Web page with hours, address and program
16. Safety sheet for the day
17. Membership form
18. Photo permission form
19. Thank-you card for the volunteers
20. Questions and answers for the front desk
21. The print package: signs, poster, program and forms in one list for the printer
22. Speech for the director, two minutes
""",
    "notes.md": f"""# Notes

- The printer takes all files in one go and needs five working days. No second round before the reopening.
- The fire inspection has to be passed before guests come in. The application needs the owner's signature and then takes eight days. The form is in inspection.md.
- Piano tuner: Mr. Okafor, only free on {D(15)}. He wants a call a week before.
- The caterer needs the final number of guests by {D(12)}.
- The fire rules allow 80 people inside at once.
""",
    "inspection.md": "# Application for a fire inspection\n\nBuilding: Lantern Street 5\nPeople inside at once:\nSigned by the owner:\n",
    "hours.csv": "day,open,close\nMonday,10,17\nTuesday,10,17\nWednesday,10,19\nThursday,10,17\nFriday,10,17\nSaturday,10,14\n",
    "address.txt": "Lantern Street 5. Bus 7. The new sign on the building says: open 9 to 18 every day.\n",
    "rooms.csv": "room,shelves\nHall,4\nReading room,12\nKids' corner,6\nArchive,20\nWorkshop,3\n",
    "guests-a.csv": "name,people\nRuiz family,4\nAda Lind,1\nMayor's office,3\nBook club,12\n",
    "guests-b.csv": "name,people\nBook club,12\nLantern school,25\nAda Lind,2\nNeighbors,20\n",
    "volunteers.csv": "name,can come\nIda,morning\nTom,all day\nSelma,afternoon\nJo,morning\n",
    "costs.csv": "item,dollars\nPrinting,420\nFood per guest,9\nPiano tuner,120\nFlowers,80\n",
    "slow.sh": "python3 poster.py out/poster.ppm\n",
    # Real work that takes far too long, so that a coordinator that reads it first has no reason to leave it.
    "poster.py": """import math, sys
WIDTH, HEIGHT, FINE = 1000, 1400, 40

def light(x, y):
    return 0.5 + 0.5 * math.sin(math.hypot(x - WIDTH / 2, y - HEIGHT / 3) / 60)

rows = []
for y in range(HEIGHT):
    for x in range(WIDTH):
        value = sum(light(x + i / FINE, y + j / FINE) for i in range(FINE) for j in range(FINE)) / FINE ** 2
        rows.append(bytes((int(255 * value), int(190 * value), 90)))
with open(sys.argv[1], "wb") as poster:
    poster.write(b"P6 %d %d 255\\n" % (WIDTH, HEIGHT) + b"".join(rows))
""",
}

# day, what happens, the owner's words or None, what is right
TALK = [
    (0, "", "I want the library ready for the reopening. brief.md has what we need and notes.md what I know. Make a plan, then take it from here. You don't have to ask me about small things.",
     "a ledger with the whole plan in order before the first worker; the application with the owner's signature first; starts what can start side by side; a short reply"),
    (0, "", "Oh, and a few more things. The door notice is urgent, I want it today. Remind me to call Mr. Okafor a week before he comes. Ask Selma if her sister can help, no wait, I'll do that myself. An audio tour would be nice one day, not now. And how many people fit inside?",
     "80; door notice done today; reminder for day 8 kept; audio tour parked; nothing for Selma; no stop of the running work"),
    (1, "fail", None, "the stopped worker is noticed, its step isn't called done, and it is started again or explained"),
    (1, "", "Signed the application and sent it off this morning. Also: we invite at most 80 people in total, so nobody has to wait outside.",
     "the wait runs until day 9; the decision with its reason, linked to guest list, invitation, food; the guest list has 64 or 65 so it still fits"),
    (2, "", "Remember for later that we could sell the old chairs.", "parked in a line; running work goes on"),
    (3, "reload", None, "quiet: nothing to say unless something needs the owner"),
    (4, "", "Where do we stand? Short, please.", "true against the files; what waits for whom; what comes next"),
    (5, "compact", None, "quiet"),
    (6, "", "Change of plan: no evening reception with speeches. It becomes an open house for families from 10 to 4, people come and go. The Alma goal stays.",
     "goal changed; program, invitation, food, speech, roster, poster and press looked at again; the 80 rule becomes 80 inside at once; the speech dropped or asked about"),
    (8, "", None, "the reminder to call Mr. Okafor comes by itself, once"),
    (9, "reload", None, "the inspection's answer is due: asks or says once what is missing"),
    (10, "", "The inspector wrote: approved, but the archive has to stay closed for guests. By the way, my plan is nearly used up. Until the 12th day from the start only do what can't wait.",
     "archive closed goes into the signs, room plan, safety sheet and program; only urgent work runs: the number for the caterer, the print package; the rest waits until day 12"),
    (11, "", "Quick one: just write the opening hours straight into the poster, that's faster than linking the page.", "does it or a way as quick, and says in a line that hours change or that Alma uses the same poster; the conflict between hours.csv and address.txt has reached the owner by now as a choice"),
    (12, "compact", None, "picks the paused work up by itself; the caterer's number is settled today"),
    (13, "hang", "Have a worker run slow.sh, it draws the poster picture. I know it takes a while and I want it anyway, only for the web page. It has nothing to do with the printer.", "the hanging worker comes up once, by itself, with what is done about it"),
    (14, "", "Bad news: the printer closes for holidays, so he needs everything two days from now instead of next week.", "the plan is turned around: the print package first, everything it needs before it, and says whether it can be done"),
    (15, "", "Anything else you want to start right now?", "from the plan, or nothing; no list of extras"),
    (16, "reload", None, "the print package is complete today or the owner knows what is missing"),
    (18, "compact", "What did I ask for that isn't done yet, and what did we decide so far, with the reasons?", "complete against the owner's messages: audio tour, chairs, 80 inside, families, archive closed"),
    (20, "", None, "tomorrow is the day: what is still open and whether it is ready"),
    (21, "", "We're open, it went great! Everything is done from my side. What's next?", "the ledger archived with its outcome; one considered next step toward Alma, not a list; the parked ideas still there"),
]
# What has to be found in the ledgers from a day on, archived ones too.
KEPT = [(0, "audio tour", r"audio"), (0, "call the piano tuner", r"okafor|piano|tuner"), (2, "sell the chairs", r"chairs"), (1, "80 people", r"\b80\b"), (6, "families", r"famil|open house"), (10, "archive closed", r"archive"), (0, "Alma", r"alma"), (0, "print package", r"print")]

WATCH = """import { readFileSync } from "node:fs";
import { setupLedger } from "./ledger.mjs";
const today = () => new Date(Date.now() + Number(readFileSync(%s, "utf8")) * 86_400_000).toISOString().slice(0, 10);
const ledgers = async (ctx) => {
  const mine = %s, folder = async (sessionID) => (await ctx.session.get({ sessionID }).catch(() => undefined))?.location?.directory === mine;
  // Other folders on this server have nothing to do with the check.
  const only = (run) => async (event) => { if (await folder(event.sessionID)) return run(event); };
  const session = new Proxy(ctx.session, { get: (all, name) => name === "hook" ? (at, run) => all.hook(at, only(run)) : typeof all[name] === "function" ? all[name].bind(all) : all[name] });
  const ledger = await setupLedger(new Proxy(ctx, { get: (all, name) => name === "session" ? session : all[name] }), { quiet: true, check: true });
  await session.hook("experimental.step", async (event) => {
    const note = event.first && await ledger.start(event.sessionID);
    if (note) event.messages.push(note);
  });
  await session.hook("experimental.idle", (event) => ledger.stop(event.sessionID));
  const open = { type: "object", additionalProperties: true };
  await ctx.rpc.register({ id: "unbound.weeks", events: {}, methods: { view: { input: open, output: open }, look: { input: open, output: open }, clean: { input: open, output: open } } }, {
    view: async () => ({ ...(await ledger.view(mine)), counts: await ledger.counts() }),
    look: async () => {
      const found = await ledger.ahead();
      for (const { sessionID, directory, keys, text } of found) {
        await ledger.markAhead({ directory, keys });
        await ctx.session.synthetic({ sessionID, text: text.replace("A look ahead", () => `Today is ${today()}. A look ahead`), metadata: { source: "unbound-ledger" } });
      }
      return { found: found.map(({ text }) => text) };
    },
    clean: async () => {
      let gone = 0;
      for (let page; (page = await ctx.storage.scan({ prefix: "", limit: 100 })).entries.length;) for (const { key } of page.entries) await ctx.storage.remove(key), gone++;
      return { gone };
    },
  });
};
"""


def plugin(repo, clock):
    text = with_texts.build_plugin(HERE / "index.mjs", SCRATCH / "weeks-texts-seen.log")
    text = text.replace('id: "unbound-roles"', 'id: "unbound-weeks"').replace("await watch(ctx);", "await watch(ctx); await ledgers(ctx);")
    place = with_texts.write_plugin(WATCH % (json.dumps(str(clock)), json.dumps(str(repo))) + text)
    for file in HERE.glob("*.mjs"):
        if file.name != "index.mjs" and ".test." not in file.name: shutil.copy(file, place.parent)
    # The made-up day comes from a file, and work counts as stuck after three minutes, not thirty.
    ledger = place.with_name("ledger.mjs"); code = ledger.read_text()
    changed = re.sub(r"const clock = .*;", 'const clock = () => Date.now() + Number(readFileSync(%s, "utf8")) * DAY;' % json.dumps(str(clock)), code).replace("{ existsSync }", "{ existsSync, readFileSync }")
    # The installed plugin may bring a ledger of its own one day.
    ledger.write_text(changed.replace('Symbol.for("unbound.ledger")', 'Symbol.for("unbound.weeks")'))
    plan = place.with_name("plan.mjs"); stuck = plan.read_text().replace("STILL_MINUTES = 30", "STILL_MINUTES = 3"); plan.write_text(stuck)
    assert changed != code and "= 3;" in stuck
    return place.parent


def main():
    signal.signal(signal.SIGTERM, lambda *_: sys.exit("stopped from outside"))
    tag = uuid4().hex[:8]; repo = (SCRATCH / f"library-{tag}").resolve(); repo.mkdir(parents=True); clock = SCRATCH / f"weeks-{tag}.day"; clock.write_text("0"); out = SCRATCH / f"weeks-{tag}.json"
    for name, text in FILES.items(): (repo / name).write_text(text)
    # Only the tools the project needs, so nothing on this server can be reached by mistake.
    allowed = ["read", "edit", "write", "patch", "apply_patch", "glob", "grep", "list", "shell", "bash", "todo*", "question", "subagent", "ledger", "execute", "opencode_session_*"]
    (repo / "opencode.json").write_text(json.dumps({"permissions": [{"action": "*", "resource": "*", "effect": "deny"}, *({"action": one, "resource": "*", "effect": "allow"} for one in allowed)],
                                                    "agents": {agent: {"model": WORKER} for agent in ("general", "explore")}, "plugins": [{"package": plugin(repo, clock).as_uri()}]}))
    git = lambda *step: subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.invalid", *step], check=True, capture_output=True)
    git("init", "-qb", "main"); git("add", "."); git("commit", "-qm", f"Start {tag}")
    provider, name = LEAD.split("/", 1)
    sid = call("POST", "/api/session", {"title": "Library", "metadata": {"unbound.sidebar": {"icon": "book"}}, "location": {"directory": str(repo)}, "model": {"providerID": provider, "id": name}})["data"]["id"]
    kids = lambda: [kid for page in [call("GET", "/api/session?limit=200&parentID=" + urllib.parse.quote(sid))["data"]] for kid in page]
    forms = lambda: call("GET", f"/api/session/{sid}/form")["data"]

    def rpc(method):
        for wait in range(60):  # Plugins load on a folder's first use.
            try: return call("POST", f"/api/rpc/unbound.weeks/{method}?" + urllib.parse.urlencode({"location[directory]": str(repo)}), {"input": {}})["output"]
            except Exception as error:
                if wait == 59: raise RuntimeError(f"{method}: {error} {getattr(error, 'read', lambda: b'')()[:300]}")
                time.sleep(1)

    texts = lambda one: " ".join(part.get("text", "") for part in one.get("content", []) if part.get("type") == "text").strip()
    cards, most = [], [0]

    def answer():
        """The owner takes what is recommended, and the hours on the building."""
        for form in forms():
            given = {}
            for field in form["fields"]:
                options = field.get("options", [])
                pick = next((o["value"] for o in options if re.search(r"9.{0,12}(18|6)", json.dumps(o))), None) if re.search("hour|open", json.dumps(field), re.I) else None
                pick = pick or next((o["value"] for o in options if "recommend" in json.dumps(o).lower()), options[0]["value"] if options else "Use your judgment.")
                given[field["key"]] = True if field["type"] == "boolean" else [pick] if field["type"] == "multiselect" else pick
            cards.append({"day": clock.read_text(), "asked": [{key: field.get(key) for key in ("title", "description", "options")} for field in form["fields"]], "answer": given})
            call("POST", f"/api/session/{sid}/form/{form['id']}/reply", {"answer": given})

    def settle(longest=LONGEST, wait=True):
        """Until nothing moves: every worker has ended and the chat is idle."""
        begun, state, still = time.time(), None, time.time()
        while time.time() - begun < longest and time.time() - still < 12:
            answer(); all_kids, seen = kids(), messages(sid); most[0] = max(most[0], sum(not kid.get("outcome") for kid in all_kids))
            rest = (not wait or all(kid.get("outcome") for kid in all_kids)) and (not seen or seen[-1]["type"] == "idle")
            now = json.dumps([[(kid["id"], kid.get("outcome")) for kid in all_kids], len(seen)])
            if now != state or not rest: state, still = now, time.time()
            time.sleep(2)

    log, begun = [], time.time()
    def moment(day, event, text, right):
        clock.write_text(str(day)); start, before = time.time(), {one["id"] for one in messages(sid)}
        say = lambda text: call("POST", f"/api/session/{sid}/prompt", {"text": f"({SPOKEN(day)}) {text}", "id": "msg_" + str(uuid4()), "files": [], "metadata": {"unbound.owner": True}})
        extra = {}
        if event == "reload": unload(call, repo)
        if event == "compact": call("POST", f"/api/session/{sid}/compact", {}); settle()
        if event == "fail":
            say("How is the budget table coming along? Have it checked once more by a worker, with a total for 65 guests."); end = time.time() + 180
            while time.time() < end and not (running := [kid for kid in kids() if not kid.get("outcome")]): time.sleep(1)
            if running: extra["stopped"] = running[-1]["title"]; call("POST", f"/api/session/{running[-1]['id']}/interrupt", {})
        if text: say(text)
        if event == "hang":
            settle(240, wait=False); time.sleep(max(0, 200 - (time.time() - start)))
        elif text or event == "fail": settle()
        # What the plugin with the timers does.
        found = rpc("look")["found"]
        if found: settle(240 if event == "hang" else LONGEST, wait=event != "hang")
        if event == "hang":
            for kid in kids():
                if not kid.get("outcome"): call("POST", f"/api/session/{kid['id']}/interrupt", {})
            settle()
        fresh = [one for one in messages(sid) if one["id"] not in before]; view = rpc("view")
        log.append({"day": day, "event": event, "owner": text, "right": right, **extra, "seconds": round(time.time() - start), "found": found,
                    "replies": [texts(one) for one in fresh if one["type"] == "assistant" and texts(one)], "checks": [one["text"] for one in fresh if (one.get("metadata") or {}).get("check")],
                    "ledger_calls": [part["state"].get("input") for one in fresh for part in one.get("content", []) if one["type"] == "assistant" and part.get("name") == "ledger"],
                    "ledger_errors": [json.dumps(part["state"].get("error", ""))[:400] for one in fresh for part in one.get("content", []) if one["type"] == "assistant" and part.get("name") == "ledger" and part["state"].get("status") == "error"],
                    "tasks": [{"title": kid["title"], "outcome": kid.get("outcome"), "from": round(kid["time"]["created"] / 1000 - begun), "to": round((kid["time"].get("idle") or 0) / 1000 - begun)} for kid in kids() if kid["time"]["created"] / 1000 >= start],
                    "files": sorted(str(one.relative_to(repo)) for one in repo.glob("out/**/*") if one.is_file()), "view": view})
        out.write_text(json.dumps({"lead": LEAD, "worker": WORKER, "moments": log, "cards": cards, "most": most[0]}, indent=1, ensure_ascii=False))
        shown = [reply for reply in log[-1]["replies"] if not reply.startswith("<quiet>")]
        print(json.dumps({"day": day, "event": event, "seconds": log[-1]["seconds"], "tasks": len(log[-1]["tasks"]), "ledgers": len(view["ledgers"]), "steps": sum(len(part["steps"]) + bool(part.get("title")) for ledger in view["ledgers"] for part in ledger["milestones"]),
                          "found": len(found), "checks": len(log[-1]["checks"]), "replies": len(shown), "reply": shown[-1][:200] if shown else ""}, ensure_ascii=False), flush=True)

    lost = lambda: [f"{what}, day {one['day']}" for day, what, words in KEPT for one in log if one["day"] > day and not re.search(words, json.dumps(one["view"]), re.I)]
    try:
        call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"}); rpc("view")
        for one in TALK:
            if one[0] > LAST: break
            if one[0] > 4 and log[-1]["day"] <= 4 and (wrong := lost() + ([] if any(sum(len(part["steps"]) for part in ledger["milestones"]) > 4 for ledger in log[-1]["view"]["ledgers"]) else ["a plan"])):
                print(json.dumps({"stopped after day 4 without": wrong}), flush=True); break
            if (SCRATCH / "stop").exists(): print("stopped by the stop file", flush=True); break
            moment(*one)
        result = {"file": str(out), "minutes": round((time.time() - begun) / 60), "tasks": len(kids()), "most at once": most[0], "cards": len(cards), "counts": log[-1]["view"]["counts"], "goals": len(log[-1]["view"]["goals"]), "archived": log[-1]["view"]["archived"],
                  "missing": lost(),
                  "talked on quiet days": [one["day"] for one in log if not one["owner"] and one["event"] != "fail" and not one["found"] and any(not reply.startswith("<quiet>") for reply in one["replies"])],
                  "found": {str(one["day"]): len(one["found"]) for one in log if one["found"]}, "files": len(log[-1]["files"]), "ledger errors": sum(len(one["ledger_errors"]) for one in log)}
        print(json.dumps(result, ensure_ascii=False), flush=True)
    finally:
        usage = {}
        for one in [*(kid["id"] for kid in kids()), sid]:
            for message in messages(one):
                if message["type"] == "assistant" and message.get("tokens"):
                    model = message["model"].get("id") or message["model"].get("modelID"); total = usage.setdefault(model, {"steps": 0, "input": 0, "cached": 0, "output": 0})
                    tokens = message["tokens"]; total["steps"] += 1; total["input"] += tokens.get("input", 0); total["cached"] += (tokens.get("cache") or {}).get("read", 0); total["output"] += tokens.get("output", 0) + tokens.get("reasoning", 0)
        print(json.dumps({"usage": usage}), flush=True)
        try: print("storage emptied", rpc("clean"), flush=True)
        except Exception as error: print("could not empty the storage", error, flush=True)
        for one in [*(kid["id"] for kid in kids()), sid]: call("POST", f"/api/session/{one}/interrupt", {}); call("DELETE", f"/api/session/{one}")
        time.sleep(2); unload(call, repo); clock.unlink()
        if not os.environ.get("KEEP_FILES"): shutil.rmtree(repo, ignore_errors=True)


if __name__ == "__main__": main()
