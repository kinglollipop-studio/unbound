import assert from "node:assert/strict";
import { test } from "node:test";

import roleSelector from "./index.mjs";

async function contextFor(lookup, kind = "context", options = {}) {
  const hooks = {};
  const backend = {
    options: { updates: { enabled: false }, dialogue: false, places: false, approvals: false, memory: false,
      senders: false, projects: false, repositories: false, pictures: false, overview: false, finish: false, alerts: false, ...options },
    storage: { scan: async () => ({ entries: [] }) },
    event: { async *subscribe() {} },
    experimental: { push: { hook: async () => {}, send: async () => assert.fail("No push from this fixture") } },
    rpc: { register: async () => {} },
    session: {
      async hook(name, callback) {
        (hooks[name] ??= []).push(callback);
      },
      async get(request) {
        assert.deepEqual(request, { sessionID: "fixture-session" });
        return lookup();
      },
    },
  };
  const stop = await roleSelector.setup(backend);
  try {
    const expected = ["context", "compaction", "generate"];
    if (backend.options.updates.enabled !== false) expected.push("experimental.idle", "experimental.step");
    assert.deepEqual(Object.keys(hooks), expected);
    const existing = { type: "text", text: "Existing instructions" };
    const event = { sessionID: "fixture-session", system: [existing] };
    for (const hook of hooks[kind]) await hook(event);
    assert.equal(event.system[0], existing);
    return event.system.slice(1);
  } finally { stop?.(); }
}

for (const [name, session, heading] of [
  ["root", { id: "fixture-session" }, "Running the project"],
  ["child", { id: "fixture-session", parentID: "fixture-parent" }, "Executing the assignment"],
]) {
  test(`appends the ${name} instructions`, async () => {
    assert.equal(roleSelector.id, "unbound-role-selector");
    const entries = await contextFor(() => session);
    assert.equal(entries.length, 1);
    assert.equal(entries[0].type, "text");
    assert.ok(entries[0].text.startsWith(`## ${heading}\n`));
    // Agents never opened the archived procedures, so nothing should send them there.
    assert.doesNotMatch(entries[0].text, /Coordinator\.md|Worker\.md/);
  });
}

test("summary and side requests start like a normal one, so they reuse the prompt cache", async () => {
  const normal = await contextFor(() => ({}));
  assert.deepEqual(await contextFor(() => ({}), "compaction"), normal);
  assert.deepEqual(await contextFor(() => ({}), "generate"), normal);
});

test("both coordinator prompts give the same milestone checkpoint instructions, while only one enables quiet", async () => {
  const checkpoint = (text) => text.split("### Keep the owner in the picture\n")[1].split("\n\nUse direct tools")[0];
  const formats = [];
  for (const quietLines of [false, true]) {
    const options = { updates: {}, quietLines };
    const [{ text }] = await contextFor(() => ({}), "context", options);
    const section = checkpoint(text);
    assert.match(section, /meaningful milestone[\s\S]*not on a timer/);
    assert.match(section, /answer the owner directly[\s\S]*address urgent needs immediately/i);
    assert.match(section, /Nothing needs you right now[\s\S]*Done[\s\S]*since the last update[\s\S]*Still working/);
    assert.match(section, /one plain line[\s\S]*several tasks/);
    assert.match(section, /verbatim in plain prose[\s\S]*invent a link/);
    assert.equal(section.includes("<quiet>No update.</quiet>"), quietLines);
    formats.push(section.split("\n\n").slice(3));
  }
  assert.deepEqual(formats[0], formats[1]);
});

