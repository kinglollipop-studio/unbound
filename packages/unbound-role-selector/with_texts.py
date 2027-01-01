"""Run one of the checks here with other role instructions, without touching the running server.

Run on the OpenCode server:  TEXTS=<an index.mjs with the instructions to try> OC_PASSWORD=... python3 with_texts.py later_check.py http://127.0.0.1:4096 <scratch dir> provider/model
Before a check opens a conversation in its throwaway folder, this adds a small project plugin there. It replaces the installed role
instructions in that folder only. Run both the old and the new text this way, so the two runs differ in nothing else.
BASE=edits or BASE=own also changes OpenCode's own prompt, as base.mjs describes. Leave it out to measure the role instructions alone.
Each conversation gets a line in SEEN (default <scratch dir>/texts-seen.log) when the replacement was used. No line means the run doesn't count.
QUIET=1, DESIGNER=1 and ASKS=1 take the text with that option on. QUIET also adds the notes of the news.mjs beside the text.
KEEP=<dir> saves every conversation there before the check deletes it, to read why something went wrong.
"""
import atexit, json, os, re, runpy, shutil, subprocess, sys, tempfile, threading, urllib.request
from pathlib import Path

PLUGIN_TEMPLATE = """import { appendFileSync } from "node:fs";
import { OWN, editBase } from %s;
const base = %s;
const texts = %s;
const link = /\\n\\nFor detailed procedures when relevant, consult [^\\n]*/;
const swap = (text) => {
  for (const [start, fresh] of Object.entries(texts)) {
    const at = text.indexOf(start);
    if (at < 0) continue;
    const last = link.exec(text.slice(at));
    if (last) return text.slice(0, at) + fresh + text.slice(at + last.index + last[0].length);
    // Without the link, the role text runs to the end, because the plugin adds it last.
    return text.startsWith(fresh, at) ? text : text.slice(0, at) + fresh;
  }
  return text;
};
export default { id: "unbound-roles", async setup(ctx) {
  await watch(ctx);
  for (const name of ["context", "compaction", "generate"]) await ctx.session.hook(name, (event) => {
    let used = false;
    const role = event.system.some((part) => part.text?.includes("## Running the project\\n")) ? "coordinator" : "worker";
    const first = event.system[0]?.text;
    // On Claude Agent, index.mjs already pushed the role text into an empty system list; a custom agent keeps its own prompt in system[0].
    const general = typeof first !== "string" || /^# Harness\\n/m.test(first) || Object.keys(texts).some((start) => first.startsWith(start));
    if (base) editBase(event.system, role, base);
    const old = event.system.find((part) => Object.keys(texts).some((start) => part.text?.includes(start)))?.text;
    for (const part of event.system) if (typeof part.text === "string") { const next = swap(part.text); used ||= next !== part.text; part.text = next; }
    if (typeof event.options?.claudeCodeInstructions === "string") {
      // Other plugins may have added their own text after the role there, so only the role itself is replaced.
      const copy = event.options.claudeCodeInstructions;
      let claude = old && copy.includes(old) ? copy.replace(old, () => swap(old)) : swap(copy);
      if (base) {
        const start = Object.keys(texts)[role === "coordinator" ? 0 : 1];
        const at = claude.indexOf(start);
        // Replace or drop any # Who you are block the server plugin put before the role heading.
        if (at >= 0) {
          const copied = claude.slice(0, at).replace(/\\n\\n$/, "").replace(/(?:^|\\n\\n)# Who you are\\n(?:(?!\\n\\n# Who you are\\n)[\\s\\S])*$/, "");
          claude = [copied, base === "own" && general && OWN[role], claude.slice(at)].filter(Boolean).join("\\n\\n");
        }
      }
      event.options.claudeCodeInstructions = claude;
    }
    if (used || event.system.some((part) => Object.values(texts).some((text) => part.text?.includes(text)))) appendFileSync(%s, name + " " + event.sessionID + "\\n");
  });
} };
"""

# The notes that go with quiet lines. The installed plugin's own reminders stay on, so there can be more messages than there would be.
NEWS_TEMPLATE = """import { setupNews } from %s;
const watch = async (ctx) => {
  const news = setupNews(ctx, { ignoreAgents: ["explore", "proactive"], quietLines: true });
  const isMain = async (sessionID) => !(await ctx.session.get({ sessionID }).catch(() => undefined))?.parentID;
  await ctx.session.hook("experimental.step", async (event) => {
    if (!(await isMain(event.sessionID))) return;
    await news.started({ agent: "general", parentID: event.sessionID });
    const due = await news.step(event.sessionID, event.first).catch(() => undefined);
    if (due) event.messages.push(due);
  });
  await ctx.session.hook("experimental.idle", async (event) => { if (await isMain(event.sessionID)) await news.stopped(event.sessionID).catch(() => undefined); });
};
"""


