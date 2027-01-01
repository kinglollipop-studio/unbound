import assert from "node:assert/strict";
import { test as nodeTest } from "node:test";

import { nativeTurn, preview, setupAlerts } from "./alerts.mjs";
import { alertText } from "./news.mjs";
import { failureProse, marker, mixedQuietOrders, protectedSuffixes, quietReplyCases } from "./quiet-suffix-cases.mjs";
import { workerPagesFixture } from "./worker-cases.mjs";
import { SERVER_STARTED } from "./workers.mjs";

const flush = () => new Promise((resolve) => setImmediate(resolve));
let clock;
const stopsOnExit = new Set();
const test = (name, run) => nodeTest(name, async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: Math.ceil(SERVER_STARTED) + 1 });
  clock = t.mock.timers;
  try {
    await run(t);
  } finally {
    for (const stop of stopsOnExit) stop();
    stopsOnExit.clear();
  }
});

async function pause(ms) {
  // Flush async hook work before advancing again: it can schedule a timer
  // relative to the current time. Never let runner load advance the clock.
  for (let remaining = ms; remaining > 0; remaining--) {
    clock.tick(1);
    await flush();
  }
}
const clone = (value) => (value === undefined ? undefined : JSON.parse(JSON.stringify(value)));

/** One main chat with a worker. A turn takes the same events and hooks as in OpenCode; `settle` is 40 ms and the group 400 ms. */
async function world({ copies = 1, store = new Map(), quiet, quietLines = true, screen = () => false, keep = false, quietReceipt, children } = {}) {
  if (!keep) delete globalThis[Symbol.for("unbound.alerts")];
  const start = Date.now(), messages = [], alerts = [], push = [], idle = [], streams = [], stops = [];
  const chat = { id: "main", title: "Main", time: { idle: start - 60_000 } }, worker = { id: "w", parentID: "main", time: { busy: start } };
  let broken = 0, turnID = 0;
  const fire = async (event) => {
    // Each folder runs its own hooks; the on-screen plugin comes last.
    const run = push.at(-1);
    await run(event);
    if (await screen(event)) event.skip = true;
    if (!event.skip) alerts.push(clone(event));
  };
  const context = () => ({
    storage: {
      get: async (key) => clone(store.get(key)), set: async (key, value) => void store.set(key, clone(value)), remove: async (key) => void store.delete(key),
      scan: async ({ prefix }) => ({ entries: [...store].filter(([key]) => key.startsWith(prefix)).map(([key, value]) => ({ key, value: clone(value) })) }),
    },
    session: {
      get: async ({ sessionID }) => clone({ main: chat, w: worker }[sessionID]), list: children ?? (async () => ({ data: [clone(worker)] })), context: async () => clone(messages),
      hook: async (_, run) => void idle.push(run),
    },
    event: { async *subscribe() {
      const queue = []; let wake;
      streams.push((event) => { queue.push(event); wake?.(); });
      for (;;) { while (queue.length) yield queue.shift(); await new Promise((resolve) => (wake = resolve)); }
    } },
    experimental: { push: {
      hook: async (_, run) => void push.push(run),
      send: async (input) => { if (broken-- > 0) throw new Error("closed"); await fire({ type: "plugin", title: chat.title, attention: false, data: {}, skip: false, ...input }); },
    } },
  });
  for (let n = 0; n < copies; n++) {
    const stop = await setupAlerts(context(), { settleSeconds: 0.04, everyMinutes: 0.4 / 60, quiet, quietLines, quietReceipt });
    stopsOnExit.add(stop);
    stops.push(stop);
  }
  await pause(1);
  const emit = async (type, data, id) => { for (const send of streams) send({ type, data, id, created: Date.now() }); await pause(3); };
  const add = (type, fields) => void messages.push({ type, time: { created: Date.now() }, ...fields });
  const nativeFields = (idleMessageID, outcome = "succeeded") => {
    const end = messages.findIndex(({ id }) => id === idleMessageID);
    const before = messages.slice(0, end).findLastIndex(({ type }) => type === "idle");
    const answer = messages.slice(before + 1, end).findLast(({ type }) => type === "assistant");
    return { outcome, idleMessageID, messageID: answer?.id, text: answer?.content?.filter(({ type }) => type === "text").map(({ text }) => text).join("\n") };
  };
  return {
    store, alerts, chat, worker, emit, stop: () => stops.forEach((one) => one()), stopFirst: () => stops[0](), breakNext: () => (broken = 1),
    /** A turn from one message to its reply. `native` is OpenCode's own alert, which it sends when no worker runs. */
    async turn(cause, reply, { background = true, native = false, outcome = "succeeded", idleMessageID, earlier, intervening } = {}) {
      await pause(2);
      const [type, fields] = cause;
      if (type === "user") await emit("session.inbox.enqueued", { sessionID: "main", item: { type, payload: fields } });
      add(type, fields);
      await emit("session.execution.started", { sessionID: "main" });
      if (earlier) add("assistant", { id: `reply-${messages.length}`, finish: "stop", content: [{ type: "text", text: earlier }] });
      if (intervening) add(...intervening);
      if (reply) add("assistant", { id: `reply-${messages.length}`, finish: "stop",
        content: (Array.isArray(reply) ? reply : [reply]).map((text) => ({ type: "text", text })) });
      for (const run of idle.slice(0, 1)) await run({ sessionID: "main", background: background ? [{ kind: "subagent", sessionID: "main", childSessionID: "w" }] : [] });
      chat.time.idle = Date.now();
      idleMessageID ??= `idle-${++turnID}`;
      add("idle", { id: idleMessageID, outcome });
      if (native) await fire({ id: "main", type: "turn", sessionID: "main", data: nativeFields(idleMessageID, outcome), body: "Finished", skip: false });
      await emit(`session.execution.${outcome}`, { sessionID: "main" }, idleMessageID);
    },
    nativeTurn: (idleMessageID, body) => fire({ id: "main", type: "turn", sessionID: "main", data: nativeFields(idleMessageID), body, skip: false }),
    other: (id, type = "plugin") => fire({ id, type, sessionID: "main", data: {}, body: "x", skip: false }),
    bodies: () => alerts.map((alert) => alert.body),
  };
}
const mine = ["user", { text: "Go" }], report = ["synthetic", { metadata: { source: "subagent" } }];

for (const size of [199, 200, 201, 450]) {
  test(`a running child on the last of ${size} rows still enables the supplemental alert`, async (t) => {
    const rows = workerPagesFixture(() => Array.from({ length: size }, (_, i) => ({
      id: `child-${i}`, parentID: "main", time: { busy: i === size - 1 ? 3 : 1, idle: 2 },
    })));
    const w = await world({ children: rows.list });
    t.after(() => w.stop());
    await w.turn(mine, "The result is ready.", { background: false });
    await pause(85);
    assert.deepEqual(w.bodies(), ["The result is ready."]);
    assert.equal(rows.calls.length, size <= 200 ? 1 : 2);
  });
}

