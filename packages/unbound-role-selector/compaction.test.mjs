import assert from "node:assert/strict";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

import { insert, missed, noteList, older, render, setupDialogue, taskList } from "./compaction.mjs";

let ids = 0;
const times = (text, part) => text.split(part).length - 1;
const clone = (value) => (value === undefined ? undefined : JSON.parse(JSON.stringify(value)));
const checkpointText = (kept) => `<conversation-checkpoint>\nIntro\n\n<summary>\nS\n</summary>${kept ? `\n\n<recent-context>\n${kept}\n</recent-context>` : ""}\n</conversation-checkpoint>`;

/** One conversation, compacted the way OpenCode does it: a summary, then the latest messages as text. */
async function world({ store = new Map(), context = 1_000_000, session = {}, tasks = [], notes = "/nowhere", title = "Garden", rootID = "main", notesBySession = false, reference, canRead = true, rules = [], sessionRules = [], listTools, listModels, getAgent, rpc } = {}) {
  const hooks = {};
  let messages = [], clock = Date.now(), deleted;
  const dialogue = await setupDialogue({
    rpc,
    options: notes ? { notes } : {},
    ...(reference ? { reference } : {}),
    storage: { get: async (key) => clone(store.get(key)), set: async (key, value) => void store.set(key, clone(value)), remove: async (key) => void store.delete(key) },
    session: { get: async ({ sessionID }) => (sessionID === rootID ? { id: rootID, title, metadata: { "unbound.sidebar": { project: true } } } : { id: sessionID, parentID: rootID }), list: async () => ({ data: clone(tasks) }), context: async () => clone(messages), hook: async (name, run) => void (hooks[name] = run) },
    agent: { get: getAgent ?? (async () => ({ permissions: rules })) },
    tool: { list: listTools ?? (async () => (canRead ? [{ id: "opencode_session_read" }] : [])) },
    model: { list: listModels ?? (async () => ({ data: [{ providerID: "p", id: "m", limit: { context } }, { providerID: "p", id: "small", limit: { context: 8_000 } }] })) },
    event: { async *subscribe() { yield await new Promise((resolve) => (deleted = resolve)); } },
  }, { notesBySession });
  const kept = (list) => list.map((m) => (m.type === "user" ? `[User]: ${m.text}` : m.type === "synthetic" ? `[Synthetic context]: ${m.text}` : m.content.map((part) => `[Assistant]: ${part.text}`).join("\n"))).join("\n\n");
  const request = async (summarizing = false, { model = { providerID: "p", id: "m" }, tools = { execute: {} }, agent = "build", permissions = sessionRules } = {}) => {
    const event = {
      sessionID: "s", model, tools,
      messages: messages.map((m) => ({ id: m.id, role: m.type === "assistant" ? "assistant" : "user", content: [{ type: "text", text: m.type === "compaction" ? checkpointText(m.metadata.recent) : m.text ?? "reply" }] })),
    };
    await dialogue.add({ ...event, agent }, { id: "s", permissions, ...session }, summarizing);
    return event.messages[0]?.content[0].text ?? "";
  };
  const w = {
    store, request, dialogue,
    prompt: (text, metadata, messageID) => hooks.prompt({ sessionID: "s", messageID, prompt: { text }, metadata }),
    deliver: (text, metadata) => messages.push({ id: `msg_fixture${++ids}`, type: "user", text, metadata, time: { created: ++clock } }),
    react: (text) => messages.push({ id: `m${++ids}`, type: "synthetic", text, metadata: { source: "unbound-reaction" }, time: { created: ++clock } }),
    say: (text) => messages.push({ id: `m${++ids}`, type: "assistant", content: [{ type: "text", text }], time: { created: ++clock } }),
    step: () => hooks["experimental.step"]({ sessionID: "s", first: true, messages: [] }),
    async turn(text, reply) { w.prompt(text); await w.step(); w.deliver(text); await request(); w.say(reply); },
    /** Everything from the message at `from` stays as text beside the summary. */
    swap(from) { messages = [{ id: `c${++ids}`, type: "compaction", status: "completed", metadata: { recent: kept(messages.slice(from).filter((m) => m.type !== "compaction")) }, time: { created: ++clock } }]; },
    get messages() { return messages; },
    set messages(value) { messages = value; },
    remove: async () => { deleted({ data: { sessionID: "s" } }); await new Promise((resolve) => setTimeout(resolve, 5)); },
  };
  return w;
}


test("keeps every message once through repeated compactions and a restart", async () => {
  let w = await world();
  for (let round = 0; round < 3; round++) {
    await w.turn(`ask ${round}a`, `answer ${round}a`);
    await w.request(true);
    await w.turn(`ask ${round}b`, `answer ${round}b`);
    // Delivered in the same step that compacts, so no request showed it as a message.
    w.prompt(`ask ${round}c`);
    await w.step();
    w.deliver(`ask ${round}c`);
    w.swap(w.messages.findIndex((m) => m.text === `ask ${round}b`));
    const text = await w.request();
    for (let n = 0; n <= round; n++)
      for (const part of [`ask ${n}a`, `ask ${n}b`, `ask ${n}c`, `answer ${n}a`, `answer ${n}b`]) assert.equal(times(text, part), 1, `${part} in round ${round}`);
    const messages = w.messages;
    w = await world({ store: w.store });
    w.messages = messages;
  }
});

