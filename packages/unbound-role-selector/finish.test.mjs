import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

import { changed, runs, setupFinish, SOURCE } from "./finish.mjs";

async function world(automations = [], options) {
  const hooks = {}, sent = [], stored = new Map();
  const finish = await setupFinish({
    storage: { get: async (key) => stored.get(key), set: async (key, value) => void stored.set(key, value), remove: async (key) => void stored.delete(key) },
    tool: { hook: async (name, run) => void (hooks[name] = run) },
    session: { synthetic: async (note) => void sent.push(note) },
    experimental: { automation: { list: async () => { if (!automations) throw new Error("fixture"); return automations; } } },
  }, options);
  const use = (tool, input, sessionID = "w") => hooks["execute.after"]({ sessionID, tool, input, status: "completed" });
  return { finish, sent, use, stored };
}
const user = { type: "user" }, note = { type: "synthetic", metadata: { source: SOURCE } }, list = { type: "assistant" };

test("tells a check from a look around", () => {
  for (const command of ["npm test", "cd app && node --test", "CI=1 pytest -q", "git add . && make check"]) assert.equal(runs(command), true, command);
  for (const command of ["git status", "cd app && git commit -m 'npm test'", "ls -la | head", "", undefined]) assert.equal(runs(command), false, command);
  assert.deepEqual(changed({ patchText: "*** Begin Patch\n*** Update File: src/a.js\n*** Add File: b.md\n*** End Patch" }), ["src/a.js", "b.md"]);
});

test("a coordinator with open steps gets one note for that list, and only when nothing explains them", async () => {
  const stop = (w, extra) => w.finish.coordinator({ sessionID: "root", messages: [user, list], steps: ["Test the export"], listed: 1, waits: false, ...extra });
  const w = await world([{ status: "done" }]);
  assert.equal(await stop(w), true);
  assert.match(w.sent[0].text, /- Test the export/);
  assert.equal(await stop(w, { messages: [user, list, note, user] }), false);
  assert.equal(await stop(w, { messages: [user, list, note, list], listed: 3 }), true);
  assert.equal(await stop(w, { steps: [] }), false);
  assert.equal(await stop(w, { waits: true }), false);
  const cake = "Cake for 40: waiting for the price list";
  assert.equal(await stop(await world([]), { steps: [cake], told: () => true }), false, "the owner was told what it waits for");
  assert.equal(await stop(await world([]), { steps: [cake], told: () => false }), true);
  const mixed = await world([]);
  assert.equal(await stop(mixed, { steps: [cake, "Test the export"], told: (step) => step === cake }), true);
  assert.doesNotMatch(mixed.sent[0].text, /Cake/);
  assert.equal(await stop(await world([{ status: "active" }])), false);
  assert.equal(await stop(await world([{ status: "active", action: { type: "code", code: "await tools.unbound_proactive_due({}); return null;" } }])), true);
  assert.equal(await stop(await world([{ status: "active", action: { type: "code", code: "await tools.unbound_proactive_texts({}); return null;" } }])), true);
  assert.equal(await stop(await world([
    { status: "active", action: { type: "code", code: "await tools.unbound_proactive_due({}); return null;" } },
    { status: "active", action: { type: "prompt", text: "Check the PR" } },
  ])), false);
  assert.equal(await stop(await world(null)), false);
  const hides = await world([], { quietLines: true });
  await stop(hides);
  assert.match(hides.sent[0].text, /already read what the steps wait for[^.]*<quiet>/);
  assert.doesNotMatch(w.sent[0].text, /<quiet>/, "an app that doesn't know the tag would show it");
});

test("a worker hears once about code it changed after its last check", async () => {
  const w = await world();
  const stop = (messages = [user]) => w.finish.worker({ task: { id: "w" }, parent: {}, messages });
  w.use("edit", { path: "notes.md" });
  assert.equal(await stop(), false);
  w.use("edit", { path: "a.js" }); w.use("shell", { command: "npm test" });
  assert.equal(await stop(), false);
  w.use("edit", { path: "a.js" }); w.use("shell", { command: "git commit -am x" });
  assert.equal(await stop(), true);
  assert.match(w.sent[0].text, /- a\.js/);
  w.use("edit", { path: "a.js" });
  assert.equal(await stop([user, note]), false);
});

test("a worker hears about uncommitted changes in a folder of its own only", async () => {
  const folder = mkdtempSync(join(tmpdir(), "finish-"));
  try {
    execFileSync("git", ["init", "-q", folder]);
    writeFileSync(join(folder, "new.js"), "1");
    const w = await world();
    const task = { id: "w", location: { directory: folder } };
    assert.equal(await w.finish.worker({ task, parent: { location: { directory: folder } }, messages: [user] }), false);
    assert.equal(await w.finish.worker({ task, parent: { location: { directory: "/elsewhere" } }, messages: [user] }), true);
    assert.match(w.sent[0].text, /- new\.js/);
  } finally { rmSync(folder, { recursive: true }); }
});

test("a worker that stops with open steps goes on once, also when a compaction hid its checklist", async () => {
  const w = await world();
  const todos = (...states) => ({ todos: states.map((status, n) => ({ content: `Step ${n}`, status })) });
  const stop = async (messages = [user]) => w.finish.worker({ task: { id: "c" }, parent: {}, messages, steps: await w.finish.steps("c", []) });
  w.use("todowrite", todos("in_progress", "pending", "cancelled"), "c");
  assert.equal(await stop(), true);
  assert.match(w.sent[0].text, /still open:\n- Step 0\n- Step 1\n/); assert.doesNotMatch(w.sent[0].text, /Step 2|commit|undefined|false/);
  assert.equal(await stop([user, note]), false, "once for each assignment");
  w.use("todowrite", todos("completed", "completed", "cancelled"), "c");
  assert.equal(await stop(), false);
  assert.deepEqual(await w.finish.steps("never listed", ["seen"]), ["seen"]);
  w.use("todowrite", todos("pending"), "d");
  globalThis[Symbol.for("unbound.finish.lists")].clear();
  assert.deepEqual(await w.finish.steps("d", []), ["Step 0"], "a restart keeps it");
  await w.finish.forget("d");
  assert.deepEqual(await w.finish.steps("d", []), []);
});
