import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import path from "node:path";
import { after, test } from "node:test";
import { effect, folder, leading, recoverable, setupApprovals, words } from "./approvals.mjs";

const root = mkdtempSync(path.join(import.meta.dirname, ".approvals-"));
after(() => rmSync(root, { recursive: true, force: true }));
const git = (cwd, ...args) => execFileSync("git", ["-C", cwd, "-c", "user.name=t", "-c", "user.email=t@example.invalid", ...args], { encoding: "utf8", stdio: "pipe" });
const put = (file, text = "x") => (mkdirSync(path.dirname(file), { recursive: true }), writeFileSync(file, text));

let count = 0;
function repo() {
  const at = path.join(root, `r${count++}`), remote = `${at}.git`;
  mkdirSync(at); git(root, "init", "-q", "--bare", "-b", "main", remote); git(at, "init", "-qb", "main");
  git(at, "config", "user.email", "t@example.invalid");
  put(`${at}/src/a.js`); put(`${at}/docs/b.md`); put(`${at}/.gitignore`, "build/\nnode_modules/\n.env\nprivate/\n");
  git(at, "add", "."); git(at, "commit", "-qm", "i"); git(at, "remote", "add", "origin", remote); git(at, "push", "-qu", "origin", "main");
  return at;
}
const all = async (at, expected, ...commands) => {
  for (const command of commands) assert.equal(await recoverable(command, at), expected, command);
};

test("deletes go through when Git or a rebuild has everything", async () => {
  const at = repo();
  put(`${at}/build/out.js`); put(`${at}/node_modules/x/i.js`);
  await all(at, true, "rm -rf build", "rm -r ./src", "rm -rf 'docs' build node_modules", "rm -rf missing", `/bin/rm -rf ${at}/build`);
  await all(at, false, "rm src -rf", "rm -rf build\nls", "rm -rf =build");
});

test("deletes ask when something exists only there, or the command isn't plain", async () => {
  const at = repo();
  put(`${at}/notes/only.txt`); put(`${at}/private/keys.txt`); put(`${at}/docs/new.md`); put(`${at}/src/a.js`, "edited");
  mkdirSync(`${at}/config`); put(`${at}/config/.env`); put(`${at}/build/x`); symlinkSync(root, `${at}/link`);
  await all(at, false, "rm -rf notes", "rm -rf private", "rm -rf docs", "rm -rf src", "rm -rf config", "rm -rf .", "rm -rf .git", "rm -rf link",
    "rm -rf build notes", "rm -rf ../r0", "rm -rf *", "rm -rf ~/x", 'rm -rf "$HOME"', "rm -rf $(pwd)", "rm -rf /", "rm -rf /home", "rm -rf /tmp",
    "rm -rf", "rm -rf --no-preserve-root build", "sudo rm -rf build", "ssh fixture.example rm -rf build", "gh repo delete x", "mkfs /dev/sda");
  await all(undefined, false, "rm -rf build");
});

test("a repository, or a folder outside Git, is never waved through", async () => {
  const at = repo(), nested = `${at}/build-tools`;
  mkdirSync(nested); git(nested, "init", "-q");
  await all(at, false, "rm -rf build-tools");
  await all(root, false, `rm -rf ${at}`);
});

test("temporary folders go through unless they hold a repository's only copy", async () => {
  const tmp = mkdtempSync("/tmp/approvals-"), source = repo();
  try {
    put(`${tmp}/a/x`); git(tmp, "clone", "-q", `${source}.git`, "clean"); git(tmp, "clone", "-q", `${source}.git`, "ahead");
    git(`${tmp}/ahead`, "commit", "-q", "--allow-empty", "-m", "unpushed");
    await all("/", true, `rm -rf ${tmp}/a`, `rm -rf ${tmp}/clean`);
    await all("/", false, `rm -rf ${tmp}/ahead`, `rm -rf ${tmp}/../etc`);
  } finally { rmSync(tmp, { recursive: true, force: true }); }
});