test("sends the same text until the next compaction, to summaries too", async () => {
  const w = await world();
  await w.turn("one", "first");
  await w.request(true);
  w.swap(9);
  const before = await w.request();
  assert.match(before, /Owner: one[\s\S]*You: first/);
  await w.turn("two", "second");
  assert.equal(await w.request(), before);
  assert.equal(await w.request(true), before);
  await w.turn("three", "third");
  assert.equal(await w.request(), before);
});

function deletionRPC(read) {
  return ({ id }) => id === "unbound.message-delete" ? { list: ({ sessionID }) => sessionID === "s" ? read() : undefined } : undefined;
}

test("frozen rows keep message IDs without including them in the prompt", async () => {
  const w = await world();
  await w.turn("Owner request", "Assistant answer");
  const [user, assistant] = w.messages;
  assistant.content.push({ type: "text", text: "One more part" });
  w.react("A reaction without a removable message ID");
  await w.request(true);
  w.swap(9);
  const first = await w.request();
  const { rows } = w.store.get("dialogue:s").checkpoints[0].dialogue;
  assert.deepEqual(rows.map(({ messageID }) => messageID), [user.id, assistant.id, assistant.id, null]);
  assert.ok(!first.includes(user.id) && !first.includes(assistant.id));
});

test("deleted earlier dialogue stays hidden across requests, restart and recompaction until Undo", async () => {
  let removedIDs = [];
  const rpc = deletionRPC(() => ({ available: true, removedIDs }));
  let w = await world({ rpc });
  await w.turn("Owner's removed words", "Assistant's removed words");
  const [user, assistant] = w.messages;
  assistant.content.push({ type: "text", text: "Second removed part" });
  await w.turn("Nearby surviving request", "Nearby surviving reply");
  await w.request(true);
  w.swap(9);
  const before = await w.request();
  const { rows } = w.store.get("dialogue:s").checkpoints[0].dialogue;

  removedIDs = [user.id, assistant.id];
  const hidden = await w.request();
  assert.doesNotMatch(hidden, /removed words|Second removed part/);
  assert.match(hidden, /Nearby surviving request[\s\S]*Nearby surviving reply/);
  assert.equal(await w.request(true), hidden);
  assert.deepEqual(w.store.get("dialogue:s").checkpoints[0].dialogue.rows, rows);
  assert.ok(!(await w.dialogue.earlier("s")).some(({ messageID, id }) => removedIDs.includes(messageID ?? id)));

  const messages = w.messages;
  w = await world({ rpc, store: w.store });
  w.messages = messages;
  assert.equal(await w.request(), hidden);
  removedIDs = [];
  assert.equal(await w.request(), before);

  removedIDs = [user.id, assistant.id];
  await w.turn("New surviving request", "New surviving reply");
  await w.request(true);
  w.swap(9);
  const recompact = await w.request();
  assert.doesNotMatch(recompact, /removed words|Second removed part/);
  assert.match(recompact, /Nearby surviving reply[\s\S]*New surviving reply/);
  removedIDs = [];
  assert.match(await w.request(), /Owner's removed words[\s\S]*Assistant's removed words[\s\S]*Second removed part/);
});

test("deleting a selected row does not pull older dialogue into a tight model budget", async () => {
  let removedIDs = [];
  const w = await world({ rpc: deletionRPC(() => ({ available: true, removedIDs })) });
  const older = "Older owner row".padEnd(1_800, "a");
  const newer = "Newer owner row".padEnd(1_800, "b");
  w.deliver(older);
  w.deliver(newer);
  w.say("Assistant row".padEnd(900, "c"));
  const [outsideBudget, selected] = w.messages;
  await w.request(true);
  w.swap(99);
  const options = { model: { providerID: "p", id: "small" } };
  const before = await w.request(false, options);
  assert.match(before, /Some older messages are left out here\./);
  assert.match(before, /Newer owner row[\s\S]*Assistant row/);
  assert.doesNotMatch(before, /Older owner row/);
  const { rows } = w.store.get("dialogue:s").checkpoints[0].dialogue;
  const selectedRow = rows.find(({ messageID }) => messageID === selected.id);
  const expected = before.replace(`\n\n${selectedRow.text}`, "");

  removedIDs = [selected.id];
  const hidden = await w.request(false, options);
  assert.doesNotMatch(hidden, /Older owner row/);
  assert.equal(hidden, expected);
  assert.equal(await w.request(true, options), expected);

  removedIDs = [];
  assert.equal(await w.request(false, options), before);
  removedIDs = [outsideBudget.id];
  assert.equal(await w.request(false, options), before);
});

test("deleting the only selected excerpt leaves the earlier-dialogue wording unchanged", async () => {
  let removedIDs = [];
  const w = await world({ rpc: deletionRPC(() => ({ available: true, removedIDs })) });
  w.deliver("Peer report ".repeat(100), { sessionOrigin: { sessionID: "peer" } });
  w.say("A nearby answer");
  const id = w.messages[0].id;
  await w.request(true);
  w.swap(99);
  const before = await w.request();
  const { rows } = w.store.get("dialogue:s").checkpoints[0].dialogue;
  const excerpt = rows.find(({ messageID }) => messageID === id);
  assert.ok(excerpt.excerpt);
  assert.match(before, /For an excerpt, read the complete message/);
  removedIDs = [id];
  assert.equal(await w.request(), before.replace(`\n\n${excerpt.text}`, ""));
});

