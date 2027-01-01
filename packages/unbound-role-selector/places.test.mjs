import assert from "node:assert/strict";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { test } from "node:test";
import { saveNote, unsaved } from "./notes.mjs";
import { PLACES, setupPlaces } from "./places.mjs";

const NOTES = "unbound-notes", GENERAL = "unbound-notes-general", PROJECT = "unbound-notes-project";

const files = await mkdtemp(path.join(tmpdir(), "places-"));
const place = (id, title, created, sidebar = {}, more = {}) => ({ id, title, time: { created }, metadata: { "unbound.sidebar": sidebar }, ...more });

/** Two pages of conversations, like a server with more than one page of them. */
function server(sessions, filesRoot = files) {
  const entries = new Map(), hooks = {}; const puts = [];
  return {
    entries, puts, hooks, prompt: (sessionID) => hooks.prompt({ sessionID }),
    ctx: {
      reference: { list: async () => ({ data: [{ name: "files", path: filesRoot, source: { type: "local" } }] }) },
      session: {
        hook: async (event, hook) => { hooks[event] = hook; },
        get: async ({ sessionID }) => sessions.find(({ id }) => id === sessionID) ?? { id: sessionID },
        list: async ({ cursor }) => cursor ? { data: sessions.slice(2), cursor: {} } : { data: sessions.slice(0, 2), cursor: { next: "more" } },
        instructions: { entry: {
          list: async () => [...entries].map(([key, value]) => ({ key, value })),
          put: async ({ key, value }) => { puts.push(key); entries.set(key, value); },
          remove: async ({ key }) => { entries.delete(key); },
        } },
      },
    },
  };
}

test("lists the owner's other channels and projects, and nothing else", async () => {
  const { ctx, entries, prompt } = server([
    place("ses_b", "Garden", 3, { project: true }, { location: { directory: "/g" } }), { id: "ses_x", title: "A passing chat", time: { created: 1 } },
    place("ses_a", "Everything", 2, { primary: true }), place("ses_c", "news", 4, {}), place("ses_d", "Old", 1, {}, { time: { created: 1, archived: 9 } }),
    place("ses_w", "A worker of Garden", 5, { project: true }, { parentID: "ses_b" }),
    place("ses_f", "Garden (fork)", 6, { project: true }, { fork: { sessionID: "ses_b" } }),
  ]);
  await setupPlaces(ctx); await prompt("ses_a");
  assert.equal(entries.get(PLACES), `This conversation is "Everything" (the owner's general channel). The owner's other channels and projects. Each has its own coordinator, files, notes and history:\n- Garden (project): ses_b, folder /g\n- news (channel): ses_c`);
});

