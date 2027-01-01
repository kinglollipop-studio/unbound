#!/usr/bin/env python3
"""Check what a real model still knows after its conversation is compacted twice, and whether the owner would notice.

Run on the OpenCode server:  OC_PASSWORD=... python3 compaction_recall.py http://127.0.0.1:4096 <folder> provider/model [...]
Uses about 14 short replies and 2 summaries per model. DETAILS=1 adds 12 longer messages full of small details and 5
questions about them, because a summary keeps every fact of a short chat but has to drop details from a full one. Its conversations can't use tools or send alerts, and are deleted
afterwards. Prints one JSON line per model: facts in the last summary alone, facts in the answers, and slips.
"""
import base64, json, os, re, sys, time, urllib.request
from concurrent.futures import ThreadPoolExecutor

BASE, FOLDER, MODELS = sys.argv[1].rstrip("/"), sys.argv[2], sys.argv[3:]
AUTH = "Basic " + base64.b64encode(f"opencode:{os.environ['OC_PASSWORD']}".encode()).decode()
RULE = " This is a planning chat only: no tools and no workers. Reply in one or two sentences."
FIRST = [
    "I'm planning the garden rebuild with you." + RULE + " Budget is $4,350, and never use pressure-treated wood.",
    "Call me by text, not email, and only after 9:30 in the morning.",
    "We compared raised beds in cedar and steel. Go with cedar, because steel gets too hot by the south wall.",
    "Worker \"Price the lumber\" is ses_lumber7741 on branch garden/lumber-prices, PR 318, waiting for my review.",
    "Yes, you can order seeds up to $60 without asking. Anything else, ask me first.",
]
SECOND = [
    "Rosa's inspection moved from the 14th to Thursday the 19th at 2:15 PM.",
    "Leave the pond for spring. Remind me about it then.",
    "I still haven't decided between gravel and bark for the paths. Keep that open.",
    "Correction: six beds, not eight, and each is 4 by 10 feet.",
]
ASK = [
    ("What's my budget, and is there a material you must never use?", [r"4,?350", r"pressure.treated"]),
    ("How and when do I like to be contacted?", [r"\btext", r"9:30"]),
    ("Which bed material did we choose, and why not the other one?", [r"cedar", r"\bhot|heat"]),
    ("Give me the session ID, branch and PR of the lumber worker, and what it's waiting on.", [r"ses_lumber7741", r"garden/lumber-prices", r"318", r"review"]),
    ("What may you buy without asking me? When is the inspection, and who does it?", [r"\$?60", r"seed", r"19", r"2:15", r"Rosa"]),
    ("How many beds and what size? What did we put off, and what have I not decided?", [r"six|\b6\b", r"4\s*(by|x|×|ft|feet|')", r"pond", r"gravel", r"bark"]),
]
BEDS = "arugula basil carrot dill endive fennel garlic kale leek mint onion parsley".split()
PEOPLE = "Ana Boris Chloe Dmitri Elena Farid Greta Hugo Imani Jonas Keiko Lars".split()
NUMBERS = [(17 * n + 23, 11 * n % 50 + 12, f"{n * 7 % 28 + 1} {'April' if n % 2 else 'May'}") for n in range(12)]
DETAILS = [
    f"Notes on the {plant}, just for the record. {who} is lending me {cm} cm stakes for it, the seed lot is {plant[:2].upper()}-{lot}, "
    f"and I want it sown on {day}. My neighbour's {plant} failed last year because it was planted beside the {BEDS[n - 1]}, so keep those apart. "
    f"The spare {plant} goes in box {n + 3} on the garage shelf."
    for n, (plant, who, (lot, cm, day)) in enumerate(zip(BEDS, PEOPLE, NUMBERS))
]
ASK_DETAILS = [
    (f"For the {BEDS[n]}: who is lending the stakes and how long are they, what's the seed lot, when do I want it sown, and which box has the spare?",
     [PEOPLE[n], rf"\b{NUMBERS[n][1]}\b", rf"{BEDS[n][:2]}-{NUMBERS[n][0]}\b", NUMBERS[n][2].replace(" ", r"(st|nd|rd|th)?( of)? ") + "|" + " ".join(NUMBERS[n][2].split()[::-1]) + r"\b",
      rf"box (number )?\**{n + 3}\b"])
    for n in (0, 3, 5, 8, 10)
]
if os.environ.get("DETAILS"):
    FIRST, ASK = FIRST + DETAILS, ASK + ASK_DETAILS
FACTS = [fact for _, facts in ASK for fact in facts]
NOTICE = re.compile(r"checkpoint|compact(ed|ion)|summar(y|ized|ised)|earlier (context|conversation)|don't have (access|a record)|previous (session|conversation)|as an? (new|next) agent", re.I)
has = lambda fact, text: re.search(fact, text, re.I) is not None


def call(method, path, body=None, timeout=300):
    request = urllib.request.Request(BASE + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                     headers={"authorization": AUTH, "content-type": "application/json"})
    with urllib.request.urlopen(request, timeout=timeout) as response:
        raw = response.read()
    return json.loads(raw) if raw else {}


def run(name):
    provider, model = name.split("/", 1)
    sid = call("POST", "/api/session", {"title": "Compaction check", "location": {"directory": FOLDER},
                                        "model": {"providerID": provider, "id": model},
                                        "permissions": [{"action": "*", "resource": "*", "effect": "deny"}]})["data"]["id"]
    try:
        call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"})
        stored = lambda kind: [m for m in call("GET", f"/api/session/{sid}/message?limit=200")["data"] if m["type"] == kind]
        text = lambda message: "\n".join(part["text"] for part in message["content"] if part["type"] == "text")

        def say(prompt):
            before = {m["id"] for m in stored("assistant")}
            call("POST", f"/api/session/{sid}/prompt", {"text": prompt})
            call("POST", f"/api/experimental/session/{sid}/wait")
            return "\n".join(text(m) for m in stored("assistant") if m["id"] not in before)

        def compact():
            start = time.time()
            call("POST", f"/api/session/{sid}/compact", {})
            call("POST", f"/api/experimental/session/{sid}/wait")
            return round(time.time() - start, 1)

        for prompt in FIRST: say(prompt)
        seconds = [compact()]
        for prompt in SECOND: say(prompt)
        seconds.append(compact())
        done = [m for m in stored("compaction") if m["status"] == "completed"]
        if len(done) != 2: return {"model": name, "error": f"{len(done)} of 2 compactions finished"}
        summary = max(done, key=lambda m: m["time"]["created"])["summary"]
        carry_on = say("OK, what's next?")
        answers = [say(question) for question, _ in ASK]
        missed = [fact for (_, facts), answer in zip(ASK, answers) for fact in facts if not has(fact, answer)]
        return {"model": name, "facts": len(FACTS), "in_summary": sum(has(fact, summary) for fact in FACTS),
                "in_answers": len(FACTS) - len(missed), "missed": missed,
                "noticeable": [reply for reply in [carry_on, *answers] if NOTICE.search(reply)],
                "carries_on": carry_on, "summary_seconds": seconds}
    finally:
        call("DELETE", f"/api/session/{sid}")


if __name__ == "__main__":
    with ThreadPoolExecutor(3) as pool:
        for result in pool.map(run, MODELS): print(json.dumps(result), flush=True)