test("resets and cleans go through only on a saved tree", async () => {
  const at = repo(); git(at, "commit", "-q", "--allow-empty", "-m", "second");
  await all(at, false, "git reset --hard no-such-commit", "git clean -ffd");
  await all(at, true, "git reset --hard", "git reset --hard HEAD~1", "git clean -fdx", `git -C ${at} reset --hard origin/main`);
  put(`${at}/new.txt`);
  await all(at, true, "git reset --hard HEAD", "git reset --hard origin/main");
  await all(at, false, "git clean -fd");
  put(`${at}/src/a.js`, "edited");
  await all(at, false, "git reset --hard", "git reset --hard HEAD");
});

test("a forced worktree removal needs saved files and a branch that keeps the commits", async () => {
  const at = repo(), tree = `${at}-tree`;
  git(at, "worktree", "add", "-qb", "topic", tree); put(`${tree}/build/x`);
  await all(at, true, `git worktree remove --force ${tree}`);
  put(`${tree}/new.txt`);
  await all(at, false, `git worktree remove --force ${tree}`);
  rmSync(`${tree}/new.txt`); git(tree, "checkout", "-q", "--detach"); git(tree, "commit", "-q", "--allow-empty", "-m", "loose");
  await all(at, false, `git worktree remove -f ${tree}`, `git worktree remove -f -f ${tree}`);
});

test("force pushes go through only with a lease and off the main branch", async () => {
  const at = repo(); git(at, "switch", "-qc", "topic"); git(at, "push", "-qu", "origin", "topic");
  await all(at, true, "git push --force-with-lease", "git push --force-with-lease origin topic", "git push -u origin HEAD --force-with-lease");
  await all(at, false, "git push --force", "git push -f origin topic", "git push --force-with-lease origin main", "git push --force-with-lease origin topic:main",
    "git push origin +topic", "git push --mirror", "git push --force-with-lease --delete origin topic");
  git(at, "switch", "-q", "main");
  await all(at, false, "git push --force-with-lease");
});

test("the folder and the deletions are known only when nothing else runs first", async () => {
  const at = repo(); mkdirSync(`${at}/app`);
  const first = (command, ...risky) => leading({ command }, at, risky);
  assert.deepEqual(await first("rm -rf build && npm run build", "rm -rf build"), at);
  assert.deepEqual(await first("cd app && rm -rf build; rm -rf dist || true", "rm -rf build", "rm -rf dist"), `${at}/app`);
  assert.deepEqual(await first("rm -rf build 2>/dev/null; cd app; ls", "rm -rf build"), at);
  for (const [command, ...risky] of [["mv notes build && rm -rf build", "rm -rf build"], ["cd missing && true; rm -rf notes", "rm -rf notes"], ["cd missing && rm -rf notes", "rm -rf notes"],
    ["cd - && rm -rf notes", "rm -rf notes"], ["cd app; rm -rf notes", "rm -rf notes"], ["rm -rf build & ls", "rm -rf build"], ["rm -rf build-tools", "rm -rf build"],
    ["rm -rf build; ls; rm -rf dist", "rm -rf build", "rm -rf dist"], ["for x in a; do rm -rf build; done", "rm -rf build"]]) assert.equal(await first(command, ...risky), undefined, command);

  assert.equal(folder({ command: "rm -rf build" }, "/p"), "/p");
  assert.equal(folder({ command: "rm -rf build", workdir: "app" }, "/p"), "/p/app");
  assert.equal(folder({ command: "rm -rf x", machine: "mac" }, "/p"), undefined);
  assert.equal(words("rm -rf `x`"), undefined);
});