test("an interrupted worker no longer enables a supplemental reply alert", async (t) => {
  const realNow = Date.now;
  t.mock.method(Date, "now", () => realNow() + 130_000);
  const w = await world({ children: async () => ({ data: [{ id: "cut", time: { busy: 2 } }] }) });
  t.after(() => w.stop());
  await w.turn(mine, "The result is ready.", { background: false });
  await pause(85);
  assert.deepEqual(w.bodies(), []);
});

test("an unavailable continuation does not fail the turn or lose its eligible supplemental alert", async (t) => {
  const w = await world({ children: async ({ cursor }) => {
    if (cursor) throw new Error("unavailable fixture page");
    return { data: [], cursor: { next: "tail" } };
  } });
  t.after(() => w.stop());
  await w.turn(mine, "The result is ready.", { background: false });
  await pause(85);
  assert.deepEqual(w.bodies(), ["The result is ready."]);
});

for (const [label, wakes] of protectedSuffixes) {
  test(`quiet suffix keeps the dot and current alert for ${label}`, async () => {
    const text = failureProse + "\n" + marker;
    const nativeRows = [{ id: "prior", type: "idle", outcome: "succeeded" }, ...wakes,
      { id: "answer", type: "assistant", finish: "stop", content: [{ type: "text", text }] },
      { id: "end", type: "idle", outcome: "succeeded" }];
    const turn = nativeTurn(nativeRows, "end", alertText);
    assert.equal(turn.empty, false);
    assert.equal(turn.visibleText, failureProse);
    for (const native of [true, false]) {
      const w = await world();
      try {
        await w.turn(report, "", { background: false });
        const input = ({ type, ...fields }) => [type, fields];
        await w.turn(input(wakes[0]), text, { native, intervening: wakes[1] && input(wakes[1]) });
        await pause(80);
        assert.deepEqual(w.bodies(), [failureProse]);
      } finally { w.stop(); }
    }
  });
}

for (const { order, layout, parts, folds, expected } of mixedQuietOrders) {
  test(`mixed quiet reply follows the Role unread and alert rule (${order}, ${layout})`, async () => {
    const assistant = { id: "answer", type: "assistant", finish: "stop",
      content: parts.map((text) => ({ type: "text", text })) };
    const rows = [{ id: "prior", type: "idle", outcome: "succeeded" },
      { type: report[0], ...report[1] }, assistant, { id: "end", type: "idle", outcome: "succeeded" }];
    const turn = nativeTurn(rows, "end", alertText);
    assert.equal(turn.empty, folds);
    assert.equal(turn.blockers.includes("visible text"), !folds);
    const w = await world();
    try {
      await w.turn(report, "", { background: false });
      await w.turn(report, parts);
      await pause(80);
      assert.deepEqual(w.bodies().map((body) => body.replace(/\s+/gu, " ")), folds ? [] : [expected]);
    } finally { w.stop(); }
  });
}

for (const { id, turn: origin, parts, visibleText, alert } of quietReplyCases) {
  test(`shared quiet reply contract in Role: ${id}`, async () => {
    const wake = origin === "owner" ? mine : report;
    const answer = { id: "answer", type: "assistant", finish: "stop",
      content: parts.map((text) => ({ type: "text", text })) };
    const rows = [{ id: "prior", type: "idle", outcome: "succeeded" },
      { type: wake[0], ...wake[1] }, answer, { id: "end", type: "idle", outcome: "succeeded" }];
    assert.equal(nativeTurn(rows, "end", alertText).empty, !alert);
    const w = await world();
    try {
      await w.turn(report, "", { background: false });
      await w.turn(wake, parts);
      await pause(80);
      const notice = {
        "literal-and-real-failure": "The parser handles “Example” in code. The backup failed: disk full.",
        "owner-literal-example": "The worker handles “Example” in code.",
        "real-wrapper-with-literal-payload": "“ECONNREFUSED”",
      }[id] ?? visibleText.replace(/\s+/gu, " ");
      assert.deepEqual(w.bodies().map((text) => text.replace(/\s+/gu, " ")), alert ? [notice] : []);
    } finally { w.stop(); }
  });
}

test("a terminal quiet suffix hides a background reply from native, supplemental and unread handling", async () => {
  const suffix = "I’ll look at the remaining logs.\n<quiet>No update.</quiet>";
  const prior = { type: "idle", id: "prior", outcome: "succeeded" };
  const last = { type: "idle", id: "last", outcome: "succeeded" };
  const assistant = { type: "assistant", id: "answer", finish: "stop", content: [{ type: "text", text: suffix }] };
  const messages = [prior, { type: report[0], ...report[1] }, assistant, last];
  assert.equal(nativeTurn(messages, "last", () => suffix).empty, true);
  for (const native of [true, false]) {
    const w = await world();
    try {
      await w.turn(report, "", { background: false });
      await w.turn(report, suffix, { native });
      await pause(80);
      assert.deepEqual(w.bodies(), []);
    } finally { w.stop(); }
  }
});

test("the owner receives the prose before a quiet suffix, with no raw marker", async () => {
  for (const native of [true, false]) {
    const w = await world();
    try {
      await w.turn(mine, "The uploads finished.\n<quiet>No update.</quiet>", { native });
      await pause(80);
      assert.deepEqual(w.bodies(), ["The uploads finished."]);
    } finally { w.stop(); }
  }
});

test("a substantive terminal wrapper keeps a background reply unread and alerts while a worker runs", async (t) => {
  const text = "Looked at the logs.\n<quiet>The backup failed; renew the key.</quiet>";
  const rows = [{ type: "idle", id: "prior", outcome: "succeeded" }, { type: report[0], ...report[1] },
    { type: "assistant", id: "answer", finish: "stop", content: [{ type: "text", text }] },
    { type: "idle", id: "last", outcome: "succeeded" }];
  const w = await world();
  t.after(() => w.stop());
  await w.turn(report, "", { background: false });
  await w.turn(report, text);
  await pause(80);
  assert.equal(nativeTurn(rows, "last", alertText).empty, false);
  assert.deepEqual(w.bodies(), ["The backup failed; renew the key."]);
});

test("a terminal suffix without a proved prior boundary keeps its prose for the supplemental alert", async () => {
  const suffix = "The report is ready.\n<quiet>No update.</quiet>";
  const [type, fields] = report;
  const rows = [{ type, ...fields },
    { id: "reply", type: "assistant", finish: "stop", content: [{ type: "text", text: suffix }] },
    { id: "end", type: "idle", outcome: "succeeded" }];
  assert.equal(nativeTurn(rows, "end", alertText).visibleText, "The report is ready.");
  const w = await world();
  try {
    await w.turn(report, suffix);
    await pause(80);
    assert.deepEqual(w.bodies(), ["The report is ready."]);
  } finally { w.stop(); }
});

