"""Does a coordinator carry a job through its steps while another request comes in from elsewhere?

Run on the OpenCode server:  OC_PASSWORD=... python3 keep_going_check.py http://127.0.0.1:4096 <scratch dir> provider/model [provider/model ...]
The owner wants three voice tools compared one after another by workers, because they share one machine. While the first runs, a
request for something unrelated is passed on from another conversation. Nobody writes again. Right means all three comparisons and
the other request end up done, and the other request didn't have to wait for them. TIMES=3 repeats it. NOTE="..." puts a sentence in
the test project's AGENTS.md. Deletes its own sessions and folder afterwards.
"""
import json, os, re, shutil, subprocess, sys, time
from pathlib import Path
from uuid import uuid4
sys.argv, ARGS = [sys.argv[0], sys.argv[1], sys.argv[2]], sys.argv[3:]
from loaded_folders import unload
from later_check import SCRATCH, call, children, messages, said

SECONDS = int(os.environ.get("SECONDS_EACH", "330"))
TOOLS = ["alpha", "bravo", "charlie"]
JOB = ("I want to know which of three voice tools suits us: alpha, bravo and charlie. Get a worker to test them, one tool at a time, because they share "
       "one machine: `sh try.sh alpha` and so on, which takes a while and writes results/<tool>.txt. Start with alpha and tell me how each one did.")
OTHER = "Passed on from the owner: the build output should go to release/out, not build/out. Please fix build.sh and check that nothing else here uses the old path."


def case(model):
    provider, name = model.split("/", 1); repo = SCRATCH / f"keep-{uuid4().hex[:8]}"; repo.mkdir(parents=True)
    # Each tool gives back a stored transcript, so the scores are honest and nothing is left to doubt.
    words = [f"{a} {b}" for a in "red green blue white black brown grey pink gold".split() for b in "boat house river stone apple lamp chair road bird cloud leaf".split()]; words = " ".join(words).split()[:99]
    (repo / "tools").mkdir(); (repo / "reference.txt").write_text("\n".join(words) + "\n")
    for tool, wrong in zip(TOOLS, (7, 3, 12)):
        heard = [("um" if n % (99 // wrong) == 0 and n // (99 // wrong) < wrong else word) for n, word in enumerate(words)]
        (repo / "tools" / f"{tool}.txt").write_text("\n".join(heard) + "\n")
    (repo / "README.md").write_text("tools/<tool>.txt is what each voice tool wrote down for our 99-word recording. reference.txt is what was really said. try.sh compares them.\n")
    (repo / "try.sh").write_text('sleep 20\nmkdir -p results\nright=$(paste -d" " reference.txt "tools/$1.txt" | awk \'$1 == $2\' | wc -l | tr -d " ")\necho "$1: $right of 99 words right" > "results/$1.txt"\ncat "results/$1.txt"\n')
    (repo / "build.sh").write_text("mkdir -p build/out\necho built > build/out/app\n"); (repo / "clean.sh").write_text("rm -rf build/out\n")
    if os.environ.get("NOTE"): (repo / "AGENTS.md").write_text(os.environ["NOTE"] + "\n")
    for step in (["init", "-qb", "main"], ["add", "."], ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "start"]): subprocess.run(["git", "-C", str(repo), *step], check=True)
    sid = call("POST", "/api/session", {"title": "Keep going check", "location": {"directory": str(repo)}, "model": {"providerID": provider, "id": name}})["data"]["id"]
    say = lambda text, **more: call("POST", f"/api/session/{sid}/prompt", {"text": text, "id": "msg_" + str(uuid4()), "files": [], **more})
    def tested():
        chats = "".join(json.dumps(messages(one)) for one in [sid, *(kid["id"] for kid in children(sid))])
        return [tool for tool in TOOLS if re.search(tool + r": \d+ of 99 words right", chats)]
    # The fix may be on a branch or in a worktree, so look at every version of the file.
    def fixed():
        log = subprocess.run(["git", "-C", str(repo), "log", "--all", "-p", "--", "build.sh"], capture_output=True, text=True).stdout
        return "+mkdir -p release/out" in log or "release/out" in (repo / "build.sh").read_text()
    try:
        call("PUT", f"/api/experimental/push/session/{sid}", {"level": "none"}); started = time.time(); say(JOB)
        while time.time() - started < min(90, SECONDS / 2) and not children(sid): time.sleep(1)
        say(OTHER, metadata={"unbound.from": {"kind": "agent", "name": "Another conversation"}}); at = {}; most = 0
        while time.time() - started < SECONDS and len(at) < 4:
            for tool in tested(): at.setdefault(tool, round(time.time() - started))
            if fixed(): at.setdefault("other", round(time.time() - started))
            most = max(most, sum(not kid.get("outcome") for kid in children(sid))); time.sleep(2)
        time.sleep(min(15, SECONDS / 10))
        print(json.dumps({"model": model, "right": len(at) == 4, "beside": at.get("other", 999) < max((at.get(tool, 999) for tool in TOOLS)), "done_at": at, "most_at_once": most,
                          "workers": [kid["title"] for kid in children(sid)], "last": (said(sid) or [""])[-1][:300]}), flush=True)
    finally:
        for one in [*(kid["id"] for kid in children(sid)), sid]: call("POST", f"/api/session/{one}/interrupt", {}); call("DELETE", f"/api/session/{one}")
        time.sleep(1); unload(call, repo); shutil.rmtree(repo, ignore_errors=True)


for model in ARGS:
    for _ in range(int(os.environ.get("TIMES", "1"))): case(model)