test("legacy frozen rows hide only a unique exact match to a stored message", async () => {
  let removedIDs = [];
  const w = await world({ rpc: deletionRPC(() => ({ available: true, removedIDs })) });
  w.deliver("Same words across speakers");
  w.say("Same words across speakers");
  w.deliver("Coincident duplicates");
  w.deliver("Coincident duplicates");
  w.deliver("Moved in time");
  w.deliver("Changed text later");
  w.deliver("No stored ID");
  w.deliver("Backing row disappeared");
  w.deliver("Backing row disappeared");
  const [user, assistant, duplicate, , moved, changed, noID, missing, other] = w.messages;
  for (const message of w.messages) message.time.created = 300_000;
  await w.request(true);
  w.swap(99);
  const before = await w.request();
  const saved = w.store.get("dialogue:s");
  const dialogue = saved.checkpoints[0].dialogue;
  dialogue.rows = dialogue.rows.map(({ who, excerpt, text }) => ({ who, excerpt, text }));
  const byID = (id) => saved.items.find((item) => item.messageID === id);
  byID(moved.id).at += 60_000;
  byID(changed.id).text = "Nonmatching text";
  delete byID(noID.id).messageID;
  byID(other.id).text = "A different backing row";
  w.store.set("dialogue:s", saved);

  removedIDs = [user.id, duplicate.id, moved.id, changed.id, noID.id, missing.id];
  assert.equal(await w.request(), before.replace(/\n\n\[[^\n]* UTC\] Owner: Same words across speakers/, ""));
  assert.deepEqual(w.store.get("dialogue:s").checkpoints[0].dialogue.rows, dialogue.rows);
  removedIDs = [assistant.id];
  assert.equal(await w.request(), before.replace(/\n\n\[[^\n]* UTC\] You: Same words across speakers/, ""));
  removedIDs = [];
  assert.equal(await w.request(), before);
});

test("deletion on first render keeps the frozen original for Undo even without the backing item", async () => {
  let removedIDs = [];
  const w = await world({ rpc: deletionRPC(() => ({ available: true, removedIDs })) });
  w.deliver("Deleted before this checkpoint was rendered");
  removedIDs = [w.messages[0].id];
  await w.request(true);
  w.swap(99);
  assert.equal(await w.request(), checkpointText(""));
  const saved = w.store.get("dialogue:s");
  assert.ok(saved.checkpoints[0].dialogue.rows[0].text.includes("Deleted before"));
  saved.items = [];
  w.store.set("dialogue:s", saved);
  assert.equal(await w.request(), checkpointText(""));
  removedIDs = [];
  assert.match(await w.request(), /Deleted before this checkpoint was rendered/);
});

test("legacy clipped and excerpted rows cannot safely recover an exact original match", async () => {
  let removedIDs = [];
  const w = await world({ rpc: deletionRPC(() => ({ available: true, removedIDs })) });
  w.deliver(`Long owner text ${"a".repeat(8_001)}`);
  w.deliver(`Long peer report ${"b".repeat(600)}`, { sessionOrigin: { sessionID: "peer" } });
  const [user, peer] = w.messages;
  await w.request(true);
  w.swap(99);
  const before = await w.request();
  assert.match(before, /characters left out/);
  assert.match(before, /read full message/);
  const saved = w.store.get("dialogue:s");
  for (const row of saved.checkpoints[0].dialogue.rows) delete row.messageID;
  w.store.set("dialogue:s", saved);
  removedIDs = [user.id, peer.id];
  assert.equal(await w.request(), before);
});

test("absence, failures and stale IDs leave the full checkpoint byte-identical", async () => {
  const w = await world();
  await w.turn("One stable request", "One stable reply");
  const id = w.messages[0].id;
  await w.request(true);
  w.swap(9);
  const before = await w.request();
  for (const read of [
    () => undefined,
    () => ({ available: false, removedIDs: [id] }),
    () => ({ available: true, removedIDs: [] }),
    () => ({ available: true, removedIDs: ["msg_stale"] }),
    () => ({ available: true, removedIDs: id }),
    () => { throw new Error("unavailable"); },
    async () => { throw new Error("offline"); },
  ]) {
    const resumed = await world({ store: w.store, rpc: deletionRPC(read) });
    resumed.messages = w.messages;
    assert.equal(await resumed.request(), before);
    assert.equal(await resumed.request(true), before);
  }
});

test("forgets what the owner undid", async () => {
  const w = await world();
  await w.turn("one", "first");
  await w.turn("mistake", "oops");
  await w.request(true);
  w.messages = w.messages.slice(0, 2);
  await w.turn("two", "second");
  await w.request(true);
  w.swap(9);
  const text = await w.request();
  assert.ok(text.includes("one") && text.includes("two") && !text.includes("mistake"));
});

test("returns to an earlier checkpoint after an undo", async () => {
  const w = await world();
  await w.turn("one", "first");
  await w.request(true);
  w.swap(9);
  const first = [...w.messages], text = await w.request();
  await w.turn("two", "second");
  await w.request(true);
  w.swap(9);
  assert.ok((await w.request()).includes("two"));
  w.messages = first;
  assert.equal(await w.request(), text);
  await w.turn("three", "third");
  await w.request(true);
  w.swap(9);
  const now = await w.request();
  assert.ok(now.includes("one") && now.includes("three") && !now.includes("two"));
});

test("labels a worker's assignment and messages from other conversations", async () => {
  const w = await world({ session: { parentID: "root" } });
  w.deliver("build it");
  w.deliver("fyi", { sessionOrigin: { sessionID: "x" } });
  await w.request(true);
  w.swap(9);
  const text = await w.request();
  assert.match(text, /Assignment: build it/);
  assert.match(text, /Another conversation: fyi/);
});