test("a quiet suffix can fold tool preambles, but not an independent reply or owner input", () => {
  const prior = { type: "idle", id: "prior", outcome: "succeeded" };
  const end = { type: "idle", id: "end", outcome: "succeeded" };
  const assistant = (id, text) => ({ type: "assistant", id, finish: "stop", content: [{ type: "text", text }] });
  const work = assistant("tool", "Checking the samples.");
  work.finish = "tool-calls";
  work.content.push({ type: "tool", id: "read_fixture", name: "read", state: { status: "completed" } });
  const result = assistant("real", "The original record matches.");
  const closing = assistant("closing", "I checked one more sample.\n<quiet>No update.</quiet>");
  const cause = { type: report[0], ...report[1] };
  const run = (...rows) => nativeTurn([prior, ...rows, end], "end", alertText);
  assert.equal(run(cause, work, closing).empty, true);
  assert.equal(run(cause, result, work, closing).visibleText, "The original record matches.");
  assert.equal(run(cause, { type: "synthetic", metadata: { source: "subagent", "unbound.quickAction": true } }, closing)
    .visibleText, "I checked one more sample.");
  assert.equal(run({ type: "user", metadata: { sessionOrigin: { sessionID: "ses_first" },
    "unbound.from": { kind: "agent", sessionID: "ses_second" } } }, closing).visibleText, "I checked one more sample.");
  const failed = { type: "assistant", id: "failed", error: { type: "unknown" }, content: [] };
  for (const rows of [[cause, failed, closing], [{ ...failed, error: undefined }, cause, closing]]) {
    const classified = run(...rows);
    assert.equal(classified.visibleText, "I checked one more sample.");
    assert.equal(classified.empty, false);
  }
});

test("a colon-introduced example remains literal across text parts in Role", () => {
  const intro = "Workers now end with this line:";
  const [type, fields] = report;
  const rows = [{ id: "prior", type: "idle", outcome: "succeeded" }, { type, ...fields },
    { id: "reply", type: "assistant", finish: "stop", content: [{ type: "text", text: intro }, { type: "text", text: marker }] },
    { id: "end", type: "idle", outcome: "succeeded" }];
  const result = nativeTurn(rows, "end", alertText);
  assert.equal(result.empty, false);
  assert.equal(result.visibleText, intro + "\n" + marker);
});

test("a later worker preamble cannot replace the answer to a protected note in Role", () => {
  const [type, fields] = report;
  const done = { type, ...fields };
  const answer = (id, text) => ({ id, type: "assistant", finish: "stop", content: [{ type: "text", text }] });
  const working = { ...answer("working", "I'll check the deployment."), finish: "tool-calls" };
  working.content.push({ type: "tool", id: "read_fixture", name: "read", state: { status: "completed" } });
  const rows = [{ id: "prior", type: "idle", outcome: "succeeded" }, done,
    { type: "synthetic", metadata: { source: "unbound-result-return" } }, answer("failure", failureProse),
    done, working, answer("last", marker), { id: "end", type: "idle", outcome: "succeeded" }];
  assert.equal(nativeTurn(rows, "end", alertText).visibleText, failureProse);
});

test("new ordinary work cannot replace a pending protected worker failure", async () => {
  const w = await world();
  try {
    await w.turn(report, "Ordinary result.");
    await pause(80);
    await w.turn(["synthetic", { metadata: { source: "subagent", state: "error" } }], failureProse + "\n" + marker);
    await w.turn(report, "New ordinary result.");
    await pause(450);
    assert.deepEqual(w.bodies(), ["Ordinary result.", failureProse, "New ordinary result."]);
  } finally { w.stop(); }
});

test("protected failure previews remove a long action and the quiet marker in both alert paths", async () => {
  const button = '<quick_action kind="task" label="Inspect logs">' + "Synthetic action. ".repeat(42) + '</quick_action>';
  for (const native of [true, false]) {
    const w = await world();
    try {
      await w.turn(report, "", { background: false });
      await w.turn(["synthetic", { metadata: { source: "subagent", state: "error" } }],
        [failureProse, button, marker].join("\n"), { native });
      await pause(90);
      assert.deepEqual(w.bodies(), [failureProse]);
    } finally { w.stop(); }
  }
});

test("Role keeps the full text-part layout when removing a protected suffix", () => {
  const input = { type: "synthetic", metadata: { source: "subagent", state: "error" } };
  const button = '<quick_action kind="task" label="Inspect logs">' + "Synthetic action. ".repeat(42) + '</quick_action>';
  const content = [failureProse, button, "\n" + marker].map((text) => ({ type: "text", text }));
  const rows = [{ id: "prior", type: "idle", outcome: "succeeded" }, input,
    { id: "failure", type: "assistant", finish: "stop", content },
    { id: "end", type: "idle", outcome: "succeeded" }];
  const result = nativeTurn(rows, "end", alertText);
  assert.deepEqual(result.visibleMessage.content, content.slice(0, -1));
});

test("a protected worker failure still waits for quiet hours and sends only once", async () => {
  let quiet = true;
  const w = await world({ quiet: async () => quiet ? 30 : 0 });
  try {
    await w.turn(report, "", { background: false });
    await w.turn(["synthetic", { metadata: { source: "subagent", state: "error" } }], failureProse + "\n" + marker);
    await pause(110);
    assert.deepEqual(w.bodies(), []);
    quiet = false;
    await pause(100);
    await w.nativeTurn("idle-2", "Finished");
    assert.deepEqual(w.bodies(), [failureProse]);
  } finally { w.stop(); }
});

test("native cannot duplicate a scoped Role alert while on-screen checking is still in flight", async () => {
  let release, entered;
  const checking = new Promise((resolve) => { entered = resolve; });
  const wait = new Promise((resolve) => { release = resolve; });
  const w = await world({ screen: async (event) => {
    if (event.type === "plugin" && event.body === failureProse) { entered(); await wait; }
    return false;
  } });
  try {
    await w.turn(report, "", { background: false });
    await w.turn(["synthetic", { metadata: { source: "subagent", state: "error" } }], failureProse + "\n" + marker);
    await pause(75);
    await checking;
    await w.nativeTurn("idle-2", "Finished");
    release();
    await pause(30);
    assert.deepEqual(w.bodies(), [failureProse]);
  } finally { release(); w.stop(); }
});

test("closing a location during a protected push leaves following work for another listener", async () => {
  let release, entered;
  const checking = new Promise((resolve) => { entered = resolve; });
  const wait = new Promise((resolve) => { release = resolve; });
  const w = await world({ copies: 2, screen: async (event) => {
    if (event.type === "plugin" && event.body === failureProse) { entered(); await wait; }
    return false;
  } });
  try {
    await w.turn(report, "", { background: false });
    await w.turn(["synthetic", { metadata: { source: "subagent", state: "error" } }], failureProse + "\n" + marker);
    await w.turn(report, "A following result.");
    await pause(75);
    await checking;
    await pause(100);
    w.stopFirst();
    release();
    await pause(75);
    assert.deepEqual(w.bodies(), [failureProse, "A following result."]);
  } finally { release(); w.stop(); }
});