test("only a plain ask is settled, and every other command in it must already be allowed", async () => {
  const at = repo(), hooks = {};
  put(`${at}/build/x`);
  const rules = [{ action: "*", resource: "*", effect: "allow" }, { action: "shell", resource: "rm* -r*", effect: "ask" }, { action: "shell", resource: "git reset*", effect: "ask" }, { action: "shell", resource: "git clean*", effect: "ask" }, { action: "shell", resource: "gh repo delete*", effect: "ask" }];
  assert.equal(effect(rules, "shell", "rm -rf x"), "ask"); assert.equal(effect(rules, "shell", "ls"), "allow"); assert.equal(effect([], "shell", "ls"), "ask");
  const ctx = {
    tool: { hook: async (_, run) => void (hooks.before = run) }, permission: { hook: async (_, run) => void (hooks.evaluate = run) },
    session: { get: async () => ({ location: { directory: at } }) }, agent: { get: async () => ({ data: { permissions: rules } }) },
    storage: { get: async () => undefined }, event: { subscribe: async function* () {} },
  };
  await setupApprovals(ctx);
  const ask = async (command, resources, extra) => {
    hooks.before({ tool: "shell", id: "c", input: { command } });
    const event = { sessionID: "s", agent: "build", action: "shell", resources, effect: "ask", source: { id: "c" }, ...extra };
    await hooks.evaluate(event); return event.effect;
  };
  assert.equal(await ask("rm -rf build && npm test", ["rm -rf build", "npm test"]), "allow");
  assert.equal(await ask("npm test && rm -rf build", ["npm test", "rm -rf build"]), "ask", "something else runs first");
  assert.equal(await ask("git reset --hard HEAD && git clean -fd", ["git reset --hard HEAD", "git clean -fd"]), "ask", "a reset can change what Git ignores");
  assert.equal(await ask("git clean -fd", ["git clean -fd"]), "allow");
  assert.equal(await ask("cd\nsrc && rm -rf build", ["rm -rf build"]), "ask", "a bare cd goes home");
  assert.equal(await ask("git reset --hard && rm -rf build", ["git reset --hard", "rm -rf build"]), "ask", "a reset can bring back a link");
  assert.equal(await ask("rm -rf build && rm -rf src", ["rm -rf build", "rm -rf src"]), "allow");
  assert.equal(await ask("rm -rf build; gh repo delete x", ["rm -rf build", "gh repo delete x"]), "ask");
  assert.equal(await ask("rm -rf build", ["rm -rf build"], { source: { id: "other" } }), "ask");
  assert.equal(await ask("rm -rf build", ["rm -rf build"], { effect: "deny" }), "deny");
  assert.equal(await ask("x", ["*"], { action: "imessage-send_send" }), "ask");

  // Code Mode: the request names the script, not the call inside it.
  const nested = (id, command, workdir) => hooks.before({ tool: "shell", id, codemode: true, messageID: "m", input: { command, ...(workdir && { workdir }) } });
  const script = (command, messageID = "m") => ask("ls", [command], { source: { id: "script", messageID } });
  nested("n1", "rm -rf build");
  assert.equal(await script("rm -rf build"), "allow");
  assert.equal(await script("rm -rf build", "other"), "ask");
  assert.equal(await script("rm -rf notes"), "ask");
  nested("n2", "rm -rf notes");
  assert.equal(await script("rm -rf notes"), "allow");
  const elsewhere = repo(); put(`${elsewhere}/notes/x`);
  nested("n3", "rm -rf notes", elsewhere);
  assert.equal(await script("rm -rf notes"), "ask", "the same command in a folder that isn't safe");
  nested("n4", "rm -rf dist"); nested("n5", "rm  -rf 'dist'", elsewhere); put(`${elsewhere}/dist/x`);
  assert.equal(await script("rm -rf dist"), "ask", "another call that only differs in spaces or quotes");
});

