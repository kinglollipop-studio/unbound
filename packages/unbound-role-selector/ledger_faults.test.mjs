import assert from "node:assert/strict";
import crypto from "node:crypto";
import { syncBuiltinESMExports } from "node:module";
import { beforeEach, test } from "node:test";

import { guarded } from "./index.mjs";
import { setupLedger, SOURCE } from "./ledger.mjs";

const directory = import.meta.dirname;
const owner = (id, text) => ({ id, type: "user", text });
const reply = (id, text) => ({ id, type: "assistant", content: [{ type: "text", text }] });
const call = (name, input, output) => ({ type: "tool", name, state: { status: "completed", input, output } });

beforeEach((t) => {
  let now = Date.UTC(2030, 0, 1), draw = 0;
  t.mock.method(Date, "now", () => ++now);
  // Distinct draws unless a test deliberately repeats one.
  const random = t.mock.method(crypto, "randomBytes", (size) => Buffer.alloc(size, ++draw));
  syncBuiltinESMExports();
  t.after(() => {
    random.mock.restore();
    syncBuiltinESMExports();
  });
});

// Only successful calls change durable state. Revisions are per key. The ledger reads values, never revision numbers.
async function world(state = { rows: new Map(), entries: new Map(), messages: { main: [], other: [] } }, copy = false) {
  if (!copy) delete globalThis[Symbol.for("unbound.ledger")];
  const { rows, entries, messages } = state, hooks = {};
  const sessions = state.sessions ??= {
    main: { id: "main", location: { directory } }, other: { id: "other", location: { directory } },
    ses_worker: { id: "ses_worker", parentID: "main", time: { busy: 10, idle: 20 }, outcome: "succeeded" },
  };
  const w = { entries, messages, sessions, restart: () => world(structuredClone(state)), copy: () => world(state, true) };
  const io = async (name, run) => {
    await w.before?.(name);
    const result = structuredClone(run());
    if (w.after) await w.after(name);
    return result;
  };
  const op = (name, key) => name + " " + key.split(":")[0];
  let tool;
  w.ledger = await setupLedger(guarded({
    storage: {
      get: (key) => io(op("get", key), () => rows.get(key)?.value),
      set: (key, value) => io(op("set", key), () => {
        const revision = (rows.get(key)?.revision ?? 0) + 1;
        const json = JSON.stringify(value, (_, field) => {
          assert.notEqual(field, undefined);
          return field;
        });
        rows.set(key, { key, revision, value: JSON.parse(json) });
        return revision;
      }),
      remove: (key) => io(op("remove", key), () => rows.delete(key)),
      scan: ({ prefix, after = "", limit }) => io(op("scan", prefix), () => {
        const keys = [...rows.keys()].filter((key) => key.startsWith(prefix) && key > after).sort();
        const page = keys.slice(0, limit);
        return { entries: page.map((key) => rows.get(key)), next: keys.length > limit ? page.at(-1) : undefined };
      }),
    },
    tool: { transform: async (run) => run({ add: (added) => { tool = added; } }) },
    session: {
      hook: async (name, run) => { hooks[name] = run; },
      get: ({ sessionID }) => io("session " + sessionID, () => sessions[sessionID]),
      context: ({ sessionID }) => io("context", () => messages[sessionID]),
      synthetic: ({ sessionID, text, metadata }) => io("synthetic", () => {
        messages[sessionID].push({ type: "synthetic", text, metadata });
      }),
      instructions: { entry: {
        list: ({ sessionID }) => io("list", () => entries.has(sessionID) ? [entries.get(sessionID)] : []),
        put: ({ sessionID, key, value }) => io("put", () => { entries.set(sessionID, { key, value }); }),
        remove: ({ sessionID }) => io("remove entry", () => entries.delete(sessionID)),
      } },
    },
  }), { quiet: true });
  w.use = async (input, sessionID = "main") => {
    const result = await tool.execute(input, { sessionID });
    messages[sessionID].push({ type: "assistant", content: [call(tool.name, input, result.output)] });
    return result;
  };
  w.add = async (request) => (await w.use({ requests: [request] })).output.items[0].id;
  w.plan = async (ledger) => (await w.use({ ledgers: [ledger] })).output.items[0].id;
  w.read = async (read) => (await w.use({ read })).content;
  w.prompt = () => hooks.prompt({ sessionID: "main" });
  // The ledger's idle hook precedes updates' end check. Updates catches a failed check.
  w.idle = async () => {
    await hooks["experimental.idle"]({ sessionID: "main" });
    return w.ledger.stop("main").catch((error) => {
      if (error !== w.failure) throw error;
    });
  };
  return w;
}

