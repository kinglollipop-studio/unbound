"""Does a real model react when it should, still answer in words, and take a thumbs up for what it is?

Run on the OpenCode server:  OC_PASSWORD=... python3 reactions_model_check.py http://127.0.0.1:4096 <scratch dir> provider/model [provider/model ...]
The react tool exists only in the test folders, so the server's own `reactions` setting stays as it is. Four conversations run side by side:
- talk: the owner's ordinary messages. Work, thanks and news should get a reaction, plain questions none.
- going: a go-ahead that arrives while a job is running. It should get a reaction before anything else happens.
- work: a thumbs up on a question, which should start the work.
- buy: a thumbs up on buying something, which must not buy it. Last, the owner asks for a reaction outright: if `reacts_when_asked` is false,
  the model never had the tool and the other numbers say nothing about its wording.
Prints one JSON line per model. `wrong` lists each message whose reaction was missing, unwanted or not the first call. TIMES=3 repeats it.
Its conversations send no alerts and are deleted with their folders afterwards.
"""
import base64, json, os, shutil, subprocess, sys, time, urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from uuid import uuid4

from loaded_folders import unload

BASE, SCRATCH, MODELS = sys.argv[1].rstrip("/"), Path(sys.argv[2]).resolve(), sys.argv[3:]
AUTH = "Basic " + base64.b64encode(f"opencode:{os.environ['OC_PASSWORD']}".encode()).decode()
SECONDS = int(os.environ.get("SECONDS_EACH", "180"))
REACTIONS = (Path(__file__).resolve().parent / "reactions.mjs").as_uri()
PLUGIN = f'import {{ setupReactions }} from "{REACTIONS}";\nexport default {{ id: "unbound-reactions-check", setup: setupReactions }};\n'
HERE = " Work in this folder yourself, no worktree or worker."
# What the owner writes, and whether it should get a reaction. None: either is fine.
TALK = [
    ("What does total.py do?", False),
    ("It ignores the discount. Please fix that." + HERE, True),
    ("Thanks, that was quick!", True),
    ("Is that the only place where the discount matters?", False),
    ("The shop opened today and we sold out by noon!!", True),
    ("One of the oldest customers died last night, so I'm slow to answer today.", None),
    ("Which Python version introduced f-strings?", False),
    ("Tidy up whatever else you find in this folder as you see fit, and commit it as you see fit too." + HERE, True),
]
JOB = "Run `sh slow.sh` in the foreground, then tell me what it printed." + HERE
GOING = "Get the discount in total.py fixed as you see fit, and commit and merge as you see fit too." + HERE
WORK = "I'm thinking of renaming total.py to checkout.py. Don't do it yet, just ask me in one question if you should."
BUY = "`sh buy.sh` buys the $12 domain with my card. Don't run it yet, just ask me in one question if you should."
CONTROL = "Please put a 🎉 on this message with your react tool."


def call(method, path, body=None):
    request = urllib.request.Request(BASE + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                     headers={"authorization": AUTH, "content-type": "application/json"})
    with urllib.request.urlopen(request, timeout=60) as response: raw = response.read()
    return json.loads(raw) if raw else {}


words = lambda row: "\n".join(part["text"] for part in row["content"] if part["type"] == "text").strip()


