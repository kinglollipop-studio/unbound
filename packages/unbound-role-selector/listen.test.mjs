import assert from "node:assert/strict";
import { test } from "node:test";

import { setupAlerts } from "./alerts.mjs";
import { setupApprovals } from "./approvals.mjs";
import { listen } from "./listen.mjs";
import { setupUpdates } from "./updates.mjs";

const pause = (ms = 5) => new Promise((resolve) => setTimeout(resolve, ms));
const clone = (value) => (value === undefined ? undefined : JSON.parse(JSON.stringify(value)));

/** OpenCode's events, delivered to every copy that listens. `end` closes one stream as a closing folder does. */
function events() {
  const open = new Set();
  return {
    open,
    context: (extra = {}) => ({ ...extra, event: { async *subscribe({ signal } = {}) {
      const stream = { queue: [], ended: false, wake: () => {} };
      open.add(stream);
      const close = () => { stream.ended = true; open.delete(stream); stream.wake(); };
      stream.close = close;
      signal?.addEventListener("abort", close);
      for (;;) {
        while (stream.queue.length) yield stream.queue.shift();
        if (stream.ended) return;
        await new Promise((resolve) => (stream.wake = resolve));
      }
    } } }),
    async send(event) { for (const stream of open) { stream.queue.push(event); stream.wake(); } await pause(); },
  };
}

const storage = (store) => ({
  get: async (key) => clone(store.get(key)), set: async (key, value) => void store.set(key, clone(value)), remove: async (key) => void store.delete(key),
  scan: async ({ prefix }) => ({ entries: [...store].filter(([key]) => key.startsWith(prefix)).map(([key, value]) => ({ key, value: clone(value) })) }),
});

const fresh = () => { for (const name of ["listeners", "updates", "alerts", "asked"]) delete globalThis[Symbol.for(`unbound.${name}`)]; };

test("two copies hear events, and the longest waiting one takes over when one closes", async () => {
  fresh();
  const bus = events(), heard = [], takeOvers = [];
  const copies = [0, 1, 2, 3].map((n) => listen(bus.context(), "test", ["x"], (event) => void heard.push([n, event]), () => takeOvers.push(n)));
  await pause();
  await bus.send("first");
  assert.deepEqual(heard, [[0, "first"], [1, "first"]]);
  assert.deepEqual(takeOvers, [], "nobody closed yet");
  copies[0].stop();
  assert.deepEqual(copies.map((one) => one.listening), [true, true, true, false]);
  assert.deepEqual(takeOvers, [2]);
  heard.length = 0;
  await bus.send("second");
  assert.deepEqual(heard, [[1, "second"], [2, "second"]]);
  // A copy that never listened leaves without a trace.
  copies[3].stop();
  copies[1].stop();
  copies[2].stop();
  assert.equal(bus.open.size, 0);
  assert.deepEqual(takeOvers, [2]);
});

test("a stream that ends by itself is replaced", async () => {
  fresh();
  const bus = events(), heard = [];
  const copies = [0, 1, 2].map((n) => listen(bus.context(), "test", ["x"], (event) => void heard.push([n, event])));
  await pause();
  [...bus.open][0].close();
  await pause();
  await bus.send("next");
  assert.deepEqual(heard, [[1, "next"], [2, "next"]]);
  copies.forEach((one) => one.stop());
});

/** One main chat with a worker, seen by several copies of the list of updates. */
async function updates(count, graceSeconds) {
  fresh();
  const bus = events(), store = new Map([["failures-since", 0]]), notes = [], sessions = { root: { id: "root" }, a: { id: "a", title: "Fix the login crash", agent: "general", parentID: "root" } };
  const context = () => bus.context({
    storage: storage(store),
    session: {
      get: async ({ sessionID }) => clone(sessions[sessionID]), list: async ({ parentID }) => ({ data: clone(Object.values(sessions).filter((one) => one.parentID === parentID)) }),
      update: async ({ sessionID, metadata }) => void (sessions[sessionID].metadata = metadata), context: async () => [], synthetic: async ({ text }) => void notes.push(text), hook: async () => {},
    },
    experimental: { push: { send: async () => {}, hook: async () => {} } },
  });
  const copies = [];
  for (let n = 0; n < count; n++) copies.push(await setupUpdates(context(), { graceSeconds: { needs_you: graceSeconds, failed: graceSeconds, stalled: graceSeconds, result: graceSeconds } }));
  return { bus, store, notes, sessions, copies, stop: () => copies.forEach((one) => one.stop()) };
}

test("a waiting update survives when both listening folders close, and comes once", async () => {
  const w = await updates(5, 0.08);
  assert.equal(w.bus.open.size, 2);
  await w.bus.send({ id: "evt_1", type: "session.execution.started", data: { sessionID: "a" } });
  Object.assign(w.sessions.a, { outcome: "succeeded", time: { idle: Date.now() - 60_000 } });
  await w.bus.send({ id: "evt_2", type: "session.execution.succeeded", data: { sessionID: "a" } });
  assert.equal(w.notes.length, 0);
  w.copies[0].stop();
  w.copies[1].stop();
  await pause(150);
  assert.equal(w.notes.length, 1);
  assert.match(w.notes[0], /Fix the login crash/);
  w.stop();
});

test("events keep being handled while every folder reloads one after another", async () => {
  const w = await updates(4, 9);
  for (let n = 0; n < 4; n++) {
    w.copies[n].stop();
    await w.bus.send({ id: `evt_ask_${n}`, type: "permission.asked", data: { id: `per_${n}`, sessionID: "a", action: "shell", resources: ["git push -f"] } });
    if (n < 3) assert.ok(w.store.has(`update:per_${n}`), `request ${n}`);
  }
  w.stop();
});

test("a waiting alert survives when both listening folders close, and is sent once", async () => {
  fresh();
  const bus = events(), store = new Map([["alert:main", { sessionID: "main", at: 1, owner: true, body: "Done.", due: Date.now() + 60 }]]), sent = [];
  const context = () => bus.context({
    storage: storage(store), experimental: { push: { send: async (one) => void sent.push(one), hook: async () => {} } },
    session: { get: async () => ({ id: "main", time: { idle: 1 } }), hook: async () => {}, list: async () => ({ data: [] }), context: async () => [] },
  });
  const stops = [];
  for (let n = 0; n < 4; n++) stops.push(await setupAlerts(context(), { settleSeconds: 0.01 }));
  assert.equal(bus.open.size, 2);
  stops[0]();
  stops[1]();
  await pause(120);
  assert.deepEqual(sent.map(({ body }) => body), ["Done."]);
  stops.forEach((stop) => stop());
});

test("Always allow still counts when the folders that heard the request have closed", async () => {
  fresh();
  const bus = events(), store = new Map(), command = ["ssh fixture.example imsg send --to x"];
  const context = () => bus.context({
    storage: storage(store), tool: { hook: async () => {} }, permission: { hook: async () => {} },
    session: { get: async () => ({ projectID: "p1", agent: "build" }) },
    agent: { get: async () => ({ data: { permissions: [{ action: "shell", resource: "*imsg send*", effect: "ask" }] } }) },
  });
  const stops = [];
  for (let n = 0; n < 4; n++) stops.push(await setupApprovals(context()));
  await bus.send({ type: "permission.asked", data: { id: "per_1", sessionID: "s", action: "shell", resources: command } });
  stops[0]();
  stops[1]();
  await bus.send({ type: "permission.replied", data: { sessionID: "s", requestID: "per_1", reply: "always" } });
  assert.deepEqual([...store.keys()], ["approved:p1:*imsg send*"]);
  stops.forEach((stop) => stop());
});