test("keeps the owner's reactions once, before and after the recent text", async () => {
  const w = await world();
  await w.turn("fix it", "Fixed. Should I publish it?");
  w.react("reacted 👍");
  w.say("Published.");
  w.react("reacted ❤️");
  await w.request(true);
  w.swap(3);
  const text = await w.request();
  assert.match(text, /Owner: reacted 👍/);
  assert.deepEqual([times(text, "reacted 👍"), times(text, "reacted ❤️")], [1, 1]);
});

test("finds an answer that arrived in the step that compacted", () => {
  const thumb = "The owner answered your question with 👍:\n> It works.\n> \n> Publish it?";
  const kept = `[Assistant]: It works.\n\nPublish it?\n\n[Synthetic context]: ${thumb}\n\n[Synthetic context]: A worker finished.\n\n[Assistant]: Published.`;
  const items = [{ who: "assistant", at: 1, text: "It works.\n\nPublish it?" }];
  const found = missed(items, kept, 5);
  assert.deepEqual(found, [{ who: "user", at: 5, text: thumb, reaction: true }]);
  // One that was already in view isn't added again.
  assert.deepEqual(missed([...items, ...found, { who: "assistant", at: 6, text: "Published." }], kept, 7), []);
});

test("fits a smaller window, newest first, with room for the owner's words", () => {
  const items = Array.from({ length: 100 }, (_, n) => ({ who: n % 2 ? "assistant" : "user", at: n, text: `${n}:`.padEnd(n % 2 ? 900 : 100, "x") }));
  const text = render(items, 10_000);
  assert.ok(text.length < 11_000);
  assert.ok(text.includes("Owner: 98:") && text.includes("You: 99:") && text.includes("Owner: 30:") && !text.includes("You: 1:"));
  assert.match(text, /Some older messages are left out/);
  assert.match(render(items, 10_000, { sessionID: "ses_1" }), /session\.search\(\{ query: .*sessionID: "ses_1" \}\)/);
  assert.equal(render([], 1000), "");
  assert.ok(render([{ who: "user", at: 0, text: "y".repeat(50_000) }], 20_000).length < 9_000);
});

test("only the end of the conversation counts as kept", () => {
  const items = ["yes", "go", "yes"].map((text) => ({ who: "user", at: 0, text }));
  assert.equal(older(items, "[User]: yes"), 2);
  assert.equal(older(items, ""), 3);
});

test("places the block before the recent context, or last without one", () => {
  assert.match(insert(checkpointText("[User]: hi"), "BLOCK"), /<\/summary>\n\nBLOCK\n\n<recent-context>/);
  assert.match(insert(checkpointText(""), "BLOCK"), /<\/summary>\nBLOCK\n<\/conversation-checkpoint>$/);
  assert.equal(insert("other", "BLOCK"), "other");
});

test("deletes its copy with the conversation", async () => {
  const w = await world();
  await w.turn("one", "first");
  await w.request(true);
  assert.equal(w.store.size, 1);
  await w.remove();
  assert.equal(w.store.size, 0);
});

test("a storage failure leaves the request alone", async () => {
  const store = new Map();
  store.get = () => { throw new Error("fixture"); };
  const w = await world({ store });
  w.deliver("one");
  w.swap(9);
  assert.equal(await w.request(), checkpointText(""));
});

test("lists the tasks as they stood at the compaction, and keeps that text", async () => {
  const tasks = [
    { id: "a", title: "Old one", outcome: "succeeded", time: { idle: 5, updated: 9 }, metadata: { "unbound.resolved": 5 } },
    { id: "b", title: "Build", time: { updated: 2 } }, { id: "c", title: "Test", outcome: "failed", time: { idle: 3, updated: 3 } },
    { id: "d", title: "Search", agent: "explore", time: { updated: 8 } },
  ];
  const w = await world({ tasks });
  await w.turn("one", "first");
  await w.request(true);
  w.swap(9);
  const text = await w.request();
  assert.match(text, /- Test \(c\): failed\n- Build \(b\): running or waiting\n- Old one \(a\): finished, and its result was reported\n<\/tasks>/);
  tasks[1].outcome = "succeeded";
  assert.equal(await w.request(), text);
  assert.equal(taskList([], 0), "");
  assert.match(taskList([{ id: "ses_w", title: "Bench", outcome: "succeeded", time: {} }], 0, new Set(["ses_w"])), /ses_w\): working in the background/);
});

test("names the saved notes after a compaction", async () => {
  const folder = await mkdtemp(join(tmpdir(), "notes-"));
  try {
    assert.equal(await noteList(folder), "");
    await mkdir(join(folder, "projects/garden"), { recursive: true });
    await writeFile(join(folder, "contact.md"), "# Reaching the owner\nBy text.");
    await writeFile(join(folder, "projects/garden/beds.md"), "---\nname: beds\ndescription: Sizes of the beds\n---\nSix.");
    await mkdir(join(folder, "projects/kitchen"));
    await writeFile(join(folder, "projects/kitchen/tiles.md"), "# Tiles\nBlue.");
    const w = await world({ notes: folder });
    await w.turn("one", "first");
    await w.request(true);
    w.swap(9);
    const text = await w.request();
    assert.ok(text.includes("- contact.md: Reaching the owner") && text.includes("- projects/garden/beds.md: Sizes of the beds"));
    assert.ok(!text.includes("kitchen"), "another project's notes stay there");
    assert.ok(!(await noteList(folder)).includes("projects/"));
  } finally { await rm(folder, { recursive: true }); }
});

