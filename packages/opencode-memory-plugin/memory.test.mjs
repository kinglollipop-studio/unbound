import assert from "node:assert/strict";
import { test } from "node:test";
import { mkdtemp, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import plugin, { adapted, essence, withReports } from "./index.mjs";

const user = (text) => ({ type: "user", text });
const says = (text, ...tools) => ({ type: "assistant", time: { created: 1 }, content: [{ type: "text", text }, ...tools.map((name) => ({ type: "tool", name }))] });
const long = [user("Check the login"), says("Let me look.", "read"), { type: "synthetic", text: "note" }, says("", "bash"), says("The login works.")];

test("a conversation in short is what was asked and the answer that ended each turn", () => {
  const kept = essence([...long, user("And the logout?"), says("Looking.", "read"), says("Broken.", "todowrite")]);
  assert.deepEqual(kept.map((message) => message.text ?? message.content[0].text), ["Check the login", "The login works.", "And the logout?", "Broken."]);
  assert.ok(kept.every((message) => !message.content?.some((part) => part.type === "tool")));
  assert.equal(kept[1].time.created, 1);
});

test("a turn without an answer keeps its question", () => assert.deepEqual(essence([user("Go"), says("", "bash")]), [user("Go")]));

test("a worker's report counts as said in the conversation it came back to", () => {
  const report = { type: "synthetic", time: { created: 5 }, description: "Shed > prices", metadata: { source: "subagent" }, text: '<background-result kind="subagent" sessionID="x" state="completed" description="Shed > prices">\nIt costs 12.\n\nCheap.\n</background-result>' };
  const [first, note, said] = withReports([user("Go"), { type: "synthetic", text: "note" }, report]);
  assert.equal(first.text, "Go");
  assert.equal(note.type, "synthetic");
  assert.deepEqual(said, { type: "assistant", time: { created: 5 }, content: [{ type: "text", text: 'Report from a worker ("Shed > prices"):\nIt costs 12.\n\nCheap.' }] });
});

test("workers aren't saved unless the owner wrote to them, and everything is kept when that can't be told", async () => {
  class Session {
    prefix = "ses";
    async context({ sessionID }) { return sessionID === "visited" ? [...long, { ...user("Use blue"), metadata: { "unbound.owner": true } }, says("Blue it is.")] : long; }
    async get({ sessionID }) { if (sessionID === "gone") throw new Error("not found"); return { id: this.prefix + sessionID, ...["worker", "visited"].includes(sessionID) && { parentID: "main" } }; }
  }
  const ctx = adapted({ session: new Session(), options: { a: 1 } }), read = (sessionID) => ctx.session.context({ sessionID });
  assert.deepEqual(await read("worker"), []);
  assert.deepEqual((await read("visited")).map((message) => message.text ?? message.content[0].text), ["Check the login", "The login works.", "Use blue", "Blue it is."]);
  assert.deepEqual(await read("main"), long);
  assert.deepEqual(await read("gone"), long);
  assert.equal((await ctx.session.get({ sessionID: "x" })).id, "sesx");
  assert.equal(ctx.options.a, 1);
});

test("only the reviewed Hindsight listener requests the five events it handles", async () => {
  const folder = await mkdtemp(join(tmpdir(), "memory-listener-"));
  await writeFile(join(folder, "index.js"), `export default {
    async setup(ctx) { return ctx.event.subscribe(ctx.options.input); }
  };`);
  const signal = new AbortController().signal;
  const input = Object.freeze({ signal });
  const event = Object.freeze({ subscribe(options) {
    assert.equal(this, event);
    return options;
  } });
  const setup = async (version, request = input, name = "@vectorize-io/hindsight-coding-agents") => {
    await writeFile(join(folder, "package.json"), JSON.stringify({ name, version, type: "module" }));
    return plugin.setup({ options: { package: folder, input: request }, session: {}, event });
  };
  assert.deepEqual(await setup("0.10.1"), { signal, types: [
    "session.idle", "session.execution.succeeded", "session.execution.failed",
    "session.execution.interrupted", "session.compaction.ended",
  ] });
  const explicit = { signal, types: ["session.created"] };
  assert.equal(await setup("0.10.1", explicit), explicit);
  assert.equal(await setup("0.10.2"), input);
  assert.equal(await setup("0.10.1", input, "other"), input);
  assert.equal(event.subscribe(input), input);
});

test("recall starts at delivered context, waits briefly once and binds late results to the user message", async () => {
  const hooks = {};
  const called = [];
  const release = new Map();
  const delivered = [];
  const storage = new Map();
  const ctx = {
    event: {},
    storage: { async get(key) { return storage.get(key); }, async set(key, value) { storage.set(key, value); } },
    session: {
      hook(name, callback) { hooks[name] = callback; },
      async context() { return delivered; },
      async synthetic() { assert.fail("memory must not be put back into the native inbox"); },
    },
  };
  const manifest = { name: "@vectorize-io/hindsight-coding-agents", version: "0.10.1" };
  const api = adapted(ctx, manifest);
  await api.session.hook("prompt", async ({ sessionID, messageID, prompt }) => {
    called.push(prompt.text);
    const block = await new Promise((done) => release.set(messageID, done));
    await api.session.synthetic({ sessionID, text: block, description: "Hindsight memory", resume: false });
  });
  const pending = async (id, text) => {
    const event = { sessionID: "session", messageID: id, prompt: { text }, metadata: { owner: true } };
    // If admission waits for the upstream recall, fail rather than letting this test hang.
    const ready = await Promise.race([Promise.resolve(hooks.prompt(event)).then(() => true), new Promise((done) => setTimeout(done, 175, false))]);
    assert.equal(ready, true, "native prompt preparation must not wait for recall");
    return { type: "user", id, text, metadata: event.metadata };
  };
  const context = async () => {
    const event = { sessionID: "session", messages: delivered.map(({ id, text, metadata }) =>
      ({ id, metadata, role: "user", content: [{ type: "text", text }] })) };
    await hooks.context(event);
    return event.messages.map((message) => message.content.map((part) => part.text).join("\n"));
  };
  const one = await pending("one", "first");
  const cancelled = await pending("cancelled", "never delivered");
  assert.notEqual(cancelled.id, one.id);
  assert.deepEqual(called, []);
  delivered.push(one);
  assert.deepEqual(await context(), ["first"]);
  assert.deepEqual(called, ["first"]);
  release.get("one")("first memory");
  await new Promise((done) => setImmediate(done));
  assert.deepEqual(await context(), ["first\nfirst memory"]);
  assert.deepEqual(await context(), ["first\nfirst memory"]);
  assert.deepEqual(called, ["first"]);
  delivered.push(await pending("two", "older unresolved"));
  assert.deepEqual(await context(), ["first\nfirst memory", "older unresolved"]);
  delivered.push(await pending("three", "newer"));
  assert.deepEqual(await context(), ["first\nfirst memory", "older unresolved", "newer"]);
  release.get("two")("stale memory");
  await new Promise((done) => setImmediate(done));
  assert.deepEqual(called, ["first", "older unresolved", "newer"]);
  release.get("three")("latest memory");
  await new Promise((done) => setImmediate(done));
  assert.deepEqual(await context(), ["first\nfirst memory", "older unresolved", "newer\nlatest memory"]);
});

test("late recall follows the tool result without rewriting earlier turns and survives a settings save", async () => {
  const history = [], saved = new Map();
  let release, calls = 0;
  const folder = "/fixture/cache-stable-memory";
  async function setup(directory) {
    const hooks = {};
    const api = adapted({
      location: { directory }, event: {},
      storage: { get: async (key) => saved.get(key), set: async (key, value) => saved.set(key, value) },
      session: {
        hook(name, callback) { hooks[name] = callback; },
        context: async () => history,
        synthetic: async () => assert.fail("do not write recall into native history"),
      },
    }, { name: "@vectorize-io/hindsight-coding-agents", version: "0.10.1" });
    await api.session.hook("prompt", async ({ sessionID }) => {
      calls++;
      await new Promise((done) => release = done);
      await api.session.synthetic({ sessionID, description: "Hindsight memory", resume: false, text: "Late fact" });
    });
    return hooks;
  }
  const hooks = await setup(folder);
  const input = { sessionID: "late", messageID: "q", prompt: { text: "Check" } };
  await hooks.prompt(input);
  history.push({ type: "user", id: "q", metadata: input.metadata, text: "Check" });
  const source = [{ role: "user", id: "q", metadata: input.metadata, content: [{ type: "text", text: "Check" }] }];
  const project = async (hook) => {
    const event = { sessionID: "late", messages: structuredClone(source) };
    await hook(event);
    return event.messages;
  };
  assert.deepEqual(await project(hooks.context), source);
  release();
  await new Promise((done) => setImmediate(done));
  source.push({ role: "assistant", id: "a", content: [] }, { role: "tool", content: [] });
  assert.deepEqual(await project(hooks.compaction), source, "a summary cannot deliver a new memory");
  const shown = await project(hooks.context);
  assert.deepEqual(shown.slice(0, source.length), source);
  assert.equal(shown.at(-1).content[0].text, "Late fact");
  const next = { role: "user", id: "report", content: [{ type: "text", text: "Return" }] };
  source.push(next);
  history.push({ type: "idle" });
  const loaded = await setup(folder);
  for (const hook of [hooks.context, hooks.compaction, loaded.context, loaded.compaction])
    assert.deepEqual(await project(hook), [...shown, next]);
  assert.deepEqual(await project((await setup("/another/location")).context), source);
  assert.equal(calls, 1);
  assert.deepEqual([...saved.values()], [true], "never persist recalled text");
});

test("a settings save while recall is in flight keeps its result off disk and delivers once", async () => {
  const history = [], saved = new Map();
  let finish, calls = 0;
  async function setup() {
    const hooks = {};
    const api = adapted({
      location: { directory: "/fixture/pending" }, event: {},
      storage: { get: async (key) => saved.get(key), set: async (key, value) => saved.set(key, value) },
      session: {
        hook(name, callback) { hooks[name] = callback; },
        context: async () => history,
        synthetic: async () => assert.fail("recall is not a prompt"),
      },
    }, { name: "@vectorize-io/hindsight-coding-agents", version: "0.10.1" });
    await api.session.hook("prompt", async ({ sessionID }) => {
      calls++;
      await new Promise((done) => finish = done);
      await api.session.synthetic({ sessionID, description: "Hindsight memory", resume: false, text: "Still here" });
    });
    return hooks;
  }
  const hooks = await setup();
  const input = { sessionID: "inflight", messageID: "question", prompt: { text: "Check" } };
  await hooks.prompt(input);
  history.push({ type: "user", id: "question", text: "Check", metadata: input.metadata });
  const one = { role: "user", id: "question", metadata: input.metadata, content: [{ type: "text", text: "Check" }] };
  await hooks.context({ sessionID: "inflight", messages: [one] });
  const loaded = await setup();
  finish();
  await new Promise((done) => setImmediate(done));
  const next = { sessionID: "inflight", messages: [one, { role: "assistant", id: "a", content: [] }, { role: "tool", content: [] }] };
  await loaded.context(next);
  assert.equal(next.messages.at(-1).content[0]?.text, "Still here");
  assert.equal(calls, 1);
  assert.deepEqual([...saved.values()], [true]);
});

const emptyRefresh = "<hindsight_page_refresh>\nNo Hindsight pages yet; hindsight_reflect answers from this project's raw memory.\n</hindsight_page_refresh>";

async function recallFixture(parentID) {
  const hooks = {}, history = [], asked = [], saved = new Map();
  const api = adapted({
    event: {},
    storage: { get: async (key) => saved.get(key), set: async (key, value) => saved.set(key, value) },
    session: {
      get: async () => ({ parentID }),
      hook(name, callback) { hooks[name] = callback; },
      context: async () => history,
      synthetic: async () => assert.fail("only the model should see memory"),
    },
  }, { name: "@vectorize-io/hindsight-coding-agents", version: "0.10.1" });
  await api.session.hook("prompt", async ({ sessionID, prompt }) => {
    asked.push(prompt.text);
    const text = prompt.text === "refresh" ? emptyRefresh : `${prompt.text} fact\n\n${emptyRefresh}`;
    await api.session.synthetic({ sessionID, description: "Hindsight memory", resume: false, text });
  });
  async function deliver(id, metadata) {
    const event = { sessionID: "main", messageID: id, prompt: { text: id } };
    await hooks.prompt(event);
    history.push({ type: "user", id, text: id, metadata: { ...event.metadata, ...metadata } });
  }
  async function project(hook = hooks.context) {
    const event = { sessionID: "main", messages: history.filter((m) => m.type === "user").map(({ id, text, metadata }) =>
      ({ id, role: "user", metadata, content: [{ type: "text", text }] })) };
    await hook(event);
    return event.messages.map((m) => m.content.map((p) => p.text));
  }
  return { hooks, history, asked, deliver, project };
}

const assignment = { "unbound.from": { kind: "agent", sessionID: "ses_parent" } };
const peer = { sessionOrigin: { sessionID: "ses_peer" } };

test("the first agent message of a main conversation does not start recall", async () => {
  for (const sender of [assignment, peer]) {
    const { asked, deliver, project } = await recallFixture();
    await deliver("first", sender);
    assert.deepEqual(await project(), [["first"]]);
    assert.deepEqual(asked, []);
  }
});

test("only a worker's opening agent brief gets memory, including after a retry; owner messages always do", async () => {
  for (const sender of [assignment, peer]) {
    const { history, asked, deliver, project } = await recallFixture("ses_parent");
    history.push({ type: "synthetic", metadata: { source: "setup" } });
    await deliver("brief", sender);
    const shown = [["brief", `brief fact\n\n${emptyRefresh}`]];
    assert.deepEqual(await project(), shown);
    assert.deepEqual(await project(), shown);
    history.push({ type: "idle" });
    await deliver("followup", assignment);
    assert.deepEqual(await project(), [...shown, ["followup"]]);
    history.push({ type: "idle" });
    await deliver("other", peer);
    await project();
    await deliver("owner", { "unbound.owner": true });
    assert.equal((await project()).at(-1)[1], "owner fact");
    assert.deepEqual(asked, ["brief", "owner"]);
  }
});

test("two agent prompts admitted together recall only the worker brief", async () => {
  const { asked, deliver, project } = await recallFixture("ses_parent");
  await deliver("brief", assignment);
  await deliver("more", peer);
  assert.deepEqual(await project(), [["brief"], ["more"], [`brief fact\n\n${emptyRefresh}`]]);
  assert.deepEqual(asked, ["brief"]);
});

test("a checkpoint cannot turn a later worker prompt into its opening brief", async () => {
  const { history, asked, deliver, project } = await recallFixture("ses_parent");
  history.push({ type: "compaction", status: "completed" });
  await deliver("followup", assignment);
  assert.deepEqual(await project(), [["followup"]]);
  assert.deepEqual(asked, []);
});

test("agent messages and synthetic returns in a main conversation cannot start recall; owner input still can", async () => {
  const { hooks, history, asked, deliver, project } = await recallFixture();
  const origin = { sessionOrigin: { sessionID: "ses_peer" } };
  await deliver("first");
  const prior = await project();
  history.push({ type: "idle" });
  await deliver("agent", origin);
  await project();
  await deliver("assignment", { "unbound.from": { kind: "agent", sessionID: "ses_parent" } });
  await project();
  history.push({ type: "idle" }, { type: "synthetic", metadata: { source: "subagent" } });
  assert.deepEqual((await project()).slice(0, 1), prior);
  await deliver("owner", { ...origin, "unbound.owner": true });
  const shown = await project();
  assert.deepEqual(asked, ["first", "owner"]);
  assert.equal(shown.at(-1)[1], "owner fact");
  assert.deepEqual(await project(hooks.compaction), shown);
});

test("only an already delivered empty page refresh is redundant, never a recalled fact", async () => {
  const { hooks, history, deliver, project } = await recallFixture();
  await deliver("one");
  const prior = await project();
  assert.deepEqual(prior, [["one", `one fact\n\n${emptyRefresh}`]]);
  await deliver("two");
  await project();
  await deliver("refresh");
  const shown = [...prior, ["two", "two fact"], ["refresh"]];
  assert.deepEqual(await project(), shown);
  assert.deepEqual(await project(hooks.compaction), shown);
  history.length = 0;
  await deliver("after");
  assert.deepEqual(await project(), [["after", `after fact\n\n${emptyRefresh}`]]);
});
