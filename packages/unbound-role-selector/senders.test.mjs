import assert from "node:assert/strict";
import { test } from "node:test";

import { FROM, setupSenders } from "./senders.mjs";

async function world() {
  delete globalThis[Symbol.for("unbound.senders")];
  const sessions = { root: { id: "root", title: "General" }, other: { id: "other", title: "Everything" }, task: { id: "task", parentID: "root" } };
  const hooks = { "execute.before": [], "execute.after": [], prompt: [] };
  const context = {
    tool: { hook: async (name, run) => void hooks[name].push(run) },
    session: {
      hook: async (name, run) => void hooks[name].push(run),
      get: async ({ sessionID }) => { if (!sessions[sessionID]) throw new Error("gone"); return sessions[sessionID]; },
    },
  };
  // One copy runs in the coordinator's folder and one in the worker's.
  await setupSenders(context);
  await setupSenders(context);
  return {
    delegate: (text, id = "call") => hooks["execute.before"][0]({ tool: "subagent", id, sessionID: "root", input: { prompt: text } }),
    finish: (id = "call", status = "completed") => hooks["execute.after"][0]?.({ tool: "subagent", id, sessionID: "root", status }),
    async send(sessionID, text, metadata) {
      const event = { sessionID, prompt: { text }, metadata };
      await hooks.prompt[1](event);
      return event.metadata;
    },
  };
}
const from = (sessionID, name) => ({ [FROM]: { kind: "agent", sessionID, name } });

test("a coordinator's first message and follow-ups to its worker name the coordinator", async () => {
  const w = await world();
  w.delegate("Fix the login page");
  assert.deepEqual(await w.send("task", "You are a subagent spawned by another session.\nFix the login page"), from("root", "General"));
  w.delegate("Now the sign-up page");
  assert.deepEqual(await w.send("task", "Now the sign-up page"), from("root", "General"));
  assert.equal(await w.send("task", "Now the sign-up page"), undefined, "the owner repeating it is still the owner");
});

test("what the owner types is never labelled", async () => {
  const w = await world();
  w.delegate("Fix the login page");
  assert.equal(await w.send("task", "Stop for now"), undefined);
  assert.equal(await w.send("root", "Fix the login page"), undefined);
  assert.deepEqual(await w.send("root", "Hello", { "unbound.quickAction": true }), { "unbound.quickAction": true });
});

test("a message from another conversation names it", async () => {
  const w = await world();
  const sessionOrigin = { sessionID: "other" };
  assert.deepEqual(await w.send("root", "Passing this on", { sessionOrigin }), { sessionOrigin, ...from("other", "Everything") });
  const gone = { sessionID: "deleted" };
  assert.deepEqual((await w.send("root", "Passing this on", { sessionOrigin: gone }))[FROM], { kind: "agent", sessionID: "deleted" });
});

test("a failed call is forgotten", async () => {
  const w = await world();
  w.delegate("Continue", "failed");
  w.finish("failed", "error");
  assert.equal(await w.send("task", "Continue"), undefined);
});

test("a message marked as sent by the owner is never labelled", async () => {
  const w = await world();
  w.delegate("Continue");
  assert.deepEqual(await w.send("task", "Continue", { "unbound.owner": true }), { "unbound.owner": true });
  assert.deepEqual(await w.send("task", "Continue"), from("root", "General"));
  const sessionOrigin = { sessionID: "other" };
  assert.deepEqual(await w.send("root", "Hi", { "unbound.owner": true, sessionOrigin }), { "unbound.owner": true, sessionOrigin });
});

test("a queued message goes straight to an idle conversation and waits for a busy one", async (t) => {
  t.mock.method(console, "error", () => {});
  const idle = { type: "idle" }, user = { type: "user", text: "Go" };
  for (const [rows, delivery, expected] of [
    [[], "queue", "steer"], [[user, idle], "queue", "steer"], [{ data: [user, idle] }, "queue", "steer"],
    [[idle, user], "queue", "queue"], [undefined, "queue", "queue"], [[user], "steer", "steer"],
  ]) {
    let run;
    await setupSenders({ tool: { hook: async () => {} }, session: {
      hook: async (_, prompt) => void (run = prompt), get: async () => ({}),
      context: async () => { if (!rows) throw new Error("offline"); return rows; },
    } });
    const event = { sessionID: "root", prompt: { text: "Next" }, delivery };
    await run(event);
    assert.equal(event.delivery, expected);
  }
});