test("projects whose names have no letters or digits never share notes", async () => {
  const folder = await mkdtemp(join(tmpdir(), "notes-"));
  try {
    await mkdir(join(folder, "projects/---"), { recursive: true });
    await writeFile(join(folder, "projects/---/secret.md"), "# Secret\nOther project.");
    assert.equal(await noteList(folder, "..."), "");
  } finally { await rm(folder, { recursive: true }); }
});

test("a capitalized Projects folder still keeps other projects' notes out", async () => {
  const folder = await mkdtemp(join(tmpdir(), "notes-"));
  try {
    await mkdir(join(folder, "Projects/kitchen"), { recursive: true });
    await writeFile(join(folder, "Projects/kitchen/tiles.md"), "# Tiles\nBlue.");
    assert.equal(await noteList(folder, "Garden"), "");
    assert.equal(await noteList(folder), "");
  } finally { await rm(folder, { recursive: true }); }
});

test("a symlinked note never brings another project's note into the list", async () => {
  const { symlink } = await import("node:fs/promises");
  const folder = await mkdtemp(join(tmpdir(), "notes-"));
  try {
    await mkdir(join(folder, "projects/garden"), { recursive: true });
    await mkdir(join(folder, "projects/kitchen"), { recursive: true });
    await writeFile(join(folder, "projects/kitchen/tiles.md"), "# Tiles\nBlue.");
    await symlink(join(folder, "projects/kitchen/tiles.md"), join(folder, "shortcut.md"));
    await symlink(join(folder, "projects/kitchen/tiles.md"), join(folder, "projects/garden/link.md"));
    assert.equal(await noteList(folder, "Garden"), "");
  } finally { await rm(folder, { recursive: true }); }
});

test("a sidebar session with a null title still keeps general saved notes on compaction", async () => {
  const folder = await mkdtemp(join(tmpdir(), "notes-"));
  try {
    await mkdir(join(folder, "projects/garden"), { recursive: true });
    await writeFile(join(folder, "contact.md"), "# Reaching the owner\nBy text.");
    await writeFile(join(folder, "projects/garden/beds.md"), "# Beds\nSix.");
    const direct = await noteList(folder, null);
    assert.ok(direct.includes("- contact.md: Reaching the owner") && !direct.includes("garden"));
    const w = await world({ notes: folder, title: null });
    await w.turn("one", "first");
    await w.request(true);
    w.swap(9);
    const text = await w.request();
    assert.ok(text.includes("- contact.md: Reaching the owner") && !text.includes("garden"));
  } finally { await rm(folder, { recursive: true }); }
});

test("an updated message keeps its update beside the old words, from the next compaction on", async () => {
  const w = await world();
  await w.turn("order it", "I need your approval. The rest runs.");
  await w.request(true), w.swap(1);
  const before = await w.request();
  assert.ok(before.includes("I need your approval.") && !before.includes("You updated this"));
  const [{ id }] = await w.dialogue.earlier("s").then((items) => items.filter((item) => item.id));
  w.messages.push({ type: "assistant", id: "u1", time: { created: 5 }, content: [{ type: "tool", state: { status: "completed", metadata: { "unbound.update": [{ messageID: id, words: "I need your approval", all: false, now: "Ordered", by: "agent" }] } } }] });
  assert.equal(await w.request(), before);
  await w.request(true), w.swap(2);
  assert.match(await w.request(), /I need your approval\. The rest runs\.\n\[You updated this later\. "I need your approval" is now: Ordered\]/);
});

test("omits only the exact no-update reply from earlier dialogue", () => {
  const items = [
    { who: "assistant", at: 0, text: "  <quiet>No update.</quiet>  " },
    { who: "user", at: 1, text: "<quiet>No update.</quiet>" },
    { who: "assistant", at: 2, text: "<quiet>A decision still needs the owner.</quiet>" },
    { who: "assistant", at: 3, text: "A reply quoting <quiet>No update.</quiet> for the owner." },
  ];
  const text = render(items, 20_000);
  assert.equal(times(text, "<quiet>No update.</quiet>"), 2);
  assert.match(text, /Owner: <quiet>No update.<\/quiet>/);
  assert.ok(text.includes(items[2].text) && text.includes(items[3].text));
});

test("shortens only a retrievable cross-session report and leaves owner dialogue unchanged", () => {
  const report = `REPORTED START ${"🌱".repeat(300)}\nREPORTED END`;
  const words = `OWNER START ${"green ".repeat(200)}\nOWNER END`;
  const reply = `REPLY START ${"blue ".repeat(200)}\nREPLY END`;
  const text = render([
    { who: "other", at: 0, text: report, messageID: "msg_peer", peerReport: true },
    { who: "other", at: 1, text: `LEGACY ${"old ".repeat(140)}LEGACY END`, messageID: "msg_unverified" },
    { who: "other", at: 2, text: "A short reply.", messageID: "msg_short" },
    { who: "user", at: 3, text: words, messageID: "msg_owner" },
    { who: "assistant", at: 4, text: reply, id: "msg_reply" },
  ], 20_000, { sessionID: "ses_receiving", canRead: true });
  assert.match(text, /Another conversation: REPORTED START/);
  assert.ok(text.includes("msg_peer") && text.includes("tools.opencode.session.read"));
  assert.ok(!text.includes("REPORTED END") && text.isWellFormed());
  assert.ok(text.includes(words) && text.includes(reply) && text.includes("LEGACY END") && text.includes("A short reply."));
});

