import assert from "node:assert/strict";
import { access, chmod, mkdir, mkdtemp, readFile, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { test } from "node:test";

// The module reads the environment once, so the stand-ins for gh and git go first.
const root = await mkdtemp(path.join(tmpdir(), "repositories-"));
const bin = path.join(root, "bin");
await mkdir(bin);
const lookupStarted = path.join(root, "lookup-started"), lookupDone = path.join(root, "lookup-done");
const mine = ["me/painted-garden-design", "me/PaintedGardenSite", "me/Unbound", "me/workbench-calculator-lab", "me/orchard", "work/bookkeeping", "me/Broken", "me/blocked"];
await writeFile(path.join(bin, "gh"), `#!/bin/sh
if [ "$2" = repos/me/slow ]; then
  touch '${lookupStarted}'
  for i in $(seq 1 150); do [ -f '${lookupDone}' ] && break; sleep 0.02; done
  echo '{"full_name":"me/slow","default_branch":"main"}'
  exit 0
fi
case "$2" in
  --paginate) printf '%s\\n' ${mine.join(" ")};;
  ${mine.map((slug) => `repos/${slug}) echo '{"full_name":"${slug}","default_branch":"main"}';;`).join("\n  ")}
  *) echo "Not Found" >&2; exit 1;;
esac
`);
const clones = path.join(root, "clones");
await writeFile(path.join(bin, "git"), `#!/bin/sh\nprintf '%s\\n' "$3" >> '${clones}'\ncase "$3" in *Broken*) exit 1;; esac\nmkdir -p "$4/.git"\n`);
for (const name of ["gh", "git"]) await chmod(path.join(bin, name), 0o755);
process.env.PATH = `${bin}:${process.env.PATH}`;
process.env.HOME = path.join(root, "user");
const { addRepository, match, question, setupRepositories, slugIn, withReference } = await import("./repositories.mjs");

const reference = { path: "/copies/a", description: "A" };
let folders = 0;
/** One conversation, and an owner who answers its cards with `reply`. */
async function chat({ reply, parentID, project = true, file, name = "opencode.jsonc" } = {}) {
  const directory = path.join(root, `chat-${folders++}`), asked = [], cancelled = [];
  await mkdir(directory);
  if (file !== undefined) await writeFile(path.join(directory, name), file);
  const main = { id: "ses_main", title: "Everything", time: { created: 1 }, location: { directory: path.join(root, "files") }, metadata: { "unbound.sidebar": { primary: true } } };
  const ctx = { session: {
    list: async () => ({ data: [main] }),
    get: async () => ({ id: "ses_1", parentID, location: { directory }, metadata: { "unbound.sidebar": { project } } }),
    form: {
      create: async (form) => ({ id: `frm_${asked.push(form)}` }),
      get: async ({ formID }) => ({ state: (typeof reply === "function" ? reply(asked[formID.slice(4) - 1]) : reply) ?? { status: "pending" } }),
      cancel: async (which) => void cancelled.push(which),
    },
  } };
  const add = (repository, signal = new AbortController().signal) => addRepository(ctx, { repository }, { sessionID: "ses_1", signal });
  return { ctx, add, asked, cancelled, directory, read: () => readFile(path.join(directory, name), "utf8").catch(() => undefined) };
}
const picks = (q0) => ({ status: "answered", answer: { q0 } });

test("a rough name finds the repository", () => {
  const first = (text) => match(text, mine).found;
  assert.deepEqual(first("Painted Garden Design, something like that")[0], "me/painted-garden-design");
  assert.deepEqual(first("the painted gardn design repo"), ["me/painted-garden-design"]);
  assert.deepEqual(first("unbound"), ["me/Unbound"]);
  assert.deepEqual(first("the calculator lab"), ["me/workbench-calculator-lab"]);
  assert.deepEqual(first("Bookkeepings"), ["work/bookkeeping"]);
  assert.equal(first("Painted Garden").length, 2);
  assert.deepEqual(first("weather station"), []);
  assert.equal(match("weather station", mine).closest.length, 5);
  assert.deepEqual(match("...", mine), { found: [], closest: [] });
});