function fail(w, operation) {
  w.failure = new Error("Failed " + operation);
  w.before = (name) => {
    if (name !== operation) return;
    delete w.before;
    throw w.failure;
  };
}

// Suspend just after a durable write. Throwing would let the tool catch the error and continue writing.
async function crash(w, operation, run) {
  const stopped = Promise.withResolvers();
  w.after = (name) => {
    if (name !== operation) return;
    stopped.resolve();
    return new Promise(() => {});
  };
  await Promise.race([stopped.promise, run().then(() => assert.fail("Never reached " + operation))]);
  return w.restart();
}

const done = { state: "done", proof: "Installed and opened on the phone" };
const waiting = { text: "Paint the gate", state: "waiting", ask: "Which color?" };

test("finished work stays closed after a crash during archiving", async () => {
  const w = await world(), id = await w.add({ text: "Paint the gate" });
  const next = await crash(w, "set archive", () => w.add({ id, ...done }));
  assert.match(await next.read(id), /Installed and opened/);
  assert.deepEqual((await next.ledger.all()).items, []);
});

test("search shows one copy after a crash during reopening", async () => {
  const w = await world(), id = await w.plan({ text: "Garden", state: "dropped", outcome: "Too expensive" });
  const next = await crash(w, "set open", () => w.plan({ id, state: "open" }));
  assert.match(await next.read(id), /\[open\]/);
  const { content } = await next.use({ find: "Garden" });
  assert.equal(content, await next.read(id));
});

test("retrying a failed cleanup saves one request", async () => {
  const w = await world(), request = { text: "Order paint" };
  fail(w, "remove archive");
  const result = await w.use({ requests: [request] }).catch((error) => error);
  const next = await w.restart();
  if (result instanceof Error || !result.output.items.length) await next.add(request);
  assert.deepEqual((await next.ledger.all()).items.map((item) => item.request), ["Order paint"]);
});

test("cancellation is no proof of completion", async () => {
  const w = await world(), id = await w.add({ text: "Build a shed", state: "dropped", proof: "Owner cancelled" });
  await w.use({ requests: [{ id, state: "done" }] }).catch(() => {});
  assert.match(await w.read(id), /\[dropped\]/);
});

test("a draft cannot replace proof of delivery", async () => {
  const w = await world(), id = await w.add({ text: "Release", ...done });
  await w.use({ requests: [{ id, proof: "Still a draft" }] }).catch(() => {});
  assert.match(await w.read(id), /Installed and opened/);
});

test("a reused ID cannot erase an archive", async () => {
  const w = await world(), id = await w.add({ text: "Old gate", ...done });
  crypto.randomBytes.mock.mockImplementationOnce((size) => Buffer.alloc(size, 1));
  await w.use({ requests: [{ text: "New fence" }] }).catch(() => {});
  assert.match(await w.read(id), /Old gate/);
});

const goals = [{ text: "Save water" }, { text: "Save money" }];
const garden = {
  text: "Garden", goals: [1, 2], steps: [{ text: "Choose plants" }, { text: "Order pots" }],
  notes: [
    { text: "Use cacti", why: "They need little water", goals: [1], steps: [1] },
    { text: "Buy clay", why: "It costs less", goals: [2], steps: [2] },
  ],
};
const move = { goals: [{ goal: 1, text: "Grow fruit" }] };

test("plans cannot link to unsaved goals", async () => {
  const w = await world();
  fail(w, "set goals");
  await w.use({ goals, ledgers: [garden] }).catch(() => {});
  const next = await w.restart();
  const { content } = await next.use({});
  if (!content.includes("Save water")) assert.doesNotMatch(content, /for goal 1/);
});

