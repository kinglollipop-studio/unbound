"""Run one of the checks here with this whole plugin, hooks included, without touching the one a server runs.

Run on the OpenCode server:  PLUGIN=<this folder at the version to try> OC_PASSWORD=... python3 with_plugin.py wrap_check.py http://127.0.0.1:4096 <scratch dir> provider/model
with_texts.py only swaps the words. This gives the check's throwaway folder a copy of the plugin under a name of its own, with its own
storage and memory, and takes the installed one out of that folder. The copy only hears events of the check's own conversations.
The installed plugin still hears events of every folder. It leaves the conversations alone because of their agent's name, but not
their workers: minutes after a report it may send a reminder of its own. Such a run is named in SEEN, and doesn't count.
OPTIONS=<json> adds to the options below. Nothing that reaches the owner's other conversations, notes or phone is on.
Each folder gets a line in SEEN (default <scratch dir>/plugin-seen.log) once the copy runs there. No line means the run doesn't count.
"""
import atexit, io, json, os, re, runpy, shutil, subprocess, sys, tempfile, threading, urllib.request
from pathlib import Path

INSTALLED, AGENT = "unbound-role-selector", "proactive-trial"
OPTIONS = {"quietLines": True, "reactions": True, "alerts": False, "memory": False, "places": False, "projects": False, "repositories": False, "senders": False, "pictures": False,
           "updates": {"ignoreAgents": ["explore"]}, **json.loads(os.environ.get("OPTIONS", "{}"))}
WRAPPER = """import { appendFileSync } from "node:fs";
import role from "./role/index.mjs";
export default { id: "unbound-role-trial", async setup(original) {
  const roots = original.options.roots, own = new Set();
  const isOwn = async (sessionID) => {
    if (!sessionID || own.has(sessionID)) return Boolean(sessionID);
    const session = await original.session.get({ sessionID }).catch(() => undefined);
    const yes = Boolean(session) && (own.has(session.parentID) || roots.some((root) => session.location?.directory === root || session.location?.directory?.startsWith(root + "/")));
    if (yes) own.add(sessionID);
    return yes;
  };
  const event = Object.create(original.event, { subscribe: { value: async function* (input) {
    for await (const one of original.event.subscribe(input)) if (await isOwn(one.data?.sessionID ?? one.data?.form?.sessionID)) yield one;
  } } });
  const session = Object.create(original.session, { synthetic: { value: (note) => original.session.synthetic({ ...note, metadata: { ...note.metadata, "unbound.trial": true } }) } });
  const stop = await role.setup(Object.create(original, { event: { value: event }, session: { value: session } }));
  appendFileSync(original.options.seen, roots.join() + "\\n");
  return stop;
} };
"""

place = Path(tempfile.mkdtemp(prefix="unbound-trial-"))
atexit.register(shutil.rmtree, place, True)


def build(source):
    shutil.copytree(source, place / "role", ignore=shutil.ignore_patterns("*.py", "*.test.mjs", "node_modules", "__pycache__"))
    for file in (place / "role").glob("*.mjs"):
        # What copies in one process share, and the interface the app calls, need names of their own too.
        file.write_text(re.sub(r'Symbol\.for\("unbound\.', 'Symbol.for("unbound.trial.', file.read_text()).replace('id: "unbound.role-selector"', 'id: "unbound.role-trial"'))
    (place / "index.mjs").write_text(WRAPPER)
    (place / "package.json").write_text('{"name": "unbound-role-trial", "version": "0.0.0", "type": "module", "exports": {".": "./index.mjs"}}\n')


prepared, lock = set(), threading.Lock()


def prepare(folder):
    with lock:
        if folder in prepared: return
        settings = Path(folder) / "opencode.json"; config = json.loads(settings.read_text()) if settings.exists() else {}
        options = {**OPTIONS, "roots": sorted({folder, os.path.realpath(folder)}), "seen": str(SEEN)}
        config = {**config, "agents": {**config.get("agents", {}), AGENT: {"mode": "primary", "description": "The coordinator of a check"}},
                  "plugins": [*config.get("plugins", []), f"-{INSTALLED}", {"package": place.as_uri(), "options": options}]}
        settings.write_text(json.dumps(config))
        git = lambda *args: subprocess.run(["git", "-C", folder, "-c", "user.name=t", "-c", "user.email=t@example.invalid", *args], capture_output=True)
        if git("rev-parse", "HEAD").returncode == 0: git("add", "-f", "opencode.json"); git("commit", "-q", "--amend", "--no-edit")
        prepared.add(folder)


send, spoiled = urllib.request.urlopen, set()
# What waits for the owner is added by a hook of the folder itself, so that note is always the copy's.
foreign = lambda one: one["type"] == "synthetic" and one.get("text", "").startswith("<task-updates>") and "Still waiting for the owner:" not in one["text"] and not one.get("metadata", {}).get("unbound.trial")


def urlopen(request, *args, **kwargs):
    if getattr(request, "method", None) == "POST" and request.full_url.endswith("/api/session") and request.data:
        body = json.loads(request.data); folder = body.get("location", {}).get("directory")
        if folder and not body.get("parentID"): prepare(folder); request.data = json.dumps({**body, "agent": AGENT}).encode()
    response = send(request, *args, **kwargs)
    if getattr(request, "method", None) != "GET" or "/message" not in request.full_url: return response
    with response: raw = response.read()
    if any(map(foreign, json.loads(raw)["data"])) and (chat := request.full_url.split("/session/")[1].split("/")[0]) not in spoiled:
        spoiled.add(chat); print(f"The installed plugin reminded {chat}, so this run doesn't count.", file=sys.stderr)
        with SEEN.open("a") as log: log.write(f"spoiled by the installed plugin: {chat}\n")
    return io.BytesIO(raw)


if __name__ == "__main__":
    SEEN = Path(os.environ.get("SEEN", Path(sys.argv[3]) / "plugin-seen.log")).resolve()
    build(Path(os.environ["PLUGIN"]).resolve())
    urllib.request.urlopen = urlopen
    script = Path(__file__).resolve().parent / sys.argv[1]
    sys.argv = [str(script), *sys.argv[2:]]
    runpy.run_path(str(script), run_name="__main__")
