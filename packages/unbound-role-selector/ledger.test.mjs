import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, test } from "node:test";

import { listText, setupLedger, SOURCE, TOOL } from "./ledger.mjs";
import { setupFinish } from "./finish.mjs";

const DAY = 86_400_000;
const root = mkdtempSync(join(tmpdir(), "ledger-")), garden = join(root, "garden"), kitchen = join(root, "kitchen");
for (const folder of [garden, kitchen]) mkdirSync(folder);
after(() => rmSync(root, { recursive: true }));

const owner = (id, text) => ({ type: "user", id, text });
const reply = (id, text) => ({ type: "assistant", id, model: { providerID: "p", id: "m" }, content: [{ type: "text", text }] });
const call = (name, input = {}, more = {}) => ({ type: "assistant", id: `c-${name}`, model: { providerID: "p", id: "m" }, content: [{ type: "tool", name, state: { status: "completed", input, ...more } }] });
const idle = { type: "idle" };

/** `sessions` maps an ID to its folder, or to a whole session. */
async function world(sessions = { main: garden }, options = { quiet: true }) {
  delete globalThis[Symbol.for("unbound.ledger")];
  const hooks = {}, stored = new Map(), entries = new Map(), messages = {}, sent = [];
  let tool, brokenScan = false, brokenContext = false;
  const unreadable = new Set();
  // OpenCode stores JSON only and refuses an undefined field.
  const json = (value) => (assert.deepEqual(JSON.parse(JSON.stringify(value)), value), structuredClone(value));
  const schedules = [];
  let brokenSchedules = false;
  const ctx = {
    experimental: { automation: { list: async () => { if (brokenSchedules) throw new Error("schedules unavailable"); return schedules; } } },
    storage: {
      get: async (key) => structuredClone(stored.get(key)), remove: async (key) => void stored.delete(key), set: async (key, value) => void stored.set(key, json(value)),
      // Small pages, so reading on is tested too.
      scan: async ({ prefix, after = "" }) => {
        if (brokenScan) throw new Error("fixture storage unavailable");
        const keys = [...stored.keys()].filter((key) => key.startsWith(prefix) && key > after).sort(), page = keys.slice(0, 2);
        return { entries: page.map((key) => ({ key, value: structuredClone(stored.get(key)) })), next: keys.length > 2 ? page.at(-1) : undefined };
      },
    },
    tool: { transform: async (run) => run({ add: (added) => (tool = added) }) },
    session: {
      get: async ({ sessionID }) => {
        if (unreadable.has(sessionID)) throw new Error("fixture task unavailable");
        return typeof sessions[sessionID] === "string" ? { id: sessionID, location: { directory: sessions[sessionID] } } : sessions[sessionID];
      },
      context: async ({ sessionID }) => {
        if (brokenContext) throw new Error("fixture context unavailable");
        return messages[sessionID] ?? [];
      },
      synthetic: async (note) => void sent.push(note),
      hook: async (name, run) => void (hooks[name] = run),
      instructions: { entry: {
        list: async ({ sessionID }) => (entries.has(sessionID) ? [{ key: SOURCE, value: entries.get(sessionID) }] : []),
        put: async ({ sessionID, value }) => void entries.set(sessionID, value), remove: async ({ sessionID }) => void entries.delete(sessionID),
      } },
    },
  };
  const ledger = await setupLedger(ctx, options);
  const finish = await setupFinish({ ...ctx, tool: { hook: async () => {} } }, { ledger });
  const use = (input, sessionID = "main") => tool.execute(input, { sessionID });
  const all = async () => (await ledger.all()).items;
  return { hooks, stored, entries, messages, ledger, finish, schedules, sent, sessions, use, all, unreadable,
    breakSchedules: (value) => { brokenSchedules = value; },
    breakScan: () => { brokenScan = true; }, breakContext: () => { brokenContext = true; },
    ask: async (item, sessionID) => (await use({ requests: [item] }, sessionID)).output.items[0].id };
}
const task = (more = {}) => ({ parentID: "main", outcome: "succeeded", time: { busy: 1, idle: 2 }, ...more });

test("each request links to the message it comes from", async () => {
  const w = await world();
  w.messages.main = [owner("m1", "Build a shed and paint it"), { ...owner("m2", "Build a shed"), metadata: { sessionOrigin: { sessionID: "x" } } }, owner("m3", "And a bench")];
  await w.use({ requests: [{ text: "Shed", words: "Build a shed" }, { text: "Bench" }] });
  assert.deepEqual((await w.all()).map(({ request, requestID }) => [request, requestID]).sort(), [["Bench", "m3"], ["Shed", "m1"]]);
});