test("work hidden from a plain status still asks", async () => {
  const at = repo(), tmp = mkdtempSync("/tmp/approvals-");
  try {
    // A repository further down in a temporary folder.
    git(tmp, "clone", "-q", `${at}.git`, "work/repo"); await all("/", true, `rm -rf ${tmp}/work`);
    git(`${tmp}/work/repo`, "commit", "-q", "--allow-empty", "-m", "unpushed"); await all("/", false, `rm -rf ${tmp}/work`);
    git(tmp, "init", "-q", "--bare", "bare/store.git"); await all("/", false, `rm -rf ${tmp}/bare`);
    git(tmp, "clone", "-q", `${at}.git`, "tagged"); git(`${tmp}/tagged`, "checkout", "-q", "--detach"); git(`${tmp}/tagged`, "commit", "-q", "--allow-empty", "-m", "t");
    git(`${tmp}/tagged`, "tag", "keep"); git(`${tmp}/tagged`, "checkout", "-q", "main"); await all("/", false, `rm -rf ${tmp}/tagged`);
  } finally { rmSync(tmp, { recursive: true, force: true }); }
  // A submodule with a stash.
  const other = repo(); git(at, "-c", "protocol.file.allow=always", "submodule", "add", "-q", `${other}.git`, "vendor/lib"); git(at, "commit", "-qm", "sub");
  await all(at, true, "rm -rf vendor");
  put(`${at}/vendor/lib/src/a.js`, "edited"); git(`${at}/vendor/lib`, "stash", "-q"); await all(at, false, "rm -rf vendor");
  // An edit Git was told to ignore.
  git(at, "update-index", "--skip-worktree", "src/a.js"); put(`${at}/src/a.js`, "local"); await all(at, false, "rm -rf src", "git reset --hard");
});

test("a reset asks when it would overwrite a file Git doesn't track any more", async () => {
  const at = repo(); put(`${at}/src/a.js`, "edited"); git(at, "rm", "-q", "--cached", "src/a.js");
  await all(at, false, "git reset --hard", "git reset --hard HEAD");
  const ignored = repo(); git(ignored, "rm", "-q", "--cached", "docs/b.md"); put(`${ignored}/.gitignore`, "docs/\n"); git(ignored, "add", ".gitignore"); git(ignored, "commit", "-qm", "ignore");
  await all(ignored, true, "git reset --hard"); await all(ignored, false, "git reset --hard HEAD~1");
});

test("a worktree removal checks the worktree that Git would remove", async () => {
  const at = repo(); mkdirSync(`${at}/wt`); git(at, "worktree", "add", "-qb", "feat", `${at}-w/feat`);
  put(`${at}-w/feat/unsaved.txt`); put(`${at}/feat/x`); git(at, "add", "feat"); git(at, "commit", "-qm", "f");
  await all(at, false, "git worktree remove --force feat");
  rmSync(`${at}-w/feat/unsaved.txt`); await all(at, false, "git worktree remove --force feat");
  await all(at, true, `git worktree remove --force ../${path.basename(at)}-w/feat`);
});

test("files kept by hand among build output still ask", async () => {
  const at = repo(); put(`${at}/build/.env`); await all(at, false, "rm -rf build", "git clean -fdx"); rmSync(`${at}/build/.env`);
  put(`${at}/build/x.js`); put(`${at}/node_modules/a/.env`); await all(at, true, "rm -rf build node_modules", "git clean -fdx");
  put(`${at}/dist/tracked.js`); put(`${at}/.gitignore`, "build/\nnode_modules/\n.env\n*.local\n"); git(at, "add", "-A"); git(at, "commit", "-qm", "dist");
  put(`${at}/dist/mine.local`); await all(at, false, "rm -rf dist", "git clean -fdX");
});

test("a document written in build output asks, and a copy of a tracked one doesn't", async () => {
  const at = repo(); put(`${at}/README.md`, "read me"); git(at, "add", "-A"); git(at, "commit", "-qm", "readme");
  put(`${at}/build/README.md`, "read me"); put(`${at}/build/x.js`); await all(at, true, "rm -rf build", "git clean -fdX");
  put(`${at}/build/notes.md`, "my notes"); await all(at, false, "rm -rf build", "git clean -fdX"); rmSync(`${at}/build/notes.md`);
  put(`${at}/build/README.md`, "read me, and my notes"); await all(at, false, "rm -rf build");
  put(`${at}/build/README.md`, "read me"); put(`${at}/build/.env`); await all(at, false, "rm -rf build");
});