test("a ledger bookkeeping tail does not replace the result in native or supplemental alerts", async () => {
  for (const quietLines of [false, true]) {
    for (const native of [false, true]) {
      const w = await world({ quietLines });
      try {
        if (native) w.worker.time.idle = Date.now() + 1000;
        const result = "The routing audit found seventeen mismatched labels.";
        await w.turn(report, quietLines ? "<quiet>Kept.</quiet>" : "Ledger updated.", {
          earlier: result, native, background: !native,
          intervening: ["synthetic", { metadata: { source: "unbound-ledger", check: true } }],
        });
        await pause(80);
        assert.deepEqual(w.bodies(), [result]);
      } finally { w.stop(); }
    }
  }
});

test("a reply to the owner's message alerts at once, also at night and right after another alert", async () => {
  const w = await world({ quiet: async () => 60_000 });
  await w.turn(mine, "First answer.");
  assert.equal(w.alerts.length, 0);
  await pause(60);
  await w.turn(mine, "Second answer.");
  await pause(60);
  assert.deepEqual(w.bodies(), ["First answer.", "Second answer."]);
  assert.deepEqual([w.alerts[0].id, w.alerts[0].sessionID, w.alerts[0].title, w.alerts[0].attention], ["main", "main", "Main", false]);
  assert.equal(w.store.size, 0);
  w.stop();
});

test("a thumbs up that answers counts as the owner's message", async () => {
  const w = await world();
  await w.turn(mine, "Shall I?"); await pause(60);
  await w.turn(["synthetic", { metadata: { source: "unbound-reaction", "unbound.reaction": { answer: true } } }], "Started."); await pause(60);
  assert.equal(w.alerts.length, 2);
  w.stop();
});

test("task news alerts at once, then once per ten minutes with the newest reply", async () => {
  const w = await world({ copies: 2 });
  await w.turn(report, "Task one is done."); await pause(60);
  assert.deepEqual(w.bodies(), ["Task one is done."]);
  await w.turn(report, "Task two is done."); await w.turn(["user", { metadata: { "unbound.from": { kind: "agent", sessionID: "ses_sender" } } }], "Task three is done.");
  await pause(150);
  assert.equal(w.alerts.length, 1);
  await pause(300);
  assert.deepEqual(w.bodies(), ["Task one is done.", "Task three is done."]);
  w.stop();
});

test("OpenCode's own alerts and cards count towards the ten minutes", async () => {
  const w = await world();
  await w.other("per_1", "permission");
  await w.turn(report, "Task one is done."); await pause(80);
  assert.equal(w.alerts.length, 1);
  await pause(400);
  assert.deepEqual(w.bodies(), ["x", "Task one is done."]);
  w.stop();
});

test("nothing is sent when OpenCode alerts itself, when the reply is empty or for Proactive's messages", async () => {
  const w = await world();
  w.worker.time.idle = Date.now() + 1000;
  await w.turn(mine, "Done.", { background: false, native: true });
  await w.turn(mine, "", {});
  await w.turn(["synthetic", { metadata: { "unbound.proactive": "brief" } }], "Good morning.");
  await w.turn(mine, "Broken.", { outcome: "failed", native: true });
  await pause(80);
  assert.equal(w.alerts.length, 2);
  assert.ok(w.alerts.every((alert) => alert.type === "turn"));
  w.stop();
});

test("a worker that runs without a background job counts too", async () => {
  const w = await world();
  await w.turn(mine, "On it.", { background: false }); await pause(60);
  assert.equal(w.alerts.length, 1);
  w.stop();
});

test("an unrelated alert does not replace a pending reply, but the native alert for that reply does", async () => {
  const w = await world();
  await w.turn(report, "Task one is done."); await w.other("unbound-per_1"); await pause(60);
  assert.deepEqual(w.bodies(), ["x", "Task one is done."]);
  // The worker finished as the chat stopped, so OpenCode alerts after all.
  await w.turn(mine, "Done.", { native: true }); await pause(60);
  assert.deepEqual(w.bodies(), ["x", "Task one is done.", "Finished"]);
  w.stop();
});

test("a waiting alert goes when the owner writes or views the chat, but not for the view as the turn ends", async () => {
  for (const [act, left] of [
    [(w) => w.emit("session.inbox.enqueued", { sessionID: "main", item: { type: "user", payload: { text: "Hi" } } }), 1],
    [(w) => w.emit("session.inbox.enqueued", { sessionID: "main", item: { type: "user", payload: { metadata: { sessionOrigin: { sessionID: "ses_x" } } } } }), 2],
    [(w) => w.emit("session.viewed", { sessionID: "main", idle: w.chat.time.idle }), 2],
    [(w) => { const item = w.store.get("alert:main"); w.store.set("alert:main", { ...item, at: item.at - 10_000 }); return w.emit("session.viewed", { sessionID: "main", idle: w.chat.time.idle - 9000 }); }, 1],
  ]) {
    const w = await world();
    await w.turn(report, "One."); await pause(60);
    await w.turn(report, "Two."); await act(w); await pause(450);
    assert.equal(w.alerts.length, left, String(act));
    w.stop();
  }
});

test("quiet hours hold task news until they end", async () => {
  let until = Date.now() + 250;
  const w = await world({ quiet: async () => Math.max(0, until - Date.now()) });
  await w.turn(report, "Task one is done."); await pause(120);
  assert.equal(w.alerts.length, 0);
  await pause(250);
  assert.deepEqual(w.bodies(), ["Task one is done."]);
  w.stop();
});

test("a reply that arrives as the waiting alert is due alerts once, with that reply", async () => {
  for (const native of [false, true]) {
    const w = await world();
    await w.turn(report, "One."); await pause(60);
    await w.turn(report, "Two.");
    const due = w.store.get("alert:main").due;
    await pause(due - Date.now() - 12);
    await w.turn(report, "Three.", { native, background: !native });
    assert.ok(Date.now() < due, "the newer turn ended before the old alert was due");
    await pause(500);
    assert.deepEqual(w.bodies(), ["One.", native ? "Finished" : "Three."]);
    w.stop();
  }
});

test("a restart keeps the wait, and a copy that closes or fails leaves the alert to another", async () => {
  const store = new Map(), before = await world({ store });
  await before.turn(report, "One."); await pause(60);
  await before.turn(report, "Two."); before.stop();
  const after = await world({ store }); after.chat.time.idle = Date.now() - 100;
  await pause(100); assert.equal(after.alerts.length, 0);
  await pause(400); assert.deepEqual(after.bodies(), ["Two."]); after.stop();

  const w = await world({ copies: 2 });
  await w.turn(mine, "One."); w.breakNext();
  // If both listeners wake before the failed send restores the record, the
  // surviving copy picks it up on the five-second retry instead.
  await pause(5_100);
  assert.deepEqual(w.bodies(), ["One."]);
  await w.turn(mine, "Two."); w.stopFirst(); await pause(80); assert.deepEqual(w.bodies(), ["One.", "Two."]); w.stop();
});

