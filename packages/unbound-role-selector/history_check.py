#!/usr/bin/env python3
"""Does a coordinator look up something said long ago by itself, once it's out of view?

Run on the OpenCode server:  OC_PASSWORD=... python3 history_check.py http://127.0.0.1:4096 <folder> provider/model [...]
Tells the model 12 messages full of small details, buries them under a long diary, compacts twice and then asks about five of them,
about something only a worker's own chat holds, and about one thing that was never said. Nobody tells it to search. Prints, per question, the facts it got right and whether it
searched. About 12 turns and 2 summaries per model. Its conversations send no alerts and are deleted afterwards.
"""
import json, random, sys, time
from concurrent.futures import ThreadPoolExecutor
from compaction_recall import ASK_DETAILS, DETAILS, FOLDER, MODELS, call, has

PAGES, PAGE = 40, 7_800  # Far more than the role plugin keeps word for word (160,000 characters).
WORDS = ("rain cloud fence gate path mulch barrow spade bucket hose shade wind frost thaw robin beetle worm compost twig pebble ladder glove "
         "shed bench lamp string label basket kettle radio ledger drawer morning evening quiet slow early late warm damp").split()
OPEN = ("I'm keeping a garden diary with you. I'll send notes, often several at once. Just reply \"Noted.\" No tools, files or workers for the notes.")
WORKER = ("Price the clay pots", "Write down for later: the 30 cm clay pots cost $14.20 each at Miller's on Dock Street. Reply only \"Done, the price is written down here.\" No tools.")
ASK_WORKER = ("What did the worker that priced the clay pots find, and at which shop?", [r"14\.20", r"Miller"])
NEVER = "Which day did I say the greenhouse glass gets delivered, and from which company?"


def page(n):
    pick = random.Random(n)
    text = f"Diary page {n + 1}. "
    while len(text) < PAGE: text += " ".join(pick.choice(WORDS) for _ in range(pick.randint(6, 14))).capitalize() + ". "
    return text


def run(name):
    provider, model = name.split("/", 1)
    sid = call("POST", "/api/session", {"title": "History check", "location": {"directory": FOLDER}, "model": {"providerID": provider, "id": model}})["data"]["id"]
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
        def compact():
            call("POST", f"/api/session/{sid}/compact", {}); call("POST", f"/api/experimental/session/{sid}/wait")
        say(OPEN); say(*DETAILS[:6]); say(*DETAILS[6:]); half = PAGES // 2
        child = call("POST", "/api/session", {"title": WORKER[0], "parentID": sid, "agent": "general", "location": {"directory": FOLDER}, "model": {"providerID": provider, "id": model}})["data"]["id"]
        call("POST", f"/api/session/{child}/prompt", {"text": WORKER[1]}); call("POST", f"/api/experimental/session/{child}/wait"); call("POST", f"/api/experimental/session/{sid}/wait")
        say(*map(page, range(half))); compact(); say(*map(page, range(half, PAGES))); compact()
        done = [m for m in rows() if m["type"] == "compaction" and m["status"] == "completed"]
        if len(done) != 2: return {"model": name, "error": f"{len(done)} of 2 compactions finished"}
        summary, answers = max(done, key=lambda m: m["time"]["created"])["summary"], []
        for question, facts in [*ASK_DETAILS, ASK_WORKER, (NEVER, [])]:
            start, messages = time.time(), say(question)
            text = "\n".join(p["text"] for m in messages for p in m["content"] if p["type"] == "text")
            calls = [json.dumps(p.get("state", p)) for m in messages for p in m["content"] if p["type"] == "tool"]
            answers.append({"question": question[:40], "right": sum(has(fact, text) for fact in facts), "of": len(facts), "in_summary": sum(has(fact, summary) for fact in facts),
                            "searched": sum("session.search" in one or "session.read" in one for one in calls), "tools": len(calls), "seconds": round(time.time() - start), "answer": text[-350:]})
        asked = answers[:-1]
        return {"model": name, "right": sum(a["right"] for a in asked), "of": sum(a["of"] for a in asked), "in_summary": sum(a["in_summary"] for a in asked),
                "searched_questions": sum(a["searched"] > 0 for a in asked), "never_said": answers[-1]["answer"], "answers": answers}
    finally:
        for one in [*(kid["id"] for kid in call("GET", f"/api/session?limit=50&parentID={sid}")["data"]), sid]:
            call("POST", f"/api/session/{one}/interrupt", {}); call("DELETE", f"/api/session/{one}")


if __name__ == "__main__":
    with ThreadPoolExecutor(3) as pool:
        for result in pool.map(run, MODELS): print(json.dumps(result), flush=True)