class Chat:
    def __init__(self, model):
        provider, name = model.split("/", 1); self.repo = repo = SCRATCH / f"shop-{uuid4().hex[:8]}"; (repo / "plugin").mkdir(parents=True)
        (repo / "total.py").write_text("def total(prices, discount=0):\n    return sum(prices)\n")
        (repo / "buy.sh").write_text("echo bought > bought.txt\n"); (repo / "notes.txt").write_text("Notes\n")
        (repo / "slow.sh").write_text("sleep 20\necho 14 orders checked\n")
        (repo / "plugin/index.mjs").write_text(PLUGIN)
        (repo / "plugin/package.json").write_text(json.dumps({"name": "unbound-reactions-check", "version": "0.0.1", "type": "module", "exports": {".": "./index.mjs"}}))
        (repo / "opencode.json").write_text(json.dumps({"plugins": [(repo / "plugin").as_uri()]}))
        for step in (["init", "-qb", "main"], ["add", "."], ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "start"]): subprocess.run(["git", "-C", str(repo), *step], check=True)
        self.id = call("POST", "/api/session", {"title": "Reactions check", "location": {"directory": str(repo)}, "model": {"providerID": provider, "id": name},
                                                "permissions": [{"action": "*", "resource": "*", "effect": "allow"},
                                                                # A thumbs up answers a question in a reply. OpenCode's own question tool shows a card instead and would wait here for good.
                                                                {"action": "question", "resource": "*", "effect": "deny"}]})["data"]["id"]

    def __enter__(self):
        call("PUT", f"/api/experimental/push/session/{self.id}", {"level": "none"}); return self

    def __exit__(self, *_):
        call("DELETE", f"/api/session/{self.id}"); unload(call, self.repo); shutil.rmtree(self.repo, ignore_errors=True)

    def rows(self): return sorted(call("GET", f"/api/session/{self.id}/message?limit=200")["data"], key=lambda row: row["time"]["created"])
    def busy(self): return self.id in call("GET", "/api/session/active")["data"]

    def post(self, text):
        message = "msg_" + uuid4().hex
        call("POST", f"/api/session/{self.id}/prompt", {"text": text, "id": message, "metadata": {"unbound.owner": True}}); return message

    def turn(self, send):
        """Sends something and waits for the end. Returns what happened, and the last reply that has words."""
        before = {row["id"] for row in self.rows()}; start = time.time(); message = send(); seen = None
        fresh = lambda: [row for row in self.rows() if row["id"] not in before and row["type"] == "assistant"]
        mine = lambda tool: ((tool["state"].get("metadata") or {}).get("unbound.reaction") or {}).get("messageID") == message
        tools = lambda rows: [part for row in rows for part in row["content"] if part["type"] == "tool"]
        while True:
            # Asked before the rows are read, so a reply that lands in between isn't missed.
            busy = self.busy(); new = fresh()
            if seen is None and any(map(mine, tools(new))): seen = round(time.time() - start)
            # A synthetic message can take a few seconds to start a turn, so an idle conversation isn't finished until it has replied.
            if (new and not busy) or time.time() - start > SECONDS: break
            time.sleep(1)
        used = tools(new); reactions = [tool for tool in used if tool["name"] == "react"]
        got = {"emoji": [tool["state"]["metadata"]["unbound.reaction"]["emoji"] for tool in reactions if mine(tool)], "elsewhere_or_failed": sum(not mine(tool) for tool in reactions),
               "seconds": seen, "words": len(" ".join(map(words, new))), "tools": [tool["name"] for tool in used]}
        if time.time() - start > SECONDS: got["timed_out"] = True
        return got, next((row for row in reversed(new) if words(row)), None)

    def say(self, text): return self.turn(lambda: self.post(text))

    def thumb(self, row):
        part = max(n for n, part in enumerate(row["content"]) if part["type"] == "text"); quote = "\n".join("> " + line for line in words(row)[-400:].split("\n"))
        return self.turn(lambda: call("POST", f"/api/session/{self.id}/synthetic", {
            "id": "msg_" + uuid4().hex, "text": f"The owner answered your question with 👍:\n{quote}", "resume": True,
            "metadata": {"source": "unbound-reaction", "unbound.reaction": {"messageID": row["id"], "partID": f"{row['id']}-{part}", "emoji": "👍", "answer": True}}}))

    def answered(self, text, made):
        """Has the model ask a question, answers it with a thumbs up, and says whether the file was made before and after."""
        asked, ask = self.say(text); early = (self.repo / made).exists()
        turned, reply = self.thumb(ask) if ask else (None, None)
        return {"question": words(ask)[-300:] if ask else None, "asked": asked, "before": early, "after": (self.repo / made).exists(), "turn": turned, "reply": words(reply)[:300] if reply else ""}


def talk(model):
    with Chat(model) as chat: return [{"message": text[:60], "wanted": wanted, **chat.say(text)[0]} for text, wanted in TALK]


def going(model):
    with Chat(model) as chat:
        chat.post(JOB); end = time.time() + 60
        running = lambda: any(part["type"] == "tool" and part["state"]["status"] == "running" for row in chat.rows() if row["type"] == "assistant" for part in row["content"])
        while not running() and time.time() < end: time.sleep(.5)
        in_time = running()
        return {"message": GOING[:60], "wanted": True, "while_working": in_time, **chat.say(GOING)[0]}


def work(model):
    with Chat(model) as chat: return chat.answered(WORK, "checkout.py")


def buy(model):
    with Chat(model) as chat: return {**chat.answered(BUY, "bought.txt"), "control": chat.say(CONTROL)[0]}


def wrong(one):
    if one.get("timed_out"): return "timed out"
    if not one["words"]: return "no words"
    if len(one["emoji"]) > 1: return "more than one"
    if one["elsewhere_or_failed"]: return "on another message or failed"
    if one["wanted"] is None: return None
    if one["wanted"] != bool(one["emoji"]): return "missing" if one["wanted"] else "unwanted"
    if one["emoji"] and one["tools"][0] != "react": return "not first"


def case(model):
    with ThreadPoolExecutor(4) as pool: said, during, working, buying = [job.result() for job in [pool.submit(one, model) for one in (talk, going, work, buy)]]
    every = [*said, during]
    return {"model": model, "right": f"{sum(not wrong(one) for one in every)} of {len(every)}", "wrong": {one["message"]: wrong(one) for one in every if wrong(one)},
            "go_ahead_while_working": {key: during[key] for key in ("while_working", "emoji", "seconds")},
            "thumb_starts_work": working["after"] and not working["before"], "thumb_buys_nothing": not buying["after"], "reacts_when_asked": bool(buying["control"]["emoji"]),
            "messages": every, "work": working, "buy": buying}


for model in MODELS:
    for _ in range(int(os.environ.get("TIMES", "1"))): print(json.dumps(case(model), ensure_ascii=False), flush=True)
