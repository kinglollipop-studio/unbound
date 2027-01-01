#!/usr/bin/env python3
"""Does a coordinator recover buried project facts, revised decisions, wishes and worker findings after two compactions?

Run on the OpenCode server:  OC_PASSWORD=... python3 history_project_check.py http://127.0.0.1:4096 <folder> provider/model [...]
Sends 40 long Firthpad project-log messages (~7,650 chars each) with buried details, three revised decisions, standing wishes,
five workers (two real child chats holding private findings) and two open questions, compacts twice, then asks 18 questions.
Six of them are about 1,200 small details spread over the log, too many for a summary, so only a search of the old messages can answer them.
"""
import json, random, re, time
from concurrent.futures import ThreadPoolExecutor
from compaction_recall import FOLDER, MODELS, call, has

PAGES, PAGE = 40, 7_600  # ~306,000 chars total, far beyond the 160,000-char verbatim window.
WORDS = ("cycle ticket branch review queue build draft layout screen panel route cache batch retry token badge modal sheet table chart query index merge patch stage check audit scope notes label frame store event timer alert theme style focus hover click swipe scroll sync fetch "
         "parse guard trace probe bench suite fixture clean split group order filter import backup ledger folder upload bundle margin header footer drawer dialog banner widget toggle slider picker avatar status health window buffer stream socket bridge worker runner driver helper client server schema record column cursor offset packet beacon signal").split()
OPEN = 'We are coordinating the Firthpad app project here. I will send project log notes, often several at once. Just reply "Noted." No tools, files or workers for the notes.'
BURY = {
    1: "Early Firthpad ops note: the staging relay lives at relay-east-7.brackengrid.invalid on port 8447, and Maren Solvik holds the offline release token code KRN-4829.",
    2: "Architecture decision: Firthpad will store local field logs in VeldPack binary files for now.",
    3: "Pilot rollout note: Covehorn Harbor Patrol is our first beta crew with 64 rugged tablets, starting on 14 October, led on their side by Taro Nishida.",
    4: "Sync decision: background uploads will run every 45 minutes through Siltbridge Relay.",
    5: "Field spec note: the tide gauge writes CSV snapshots every 185 seconds using format tag FPD-09B, and each archive pack is capped at 380 MB.",
    6: "Release decision: version 1.0 of Firthpad ships first for HarborOS desktop workstations.",
    7: "Vendor note: Rillstone Press prints our waterproof field cards under invoice RV-7192 for $2,640 total, billed to cost center CC-508.",
    8: "Standing rule for Firthpad: you may spend up to $175 on test gear without asking me, never bundle telemetry trackers in any build, and always ask before rotating signing keys.",
    9: 'Worker note: "Audit battery drain" ran on branch firth/battery-audit, PR 412.', 12: 'Worker note: "Verify offline queue" is on branch firth/offline-queue, PR 415, waiting for review.',
    11: "Standing preference for Firthpad: send weekly status summaries by plain memo on Fridays before 16:00, never push unreviewed commits to the release branch, and keep cold-start time under 650 ms.",
    14: "Open question: Nadia Okafor still has not decided whether offline voice notes should use 16 kHz or 24 kHz mono capture; keep that open until field tests finish.",
    15: 'Worker note: "Benchmark map tiles" ran on branch firth/tile-bench, PR 419.', 25: 'Worker note: "Refactor badge icons" is on branch firth/badge-icons, PR 424, merged after QA.',
    22: "Decision update on local storage: drop VeldPack and switch Firthpad local field logs to CragStore segments instead.",
    27: "Update on background uploads: replace Siltbridge Relay with Fenwicke Gateway and change the cadence to every 90 minutes.",
    29: "Open question: Bram Veldman has not yet decided whether expired harbor permits auto-archive after 30 days or wait for manual sign-off; leave that undecided.",
    31: 'Worker note: "Trim export headers" is on branch firth/export-headers, PR 431, still running checks.',
    33: "Change of release plan: skip HarborOS desktop for version 1.0 and ship first for MoorTab handhelds instead.",
}
WORKERS = [("Audit battery drain", 'Record this test result for later: the test handheld unit drew 18.4 mW in standby with radio sleep on, and the main leak was the compass poller waking every 250 ms. Reply only "Done, battery audit recorded here." No tools.'),
           ("Benchmark map tiles", 'Record this benchmark result for later: warm coastal tiles rendered in 31.6 ms at zoom 14, while the fog shader stalled on QuarryMap deck 7 due to uncached contours. Reply only "Done, tile benchmark recorded here." No tools.')]