test("sends pages to the designer only where that agent is installed, and only from the coordinator", async () => {
  const [plain] = await contextFor(() => ({}));
  assert.doesNotMatch(plain.text, /`designer`/);
  const [text] = await contextFor(() => ({}), "context", { designer: true });
  assert.match(text.text, /### Show it\n[\s\S]*`designer` agent[\s\S]*### Finish properly\n/);
  const [worker] = await contextFor(() => ({ parentID: "fixture-parent" }), "context", { designer: true });
  assert.doesNotMatch(worker.text, /### Show it/);
});

test("keeps the role when the conversation copy can't start", async () => {
  const hooks = {};
  const session = { get: async () => ({}), hook: async (name, callback) => { if (hooks[name] || name === "experimental.step") throw new Error("fixture"); hooks[name] = callback; } };
  await roleSelector.setup({ options: { updates: { enabled: false } }, session });
  const event = { sessionID: "fixture-session", system: [], messages: [] };
  await hooks.context(event);
  assert.equal(event.system.length, 1);
});

test("leaves the context intact when the session is missing", async () => {
  assert.deepEqual(await contextFor(() => undefined), []);
});

test("leaves the context intact when the lookup rejects", async () => {
  assert.deepEqual(await contextFor(() => { throw new Error("fixture lookup failure"); }), []);
});

test("adds the role to the copy the Claude Agent provider already took", async () => {
  let contextHook;
  await roleSelector.setup({ options: { updates: { enabled: false }, dialogue: false, places: false }, session: { get: async () => ({}), hook: async (_, callback) => (contextHook = callback) } });
  const claude = { sessionID: "fixture-session", system: [], options: { claudeCodeInstructions: "Folder rules" } };
  await contextHook(claude);
  assert.ok(claude.options.claudeCodeInstructions.startsWith("Folder rules\n\n# Who you are\n") && claude.options.claudeCodeInstructions.includes("\n\n## Running the project\n"));

  const explore = { sessionID: "fixture-session", system: [{ type: "text", text: "You search files." }], options: { claudeCodeInstructions: "Folder rules" } };
  await contextHook(explore);
  assert.ok(!explore.options.claudeCodeInstructions.includes("# Who you are") && explore.options.claudeCodeInstructions.includes("## Running the project"));

  const other = { sessionID: "fixture-session", system: [], options: {} };
  await contextHook(other);
  assert.deepEqual(other.options, {});
});

test("the coordinator hears about the ledger only when its tool is there", async () => {
  const text = async (options) => {
    const hooks = [], nothing = async () => {};
    await roleSelector.setup({
      options: { updates: { enabled: false }, dialogue: false, places: false, ...options },
      session: { get: async () => ({}), hook: async (name, run) => void (name === "context" && hooks.push(run)) }, tool: { transform: nothing, hook: nothing },
    });
    const event = { sessionID: "fixture-session", system: [] };
    for (const run of hooks) await run(event);
    return event.system.at(-1).text;
  };
  const on = await text({}), off = await text({ ledger: false });
  assert.match(on, /in the ledger when it arrives/);
  assert.match(on, /Take it from your ledger/);
  assert.doesNotMatch(off, /ledger/);
  assert.match(off, /on your checklist when it arrives/);
});

test("only workers without any owner target lose react, including on a summary", async () => {
  const hooks = {};
  const assignment = { type: "user", id: "msg_assignment", metadata: { sessionOrigin: { sessionID: "ses_parent" } } };
  const notice = { type: "synthetic", id: "msg_notice", metadata: { source: "subagent" } };
  const owner = { type: "user", id: "msg_owner", metadata: { "unbound.owner": true } };
  let history = [assignment, notice];
  let projected;
  let reads = 0;
  const stop = await roleSelector.setup({
    options: { reactions: true, updates: { enabled: false }, ledger: false, dialogue: false, places: false,
      approvals: false, memory: false, senders: false, projects: false, repositories: false, pictures: false,
      overview: false, finish: false, alerts: false },
    tool: { transform: async (run) => run({ add() {} }) },
    session: {
      hook: async (name, run) => (hooks[name] ??= []).push(run),
      get: async ({ sessionID }) => ({ id: sessionID, parentID: sessionID === "root" ? undefined : "root" }),
      context: async () => { reads++; if (!history) throw new Error("unavailable"); return history; },
    },
  });
  async function offered(kind = "context", sessionID = "worker") {
    const tools = { react: {}, execute: {} };
    const messages = (projected ?? history ?? [assignment]).map(({ id, metadata }) => ({ id, role: "user", metadata, content: [{ type: "text", text: "Test" }] }));
    const event = { tools, messages, sessionID, system: [] };
    for (const hook of hooks[kind]) await hook(event);
    assert.ok(tools.execute);
    return Boolean(tools.react);
  }
  try {
    assert.equal(await offered("context", "root"), true);
    assert.equal(reads, 0);
    for (const kind of ["context", "compaction", "generate", "context"]) assert.equal(await offered(kind), false);
    projected = [assignment, notice];
    history.push({ ...owner, files: [{ name: "test.zip", mime: "application/zip" }] });
    assert.equal(await offered(), true, "an attachment-only owner input can be missing from model messages");
    assert.equal(await offered("compaction"), true, "an older summary slice must not suppress a live owner target");

    projected = undefined;
    history.pop();
    history.push(owner);
    assert.equal(await offered(), true);
    history.push({ ...assignment, id: "msg_next" });
    assert.equal(await offered(), true, "an earlier target still works after a later agent message");
    history = [{ type: "user", id: "msg_legacy" }];
    assert.equal(await offered(), true, "unmarked owner input");
    history = [{ type: "compaction", id: "msg_summary", status: "completed" }];
    assert.equal(await offered(), false);
    history = undefined;
    assert.equal(await offered(), false, "an outage must not reinsert a previously absent tool");
    assert.equal(await offered("context", "other"), true, "another worker with no last decision fails open");
    projected = [owner];
    assert.equal(await offered(), true, "a newly visible owner still takes priority during an outage");
    projected = undefined;
    assert.equal(await offered("compaction"), true, "retain a prior positive decision too");
    history = [assignment];
    assert.equal(await offered(), false, "the next successful read recovers");
  } finally { stop?.(); }
});