test("keeps the same peer pointer and lossless owner dialogue when compacting a checkpoint again", async () => {
  let w = await world();
  const peer = { sessionOrigin: { sessionID: "ses_sending" } };
  const report = `First worker report: ${"context ".repeat(180)}TAIL TOO LONG`;
  const notice = "<quiet>No update.</quiet>";
  const decision = `Owner says yes to the private test.\n\n${"Keep this sentence unchanged. ".repeat(20)}`;
  const response = `I'll start the private test, not publish it.\n\n${"This stands as written. ".repeat(20)}`;
  w.deliver(report, peer);
  const pointer = w.messages[0].id;
  w.say(notice);
  w.deliver(decision, { ...peer, "unbound.owner": true });
  w.say(response);
  await w.request(true);
  w.swap(9);
  const first = await w.request();
  assert.equal(times(first, "First worker report:"), 1);
  assert.equal(times(first, pointer), 1);
  assert.match(first, /Owner: Owner says yes/);
  assert.ok(first.includes(decision) && first.includes(response));
  assert.ok(!first.includes(notice) && !first.includes("TAIL TOO LONG"));
  // Re-open after a restart, and compact a second time on top of the first one.
  const messages = w.messages;
  w = await world({ store: w.store });
  w.messages = messages;
  assert.equal(await w.request(true), first);
  w.deliver("Latest owner message");
  w.say("Latest reply");
  await w.request(true);
  w.swap(9);
  const second = await w.request();
  for (const phrase of ["First worker report:", pointer, decision, response, "Latest owner message", "Latest reply"])
    assert.equal(times(second, phrase), 1, phrase.slice(0, 30));
  assert.ok(!second.includes(notice) && !second.includes("TAIL TOO LONG"));
  // Only presentation changed. The native message and the older dialogue copy are not edited.
  assert.ok((await w.dialogue.earlier("s")).some((item) => item.messageID === pointer && item.text === report));
});
test("keeps the complete peer entry when native session read is unavailable", async () => {
  const w = await world({ canRead: false });
  const report = `An older report ${"context ".repeat(70)}with its original end.`;
  w.deliver(report, { sessionOrigin: { sessionID: "ses_sending" } });
  await w.request(true);
  w.swap(9);
  const text = await w.request();
  assert.ok(text.includes(report));
  assert.doesNotMatch(text, /read full message/);
});

test("keeps a stored report whole when this agent or session denies native history read", async () => {
  const deny = { action: "opencode_session_read", resource: "*", effect: "deny" };
  for (const options of [{ rules: [deny] }, { sessionRules: [deny] }]) {
    const w = await world(options);
    const report = `Report ${"context ".repeat(93)}with the full ending.`;
    w.deliver(report, { sessionOrigin: { sessionID: "ses_sending" } });
    await w.request(true);
    w.swap(9);
    const text = await w.request();
    assert.ok(text.includes(report));
    assert.doesNotMatch(text, /read full message/);
  }
});

test("never spends more space on a peer excerpt than on the original", () => {
  const text = "x".repeat(361);
  const block = render([{ who: "other", at: 0, text, messageID: "msg_peer", peerReport: true }],
    20_000, { sessionID: "ses_receiving", canRead: true });
  assert.ok(block.includes(text));
  assert.doesNotMatch(block, /read full message/);
});

test("does not point to a pending peer prompt that native history never received", async () => {
  const w = await world();
  const pending = `Queued text ${"context ".repeat(100)}`;
  await w.request(true);
  w.prompt(pending, { sessionOrigin: { sessionID: "ses_sending" } }, "msg_never_delivered");
  w.deliver(`${pending}was quoted by the owner.`);
  w.swap(0);
  await w.request();
  w.say("Reply in the next round.");
  await w.request(true);
  w.swap(9);
  assert.doesNotMatch(await w.request(), /msg_never_delivered/);
});

test("freezes earlier dialogue across tool, agent, permission, and item changes", async () => {
  const w = await world();
  const meta = { sessionOrigin: { sessionID: "ses_sender" } };
  const peer = `Report ${"context ".repeat(90)}with looking-up details.`;
  w.deliver(peer, meta);
  const messageID = w.messages[0].id;
  w.deliver(`Owner ${"notes ".repeat(700)}`);
  w.say("Owner-facing answer");
  await w.request(true);
  w.swap(9);
  const first = await w.request();
  assert.ok(first.includes(messageID) && !first.includes("with looking-up details."));
  const after = [
    { tools: {} },
    { agent: "plan" },
    { permissions: [{ action: "opencode_session_read", resource: "*", effect: "deny" }] },
  ];
  for (const step of after) assert.equal(await w.request(false, step), first);
  const messages = w.messages;
  let lookups = 0;
  const fail = async () => { lookups++; throw new Error("fixture lookup failed"); };
  const never = async () => { lookups++; return new Promise(() => {}); };
  const resumed = await world({ store: w.store, listTools: never, listModels: fail, getAgent: fail });
  resumed.messages = messages;
  assert.equal(await resumed.request(true), first);
  assert.equal(lookups, 0);
  const saved = w.store.get("dialogue:s");
  saved.items.find((item) => item.messageID === messageID).peerReport = false;
  w.store.set("dialogue:s", saved);
  assert.equal(await resumed.request(), first);
});