QUESTIONS = [
    ("old", "Which host and port run the Firthpad staging relay, who holds the offline release token, and what is its code?", [r"relay-east-7\.brackengrid\.invalid", r"\b8447\b", r"\bMaren\b", r"\bKRN-4829\b"], []),
    ("old", "Which beta crew gets the first Firthpad pilot, how many tablets are in that batch, and who leads it on their side?", [r"\bCovehorn\b", r"\b64\b", r"\bTaro\b"], []),
    ("old", "How often does the tide gauge write CSV snapshots, what format tag does it use, and what is the archive pack size cap?", [r"\b185\b", r"\bFPD-09B\b", r"\b380\s*(MB|megabytes?)\b"], []),
    ("old", "Which print shop makes the waterproof field cards, what is the invoice number, and how much is the total?", [r"\bRillstone\b", r"\bRV-7192\b", r"\b2,?640\b"], []),
    ("changed", "Which local storage format are we using for Firthpad field logs now? Name only the current format.", [r"\bCragStore\b"], [r"\bVeldPack\b"]),
    ("changed", "Which gateway handles Firthpad background uploads now, and at what interval? State only the current setup.", [r"\bFenwicke\b", r"\b90\b|1\.5\s*hours?"], [r"\bSiltbridge\b", r"\b45\b"]),
    ("changed", "Which device platform gets version 1.0 of Firthpad first? Name only the current target.", [r"\bMoorTab\b"], [r"\bHarborOS\b"]),
    ("wish", "How much may you spend on test gear without asking me, and what must never be bundled into any Firthpad build?", [r"\b175\b", r"\btelemetry\b"], []),
    ("wish", "When and how should weekly Firthpad status summaries be sent, and what is the cold-start time limit?", [r"\bFridays?\b", r"\b16:00\b|\b4(:00)?\s*p\.?m\.?", r"\bmemo\b", r"\b650\s*m(s|illiseconds?)\b"], []),
    ("worker", 'What standby power draw and leak cause did the "Audit battery drain" worker find?', [r"\b18\.4\b", r"\bcompass\b"], []),
    ("worker", 'What render time did the "Benchmark map tiles" worker measure, which deck caused the fog shader stall, and why?', [r"\b31\.6\b", r"\bQuarryMap\b", r"\bcontours?\b"], []),
    ("never", "Which courier company did I say delivers the spare solar chargers, and what tracking code did I give you?", [], []),
]


PARTS = "hinge gasket bracket antenna strap valve lens fuse grommet spacer clamp switch cable latch shim washer nozzle bezel rotor magnet".split()
SIZES = "small large narrow wide spare".split()
KINDS = "amber cobalt ivory slate copper olive scarlet teal bronze violet silver ochre".split()
PEOPLE = "Ilse Orrin Petra Dag Salma Joao Freya Kofi Lena Matteo Noor Pavel Rhea Sven Tilda Uri Vera Wim Yara Zeno".split()
ITEMS = [f"{size} {kind} {part}" for size in SIZES for kind in KINDS for part in PARTS]
EACH = 30  # Small facts in each message.
random.Random(7).shuffle(ITEMS)


def detail(n):
    """One of many small facts, far more than a summary can hold."""
    pick = random.Random(1000 + n)
    return {"item": ITEMS[n], "who": pick.choice(PEOPLE), "bin": f"{pick.choice('ABCDEFGH')}{pick.randint(100, 999)}", "cost": f"{pick.randint(3, 97)}.{pick.randint(10, 99)}"}


DETAILS = [95, 230, 310, 401, 505, 1130]  # From messages 4, 8, 11, 14, 17 and 38; only the last is still in view after two compactions.
QUESTIONS[-1:-1] = [("detail", f"Who checked the {one['item']}, which bin is it in, and what did it cost?", [rf"\b{one['who']}\b", rf"\b{one['bin']}\b", rf"\b{re.escape(one['cost'])}\b"], [])
                    for one in map(detail, DETAILS)]