test("nothing is done without proof, and a ledger not with open steps", async () => {
  const w = await world(), id = await w.ask({ text: "Shed" });
  await assert.rejects(w.use({ requests: [{ id, state: "done" }] }), /proof/);
  for (const proof of ["PR 12 is a draft", "Built, not merged yet", "The tests are running"]) await assert.rejects(w.use({ requests: [{ id, state: "done", proof }] }), /isn't done yet/, proof);
  const { output } = await w.use({ ledgers: [{ text: "Open day", steps: [{ text: "Banner" }] }] });
  await assert.rejects(w.use({ ledgers: [{ id: output.items[0].id, state: "done", outcome: "It took place" }] }), /open steps: 1. Banner/);
});

test("one wrong line doesn't lose the others", async () => {
  const w = await world(), { content } = await w.use({ requests: [{ text: "Shed" }, { text: "Paint", state: "waiting" }, { id: "nope", state: "dropped" }] });
  assert.match(content, /Shed[\s\S]*Not saved.*Paint[\s\S]*Not saved.*nope/);
  assert.equal((await w.all()).length, 1);
});

test("an archived ledger keeps everything, is found again and can be reopened", async () => {
  const w = await world();
  const { output: { items: [{ id }] } } = await w.use({ ledgers: [{ text: "Open day", goal: "Guests in May", steps: [{ text: "Print the banner" }], notes: [{ text: "Blue banner", why: "the owner likes blue" }] }] });
  await w.use({ ledgers: [{ id, steps: [{ step: 1, state: "done", checked: "Looked at the print, colors are right" }], state: "done", outcome: "80 guests came on May 8" }] });
  assert.equal(w.entries.get("main"), undefined);
  assert.deepEqual((await w.ledger.all()).ledgers, []);
  assert.match((await w.use({})).content, /Archived lately:\n.*Open day.*80 guests/);
  assert.match((await w.use({ find: "which banner color" })).content, /Open day[\s\S]*Blue banner, because the owner likes blue/);
  assert.match((await w.use({ read: id })).content, /Looked at the print/);
  await w.use({ ledgers: [{ id, state: "open", steps: [{ text: "Thank the guests" }] }] });
  assert.equal([...w.stored.keys()].filter((key) => key.includes(id)).length, 1);
  assert.match((await w.use({})).content, /1 of 2 steps done[\s\S]*Thank the guests/);
});

test("a changed goal or decision marks the steps to look at again, until they are", async () => {
  const w = await world();
  await w.use({ goals: [{ text: "Members by May", horizon: "long" }, { text: "Page up this week", horizon: "short" }] });
  const { output: { items: [{ id }] } } = await w.use({ ledgers: [{ text: "Sign-up", goals: [1], steps: [{ text: "Form" }, { text: "Mail" }, { text: "Poster" }], notes: [{ text: "Paper form", why: "older members", goals: [1], steps: [1] }, { text: "Send by mail", why: "cheap", steps: [2] }] }] });
  const { content } = await w.use({ goals: [{ goal: 1, text: "Members by March" }] });
  assert.match(content, /Look at its open steps again, goal 1 changed[\s\S]*1\. \[to do\] Form\. Look at it again, goal 1 changed/);
  assert.doesNotMatch(content, /Poster\. Look/);
  const next = await w.use({ ledgers: [{ id, reviewed: true, steps: [{ step: 1 }], notes: [{ note: 2, settled: true }] }] });
  assert.doesNotMatch(next.content, /goal 1 changed/);
  assert.match(next.content, /Mail\. Look at it again, decision 2 changed/);
  await assert.rejects(w.use({ ledgers: [{ text: "Other", goals: [7] }] }), /no goal 7/);
});

test("what waits names the reply that asked, keeps its time when reworded, and starts again after an answer", async () => {
  const w = await world(), id = await w.ask({ text: "Paint", state: "waiting", ask: "Pick a color" });
  w.messages.main = [call(TOOL, {}, { output: { items: [{ id }] } }), reply("r1", "Which color?")];
  await w.hooks["experimental.idle"]({ sessionID: "main" });
  const [first] = await w.all();
  assert.deepEqual([first.text, first.messageID], ["Pick a color", "r1"]);
  const key = [...w.stored.keys()].find((one) => one.includes(id));
  w.stored.set(key, { ...w.stored.get(key), at: 5 });
  await w.use({ requests: [{ id, ask: "Pick a blue" }] });
  assert.deepEqual((await w.all()).map(({ text, at, messageID }) => [text, at, messageID]), [["Pick a blue", 5, "r1"]]);
  await w.use({ requests: [{ id, state: "open" }] });
  await w.use({ requests: [{ id, state: "waiting", ask: "Look at the wall" }] });
  const [again] = await w.all();
  assert.ok(again.at > 5 && !("messageID" in again));
});

test("projects are told apart by their folder, and tasks have no ledger", async () => {
  const w = await world({ main: garden, other: kitchen, next: garden, task: { parentID: "main", location: { directory: garden } } });
  await w.ask({ text: "Shed" });
  for (const id of ["other", "next", "task"]) await w.hooks.prompt({ sessionID: id });
  assert.deepEqual([...w.entries.keys()], ["next"]);
  await assert.rejects(w.use({ requests: [{ text: "Mine" }] }, "task"), /main conversation/);
  for (const name of ["context", "compaction", "generate"]) {
    const event = (sessionID) => ({ sessionID, tools: { [TOOL]: {}, read: {} } }), main = event("main"), child = event("task");
    await w.hooks[name](main), await w.hooks[name](child);
    assert.deepEqual([Object.keys(main.tools), Object.keys(child.tools)], [[TOOL, "read"], ["read"]]);
  }
});

test("changes made at the same time are all kept", async () => {
  const w = await world({ a: garden, b: garden });
  await Promise.all([1, 2, 3, 4, 5].map((n) => w.use({ goals: [{ text: `Goal ${n}` }], requests: [{ text: `Bed ${n}` }] }, n % 2 ? "a" : "b")));
  assert.equal((await w.all()).length, 5);
  assert.equal([...w.stored].find(([key]) => key.startsWith("goals:"))[1].length, 5);
});

test("only new or changed waiting lines return, but a checkpoint or card answer restores them", async () => {
  const w = await world();
  const id = await w.ask({ text: "Paint", state: "waiting", ask: "Pick a color" });
  const history = w.messages.main = [];
  async function start() {
    await w.hooks.prompt({ sessionID: "main", metadata: { "unbound.owner": true } });
    return w.ledger.start("main");
  }
  const first = await start();
  assert.deepEqual(await start(), first, "retry an unadmitted note");
  history.push({ type: "synthetic", ...first }, idle);
  assert.equal(await start(), undefined);
  history.push({ type: "compaction", status: "failed" });
  assert.equal(await start(), undefined);
  await w.ask({ text: "Bench", state: "waiting", ask: "Pick a wood" });
  const next = await start();
  assert.match(next.text, /Pick a wood/);
  assert.doesNotMatch(next.text, /Pick a color/);
  history.push({ type: "synthetic", ...next });
  assert.equal(await start(), undefined);
  await w.use({ requests: [{ id, state: "waiting", ask: "Pick a blue" }] });
  const changed = await start();
  assert.match(changed.text, /Pick a blue/);
  assert.doesNotMatch(changed.text, /Pick a wood/);
  history.push({ type: "synthetic", ...changed }, { type: "compaction", status: "completed" });
  const refreshed = await start();
  for (const item of ["Pick a wood", "Pick a blue"]) assert.ok(refreshed.text.includes(item));
  history.push({ type: "synthetic", ...refreshed }, { type: "synthetic", metadata: { source: "unbound-reaction", "unbound.reaction": { answer: true } } });
  assert.equal((await w.ledger.start("main")).text, refreshed.text);
});

test("at the start of a turn, what waits comes up when the owner writes, and an ended task once", async () => {
  const w = await world({ main: garden, w1: task({ time: { busy: 5, idle: 2 } }) });
  await w.ask({ text: "Paint", state: "waiting", ask: "Pick a color" });
  await w.ask({ text: "Bench", task: "w1" });
  await w.hooks.prompt({ sessionID: "main", metadata: { sessionOrigin: { sessionID: "x" } } });
  // The task shows no progress since the seventies.
  assert.match((await w.ledger.start("main")).text, /no progress for/);
  assert.equal(await w.ledger.start("main"), undefined);
  await w.hooks.prompt({ sessionID: "main", metadata: { "unbound.owner": true } });
  assert.match((await w.ledger.start("main")).text, /Needs: Pick a color/);
  w.sessions.w1 = task({ time: { busy: 5, idle: 6 } });
  assert.match((await w.ledger.start("main")).text, /These tasks have ended:\n.*Bench/);
  assert.equal(await w.ledger.start("main"), undefined);
});

test("the end of a turn asks once for what is missing, and never twice in a row", async () => {
  const w = await world({ main: garden, w1: task(), w2: task() }), long = "Build the sign-up page, get prices for the shed, and ask me about the logo once you have two drafts.";
  w.messages.main = [owner("m1", long), call("subagent", { agent: "general", description: "Shed prices" }, { metadata: { sessionID: "w1" } }), call("subagent", { agent: "explore", description: "Look" }, { metadata: { sessionID: "w2" } }), reply("r1", "On it.")];
  assert.equal(await w.ledger.stop("main"), true);
  assert.match(w.sent[0].text, /"Shed prices" \(w1\)/);
  assert.doesNotMatch(w.sent[0].text, /w2/);
  // Its own turn may not ask again, whatever it did.
  w.messages.main.push({ type: "synthetic", id: "s", metadata: w.sent[0].metadata }, reply("r2", "<quiet>Done.</quiet>"));
  assert.equal(await w.ledger.stop("main"), false);
  // Nor a later turn about the same.
  w.messages.main.push(idle, owner("m2", "Thanks!"), reply("r3", "Sure."));
  assert.equal(await w.ledger.stop("main"), false);
  assert.deepEqual((await w.ledger.counts()).map(({ model, turns, asked, kinds }) => [model, turns, asked, kinds]).at(-1), ["p/m", 2, 1, { task: 1 }]);
});

test("a turn that kept the ledger isn't asked, nor one with a small question", async () => {
  const w = await world({ main: garden, w1: task({ time: { busy: 5, idle: 2, updated: Date.now() } }) });
  w.messages.main = [owner("m1", "How many beds are there?"), reply("r1", "14.")];
  assert.equal(await w.ledger.stop("main"), false);
  await w.use({ ledgers: [{ text: "Shed", steps: [{ text: "Prices", task: "w1" }] }] });
  w.messages.main = [owner("m2", "Get me prices for the shed, compare the three best ones, and then tell me what you would take and why."), call("subagent", { agent: "general" }, { metadata: { sessionID: "w1" } }), call(TOOL), reply("r2", "On it.")];
  assert.equal(await w.ledger.stop("main"), false);
});

test("an answered question, an unchecked result and a finished ledger are asked for", async () => {
  const w = await world({ main: garden, w1: task() });
  await w.use({ ledgers: [{ text: "Shed", steps: [{ text: "Prices", task: "w1" }] }, { text: "Bench", steps: [{ text: "Buy", state: "done", checked: "Saw it" }] }] });
  w.messages.main = [call("question"), reply("r1", "Good.")];
  await w.ledger.stop("main");
  assert.match(w.sent[0].text, /answered a question[\s\S]*Prices: its task has ended[\s\S]*"Bench": every step is done/);
});

test("without an app that hides quiet lines, the check only counts", async () => {
  const w = await world(undefined, { quiet: false });
  w.messages.main = [owner("m1", "Build the sign-up page, get prices for the shed, and ask me about the logo once you have two drafts."), call("subagent", { agent: "general", description: "Prices" }, { metadata: { sessionID: "w1" } }), reply("r1", "On it.")];
  assert.equal(await w.ledger.stop("main"), false);
  assert.equal(w.sent.length, 0);
  assert.equal((await w.ledger.counts())[0].asked, 1);
});

test("a look ahead is offered once for each conversation, and not for a folder that is gone", async () => {
  const w = await world({ main: garden, old: join(root, "gone") }), due = new Date(Date.now() + DAY).toISOString().slice(0, 10);
  for (const id of ["main", "old"]) await w.use({ ledgers: [{ text: "Open day", due, steps: [{ text: "Banner", due }] }] }, id);
  const found = await w.ledger.ahead();
  assert.deepEqual(found.map(({ sessionID, keys }) => [sessionID, keys.length]), [["main", 2]]);
  await w.ledger.markAhead(found[0]);
  assert.deepEqual(await w.ledger.ahead(), []);
  assert.equal(await w.ledger.start("main"), undefined);
});

test("a long list stays small", () => {
  const steps = Array.from({ length: 60 }, (_, n) => ({ step: n + 1, state: "running", text: "x".repeat(100) }));
  const items = [...Array.from({ length: 45 }, (_, n) => ({ kind: "request", id: `R${n}`, text: `Bed ${n}`, state: "open", asked: n })), ...["La", "Lb"].map((id) => ({ kind: "ledger", id, text: id, state: "open", asked: 0, steps: steps.slice(0, 30), notes: [] }))];
  const text = listText(items);
  assert.match(text, /and 5 more/);
  assert.match(text, /Read its plan with `read`/);
  assert.ok(text.length < 9000, String(text.length));
  assert.equal(listText([]), undefined);
});

test("the app gets the ledgers in the owner's words", async () => {
  const told = [], w = await world({ main: garden, w1: task({ time: { busy: 3, idle: 2 } }) }, { changed: (directory) => told.push(directory) });
  await w.use({
    goals: [{ text: "Garden open in May", due: "2099-05-01" }, { text: "Gone", state: "dropped" }],
    ledgers: [{ text: "Shed", goal: "A dry shed", goals: [1], notes: [{ text: "Cedar", why: "It lasts", goals: [1] }, { kind: "risk", text: "Rain", why: "Rent a tent" }], steps: [
      { text: "Prices", task: "w1" }, { text: "Skipped", state: "dropped" }, { text: "Ordered", milestone: true, state: "waiting", waits: "the shop" },
      { text: "Pick a blue", state: "waiting", waits: "your choice of blue", owner: true }, { text: "Painted", milestone: true }, { text: "Party" },
    ] }],
    requests: [{ text: "Bench", state: "waiting", ask: "Pick a wood" }, { text: "Build a shed", ledger: "Shed" }],
  });
  await w.use({ ledgers: [{ text: "Fence", state: "dropped", outcome: "The owner called it off" }] });
  const { goals, ledgers: [shed], requests, archive, archived } = await w.ledger.view(garden);
  assert.deepEqual(goals, [{ id: 1, title: "Garden open in May", horizon: "long", state: "open", due: "2099-05-01" }]);
  assert.deepEqual(shed.milestones.map(({ title, state, reason, steps }) => [title, state, reason, steps.map((step) => [step.title, step.state, step.reason])]), [
    ["Ordered", "now", "the shop", [["Prices", "working", undefined]]], ["Painted", "ahead", undefined, [["Pick a blue", "owner", "your choice of blue"]]], [undefined, "ahead", undefined, [["Party", "open", undefined]]],
  ]);
  assert.equal(shed.milestones[0].steps[0].sessionID, "w1");
  assert.deepEqual([shed.decisions[0].why, shed.risks[0].plan], ["It lasts", "Rent a tent"]);
  assert.deepEqual(requests.map(({ title, state, reason }) => [title, state, reason]), [["Bench", "owner", "Pick a wood"]]);
  assert.deepEqual([archived, archive[0].title, archive[0].outcome], [1, "Fence", "The owner called it off"]);
  assert.deepEqual(told, [garden, garden]);
  // What only the owner can move on is with the other things that wait for them.
  assert.deepEqual((await w.all()).filter(({ state }) => state === "waiting").map(({ text }) => text), ["Pick a wood", "your choice of blue"]);
});

test("what the owner settles crosses out the sentence that asked", async () => {
  const w = await world(undefined, { marks: true });
  const { output } = await w.use({ ledgers: [{ text: "Shed", steps: [{ text: "Roof", state: "waiting", waits: "your choice of roof", owner: true }] }], requests: [{ text: "Paint", state: "waiting", ask: "Pick a blue" }] });
  w.messages.main = [call(TOOL, {}, { output }), reply("a1", "All good so far. Which blue do you want? And which roof is your choice?")];
  await w.hooks["experimental.idle"]({ sessionID: "main" });
  const [shed, paint] = output.items.map(({ id }) => id);
  const { metadata } = await w.use({ ledgers: [{ id: shed, steps: [{ step: 1, state: "todo" }] }], requests: [{ id: paint, state: "open" }] });
  assert.deepEqual(metadata["unbound.update"], [
    { messageID: "a1", words: "And which roof is your choice?", all: false, now: "Settled.", by: shed }, { messageID: "a1", words: "Which blue do you want?", all: false, now: "Settled.", by: paint },
  ]);
  assert.equal((await w.use({ requests: [{ id: paint, text: "Paint it" }] })).metadata, undefined);
});

test("a promised reminder comes up on its day, once", async () => {
  const w = await world(), day = (days) => new Date(Date.now() + days * DAY).toISOString().slice(0, 10);
  const seen = async (days) => {
    process.env.UNBOUND_LEDGER_DAYS = days;
    try {
      const found = await w.ledger.ahead();
      for (const one of found) await w.ledger.markAhead(one);
      return found.map(({ text }) => /It (is|was) due[^.]*/.exec(text)[0]);
    } finally { delete process.env.UNBOUND_LEDGER_DAYS; }
  };
  await w.ask({ text: "Remind them to call the tuner", state: "promised", due: day(8) });
  assert.deepEqual([await seen(6), await seen(8), await seen(8)], [[], ["It is due today"], []]);
  assert.equal((await seen(9)).length, 1);
});

test("the answer to a change says what to think of next", async () => {
  const w = await world();
  const { content, output } = await w.use({ goals: [{ text: "Members by May" }], ledgers: [{ text: "Permit", steps: [{ text: "Signature", state: "waiting", waits: "your signature", owner: true }], notes: [{ text: "Paper form", why: "older members" }, { text: "Send by mail", why: "cheap", goals: [1] }] }] });
  assert.match(content, /Decision 1 of "Permit" names no goal/);
  const [{ id }] = output.items, next = await w.use({ ledgers: [{ id, steps: [{ step: 1, state: "done", checked: "The owner said it is signed and sent" }] }] });
  assert.match(next.content, /"Signature" is over\. .*which call of yours did it.*Did it start something that comes back later/);
  assert.doesNotMatch(next.content, /names no goal/);
  assert.match((await w.use({ ledgers: [{ id, steps: [{ step: 1, state: "done", checked: "The owner posted it this morning" }] }] })).content, /Did it start something/);
  assert.doesNotMatch((await w.use({ ledgers: [{ id, steps: [{ text: "Answer", state: "waiting", waits: "the office" }] }] })).content, /is over|names no goal/);
});

test("a new plan is looked over once, and a request that waited may have started something too", async () => {
  const w = await world();
  const steps = [{ text: "Form" }, { text: "Signature", waits: "your signature", owner: true }, { text: "Send" }];
  const { content, output } = await w.use({ ledgers: [{ text: "Permit", steps }], requests: [{ text: "Sign the contract", state: "waiting", ask: "Sign it" }] });
  assert.match(content, /Look the plan of "Permit" over once/);
  const [ledger, request] = output.items;
  assert.doesNotMatch((await w.use({ ledgers: [{ id: ledger.id, steps: [{ text: "Archive" }] }] })).content, /over once/);
  assert.match((await w.use({ requests: [{ id: request.id, state: "done", proof: "They said it is sent" }] })).content, /"Sign the contract" is over/);
});

test("a late decision asks for all finished results, and a finished ledger for its goals", async () => {
  const w = await world();
  const { output } = await w.use({ goals: [{ text: "Open in May" }], ledgers: [{ text: "Rooms", goals: [1], steps: [{ text: "Signs", state: "done", checked: "Read all five signs" }], notes: [{ text: "Blue signs", why: "easy to read", goals: [1] }] }] });
  const [{ id }] = output.items;
  const late = await w.use({ ledgers: [{ id, notes: [{ text: "The archive stays closed", why: "the inspector", goals: [1] }] }] });
  assert.match(late.content, /Decision 2 of "Rooms" came after some results/);
  const over = await w.use({ ledgers: [{ id, state: "done", outcome: "Open, the owner said so", steps: [{ step: 1, checked: "They hang" }] }] });
  assert.match(over.content, /it served goal 1 \(Open in May\)/);
  assert.doesNotMatch(over.content, /Did it start something/);
});

test("on its date, a ledger with something left for later is still asked to end", async () => {
  const w = await world();
  const { output } = await w.use({ ledgers: [{ text: "Opening", due: "2020-01-31", steps: [{ text: "Open the doors" }, { text: "Spanish signs" }] }, { text: "Later", due: "2999-01-31", steps: [{ text: "Paint" }, { text: "Dry" }] }] });
  const done = (id) => w.use({ ledgers: [{ id, steps: [{ step: 1, state: "done", checked: "The owner said so" }] }] });
  assert.match((await done(output.items[0].id)).content, /The date of "Opening" has come/);
  assert.doesNotMatch((await done(output.items[1].id)).content, /has come/);
});

test("a promised request follows its own native schedule and is brought up only once", async () => {
  const w = await world({ main: garden }, { check: false });
  const schedule = (id, status, sessionID = "main") => ({ id, status, sessionID, trigger: { type: "at" }, action: { type: "prompt" } });
  const matched = "aut_matched", unrelated = "aut_other";
  w.schedules.push(schedule(matched, "active"), schedule(unrelated, "active"));
  const text = "Deliver the comparison";
  const id = await w.ask({ text, state: "promised", automationID: matched });
  const stop = () => w.finish.coordinator({ sessionID: "main", messages: [], steps: [], listed: -1, waits: true });
  assert.equal(await stop(), false);
  w.schedules[0] = schedule(matched, "done", "another-conversation");
  assert.equal(await stop(), false, "another conversation's timer does not prove expiry");
  await assert.rejects(w.ask({ text: "Cross-conversation link", state: "promised", automationID: matched }), /in this conversation/);
  w.schedules[0] = { ...schedule(matched, "done"), running: true };
  assert.equal(await stop(), false, "the terminal schedule still has an execution running");
  w.schedules[0] = schedule(matched, "done");
  assert.equal(await stop(), true);
  assert.match(w.sent[0].text, /- Deliver the comparison/);
  await w.use({ requests: [{ id, text }] });
  assert.equal(await stop(), false, "even a later idle with the note out of context cannot repeat it");
  assert.equal((await w.all()).find((item) => item.id === id).state, "promised");
  assert.equal(w.sent.length, 1);
});

test("an overdue unlinked promise stays actionable despite an unrelated timer", async () => {
  const w = await world({ main: garden }, { check: false });
  w.schedules.push({ id: "aut_other", status: "active", sessionID: "main", action: { type: "prompt" } });
  const yesterday = new Date(Date.now() - 2 * DAY).toISOString().slice(0, 10);
  const tomorrow = new Date(Date.now() + 2 * DAY).toISOString().slice(0, 10);
  await w.use({ requests: [
    { text: "Review the comparison", state: "promised", due: yesterday },
    { text: "Next week", state: "promised", due: tomorrow },
    { text: "Ask before publishing", state: "waiting", ask: "May it ship?", due: yesterday },
  ] });
  const [ahead] = await w.ledger.ahead();
  await w.ledger.markAhead({ directory: garden, keys: ahead.keys });
  const stop = () => w.finish.coordinator({ sessionID: "main", messages: [], steps: [], listed: -1, waits: false });
  assert.equal(await stop(), true);
  assert.match(w.sent[0].text, /- Review the comparison/);
  assert.doesNotMatch(w.sent[0].text, /Next week|Ask before publishing/);
  assert.equal(await stop(), false);
});
const dispatched = (id, description = "Read the manifest") =>
  call("subagent", { agent: "general", description }, { metadata: { sessionID: id } });

test("a partially saved ledger call leaves the unsaved child untracked and warns once", async () => {
  const w = await world({ main: garden, ses_unbound: task() });
  const { output: { items: [plan] } } = await w.use({ ledgers: [{ text: "Check shipment", steps: [{ text: "Read the manifest" }] }] });
  const input = {
    ledgers: [{ id: plan.id, steps: [{ step: 999, task: "ses_unbound" }] }],
    requests: [{ text: "Keep the dock address handy" }],
  };
  const result = await w.use(input);
  assert.match(result.content, /Not saved\. There is no step 999/);
  assert.deepEqual(result.output.items.map(({ text }) => text), ["Keep the dock address handy"]);
  assert.equal((await w.ledger.view(garden)).ledgers[0].milestones[0].steps[0].sessionID, undefined);
  w.messages.main = [dispatched("ses_unbound"),
    call(TOOL, input, { output: result.output, content: [{ type: "text", text: result.content }] }), reply("r-partial", "I started a check.")];
  assert.equal(await w.ledger.stop("main"), true);
  assert.match(w.sent[0].text, /"Read the manifest" \(ses_unbound\)/);
  assert.equal(await w.ledger.stop("main"), false);
  w.messages.main.push({ type: "synthetic", id: "m-check", metadata: w.sent[0].metadata }, reply("r-checked", "No other changes."));
  assert.equal(await w.ledger.stop("main"), false);
  assert.equal(w.sent.length, 1);
});

test("a completed ledger call can mention one child and bind another without hiding the gap", async () => {
  const w = await world({ main: garden, ses_unbound: task(), ses_bound: task() });
  const input = { requests: [
    { text: "Copy the receipt from the sibling", task: "ses_bound" },
    { text: "Investigate reference ses_unbound in documentation" },
  ] };
  const result = await w.use(input);
  w.messages.main = [dispatched("ses_unbound"), dispatched("ses_bound", "Copy the receipt"),
    call(TOOL, input, { output: result.output, content: [{ type: "text", text: result.content }] }), reply("r-siblings", "Both checks started.")];
  assert.equal(await w.ledger.stop("main"), true);
  assert.match(w.sent[0].text, /\(ses_unbound\)/);
  assert.doesNotMatch(w.sent[0].text, /\(ses_bound\)/);
});

test("a failed ledger call mentioning the child does not satisfy its binding", async () => {
  const w = await world({ main: garden, ses_unbound: task() });
  const { output: { items: [plan] } } = await w.use({ ledgers: [{ text: "Check shipment", steps: [{ text: "Read the manifest" }] }] });
  const input = { ledgers: [{ id: plan.id, steps: [{ step: 999, task: "ses_unbound" }] }] };
  await assert.rejects(w.use(input), /no step 999/);
  w.messages.main = [dispatched("ses_unbound"), call(TOOL, input, { status: "error" }), reply("r-failed", "The check started.")];
  assert.equal(await w.ledger.stop("main"), true);
  assert.match(w.sent[0].text, /\(ses_unbound\)/);
});

test("an exact durable step link suppresses the gap even without its tool call in context", async () => {
  const w = await world({ main: garden, ses_bound: task({ time: { busy: 5, idle: 2 } }) });
  await w.use({ ledgers: [{ text: "Check shipment", steps: [{ text: "Read the manifest", task: "ses_bound" }] }] });
  assert.equal((await w.ledger.view(garden)).ledgers[0].milestones[0].steps[0].sessionID, "ses_bound");
  w.messages.main = [dispatched("ses_bound"), reply("r-bound", "The check started.")];
  assert.equal(await w.ledger.stop("main"), false);
  assert.deepEqual(w.sent, []);
});

test("a step finished and archived in the turn still accounts for its child", async () => {
  const w = await world({ main: garden, ses_bound: task() });
  const { output: { items: [plan] } } = await w.use({ ledgers: [{
    text: "Check shipment", steps: [{ text: "Read the manifest", task: "ses_bound" }],
  }] });
  w.messages.main = [dispatched("ses_bound")];
  await w.use({ ledgers: [{ id: plan.id, state: "done", outcome: "All boxes are listed", steps: [{ step: 1, state: "done", checked: "Read the manifest" }] }] });
  assert.match((await w.use({ read: plan.id })).content, /archived, done/);
  assert.deepEqual((await w.ledger.view(garden)).ledgers, []);
  assert.ok([...w.stored].some(([key, item]) => key.startsWith("archive:") && item.id === plan.id && item.steps[0].task === "ses_bound"));
  w.messages.main.push(reply("r-archived", "The check finished and its result is in the archive."));
  assert.equal(await w.ledger.stop("main"), false);
  assert.deepEqual(w.sent, []);
});

const nativeLedger = (value) => `<context key="${SOURCE}">\n${value}\n</context>`;
const nativeWorkerReturn = (id = "worker", state = "completed") => ({
  id: `report-${id}`, type: "synthetic", metadata: { source: "subagent", childID: id, state },
});
const recovery = { id: "return-recovery", type: "synthetic", metadata: { source: "unbound-updates", "unbound.ledgerReturn": true } };

function modelRequest(w, outcome = nativeWorkerReturn(), options = {}) {
  const ownerInstructions = '<context key="owner">\nKeep maintenance read-only.\n</context>';
  const prior = w.entries.get("main") && nativeLedger(w.entries.get("main"));
  const value = [ownerInstructions, prior].filter(Boolean).join("\n\n");
  return {
    sessionID: "main", system: [{ type: "text", text: value }], options,
    messages: [{ id: outcome.id, role: "user", content: [{ type: "text", text: "Native return" }], metadata: outcome.metadata }],
  };
}

const modelText = ({ system, messages }) => [...system.map(({ text }) => text), ...messages.flatMap(({ content }) => content.map(({ text }) => text))].join("\n");

test("a return refreshes only the tail, which survives tools, the next prompt, and compaction", async () => {
  const w = await world({ main: garden, other: garden, worker: task() });
  await w.ask({ text: "Original job" });
  await w.hooks.prompt({ sessionID: "main" });
  const original = nativeLedger(w.entries.get("main"));
  await w.use({ requests: [{ text: "New job" }] }, "other");
  const returned = nativeWorkerReturn();
  w.messages.main = [idle, returned];
  const base = modelRequest(w, returned, { claudeCodeInstructions: original });
  base.messages.unshift({ role: "system", content: [{ type: "text", text: original }] });
  const request = structuredClone(base);
  await w.hooks.context(request);
  assert.deepEqual(request.system, base.system);
  assert.deepEqual(request.options, base.options);
  assert.deepEqual(request.messages.slice(0, base.messages.length), base.messages);
  assert.match(request.messages.at(-1).content[0].text, /supersedes[\s\S]*New job/);
  const tools = [{ role: "assistant", id: "use", content: [] }, { role: "tool", content: [] }];
  base.messages.push(...tools);
  const step = structuredClone(base);
  await w.hooks.context(step);
  assert.deepEqual(step.messages, [...request.messages, ...tools]);
  await w.use({ requests: [{ text: "Third job" }] }, "other");
  const changed = structuredClone(base);
  await w.hooks.context(changed);
  assert.deepEqual(changed.messages.slice(0, step.messages.length), step.messages);
  assert.match(changed.messages.at(-1).content[0].text, /Third job/);
  const next = { role: "user", id: "next", content: [{ type: "text", text: "Next" }] };
  w.messages.main.push(idle, owner(next.id, "Next"));
  base.messages.push(next);
  for (const hook of ["context", "compaction", "generate"]) {
    const replay = structuredClone(base);
    await w.hooks[hook](replay);
    assert.deepEqual(replay, { ...base, messages: [...changed.messages, next] });
  }
  assert.deepEqual(w.sent, []);
});

test("a retry that cannot read the boundary keeps the snapshot and appends a warning", async () => {
  const w = await world({ main: garden, worker: task() });
  await w.ask({ text: "Updated job" });
  w.messages.main = [idle, nativeWorkerReturn()];
  const first = modelRequest(w);
  await w.hooks.context(first);
  assert.match(modelText(first), /Updated job/);
  w.breakContext();
  const retry = modelRequest(w);
  await w.hooks.context(retry);
  assert.deepEqual(retry.messages.slice(0, first.messages.length), first.messages);
  assert.match(retry.messages.at(-1).content[0].text, /current project ledger is unavailable/);
  const replay = modelRequest(w);
  delete replay.messages[0].metadata;
  await w.hooks.compaction(replay);
  assert.deepEqual(replay.messages.slice(1), retry.messages.slice(1));
});

test("an assigned worker stopping and restarting does not resend the ledger or hide its return", async () => {
  const id = "ses_returning";
  const w = await world({ main: garden, [id]: task({ time: { busy: 2, idle: 1 } }) });
  await w.ask({ text: "Independent request", task: id });
  await w.hooks.prompt({ sessionID: "main" });
  const original = w.entries.get("main");
  for (const [busy, stopped] of [[2, 3], [4, 3]]) {
    w.sessions[id] = task({ time: { busy, idle: stopped } });
    const returned = nativeWorkerReturn(id);
    w.messages.main = [idle, returned];
    const request = modelRequest(w, returned);
    if (busy > stopped) request.messages.unshift({ role: "system", content: [{ type: "text", text: nativeLedger(original + " ended, not checked yet") }] });
    const before = structuredClone(request);
    await w.hooks.context(request);
    assert.deepEqual(request, before);
    await w.hooks.prompt({ sessionID: "main" });
    assert.equal(w.entries.get("main"), original);
    if (busy < stopped) {
      assert.match((await w.ledger.start("main")).text, /These tasks have ended/);
      assert.match((await w.use({})).content, /ended, not checked yet/);
    }
  }
});

test("successive returns show only changed lines, including removals and changes back", async () => {
  const w = await world({ main: garden, other: garden });
  const keep = await w.ask({ text: "Keep unchanged" });
  const edit = await w.ask({ text: "Original wording" });
  const remove = await w.ask({ text: "Cancel me" });
  await w.hooks.prompt({ sessionID: "main" });
  const messages = [];
  const project = async (n) => {
    const result = nativeWorkerReturn(`task${n}`);
    w.messages.main = [idle, result];
    const request = modelRequest(w, result);
    messages.push(...request.messages);
    request.messages = structuredClone(messages);
    await w.hooks.context(request);
    return request.messages.filter(({ role }) => role === "system").map(({ content }) => content[0].text);
  };
  await w.use({ requests: [{ id: edit, text: "Updated wording" }, { id: remove, state: "dropped", proof: "Cancelled" }] }, "other");
  const [first] = await project(1);
  assert.match(first, /supersedes[\s\S]*Updated wording/);
  assert.match(first, new RegExp(remove));
  assert.doesNotMatch(first, new RegExp(`${keep}|Cancel me|Original wording`));
  assert.deepEqual(await project(2), [first], "no second patch for the same value");
  await w.use({ requests: [{ id: edit, text: "Original wording" }] }, "other");
  const [replayed, second] = await project(3);
  assert.equal(replayed, first);
  assert.match(second, /Original wording/);
  assert.doesNotMatch(second, new RegExp(`${keep}|${remove}`));
  assert.deepEqual(await project(4), [first, second]);
});

test("the next prompt does not resend a change already seen on a return", async () => {
  const w = await world({ main: garden, other: garden });
  const id = await w.ask({ text: "Begin work" });
  await w.ask({ text: "Stable instruction" });
  await w.hooks.prompt({ sessionID: "main" });
  const baseline = w.entries.get("main");
  await w.use({ requests: [{ id, text: "Changed work" }] }, "other");
  const returned = nativeWorkerReturn();
  w.messages.main = [idle, returned];
  const base = modelRequest(w, returned);
  const back = structuredClone(base);
  await w.hooks.context(back);
  const next = owner("later", "Continue");
  await w.hooks.prompt({ sessionID: "main", messageID: next.id, prompt: { text: next.text } });
  assert.equal(w.entries.get("main"), baseline);
  w.messages.main.push(idle, next);
  const user = { role: "user", id: next.id, content: [{ type: "text", text: next.text }] };
  base.messages.push(user);
  const same = structuredClone(base);
  await w.hooks.context(same);
  assert.deepEqual(same.messages, [...back.messages, user]);
  await w.use({ requests: [{ id, text: "Last change" }] }, "other");
  const again = owner("again", "Check");
  await w.hooks.prompt({ sessionID: "main", messageID: again.id, prompt: { text: again.text } });
  w.messages.main.push(idle, again);
  base.messages.push({ ...user, id: again.id });
  await w.hooks.context(base);
  assert.match(base.messages.at(-1).content[0].text, /Last change/);
  assert.doesNotMatch(base.messages.at(-1).content[0].text, /Stable instruction/);
});

test("the first wake after compaction restores the ledger even when it changed back to the original entry", async () => {
  const w = await world({ main: garden, other: garden });
  const id = await w.ask({ text: "Current wording" });
  await w.hooks.prompt({ sessionID: "main" });
  await w.use({ requests: [{ id, text: "Intermediate wording" }] }, "other");
  const returned = nativeWorkerReturn();
  w.messages.main = [idle, returned];
  const first = modelRequest(w, returned);
  await w.hooks.context(first);
  assert.match(modelText(first), /Intermediate wording/);
  await w.use({ requests: [{ id, text: "Current wording" }] }, "other");
  const wake = { type: "synthetic", id: "wake", metadata: { source: "automation" } };
  w.messages.main = [{ type: "compaction", id: "summary", status: "completed" }, idle, wake];
  const base = modelRequest(w, wake);
  base.messages.unshift({ role: "user", id: "summary", content: [{ type: "text", text: "Summary of intermediate wording" }] });
  const request = structuredClone(base);
  await w.hooks.context(request);
  assert.match(request.messages.at(-1).content[0].text, /supersedes[\s\S]*Current wording/);
  await w.hooks.context(base);
  assert.deepEqual(base, request);
});

test("a plan change identifies the exact ledger and step even when two plans share a step number", async () => {
  const w = await world({ main: garden, other: garden });
  const { output: { items: [a, b] } } = await w.use({ ledgers: [
    { text: "First plan", steps: [{ text: "Step one" }, { text: "Stable step" }] },
    { text: "Second plan", steps: [{ text: "Step one" }] },
  ] });
  await w.hooks.prompt({ sessionID: "main" });
  await w.use({ ledgers: [{ id: a.id, steps: [{ step: 1, text: "New wording" }] }] }, "other");
  const returned = nativeWorkerReturn();
  w.messages.main = [idle, returned];
  const request = modelRequest(w, returned);
  await w.hooks.context(request);
  const change = request.messages.at(-1).content[0].text;
  assert.match(change, new RegExp(`${a.id}.*1.*New wording`));
  assert.doesNotMatch(change, new RegExp(`${b.id}|Stable step|First plan`));
});

test("a worker return supersedes the old plan with the latest one, without dispatching a turn", async () => {
  const w = await world({
    main: garden, other: garden, worker: task({ time: { busy: 2, idle: 1 } }),
    writer: task({ time: { busy: 3, idle: 1 } }), unconfirmed: task({ time: {}, outcome: undefined }),
  });
  const { output: { items: [{ id }] } } = await w.use({ ledgers: [{ text: "Release", steps: [
    { text: "Check Studio availability", task: "worker" },
    { text: "An existing writer", task: "writer" },
    { text: "Studio validation", waits: "Studio capacity" },
    { text: "Deploy after validation", needs: [3] },
    { text: "Owner decision", waits: "approval", owner: true },
    { text: "Reopened writer stage", task: "writer", state: "todo" },
    { text: "Unconfirmed handoff", task: "unconfirmed", state: "todo" },
  ] }] });
  await w.hooks.prompt({ sessionID: "main" });
  const stale = w.entries.get("main");
  await w.use({ ledgers: [{ id, steps: [{ text: "Prepare independent hub review" }] }] }, "other");
  w.sessions.worker = task({ time: { busy: 2, idle: 3 } });
  const returned = nativeWorkerReturn();
  const request = modelRequest(w, returned, { claudeCodeInstructions: `${nativeLedger(stale)}\n\nClaude guidance` });
  request.messages.unshift({ role: "system", content: [{ type: "text", text: `The context under "${SOURCE}" changed and supersedes the previous value:\n${nativeLedger(stale)}\n\nKeep other update.` }] });
  request.messages.push({ id: "quote", role: "user", content: [{ type: "text", text: `Literal quote: ${nativeLedger("do not modify content")}` }] });
  w.messages.main = [idle, returned];
  await w.hooks.context(request);
  await w.hooks.context(request);
  const live = request.messages.at(-1).content[0].text;
  assert.equal(live.split("Prepare independent hub review").length - 1, 1);
  assert.doesNotMatch(live, /This project's ledgers|An existing writer|Owner decision|Unconfirmed handoff/);
  const full = modelText(request);
  assert.match(full, /2\. \[under way\] An existing writer/);
  assert.match(full, /6\. \[under way\] Reopened writer stage/);
  assert.match(full, /5\. \[waits for the owner: approval\] Owner decision/);
  assert.match(full, /7\. \[waits for confirmation that the assigned task stopped\] Unconfirmed handoff/);
  assert.match(live, /8\. \[to do\] Prepare independent hub review/);
  assert.deepEqual((await w.ledger.next("main")).map(({ text }) => text), [], "the plan belongs to the other conversation now");
  assert.deepEqual((await w.ledger.next("other")).map(({ text }) => text), ["Prepare independent hub review"], "active and held stages hold only themselves");
  assert.match(full, /waits for Studio capacity\] Studio validation/);
  assert.doesNotMatch(full, /Deploy after validation/, "blocked downstream step is not shown as available");
  assert.match(modelText(request), /Keep maintenance read-only[\s\S]*Keep other update[\s\S]*Literal quote:/);
  assert.equal(request.options.claudeCodeInstructions, `${nativeLedger(stale)}\n\nClaude guidance`);
  assert.equal(request.options.claudeCodeInstructions.split("This project's ledgers").length - 1, 1);
  assert.deepEqual(w.sent, [], "no synthetic turn");
  assert.equal(w.entries.get("main"), stale, "no persisted instruction rewrite");
});

test("a cancelled return or an admitted recovery gets a current snapshot; an empty backlog supersedes the old one", async () => {
  const w = await world({ main: garden, other: garden, worker: task() });
  const { output: { items: [{ id }] } } = await w.use({ ledgers: [{ text: "Release", steps: [{ text: "Old backlog" }] }] });
  await w.hooks.prompt({ sessionID: "main" });
  await w.use({ ledgers: [{ id, state: "dropped", outcome: "No longer wanted" }] }, "other");
  for (const returned of [nativeWorkerReturn("worker", "cancelled"), recovery]) {
    w.messages.main = [idle, returned];
    const request = modelRequest(w, returned);
    await w.hooks.context(request);
    assert.match(modelText(request), /Old backlog[\s\S]*no longer applies/);
    assert.match(modelText(request), /Native return/);
    assert.deepEqual(w.sent, []);
  }
});

test("adjacent owner, permission, summary and active child requests keep their existing prompt", async () => {
  const w = await world({ main: garden, other: garden, worker: task() });
  await w.use({ requests: [{ text: "Old backlog" }] });
  await w.hooks.prompt({ sessionID: "main" });
  await w.use({ requests: [{ text: "Unrelated new backlog" }] }, "other");
  const returned = nativeWorkerReturn(), nextQuestion = owner("owner-control", "What is the delay?");
  const card = { type: "synthetic", id: "permission-only", metadata: { source: "unbound-updates" } };
  for (const [hook, messages, sessionID] of [
    ["context", [idle, returned, nextQuestion], "main"],
    ["context", [returned, idle, nextQuestion], "main"],
    ["context", [idle, returned, card], "main"],
    ["context", [idle, nativeWorkerReturn("different")], "main"],
    ["context", [idle, returned, { ...reply("answered", "Handled."), finish: "stop" }], "main"],
    ["context", [idle, returned], "worker"],
    ["compaction", [idle, returned], "main"],
    ["generate", [idle, returned], "main"],
  ]) {
    w.messages[sessionID] = messages;
    const request = { ...modelRequest(w), sessionID };
    const before = structuredClone(request);
    await w.hooks[hook](request);
    assert.deepEqual(request, before, `${hook}: ${sessionID}: ${messages.at(-1).id}`);
  }
});

test("a return admitted with a later owner message still gets the current plan", async () => {
  const w = await world({ main: garden, other: garden, worker: task() });
  await w.use({ requests: [{ text: "Old backlog" }] });
  await w.hooks.prompt({ sessionID: "main" });
  await w.use({ requests: [{ text: "New independent task" }] }, "other");
  const returned = nativeWorkerReturn(), input = owner("owner-admitted", "Keep the fixture green.");
  w.messages.main = [idle, returned, input];
  const request = modelRequest(w, returned);
  const projected = { id: input.id, role: "user", content: [{ type: "text", text: input.text }] };
  request.messages.push(projected);
  await w.hooks.context(request);
  assert.match(modelText(request), /New independent task/);
  assert.equal(request.messages.at(-2), projected);
  assert.equal(w.sent.length, 0);
});

test("a verified return with unreadable ledger storage warns at the tail without rewriting history", async () => {
  const w = await world({ main: garden, other: garden, worker: task() });
  await w.use({ requests: [{ text: "Existing plan" }] });
  await w.hooks.prompt({ sessionID: "main" });
  const returned = nativeWorkerReturn();
  w.messages.main = [idle, returned];
  w.breakScan();
  const stale = nativeLedger(w.entries.get("main"));
  const request = modelRequest(w, returned, { claudeCodeInstructions: `${stale}\n\nClaude owner rule` });
  const literal = `<context key="owner">\nKeep this example:\n${nativeLedger("An owner's example, not the ledger.")}\n</context>`;
  request.system.unshift({ type: "text", text: literal });
  request.messages.unshift({ role: "system", content: [{ type: "text", text: `The context under "${SOURCE}" changed and supersedes the previous value:\n${stale}\n\nAnother rule.` }] });
  request.messages.push({ id: "owner-quote", role: "user", content: [{ type: "text", text: `Owner quotation:\n${nativeLedger("keep this literal unbound-ledger tag")}` }] });
  const protectedMessages = structuredClone(request.messages.slice(1));
  await w.hooks.context(request);
  await w.hooks.context(request);
  assert.equal(modelText(request).match(/current project ledger is unavailable/gi)?.length, 1);
  assert.match(modelText(request), /Existing plan[\s\S]*supersedes[\s\S]*Do not use older ledger snapshots/);
  assert.deepEqual(request.messages.slice(1, -1), protectedMessages, "the worker's report and owner quote were not edited");
  assert.match(request.messages[0].content[0].text, /Another rule/);
  assert.equal(request.system[0].text, literal);
  assert.equal(request.options.claudeCodeInstructions, `${stale}\n\nClaude owner rule`);
  assert.equal(nativeLedger(w.entries.get("main")), stale);
  assert.deepEqual(w.sent, []);
});

test("an unreadable turn boundary flags only a return known to be last in this request", async () => {
  const w = await world({ main: garden, worker: task() });
  await w.use({ requests: [{ text: "Existing plan" }] });
  await w.hooks.prompt({ sessionID: "main" });
  w.breakContext();
  const request = modelRequest(w);
  await w.hooks.context(request);
  assert.match(modelText(request), /current project ledger is unavailable/);
  assert.match(modelText(request), /Existing plan/, "without a verified raw turn, do not remove existing context");
  assert.match(modelText(request), /Native return/);

  const adjacent = modelRequest(w, nativeWorkerReturn("another"));
  adjacent.messages.push({ id: "owner-question", role: "user", content: [{ type: "text", text: "What finished?" }] });
  const prior = structuredClone(adjacent);
  await w.hooks.context(adjacent);
  assert.deepEqual(adjacent, prior);
  assert.deepEqual(w.sent, []);
});

for (const [name, writer, unreadable, label, state, next] of [
  ["active", task({ time: { busy: 3, idle: 2 } }), false, "under way", "working", []],
  ["stopped", task({ time: { busy: 2, idle: 3 }, outcome: "interrupted" }), false, "to do", "open", ["Prepare release review"]],
  ["unconfirmed", task({ time: {}, outcome: undefined }), false, "waits for confirmation that the assigned task stopped", "waiting", []],
  ["unreadable", task(), true, "waits for confirmation that the assigned task stopped", "waiting", []],
]) test(`reopened step with ${name} writer agrees across the tool, app and dispatch without changing the plan`, async () => {
  const w = await world({ main: garden, "ses_writer": writer });
  const text = "Prepare release review";
  const { output: { items: [{ id }] } } = await w.use({ ledgers: [{ text: "Release", steps: [{ text, task: "ses_writer", state: "todo" }] }] });
  if (unreadable) w.unreadable.add("ses_writer");
  const saved = structuredClone(w.stored);
  const expected = `1. [${label}] ${text}`;
  const view = (await w.ledger.view(garden)).ledgers[0].milestones[0].steps[0];
  assert.deepEqual({
    read: (await w.use({ read: id })).content.includes(expected),
    list: (await w.use({})).content.includes(expected),
    search: (await w.use({ find: text })).content.includes(expected),
    instructions: (await w.ledger.text("main")).includes(expected),
    app: view.state, next: (await w.ledger.next("main")).map(({ text }) => text),
  }, { read: true, list: true, search: true, instructions: true, app: state, next });
  assert.deepEqual([view.id, view.title, view.state, view.sessionID], [1, text, state, "ses_writer"]);
  assert.deepEqual(w.stored, saved);
});

test("an interrupted writer without an idle record neither holds a reopened stage nor looks done", async (t) => {
  const realNow = Date.now;
  t.mock.method(Date, "now", () => realNow() + 130_000);
  const w = await world({ main: garden, writer: task({ outcome: undefined, time: { busy: 2 } }) });
  await w.use({ ledgers: [{ text: "Release", steps: [
    { text: "Prepare release review", task: "writer", state: "todo" },
    { text: "Check the draft", task: "writer", state: "running" },
  ] }] });
  assert.deepEqual((await w.ledger.next("main")).map(({ text }) => text), ["Prepare release review"]);
  const steps = (await w.ledger.view(garden)).ledgers[0].milestones.flatMap(({ steps }) => steps);
  assert.deepEqual(steps.map(({ state, reason }) => [state, reason]),
    [["open", undefined], ["waiting", "Its task stopped early."]]);
});

test("an unconfirmed writer is not a recorded wait or a ready stage for the look-ahead", async () => {
  const w = await world({ main: garden, writer: task({ time: {}, outcome: undefined }) });
  await w.use({ ledgers: [{ text: "Release", steps: [{ text: "Prepare the review", task: "writer", state: "todo" }] }] });
  const [key, plan] = [...w.stored.entries()].find(([key]) => key.startsWith("open:"));
  const since = Date.now() - 3 * DAY;
  w.stored.set(key, { ...plan, changed: since, steps: [{ ...plan.steps[0], since }] });
  assert.deepEqual(await w.ledger.ahead(), []);
  assert.deepEqual((await w.ledger.all()).items, [], "the transient hold is not an owner decision");
});

test("an idle task that failed is not shown as working and does not alter completed work", async () => {
  const w = await world({ main: garden, writer: task({ outcome: "failed" }) });
  const { output: { items: [{ id }] } } = await w.use({ ledgers: [{
    text: "Audit and follow-up",
    steps: [{ text: "First audit", task: "writer" }, { text: "Reconcile follow-up", task: "writer" }],
  }], requests: [{ text: "Deliver follow-up", task: "writer" }] });
  await w.use({ ledgers: [{ id, steps: [{ step: 1, state: "done", checked: "Read the audit" }] }] });
  const read = () => w.ledger.view(garden);
  const steps = (projection) => projection.ledgers[0].milestones.flatMap((group) => group.steps);
  let projection = await read();
  assert.equal(steps(projection)[0].state, "done");
  assert.deepEqual([steps(projection)[1].state, steps(projection)[1].reason], ["waiting", "Its task stopped early."]);
  assert.deepEqual(projection.taskWaits, [], "a stopped task isn't waiting for outside work");
  assert.deepEqual([projection.requests[0].state, projection.requests[0].reason], ["open", "Its task stopped early."]);
  w.sessions.writer.time.busy = 3;
  projection = await read();
  assert.equal(steps(projection)[0].state, "done");
  assert.equal(steps(projection)[1].state, "working");
  assert.equal(projection.requests[0].state, "working");
});

test("the project view identifies a task's external wait even on a milestone", async () => {
  const w = await world({ main: garden, worker: task(), ownerReview: task() });
  await w.use({ ledgers: [{
    text: "Release plan",
    steps: [
      { text: "Get approval", task: "ownerReview", state: "waiting", waits: "your approval", owner: true },
      { text: "Ship", task: "worker", milestone: true, state: "waiting", waits: "tonight's update", until: "2026-12-29" },
    ],
  }] });
  const projection = await w.ledger.view(garden);
  assert.deepEqual(projection.taskWaits, [{ sessionID: "worker", reason: "tonight's update", until: "2026-12-29" }]);
});

test("a promise comes back when its timer was deleted, but not while the timers can't be read", async () => {
  const w = await world({ main: garden }, { check: false });
  w.schedules.push({ id: "aut_check", status: "active", sessionID: "main", action: { type: "prompt" } });
  await w.ask({ text: "Say when the update is live", state: "promised", automationID: "aut_check" });
  const stop = () => w.finish.coordinator({ sessionID: "main", messages: [], steps: [], listed: -1, waits: false });
  w.schedules[0].status = "paused";
  assert.equal(await stop(), false, "a paused timer can still go on");
  const [timer] = w.schedules.splice(0);
  w.breakSchedules(true);
  assert.equal(await stop(), false);
  w.breakSchedules(false);
  assert.equal(await stop(), true, "the coordinator deletes a timer once the wait is over");
  assert.match(w.sent[0].text, /- Say when the update is live/);
  w.schedules.push(timer);
  assert.equal(await stop(), false);
  assert.equal(w.sent.length, 1);
});

test("a linked timer brings back a promise in a ledger too", async () => {
  const w = await world({ main: garden }, { check: false });
  w.schedules.push({ id: "aut_a", status: "active", sessionID: "main" }, { id: "aut_b", status: "active", sessionID: "main" });
  const { output: { items: [{ id }] } } = await w.use({ ledgers: [{ text: "Spring launch", steps: [{ text: "Build it" }] }] });
  await w.use({ requests: [
    { text: "Report the review", state: "promised", ledger: id, automationID: "aut_a" },
    { text: "Report the delivery", state: "promised", automationID: "aut_b" },
  ] });
  for (const one of w.schedules) one.status = "done";
  assert.equal(await w.finish.coordinator({ sessionID: "main", messages: [], steps: [], listed: -1, waits: false }), true);
  assert.match(w.sent[0].text, /- Report the review\n- Report the delivery|- Report the delivery\n- Report the review/);
});

test("a promise that nothing brings back is pointed out as it is written, not with a turn of its own", async () => {
  const w = await world({ main: garden, writer: task() }, { check: false });
  w.schedules.push({ id: "aut_check", status: "active", sessionID: "main" });
  const say = async (request) => (await w.use({ requests: [request] })).content;
  const hint = /Nothing brings "Tell them how it went" back/;
  assert.match(await say({ text: "Tell them how it went", state: "promised" }), hint);
  for (const link of [{ due: "2099-01-01" }, { task: "writer" }, { automationID: "aut_check" }]) assert.doesNotMatch(await say({ text: "Tell them how it went", state: "promised", ...link }), hint);
  assert.doesNotMatch(await say({ text: "Tell them how it went" }), hint);
  assert.equal(w.sent.length, 0);
});

test("a checklist is still checked when promises can't be read", async () => {
  const w = await world({ main: garden }, { check: false });
  await w.ask({ text: "Anything", state: "promised", due: "2020-01-01" });
  w.breakScan();
  assert.equal(await w.finish.coordinator({ sessionID: "main", messages: [], steps: ["Finish the page"], listed: -1, waits: false }), true);
  assert.match(w.sent[0].text, /- Finish the page/);
});

test("a ready step comes up once, and again only after progress while everything is still", async () => {
  const w = await world({ main: garden, writer: task({ time: { busy: 3, idle: 2 } }) }, { check: false });
  const { output: { items: [{ id }] } } = await w.use({ ledgers: [{ text: "Autumn fair", steps: [
    { text: "Count the stock", task: "writer" }, { text: "Write the labels" }, { text: "Order the boxes" },
    { text: "Pack the boxes", needs: [3] }, { text: "Choose the colour", waits: "the colour", owner: true },
  ] }] });
  const next = async (still) => (await w.ledger.next("main", still)).map(({ text }) => text);
  const stop = (still, waits = true) => w.ledger.next("main", still).then((ready) => w.finish.coordinator({ sessionID: "main", messages: [{ type: "synthetic", metadata: { source: "unbound-finish" } }], steps: [], ready, listed: -1, waits }));
  assert.deepEqual(await next(false), ["Write the labels", "Order the boxes"], "neither the worker nor the owner's choice holds these");
  assert.equal(await stop(false), true);
  assert.equal(await stop(false), false);
  await w.use({ ledgers: [{ id, steps: [{ step: 2, due: "2099-01-01" }] }] });
  assert.equal(await stop(false), false, "touching the plan is no progress");
  assert.equal(await stop(true), true, "once more when nothing moves any longer");
  assert.equal(await stop(true), false);
  await w.use({ ledgers: [{ id, steps: [{ step: 3, state: "done", checked: "Read the order form, 40 boxes" }] }] });
  assert.deepEqual(await next(false), ["Pack the boxes"], "a step that became ready");
  assert.deepEqual(await next(true), ["Write the labels", "Pack the boxes"]);
  assert.equal(await stop(true), true);
  for (let n = 0; n < 5; n++) assert.equal(await stop(true), false, "steps that can't be done are not brought up again");
  assert.equal(w.sent.length, 3);
});

test("a ready step doesn't wait for a timer or for prose that holds the checklist", async () => {
  const w = await world({ main: garden }, { check: false });
  w.schedules.push({ id: "aut_pr", status: "active", sessionID: "main", action: { type: "prompt" } });
  await w.use({ ledgers: [{ text: "Autumn fair", steps: [{ text: "Write the labels" }] }] });
  assert.equal(await w.finish.coordinator({ sessionID: "main", messages: [], steps: ["Merge the change"], ready: await w.ledger.next("main"), listed: -1, waits: false }), true);
  assert.match(w.sent[0].text, /- Write the labels/);
  assert.doesNotMatch(w.sent[0].text, /Merge the change/);
});

test("the plan knows whether this conversation has asked the owner something", async () => {
  const w = await world({ main: garden, other: garden }, { check: false });
  assert.equal(await w.ledger.asks("main"), false);
  await w.use({ requests: [{ text: "Colour", state: "waiting", ask: "Pick a colour" }] });
  assert.deepEqual([await w.ledger.asks("main"), await w.ledger.asks("other")], [true, false]);
});

test("one written sentence closes a step, a plan and a request, without a card or a file check", async () => {
  const w = await world();
  const { output: { items: [{ id }] } } = await w.use({ goals: [{ text: "Members by May" }], ledgers: [{ text: "Flyers", goals: [1], steps: [{ text: "Draw them" }, { text: "Send them to the printer", needs: [1] }] }] });
  const request = await w.ask({ text: "Get flyers printed", ledger: id });
  const { content } = await w.use({
    ledgers: [{ id, state: "done", outcome: "The printer confirmed 200 flyers", steps: [{ step: 1, state: "done", checked: "Looked at both pages" }, { step: 2, state: "done", checked: "The printer answered that they have them" }] }],
    requests: [{ id: request, state: "done", proof: "The owner has the flyers" }], goals: [{ goal: 1, state: "reached" }],
  });
  assert.doesNotMatch(content, /Unverified|not confirmed|verif/i);
  assert.match((await w.use({ read: id })).content, /archived, done.*Outcome: The printer confirmed 200 flyers/);
  assert.deepEqual([(await w.all()).length, (await w.ledger.view(garden)).goals[0].state], [0, "reached"]);
});

test("a bad entry is named, and the finished work beside it is saved", async () => {
  const w = await world(), id = await w.ask({ text: "Shed" });
  const { output: { items: [plan] } } = await w.use({ ledgers: [{ text: "Flyers", steps: [{ text: "Draw them" }, { text: "Fold them" }] }] });
  const { content, output } = await w.use({ ledgers: [{ id: plan.id, state: "done", outcome: "Ready" }, { id: plan.id, steps: [{ step: 1, state: "done", checked: "Looked at both pages" }] }],
    requests: [{ id, state: "done", proof: "The owner uses it" }, { id: "Rgone", state: "done", proof: "Seen" }] });
  assert.match(content, /Not saved\. "Flyers" still has open steps[\s\S]*Not saved\. There is no request Rgone/);
  assert.deepEqual(output.items.map(({ state }) => state), ["open", "done"]);
  assert.match((await w.use({ read: plan.id })).content, /1\. \[done\]/);
  const { content: goals } = await w.use({ goals: [{ goal: 9, text: "Gone" }, { horizon: "long" }, { text: "Open in May" }] });
  assert.match(goals, /Not saved\. There is no goal 9[\s\S]*Not saved\. Say in `text` what the goal is/);
  assert.match(goals, /Open in May/);
});

test("a new date, name or need leaves finished steps finished", async () => {
  const w = await world();
  const { output: { items: [{ id }] } } = await w.use({ goals: [{ text: "Members by May" }], ledgers: [{ text: "Flyers", goals: [1], due: "2099-01-01", steps: [{ text: "Draw them", state: "done", checked: "Looked at both pages" }, { text: "Print them", needs: [1] }],
    notes: [{ text: "Blue paper", why: "easy to read", steps: [1, 2], goals: [1] }] }] });
  await w.use({ goals: [{ goal: 1, text: "Members by June" }], ledgers: [{ id, text: "Summer flyers", due: "2099-02-01", goal: "Every house has one", steps: [{ step: 1, text: "Draw both pages", due: "2098-12-01" }, { text: "Choose paper" }],
    notes: [{ note: 1, text: "Green paper" }] }] });
  const plan = (await w.use({ read: id })).content;
  assert.match(plan, /1\. \[done\] Draw both pages.*: Looked at both pages\n/);
  assert.match(plan, /2\. \[to do\].*Look at it again/);
  await w.use({ ledgers: [{ id, steps: [{ step: 1, needs: [3] }] }] }).catch(() => {});
  assert.match((await w.use({ read: id })).content, /1\. \[done\]/);
});

test("a message costs no note and no change to what the conversation is told", async () => {
  const w = await world();
  await w.ask({ text: "Shed" });
  await w.hooks.prompt({ sessionID: "main", messageID: "m1", prompt: { text: "Thanks!" } });
  const told = w.entries.get("main"), stored = [...w.stored];
  w.messages.main = [owner("m1", "Thanks!")];
  assert.equal(await w.ledger.start("main"), undefined);
  await w.hooks.prompt({ sessionID: "main", messageID: "m2", prompt: { text: "Please build the greenhouse next week and tell me the price." } });
  w.messages.main.push(owner("m2", "Please build the greenhouse next week and tell me the price."));
  assert.equal(await w.ledger.start("main"), undefined);
  assert.equal(await w.ledger.stop("main"), false);
  assert.deepEqual([w.entries.get("main"), [...w.stored].filter(([key]) => !key.startsWith("count:")), w.sent.length], [told, stored, 0]);
});

test("after a summary, requests without a line come up once", async () => {
  let said = [];
  const w = await world({ main: garden }, { check: false, earlier: async () => said });
  w.messages.main = [owner("m1", "Build a shed behind the house")];
  await w.ask({ text: "Shed", words: "Build a shed" });
  const wrote = (messageID, text, more) => ({ who: "user", messageID, text, ...more });
  said = [wrote("m1", "Build a shed behind the house"), wrote("m2", "Please also get prices for the greenhouse"), wrote("m3", "Thanks"), wrote("m4", "The owner reacted with a thumbs up", { reaction: true }),
    { who: "assistant", id: "a1", text: "I will get prices for the bench too" }, { who: "other", messageID: "m5", text: "Another conversation wants the garden plan" }, { who: "user", text: "An old record without the ID of its message" }];
  const { text } = await w.ledger.start("main");
  assert.deepEqual(text.match(/^- .*$/gm), ['- "Please also get prices for the greenhouse"']);
  assert.equal(await w.ledger.start("main"), undefined);
  said.push(wrote("m6", "Send the invoice."));
  assert.deepEqual((await w.ledger.start("main")).text.match(/^- .*$/gm), ['- "Send the invoice."']);
});

test("a ledger that an older version left waiting for special proof can be read and closed", async () => {
  const w = await world(), id = await w.ask({ text: "Send the permit" });
  const { output: { items: [plan] } } = await w.use({ ledgers: [{ text: "Permit", steps: [{ text: "Fill it in" }, { text: "Send it", needs: [1] }] }] });
  const external = { revision: "a1", local: false, intent: "To the city office" }, old = { external, ownerConfirmation: "a1", verification: "No matched evidence proves the intended outside action." };
  for (const [key, item] of w.stored) if (key.startsWith("open:")) w.stored.set(key, item.id === id ? { ...item, ...old, requestSessionID: "main", state: "waiting", ask: "Confirm completion: Send the permit", at: 1 }
    : { ...item, resultStep: 2, steps: [{ ...item.steps[0], optional: true, external: { revision: "b1", local: true } }, { ...item.steps[1], ...old, state: "waiting", waits: "Confirm completion: Send it", owner: true }] });
  const [goals] = [...w.stored.keys()].filter((key) => key.startsWith("open:")).map((key) => key.replace(/^open:([^:]+):.*/, "goals:$1"));
  w.stored.set(goals, [{ goal: 1, text: "Permit by May", horizon: "short", state: "open", at: 1, fulfillment: { kind: "outside", action: "Send it" } }]);
  w.stored.set(goals.replace("goals", "source") + ":m1", { id: "m1", sessionID: "main", at: 1, fingerprint: "x" });
  assert.doesNotMatch((await w.use({})).content, /Unverified|criterion|await review/);
  assert.equal(await w.ledger.start("main"), undefined);
  await w.use({ goals: [{ goal: 1, state: "reached" }], requests: [{ id, state: "done", proof: "The office confirmed it" }],
    ledgers: [{ id: plan.id, state: "done", outcome: "The office has it", steps: [{ step: 1, state: "done", checked: "Read the form" }, { step: 2, state: "done", checked: "The office confirmed it" }] }] });
  assert.deepEqual([(await w.all()).length, (await w.ledger.view(garden)).ledgers.length], [0, 0]);
  const kept = JSON.stringify([...w.stored].filter(([key]) => key.startsWith("archive:")));
  assert.doesNotMatch(kept, /"(?:ownerConfirmation|verification|revision|resultStep)":/);
});