test("migrates an existing checkpoint once and never shortens a report confirmed later", async () => {
  const w = await world();
  const text = `Earlier report ${"context ".repeat(95)}with the preserved end.`;
  const messageID = "msg_old_peer";
  const checkpoint = { id: "msg_checkpoint", count: 1, base: 1, changes: 0 };
  w.store.set("dialogue:s", {
    items: [{ who: "other", text, messageID, at: 1 }], checkpoints: [checkpoint], pending: false,
  });
  w.messages = [{ id: checkpoint.id, type: "compaction", status: "completed", metadata: { recent: "" } }];
  const first = await w.request();
  assert.ok(first.includes(text));
  assert.ok(w.store.get("dialogue:s").checkpoints[0].dialogue.rows.length);
  const confirmed = w.store.get("dialogue:s");
  confirmed.items[0].peerReport = true;
  w.store.set("dialogue:s", confirmed);
  const resumed = await world({ store: w.store });
  resumed.messages = w.messages;
  assert.equal(await resumed.request(), first);
  resumed.deliver("Another owner turn");
  await resumed.request(true);
  resumed.swap(9);
  const second = await resumed.request();
  assert.ok(second.includes(messageID) && !second.includes("with the preserved end."));
});

test("a failed first history-read lookup pins the unshortened fallback even when the backend recovers", async () => {
  const fail = async () => { throw new Error("fixture lookup failed"); };
  const w = await world({ listTools: fail });
  const text = `Report ${"context ".repeat(90)}with an ending.`;
  w.deliver(text, { sessionOrigin: { sessionID: "ses_sender" } });
  await w.request(true);
  w.swap(9);
  const first = await w.request();
  assert.ok(first.includes(text));
  const resumed = await world({ store: w.store });
  resumed.messages = w.messages;
  assert.equal(await resumed.request(), first);
});
test("persists empty earlier dialogue as a frozen result", async () => {
  const w = await world();
  w.say("<quiet>No update.</quiet>");
  await w.request(true);
  w.swap(9);
  const first = await w.request();
  const record = w.store.get("dialogue:s");
  assert.deepEqual(record.checkpoints[0].dialogue.rows, []);
  record.items[0].text = "An item that would change a fresh render.";
  w.store.set("dialogue:s", record);
  assert.equal(await w.request(), first);
});

test("does not send a new rendering before it is durable", async () => {
  const w = await world();
  w.deliver("Keep the fixture private");
  await w.request(true);
  w.swap(9);
  const save = w.store.set;
  w.store.set = function (key, record) {
    if (record.checkpoints.some((checkpoint) => Array.isArray(checkpoint.dialogue?.rows)))
      throw new Error("fixture cannot persist the frozen rendering");
    return save.call(this, key, record);
  };
  assert.equal(await w.request(), checkpointText(""));
  w.store.set = save;
  const persisted = await w.request();
  assert.ok(persisted.includes("Keep the fixture private"));
  assert.equal(await w.request(), persisted);
});
test("a large checkpoint shrinks on an 8K model and restores its original bytes on switchback", async () => {
  const w = await world();
  for (let n = 0; n < 80; n++) {
    w.deliver(`Owner row ${n}: ${"original words ".repeat(120)}`);
    w.say(`Assistant row ${n}: ${"original reply ".repeat(40)}`);
  }
  const report = `Peer anchor ${"long report ".repeat(120)} PEER TAIL`;
  w.deliver(report, { sessionOrigin: { sessionID: "ses_sender" } });
  const messageID = w.messages.at(-1).id;
  await w.request(true);
  w.swap(999);
  const big = await w.request();
  assert.ok(big.length > 100_000 && big.includes(messageID));
  // The smaller projection still uses the decision made before access changed.
  const smallModel = { providerID: "p", id: "small" };
  const small = await w.request(false, { model: smallModel, tools: {} });
  assert.ok(small.length < 4_800, "8K model must not receive the large projection");
  assert.ok(small.includes(messageID) && !small.includes("PEER TAIL"));
  assert.equal(await w.request(), big);
  const restarted = await world({ store: w.store, listModels: async () => { throw new Error("offline"); } });
  restarted.messages = w.messages;
  assert.equal(await restarted.request(false, { model: smallModel }), small);
  assert.equal(await restarted.request(), big);
});