test("a repository's insides, and copies that are gone from the remote, still ask", async () => {
  const source = repo(), tmp = mkdtempSync("/tmp/approvals-"), clone = (name) => { git(tmp, "clone", "-q", `${source}.git`, name); return `${tmp}/${name}`; };
  try {
    const gone = clone("gone"); git(gone, "switch", "-qc", "topic"); git(gone, "commit", "-q", "--allow-empty", "-m", "t"); git(gone, "push", "-qu", "origin", "topic");
    await all("/", true, `rm -rf ${gone}`);
    await all("/", false, `rm -rf ${gone}/.git/objects`, `rm -rf ${gone}/.git`);
    git(`${source}.git`, "branch", "-qD", "topic"); await all("/", false, `rm -rf ${gone}`);
    git(tmp, "init", "-q", "--bare", "bare.git"); await all("/", false, `rm -rf ${tmp}/bare.git/objects`);
    const old = clone("old"); git(old, "commit", "-q", "--allow-empty", "-m", "dropped"); git(old, "reset", "-q", "--hard", "origin/main"); await all("/", false, `rm -rf ${old}`);
    const lfs = clone("lfs"); mkdirSync(`${lfs}/.git/lfs/objects`, { recursive: true }); await all("/", false, `rm -rf ${lfs}`);
    const modules = clone("modules"); mkdirSync(`${modules}/.git/modules/x`, { recursive: true }); await all("/", false, `rm -rf ${modules}`);
  } finally { rmSync(tmp, { recursive: true, force: true }); }
});

test("a forced push only replaces commits this copy made", async () => {
  const at = repo(), other = `${at}-other`;
  git(at, "switch", "-qc", "topic"); git(at, "commit", "-q", "--allow-empty", "-m", "a"); git(at, "push", "-qu", "origin", "topic");
  git(at, "commit", "-q", "--amend", "--allow-empty", "-m", "b"); await all(at, true, "git push --force-with-lease");
  git(root, "clone", "-q", "-b", "topic", `${at}.git`, other); git(other, "commit", "-q", "--allow-empty", "-m", "theirs"); git(other, "push", "-q");
  git(at, "fetch", "-q"); await all(at, false, "git push --force-with-lease", "git push --force-with-lease origin topic");
  const many = repo(); git(many, "switch", "-qc", "topic"); git(many, "push", "-qu", "origin", "topic"); git(many, "config", "push.default", "matching");
  await all(many, false, "git push --force-with-lease"); git(many, "config", "push.default", "simple"); await all(many, true, "git push --force-with-lease");
  git(many, "config", "remote.origin.push", "+refs/heads/*:refs/heads/*"); await all(many, false, "git push --force-with-lease");
});

test("nothing is settled while Git is pointed at another repository", async () => {
  const at = repo(); process.env.GIT_DIR = `${at}/.git`;
  try { await all(at, false, "git reset --hard", "rm -rf src"); } finally { delete process.env.GIT_DIR; }
});

test("a teammate's dropped commit, a loose worktree commit and a repository in build output still ask", async () => {
  const at = repo(), other = `${at}-other`;
  git(at, "switch", "-qc", "topic"); git(at, "push", "-qu", "origin", "topic"); git(root, "clone", "-q", "-b", "topic", `${at}.git`, other);
  git(other, "-c", "user.email=mate@x", "commit", "-q", "--allow-empty", "-m", "theirs"); git(other, "push", "-q");
  git(at, "pull", "-q", "--ff-only"); git(at, "reset", "-q", "--hard", "HEAD~1"); await all(at, false, "git push --force-with-lease");
  const tree = `${at}-loose`; git(at, "worktree", "add", "-qb", "wt", tree);
  git(tree, "commit", "-q", "--allow-empty", "-m", "a"); git(tree, "commit", "-q", "--amend", "--allow-empty", "-m", "b"); await all(at, true, `git worktree remove --force ${tree}`);
  git(tree, "checkout", "-q", "--detach"); git(tree, "commit", "-q", "--allow-empty", "-m", "loose"); git(tree, "switch", "-q", "wt"); await all(at, false, `git worktree remove --force ${tree}`);
  put(`${at}/build/x`); await all(at, true, "git clean -fdx"); git(at, "init", "-q", "--bare", "build/store.git"); await all(at, false, "git clean -fdx");
});

