import assert from "node:assert/strict";
import { test } from "node:test";

import { HOLD, OPEN, setupOverview, untold, waiting } from "./overview.mjs";
import { WRAP } from "./news.mjs";

const owner = { type: "user", text: "Please do these" };
const agent = { type: "user", text: "Passing on", metadata: { "unbound.from": { kind: "agent" } } };
const thumb = { type: "synthetic", text: "👍", metadata: { source: "unbound-reaction", "unbound.reaction": { emoji: "👍", answer: true } } };
const report = { type: "synthetic", metadata: { source: "subagent" } };
const opens = { type: "synthetic", text: OPEN, metadata: { source: "unbound-finish" } };
const tool = (name, state) => ({ type: "tool", name, state });
const says = (count, ...tools) => ({ type: "assistant", content: [{ type: "text", text: "word ".repeat(count) }, ...tools] });
const held = says(0, tool("question", { status: "error", error: { message: HOLD } }));
const card = says(0, tool("question", { status: "completed" }));
const linkNote = "Use the real link or leave it out, then call question again. Don't mention this note.";
const refused = { ...says(0, tool("question", { status: "error", error: { message: linkNote } })), id: "previous" };

test("finds several reports without an overview", () => {
  assert.equal(untold([owner, report, report]), true);
  assert.equal(untold([owner, report]), false, "one report needs no overview");
  assert.equal(untold([report, report, owner]), false, "the owner is here");
  assert.equal(untold([report, report, thumb]), false, "a thumb that answers is the owner too");
  assert.equal(untold([owner, report, report, agent]), true, "another agent isn't the owner");
  assert.equal(untold([owner, report, report, says(3)]), true, "a short line is no overview");
  assert.equal(untold([owner, report, report, says(40, tool("shell", { status: "completed" }))]), true, "text beside a tool call may show as a thought");
  assert.equal(untold([owner, report, report, says(40)]), false);
  assert.equal(untold([owner, report, says(40), report]), true, "what came after the overview counts");
  assert.equal(untold([owner, report, report, held]), false, "held back once for each report");
  assert.equal(untold([owner, report, report, held, report]), true);
});

test("an overview written beside the card counts, unless OpenCode shows it as a thought", () => {
  const both = says(40, tool("question", { status: "pending" }));
  assert.equal(untold([owner, report, report, { ...both, model: { providerID: "openai" } }]), false);
  assert.equal(untold([owner, report, report, { ...both, model: { providerID: "claude-agent" } }]), true);
});

test("asks for a held card until it opens or the owner writes", () => {
  assert.equal(waiting([owner, report, report, says(40)]), false, "nothing was held back");
  assert.equal(waiting([held, says(40)]), true, "also when the reports are gone after a compaction");
  assert.equal(waiting([held, report, says(40)]), true);
  assert.equal(waiting([held, says(40), opens]), false, "asks once");
  assert.equal(waiting([held, card]), false, "it opened after all");
  assert.equal(waiting([held, says(40), owner]), false);
  assert.equal(waiting([held, card, report, report, held, says(40)]), true, "each held card counts");
});

async function chat(messages, parentID, overview, { ledger, storage } = {}) {
  const sent = [];
  let before;
  const stop = await setupOverview({
    storage,
    tool: { hook: async (_, run) => (before = run) },
    session: {
      get: async () => ({ parentID }),
      context: async () => { if (!messages) throw new Error("offline"); return { data: messages }; },
      synthetic: async (input) => sent.push(input),
    },
  }, overview, ledger);
  return { ask: (name = "question", input) => before({ tool: name, input, sessionID: "s", messageID: "current" }), stop: () => stop("s"), sent };
}

test("holds the card back, then asks for it when the turn ends", async () => {
  const { ask } = await chat([owner, report, report]);
  await ask("shell");
  await assert.rejects(ask(), { message: HOLD });
  // A new start of the plugin knows only what the conversation says.
  const { stop, sent } = await chat([owner, report, report, held, says(40)]);
  assert.equal(await stop(), true);
  assert.deepEqual(sent, [{ sessionID: "s", text: OPEN, metadata: { source: "unbound-finish" } }]);
});

test("never holds back a worker's card or one it can't judge", async () => {
  await (await chat([owner, report, report], "parent")).ask();
  await (await chat(undefined)).ask();
});

test("refuses placeholder hosts anywhere in a card", async () => {
  const { ask } = await chat([owner]);
  for (const fields of [
    { question: "Open https://something.invalid." },
    { header: "<HTTPS://APP.EXAMPLE.:8443/path>" },
    { options: [{ label: "[Pick this](https://app.test:443/path)" }] },
    { options: [{ description: "Preview: ![Draft](https://example.com/photo.png)" }] },
    { preview: { url: "https://EXAMPLE.ORG." } },
    { question: "Go to https://www.iana.org/ or _https://example.net_." },
  ]) {
    await assert.rejects(ask("question", { questions: [{ question: "Continue?" }, fields] }), { message: linkNote });
  }
  await ask("shell", { command: "echo https://something.invalid" });
  await assert.rejects((await chat([owner], "parent")).ask("question", { question: "https://app.test/" }), { message: linkNote });
});