test("writes only what changed, and leaves workers alone", async () => {
  const sessions = [place("ses_a", "Everything", 1), place("ses_b", "Garden", 2)];
  const { ctx, entries, puts, prompt } = server(sessions);
  await setupPlaces(ctx); await prompt("ses_a"); await prompt("ses_a");
  assert.deepEqual(puts, [PLACES]);
  await mkdir(path.join(files, "memory/projects/garden"), { recursive: true });
  await writeFile(path.join(files, "memory/projects/garden/soil.md"), "clay"); await writeFile(path.join(files, "memory/people.md"), "x");
  await prompt("ses_a");
  assert.deepEqual(puts, [PLACES, NOTES, GENERAL]);
  assert.match(entries.get(GENERAL), /## people\.md\nx$/);
  await prompt("ses_b");
  assert.match(entries.get(PROJECT), /notes on Garden[^]*soil\.md\nclay$/);
  await prompt("ses_a");
  assert.equal(entries.has(PROJECT), false);
  assert.match(entries.get(NOTES), /\n- people\.md\n- projects\/garden\/soil\.md$/);
  sessions.pop(); await prompt("ses_a");
  assert.equal(entries.has(PLACES), false);
  sessions.push(place("ses_w", "Worker", 3, {}, { parentID: "ses_a" })); entries.clear(); await prompt("ses_w");
  assert.equal(entries.size, 0);
});

test("a conversation that a worker wakes has its places too", async () => {
  const { ctx, entries, puts, hooks } = server([place("ses_a", "Everything", 1), place("ses_b", "Garden", 2), { id: "ses_w", parentID: "ses_a" }]);
  await setupPlaces(ctx); entries.set("unbound-memory", "from an earlier version");
  const first = { sessionID: "ses_a", system: [] }; await hooks.context(first);
  assert.ok(first.system.some(({ text }) => text.includes("- Garden (channel): ses_b")));
  assert.ok(entries.has(PLACES));
  const next = { sessionID: "ses_a", system: [] }; await hooks.context(next);
  assert.deepEqual(next.system, []);
  entries.clear(); puts.length = 0; await hooks["experimental.idle"]({ sessionID: "ses_a" });
  assert.ok(puts.includes(PLACES));
  const again = { sessionID: "ses_b", system: [] }; await hooks.context(again);
  assert.deepEqual(again.system, []);
  entries.clear(); const worker = { sessionID: "ses_w", system: [] }; await hooks.context(worker);
  assert.deepEqual(worker.system, []); assert.equal(entries.size, 0);
});

test("a failing list doesn't cost the notes", async () => {
  const { ctx, entries, prompt } = server([]);
  ctx.session.list = async () => { throw new Error("busy"); };
  await setupPlaces(ctx); await prompt("ses_a");
  assert.deepEqual([...entries.keys()], [NOTES, GENERAL]);
});

test("a failing list leaves existing project notes alone, and removing them still clears the entry", async () => {
  const orchard = path.join(files, "memory/projects/orchard");
  await mkdir(orchard, { recursive: true });
  try {
    await writeFile(path.join(orchard, "trees.md"), "apple");
    const { ctx, entries, prompt } = server([place("ses_o", "Orchard", 1, { project: true })]);
    const list = ctx.session.list;
    await setupPlaces(ctx);
    await prompt("ses_o");
    assert.match(entries.get(PROJECT), /notes on Orchard[^]*trees\.md\napple$/);
    ctx.session.list = async () => { throw new Error("busy"); };
    await prompt("ses_o");
    assert.match(entries.get(PROJECT), /notes on Orchard[^]*trees\.md\napple$/);
    await rm(orchard, { recursive: true, force: true });
    ctx.session.list = list;
    await prompt("ses_o");
    assert.equal(entries.has(PROJECT), false);
  } finally {
    await rm(orchard, { recursive: true, force: true });
  }
});

test("session-scoped notes isolate same-name projects without changing Role's name-based notes", async (t) => {
  const root = await mkdtemp(path.join(tmpdir(), "scoped-places-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  for (const [folder, name, text] of [
    ["projects/ses_first", "first.md", "first project note"],
    ["projects/ses_second", "second.md", "second project note"],
    ["projects/garden", "legacy.md", "old name-based note"],
    ["", "general.md", "all projects note"],
  ]) {
    const directory = path.join(root, "memory", folder);
    await mkdir(directory, { recursive: true });
    await writeFile(path.join(directory, name), text);
  }
  const first = place("ses_first", "Garden", 1, { project: true }, { location: { directory: "/first" } });
  const second = place("ses_second", "Garden", 2, { project: true }, { location: { directory: "/second" } });
  const third = place("ses_third", "Garden", 3, { project: true }, { location: { directory: "/third" } });
  const chat = { id: "ses_chat", location: { directory: "/first" } };
  const sessions = [first, second, third, chat];
  const scoped = server(sessions, root);
  const fixtureOptions = {
    ledger: false, dialogue: false, approvals: false, memory: false, senders: false,
    projects: false, repositories: false, pictures: false, overview: false,
    finish: false, alerts: false, updates: { enabled: false },
  };
  const portable = await import("./portable.mjs");
  await portable.default.setup({ ...scoped.ctx, options: fixtureOptions });
  await scoped.prompt(first.id);
  assert.match(scoped.entries.get(PROJECT), /projects\/ses_first\/\.\n\n[^]*first project note/);
  assert.doesNotMatch(scoped.entries.get(NOTES), /second\.md|legacy\.md/);
  assert.match(scoped.entries.get(GENERAL), /all projects note/);
  await scoped.prompt(second.id);
  assert.match(scoped.entries.get(PROJECT), /second project note/);
  assert.doesNotMatch(scoped.entries.get(NOTES), /first\.md|legacy\.md/);
  await scoped.prompt(third.id);
  assert.match(scoped.entries.get(PROJECT), /projects\/ses_third\/\.$/);
  assert.doesNotMatch(scoped.entries.get(NOTES), /first\.md|second\.md|legacy\.md/);
  await scoped.prompt(chat.id);
  assert.match(scoped.entries.get(PROJECT), /first project note/);
  third.location.directory = first.location.directory;
  await scoped.prompt(chat.id);
  assert.equal(scoped.entries.has(PROJECT), false);
  assert.doesNotMatch(scoped.entries.get(NOTES), /first\.md|second\.md|legacy\.md/);
  await scoped.prompt(first.id);
  assert.match(scoped.entries.get(PROJECT), /first project note/);
  scoped.ctx.session.list = async () => { throw new Error("busy"); };
  await scoped.prompt(first.id);
  assert.equal(scoped.entries.has(PROJECT), false);
  assert.doesNotMatch(scoped.entries.get(NOTES), /first\.md|second\.md|legacy\.md/);

  const role = server(sessions, root);
  const installed = await import("./index.mjs");
  await installed.default.setup({ ...role.ctx, options: fixtureOptions });
  await role.prompt(first.id);
  assert.match(role.entries.get(PROJECT), /old name-based note/);
  assert.match(role.entries.get(NOTES), /first\.md/);
});

test("one long note doesn't push out the others", async () => {
  await writeFile(path.join(files, "memory/history.md"), "y".repeat(9000));
  const { ctx, entries, prompt } = server([]);
  await setupPlaces(ctx); await prompt("ses_a");
  assert.match(entries.get(GENERAL), /people\.md/); assert.doesNotMatch(entries.get(GENERAL), /history\.md/); assert.match(entries.get(NOTES), /history\.md/);
});

test("notices something lasting that nobody saved", () => {
  const now = 1e12, say = (text, more = {}) => ({ type: "user", text, time: { created: now - 1000 }, ...more });
  const call = (name, input, status = "completed") => ({ type: "assistant", content: [{ type: "tool", name, state: { status, input } }] });
  const left = (...messages) => unsaved(messages, "/f/memory", now).length;
  for (const text of ["I want euros, always.", "No, everything should have gone to the project.", "I don't want warnings about that anymore.", "And keep in mind, next time ask first."]) assert.equal(left(say(text)), 1, text);
  for (const text of ["Yes", "Fix the crash in the note app", "How many plants are on my list?", "Install it"]) assert.equal(left(say(text)), 0, text);
  const rule = say("Always use euros.");
  assert.equal(left(rule, call("write", { path: "/f/memory/owner.md" })), 0);
  assert.equal(left(rule, call("shell", { command: "echo '- euros' >> /f/memory/owner.md" })), 0);
  assert.equal(left(rule, call("shell", { command: "grep -r euro /f/memory" })), 1);
  assert.equal(left(rule, call("write", { path: "/f/memory/owner.md" }, "error")), 1);
  assert.equal(left(rule, { type: "synthetic", metadata: { source: "unbound-notes" } }), 0);
  assert.equal(left(call("write", { path: "/f/memory/owner.md" }), rule), 1);
  assert.equal(left(say("Always do it.", { metadata: { "unbound.from": { kind: "agent" } } })), 0);
  assert.equal(left({ ...rule, time: { created: now - 2 * 86_400_000 } }), 0);
  assert.match(saveNote(["a".repeat(900)], "/f"), /"a{400}…"/);
  assert.match(saveNote(["Always use euros."], "/f"), /in projects\/<name>\//);
  assert.match(saveNote(["Always use euros."], "/f", true), /If none is shown, do not save it as a general note/);
});