test("a reply seen on screen doesn't start the ten minutes", async () => {
  let open = true;
  const w = await world({ screen: () => open });
  await w.turn(report, "One."); await pause(60); assert.equal(w.alerts.length, 0);
  open = false;
  await w.turn(report, "Two."); await pause(60); assert.deepEqual(w.bodies(), ["Two."]);
  w.stop();
});

test("the alert leads with plain text and ends on a word or sentence", () => {
  assert.equal(preview("## Done\n\n- **Two** of [three](https://a.b) `jobs`\n---\n```\ncode\n```"), "Two of three jobs");
  const long = preview(`The report verified ${"many details ".repeat(60)}and the last line is here.`);
  assert.match(long, /^The report verified .* (?:many|details)$/u);
  assert.ok(long.length <= 150);
  assert.equal(preview("x".repeat(900)), "Open the conversation to read the full reply.");
});

test("a quiet turn doesn't swallow the alert of an earlier reply", async () => {
  const w = await world();
  await w.turn(["user", {}], "Started, more later.");
  await pause(60);
  await w.turn(["synthetic", { metadata: { source: "subagent" } }], "The price list failed and needs you.");
  await w.turn(["synthetic", { metadata: { source: "subagent" } }], "<quiet>No update.</quiet>", { background: false, native: true });
  await pause(500);
  assert.deepEqual(w.alerts.map(({ body }) => body), ["Started, more later.", "The price list failed and needs you."]);
  w.stop();
});

test("late native alerts use the turn they belong to, not the newest reply", async () => {
  const w = await world();
  await w.turn(mine, "Please choose a colour.", { background: false, idleMessageID: "answer" });
  await w.turn(report, "<quiet>No update.</quiet>", { background: false, idleMessageID: "quiet" });
  await w.nativeTurn("answer", "Please choose a colour.");
  await w.turn(mine, "We can use blue.", { background: false, idleMessageID: "latest" });
  await w.nativeTurn("quiet", "No change.");
  assert.deepEqual(w.bodies(), ["Please choose a colour."]);
  w.stop();
});

test("a delayed native alert and its replay cannot clear a newer reply waiting for delivery", async () => {
  const w = await world();
  try {
    w.worker.time.idle = Date.now() + 1000;
    await w.turn(mine, "Older answer A.", { background: false, idleMessageID: "idle-A" });
    w.worker.time.busy = w.worker.time.idle + 1000;
    await w.turn(mine, "Newer actionable answer B.");
    await w.nativeTurn("idle-A", "Older answer A.");
    await w.nativeTurn("idle-A", "Older answer A.");
    await pause(115);
    assert.deepEqual(w.bodies(), ["Older answer A.", "Newer actionable answer B."]);
  } finally { w.stop(); }
});

test("an alert replay after deletion cannot recreate a notification or waiting record", async () => {
  const w = await world();
  try {
    await w.turn(mine, "Pending reply.", { idleMessageID: "idle-removed" });
    await w.emit("session.deleted", { sessionID: "main" });
    await w.nativeTurn("idle-removed", "Pending reply.");
    await pause(80);
    assert.deepEqual(w.bodies(), []);
    assert.equal(w.store.size, 0);
  } finally { w.stop(); }
});

test("a native alert arriving after delivery of the same reply is not delivered again", async () => {
  const w = await world();
  try {
    await w.turn(mine, "The reply is ready.", { idleMessageID: "idle-delivered" });
    await pause(90);
    await w.nativeTurn("idle-delivered", "The reply is ready.");
    assert.deepEqual(w.bodies(), ["The reply is ready."]);
  } finally { w.stop(); }
});

test("a delayed native alert can deliver if downstream skipped the supplemental attempt", async () => {
  let skip = true;
  const w = await world({ screen: () => skip });
  try {
    await w.turn(mine, "The reply is ready.", { idleMessageID: "idle-skipped" });
    await pause(90);
    assert.deepEqual(w.bodies(), []);
    skip = false;
    await w.nativeTurn("idle-skipped", "The reply is ready.");
    await w.nativeTurn("idle-skipped", "The reply is ready.");
    assert.deepEqual(w.bodies(), ["The reply is ready."]);
  } finally { w.stop(); }
});

test("a native replay may deliver after downstream skipped the first attempt", async () => {
  let skip = true;
  const w = await world({ screen: () => skip });
  try {
    w.worker.time.idle = Date.now() + 1000;
    await w.turn(mine, "The reply is ready.", { native: true, background: false, idleMessageID: "idle-skipped-native" });
    skip = false;
    await w.nativeTurn("idle-skipped-native", "The reply is ready.");
    await w.nativeTurn("idle-skipped-native", "The reply is ready.");
    assert.deepEqual(w.bodies(), ["The reply is ready."]);
  } finally { w.stop(); }
});

test("a routine ending does not hide an earlier visible action in the same turn", async () => {
  for (const native of [false, true]) {
    const w = await world();
    try {
      if (native) w.worker.time.idle = Date.now() + 1000;
      await w.turn(report, "<quiet>No update.</quiet>", { earlier: "Upload a new certificate.", native, background: !native });
      await pause(80);
      assert.deepEqual(w.bodies(), ["Upload a new certificate."]);
    } finally { w.stop(); }
  }
});

test("the native alert reports a missing reply to owner input, including an interjection", async () => {
  for (const [cause, intervening] of [[mine, undefined], [report, ["user", { text: "Did signing fail?" }]]]) {
    const w = await world();
    try {
      w.worker.time.idle = Date.now() + 1000;
      await w.turn(report, "");
      await w.turn(cause, "<quiet>No update.</quiet>", { native: true, background: false, intervening,
        earlier: intervening ? "An unrelated result arrived." : undefined });
      assert.deepEqual(w.bodies(), ["The turn finished without a written answer."]);
      assert.equal(w.alerts[0].data.text, "The turn finished without a written answer.");
      assert.equal(w.alerts[0].type, "turn");
    } finally { w.stop(); }
  }
});

test("an answered native card prevents treating a canonical-only turn as routine background", async () => {
  const w = await world();
  try {
    w.worker.time.idle = Date.now() + 1000;
    await w.turn(report, "");
    const card = ["assistant", { content: [{ type: "tool", name: "question", state: { status: "completed" } }] }];
    await w.turn(report, "<quiet>No update.</quiet>", { native: true, background: false, intervening: card });
    assert.deepEqual(w.bodies(), ["Finished"]);
  } finally { w.stop(); }
});

test("a missing start boundary does not silence a native alert", async () => {
  const w = await world();
  try {
    w.worker.time.idle = Date.now() + 1000;
    await w.turn(report, "<quiet>No update.</quiet>", { native: true, background: false });
    assert.deepEqual(w.bodies(), ["Finished"]);
  } finally { w.stop(); }
});