def build_plugin(texts_path, seen_path, base=""):
    texts_path = Path(texts_path).resolve()
    # Versions up to 1.5.16 end with a link to a file of procedures. It is left out of both texts, so it can't explain a difference.
    source = texts_path.read_text()
    news = texts_path.parent / "news.mjs"
    if "${QUIET_REPLY}" in source:
        literal = re.search(r'^export const QUIET_REPLY = ("[^"\n]*");$', news.read_text(), re.M)
        if not literal:
            raise ValueError("Could not read the candidate's quiet reply token")
        source = source.replace("${QUIET_REPLY}", json.loads(literal[1]))
    on = {name for name, option in (("app", "QUIET"), ("designer", "DESIGNER"), ("asks", "ASKS")) if os.environ.get(option)}
    def words(name):
        found = re.search(rf"const {name} = (`(?:\\.|[^`\\])*`|\"(?:\\.|[^\"\\])*\"|'(?:\\.|[^'\\])*');", source)
        return found[1][1:-1].replace("\\n", "\n").replace("\\'", "'").replace('\\"', '"') if found else ""
    source = re.sub(r"\$\{(\w+) \? (\w+|\"\") : (\w+|\"\")\}", lambda one: words(one[2] if one[1] in on else one[3]), source)
    new = {start: re.search(rf"const {role} = (?:\([^)]*\) => )?`({start}(?:\\.|[^`\\])*)`;", source)[1].split("\n\nFor detailed procedures")[0].replace("\\`", "`")
           for role, start in (("coordinator", "## Running the project\n"), ("worker", "## Executing the assignment\n"))}
    base_file = texts_path.parent / "base.mjs" if base and (texts_path.parent / "base.mjs").exists() else Path(__file__).resolve().parent / "base.mjs"
    extra = NEWS_TEMPLATE % json.dumps(news.as_uri()) if os.environ.get("QUIET") and news.exists() else "const watch = async () => {};\n"
    return extra + PLUGIN_TEMPLATE % (json.dumps(base_file.as_uri()), json.dumps(base), json.dumps(new), json.dumps(str(Path(seen_path).resolve())))


def write_plugin(plugin):
    # Outside the project, because a model that finds the plugin there guesses that it is being tested.
    place = Path(tempfile.mkdtemp(prefix="unbound-roles-")) / "index.mjs"
    atexit.register(shutil.rmtree, place.parent, True)
    place.write_text(plugin)
    place.with_name("package.json").write_text('{"name": "unbound-roles", "version": "0.0.0", "type": "module", "main": "index.mjs", "exports": "./index.mjs"}\n')
    return place


PLACE = None
prepared = set()
prepare_lock = threading.Lock()


def prepare(folder):
    folder = Path(folder)
    with prepare_lock:
        if str(folder) in prepared: return
        # A check may have its own settings for the folder. A list of plugins in a project adds to the server's own.
        settings = folder / "opencode.json"; config = json.loads(settings.read_text()) if settings.exists() else {}
        settings.write_text(json.dumps({**config, "plugins": [*config.get("plugins", []), {"package": PLACE.parent.as_uri()}]}))
        git = lambda *args: subprocess.run(["git", "-C", str(folder), "-c", "user.name=t", "-c", "user.email=t@example.invalid", *args], capture_output=True, text=True)
        # Worktrees only get what is committed, so the workers in them would keep the installed text otherwise.
        if git("rev-parse", "HEAD").returncode == 0: git("add", "-f", "opencode.json"); git("commit", "-q", "--amend", "--no-edit")
        prepared.add(str(folder))


send = urllib.request.urlopen


def urlopen(request, *args, **kwargs):
    if os.environ.get("KEEP") and getattr(request, "method", None) == "DELETE" and "/api/session/" in request.full_url:
        sid = request.full_url.rsplit("/", 1)[-1]; keep = Path(os.environ["KEEP"]); keep.mkdir(parents=True, exist_ok=True)
        with send(urllib.request.Request(request.full_url + "/message?limit=200", headers=request.headers), timeout=60) as response: (keep / f"{sid}.json").write_bytes(response.read())
    if getattr(request, "method", None) == "POST" and request.full_url.endswith("/api/session") and request.data:
        folder = json.loads(request.data).get("location", {}).get("directory")
        if folder: prepare(folder)
    return send(request, *args, **kwargs)


if __name__ == "__main__":
    SEEN = Path(os.environ.get("SEEN", Path(sys.argv[3]) / "texts-seen.log")).resolve()
    PLACE = write_plugin(build_plugin(os.environ["TEXTS"], SEEN, os.environ.get("BASE", "")))
    urllib.request.urlopen = urlopen
    script = Path(__file__).resolve().parent / sys.argv[1]
    sys.argv = [str(script), *sys.argv[2:]]
    runpy.run_path(str(script), run_name="__main__")