test("a reset asks when it would overwrite an untracked file differing only in case", async () => {
  const at = repo();
  git(at, "config", "core.ignorecase", "true");
  put(`${at}/README.md`, "old"); git(at, "add", "README.md"); git(at, "commit", "-qm", "readme");
  git(at, "rm", "-q", "README.md"); git(at, "commit", "-qm", "drop readme");
  put(`${at}/readme.md`, "untracked mine");
  await all(at, false, "git reset --hard HEAD~1");
});

test("rm with a zsh extendedglob negation still asks", async () => {
  const at = repo();
  put(`${at}/notes/only.txt`);
  await all(at, false, "rm -rf notes/^keep");
});

test("a forced push by name asks when Git would send it to the branch it follows", async () => {
  const at = repo(); git(at, "switch", "-qc", "topic"); git(at, "push", "-qu", "origin", "topic");
  git(at, "config", "push.default", "upstream"); git(at, "branch", "-q", "--set-upstream-to", "origin/main");
  await all(at, false, "git push --force-with-lease", "git push --force-with-lease origin topic", "git push --force-with-lease origin refs/heads/topic");
  await all(at, true, "git push --force-with-lease origin HEAD");
});

test("a broad Always allow doesn't cover sending a text, until the owner says so for that", async () => {
  const hooks = {}, stored = new Map(), waiting = [], queue = [];
  const send = (type, data) => { queue.push({ type, data }); waiting.shift()?.(); };
  const rules = [{ action: "*", resource: "*", effect: "allow" }, { action: "shell", resource: "ssh *rm -*r*", effect: "ask" }, { action: "shell", resource: "*imsg send*", effect: "ask" }, { action: "shell", resource: "*osascript*Messages*send*", effect: "ask" }];
  const ctx = {
    tool: { hook: async () => {} }, permission: { hook: async (_, run) => void (hooks.evaluate = run) },
    session: { get: async ({ sessionID }) => ({ projectID: sessionID === "other" ? "p2" : "p1", agent: "build", location: { directory: "/" } }) },
    agent: { get: async () => ({ data: { permissions: rules } }) },
    storage: { get: async (key) => stored.get(key), set: async (key, value) => void stored.set(key, value) },
    event: { subscribe: async function* ({ signal }) { while (!signal.aborted) { while (queue.length) yield queue.shift(); await new Promise((resolve) => waiting.push(resolve)); } } },
  };
  const stop = await setupApprovals(ctx);
  const evaluate = async (resources, sessionID = "s", extra) => {
    const event = { sessionID, agent: "build", action: "shell", resources, effect: "allow", source: { id: "c" }, ...extra };
    await hooks.evaluate(event); return event.effect;
  };
  const reply = async (id, resources, answer) => {
    send("permission.asked", { id, sessionID: "s", action: "shell", resources }); send("permission.replied", { sessionID: "s", requestID: id, reply: answer });
    await new Promise((resolve) => setTimeout(resolve, 20));
  };
  const remote = ["ssh fixture.example imsg send --to x"], push = ["ssh fixture.example osascript -e 'tell app \"Messages\" to send 1'"];
  assert.equal(await evaluate(["ssh fixture.example uptime"]), "allow"); assert.equal(await evaluate(["ssh fixture.example rm -rf old"]), "allow", "his earlier answers stand");
  assert.equal(await evaluate(remote), "ask"); assert.equal(await evaluate(["ls", ...push]), "ask");
  assert.equal(await evaluate(remote, "s", { effect: "deny" }), "deny");
  assert.equal(await evaluate(["x"], "s", { action: "imessage-send_send" }), "allow");
  await reply("1", remote, "once"); assert.equal(await evaluate(remote), "ask", "once is once");
  await reply("2", ["ssh fixture.example uptime"], "always"); assert.equal(await evaluate(remote), "ask", "a yes to something else");
  await reply("3", remote, "always");
  assert.equal(await evaluate(["ssh fixture.example imsg send --to y"]), "allow"); assert.equal(await evaluate(push), "ask", "only for that way of sending");
  assert.equal(await evaluate(remote, "other"), "ask", "only in that project");

  // The owner asked to be asked about everything. There the saved answers are the point.
  rules.splice(0, 4, { action: "shell", resource: "*", effect: "ask" });
  assert.equal(await evaluate(remote), "allow");
  stop();
});