test("an unmarked continuation does not prove a background turn after idle", async () => {
  const w = await world();
  try {
    w.worker.time.idle = Date.now() + 1000;
    await w.turn(report, "");
    await w.turn(["synthetic", {}], "<quiet>No update.</quiet>", { native: true, background: false });
    assert.deepEqual(w.bodies(), ["Finished"]);
  } finally { w.stop(); }
});

test("supplemental alerts preserve noncanonical payloads and inline quiet markers", async () => {
  const w = await world();
  try {
    await w.turn(mine, "<quiet>Upload a new certificate.</quiet>");
    await pause(80);
    await w.turn(mine, "The docs say <quiet>No update.</quiet>.");
    await pause(80);
    assert.deepEqual(w.bodies(), ["Upload a new certificate.", "The docs say “No update.”"]);
  } finally { w.stop(); }
});

test("with quietLines off Role leaves stock alerts alone and unwraps supplemental text", async () => {
  const w = await world({ quietLines: false });
  try {
    w.worker.time.idle = Date.now() + 1000;
    await w.turn(report, "");
    await w.turn(report, "<quiet>No update.</quiet>", { native: true, background: false });
    await w.turn(mine, "<quiet>Substantive literal example.</quiet>", { native: true, background: false });
    assert.deepEqual(w.bodies(), ["Finished", "Finished"]);
    assert.deepEqual(w.alerts.map(({ data }) => data.text), ["<quiet>No update.</quiet>", "<quiet>Substantive literal example.</quiet>"]);
    w.worker.time.idle = 0;
    await w.turn(mine, "<quiet>No update.</quiet>");
    await pause(80);
    assert.deepEqual(w.bodies(), ["Finished", "Finished", "No update."]);
  } finally { w.stop(); }
});


test("coordinator movement and question reminders inserted before background input do not make it owner-facing", () => {
  const synthetic = (source) => ({ type: "synthetic", metadata: { source } });
  const markers = [{ type: "idle" }, synthetic("unbound-movement"), synthetic("unbound-updates"), synthetic("automation")];
  const reply = { type: "assistant", finish: "stop", content: [{ type: "text", text: "<quiet>No update.</quiet>" }] };
  const idle = { type: "idle", id: "end", outcome: "succeeded" };
  assert.equal(nativeTurn([...markers, reply, idle], "end", () => "").empty, true);
  assert.equal(nativeTurn([...markers.slice(0, -1), reply, idle], "end", () => "").empty, false);
  assert.equal(nativeTurn([...markers, { type: "user", text: "Hello" }, reply, idle], "end", () => "").empty, false);
});

test("even a delayed quiet receipt does not dismiss an alert for an earlier reply", async () => {
  const w = await world({ quietReceipt: async (id, idle) => id === "main" && idle === w.chat.time.idle - 9000 });
  try {
    await w.turn(report, "One.");
    await pause(60);
    await w.turn(report, "Two.");
    const item = w.store.get("alert:main");
    w.store.set("alert:main", { ...item, at: item.at - 10_000 });
    await w.emit("session.viewed", { sessionID: "main", idle: w.chat.time.idle - 9000 });
    await pause(450);
    assert.deepEqual(w.bodies(), ["One.", "Two."]);
  } finally { w.stop(); }
});

test("finished internal tools do not make a background quiet reply unread", () => {
  const tool = (name, status = "completed", state = {}) => ({ type: "tool", name, state: { status, ...state } });
  const finish = { type: "assistant", finish: "stop", content: [{ type: "text", text: "<quiet>No update.</quiet>" }] };
  const before = [{ type: "idle" }, { type: "synthetic", metadata: { source: "subagent" } }];
  const end = { type: "idle", id: "end", outcome: "succeeded" };
  const check = (part) => nativeTurn([...before, { type: "assistant", finish: "tool-calls", content: [part] }, finish, end], "end", () => "").empty;
  for (const name of ["read", "ledger", "update_message", "session_prompt"]) assert.equal(check(tool(name)), true, name);
  assert.equal(check(tool("shell", "error")), true);
  assert.equal(check(tool("execute", "completed", { metadata: { toolCalls: [
    { tool: "read", status: "completed" }, { tool: "session_prompt", status: "error" },
  ] } })), true);
  assert.equal(check(tool("shell", "running")), false);
  assert.equal(check(tool("execute", "completed", { metadata: { toolCalls: [{ tool: "shell", status: "running" }] } })), false);
  assert.equal(check(tool("question")), false);
  assert.equal(check(tool("fill_password")), false);
  assert.equal(check(tool("artifact_create", "completed", { metadata: { unboundArtifact: { id: "art_test" } } })), false);
  assert.equal(check(tool("execute", "completed", { metadata: { toolCalls: [
    { tool: "opencode_artifact_update", status: "completed", input: { id: "art_test" } },
  ] } })), false);
  assert.equal(check(tool("read", "completed", { content: [{ type: "file", mime: "image/png" }] })), false);
  assert.equal(check(tool("artifact_look", "completed", { content: [{ type: "file", mime: "image/png" }] })), true);
  assert.equal(nativeTurn([...before, { type: "assistant", finish: "tool-calls", content: [
    { type: "text", text: "I’m checking." }, tool("read"),
  ] }, finish, end], "end", () => "").empty, false);
});

test("looked-at pictures do not alert, while shared files, real text and open cards still do", () => {
  const picture = (name = "/tmp/sample.png", mime = "image/png") =>
    ({ type: "file", mime, name, uri: `data:${mime};base64,AAAA` });
  const tool = (name, state = {}) => ({ type: "tool", name, state: { status: "completed", ...state } });
  const finish = { type: "assistant", finish: "stop", content: [{ type: "text", text: "<quiet>No update.</quiet>" }] };
  const before = [{ type: "idle" }, { type: "synthetic", metadata: { source: "subagent" } }];
  const end = { type: "idle", id: "end", outcome: "succeeded" };
  const check = (...parts) => nativeTurn([...before, { type: "assistant", finish: "tool-calls", content: parts }, finish, end], "end", () => "").empty;
  assert.equal(check(tool("read", { content: [picture()] })), true);
  assert.equal(check(tool("execute", { content: [picture()], metadata: { toolCalls: [
    { tool: "read", status: "completed", input: { path: "/tmp/sample.png" } },
    { tool: "opencode.session.prompt", status: "completed", input: { sessionID: "ses_other" } },
  ] } })), true);
  assert.equal(check(tool("execute", { content: [picture()], metadata: { toolCalls: [
    { tool: "read", status: "completed", input: { path: "/tmp/other.png" } },
    { tool: "write", status: "completed", input: { path: "/tmp/note.txt" } },
  ] } })), false);
  assert.equal(check(tool("read", { content: [{ type: "file", mime: "application/pdf", name: "/tmp/sample.pdf",
    uri: "data:application/pdf;base64,AAAA" }] })), false);
  assert.equal(check({ type: "text", text: "Please look at this." }, tool("read", { content: [picture()] })), false);
  assert.equal(check(tool("read", { content: [picture()] }), tool("question")), false);
  assert.equal(check(tool("artifact_look", { content: [picture()] })), true);
});