test("reads GitHub addresses", () => {
  for (const text of ["https://github.com/me/orchard", "see github.com/me/orchard/pull/3.", "git@github.com:me/orchard.git", " me/orchard "]) assert.equal(slugIn(text), "me/orchard");
  assert.ok(!slugIn("the orchard repo"));
});

test("asks, then attaches and copies", async () => {
  const one = await chat({ reply: picks("me/painted-garden-design") });
  const said = await one.add("Painted Garden Design");
  assert.equal(one.asked[0].title, "Add me/painted-garden-design to this project?");
  assert.deepEqual(one.asked[0].fields[0].options.map(({ label }) => label), ["Add", "Don't add"]);
  // Beside the main conversation, like the app, and not in the login's own folder.
  const folder = path.join(root, "files/Repositories/github.com/me/painted-garden-design");
  const { references } = JSON.parse(await one.read());
  assert.equal(references["painted-garden-design"].path, folder);
  assert.match(references["painted-garden-design"].description, /^GitHub repository me\/painted-garden-design\. New work starts from origin\/main\. /);
  await access(path.join(folder, ".git"));
  assert.match(said, /^Attached me\/painted-garden-design to this project, .*This doesn't approve new work/);
  assert.match(await one.add("painted-garden-design"), /already attached/);
  assert.equal(one.asked.length, 1);
});

test("nothing changes without a yes", async () => {
  const no = await chat({ reply: picks("none"), project: false });
  assert.match(await no.add("orchard"), /Nothing was added.*don't ask again/);
  assert.equal(no.asked[0].title, "Add me/orchard to this channel?");
  assert.equal(await no.read(), undefined);
  const wrote = await chat({ reply: { status: "cancelled", message: "I meant the other one" } });
  assert.match(await wrote.add("orchard"), /I meant the other one/);
  assert.equal(await wrote.read(), undefined);
  const stopped = await chat(), stop = new AbortController();
  setTimeout(() => stop.abort(), 50);
  await assert.rejects(stopped.add("orchard", stop.signal), /stopped/);
  assert.equal(stopped.cancelled.length, 1);
  const worker = await chat({ parentID: "ses_0" });
  await assert.rejects(worker.add("orchard"), /Only the coordinator/);
  assert.equal(worker.asked.length, 0);
});

test("several matches are choices, and no match asks nothing", async () => {
  const several = await chat({ reply: picks("me/PaintedGardenSite") });
  assert.match(await several.add("Painted Garden"), /^Attached me\/PaintedGardenSite/);
  assert.equal(several.asked[0].fields[0].options.length, 3);
  const none = await chat();
  assert.match(await none.add("weather station"), /closest names/);
  // A guessed owner still finds the owner's own repository.
  const guessed = await chat({ reply: picks("me/orchard") });
  assert.match(await guessed.add("someone/orchard"), /^Attached me\/orchard/);
  assert.equal(none.asked.length, 0);
});

test("a failed copy is said", async () => {
  assert.match(await (await chat({ reply: picks("me/Broken") })).add("broken"), /failed/);
});

test("the rest of the file stays as it was", async () => {
  const file = `{
  // The owner's note: { "references": {} }
  "model": "a/b", /* keep */
  "agents": { "references": { "x": 1 } },
  "references": {
    "orchard": { "path": "/elsewhere", "description": "GitHub repository Me/Other. New" }, // mine
  },
}
`;
  const one = await chat({ reply: picks("me/orchard"), file, name: "opencode.json" });
  await one.add("orchard");
  const after = await one.read();
  assert.ok(after.includes(`"me-orchard": {`) && after.includes("// The owner's note") && after.includes("/* keep */") && after.includes(`"orchard": { "path": "/elsewhere"`));
  assert.equal(after.replace(/\n    "me-orchard": \{[\s\S]*?\n    \},/, ""), file);

  const value = (source) => JSON.parse(withReference(source, "a", reference).replace("// empty", ""));
  for (const source of ["", "{}", "{ // empty\n}", '{"references":{}}', '{"references" : { }, "model": "x"}', '{"model":"references"}']) assert.deepEqual(value(source).references, { a: reference }, source);
  assert.equal(value('{"model":"x"}').model, "x");
  for (const source of ["[]", "{", '{"references":[]}']) assert.throws(() => withReference(source, "a", reference));
});

test("the tool stands on its own", async () => {
  let tool;
  await setupRepositories({ tool: { transform: async (edit) => edit({ add: (added) => (tool = added) }) }, rpc: { register: async () => {} } });
  assert.equal(tool.name, "repository_add");
  assert.equal(question(["me/a"], "project").metadata.kind, "question");
});

test("repositories added at once are all kept", async () => {
  const slugs = ["me/orchard", "work/bookkeeping", "me/Unbound", "me/PaintedGardenSite"];
  const one = await chat({ reply: ({ title }) => picks(slugs.find((slug) => title.includes(slug))) });
  await Promise.all(slugs.map((slug) => one.add(slug)));
  assert.deepEqual(Object.keys(JSON.parse(await one.read()).references).length, slugs.length);
});

test("repositories added at once through different spellings of the same folder are all kept", async () => {
  const { symlink } = await import("node:fs/promises");
  const other = await import("./repositories.mjs?copy=2");
  const slugs = ["me/orchard", "work/bookkeeping", "me/Unbound", "me/PaintedGardenSite"];
  const one = await chat({ reply: ({ title }) => picks(slugs.find((slug) => title.includes(slug))) });
  const link = path.join(root, `link-${folders}`);
  await symlink(one.directory, link);
  const dirs = [one.directory, `${one.directory}/`, path.join(one.directory, "."), link];
  const main = { id: "ses_main", title: "Everything", time: { created: 1 }, location: { directory: path.join(root, "files") }, metadata: { "unbound.sidebar": { primary: true } } };
  const addVia = (fn, directory, slug) => fn({ session: {
    list: async () => ({ data: [main] }),
    get: async () => ({ id: "ses_1", location: { directory }, metadata: { "unbound.sidebar": { project: true } } }),
    form: {
      create: async () => ({ id: "frm_1" }),
      get: async () => ({ state: picks(slug) }),
      cancel: async () => {},
    },
  } }, { repository: slug }, { sessionID: "ses_1", signal: new AbortController().signal });
  await Promise.all(slugs.map((slug, index) => addVia(index % 2 ? other.addRepository : addRepository, dirs[index], slug)));
  assert.equal(Object.keys(JSON.parse(await one.read()).references).length, slugs.length);
});

async function register({ ctx }) {
  let handlers;
  await setupRepositories({
    ...ctx,
    tool: { transform: async () => {} },
    rpc: { register: async (contract, methods) => {
      assert.equal(contract.id, "unbound.repositories");
      assert.deepEqual(Object.keys(contract.methods).sort(), ["attach", "detach", "listAttached"]);
      handlers = methods;
    } },
  });
  assert.ok(handlers, "registers repository RPCs");
  return Object.fromEntries(Object.entries(handlers).map(([method, run]) => [method, (input = {}) =>
    run({ sessionID: "ses_1", ...input }, { signal: new AbortController().signal, error: (type, message, data) => ({ type, message, data }) })]));
}

test("direct attach repeats without another reference, clone or question", async () => {
  const one = await chat();
  const rpc = await register(one);
  const { attach, listAttached } = rpc;
  const repository = "me/workbench-calculator-lab";
  const paths = await Promise.all(Array.from({ length: 3 }, () => attach({ repository })));

  assert.equal(paths.filter(({ alreadyAttached }) => !alreadyAttached).length, 1);
  const expected = { alias: "workbench-calculator-lab", repository, path: path.join(root, "files/Repositories/github.com", repository) };
  for (const { alreadyAttached, copyStatus, ...row } of paths) {
    assert.deepEqual(row, expected);
    assert.ok(["ready", "copying"].includes(copyStatus));
  }
  await access(path.join(expected.path, ".git")).catch(async (error) => {
    for (let tries = 0; tries < 20; tries++) {
      await new Promise((resolve) => setTimeout(resolve, 20));
      if ((await listAttached()).repositories[0].copyStatus === "ready") return;
    }
    throw error;
  });
  assert.deepEqual(await listAttached(), { repositories: [{ ...expected, copyStatus: "ready" }] });
  const { references } = JSON.parse(await one.read());
  assert.deepEqual(Object.keys(references), [expected.alias]);
  const log = await readFile(clones, "utf8");
  assert.equal(log.split("\n").filter((url) => url === "https://github.com/me/workbench-calculator-lab.git").length, 1);
  assert.deepEqual(one.asked, []);
});

test("direct attaches and detach share the project write queue", async () => {
  const one = await chat();
  const { attach, detach, listAttached } = await register(one);
  await attach({ repository: "me/orchard" });
  await Promise.all([attach({ repository: "work/bookkeeping" }), detach({ alias: "orchard" }), attach({ repository: "me/Unbound" })]);

  const { repositories } = await listAttached();
  assert.deepEqual(repositories.map(({ alias }) => alias).sort(), ["Unbound", "bookkeeping"]);
});

test("detach only removes the selected repository reference", async () => {
  const existing = path.join(root, "files/Repositories/github.com/me/orchard");
  await mkdir(path.join(existing, ".git"), { recursive: true });
  const plainRef = `"notes": {"path": "${path.join(root, "files/Repositories/github.com/me/notes")}", "description": "Unrelated notes"}`;
  const githubRef = `"shared": {"path": "${existing}", "description": "GitHub repository Me/orchard. New work starts from origin/main. "} `;
  const otherRef = '"old": {"path": "/not-in-the-copy-root", "description": "GitHub repository team/old.name. New work starts from origin/main. "}';
  const file = `{
  // Keep this
  "agents": {"references": {"shared": {"path": "/not-this-one"}}},
  "references": {
    ${plainRef}, // Keep notes too
    ${githubRef}, /* Keep this comment */
    ${otherRef},
  },
}
`;
  const one = await chat({ file });
  const two = await chat({ file });
  const { listAttached, detach } = await register(one);
  const before = await listAttached();
  assert.deepEqual(before.repositories.map(({ alias, repository, copyStatus }) => ({ alias, repository, copyStatus })), [
    { alias: "shared", repository: "Me/orchard", copyStatus: "ready" },
    { alias: "old", repository: "team/old.name", copyStatus: "failed" },
  ]);

  assert.deepEqual(await detach({ alias: "notes" }), { alias: "notes", removed: false });
  assert.deepEqual(await detach({ alias: "shared" }), { alias: "shared", removed: true });
  assert.deepEqual(await detach({ alias: "shared" }), { alias: "shared", removed: false });
  assert.equal(await one.read(), file.replace(githubRef.trimEnd(), "").replace(", /* Keep this comment */", " /* Keep this comment */"));
  assert.equal(await two.read(), file);
  assert.equal((await (await register(two)).listAttached()).repositories[0].copyStatus, "ready");
  await access(path.join(existing, ".git"));
});

test("detach handles single, first and final properties without changing other settings", async () => {
  const repo = '"fixture": {"description":"GitHub repository me/fixture. New work starts from origin/main. ","path":"/copies/fixture"}';
  const other = '"misc": {"path":"/misc"}';
  for (const [entries, expected] of [[repo, {}], [`${repo},${other}`, { misc: { path: "/misc" } }], [`${other},${repo}`, { misc: { path: "/misc" } }]]) {
    const one = await chat({ file: `{"references":{${entries}},"model":"m"}`, name: "opencode.json" });
    assert.deepEqual(await (await register(one)).detach({ alias: "fixture" }), { alias: "fixture", removed: true });
    assert.deepEqual(JSON.parse(await one.read()), { references: expected, model: "m" });
  }
});

test("direct mutation still requires a coordinator and exact repository identity", async () => {
  const worker = await chat({ parentID: "ses_0" });
  const child = await register(worker);
  await assert.rejects(child.attach({ repository: "me/orchard" }), /Only the coordinator/);
  await assert.rejects(child.detach({ alias: "orchard" }), /Only the coordinator/);
  assert.equal(await worker.read(), undefined);
  const one = await chat();
  await assert.rejects((await register(one)).attach({ repository: "someone/orchard" }), /Couldn't open/);
  assert.equal(await one.read(), undefined);
});

test("attach preserves configuration saved independently during GitHub lookup", async () => {
  const one = await chat({ file: '{"model":"initial"}' });
  const attaching = (await register(one)).attach({ repository: "me/slow" });
  try {
    for (let tries = 0; tries < 100; tries++) {
      if (await access(lookupStarted).then(() => true, () => false)) break;
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
    await access(lookupStarted);
    await writeFile(path.join(one.directory, "opencode.jsonc"), '{"model":"changed"}');
  } finally {
    await writeFile(lookupDone, "");
    await attaching;
  }
  assert.equal(JSON.parse(await one.read()).model, "changed");
});

test("an existing empty destination is not replaced by a clone", async () => {
  const one = await chat();
  const repository = "me/blocked";
  const folder = path.join(root, "files/Repositories/github.com", repository);
  await mkdir(folder, { recursive: true });
  const rpc = await register(one);
  const before = await access(path.join(folder, ".git")).then(() => true, () => false);

  await rpc.attach({ repository });
  let row;
  for (let tries = 0; tries < 50; tries++) {
    row = (await rpc.listAttached()).repositories[0];
    if (row.copyStatus !== "copying") break;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  assert.equal(before, false);
  assert.equal(row.copyStatus, "failed");
  await access(folder);
  const log = await readFile(clones, "utf8").catch(() => "");
  assert.ok(!log.includes("https://github.com/me/blocked.git"));
});

test("list and detach find GitHub references in opencode.json alongside an unrelated JSONC file", async () => {
  const file = '{"model":"x"}';
  const one = await chat({ file });
  const json = path.join(one.directory, "opencode.json");
  await writeFile(json, '{"references":{"older":{"path":"/copies/older","description":"GitHub repository me/older. New work starts from origin/main. "}},"model":"y"}');
  const rpc = await register(one);

  assert.deepEqual((await rpc.listAttached()).repositories.map(({ alias }) => alias), ["older"]);
  assert.deepEqual(await rpc.detach({ alias: "older" }), { alias: "older", removed: true });
  assert.equal(await one.read(), file);
  assert.deepEqual(JSON.parse(await readFile(json, "utf8")), { references: {}, model: "y" });
});

test("list and detach preserve comments in a CR-only JSONC document", async () => {
  const file = '{\r// keep\r"references": {"older":{"path":"/copies/older","description":"GitHub repository me/older. New work starts from origin/main. "}},\r}';
  const one = await chat({ file });
  const rpc = await register(one);

  assert.equal((await rpc.listAttached()).repositories[0].alias, "older");
  assert.deepEqual(await rpc.detach({ alias: "older" }), { alias: "older", removed: true });
  assert.equal(await one.read(), '{\r// keep\r"references": {},\r}');
});

test("retrying detach cannot remove a second repository hidden under the same alias", async () => {
  const file = '{"references":{"widget":{"path":"/copies/new","description":"GitHub repository me/new. New work starts from origin/main. "}}}';
  const one = await chat({ file });
  const json = path.join(one.directory, "opencode.json");
  const older = '{"references":{"widget":{"path":"/copies/old","description":"GitHub repository me/old. New work starts from origin/main. "}}}';
  await writeFile(json, older);
  const rpc = await register(one);

  for (let n = 0; n < 2; n++) {
    const result = await rpc.detach({ alias: "widget" });
    assert.equal(result.type, "ambiguous_alias");
    assert.deepEqual(result.data, { alias: "widget" });
  }
  assert.equal(await one.read(), file);
  assert.equal(await readFile(json, "utf8"), older);
});

test("a malformed sibling does not hide attachments in the valid project file", async () => {
  const one = await chat({ file: '{"references":{"widget":{"path":"/copies/widget","description":"GitHub repository me/widget. New work starts from origin/main. "}}}' });
  const json = path.join(one.directory, "opencode.json");
  const malformed = '{"model":';
  await writeFile(json, malformed);
  const rpc = await register(one);

  assert.equal((await rpc.listAttached()).repositories[0].alias, "widget");
  assert.deepEqual(await rpc.detach({ alias: "widget" }), { alias: "widget", removed: true });
  assert.equal(await readFile(json, "utf8"), malformed);
});