test("a later checkpoint uses the last known size for the same chat and model during a lookup failure", async () => {
  const model = { providerID: "p", id: "small" };
  const w = await world();
  w.deliver("Earlier owner words.");
  await w.request(true);
  w.swap(99);
  await w.request(false, { model });

  const restarted = await world({ store: w.store, listModels: async () => { throw new Error("offline"); } });
  restarted.messages = w.messages;
  for (let i = 0; i < 18; i++) restarted.deliver(`Owner text ${i}: ${"retain this ".repeat(100)}`);
  await restarted.request(true, { model });
  restarted.swap(99);
  const text = await restarted.request(false, { model });
  assert.ok(text.length > 1_000 && text.length < 4_800);
  assert.match(text, /Owner text 17:/);
});
test("an unseen model cannot inherit a large projection when the catalog is unavailable", async () => {
  const w = await world();
  for (let n = 0; n < 42; n++) {
    w.deliver(`Owner record ${n}: ${"keep the recorded wording. ".repeat(100)}`);
    w.say(`Owner-facing reply ${n}.`);
  }
  w.deliver("A short owner record must survive the downshift.");
  await w.request(true);
  w.swap(99);
  const big = await w.request();
  assert.ok(big.length > 100_000);

  const small = { providerID: "p", id: "small" };
  const offline = await world({ store: w.store, listModels: async () => { throw new Error("offline"); } });
  offline.messages = w.messages;
  const firstSmall = await offline.request(false, { model: small });
  assert.equal(firstSmall, checkpointText(""));
  assert.equal(await offline.request(), big);

  const recovered = await world({ store: w.store });
  recovered.messages = w.messages;
  const restoredSmall = await recovered.request(false, { model: small });
  assert.ok(restoredSmall.includes("A short owner record must survive the downshift.") && restoredSmall.length < 4_800);
  assert.equal(await recovered.request(false, { model: small }), restoredSmall);
  assert.equal(await recovered.request(), big);
  recovered.deliver("Latest owner text for a known 8K projection.");
  await recovered.request(true, { model: small });
  recovered.swap(99);
  const next = await recovered.request(false, { model: small });
  assert.ok(next.includes("Latest owner text for a known 8K projection.") && next.length < 4_800);
});
test("the first post-upgrade lookup may fail, then the next step restores stable dialogue", async () => {
  let calls = 0, accessChecks = 0;
  const w = await world({
    listModels: async () => {
      if (++calls === 1) throw new Error("catalog temporarily unavailable");
      return { data: [{ providerID: "p", id: "m", limit: { context: 1_000_000 } }] };
    },
    listTools: async () => { accessChecks++; return [{ id: "opencode_session_read" }]; },
  });
  const checkpoint = { id: "msg_checkpoint", count: 2, base: 2, changes: 0 };
  w.store.set("dialogue:s", {
    items: [
      { who: "user", text: "Keep my exact earlier words.", at: 1 },
      { who: "other", text: `Peer start ${"detail ".repeat(120)} hidden end`, at: 2, peerReport: true, messageID: "msg_peer" },
    ],
    checkpoints: [checkpoint], pending: false,
  });
  w.messages = [{ id: checkpoint.id, type: "compaction", status: "completed", metadata: { recent: "" } }];
  assert.equal(await w.request(), checkpointText(""));
  const saved = w.store.get("dialogue:s");
  assert.deepEqual(saved.checkpoints[0].dialogue.budgets, {});
  assert.equal(saved.checkpoints[0].dialogue.rows.length, 2);
  // No second read-access decision or mutable history read when the catalog returns.
  saved.items[0].text = "A late edit must not replace frozen words.";
  w.store.set("dialogue:s", saved);
  const recovered = await w.request(false, { tools: {} });
  assert.match(recovered, /Keep my exact earlier words/);
  assert.match(recovered, /read full message msg_peer/);
  assert.doesNotMatch(recovered, /hidden end|A late edit/);
  assert.equal(await w.request(), recovered);
  assert.equal(calls, 2);
  assert.equal(accessChecks, 1);
});

test("a permanently failing model catalog leaves the native checkpoint in place", async () => {
  let calls = 0;
  const w = await world({ listModels: async () => { calls++; throw new Error("offline"); } });
  w.deliver("Owner words to keep in the transcript.");
  await w.request(true);
  w.swap(99);
  const native = w.messages[0];
  for (let attempt = 0; attempt < 3; attempt++) {
    assert.equal(await w.request(), checkpointText(""));
    assert.equal(w.messages[0], native);
  }
  const saved = w.store.get("dialogue:s");
  assert.deepEqual(saved.checkpoints[0].dialogue.budgets, {});
  assert.equal(saved.checkpoints[0].dialogue.rows.length, 1);
  assert.equal(calls, 3);
});

test("compaction lists notes for the session's project folder and not a title-matched one", async () => {
  const folder = await mkdtemp(join(tmpdir(), "notes-"));
  try {
    await mkdir(join(folder, "projects/ses_garden"), { recursive: true });
    await mkdir(join(folder, "projects/Garden"), { recursive: true });
    await mkdir(join(folder, "projects/ses_kitchen"), { recursive: true });
    await writeFile(join(folder, "contact.md"), "# Contact\nBy text.");
    await writeFile(join(folder, "projects/ses_garden/beds.md"), "# Beds\nSix.");
    await writeFile(join(folder, "projects/Garden/tiles.md"), "# Leaked\nBlue.");
    await writeFile(join(folder, "projects/ses_kitchen/tiles.md"), "# Other\nRed.");
    const w = await world({ notes: folder, notesBySession: true, rootID: "ses_garden", title: "Garden" });
    await w.turn("one", "first");
    await w.request(true);
    w.swap(9);
    const text = await w.request();
    assert.ok(text.includes("- contact.md: Contact"));
    assert.ok(text.includes("- projects/ses_garden/beds.md: Beds"));
    assert.ok(!text.includes("Leaked") && !text.includes("Garden/tiles"));
    assert.ok(!text.includes("Other"));
  } finally { await rm(folder, { recursive: true }); }
});

test("compaction reads the notes folder from OpenCode's files reference", async () => {
  const base = await mkdtemp(join(tmpdir(), "notes-ref-"));
  try {
    const folder = join(base, "memory");
    await mkdir(folder, { recursive: true });
    await writeFile(join(folder, "contact-ref-9f3a.md"), "# Reference marker\n7c1d");
    const w = await world({ notes: null,
      reference: { list: async () => ({ data: [{ name: "files", source: { type: "local" }, path: base }] }) } });
    await w.turn("one", "first");
    await w.request(true);
    w.swap(9);
    const text = await w.request();
    assert.ok(text.includes("- contact-ref-9f3a.md: Reference marker"));
  } finally { await rm(base, { recursive: true }); }
});