test("the first artifact delivery is visible, but updating the same card in place does not create a second", () => {
  const part = (name, id) => ({ type: "tool", name, state: { status: "completed", metadata: { unboundArtifact: { id } } } });
  const row = (part) => ({ type: "assistant", finish: "tool-calls", content: [part] });
  const quiet = { type: "assistant", finish: "stop", content: [{ type: "text", text: "<quiet>No update.</quiet>" }] };
  const before = [row(part("artifact_create", "art_prior")), { type: "idle" }, { type: "synthetic", metadata: { source: "subagent" } }];
  const end = { type: "idle", id: "end", outcome: "succeeded" };
  const check = (part) => nativeTurn([...before, row(part), quiet, end], "end", () => "").empty;
  assert.equal(check(part("artifact_update", "art_prior")), true);
  assert.equal(check(part("artifact_update", "art_unseen")), false);
  assert.equal(check({ type: "tool", name: "update_message", state: { status: "completed",
    metadata: { "unbound.update": [{ messageID: "before", now: "A correction" }] } } }), true);
});

test("cross-session Claude tool preambles stay quiet, but the owner's own input does not", () => {
  const agent = { type: "user", metadata: { sessionOrigin: { sessionID: "ses_sender" } } };
  const olderSender = { type: "user", metadata: { "unbound.from": { kind: "agent", sessionID: "ses_older" } } };
  const first = { type: "idle", id: "prior" };
  const work = { type: "assistant", finish: "tool-calls", model: { providerID: "claude-agent" }, content: [
    { type: "text", text: "The provider records this preamble as a thought." },
    { type: "tool", name: "read", state: { status: "completed" } },
  ] };
  const finish = { type: "assistant", finish: "stop", content: [{ type: "text", text: "<quiet>No update.</quiet>" }] };
  const last = { type: "idle", id: "end", outcome: "succeeded" };
  const classify = (messages, model = work.model) =>
    nativeTurn([first, ...messages, { ...work, model }, finish, last], "end", () => "").empty;
  assert.equal(classify([agent, olderSender]), true);
  assert.equal(classify([agent, olderSender], { providerID: "ordinary" }), false);
  assert.equal(classify([agent, { ...agent, metadata: { ...agent.metadata, "unbound.owner": true } }]), false);
  assert.equal(classify([{ type: "user", metadata: { "unbound.from": {} } }]), false);
});

nodeTest("temporary errors reading a queued alert or its conversation retry; a deleted chat does not", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: 100000 });
  for (const fault of ["chat", "storage", "deleted", "send"]) {
    delete globalThis[Symbol.for("unbound.alerts")];
    const pending = { sessionID: "main", at: 1, due: Date.now(), owner: true, body: "Ready." };
    let item = pending, failed = true, attempts = 0;
    const sent = [];
    const stop = await setupAlerts({
      storage: {
        scan: async () => ({ entries: [{ value: item }] }),
        get: async () => { if (fault === "storage" && failed) throw Error("busy"); return item },
        set: async (_, value) => { item = value }, remove: async () => { item = undefined },
      },
      event: { async *subscribe({ signal }) { await new Promise(resolve => signal.addEventListener("abort", resolve)) } },
      session: { hook: async () => {}, get: async () => {
        if (fault === "deleted") throw Object.assign(Error("gone"), { _tag: "SessionNotFoundError" });
        if (fault === "chat" && failed) throw Error("busy");
        return { id: "main", time: { idle: 1 } };
      } },
      experimental: { push: { hook: async () => {}, send: async ({ body }) => {
        attempts++;
        if (fault === "send" && failed) throw Error("closed");
        sent.push(body);
      } } },
    });
    try {
      for (let tick = 0; tick < 6; tick++) { t.mock.timers.tick(10); await flush(); }
      assert.deepEqual(sent, []);
      assert.equal(attempts, fault === "send" ? 1 : 0, "no retry loop");
      assert.equal(item?.body, fault === "deleted" ? undefined : pending.body, fault);
      failed = false;
      for (let tick = 0; tick < 2; tick++) { t.mock.timers.tick(60000); await flush(); }
      assert.deepEqual(sent, fault === "deleted" ? [] : ["Ready."], fault);
      assert.equal(item, undefined);
    } finally { stop(); }
  }
});

const button = (size) => `<quick_action label="Read the report" kind="task">${"extra detail ".repeat(size)}Review it.</quick_action>`;

test("supplemental alerts lead with the result without long button footers", async (t) => {
  const w = await world();
  t.after(() => w.stop());
  const reply = `The audit found three remaining issues. ${"Further technical details. ".repeat(32)}`;
  await w.turn(mine, `${reply}\n${button(18)}\n${button(45)}`);
  await pause(85);
  assert.equal(w.alerts.length, 1);
  assert.match(w.alerts[0].body, /^The audit found three remaining issues\./);
  assert.doesNotMatch(w.alerts[0].body, /quick_action|Review it|extra detail/);
  assert.ok(w.alerts[0].body.length <= 200);
});

test("an answer containing only buttons still has a factual supplemental alert", async (t) => {
  const w = await world();
  t.after(() => w.stop());
  await w.turn(mine, `${button(2)}\n${button(50)}`);
  await pause(85);
  assert.deepEqual(w.bodies(), ["The turn finished without a written answer."]);
});

for (const [kind, reply, expected] of [
  ["emoji", "✅", "✅"], ["separator", "---", "The turn finished without a written answer."],
]) {
  test(`a busy worker cannot cost the owner an alert for a ${kind} and an action`, async (t) => {
    const w = await world();
    t.after(() => w.stop());
    await w.turn(mine, `${reply}\n${button(2)}`);
    await pause(90);
    assert.deepEqual(w.bodies(), [expected]);
  });
}

test("the preview leaves quoted and code examples in the transcript", () => {
  const line = '<quick_action label="Read the report">Read the report</quick_action>';
  const written = `An example:\n> ${line}\n\n~~~xml\n${line}\n<quiet>example</quiet>\n~~~\n${button(25)}\nDone.`;
  const result = preview(written);
  assert.equal(result, "Done.");
  assert.doesNotMatch(result, /quick_action|<quiet>/);
});

test("a queued preview describes inline control code without leaking its syntax", async (t) => {
  const w = await world();
  t.after(() => w.stop());
  const quoted = `Use \`code ${"example ".repeat(26)}final tail </quick_action>\` literally, then retry.`;
  await w.turn(mine, quoted);
  await pause(85);
  assert.equal(w.alerts.length, 1);
  assert.equal(w.alerts[0].body, "Use the code example literally, then retry.");
});