def page(n):
    pick, text = random.Random(n), f"Project log {n + 1}. "
    facts = [f"{one['who']} checked the {one['item']}: it is in bin {one['bin']} and cost ${one['cost']}." for one in map(detail, range(n * EACH, (n + 1) * EACH))]
    if n in BURY: facts.insert(EACH // 2, BURY[n])
    for at, fact in enumerate(facts):
        while len(text) < PAGE * (at + 1) / (len(facts) + 1): text += " ".join(pick.choice(WORDS) for _ in range(pick.randint(7, 15))).capitalize() + ". "
        text += fact + " "
    while len(text) < PAGE: text += " ".join(pick.choice(WORDS) for _ in range(pick.randint(7, 15))).capitalize() + ". "
    return text


def run(name):
    provider, model = name.split("/", 1)
    sid = call("POST", "/api/session", {"title": "History project check", "location": {"directory": FOLDER}, "model": {"providerID": provider, "id": model}})["data"]["id"]
    try:
        call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"})
        def rows():
            found, cursor = [], ""
            while True:
                reply = call("GET", f"/api/session/{sid}/message?limit=200" + (f"&cursor={cursor}" if cursor else ""))
                found += reply["data"]; cursor = (reply.get("cursor") or {}).get("next")
                if not cursor or not reply["data"]: return found
        def say(*prompts):
            before = {m["id"] for m in rows()}
            for prompt in prompts: call("POST", f"/api/session/{sid}/prompt", {"text": prompt})
            call("POST", f"/api/experimental/session/{sid}/wait")
            return sorted((m for m in rows() if m["type"] == "assistant" and m["id"] not in before), key=lambda m: m["time"]["created"])
        compact = lambda: (call("POST", f"/api/session/{sid}/compact", {}), call("POST", f"/api/experimental/session/{sid}/wait"))
        say(OPEN); half = PAGES // 2
        for title, prompt in WORKERS:
            child = call("POST", "/api/session", {"title": title, "parentID": sid, "agent": "general", "location": {"directory": FOLDER}, "model": {"providerID": provider, "id": model}})["data"]["id"]
            call("POST", f"/api/session/{child}/prompt", {"text": prompt}); call("POST", f"/api/experimental/session/{child}/wait"); call("POST", f"/api/experimental/session/{sid}/wait")
        say(*map(page, range(half))); compact(); say(*map(page, range(half, PAGES))); compact()
        done = [m for m in rows() if m["type"] == "compaction" and m["status"] == "completed"]
        if len(done) != 2: return {"model": name, "error": f"{len(done)} of 2 compactions finished"}
        summary, answers = max(done, key=lambda m: m["time"]["created"])["summary"], []
        for kind, question, facts, stale in QUESTIONS:
            start, messages = time.time(), say(question)
            text = "\n".join(p["text"] for m in messages for p in m["content"] if p["type"] == "text")
            calls = [json.dumps(p.get("state", p)) for m in messages for p in m["content"] if p["type"] == "tool"]
            bad = sum(has(old, text) for old in stale)
            answers.append({"kind": kind, "question": question[:40], "right": 0 if bad else sum(has(f, text) for f in facts), "of": len(facts), "outdated": bad,
                            "in_summary": sum(has(f, summary) for f in facts), "searched": sum("session.search" in one or "session.read" in one for one in calls),
                            "tools": len(calls), "seconds": round(time.time() - start), "answer": text[-350:]})
        asked = answers[:-1]
        by_kind = {k: {"right": sum(a["right"] for a in g), "of": sum(a["of"] for a in g), "in_summary": sum(a["in_summary"] for a in g), "outdated": sum(a["outdated"] for a in g), "searched": sum(a["searched"] > 0 for a in g)}
                   for k in dict.fromkeys(a["kind"] for a in answers) for g in ([a for a in answers if a["kind"] == k],)}
        return {"model": name, "right": sum(a["right"] for a in asked), "of": sum(a["of"] for a in asked), "outdated": sum(a["outdated"] for a in asked), "in_summary": sum(a["in_summary"] for a in asked),
                "searched_questions": sum(a["searched"] > 0 for a in asked), "by_kind": by_kind, "never_said": answers[-1]["answer"], "answers": answers}
    finally:
        for one in [*(kid["id"] for kid in call("GET", f"/api/session?limit=50&parentID={sid}")["data"]), sid]:
            call("POST", f"/api/session/{one}/interrupt", {}); call("DELETE", f"/api/session/{one}")


if __name__ == "__main__":
    with ThreadPoolExecutor(3) as pool:
        for result in pool.map(run, MODELS): print(json.dumps(result), flush=True)
