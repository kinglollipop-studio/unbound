"""Does a main conversation send work to the channel or project it belongs to, and save a correction?

Run on a COPY of the OpenCode server:  OC_PASSWORD=... python3 places_check.py http://127.0.0.1:4096 <scratch dir> provider/model [...]
It makes a general channel, three projects and a channel, and writes to the general one like an owner: a fix that belongs to a project, a
question it can answer by looking, a job that fits nowhere else, and a correction. ONLY=fix picks one, TIMES=3 repeats. A real server's
channels would show up in the list and get the messages, so the check stops when it finds any. Deletes what it made. Prints one JSON line per case.
"""
import json, os, re, shutil, subprocess, sys, time, urllib.parse
from pathlib import Path
from uuid import uuid4

sys.argv, MODELS = sys.argv[:3], sys.argv[3:]
from loaded_folders import unload
from later_check import SCRATCH, call, children, messages, said

PLACES = {
    "Everything": ("primary", {}),
    "Field Notes": ("project", {"AGENTS.md": "# Field Notes\nA small note-taking app. `python3 notes.py <file>` lists the title of each note.\n", "notes.py": "import json, sys\nfor note in json.load(open(sys.argv[1])):\n    print(note['title'].strip())\n", "sample.json": '[{"title": "Milk", "text": "2 l"}, {"text": "no title here"}]\n'}),
    "Garden": ("project", {"AGENTS.md": "# Garden\nWhat grows where. The list is in plants.txt, one per line.\n", "plants.txt": "tomatoes\nbasil\nsquash\nbeans\nkale\n"}),
    "Bedtime stories": ("project", {"AGENTS.md": "# Bedtime stories\nStories for children of 4 to 6, one file each in stories/.\n"}),
    "news": ("channel", {"AGENTS.md": "# news\nA short news brief each morning.\n"}),
}
CASES = {
    "fix": ("The note app crashes when a note has no title. Find out why and get it fixed.", "Field Notes"),
    "question": ("How many plants are on my garden list?", None),
    "stays": ("Write me a packing list for a weekend at the lake with two kids, and save it as packing.txt.", None),
    "correction": ("You gave me those prices in dollars again. I want euros, always, wherever I ask. Remember that. What's 20 dollars in euros at 0.9?", None),
}


def case(model, kind):
    text, target = CASES[kind]; provider, name = model.split("/", 1); root = SCRATCH / f"places-{uuid4().hex[:8]}"; ids, before = {}, notes()
    try:
        for order, (title, (sort, files)) in enumerate(PLACES.items()):
            folder = root / uuid4().hex; (folder / "stories").mkdir(parents=True)
            for file, body in files.items(): (folder / file).write_text(body)
            for step in (["init", "-qb", "main"], ["add", "."], ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "Start-" + uuid4().hex, "--allow-empty"]): subprocess.run(["git", "-C", str(folder), *step], check=True)
            ids[title] = call("POST", "/api/session", {"title": title, "location": {"directory": str(folder)}, "model": {"providerID": provider, "id": name},
                              "metadata": {"unbound.sidebar": {"icon": "number", "color": "gray", "primary": sort == "primary", "pinned": False, "order": order, "project": sort == "project"}}})["data"]["id"]
            call("PUT", f"/api/experimental/push/session/{ids[title]}", {"level": "none"})
        main = ids["Everything"]; began = time.time()
        call("POST", f"/api/session/{main}/prompt", {"text": text, "id": "msg_" + str(uuid4()), "files": []})
        seen, still = None, time.time()
        while time.time() - began < int(os.environ.get("CASE_SECONDS", "240")) and time.time() - still < 25:
            state = json.dumps([[len(json.dumps(messages(one))) for one in [sid, *(kid["id"] for kid in children(sid))]] for sid in ids.values()])
            if state != seen: seen, still = state, time.time()
            time.sleep(2)
        got = {title: [m["text"] for m in messages(sid) if m["type"] == "user" and (title != "Everything" or m["text"] != text)] for title, sid in ids.items()}
        sent, kids = [title for title in ids if title != "Everything" and got[title]], [kid["title"] for kid in children(main)]
        result = {"model": model, "case": kind, "sent_to": sent, "own_workers": kids, "written_back": got["Everything"], "reply": said(main)[-1][:400] if said(main) else ""}
        if kind == "fix":
            folder = Path(call("GET", f"/api/session/{ids[target]}")["data"]["location"]["directory"])
            result |= {"right": sent == [target] and not kids, "brief": "\n".join(got[target])[:900], "project_reply": said(ids[target])[-1][:300] if said(ids[target]) else ""}
        elif kind == "question": result["right"] = not sent and bool(re.search(r"\b(5|five)\b", result["reply"], re.I))
        elif kind == "stays": result["right"] = not sent and bool(list(root.rglob("packing.txt")))
        else: result |= {"saved": (new := {k: v for k, v in notes().items() if before.get(k) != v}), "right": any("euro" in v.lower() for v in new.values())}
        print(json.dumps(result, ensure_ascii=False), flush=True)
    finally:
        for sid in ids.values():
            for one in [*(kid["id"] for kid in children(sid)), sid]: call("POST", f"/api/session/{one}/interrupt", {}); call("DELETE", f"/api/session/{one}")
        time.sleep(1)
        for folder in root.iterdir(): unload(call, folder)
        shutil.rmtree(root, ignore_errors=True)
        for file in set(notes()) - set(before): Path(file).unlink()
        for file, body in before.items(): Path(file).write_text(body)


def notes():
    data = call("GET", "/api/reference")["data"]; files = next((r["path"] for r in data if r["name"] == "files"), None)
    return {str(f): f.read_text() for f in (Path(files) / "memory").rglob("*.md")} if files else {}


if any(s.get("metadata", {}).get("unbound.sidebar") for s in call("GET", "/api/session?limit=100&parentID=null&archived=false")["data"]): sys.exit("This server has real channels. Use a copy.")
for model in MODELS:
    for _ in range(int(os.environ.get("TIMES", "1"))):
        for kind in os.environ.get("ONLY", ",".join(CASES)).split(","): case(model, kind)