test("retrying a goal change repairs missed step warnings", async () => {
  const w = await world();
  await w.use({ goals });
  const id = await w.plan(garden);
  const next = await crash(w, "set goals", () => w.use(move));
  await next.use(move);
  assert.match(await next.read(id), /Choose plants.*goal 1 changed/);
});

test("both goal changes reach their steps", async () => {
  const w = await world();
  await w.use({ goals });
  const id = await w.plan(garden);
  await w.use({ goals: [...move.goals, { goal: 2, text: "Avoid plastic" }] });
  const plan = await w.read(id);
  assert.match(plan, /Choose plants.*goal 1 changed/);
  assert.match(plan, /Order pots.*goal 2 changed/);
});

test("reopened plans reflect goals changed while archived", async () => {
  const w = await world();
  await w.use({ goals });
  const id = await w.plan(garden);
  await w.plan({ id, state: "dropped", outcome: "No garden space" });
  await w.use(move);
  await w.plan({ id, state: "open" });
  assert.match(await w.read(id), /Choose plants.*goal 1 changed/);
});

test("reviewing the plan clears goal warnings on its steps", async () => {
  const w = await world();
  await w.use({ goals });
  const id = await w.plan(garden);
  await w.use(move);
  assert.match(await w.read(id), /Choose plants.*goal 1 changed/);
  await w.plan({ id, reviewed: true });
  assert.doesNotMatch(await w.read(id), /goal 1 changed/);
});

test("decisions can only name real steps", async () => {
  const w = await world(), id = await w.plan({ text: "Garden", steps: garden.steps });
  const note = { text: "Use cacti", why: "They need little water", steps: [99] };
  await w.use({ ledgers: [{ id, notes: [note] }] }).catch(() => {});
  assert.doesNotMatch(await w.read(id), /step 99/);
});

test("links by name use the newly opened plan", async () => {
  const w = await world();
  const old = await w.plan({ text: "Garden" });
  const { output } = await w.use({ ledgers: [{ text: "Garden" }], requests: [{ text: "New beds", ledger: "Garden" }] });
  const [plan, request] = output.items;
  assert.notEqual(plan.id, old);
  assert.equal((await w.ledger.all()).items.find(({ id }) => id === request.id).ledger, plan.id);
});

test("concurrent edits keep the question in the chat that asked it", async () => {
  const w = await world(), id = await w.add(waiting);
  w.messages.main.push(reply("first", "Which color?"));
  await w.idle();
  await Promise.all([
    w.use({ requests: [{ id, due: "2030-06-01" }] }),
    w.use({ requests: [{ id, text: "Paint the front gate" }] }, "other"),
  ]);
  const [item] = (await w.ledger.all()).items;
  assert.deepEqual([item.due, item.request], ["2030-06-01", "Paint the front gate"]);
  assert.deepEqual([item.sessionID, item.messageID], ["main", "first"]);
});

test("an idle write failure cannot mislabel a later reply", async () => {
  const w = await world();
  await w.add(waiting);
  w.messages.main.push(reply("first", "Which color?"));
  fail(w, "set open");
  await w.idle();
  const next = await w.restart();
  next.messages.main.push({ type: "idle" }, owner("time", "What time is it?"), reply("second", "Noon."));
  await next.idle();
  assert.notEqual((await next.ledger.all()).items[0].messageID, "second");
});

test("unmatched quotes never identify an unrelated message", async () => {
  const w = await world();
  w.messages.main.push(owner("latest", "What time is it?"));
  await w.use({ requests: [{ text: "Paint the gate", words: "paint it blue" }] }).catch(() => {});
  assert.notEqual((await w.ledger.all()).items[0]?.requestID, "latest");
});

test("the tool lists requests past forty", async () => {
  const w = await world();
  const { output } = await w.use({ requests: Array.from({ length: 41 }, (_, i) => ({ text: "Bed " + i })) });
  await w.prompt();
  assert.match(w.entries.get("main").value, /and 1 more/);
  const { content } = await w.use({});
  assert.deepEqual(output.items.filter(({ id }) => !content.includes(id)), []);
});