test("accepts text, filenames and links to other hosts", async () => {
  const { ask } = await chat([owner]);
  for (const question of [
    "Check app.test and plan.example before we continue.",
    "Is this ready?",
    "[Example](https://example.com.au/plan.example)",
    "https://notexample.net/path/to/example.org",
    "https://example.com@www.iana.org:443/faq",
    "https://app.test.iana.org/",
    "https://app.test_",
    "https://[::1]/?link=https://app.test",
  ]) await ask("question", { questions: [{ question }] });
});

test("a link refusal leaves reports due and an earlier held card waiting", async () => {
  const wrap = { type: "synthetic", metadata: { source: WRAP } };
  assert.equal(untold([owner, report, report, refused]), true);
  assert.equal(untold([owner, wrap, refused]), true);
  assert.equal(waiting([refused]), false);
  assert.equal(waiting([held, refused]), true);
  assert.equal(waiting([held, refused, card]), false);
  const { stop, sent } = await chat([owner, report, report, refused]);
  assert.equal(await stop(), false);
  assert.deepEqual(sent, []);
});

test("a corrected link doesn't let the card hide news", async () => {
  const fixed = { questions: [{ question: "Open https://www.iana.org/?" }] };
  const current = { ...says(0, tool("question", { status: "running" })), id: "current" };
  await assert.rejects((await chat([owner, report, report, refused, current])).ask("question", fixed), { message: HOLD });
  await (await chat([owner, refused, current])).ask("question", fixed);
});

test("turning off the overview still refuses placeholder links", async () => {
  const { ask } = await chat([owner, report, report], undefined, false);
  await assert.rejects(ask("question", { question: "https://app.test" }), { message: linkNote });
  await ask();
});

const steps = (...names) => { const left = new Set(names), marked = [];
  return { left, marked, next: async () => [...left].map((text) => ({ text, mark: async () => { left.delete(text); marked.push(text); } })) }; };
const todos = (...rows) => says(0, { ...tool("todowrite", { status: "completed", input: { todos: rows.map(([content, status]) => ({ content, status })) } }) });
const colour = { questions: [{ header: "Colour", question: "Red or blue?" }] };
const heldFor = (error) => says(0, tool("question", { status: "error", error: { message: error.message } }));

test("a card waits while a step can go on without the answer, and opens when it is called again", async () => {
  const ledger = steps("Write the labels", "Order the boxes");
  const { ask } = await chat([owner], undefined, true, { ledger });
  let error;
  await assert.rejects(ask("question", colour), (one) => { error = one; return /isn't open yet[\s\S]*- Write the labels\n- Order the boxes\n/.test(one.message); });
  assert.deepEqual(ledger.marked, ["Write the labels", "Order the boxes"]);
  await ask("question", colour);
  assert.equal(waiting([owner, heldFor(error), says(3)]), true, "the card is still due");
  assert.equal(untold([owner, report, report, heldFor(error)]), true, "this hold doesn't stand in for an overview");
});

test("a card never waits behind steps once it was asked for, for a worker, or when the plan can't be read", async () => {
  const again = { ...opens, text: OPEN.replace("besides.", "besides.\n- Colour: Red or blue?") };
  for (const messages of [[owner, held, opens], [owner, held, again]]) await (await chat(messages, undefined, true, { ledger: steps("Write the labels") })).ask("question", colour);
  await (await chat([owner], "parent", true, { ledger: steps("Write the labels") })).ask("question", colour);
  await (await chat([owner], undefined, true, { ledger: { next: async () => { throw new Error("storage unavailable"); } } })).ask("question", colour);
});

test("steps still to do on the checklist hold a card once until the owner writes", async () => {
  const list = todos(["Choose the colour", "in_progress"], ["Write the labels", "pending"], ["Count", "completed"]);
  let error;
  await assert.rejects((await chat([owner, list])).ask("question", colour), (one) => { error = one; return /- Write the labels\n/.test(one.message) && !/Choose the colour|Count/.test(one.message); });
  await (await chat([owner, list, heldFor(error), list])).ask("question", colour);
  await assert.rejects((await chat([owner, list, heldFor(error), owner, list])).ask("question", colour));
  await (await chat([owner, todos(["Choose the colour", "in_progress"])])).ask("question", colour);
});

test("a held card survives a compaction and names its question", async () => {
  const stored = new Map(), storage = { get: async (key) => stored.get(key), set: async (key, value) => void stored.set(key, value), remove: async (key) => void stored.delete(key) };
  await assert.rejects((await chat([owner], undefined, true, { ledger: steps("Write the labels"), storage })).ask("question", colour));
  const later = { created: Date.now() + 1000 };
  const compacted = await chat([{ type: "compaction", time: later }, { ...says(5), time: later }], undefined, true, { storage });
  assert.equal(await compacted.stop(), true);
  assert.match(compacted.sent[0].text, /^<open-card>[\s\S]*- Colour: Red or blue\?/);
  assert.equal(await compacted.stop(), false, "asks once");
  await assert.rejects((await chat([owner], undefined, true, { ledger: steps("Write the labels"), storage })).ask("question", colour));
  const answered = await chat([{ type: "compaction", time: later }, { ...owner, time: later }], undefined, true, { storage });
  assert.equal(await answered.stop(), false, "the owner wrote since");
  assert.equal(stored.size, 0);
});