test("a protected reply stays queued even when a suffix cannot be recognized", async (t) => {
  const w = await world();
  t.after(() => w.stop());
  const error = ["synthetic", { metadata: { source: "subagent", state: "error" } }];
  for (const reply of [failureProse, "- ```xml\n  code\n  ```\n" + failureProse + "\n" + marker]) {
    await w.turn(error, reply);
    await w.turn(report, "Routine progress.");
    await pause(110);
    assert.ok(w.bodies().some((body) => body.endsWith(failureProse)));
    assert.equal(w.alerts.filter((event) => event.data?.kind === "unbound.protected-reply").length, reply === failureProse ? 1 : 2);
  }
});

test("an indented example or colon-introduced example cannot replace the actual result", async (t) => {
  const w = await world();
  t.after(() => w.stop());
  const tag = '<quick_action label="Example">Example</quick_action>';
  const quietExample = "<quiet>An example.</quiet>";
  const text = `    ${tag}\n\nA quiet example:\n${quietExample}\n\nDone.\n${button(25)}`;
  await w.turn(mine, text);
  await pause(85);
  assert.equal(w.alerts.length, 1);
  assert.equal(w.alerts[0].body, "Done.");
});

test("a persisted legacy supplemental excerpt never sends a clipped raw button", async (t) => {
  const now = Date.now();
  const store = new Map([["alert:main", { sessionID: "main", at: now - 5000, owner: true, due: now,
    body: "The audit ended.\n…<quick_act…" }]]);
  const w = await world({ store });
  t.after(() => w.stop());
  await pause(70);
  assert.deepEqual(w.bodies(), ["The audit ended."]);
});

test("a Proactive look-ahead can finish with an exact quiet reply, but cannot fold prose", () => {
  const prior = { type: "idle", id: "prior" };
  const end = { type: "idle", id: "end", outcome: "succeeded" };
  const ahead = { type: "synthetic", metadata: { source: "unbound-look-ahead" } };
  const ordinary = { type: "synthetic", metadata: { source: "subagent" } };
  const check = (inputs, text) => nativeTurn([prior, ...inputs, {
    type: "assistant", finish: "stop", content: [{ type: "text", text }],
  }, end], "end", alertText);
  assert.equal(check([ahead], "<quiet>No update.</quiet>").empty, true);
  assert.equal(check([ahead, ordinary], "<quiet>No update.</quiet>").empty, true);
  assert.equal(check([ahead], "    <quiet>No update.</quiet>").empty, false);
  assert.equal(nativeTurn([prior, {
    type: "assistant", finish: "stop", content: [{ type: "text", text: "<quiet>No update.</quiet>" }],
  }, ahead, end], "end", alertText).empty, false);
  assert.equal(check([ahead], "The deployment is ready.\n<quiet>No update.</quiet>").empty, false);
  assert.equal(check([ordinary, ahead], "The deployment is ready.\n<quiet>No update.</quiet>").empty, false);
  assert.equal(check([ahead, { type: "user", metadata: { "unbound.owner": true } }], "<quiet>No update.</quiet>").empty, false);
  assert.equal(check([ahead, { ...ahead, metadata: { ...ahead.metadata, "unbound.owner": true } }], "<quiet>No update.</quiet>").empty, false);
  assert.equal(check([{ ...ahead, metadata: { source: "unbound-new-unknown" } }], "<quiet>No update.</quiet>").empty, false);
  assert.equal(check([ahead, { type: "synthetic", metadata: { source: "unbound-wrap-up" } }], "<quiet>No update.</quiet>").empty, false);
  assert.equal(check([ahead, { type: "synthetic", metadata: { source: "subagent", state: "error" } }], "<quiet>No update.</quiet>").empty, false);
});

test("notification opens with the news and promotes an explicit owner action", () => {
  const text = [
    "> Can you check the backups?", "",
    "**The backups passed.** We verified a restore.", "",
    "| Day | Status |\n| --- | --- |\n| Today | Good |",
    "See [the report](https://example.test/archive).",
    "Needs you: approve the new retention plan.",
    "<quick_action kind=\"task\" label=\"Do not print\">button payload</quick_action>",
  ].join("\n");
  assert.equal(preview(text, true), "Needs you: approve the new retention plan.");
});

test("a labeled owner action gives the concrete request instead of the heading", () => {
  assert.equal(preview("The backups passed. We verified a restore.\n\n## Needs you\n- Confirm the retention period."),
    "Needs you: Confirm the retention period.");
});
test("a heading cannot turn unrelated progress into a request for the owner", () => {
  assert.equal(preview("Needs you, when it suits you:\n\nThe hiring plan is approved."),
    "The hiring plan is approved.");
});

test("a short request doesn't promise only half of a multi-part action", () => {
  assert.equal(preview("Please try two things: first, sign in. Then check that the restore works."),
    "Please try two things: first, sign in. Then check that the restore works.");
});
test("status wins over a contextless follow-up question", () => {
  assert.equal(preview("The site is back online. The outage is over. Do you remember the name it showed?"),
    "The site is back online. The outage is over.");
});

test("a no-action status and empty heading don't displace worker results", () => {
  assert.equal(preview("Nothing needs you right now.\n\n**Done**\n- The worker verified the restore."),
    "The worker verified the restore.");
});
test("a long approval instruction cannot lose its conditions in the banner", () => {
  const approval = `Needs you: approve the release after you verify ${"the recovery environment and the safeguards, ".repeat(5)}but do not approve while a check is running.`;
  assert.equal(preview(approval), "Open the conversation to see what needs you.");
});
test("a list introduction does not hide sentences before it on the same line", () => {
  const text = [
    "**Build `123` is in TestFlight.** Your Mac already has the build. This is what's new:",
    "",
    "**Fixes for things you ran into**",
    "- **Emoji list:** it scrolls.",
  ].join("\n");
  assert.equal(preview(text), "Build 123 is in TestFlight. Your Mac already has the build.");
  assert.equal(preview("**Fixes for things you ran into**\n- **Emoji list:** it scrolls."),
    "Emoji list: it scrolls.");
});

test("an acknowledgement stays with the opening unless the owner needs to act", () => {
  const text = "Understood. The test company stays separate from live work. Nobody has an open job.";
  assert.equal(preview(text), "Understood. The test company stays separate from live work.");
  assert.equal(preview(`${text}\nNeeds you: confirm the test date.`), "Needs you: confirm the test date.");
});

test("bold sentences and questions remain the preview above options", () => {
  assert.ok(preview("**The restore is complete.**\n- Keep the verified copy.").startsWith("The restore is complete."));
  assert.equal(preview("**Should I delete the old backups?**\n- Yes, delete them today.\n- No, keep them for a month."),
    "Should I delete the old backups?");
});

test("an acknowledgement never replaces a long substantive opening", () => {
  const text = `Understood. The backup stays in quarantine while we compare ${"the restore report with the stored copy and the access log ".repeat(4)}.`;
  assert.match(preview(text), /^The backup stays in quarantine/);
});