const finishedPlan = { text: "Gate", steps: [{ text: "Paint it", state: "done", checked: "Saw the new color" }] };
const checks = (w) => w.messages.main.filter((m) => m.metadata?.source === SOURCE && m.metadata.check);

test("an undelivered check can be sent at the next stop", async () => {
  const w = await world();
  await w.plan(finishedPlan);
  w.messages.main.push(reply("first", "The gate is blue."));
  fail(w, "synthetic");
  await w.idle();
  assert.equal(checks(w).length, 0);
  const next = await w.restart();
  next.messages.main.push({ type: "idle" }, owner("q", "What color?"), reply("second", "Blue."));
  await next.idle();
  assert.equal(checks(next).length, 1);
});

test("the look ahead skips a finished plan just flagged at idle", async () => {
  const w = await world();
  await w.plan(finishedPlan);
  w.messages.main.push(reply("first", "The gate is blue."));
  await w.idle();
  assert.match(checks(w)[0].text, /every step is done/);
  assert.deepEqual(await w.ledger.ahead(), []);
});

test("one short question with Dr. needs no check", async () => {
  const w = await world();
  w.messages.main.push(owner("q", "Can I show Dr. Lee the new plan on my phone at the meeting today?"), reply("answer", "Yes."));
  await w.idle();
  assert.equal(checks(w).length, 0);
});

test("work archived this turn still counts as recorded", async () => {
  const w = await world();
  const task = "ses_worker";
  w.messages.main.push({ type: "assistant", content: [call("subagent", { agent: "general", description: "Paint" }, { sessionID: task })] });
  const id = await w.add({ text: "Paint", task });
  await w.add({ id, ...done });
  w.messages.main.push(reply("answer", "Installed and opened."));
  await w.idle();
  assert.equal(checks(w).length, 0);
});

test("a failed lookup does not mean a worker disappeared", async () => {
  const w = await world();
  w.sessions.ses_worker.time = { busy: 30, idle: 20 };
  await w.add({ text: "Paint", task: "ses_worker" });
  fail(w, "session ses_worker");
  const note = await w.ledger.start("main").catch(() => undefined);
  assert.doesNotMatch(note?.text ?? "", /is gone/);
});

test("a main chat cannot stand in for a worker task", async () => {
  const w = await world(), id = await w.add({ text: "Paint" });
  await w.use({ requests: [{ id, task: "other" }] }).catch(() => {});
  assert.doesNotMatch(await w.read(id), /task other/);
});

test("two plugin copies count one turn once", async () => {
  const w = await world(), copy = await w.copy();
  w.messages.main.push(owner("q", "How many?"), { ...reply("answer", "Five."), model: { providerID: "local", id: "small" } });
  // Each copy sees the same idle event. Updates serializes their checks.
  await w.idle();
  await copy.idle();
  assert.equal((await w.ledger.counts())[0].turns, 1);
});

test("workers finishing together have distinct results", async () => {
  const w = await world();
  w.sessions.ses_second = { ...w.sessions.ses_worker, id: "ses_second" };
  const id = await w.add({ text: "Paint", task: "ses_worker" });
  assert.match((await w.ledger.start("main")).text, /Paint \(ended\)/);
  await w.add({ id, task: "ses_second" });
  assert.match((await w.ledger.start("main"))?.text ?? "", /Paint \(ended\)/);
});

test("retrying after a failed chat read saves one goal", async () => {
  const w = await world(), input = { goals: [goals[0]], requests: [{ text: "Plant cacti" }] };
  fail(w, "context");
  const result = await w.use(input).catch((error) => error);
  const next = await w.restart();
  if (result instanceof Error) await next.use(input);
  const { content } = await next.use({});
  assert.equal(content.split("Save water").length - 1, 1);
});

test("retrying after a failed search saves one request", async () => {
  const w = await world(), input = { requests: [{ text: "Buy pots" }], find: "clay" };
  fail(w, "scan archive");
  const result = await w.use(input).catch((error) => error);
  const next = await w.restart();
  if (result instanceof Error) await next.use(input);
  assert.deepEqual((await next.ledger.all()).items.map((item) => item.request), ["Buy pots"]);
});
