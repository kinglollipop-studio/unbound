import assert from "node:assert/strict";
import { test } from "node:test";
import { idleTaskTree } from "./quiet-view.mjs";
import { workerPagesFixture } from "./worker-cases.mjs";

import { answered, firstSentence, mentions, onlyWaits, quietFor, reminder, setupUpdates, heldOver, tells } from "./updates.mjs";

const pause = (ms = 15) => new Promise((resolve) => setTimeout(resolve, ms));
const clone = (value) => (value === undefined ? undefined : JSON.parse(JSON.stringify(value)));

/** Storage of a version that has kept failures all along, so one from before this world still counts. */
const inService = () => new Map([["failures-since", 0]]);
const nativeReportID = (at, index = 0) => "msg_" + ((at * 4096 + index) % (2 ** 48)).toString(16).padStart(12, "0") + "FixtureReportA";

/** A coordinator ("root") with workers, driven by the same events and hooks OpenCode sends. */
async function world({ options = {}, check, copies = 1, store = new Map(), old, sessions = { root: { id: "root" } }, messages = [], children, failGet } = {}) {
  delete globalThis[Symbol.for("unbound.updates")];
  if (old) globalThis[Symbol.for("unbound.updates")] = { queue: Promise.resolve(), running: new Set(), noted: new Map(),
    taskSettlement: { scanning: true, inventory: new Promise(() => {}) } };
  const notes = [], pushes = [], hooks = [], streams = [], reads = [];
  const cards = new Map();
  let durableRoot;
  let nativeID = 0;
  let unavailableKey, contextNotes;
  const context = () => ({
    storage: {
      get: async (key) => { if (key === unavailableKey) throw new Error("storage unreadable"); return clone(store.get(key)); },
      set: async (key, value) => void store.set(key, clone(value)),
      remove: async (key) => void store.delete(key),
      scan: async ({ prefix }) => {
        if (prefix === unavailableKey) throw new Error("storage unreadable");
        return { entries: [...store].filter(([key]) => key.startsWith(prefix)).map(([key, value]) => ({ key, value: clone(value) })) };
      },
    },
    permission: { list: async () => [] },
    session: {
      form: { list: async () => [] },
      get: async ({ sessionID }) => {
        if (failGet?.(sessionID)) throw new Error("fixture read failed");
        return clone(sessions[sessionID]);
      },
      list: async (query) => {
        if (children && (query.parentID === "root" || query.cursor)) return children(query);
        const data = clone(Object.values(sessions).filter((session) => session.parentID === query.parentID));
        return { data: query.order === "asc" ? data.reverse() : data };
      },
      update: async ({ sessionID, metadata }) => void (sessions[sessionID].metadata = metadata),
      context: async ({ sessionID }) => {
        reads.push(sessionID);
        if (sessions[sessionID]?.unreadable) throw new Error("unreadable");
        return clone(sessionID === "root" ? messages : sessions[sessionID]?.messages ?? []);
      },
      synthetic: async ({ text, metadata }) => { notes.push(text); messages.push({ type: "synthetic", time: { created: Date.now() }, text, metadata }); },
      hook: async (name, run) => void hooks.push([name, run]),
    },
    event: {
      async *subscribe() {
        const queue = [];
        let wake;
        streams.push((event) => { queue.push(event); wake?.(); });
        for (;;) {
          while (queue.length) yield queue.shift();
          await new Promise((resolve) => (wake = resolve));
        }
      },
    },
    experimental: { push: { send: async (push) => void pushes.push(push), hook: async (name, run) => void hooks.push([`push.${name}`, run]) } },
  });
  const running = [];
  const graceSeconds = { needs_you: 0.05, failed: 0.05, stalled: 0.05, result: 0.05 };
  const acknowledgeTask = async ({ id, time: { idle } }) => {
    if (cards.has(id)) return false;
    sessions[id].time.viewed = Math.max(sessions[id].time.viewed ?? 0, idle);
    return true;
  };
  const settlementPage = async (path) => ({ data: clone(path === "/api/session" ? Object.values(sessions)
    : path.includes("/root/") ? [...(durableRoot ?? messages)].reverse() : [...(sessions[path.split("/")[3]]?.messages ?? [])].reverse()) });
  const copy = async () => { const one = await setupUpdates(context(), { graceSeconds, acknowledgeTask, settlementPage, ...options }, check); running.push(one); return one; };
  for (let n = 0; n < copies; n++) await copy();
  await pause(1);
  const emit = async (type, data, id) => {
    const [, outcome] = type.match(/^session\.execution\.(succeeded|failed|interrupted)$/) ?? [];
    // Old enough that it isn't mistaken for one that stopped a moment ago.
    if (outcome) Object.assign(sessions[data.sessionID], { outcome, time: { ...sessions[data.sessionID].time, idle: (sessions[data.sessionID].time?.idle ?? Date.now() - 60_000) + 1 } });
    if (type === "permission.asked") cards.set(data.sessionID, data.id);
    if (type === "permission.replied") for (const [key, value] of cards) if (value === data.requestID) cards.delete(key);
    for (const send of streams) send({ ...(id !== undefined && { id }), type, data, ...(outcome === "succeeded" && { created: sessions[data.sessionID].time.idle }) });
    await pause(2);
  };
  const run = (name, event) => Promise.all(hooks.filter(([hook]) => hook === name).map(([, hook]) => hook(event)));
  return {
    sessions, messages, notes, pushes, reads, store, streams, updates: running[0], emit, copy,
    get contextNotes() { return contextNotes; },
    breakStorage: (key) => { unavailableKey = key; },
    worker(id, title, agent = "general", parentID = "root") { sessions[id] = { ...sessions[id], id, title, agent, parentID }; return emit("session.execution.started", { sessionID: id }); },
    /** The worker's turn ends, possibly with work it started still running. */
    async done(id, background = []) {
      await run("experimental.idle", { sessionID: id, background });
      await emit("session.execution.succeeded", { sessionID: id });
    },
    fail: (id, message, eventID) => emit("session.execution.failed", { sessionID: id, error: { message } }, eventID),
    /** Whether OpenCode's own alert for a turn that just ended reaches the phone. */
    async alerts(outcome = "failed") {
      const event = { type: "turn", sessionID: "root", data: { outcome }, skip: false };
      await run("push.send", event);
      return !event.skip;
    },
    /** The worker's own report, as OpenCode adds it to the coordinator's conversation. */
    report: (id, text = "", state = "completed") => void messages.push({ type: "synthetic", id: `report-${id}`, time: { created: Date.now() }, metadata: { source: "subagent", childID: id, state }, text: `<background-result kind="subagent">\n${text}\n</background-result>` }),
    context: async () => {
      const event = { sessionID: "root", system: [], messages: messages.map(({ id, text, metadata }) => ({ id, metadata, content: [{ type: "text", text }] })) };
      return run("context", event).then(() => event);
    },
    async succeedWithReports(reply = "<quiet>No update.</quiet>", { outcome = "succeeded", background = [], admitted = () => true, afterProjection } = {}) {
      const root = sessions.root;
      const project = () => {
        // The old update-delivery tests use human-readable fixture IDs; native completions have stock IDs.
        for (const [index, message] of messages.entries()) {
          if (message.metadata?.source === "subagent") {
            const id = message.metadata.childID;
            if (message.id?.startsWith("report-")) message.id = nativeReportID(message.time.created, index);
            message.text = message.text.replace('kind="subagent">', `kind="subagent" sessionID="${id}" state="completed">`)
              .replace('kind="subagent" state="running">', `kind="subagent" sessionID="${id}" state="running">`);
          }
        }
        const projected = messages.filter(admitted).map(({ id, text, metadata }) => ({ id, metadata, content: [{ type: "text", text }] }));
        return run("context", { sessionID: "root", system: [], messages: projected });
      };
      await project();
      const previous = [...messages];
      await afterProjection?.(project);
      if (messages.some(({ type }) => type === "compaction")) {
        const retained = new Set(messages);
        durableRoot = [...previous.filter((row) => !retained.has(row)), ...messages];
      }
      for (const row of durableRoot ?? messages) if (row.metadata?.source === "subagent")
        for (const send of streams) send({ type: "session.inbox.enqueued", data: { sessionID: "root", item: { type: "synthetic", payload: { metadata: row.metadata } } } });
      messages.push({ type: "assistant", finish: "stop", content: [{ type: "text", text: reply }], time: { completed: Date.now() } });
      await run("experimental.idle", { sessionID: "root", background });
      const id = `evt_fixture${++nativeID}`, created = Date.now();
      root.time = { idle: created };
      messages.push({ type: "idle", id: id.replace(/^evt_/, "msg_"), outcome, time: { created } });
      root.outcome = outcome;
      if (durableRoot) durableRoot = [...durableRoot, ...messages.slice(-2)];
      for (const send of streams) send({ type: `session.execution.${outcome}`, data: { sessionID: "root" }, id, created });
      await pause(8);
    },
    owner: (text) => void messages.push({ id: `owner-${messages.length}`, type: "user", time: { created: Date.now() }, text }),
    step: (first = true) => {
      const event = { sessionID: "root", first, messages: [] };
      return run("experimental.step", event).then(() => event.messages);
    },
    react: (emoji, answer) => void messages.push({ type: "synthetic", time: { created: Date.now() }, text: emoji, metadata: { source: "unbound-reaction", "unbound.reaction": { emoji, ...(answer ? { answer } : {}) } } }),
    /** Makes every update old enough to be due. */
    due: () => { for (const [key, item] of store) store.set(key, { ...item, at: item.at - 600_000 }); },
    ask: (id, per) => emit("permission.asked", { id: per, sessionID: id, action: "shell", resources: ["git push -f"] }),
    /** One coordinator turn. Returns the reminder it gets for leaving something out, if any. */
    async turn(reply, background = []) {
      const before = notes.length;
      await emit("session.execution.started", { sessionID: "root" });
      const step = { sessionID: "root", first: true, messages: [] };
      await run("experimental.step", step);
      messages.push({ type: "assistant", time: { completed: Date.now() }, content: [{ type: "text", text: reply }] });
      await run("experimental.idle", { sessionID: "root", background });
      if (notes.length === before) await emit("session.execution.succeeded", { sessionID: "root" });
      contextNotes = step.messages;
      return { context: step.messages.map((message) => message.text), reminder: notes.slice(before)[0] };
    },
    /** A reply in the middle of a turn, hidden by a compaction before the turn ends. */
    async saysThenCompacts(reply) {
      messages.push({ type: "assistant", time: { completed: Date.now() }, content: [{ type: "text", text: reply }] });
      await run("experimental.step", { sessionID: "root", first: false, messages: [] });
      messages.length = 0;
      await run("experimental.idle", { sessionID: "root", background: [] });
    },
    stop: () => running.forEach((copy) => copy.stop()),
  };
}

test("a request raised while the owner talks about something else is not lost", async () => {
  const w = await world({ options: { graceSeconds: { needs_you: 9, failed: 9, result: 9 } } });
  await w.worker("a", "Publish the release branch");
  await w.ask("a", "per_1");
  w.due();
  const turn = await w.turn("The weather looks fine for Saturday.");
  assert.match(turn.context[0], /Publish the release branch/);
  assert.match(turn.reminder, /Publish the release branch.*needs the owner/);
  assert.equal((await w.turn("**Publish the release branch** needs your permission to force-push.")).reminder, undefined);
  assert.equal((await w.updates.open())[0].told, true);
  w.stop();
});

test("an existing grouped note links verified direct children, not ambiguous titles or descendants", async () => {
  const w = await world({ options: { news: false, graceSeconds: { needs_you: 9, result: 9 } } });
  try {
    const title = 'Publish "Nightly"  `Preview` without changing the exact native task title';
    await w.worker("direct", title); await w.ask("direct", "per_direct");
    await w.worker("one", "Same label"); await w.ask("one", "per_one");
    await w.worker("two", "same label"); await w.ask("two", "per_two");
    await w.worker("nested", "Review permissions", "general", "direct"); await w.ask("nested", "per_nested");
    await w.worker("done", "Check Windows signing"); await w.done("done");
    await w.worker("active", "Check active packaging"); await w.done("active");
    await w.done("active", [{ kind: "shell", sessionID: "active", command: "test" }]);
    w.report("active", "The first check passed.");
    w.due();
    await w.turn("I'll check on the next step.");
    const note = w.messages.findLast(({ metadata }) => metadata?.source === "unbound-updates");
    assert.deepEqual(note.metadata["unbound.taskLinks"], { version: 1, items: [
      { section: "needs", childID: "direct", titleAtReport: title },
      { section: "done", childID: "done", titleAtReport: "Check Windows signing" },
    ] });
    assert.equal(note.metadata["unbound.ledgerReturn"], true);
    assert.ok(note.text.includes(`${title}: needs the owner`));
    assert.match(note.text, /Review permissions.*needs the owner/);
    assert.match(note.text, /Check active packaging: reported back/);
    assert.match(note.text, /Needs you[\s\S]*Done[\s\S]*Still working/);
  } finally { w.stop(); }
});

test("an early history failure must not suppress the later check for a reply owed to another session", async () => {
  const w = await world({ messages: [{ type: "user", metadata: { sessionOrigin: { sessionID: "ses_peer" } } }] });
  try {
    let reads = 0;
    Object.defineProperty(w.sessions.root, "unreadable", { get: () => ++reads === 1 });
    const notes = await w.step();
    assert.ok(notes.some(({ metadata }) => metadata?.["unbound.repliesTo"]?.includes("ses_peer")));
  } finally { w.stop(); }
});

test("a live native question and approval both exclude their busy task from working links", async () => {
  const w = await world({ options: { news: { quietLines: true }, graceSeconds: { needs_you: 30 } } });
  try {
    for (const id of ["live", "form", "approval"]) {
      await w.worker(id, id);
      w.sessions[id].time = { busy: Date.now(), idle: 0 };
    }
    await w.emit("form.created", { form: { id: "frm_fixture", sessionID: "form", title: "Choose" } });
    await w.ask("approval", "per_fixture");
    await w.turn("This is still being checked.");
    assert.deepEqual(w.contextNotes.find(({ metadata }) => metadata?.source === "unbound-movement").metadata["unbound.taskLinks"],
      { version: 1, items: [{ section: "working", childID: "live", titleAtReport: "live" }] });
  } finally { w.stop(); }
});

for (const quietLines of [false, true]) {
  for (const checker of [false, true]) {
    test(`a blocked sibling cannot hide a completed audit from the existing turn (quiet=${quietLines}, checker=${checker})`, async () => {
      let calls = 0;
      const w = await world({
        options: { news: { quietLines }, graceSeconds: { needs_you: 30, result: 30 } },
        check: checker ? async () => { calls++; return true; } : undefined,
      });
      try {
        const title = "Audit conveyor routing", receipt = "Cobalt manifests contain 17 mismatched bay labels.";
        await w.worker("signing", "Notarize the Apple package");
        w.sessions.signing.time = { busy: Date.now(), idle: 0 };
        await w.ask("signing", "per_signing");
        await w.worker("audit", title);
        await w.done("audit");
        w.report("audit", receipt);
        const original = await w.context();
        assert.equal(original.system.filter(({ text }) => text.includes(title)).length, 1);
        assert.equal(original.messages.find(({ id }) => id === "report-audit").content[0].text,
          `<background-result kind="subagent">\n${receipt}\n</background-result>`);
        const { context } = await w.turn(quietLines ? "<quiet>No update.</quiet>" : "The Apple package is waiting.");
        assert.equal(context.filter((text) => text.includes(title)).length, 1);
        const pending = await w.updates.open();
        assert.ok(pending.some(({ taskID, kind, told }) => taskID === "signing" && kind === "needs_you" && !told));
        assert.ok(pending.some(({ taskID, kind, told }) => taskID === "audit" && kind === "result" && !told));
        assert.equal(calls, 0);
        assert.deepEqual(w.notes, []);
        w.messages.push({ type: "idle" });
        assert.deepEqual((await w.context()).system, []);
        await w.worker("audit", title);
        w.report("audit", receipt);
        assert.deepEqual((await w.context()).system, []);
      } finally { w.stop(); }
    });
  }
}

test("an existing grouped note uses current idle-hook jobs as positive evidence of working", async () => {
  const w = await world({ options: { news: false, graceSeconds: { result: 9 } } });
  try {
    await w.worker("active", "Check active packaging"); await w.done("active");
    w.report("active", "The first check passed.");
    w.due();
    await w.turn("I'll look at the next step.", [{ kind: "subagent", sessionID: "root", childSessionID: "active" }]);
    const note = w.messages.findLast(({ metadata }) => metadata?.source === "unbound-updates");
    assert.deepEqual(note.metadata["unbound.taskLinks"], { version: 1, items: [
      { section: "working", childID: "active", titleAtReport: "Check active packaging" },
    ] });
  } finally { w.stop(); }
});

test("an idle coordinator is woken once, even with a copy of the plugin per folder", async () => {
  const w = await world({ copies: 3 });
  await w.worker("a", "Publish the release branch");
  await w.ask("a", "per_1");
  await pause(90);
  assert.equal(w.notes.length, 1);
  w.stop();
});

test("a quick answer on the card needs no message", async () => {
  const w = await world();
  await w.worker("a", "Publish the release branch");
  await w.ask("a", "per_1");
  await w.emit("permission.replied", { sessionID: "a", requestID: "per_1", reply: "once" });
  await pause(90);
  assert.deepEqual([w.notes.length, (await w.updates.open()).length], [0, 0]);
  w.stop();
});

test("a worker that fails after its approval is reported", async () => {
  const w = await world();
  await w.worker("a", "Publish the release branch");
  await w.ask("a", "per_1");
  await w.turn("Publish the release branch needs your approval.");
  await w.emit("permission.replied", { sessionID: "a", requestID: "per_1", reply: "once" });
  await w.fail("a", "Remote rejected the push");
  await pause(90);
  assert.match(w.notes.at(-1), /Publish the release branch: failed: Remote rejected the push/);
  assert.equal((await w.turn("Publish the release branch is done.")).reminder !== undefined, true);
  assert.equal((await w.turn("Publish the release branch failed: the remote rejected it.")).reminder, undefined);
  w.stop();
});

test("several tasks finishing together give one reminder with only the missing ones", async () => {
  const w = await world({ options: { graceSeconds: { result: 9 } } });
  for (const [id, title] of [["a", "Fix the login crash"], ["b", "Update the icons"], ["c", "Write migration tests"]]) await w.worker(id, title);
  for (const id of ["a", "b", "c"]) await w.done(id);
  w.due();
  const { reminder } = await w.turn("I fixed the login crash, and the icons are updated.");
  assert.match(reminder, /Write migration tests/);
  assert.doesNotMatch(reminder, /login|icons/);
  assert.equal((await w.turn("Something else.")).reminder, undefined, "a finished task is brought up once");
  w.stop();
});

test("a reported result, a lookup, and a worker's own helper cause nothing", async () => {
  const w = await world();
  await w.worker("a", "Fix the login crash");
  await w.worker("b", "Find the login code", "explore");
  await w.worker("c", "Read the crash log", "general", "a");
  for (const id of ["b", "c", "a"]) await w.done(id);
  assert.equal((await w.turn("The login crash is fixed.")).reminder, undefined);
  await pause(90);
  assert.equal(w.notes.length, 0);
  w.stop();
});

test("the owner hears directly when reminders do not work", async () => {
  const w = await world({ options: { graceSeconds: { needs_you: 9 } } });
  await w.worker("a", "Publish the release branch");
  await w.ask("a", "per_1");
  w.due();
  for (const reply of ["One.", "Two.", "Three.", "Four."]) await w.turn(reply);
  assert.equal(w.notes.length, 2);
  assert.equal(w.pushes.length, 1);
  assert.equal(w.pushes[0].attention, true);
  w.stop();
});

test("an update survives a restart, and quiet hours hold it", async () => {
  const first = await world({ options: { graceSeconds: { result: 9 } } });
  await first.worker("a", "Fix the login crash");
  await first.done("a");
  first.stop();
  const quiet = await world({ store: first.store, options: { quiet: async () => 60_000 } });
  await pause(90);
  assert.equal(quiet.notes.length, 0);
  quiet.stop();
  const next = await world({ store: first.store });
  await pause(90);
  assert.equal(next.notes.length, 1);
  next.stop();
});

test("a task renamed along the way counts under either name, and a reminder says what it was about", async () => {
  const finish = async (reply) => {
    const w = await world({ options: { graceSeconds: { needs_you: 9, failed: 9, result: 9 } } });
    await w.worker("a", "Build the Lantern plugin");
    await w.done("a");
    w.sessions.a.title = "Build the Harbor plugin";
    w.sessions.a.metadata = { "unbound.summary": { text: "The plugin is ready for a first look.", at: 1 } };
    w.due();
    const { reminder } = await w.turn(reply);
    w.stop();
    return reminder;
  };
  assert.equal(await finish("The Harbor plugin build is finished and ready for a first look."), undefined);
  assert.equal(await finish("The Lantern plugin build is finished and ready for a first look."), undefined);
  assert.match(await finish("Dinner is at seven."), /Build the Harbor plugin: reported back: The plugin is ready for a first look\./);
});

test("a short reply that passes on the report counts, whatever the task is called", async () => {
  const hear = async (report, reply) => {
    const w = await world({ options: { graceSeconds: { needs_you: 9, failed: 9, result: 9 } } });
    await w.worker("a", "Review the old installation");
    await w.done("a");
    w.report("a", report);
    const { reminder } = await w.turn(reply);
    w.stop();
    return reminder === undefined;
  };
  const report = "Packaging correction verified. The installer, the catalog and the installation guide now match.";
  assert.equal(await hear(report, "An independent check confirmed the installer, catalog and guide all match."), true);
  assert.equal(await hear(report, "Dinner is at seven."), false);
  assert.equal(await hear(report, "I'm still working on the installer, the catalog and the guide."), false);
  // Waiting is no result, so there is nothing to tell.
  assert.equal(await hear("I'll wait for the new plugin commit.", "Dinner is at seven."), true);
  assert.equal(await hear("The export failed, so I'm waiting for a new key.", "Dinner is at seven."), false);
});

test("a pure wait is not a result, but mixed reports are kept", () => {
  for (const wait of ["Waiting for the replacement certificate.", "I'll wait for the new plugin commit.", "Standing by. Waiting on signing."]) {
    assert.equal(onlyWaits(wait), true, wait);
  }
  for (const report of [
    "The cobalt manifests contain mismatched labels. Waiting for the certificate.",
    "Waiting for the certificate; the cobalt manifests contain mismatched labels.",
    "Waiting for the certificate, but the cobalt manifests contain mismatched labels.",
    "The cobalt manifests contain mismatched labels and I'm waiting for the certificate.",
    "Waiting for the certificate and the inspection uncovered mismatched labels.",
  ]) assert.equal(onlyWaits(report), false, report);
});

for (const separator of [" ", "\n"]) {
  test(`a delivered audit stays delivered next to a separate approval (${JSON.stringify(separator)})`, async () => {
    const w = await world({ options: { news: { quietLines: true }, graceSeconds: { needs_you: 30, result: 30 } } });
    try {
      await w.worker("apple", "Notarize the Apple package");
      w.sessions.apple.time = { busy: Date.now(), idle: 0 };
      await w.ask("apple", "per_signing");
      await w.worker("audit", "Audit conveyor routing");
      await w.done("audit");
      w.report("audit", "Audit conveyor routing complete. Cobalt manifests contain exactly 17 mismatched bay labels. Still waiting for the signing window.");
      w.owner("What did the audit find?");
      const reply = `Audit conveyor routing: 17 bays had mislabeled manifests.${separator}Apple is still waiting for approval.`;
      assert.equal((await w.turn(reply)).reminder, undefined);
      assert.deepEqual((await w.updates.open()).map(({ id }) => id), ["per_signing"]);
      await w.emit("permission.replied", { sessionID: "apple", requestID: "per_signing", reply: "reject" });
      await w.emit("session.execution.interrupted", { sessionID: "apple", reason: "user" });
      w.messages.push({ type: "idle" });
      w.owner("Keep the placeholder green.");
      assert.equal((await w.turn("The placeholder is green.")).reminder, undefined);
      assert.deepEqual(await w.updates.open(), []);
    } finally { w.stop(); }
  });
}

test("one turn keeps distinct returns alongside owner input and a later urgent failure", async () => {
  const w = await world({ options: { news: { quietLines: true }, graceSeconds: { needs_you: 30, result: 30, failed: 30 } } });
  try {
    await w.worker("approval", "Sign the Apple package");
    w.sessions.approval.time = { busy: Date.now(), idle: 0 };
    await w.ask("approval", "per_waiting");
    await w.worker("alpha", "Audit conveyor routing"); await w.done("alpha");
    w.report("alpha", "Cobalt manifests contain seventeen mismatched bay labels.");
    w.owner("Keep the draft green.");
    await w.worker("beta", "Inspect release manifests"); await w.done("beta");
    w.report("beta", "Manifest R7 lacks the Windows installer checksum.");
    await w.worker("failure", "Validate release schema"); await w.fail("failure", "Rejected schema.");
    w.report("failure", "Rejected schema.", "error");
    const request = await w.context();
    assert.equal(request.system.length, 1);
    assert.match(request.system[0].text, /Audit conveyor routing[\s\S]*Inspect release manifests/);
    assert.ok(request.messages.some(({ content }) => content[0].text === "Keep the draft green."));
    assert.ok(request.messages.some(({ content }) => content[0].text.includes("Rejected schema.")));
    w.messages.push({ type: "idle" });
    assert.deepEqual((await w.context()).system, []);
  } finally { w.stop(); }
});

test("a later return adds only the result not already surfaced in the turn", async () => {
  const w = await world({ options: { news: { quietLines: true }, graceSeconds: { needs_you: 30, result: 30, failed: 30 } } });
  try {
    await w.worker("approval", "Sign the Apple package");
    w.sessions.approval.time = { busy: Date.now(), idle: 0 };
    await w.ask("approval", "per_waiting");
    await w.worker("failure", "Validate release schema"); await w.fail("failure", "Rejected schema.");
    w.report("failure", "Rejected schema.", "error");
    await w.worker("alpha", "Audit conveyor routing"); await w.done("alpha");
    w.report("alpha", "Cobalt manifests contain seventeen mismatched bay labels.");
    const shown = (await w.step()).find(({ metadata }) => metadata?.source === "unbound-result-return");
    assert.match(shown.text, /Audit conveyor routing/);
    w.messages.push({ ...shown, id: "already-shown", type: "synthetic" });
    w.owner("Keep the draft green.");
    await w.worker("beta", "Inspect release manifests"); await w.done("beta");
    w.report("beta", "Manifest R7 lacks the Windows installer checksum.");
    const request = await w.context();
    assert.equal(request.system.length, 1);
    assert.match(request.system[0].text, /Inspect release manifests/);
    assert.doesNotMatch(request.system[0].text, /Audit conveyor routing|Rejected schema/);
    assert.ok(request.messages.some(({ content }) => content[0].text === shown.text));
    assert.deepEqual(w.notes, []);
  } finally { w.stop(); }
});

test("one reply can cover a batch of results, and a reminder is never repeated for them", async () => {
  const start = async () => {
    const w = await world({ options: { graceSeconds: { needs_you: 9, failed: 9, result: 9 } } });
    for (let n = 0; n < 24; n++) { await w.worker(`p${n}`, `Convert part ${n} of the archive`); await w.done(`p${n}`); w.report(`p${n}`, "Converted."); }
    return w;
  };
  let w = await start();
  const results = Array.from({ length: 24 }, (_, n) => `Convert part ${n} of the archive: converted and checked.`).join("\n");
  assert.equal((await w.turn(results)).reminder, undefined);
  assert.equal((await w.updates.open()).length, 0);
  w.stop();
  w = await start();
  assert.match((await w.turn("Dinner is at seven.")).reminder, /part 23 of the archive/);
  assert.equal((await w.turn("The archive work went well.")).reminder, undefined);
  assert.equal((await w.updates.open()).length, 0, "the coordinator was asked once and has answered");
  w.stop();
});

test("wording is matched by task name and what happened", () => {
  const item = { title: "Fix the login crash", kind: "needs_you" };
  assert.equal(mentions(item, "The login crash fix is waiting for your approval."), true);
  assert.equal(mentions(item, "The login crash fix is going well."), false);
  assert.equal(mentions(item, "The login crash fix asked for permission. I passed along your yes, so no action is needed."), false);
  assert.equal(mentions({ ...item, kind: "failed" }, "I couldn’t fix the login crash."), true);
  assert.equal(mentions({ ...item, kind: "result" }, "Dinner is at seven."), false);

  // A stopped search is a result too, even when the coordinator goes on to say what it will do next.
  const search = { title: "Find the sample catalog export", kind: "result" };
  assert.equal(mentions(search, "The search for sample-catalog.csv has stopped. I'll wait for another copy."), true);
  assert.equal(mentions(search, "I'm still checking the sample export folder for sample-catalog.csv."), false);
  assert.equal(mentions(search, "The backup has stopped. I'll start it again later."), false);
});

test("a finding from another plugin is told once and not added again", async () => {
  const w = await world();
  await w.worker("w1", "Import the photos");
  const finding = { sessionID: "w1", kind: "stalled", key: "quiet:w1:1", note: "no activity for 20 minutes" };
  assert.equal(await w.updates.add(finding), true);
  assert.equal(await w.updates.add(finding), false);
  await pause(80);
  assert.equal(w.notes.length, 1);
  assert.equal(w.messages.findLast(({ metadata }) => metadata?.source === "unbound-updates").metadata["unbound.ledgerReturn"], true);
  assert.match(w.notes[0], /Import the photos: may have been left unfinished: no activity for 20 minutes/);
  assert.equal((await w.turn("Import the photos had stopped partway, so I restarted it.")).reminder, undefined);
  assert.equal(await w.updates.add(finding), false);
  assert.deepEqual(w.pushes, []);
  w.stop();
});

test("a worker that starts again is not reported, and a main conversation can be", async () => {
  const w = await world();
  await w.worker("w1", "Import the photos");
  await w.updates.add({ sessionID: "w1", kind: "stalled", key: "quiet:w1:1", note: "quiet" });
  await w.emit("session.execution.started", { sessionID: "w1" });
  await pause(80);
  assert.deepEqual(w.notes, []);
  await w.updates.add({ sessionID: "root", kind: "stalled", key: "answer:root:1", title: "Hosting choice", note: "the owner chose Hetzner and nothing followed" });
  await pause(80);
  assert.match(w.notes[0], /Hosting choice: may have been left unfinished/);
  assert.equal(await w.updates.add({ sessionID: "gone", kind: "stalled", key: "x", note: "x" }), false);
  w.stop();
});

test("work that only may be unfinished is checked first, and the owner isn't told old news again", async () => {
  const w = await world();
  await w.turn("The photo import is finished, and all 212 photos are in the album.");
  await w.updates.add({ sessionID: "root", kind: "stalled", key: "unfinished:root:1", title: "Photo album", note: "stopped here, and nothing is running" });
  await pause(80);
  assert.match(w.notes[0], /Photo album: may have been left unfinished[^]*If nothing is left, or the owner already knows, end with one short line/);
  assert.doesNotMatch(w.notes[0], /has not been told|Tell the owner now/);
  // It looked, found nothing left and stayed silent.
  assert.equal((await w.turn("")).reminder, undefined);
  assert.equal((await w.updates.open())[0].told, true);
  assert.deepEqual([w.notes.length, w.pushes.length], [1, 0]);
  w.stop();
});

test("real news and a guess in one reminder keep their own instructions", () => {
  const text = reminder([{ title: "Hosting choice", kind: "stalled" }, { title: "Publish the release", kind: "failed", detail: "no access" }]);
  assert.match(text, /has not been told about these worker updates:\n- Publish the release: failed: no access\n\nTell the owner now/);
  assert.match(text, /something left to do:\n- Hosting choice:/);
});

test("a request already on the list is not added twice", async () => {
  const w = await world();
  await w.worker("w1", "Publish the release branch");
  await w.ask("w1", "per_1");
  assert.equal(await w.updates.add({ sessionID: "w1", kind: "needs_you", key: "per_1", note: "waiting an hour" }), false);
  assert.equal((await w.updates.open()).length, 1);
  w.stop();
});

test("quiet hours can cross midnight and follow the owner's time zone", () => {
  const night = { quietOn: true, quietStart: "23:00", quietEnd: "08:00", timeZone: "America/New_York" };
  assert.equal(quietFor(night, new Date("2026-12-23T04:30:00Z")), 8.5 * 3_600_000);
  assert.equal(quietFor(night, new Date("2026-12-23T13:00:00Z")), 0);
  assert.equal(quietFor({ ...night, quietOn: false }, new Date("2026-12-23T04:30:00Z")), 0);
  assert.equal(quietFor({ ...night, quietStart: "13:00", quietEnd: "14:00" }, new Date("2026-12-23T18:15:00Z")), 45 * 60_000);
  assert.equal(quietFor(), 0);
  // Just after quiet hours, a brief that is due gets 15 minutes to report held updates first.
  const brief = { ...night, enabled: true, paused: false, briefOn: true };
  assert.equal(quietFor(brief, new Date("2026-12-23T12:30:00Z")), 45 * 60_000);
  assert.equal(quietFor(brief, new Date("2026-12-23T13:05:00Z")), 10 * 60_000);
  assert.equal(quietFor(brief, new Date("2026-12-23T13:15:00Z")), 0);
  assert.equal(quietFor({ ...brief, paused: true }, new Date("2026-12-23T13:05:00Z")), 0);
  assert.equal(quietFor({ ...brief, briefOn: false }, new Date("2026-12-23T13:05:00Z")), 0);
});

test("a reply counts even when the same turn is compacted before it ends", async () => {
  const w = await world({ options: { graceSeconds: { needs_you: 9, failed: 9, result: 9 } } });
  await w.worker("a", "Fix the login page");
  await w.done("a");
  await w.saysThenCompacts("Fix the login page is finished.");
  assert.equal(w.notes.length, 0);
  w.stop();
});

const FULL = "The numbers are in, and the smaller plan wins. It covers everything you use today, costs a third less each year, and keeps the same support hours. The larger one only pays off past forty seats, which you are nowhere near. I would switch at renewal.";

test("a hidden reply is not evidence that a worker's result was told", () => {
  const item = { kind: "result", taskID: "a", at: 100 };
  const report = { type: "synthetic", metadata: { source: "subagent", childID: "a" }, time: { created: 101 }, text: "The smaller plan costs a third less at renewal." };
  const response = (text) => ({ type: "assistant", content: [{ type: "text", text }] });
  assert.equal(answered(item, [report, response(`<quiet>${FULL}</quiet>`)]), false);
  const mixed = { type: "assistant", content: [{ type: "text", text: "Thanks." }, { type: "text", text: `<quiet>${FULL}</quiet>` }] };
  assert.equal(answered(item, [report, mixed]), false, "visible text beside a hidden part is not proof");
  assert.equal(answered(item, [report, response(FULL)]), true);
});

test("an answer that really folds does not settle a worker report through answered", () => {
  const item = { kind: "result", taskID: "a", at: 100 };
  const wake = { type: "synthetic", metadata: { source: "subagent", childID: "a", state: "completed" },
    time: { created: 101 }, text: "The smaller plan costs a third less at renewal." };
  const reply = { type: "assistant", id: "answer", finish: "stop",
    content: [{ type: "text", text: FULL + "\n<quiet>No update.</quiet>" }] };
  const before = { id: "before", type: "idle", outcome: "succeeded" };
  const end = { id: "end", type: "idle", outcome: "succeeded" };
  assert.equal(answered(item, [before, wake, reply], true), false, "do not settle before the outcome");
  assert.equal(answered(item, [before, wake, reply, end], true), false, "folded prose was never delivered");
  assert.equal(answered(item, [before, wake, { type: "synthetic", metadata: { source: "unbound-result-return" } }, reply, end], true), true);
});

test("folded prose cannot silently mark a pending failure told through said", async () => {
  const w = await world({ options: { quietLines: true, graceSeconds: { failed: 9 } } });
  try {
    await w.worker("backup", "Backup");
    await w.fail("backup", "disk full", "evt_backup");
    w.messages.push({ type: "idle", id: "before", outcome: "succeeded", time: { created: Date.now() } });
    w.report("other", "No change.");
    await w.succeedWithReports("The backup failed: disk full.\n<quiet>No update.</quiet>");
    assert.deepEqual((await w.updates.open()).map(({ taskID, kind }) => [taskID, kind]), [["backup", "failed"]]);
    w.due();
    for (const reply of ["One.", "Two.", "Three."]) await w.turn(reply);
    assert.equal(w.notes.filter((note) => note.includes("Backup: failed: disk full")).length, 2);
    assert.deepEqual(w.pushes.map(({ title, body }) => [title, body]), [["Backup", "Failed"]]);
  } finally { w.stop(); }
});

for (const status of ["streaming", "running", "completed"]) {
  test(`a ${status} preamble that can still fold cannot settle a failure mid-turn`, async () => {
    const w = await world({ options: { quietLines: true, graceSeconds: { failed: 9 } } });
    try {
      await w.worker("backup", "Backup");
      await w.fail("backup", "disk full", "evt_backup");
      w.messages.push({ type: "idle", id: "before", outcome: "succeeded" });
      w.report("other", "No change.");
      const call = { type: "tool", id: "read_fixture", name: "read", state: { status } };
      const head = { type: "assistant", time: { created: Date.now() }, content: [{ type: "text", text: "The backup failed: disk full." }] };
      if (status !== "streaming") {
        head.finish = "tool-calls";
        head.content.push(call);
      }
      w.messages.push(head);
      await w.step(false);
      assert.deepEqual((await w.updates.open()).map(({ taskID }) => taskID), ["backup"]);
      if (status === "streaming") head.content.push(call);
      head.finish = "tool-calls";
      call.state.status = "completed";
      await w.succeedWithReports("I checked another sample.\n<quiet>No update.</quiet>");
      assert.deepEqual((await w.updates.open()).map(({ taskID }) => taskID), ["backup"]);
    } finally { w.stop(); }
  });
}

test("an idle boundary cannot make a folded preamble count under a separate quiet closer", async () => {
  const w = await world({ options: { quietLines: true, graceSeconds: { failed: 9 } } });
  try {
    await w.worker("backup", "Backup");
    await w.fail("backup", "disk full", "evt_backup");
    w.messages.push({ type: "idle", id: "before", outcome: "succeeded" });
    w.report("other", "No change.");
    w.messages.push({ type: "assistant", finish: "tool-calls", time: { created: Date.now() }, content: [
      { type: "text", text: "The backup failed: disk full." },
      { type: "tool", id: "read_fixture", name: "read", state: { status: "completed" } },
    ] });
    await w.succeedWithReports();
    await w.step(false);
    assert.deepEqual((await w.updates.open()).map(({ taskID }) => taskID), ["backup"]);
  } finally { w.stop(); }
});

test("ledger bookkeeping cannot stand in for delivery of a worker's result", () => {
  const item = { kind: "result", taskID: "audit", at: 1 };
  const receipt = "Cobalt manifests contain exactly seventeen mismatched labels.";
  const report = { type: "synthetic", metadata: { source: "subagent", childID: "audit" }, text: receipt, time: { created: 1 } };
  const check = { type: "synthetic", metadata: { source: "unbound-ledger", check: true } };
  const reply = { type: "assistant", content: [{ type: "text", text: receipt }] };
  assert.equal(answered(item, [report, check, reply]), false);
  assert.equal(answered(item, [report, reply, check]), true);
});

test("a delivered result does not settle another similarly named worker", async () => {
  const w = await world({ options: { graceSeconds: { result: 9 } } });
  try {
    await w.worker("one", "Convert part 1 of the archive");
    await w.worker("two", "Convert part 2 of the archive");
    await w.done("one"); await w.done("two");
    w.report("one", "Converted."); w.report("two", "Converted.");
    await w.turn("Convert part 1 of the archive: converted and checked.");
    assert.deepEqual((await w.updates.open()).map(({ taskID }) => taskID), ["two"]);
  } finally { w.stop(); }
});

test("a longer task title does not settle the worker with the shorter title", async () => {
  const w = await world({ options: { graceSeconds: { result: 9 } } });
  try {
    await w.worker("short", "Sign installer");
    await w.worker("long", "Sign installer for Windows");
    await w.done("short"); await w.done("long");
    w.report("short", "Certificate missing.");
    w.report("long", "Verified.");
    await w.turn("Sign installer for Windows: signed and verified.");
    assert.deepEqual((await w.updates.open()).map(({ taskID }) => taskID), ["short"]);
  } finally { w.stop(); }
});

test("an offered quick action is not a delivered worker result", async () => {
  const w = await world({ options: { graceSeconds: { result: 9 } }, check: async () => true });
  const offer = '<quick_action label="Sign installer">Sign installer</quick_action>';
  try {
    await w.worker("sign", "Sign installer");
    await w.done("sign");
    w.report("sign", "The certificate expired during code signing.");
    await w.turn(offer);
    assert.deepEqual((await w.updates.open()).map(({ taskID }) => taskID), ["sign"]);
    await w.turn(`Sign installer: the new certificate fixed the failure.\n${offer}`);
    assert.deepEqual(await w.updates.open(), []);
  } finally { w.stop(); }
});

for (const cause of ["context", "storage"]) {
  test(`a ${cause} read fault does not turn a visible owner answer into a failed execution`, async () => {
    let downstream = 0;
    const w = await world({ options: { news: { quietLines: true }, heldCard: async () => { downstream++; } } });
    try {
      w.owner("Is signing ready?");
      if (cause === "context") w.sessions.root.unreadable = true;
      else w.breakStorage("update:");
      await w.turn("Signing is ready; the installer was verified.");
      assert.equal(w.notes.length, 0);
      assert.equal(w.pushes.length, 0);
      assert.equal(downstream, 1);
    } finally { w.stop(); }
  });
}

test("visible small talk next to a hidden worker failure doesn't settle the failure", async () => {
  const w = await world({ options: { graceSeconds: { failed: 9 } } });
  try {
    await w.worker("a", "Build the signed installer");
    await w.fail("a", "Signing failed");
    w.report("a", "Signing failed");
    w.messages.push({ type: "assistant", time: { created: Date.now() }, content: [{ type: "text", text: "Thanks for the other update." }] });
    assert.match((await w.turn("<quiet>The signed installer build failed.</quiet>")).reminder, /Build the signed installer/);
  } finally { w.stop(); }
});

test("an owner's message that got nothing readable is answered, and asked for only once", async () => {
  const w = await world();
  try {
    w.owner("What failed?");
    await w.turn("<quiet>Upload a new certificate.</quiet>");
    assert.equal(w.notes.length, 1);
    assert.match(w.notes[0], /^<unheard>/);
    await w.turn("<quiet>No update.</quiet>");
    assert.equal(w.notes.length, 1);
    w.owner("And now?");
    await w.turn("The certificate expired. I am renewing it.");
    assert.equal(w.notes.length, 1);
  } finally { w.stop(); }
});

test("a request that was only just raised is left alone when a turn ends", async () => {
  const w = await world({ options: { graceSeconds: { needs_you: 0.1 } } });
  await w.worker("a", "Publish the release branch");
  await w.ask("a", "per_1");
  assert.equal((await w.turn("The weather looks fine for Saturday.")).reminder, undefined);
  await pause(130);
  assert.equal(w.notes.length, 1, "still open after its grace period");
  await pause(130);
  assert.equal(w.notes.length, 1);
  w.stop();
});

test("an update that comes due while the coordinator is busy is looked at again", async () => {
  const w = await world();
  await w.worker("a", "Publish the release branch");
  await w.emit("session.execution.started", { sessionID: "root" });
  await w.ask("a", "per_1");
  await pause(80);
  assert.equal(w.notes.length, 0);
  await w.emit("session.execution.interrupted", { sessionID: "root", reason: "user" });
  await pause(80);
  assert.equal(w.notes.length, 1);
  w.stop();
});

test("a reply conveying a task's result counts without repeating its title", async () => {
  const w = await world({ options: { graceSeconds: { result: 9 } } });
  await w.worker("a", "Compare hosting subscriptions");
  await w.done("a");
  w.report("a", "The smaller plan costs a third less at renewal.");
  assert.equal((await w.turn(FULL)).reminder, undefined);
  assert.equal((await w.updates.open()).length, 0);
  w.stop();
});

test("a full reply does not count for another task, a shared turn or the owner's question", async () => {
  for (const setup of [
    (w) => (w.report("a"), w.report("b")),
    (w) => (w.report("b"), w.report("a")),
    (w) => (w.report("a"), w.owner("What about the garden?")),
    (w) => (w.owner("What about the garden?"), w.report("a")),
    (w) => (w.report("a"), w.react("👍", true)),
    (w) => w.report("b"),
  ]) {
    const w = await world({ options: { graceSeconds: { result: 9 } } });
    await w.worker("a", "Rename photo albums");
    await w.worker("b", "Compare hosting subscriptions");
    await w.done("a");
    await w.done("b");
    setup(w);
    await w.turn(FULL);
    assert.ok((await w.updates.open()).some((item) => item.taskID === "a"));
    w.stop();
  }
  const w = await world({ options: { graceSeconds: { result: 9 } } });
  await w.worker("a", "Rename photo albums");
  await w.done("a");
  w.report("a");
  assert.match((await w.turn("Let me check that.")).reminder, /Rename photo albums/);
  w.stop();
});

const resolved = ({ sessions }, id) => sessions[id].time.viewed === sessions[id].time.idle || sessions[id].metadata?.["unbound.resolved"] === sessions[id].time.idle;

test("a successful native turn automatically resolves an admitted quiet result through a sibling's question", async () => {
  const w = await world({ options: { news: false } });
  try {
    await w.worker("a", "Check the fixture labels"); await w.done("a");
    await w.worker("b", "Check the fixture routes"); await w.done("b");
    await w.ask("b", "per_fixture");
    w.sessions.a.metadata = { unrelated: { stays: true } };
    w.report("a", "The five labels match.");
    await w.succeedWithReports();
    assert.equal(resolved(w, "a"), true);
    assert.equal(resolved(w, "b"), false);
    assert.deepEqual(w.sessions.a.metadata, { unrelated: { stays: true } });
    await w.worker("a", "Check a different fixture"); await w.done("a");
    assert.notEqual(w.sessions.a.metadata["unbound.resolved"], w.sessions.a.time.idle);
    w.report("a", "The four labels match.");
    w.messages.at(-1).id = "report-a-second";
    await w.succeedWithReports("The second fixture checks out.");
    assert.equal(resolved(w, "a"), true);
  } finally { w.stop(); }
});

test("only a succeeded coordinator ending after delivery can close a task", async () => {
  for (const outcome of ["failed", "succeeded"]) {
    const w = await world({ options: { news: false } });
    try {
      await w.worker("a", "Check the fixture labels"); await w.done("a");
      w.report("a", "The five labels match.");
      await w.succeedWithReports(undefined, { outcome, admitted: (message) => outcome === "failed" || message.type !== "synthetic" });
      assert.equal(resolved(w, "a"), outcome === "succeeded");
    } finally { w.stop(); }
  }
});

test("compaction after a projected report does not prevent confirmed resolution", async () => {
  const w = await world({ options: { news: false } });
  try {
    await w.worker("a", "Check fixtures"); await w.done("a");
    w.report("a", "The fixture check succeeded.");
    await w.succeedWithReports(undefined, { afterProjection: () => {
      w.messages.splice(0, w.messages.length, { type: "compaction" });
      w.sessions.a.messages = [{ type: "compaction" }];
    } });
    assert.equal(resolved(w, "a"), true);
  } finally { w.stop(); }
});

test("work restarted after the report was projected cannot inherit its resolution", async () => {
  const w = await world({ options: { news: false } });
  try {
    await w.worker("a", "Check fixtures"); await w.done("a");
    w.report("a", "The original fixture check succeeded.");
    await w.succeedWithReports(undefined, { afterProjection: async () => {
      await w.worker("a", "Check new fixtures"); await w.done("a");
      w.sessions.a.time.idle = w.messages.at(-1).time.created + 1;
    } });
    assert.equal(resolved(w, "a"), false);
  } finally { w.stop(); }
});

test("a lingering background record does not keep a handled success open", async () => {
  const w = await world({ options: { news: false } });
  try {
    await w.worker("a", "Check fixtures"); await w.done("a");
    w.report("a", "The fixture check succeeded.");
    const row = w.messages.at(-1);
    row.text = row.text.replace('kind="subagent">', 'kind="subagent" state="running">');
    await w.succeedWithReports();
    assert.equal(resolved(w, "a"), true);
  } finally { w.stop(); }
});

test("plain-text dependencies do not veto a succeeded coordinator turn", async () => {
  const w = await world({ options: { news: false } });
  try {
    for (const [id, text] of [
      ["failure", "I couldn't finish the build without the signing key."],
      ["approval", "The file is staged. Please approve the publish."],
      ["blocked", "The file is staged. I am blocked until you send the signing key."],
      ["send", "The build is staged. Send me the signing key so I can finish publishing."],
      ["complete", "The first build failed, but the fixed build passed."],
    ]) {
      await w.worker(id, `Fixture ${id}`); await w.done(id);
      w.report(id, text);
    }
    await w.succeedWithReports();
    assert.deepEqual(["failure", "approval", "blocked", "send", "complete"].map((id) => resolved(w, id)), [true, true, true, true, true]);
  } finally { w.stop(); }
});

test("inbox promotion cannot make a delayed old receipt represent a newer child run", async () => {
  const w = await world({ options: { news: false } });
  try {
    await w.worker("a", "Check fixtures"); await w.done("a");
    const original = w.sessions.a.time.idle;
    await w.worker("a", "Check newer fixtures"); await w.done("a");
    const soon = Date.now() - 500;
    w.sessions.a.time = { busy: soon - 500, idle: soon };
    w.sessions.a.messages = [
      { type: "idle", outcome: "succeeded", time: { created: original } },
      { type: "assistant", content: [{ type: "text", text: "The check passed." }] },
      { type: "idle", outcome: "succeeded", time: { created: soon } },
    ];
    w.report("a", "The check passed.");
    w.messages.at(-1).id = nativeReportID(original + 1);
    await w.succeedWithReports();
    assert.equal(resolved(w, "a"), false);
  } finally { w.stop(); }
});

test("a reused worker's early receipt can be tied to its exact latest final", async () => {
  const w = await world({ options: { news: false } });
  try {
    const at = Date.now(), old = at - 5000, launched = at - 4000, busy = launched + 15, idle = at - 3500;
    w.sessions.a = { id: "a", parentID: "root", outcome: "succeeded", time: { busy, idle }, messages: [
      { type: "idle", outcome: "succeeded", time: { created: old } },
      { type: "user", text: "Check the second fixture", time: { created: launched + 1 } },
      { type: "assistant", time: { completed: idle - 1 }, content: [{ type: "text", text: "The second check succeeded." }] },
      { type: "idle", outcome: "succeeded", time: { created: idle } },
    ] };
    w.messages.push({ type: "assistant", content: [{
      type: "tool", name: "subagent", time: { created: launched, ran: launched, completed: launched + 20 },
      state: { status: "completed", input: { prompt: "Check the second fixture" }, metadata: { sessionID: "a" } },
    }] });
    w.report("a", "The second check succeeded.");
    w.messages.at(-1).id = nativeReportID(launched + 2);
    await w.succeedWithReports();
    assert.equal(resolved(w, "a"), true);
  } finally { w.stop(); }
});

test("a compacted worker cannot reuse an earlier dispatch to certify a repeated prompt", async () => {
  const w = await world({ options: { news: false } });
  try {
    const at = Date.now(), launched = at - 4000, busy = launched + 50, idle = at - 3500;
    w.sessions.a = { id: "a", parentID: "root", outcome: "succeeded", time: { created: at - 20000, busy, idle }, messages: [
      { type: "compaction" },
      { type: "user", text: "Run the check again", time: { created: busy + 5 } },
      { type: "idle", outcome: "succeeded", time: { created: idle } },
    ] };
    w.messages.push({ type: "assistant", content: [{
      type: "tool", name: "subagent", time: { created: launched, ran: launched, completed: launched + 20 },
      state: { status: "completed", input: { prompt: "Run the check again" }, metadata: { sessionID: "a" } },
    }] });
    w.report("a", "The old check is done.");
    w.messages.at(-1).id = nativeReportID(launched + 2);
    await w.succeedWithReports();
    assert.equal(resolved(w, "a"), false);
  } finally { w.stop(); }
});

test("a second report after compaction preserves the first report in the same execution", async () => {
  const w = await world({ options: { news: false } });
  try {
    for (const id of ["a", "b"]) {
      await w.worker(id, `Check fixtures ${id}`); await w.done(id);
    }
    await w.succeedWithReports("Fixture prelude.");
    w.report("a", "The first check passed.");
    await w.succeedWithReports(undefined, { afterProjection: async (project) => {
      w.messages.splice(0, w.messages.length, { type: "compaction" });
      w.report("b", "The second check passed.");
      await project();
    } });
    assert.deepEqual(["a", "b"].map((id) => resolved(w, id)), [true, true]);
  } finally { w.stop(); }
});

test("a held receipt with a distinct latest final can close a reused worker", async () => {
  for (const identical of [false, true]) {
    const w = await world({ options: { news: false } });
    try {
      const at = Date.now(), old = at - 5000, idle = at - 3500;
      const reply = (text) => ({ type: "assistant", time: { completed: 1 }, content: [{ type: "text", text }] });
      w.sessions.a = { id: "a", parentID: "root", outcome: "succeeded", time: { busy: old + 50, idle }, messages: [
        reply(identical ? "Two results checked out." : "The first part of the check is finished."),
        { type: "idle", outcome: "succeeded", time: { created: old } },
        reply("Two results checked out."),
        { type: "idle", outcome: "succeeded", time: { created: idle } },
      ] };
      w.report("a", "Two results checked out.");
      w.messages.at(-1).id = nativeReportID(old - 10); // A job held across idle uses its original receipt ID.
      await w.succeedWithReports();
      assert.equal(resolved(w, "a"), !identical);
    } finally { w.stop(); }
  }
});

test("a fresh native activity check sees a descendant started after the parent snapshot", async () => {
  const children = new Map([["a", [{ id: "child", parentID: "a" }]], ["child", [{ id: "grandchild", parentID: "child" }]]]);
  const ctx = { session: { list: async ({ parentID }) => ({ data: children.get(parentID) ?? [] }) } };
  const read = (active, jobs) => async (path) => path.startsWith("/api/session/active") ? active : jobs;
  assert.equal(await idleTaskTree(ctx, read({}, []), "a"), true);
  assert.equal(await idleTaskTree(ctx, read({ grandchild: { type: "running" } }, []), "a"), false);
  assert.equal(await idleTaskTree(ctx, read({}, [{ kind: "codemode", sessionID: "grandchild" }]), "a"), false);
  assert.equal(await idleTaskTree(ctx, read({}, [{ persistent: true }]), "a"), true);
});

test("activity discovered while walking descendants is checked before the task can be viewed", async () => {
  const active = {};
  const ctx = { session: { list: async ({ parentID }) => {
    if (parentID === "a") {
      active.helper = { type: "running" };
      return { data: [{ id: "helper", parentID }] };
    }
    return { data: [] };
  } } };
  const read = async (path) => path.startsWith("/api/session/active") ? { ...active } : [];
  assert.equal(await idleTaskTree(ctx, read, "a"), false);
});

test("fresh activity cannot miss an active descendant created after its parent was listed", async () => {
  const sessions = { a: { id: "a", parentID: "root" }, late: { id: "late", parentID: "a" } };
  const ctx = { session: {
    list: async () => ({ data: [] }),
    get: async ({ sessionID }) => sessions[sessionID],
  } };
  const read = async (path) => path.startsWith("/api/session/active") ? { late: { type: "running" } } : [];
  assert.equal(await idleTaskTree(ctx, read, "a"), false);
});

test("idleTaskTree allows more than a hundred running sessions elsewhere and fetches each node once", async () => {
  const sessions = { task: { id: "task", parentID: "root" }, root: { id: "root", parentID: null } };
  const active = {};
  for (let n = 0; n < 180; n++) {
    sessions["run" + n] = { id: "run" + n, parentID: "root" };
    active["run" + n] = { type: "running" };
  }
  let gets = 0;
  const ctx = { session: {
    list: async () => ({ data: [] }),
    get: async ({ sessionID }) => { gets++; return sessions[sessionID]; },
  } };
  const read = async (path) => path.startsWith("/api/session/active") ? active : [];
  assert.equal(await idleTaskTree(ctx, read, "task"), true);
  assert.equal(gets, Object.keys(active).length + 1, "only the running sessions and their shared root are fetched");
  sessions.late = { id: "late", parentID: "task" };
  active.late = { type: "running" };
  assert.equal(await idleTaskTree(ctx, read, "task"), false);
});

test("idleTaskTree walks a descendant tree larger than one page without a fixed ceiling", async () => {
  const children = Array.from({ length: 140 }, (_, n) => ({ id: "kid" + n, parentID: "root" }));
  const ctx = { session: {
    list: async ({ parentID, cursor }) => {
      if (parentID && parentID !== "root") return { data: [] };
      const start = Number(cursor ?? 0);
      const data = children.slice(start, start + 100);
      const next = start + 100 < children.length ? String(start + 100) : undefined;
      return { data, ...(next ? { cursor: { next } } : {}) };
    },
    get: async () => { throw new Error("no extra sessions"); },
  } };
  const read = async (path) => path.startsWith("/api/session/active") ? {} : [];
  assert.equal(await idleTaskTree(ctx, read, "root"), true);
});

test("a completed native return can release a worker after its old background job stops", async () => {
  const w = await world({ options: { news: false } });
  try {
    await w.worker("a", "Check fixtures"); await w.done("a", [{ kind: "codemode", sessionID: "a" }]);
    w.report("a", "The final check passed.");
    await w.succeedWithReports();
    assert.equal(resolved(w, "a"), true);
  } finally { w.stop(); }
});

test("past receipt IDs do not make ordinary model requests re-read the transcript", async () => {
  const w = await world({ options: { news: false } });
  try {
    await w.worker("a", "Check fixtures"); await w.done("a");
    w.report("a", "The check passed.");
    await w.succeedWithReports();
    w.reads.length = 0;
    await w.context(); await w.context();
    assert.equal(w.reads.length, 0);
  } finally { w.stop(); }
});

test("clearing that throws or hangs never holds up alerts or the events behind them", async (t) => {
  t.mock.method(console, "error", () => {});
  t.mock.method(console, "info", () => {});
  const quiet = { needs_you: 9, failed: 9, result: 9, stalled: 9 };

  // A clearing read throws: the worker's result alert still goes out at once.
  {
    let armed = false;
    const w = await world({
      options: { news: false, graceSeconds: quiet },
      failGet: (id) => {
        if (!armed || id !== "root") return false;
        armed = false;
        return true;
      },
    });
    try {
      await w.worker("alert", "Check the release");
      w.report("alert", "The check passed.");
      armed = true;
      await w.done("alert");
      const deadline = Date.now() + 200;
      while (![...w.store.values()].some((item) => item.taskID === "alert" && item.kind === "result") && Date.now() < deadline) await pause(5);
      assert.ok([...w.store.values()].some((item) => item.taskID === "alert" && item.kind === "result"),
        "the result alert is saved even though clearing its ending threw");
    } finally { w.stop(); }
  }

  // A clearing tree check hangs: the next event's alert still goes out at once.
  {
    let release;
    const held = new Promise((resolve) => { release = resolve; });
    const w = await world({
      options: {
        news: false, graceSeconds: quiet,
        acknowledgeTask: async (task) => task.id === "pending" ? held : true,
      },
    });
    try {
      await w.worker("pending", "Finish the audit");
      w.report("pending", "The audit finished.");
      await w.done("pending");
      await w.succeedWithReports("The audit is done.");
      await w.worker("urgent", "Publish the release");
      await w.ask("urgent", "per_urgent");
      const deadline = Date.now() + 200;
      while (![...w.store.values()].some((item) => item.taskID === "urgent" && item.kind === "needs_you") && Date.now() < deadline) await pause(5);
      assert.ok([...w.store.values()].some((item) => item.taskID === "urgent" && item.kind === "needs_you"),
        "an alert behind a hanging clearing check is saved at once");
    } finally { release(); w.stop(); }
  }
});

test("simultaneous owner marks do not get overwritten by automatic completion", async () => {
  for (const key of ["unbound.keepOpen", "unbound.unread"]) {
    let w;
    const acknowledgeTask = async ({ id, time: { idle } }) => {
      // The owner writes after the plugin made its last decision, before the native view commits.
      w.sessions[id].metadata[key] = idle;
      w.sessions[id].time.viewed = idle;
      return true;
    };
    w = await world({ options: { news: false, acknowledgeTask } });
    try {
      await w.worker("a", "Check fixtures"); await w.done("a");
      w.sessions.a.metadata = { unrelated: 1 };
      w.report("a", "The check passed.");
      await w.succeedWithReports();
      assert.equal(w.sessions.a.time.viewed, w.sessions.a.time.idle);
      assert.deepEqual(w.sessions.a.metadata, { unrelated: 1, [key]: w.sessions.a.time.idle });
    } finally { w.stop(); }
  }
});

test("a visible reply does not close a task whose receipt was not in the model request", async () => {
  const w = await world({ options: { news: false } });
  try {
    await w.worker("a", "Fix login page"); await w.done("a");
    await w.succeedWithReports("The login page is fixed.");
    assert.equal(resolved(w, "a"), false);
  } finally { w.stop(); }
});

test("a turn with only a reaction changes no summary and causes no reminder", async () => {
  const app = await world();
  await app.worker("a", "Fix login page");
  const reply = (...content) => ({ type: "assistant", time: { completed: Date.now() }, content });
  app.sessions.a.messages = [reply({ type: "text", text: "The login page works." })];
  await app.done("a");
  await app.turn("The login page is fixed.");
  const { text, at } = app.sessions.a.metadata["unbound.summary"];
  app.sessions.a.messages.push(reply({ type: "tool", name: "react", state: { status: "completed", input: { emoji: "👀" } } }));
  await app.done("a");
  assert.deepEqual(app.sessions.a.metadata["unbound.summary"], { text, at });
  await app.turn("The login page is still fixed.");
  assert.equal((await app.turn("")).reminder, undefined);
  app.stop();
});

test("failed and interrupted runs stay open; an explicit owner stop stays stopped", async () => {
  const w = await world();
  try {
    for (const id of ["failed", "restart", "stopped"]) await w.worker(id, `Task ${id}`);
    await w.worker("helper", "Look something up", "general", "stopped");
    await w.done("helper");
    await w.fail("failed", "No access");
    await w.emit("session.execution.interrupted", { sessionID: "restart", reason: "shutdown" });
    await w.emit("session.execution.interrupted", { sessionID: "stopped", reason: "user" });
    await w.turn("Task failed: it had no access.");
    assert.deepEqual(["failed", "restart", "stopped", "helper"].map((id) => resolved(w, id)), [false, false, true, true]);
    assert.equal(w.sessions.stopped.metadata["unbound.resolved"], w.sessions.stopped.time.idle);
    assert.equal(w.sessions.stopped.time.viewed, undefined);
  } finally { w.stop(); }
});

test("a task unrelated to the turn is not read or resolved on an ordinary reply", async () => {
  const w = await world();
  try {
    for (const id of ["old", "recent"]) {
      w.sessions[id] = { id, parentID: "root", title: id, outcome: "succeeded", time: { idle: 1000 } };
    }
    await w.turn("The nightly check passed.");
    assert.ok(!w.reads.includes("old") && !w.reads.includes("recent"));
    assert.deepEqual(["old", "recent"].map((id) => resolved(w, id)), [false, false]);
  } finally { w.stop(); }
});

test("a worker stopped by a pause isn't resolved", async () => {
  const app = await world({ options: { paused: async (id) => id === "root" } });
  await app.worker("a", "Fix login page");
  await app.emit("session.execution.interrupted", { sessionID: "a", reason: "user" });
  assert.equal(resolved(app, "a"), false);
  app.stop();
});

test("the owner's keep-open and unread marks protect only the ending they name", async () => {
  for (const marker of ["unbound.keepOpen", "unbound.unread"]) {
    const w = await world({ options: { news: false } });
    try {
      await w.worker("a", "Fix login page"); await w.done("a");
      w.sessions.a.metadata = { [marker]: w.sessions.a.time.idle };
      w.report("a", "Signing in works.");
      await w.succeedWithReports();
      assert.equal(resolved(w, "a"), false);
      await w.worker("a", "Fix the other login flow"); await w.done("a");
      w.report("a", "The other login also works.");
      w.messages.at(-1).id = "report-a-second";
      await w.succeedWithReports("The login page is fixed again.");
      assert.equal(resolved(w, "a"), true);
    } finally { w.stop(); }
  }
});

const shell = (sessionID, shellID = "sh_1", command = "python bench.py") => ({ kind: "shell", sessionID, shellID, command });
const server = (command = "python bench.py") => ({ type: "assistant", time: {}, content: [{ type: "tool", name: "shell", state: { status: "completed", input: { command, persistent: true } } }] });
const steps = (...states) => [{ type: "assistant", time: {}, content: [{ type: "tool", name: "todowrite", state: { status: "completed", input: { todos: states.map((status, n) => ({ content: `Step ${n}`, status })) } } }] }];

test("a worker that waits for its own background command isn't finished", async () => {
  const app = await world();
  await app.worker("a", "Benchmark voices");
  await app.done("a", [shell("a")]);
  app.due();
  assert.deepEqual(await app.updates.open(), [], "there is no result to tell yet");
  await app.turn("The voice benchmark is done with its first part.");
  assert.equal(resolved(app, "a"), false);
  await app.worker("a", "Benchmark voices");
  await app.done("a");
  assert.equal((await app.updates.open()).length, 1);
  app.report("a", "The benchmarks are complete.");
  await app.succeedWithReports("The voice benchmark is done.");
  assert.equal(resolved(app, "a"), true);
  app.stop();
});

test("a retained helper job does not keep a handled result open", async () => {
  const w = await world({ options: { news: false } });
  try {
    w.sessions.a = { id: "a", parentID: "root", title: "Old work", outcome: "succeeded", time: { idle: 1000 } };
    w.sessions.b = { id: "b", parentID: "a", title: "Its helper", outcome: "succeeded", time: { idle: 900 } };
    w.report("a", "The parent report is complete.");
    await w.succeedWithReports(undefined, { background: [shell("b")] });
    assert.deepEqual([resolved(w, "a"), resolved(w, "b")], [true, false]);
  } finally { w.stop(); }
});

test("a reload over an older version keeps working", async () => {
  const app = await world({ old: true });
  await app.worker("a", "Benchmark voices");
  await app.done("a", [shell("a")]);
  await app.turn("Hello.");
  assert.equal(resolved(app, "a"), false);
  app.stop();
});

test("a historical checklist does not hold an acknowledged successful run", async () => {
  const w = await world({ options: { news: false } });
  try {
    await w.worker("a", "Fix login page");
    w.sessions.a.messages = [...steps("completed", "in_progress"), { type: "synthetic", metadata: { source: "unbound-finish" } }];
    await w.done("a"); w.report("a", "The login page was checked.");
    await w.succeedWithReports();
    assert.equal(resolved(w, "a"), true);
    await w.worker("a", "Verify login page");
    w.sessions.a.messages = steps("completed", "completed");
    await w.done("a"); w.report("a", "Signing in now works.");
    w.messages.at(-1).id = "report-a-second";
    await w.succeedWithReports("The login page is fixed.");
    assert.equal(resolved(w, "a"), true);
  } finally { w.stop(); }
});

test("a worker's persistent server in the coordinator's idle event does not block open steps", async () => {
  const checked = [];
  const finish = {
    steps: (_id, seen) => seen,
    coordinator: async ({ steps: open }) => { if (!open.length) return false; checked.push(open); return true; },
    worker: async () => false,
  };
  const app = await world({ options: { finish } });
  await app.worker("a", "Start preview server");
  app.sessions.a.messages = [server("sleep 40")];
  await app.done("a", [shell("a", "sh_1", "sleep 40")]);
  app.messages.push(...steps("in_progress"));
  await app.turn("The preview server is ready.", [shell("a", "sh_1", "sleep 40")]);
  assert.deepEqual(checked, [["Step 0"]], "coordinator still hears about its own open steps");
  assert.equal(resolved(app, "a"), false);
  app.messages.push(...steps("completed"));
  await app.turn("All done.", [shell("a", "sh_1", "sleep 40")]);

  // Another worker running the same command without persistent: true still counts as running.
  checked.length = 0;
  await app.worker("a", "Start preview server");
  app.sessions.a.messages = [server("sleep 40")];
  await app.done("a", [shell("a", "sh_1", "sleep 40")]);
  await app.worker("b", "Wait for build");
  await app.done("b");
  app.messages.push(...steps("in_progress"));
  await app.turn("The preview server is ready. Waiting for build is done.", [shell("a", "sh_1", "sleep 40"), shell("b", "sh_2", "sleep 40")]);
  assert.deepEqual(checked, []);
  assert.deepEqual([resolved(app, "a"), resolved(app, "b")], [false, false]);
  app.stop();
});

test("shell jobs read each conversation once, and an unreadable one counts as running", async () => {
  const checked = [];
  const finish = {
    steps: (_id, seen) => seen,
    coordinator: async ({ steps: open }) => { if (!open.length) return false; checked.push(open); return true; },
    worker: async () => false,
  };
  const app = await world({ options: { finish } });
  await app.worker("a", "Start preview server");
  app.sessions.a.messages = [server("srv")];
  await app.done("a");
  app.messages.push(...steps("in_progress"));
  app.reads.length = 0;
  await app.turn("Preview server is ready.", [shell("a", "sh_1", "srv"), shell("a", "sh_2", "bench")]);
  assert.equal(app.reads.filter((id) => id === "a").length, 1);
  assert.deepEqual(checked, []);
  assert.equal(resolved(app, "a"), false);

  await app.worker("b", "Start staging server");
  app.sessions.b.messages = [server("srv")];
  await app.done("b");
  app.sessions.b.unreadable = true;
  app.report("a", "The preview server is available.");
  app.report("b", "The staging server is available.");
  await app.succeedWithReports("The preview server is available.", { background: [shell("b", "sh_3", "srv"), shell("a", "sh_1", "srv")] });
  assert.deepEqual(checked, []);
  assert.deepEqual([resolved(app, "a"), resolved(app, "b")], [true, true]);
  app.stop();
});

test("a task's summary is the first sentence of its last reply", async () => {
  assert.equal(firstSentence("## Result\n\n**The photo pages load in 1.2 s.** See `a.js`."), "The photo pages load in 1.2 s.");
  assert.equal(firstSentence("- Read [the plan](https://x.y/z) and snake_case first\n- Then"), "Read the plan and snake_case first");
  assert.equal(firstSentence("```\ncode\n```"), "");
  const app = await world();
  await app.worker("a", "Fix login page"); app.sessions.a.metadata = { kept: 1 };
  app.sessions.a.messages = [{ type: "assistant", time: {}, content: [{ type: "text", text: "Signing in works again. Details follow." }] }];
  await app.done("a", [shell("a")]);
  assert.equal(app.sessions.a.metadata["unbound.summary"].text, "Signing in works again.");
  await app.done("a"); app.report("a", "Signing in works again. Details follow.");
  await app.succeedWithReports("The login page is fixed. Signing in works again.");
  assert.equal(resolved(app, "a"), true); assert.equal(app.sessions.a.metadata.kept, 1);
  assert.equal(app.sessions.a.metadata["unbound.summary"].text, "Signing in works again.");
  app.stop();
});

test("something unsaved is mentioned as the next turn starts, and never starts a turn", async () => {
  const seen = [];
  const saved = async ({ messages }) => { seen.push(messages.length); return { text: "<notes-check>", metadata: { source: "unbound-notes" } }; };
  const w = await world({ copies: 2, options: { saved } });
  w.owner("Always use euros.");
  assert.deepEqual(await w.turn("Done."), { context: ["<notes-check>"], reminder: undefined });
  assert.deepEqual(w.notes, []);
  await w.saysThenCompacts("Halfway.");
  assert.deepEqual(seen, [1, 1], "only a turn's first step is checked");
  w.stop();
});

test("a reminder that a failed turn swallowed comes back, and then reaches the owner", async () => {
  const w = await world({ copies: 3, options: { graceSeconds: { failed: 0.02 } } });
  await w.worker("a", "Publish the release branch");
  await w.fail("a", "Remote rejected the push");
  for (let n = 1; n <= 4; n++) {
    await pause(60 * 2 ** (n - 1));
    assert.equal(w.notes.length, n);
    assert.equal(w.pushes.length, 0);
    await w.emit("session.execution.started", { sessionID: "root" });
    await w.fail("root", "The provider is overloaded");
  }
  await pause(60);
  assert.deepEqual([w.notes.length, w.pushes.length], [4, 1]);
  w.stop();
});

test("a turn cut off by a restart gives its reminder again, a finished one doesn't", async () => {
  for (const [outcome, age, notes] of [["interrupted", 0, 1], ["succeeded", 60_000, 1], ["succeeded", 0, 0]]) {
    const first = await world();
    await first.worker("a", "Fix the login crash");
    await first.done("a");
    await pause(90);
    assert.equal(first.notes.length, 1);
    first.stop();
    const next = await world({ store: first.store, copies: 2, sessions: { root: { id: "root", outcome, time: { idle: Date.now() - age } }, a: first.sessions.a } });
    await pause(150);
    assert.equal(next.notes.length, notes, outcome);
    next.stop();
  }
});

test("a card that a restart took away is no longer brought up as one", async () => {
  for (const told of [false, true]) {
    const first = await world({ options: { graceSeconds: { needs_you: 9 } } });
    await first.worker("a", "Publish the release branch");
    await first.ask("a", "per_1");
    if (told) { first.due(); await first.turn("Publish the release branch needs your permission."); }
    first.stop();
    const next = await world({ store: first.store, sessions: { root: { id: "root" }, a: first.sessions.a } });
    await pause(150);
    assert.equal(next.notes.length, 1);
    assert.match(next.notes[0], /its question to the owner was lost/);
    assert.equal((await next.updates.open()).filter((item) => item.kind === "needs_you").length, 0);
    assert.equal(next.pushes.length, 0);
    next.stop();
  }
});

test("a task that works again isn't reported with its old ending", async () => {
  const w = await world({ options: { graceSeconds: { failed: 0.05, result: 0.05 } } });
  await w.worker("a", "Publish the release branch");
  await w.fail("a", "Remote rejected the push");
  await w.emit("session.execution.started", { sessionID: "a" });
  await pause(90);
  assert.equal(w.notes.length, 0);
  assert.equal((await w.turn("Hello.")).reminder, undefined);
  await w.done("a");
  await pause(90);
  assert.equal(w.notes.length, 1);
  assert.doesNotMatch(w.notes[0], /rejected/);
  w.stop();
});

test("a lost card still comes back after a failed turn when several copies run", async () => {
  const first = await world({ options: { graceSeconds: { needs_you: 9 } } });
  await first.worker("a", "Publish the release branch");
  await first.ask("a", "per_1");
  first.stop();
  const next = await world({ store: first.store, copies: 2, sessions: { root: { id: "root" }, a: first.sessions.a } });
  await pause(90);
  assert.equal(next.notes.length, 1);
  assert.match(next.notes[0], /its question to the owner was lost/);
  await next.emit("session.execution.started", { sessionID: "root" });
  await next.fail("root", "The provider is overloaded");
  await pause(180);
  assert.equal(next.notes.length, 2);
  next.stop();
});

test("a lost card is still reported when the chat keeps pre-restart replies, and never as an open card", async () => {
  const first = await world({ options: { graceSeconds: { needs_you: 9 } } });
  await first.worker("a", "Publish the release branch");
  await first.ask("a", "per_1");
  first.due();
  await first.turn("Publish the release branch needs your permission.");
  first.stop();
  await pause(5);
  const next = await world({ store: first.store, messages: clone(first.messages), sessions: { root: { id: "root" }, a: first.sessions.a } });
  await pause(150);
  assert.equal(next.notes.length, 1);
  assert.match(next.notes[0], /its question to the owner was lost/);
  next.stop();

  const second = await world({ options: { graceSeconds: { needs_you: 0.02 } } });
  await second.worker("a", "Publish the release branch");
  await second.ask("a", "per_2");
  for (let n = 1; n <= 3; n++) {
    await pause(60 * 2 ** (n - 1));
    await second.emit("session.execution.started", { sessionID: "root" });
    await second.fail("root", "The provider is overloaded");
  }
  await pause(60 * 2 ** 3);
  await second.worker("b", "Fix the login crash");
  await second.done("b");
  second.stop();
  const after = await world({
    store: second.store,
    options: { graceSeconds: { needs_you: 9, result: 0.05, stalled: 0.05 } },
    sessions: { root: { id: "root", outcome: "interrupted", time: { idle: Date.now() } }, a: second.sessions.a, b: second.sessions.b },
  });
  await pause(90);
  assert.equal(after.pushes.length, 0);
  assert.equal(after.notes.length, 1);
  assert.doesNotMatch(after.notes[0], /Publish the release branch: needs the owner|on its card/);
  assert.match(after.notes[0], /its question to the owner was lost/);
  await after.emit("session.execution.started", { sessionID: "root" });
  await after.fail("root", "The provider is overloaded");
  await pause(180);
  assert.equal(after.notes.length, 2);
  after.stop();
});

test("a card interrupted by a server shutdown is reported as lost after restart", async () => {
  const first = await world({ options: { graceSeconds: { needs_you: 9 } } });
  await first.worker("a", "Publish the release branch");
  await first.ask("a", "per_1");
  await first.emit("session.execution.interrupted", { sessionID: "a", reason: "shutdown" });
  first.stop();
  const next = await world({ store: first.store, sessions: { root: { id: "root" }, a: first.sessions.a } });
  await pause(90);
  assert.equal(next.notes.length, 1);
  assert.match(next.notes[0], /its question to the owner was lost/);
  next.stop();
});

test("a retrying update reminded alongside another is not dropped if that turn fails too", async () => {
  const w = await world({ options: { graceSeconds: { result: 0.05 } } });
  await w.worker("a", "Fix the login crash");
  await w.done("a");
  await pause(80);
  assert.equal(w.notes.length, 1);
  await w.emit("session.execution.started", { sessionID: "root" });
  await w.fail("root", "The provider is overloaded");
  await w.worker("b", "Update the icons");
  await w.done("b");
  await pause(75);
  assert.equal(w.notes.length, 2);
  await w.emit("session.execution.started", { sessionID: "root" });
  await w.fail("root", "The provider is overloaded");
  await pause(160);
  assert.equal(w.notes.length, 3);
  assert.match(w.notes[2], /Fix the login crash/);
  assert.match(w.notes[2], /Update the icons/);
  w.stop();
});

test("an update survives a server kill while a reply is being checked", async () => {
  let snap;
  const checking = new Promise((resolve) => (snap = resolve));
  const first = await world({
    options: { graceSeconds: { result: 0.06 } },
    check: async () => {
      snap(new Map([...first.store].map(([k, v]) => [k, clone(v)])));
      return new Promise(() => {});
    },
  });
  await first.worker("a", "Fix the login crash");
  first.sessions.a.messages = [{ type: "assistant", content: [{ type: "text", text: "A stale cache entry was scoped by account." }] }];
  await first.done("a");
  await first.turn("I mentioned the stale cache.");
  // Wait for the existing check on a grounded but inconclusive reply, not on unrelated prose.
  let deadline;
  let killed;
  try {
    killed = await Promise.race([checking, new Promise((_, reject) => {
      deadline = setTimeout(() => reject(new Error("The update checker was not reached")), 1500);
    })]);
  } finally {
    clearTimeout(deadline);
    first.stop();
  }
  const next = await world({ store: killed, messages: clone(first.messages), sessions: clone(first.sessions) });
  await pause(150);
  assert.equal(next.notes.length, 1);
  assert.match(next.notes[0], /Fix the login crash/);
  next.stop();
});

test("a restarted task drops its old ending and still reports a quick new failure", async () => {
  const w = await world({ options: { graceSeconds: { failed: 0.02 } } });
  await w.worker("a", "Publish the release branch");
  await w.fail("a", "Remote rejected the push");
  await pause(50);
  assert.equal(w.notes.length, 1);
  await w.emit("session.execution.started", { sessionID: "a" });
  await w.fail("a", "Permission denied");
  await pause(50);
  assert.equal(w.notes.length, 2);
  assert.match(w.notes[1], /Permission denied/);
  await w.emit("session.execution.started", { sessionID: "a" });
  await w.done("a", [shell("a")]);
  assert.equal((await w.turn("Hello.")).reminder, undefined);
  w.stop();
});

test("a failing chat alerts the phone once, not for every repeated reminder", async () => {
  const w = await world({ options: { graceSeconds: { result: 0.02 } } });
  await w.worker("a", "Fix the login crash");
  await w.done("a");
  await pause(40);
  assert.equal(w.notes.length, 1);
  await w.emit("session.execution.started", { sessionID: "root" });
  await w.fail("root", "The provider is overloaded");
  assert.equal(await w.alerts(), true, "the first failure is news");
  await pause(60);
  assert.equal(w.notes.length, 2);
  await w.emit("session.execution.started", { sessionID: "root" });
  await w.fail("root", "The provider is overloaded");
  assert.equal(await w.alerts(), false);
  // Hidden notes that plugins add to a turn don't make it a new one, and a good reply still reaches the phone.
  w.messages.push({ type: "synthetic", text: "Recalled", metadata: { source: "another-plugin" } });
  assert.equal(await w.alerts(), false);
  assert.equal(await w.alerts("succeeded"), true);
  w.report("a");
  assert.equal(await w.alerts(), true);
  w.owner("Any news?");
  assert.equal(await w.alerts(), true);
  w.stop();
});

test("a reminder interrupted by a plan pause comes back once the pause ends", async () => {
  let isPaused = false;
  const w = await world({ options: { paused: async (id) => isPaused && id === "root", graceSeconds: { result: 0.03 } } });
  await w.worker("a", "Fix the login crash");
  await w.done("a");
  await pause(60);
  assert.equal(w.notes.length, 1);
  await w.emit("session.execution.started", { sessionID: "root" });
  isPaused = true;
  await w.emit("session.execution.interrupted", { sessionID: "root", reason: "user" });
  await pause(120);
  assert.equal(w.notes.length, 1);
  isPaused = false;
  await pause(100);
  assert.equal(w.notes.length, 2);
  assert.match(w.notes[1], /Fix the login crash/);
  w.stop();
});

test("updates arriving during a plan pause wait until the pause ends instead of burning retries", async () => {
  let isPaused = true;
  const w = await world({ options: { paused: async (id) => isPaused && id === "root", graceSeconds: { result: 0.02 } } });
  for (const [id, title] of [["a", "Fix the login crash"], ["b", "Update the icons"], ["c", "Write migration tests"], ["d", "Clean up logs"]]) {
    const before = w.notes.length;
    await w.worker(id, title);
    await w.done(id);
    await pause(45);
    if (w.notes.length > before) {
      await w.emit("session.execution.started", { sessionID: "root" });
      await w.emit("session.execution.interrupted", { sessionID: "root", reason: "user" });
    }
  }
  const beforeResume = w.notes.length;
  isPaused = false;
  await pause(80);
  const afterResume = w.notes.slice(beforeResume).join("\n");
  assert.match(afterResume, /Fix the login crash/);
  assert.equal(beforeResume, 0);
  w.stop();
});

test("an urgent push held by quiet hours is sent once quiet hours end, also after a restart", async () => {
  let hold = 0;
  const w = await world({ options: { quiet: async () => hold, graceSeconds: { failed: 0.02 } } });
  await w.worker("a", "Publish the release branch");
  await w.fail("a", "Remote rejected the push");
  for (let n = 1; n <= 4; n++) {
    await pause(60 * 2 ** (n - 1));
    assert.equal(w.notes.length, n);
    if (n === 4) hold = 60;
    await w.emit("session.execution.started", { sessionID: "root" });
    await w.fail("root", "The provider is overloaded");
  }
  assert.equal(w.pushes.length, 0);
  await pause(40);
  assert.equal(w.pushes.length, 0);
  hold = 0;
  await pause(100);
  assert.equal(w.pushes.length, 1);
  w.stop();

  let hold2 = 60;
  const first = await world({ options: { quiet: async () => hold2, graceSeconds: { failed: 9 } } });
  await first.worker("a", "Publish the release branch");
  await first.fail("a", "Remote rejected the push");
  first.due();
  for (const reply of ["One.", "Two.", "Three."]) await first.turn(reply);
  assert.equal(first.pushes.length, 0);
  first.stop();
  const next = await world({ store: first.store, options: { graceSeconds: { failed: 0.03 } }, sessions: clone(first.sessions) });
  await pause(80);
  assert.equal(next.pushes.length, 1);
  next.stop();
});

test("opening another folder does not re-run restart recovery, and restart keeps retry backoff", async () => {
  const w = await world({ options: { graceSeconds: { result: 0.05 } } });
  await w.worker("a", "Fix the login crash");
  await w.done("a");
  await pause(80);
  assert.equal(w.notes.length, 1);
  await w.copy();
  await pause(140);
  assert.equal(w.notes.length, 1);
  w.stop();

  const first = await world({ options: { graceSeconds: { failed: 0.06 } } });
  await first.worker("a", "Publish the release branch");
  await first.fail("a", "Remote rejected the push");
  await pause(90);
  assert.equal(first.notes.length, 1);
  first.stop();
  const next = await world({
    store: first.store, copies: 2, options: { graceSeconds: { failed: 0.06 } },
    sessions: { root: { id: "root", outcome: "interrupted", time: { idle: Date.now() } }, a: first.sessions.a },
  });
  await pause(80);
  assert.equal(next.notes.length, 0);
  await pause(80);
  assert.equal(next.notes.length, 1);
  next.stop();
});

test("an update already pushed after its reminders is not revived by a later failed turn", async () => {
  const w = await world({ options: { graceSeconds: { failed: 0.03 } } });
  await w.worker("a", "Publish the release branch");
  await w.fail("a", "Remote rejected the push");
  w.due();
  for (const reply of ["One.", "Two.", "Three."]) await w.turn(reply);
  assert.deepEqual([w.notes.length, w.pushes.length], [2, 1]);
  await w.emit("session.execution.started", { sessionID: "root" });
  await w.fail("root", "The provider is overloaded");
  await pause(120);
  assert.deepEqual([w.notes.length, w.pushes.length], [2, 1]);
  w.stop();
});

test("task resolution does not clear a separate finding or an owner request", async () => {
  const w = await world({ options: { news: false, graceSeconds: { needs_you: 9, stalled: 9, result: 9 } } });
  try {
    await w.worker("a", "Import the photos"); await w.done("a");
    await w.worker("b", "Publish the release"); await w.done("b");
    const finding = { sessionID: "a", kind: "stalled", key: "quiet:a:1", note: "An older, separate finding" };
    await w.updates.add(finding);
    await w.ask("b", "per_1");
    w.report("a", "All photos are now in the folder.");
    w.report("b", "The fixture release is staged.");
    await w.succeedWithReports();
    assert.equal(resolved(w, "a"), true);
    assert.equal(resolved(w, "b"), false);
    assert.ok((await w.updates.open()).some(({ id }) => id === "quiet:a:1"));
    assert.ok((await w.updates.open()).some(({ id }) => id === "per_1"));
  } finally { w.stop(); }
});

test("a second folder copy seeing the same event.id late cannot revive a settled update or clear a new reminder", async () => {
  const w = await world({ copies: 2, options: { graceSeconds: { result: 0.04 } } });
  await w.worker("a", "Fix the login crash");
  w.sessions.a.outcome = "succeeded";
  w.sessions.a.time = { idle: Date.now() - 60_000 };
  const finished = { id: "evt_worker_done", type: "session.execution.succeeded", data: { sessionID: "a" } };
  w.streams[0](finished);
  await pause(5);
  assert.equal((await w.updates.open()).length, 1);
  await w.turn("The login crash is fixed.");
  assert.equal((await w.updates.open()).length, 0);
  // Copy 2 sees the same event after the coordinator already settled it.
  w.streams[1](finished);
  await pause(70);
  assert.deepEqual([await w.updates.open(), w.notes.length], [[], 0]);

  await w.worker("b", "Update the icons");
  await w.done("b");
  const coordDone = { id: "evt_root_done", type: "session.execution.succeeded", data: { sessionID: "root" } };
  w.streams[0](coordDone);
  await pause(70);
  assert.equal(w.notes.length, 1);
  assert.ok((await w.updates.open())[0].remindedAt > 0);
  w.streams[1](coordDone);
  await pause(5);
  assert.ok((await w.updates.open())[0].remindedAt > 0);
  await w.emit("session.execution.started", { sessionID: "root" }, "evt_root_start");
  await w.fail("root", "The provider is overloaded");
  await pause(120);
  assert.equal(w.notes.length, 2);
  w.stop();
});

test("event deduplication stays bounded and works after a reload over an older version", async () => {
  const w = await world({ old: true, copies: 2 });
  await w.worker("a", "Fix the login crash");
  await w.emit("session.execution.succeeded", { sessionID: "a" }, "evt_reload");
  assert.equal((await w.updates.open()).length, 1);
  for (let n = 0; n < 1050; n++) w.streams[0]({ id: `evt_${n}`, type: "permission.replied", data: { requestID: `missing_${n}` } });
  const shared = globalThis[Symbol.for("unbound.updates")];
  for (let tries = 0; tries < 50 && !shared.events.has("evt_1049"); tries++) await pause(5);
  assert.ok(shared.events.has("evt_1049"));
  assert.equal(shared.events.size, 1000);
  w.stop();
});

test("a reminder still comes when the folder that handled the event closes first", async () => {
  const w = await world({ copies: 2, options: { graceSeconds: { result: 0.05 } } });
  await w.worker("a", "Fix the login crash");
  w.sessions.a.outcome = "succeeded";
  w.sessions.a.time = { idle: Date.now() - 60_000 };
  const finished = { id: "evt_handover", type: "session.execution.succeeded", data: { sessionID: "a" } };
  for (const send of w.streams) send(finished);
  await pause(10);
  w.updates.stop();
  await pause(120);
  assert.equal(w.notes.length, 1);
  w.stop();
});

test("another folder's copy handles an event that the first one couldn't", async () => {
  const w = await world({ copies: 2 });
  await w.worker("a", "Fix the login crash");
  w.sessions.a.outcome = "succeeded";
  w.sessions.a.time = { idle: Date.now() - 60_000 };
  // The first copy's folder is closing, so its first save fails.
  const save = w.store.set;
  let broken = true;
  w.store.set = (...input) => { if (broken) { broken = false; throw new Error("closed"); } return save.apply(w.store, input); };
  const finished = { id: "evt_broken", type: "session.execution.succeeded", data: { sessionID: "a" } };
  for (const send of w.streams) send(finished);
  await pause(20);
  assert.equal((await w.updates.open()).length, 1);
  w.stop();
});

test("a step the owner knows is waiting isn't brought up again after later work", () => {
  const user = { type: "user", content: [] }, agent = { ...user, metadata: { "unbound.from": { kind: "agent" } } };
  const list = (...open) => ({ type: "assistant", content: [{ type: "tool", name: "todowrite", state: { status: "completed", input: { todos: open.map((content) => ({ content, status: "pending" })) } } }] });
  const says = (text) => ({ type: "assistant", content: [{ type: "text", text }] });
  // Steps and replies from real runs.
  for (const [step, reply] of [
    ["Cake for 40 (needs the baker's price list)", "- **Cake for 40:** waiting, because `baker.pdf` isn't in the project folder."],
    ["Cake for 40 (baker's list is missing)", "- **Cake for 40:** `baker.pdf` isn't in the club folder. Attach it here."],
    ["Work out cake for 40 (waits for the baker's list from you)", "- **Cake for 40:** not started. `baker.pdf` isn't in the club folder, and I won't guess."],
    ["Work out cake for 40 (waiting for baker.pdf)", "Cake for 40 is on hold until you send the prices."],
  ]) {
    assert.equal(heldOver(step, [user, list(step), says(reply), user, list("Halve the flyer", step), says("The flyer is half as long.")]), true, step);
    assert.equal(heldOver(step, [user, list(step), says(reply)]), false, "nobody has written since");
    assert.equal(heldOver(step, [user, list(step), says(reply), agent]), false, "another agent isn't the owner");
  }
  const date = "Put the date in the booking note and flyer";
  assert.equal(heldOver(`${date} (you'll decide later)`, [user, list(`${date} (waits for your choice)`), user, says("No rush on the date. The flyer and the greenhouse note will keep their gap until you've picked."), user]), true, "the reason may change");
  const tests = "Add the missing tests";
  for (const reply of ["Next I'll add the missing tests.", "The import works now.", "The flyer waits for your date.\n\nThe missing tests are next."])
    assert.equal(heldOver(tests, [user, list(tests), says(reply), user, says("Two people haven't paid.")]), false, reply);
  assert.equal(heldOver(tests, [user, says("The missing tests wait until you decide."), user, list(tests), says("Done with the import.")]), false, "listed only after the owner wrote");
  assert.equal(heldOver("Halve the flyer", [user, list("Write the flyer"), says("The flyer waits for your date."), user, list("Halve the flyer")]), false, "a new job on the same thing is a new step");
});

test("a wait that also names a sibling, or is not clearly scoped, does not release the checklist", async () => {
  const sign = "Notarize the Apple package", audit = "Audit conveyor routing";
  const calls = [];
  const w = await world({ options: { news: false, finish: {
    steps: () => [sign, audit],
    coordinator: ({ waits, told }) => { calls.push({ waits, held: [sign, audit].filter(told) }); },
  } } });
  try {
    await w.turn("Apple notarization waits for the signing window before we can audit conveyor routing.");
    await w.turn("Everything has to wait until the window opens.");
    await w.turn("Apple notarization waits for the signing window. Can we start the audit?");
    await w.turn("Apple notarization waits for the signing window.");
    assert.deepEqual(calls, [
      { waits: true, held: [] }, { waits: true, held: [] }, { waits: true, held: [] },
      { waits: false, held: [sign] },
    ]);
  } finally { w.stop(); }
});

test("a permission stays open while the script that asked for it still waits", async () => {
  const w = await world();
  const open = () => [...w.store.values()].filter((item) => item.kind === "needs_you").length;
  await w.worker("w1", "Bus line"); await w.worker("w2", "Banner");
  await w.ask("w1", "per_1"); await w.ask("w2", "per_2");
  await w.done("w1", [{ kind: "shell", sessionID: "w1" }]); await w.done("w2");
  await pause();
  assert.equal(open(), 1, "only the one whose script is gone is closed");
  await w.emit("permission.replied", { sessionID: "w1", requestID: "per_1" });
  assert.equal(open(), 0);
});

test("a delivered audit and later successes do not erase a reused child's unreported failure", async () => {
  const w = await world({ options: { graceSeconds: { failed: 9, result: 9 } } });
  try {
    await w.worker("audit", "Audit model routes");
    await w.done("audit");
    const first = (await w.updates.open()).find(({ taskID }) => taskID === "audit");
    await w.updates.markTold([first.id]);
    await w.emit("session.execution.started", { sessionID: "audit" });
    await w.fail("audit", "invalid_prompt: the follow-up prompt was rejected", "evt_followup");
    const failure = (await w.updates.open()).find(({ kind }) => kind === "failed");
    await w.emit("session.execution.started", { sessionID: "audit" });
    await w.done("audit");
    await w.worker("sibling", "Compare separate settings");
    await w.done("sibling");
    w.report("audit", "invalid_prompt: the follow-up prompt was rejected", "error");
    const { reminder } = await w.turn("Compare separate settings: done. Audit model routes: earlier audit completed.");
    assert.match(reminder ?? "", /Audit model routes: failed: invalid_prompt/);
    assert.equal((await w.updates.open()).find(({ kind }) => kind === "failed")?.id, failure.id);
    await w.updates.markTold([first.id]);
    assert.ok((await w.updates.open()).some(({ id }) => id === failure.id), "the old result receipt must not settle the failure");
    await w.turn("Audit model routes failed: invalid_prompt: the follow-up prompt was rejected.");
    assert.ok(!(await w.updates.open()).some(({ id }) => id === failure.id));
  } finally { w.stop(); }
});

test("an existing coordinator step recovers a missed failure once from the native terminal message", async () => {
  const w = await world({ store: inService(), options: { graceSeconds: { failed: 9 } } });
  try {
    await w.worker("audit", "Audit model routes");
    const at = Date.now() - 20;
    Object.assign(w.sessions.audit, { outcome: "failed", time: { busy: at - 10, idle: at + 1 }, messages: [
      { id: "msg_missed", type: "idle", time: { created: at }, outcome: "failed", error: { type: "invalid_prompt", message: "Follow-up prompt rejected" } },
    ] });
    await w.turn("The comparison is pending.");
    const failed = (await w.updates.open()).filter(({ kind }) => kind === "failed");
    assert.equal(failed.length, 1);
    assert.match(failed[0].detail, /Follow-up prompt rejected/);
    await w.fail("audit", "Follow-up prompt rejected", "evt_missed");
    assert.deepEqual((await w.updates.open()).filter(({ kind }) => kind === "failed").map(({ id }) => id), [failed[0].id]);
    await w.turn("Audit model routes failed: Follow-up prompt rejected.");
    await w.turn("No further updates.");
    assert.ok(!(await w.updates.open()).some(({ kind }) => kind === "failed"), "a reported execution cannot be recovered twice");
    w.stop();
    const restarted = await world({ store: w.store, sessions: clone(w.sessions), options: { graceSeconds: { failed: 9 } } });
    try {
      await restarted.step();
      assert.ok(!(await restarted.updates.open()).some(({ kind }) => kind === "failed"), "reporting survives plugin restart");
    } finally { restarted.stop(); }
  } finally { w.stop(); }
});

test("reporting one failed execution does not settle a different failure in the same child", async () => {
  const w = await world({ options: { graceSeconds: { failed: 9, result: 9 } } });
  try {
    await w.worker("audit", "Audit model routes");
    await w.fail("audit", "First input denied", "evt_first");
    await w.emit("session.execution.started", { sessionID: "audit" });
    await w.fail("audit", "Second input malformed", "evt_second");
    const failures = (await w.updates.open()).filter(({ kind }) => kind === "failed");
    assert.equal(failures.length, 2);
    await w.turn("Audit model routes failed: First input denied.");
    assert.deepEqual((await w.updates.open()).filter(({ kind }) => kind === "failed").map(({ detail }) => detail), ["Second input malformed"]);
    await w.turn("Audit model routes failed: Second input malformed.");
    assert.ok(!(await w.updates.open()).some(({ kind }) => kind === "failed"));
  } finally { w.stop(); }
});
test("a new execution can recover the previous terminal failure before its snapshot is replaced", async () => {
  const w = await world({ store: inService(), options: { graceSeconds: { failed: 9, result: 9 } } });
  try {
    await w.worker("audit", "Audit model routes");
    const ended = Date.now() - 20;
    Object.assign(w.sessions.audit, { outcome: "failed", time: { busy: ended + 1, idle: ended }, messages: [
      { id: "msg_prior", type: "idle", time: { created: ended }, outcome: "failed", error: { message: "Earlier inputs failed" } },
    ] });
    await w.emit("session.execution.started", { sessionID: "audit" }, "evt_started");
    await w.done("audit");
    const failure = (await w.updates.open()).find(({ kind }) => kind === "failed");
    assert.equal(failure?.terminalID, "msg_prior");
    assert.equal(failure?.at, ended);
  } finally { w.stop(); }
});

test("installing this does not bring back failures from before", async () => {
  const at = Date.now() - 60_000;
  const w = await world({ options: { graceSeconds: { failed: 0.02 } }, sessions: { root: { id: "root" }, audit: { id: "audit", parentID: "root", title: "Audit model routes",
    outcome: "failed", time: { busy: at - 10, idle: at }, messages: [{ id: "msg_old", type: "idle", time: { created: at }, outcome: "failed", error: { message: "Provider refused" } }] } } });
  try {
    assert.equal((await w.turn("Good morning.")).reminder, undefined);
    await pause(40);
    assert.deepEqual([w.notes, w.pushes], [[], []]);
    assert.deepEqual(await w.updates.open(), []);
  } finally { w.stop(); }
});

test("one failure stays one entry when its event has no time or arrives again after it was told", async () => {
  const w = await world({ store: inService(), options: { graceSeconds: { failed: 9 } } });
  try {
    await w.worker("audit", "Audit model routes");
    const at = Date.now() - 5000;
    Object.assign(w.sessions.audit, { outcome: "failed", time: { busy: at - 10, idle: at }, messages: [
      { id: "msg_one", type: "idle", time: { created: at }, outcome: "failed", error: { message: "Provider refused" } }] });
    assert.equal((await w.turn("Audit model routes failed: Provider refused.")).reminder, undefined);
    await w.fail("audit", "Provider refused", "evt_one");
    assert.deepEqual(await w.updates.open(), []);
  } finally { w.stop(); }
});

test("a known failure is not read from the worker's conversation at every idle", async () => {
  const w = await world({ store: inService(), options: { graceSeconds: { failed: 9 } } });
  try {
    await w.worker("audit", "Audit model routes");
    const at = Date.now() - 20;
    Object.assign(w.sessions.audit, { outcome: "failed", time: { busy: at - 10, idle: at }, messages: [
      { id: "msg_one", type: "idle", time: { created: at }, outcome: "failed", error: { message: "Provider refused" } }] });
    await w.turn("Audit model routes failed: Provider refused.");
    w.reads.length = 0;
    for (let n = 0; n < 5; n++) await w.turn("Nothing new.");
    assert.ok(!w.reads.includes("audit"));
  } finally { w.stop(); }
});

/** A worker whose run failed and whose next run succeeded, with times as OpenCode sets them. */
async function recovered(w, detail = "Provider overloaded") {
  await w.worker("audit", "Audit model routes");
  await w.fail("audit", detail, "evt_first");
  await w.emit("session.execution.started", { sessionID: "audit" });
  Object.assign(w.sessions.audit.time, { busy: Date.now(), idle: Date.now() });
  await w.done("audit");
  w.report("audit", "Audit model routes: 17 routes point at a retired model.");
}

test("a failure the worker has since recovered from is brought up once and never sent to the phone", async () => {
  const w = await world({ options: { graceSeconds: { failed: 0.02, result: 0.02 } } });
  try {
    await recovered(w);
    const { reminder } = await w.turn("Audit model routes: 17 routes point at a retired model.");
    assert.match(reminder, /- Audit model routes: failed in an earlier run: Provider overloaded/);
    for (const reply of ["Noted.", "Hello.", "Still here."]) assert.equal((await w.turn(reply)).reminder, undefined);
    await pause(60);
    assert.equal(w.notes.length, 1);
    assert.deepEqual(w.pushes, []);
    assert.equal((await w.updates.open()).length, 1, "an ignored failure stays listed");
  } finally { w.stop(); }
});

test("a paraphrased failure counts once the coordinator was asked for it", async () => {
  const w = await world({ options: { graceSeconds: { failed: 0.02, result: 0.02 } } });
  try {
    await recovered(w);
    assert.ok((await w.turn("Audit model routes: 17 routes point at a retired model.")).reminder);
    assert.equal((await w.turn("Audit model routes: the first try stopped because the provider was too busy.")).reminder, undefined);
    assert.deepEqual(await w.updates.open(), []);
  } finally { w.stop(); }
});

test("a retry that is still running holds the note about the failure before it", async () => {
  const w = await world({ options: { graceSeconds: { failed: 0.02, result: 9 } } });
  try {
    await w.worker("audit", "Audit model routes");
    await w.fail("audit", "Provider overloaded", "evt_first");
    await w.emit("session.execution.started", { sessionID: "audit" });
    assert.equal((await w.turn("I started it again.")).reminder, undefined);
    await pause(40);
    assert.deepEqual([w.notes, w.pushes], [[], []]);
    assert.equal((await w.updates.open()).length, 1);
    await w.turn("Audit model routes failed because the provider was busy, so I started it again.");
    assert.deepEqual(await w.updates.open(), [], "only the first run has failed, so this can't be about another one");
  } finally { w.stop(); }
});

test("a new failure needs no exact quote because an older one was already told", async () => {
  const w = await world({ options: { graceSeconds: { failed: 9 } } });
  try {
    await w.worker("audit", "Audit model routes");
    await w.fail("audit", "First input denied", "evt_first");
    await w.turn("Audit model routes failed: First input denied.");
    await pause(5);
    await w.emit("session.execution.started", { sessionID: "audit" });
    await w.fail("audit", "Second input malformed", "evt_second");
    assert.equal((await w.updates.open()).length, 1);
    await w.turn("Audit model routes failed again, this time over its input.");
    assert.deepEqual(await w.updates.open(), []);
  } finally { w.stop(); }
});

test("the same error over and over is one entry, not one for each try", async () => {
  const w = await world({ options: { graceSeconds: { failed: 9 } } });
  try {
    await w.worker("audit", "Audit model routes");
    for (const id of ["evt_1", "evt_2", "evt_3"]) {
      await w.emit("session.execution.started", { sessionID: "audit" });
      await w.fail("audit", "Usage limit reached", id);
    }
    assert.deepEqual((await w.updates.open()).map(({ terminalID }) => terminalID), ["msg_3"]);
  } finally { w.stop(); }
});

test("a failure that reached the phone is over once the worker runs again", async () => {
  const w = await world({ options: { graceSeconds: { failed: 0.02 } } });
  try {
    await w.worker("audit", "Audit model routes");
    await w.fail("audit", "Provider overloaded", "evt_first");
    await pause(40);
    for (const reply of ["Noted.", "Hello.", "Still here."]) await w.turn(reply);
    assert.equal(w.pushes.length, 1);
    await w.emit("session.execution.started", { sessionID: "audit" });
    assert.deepEqual(await w.updates.open(), []);
  } finally { w.stop(); }
});

test("a phone alert held overnight is not sent for a failure the worker recovered from", async () => {
  let hold = 100;
  const w = await world({ options: { graceSeconds: { failed: 0.02, result: 9 }, quiet: async () => hold } });
  try {
    await w.worker("audit", "Audit model routes");
    await w.fail("audit", "Provider overloaded", "evt_first");
    await pause(30);
    for (const reply of ["Noted.", "Hello.", "Still here."]) await w.turn(reply);
    assert.ok((await w.updates.open()).some(({ push }) => push));
    await w.emit("session.execution.started", { sessionID: "audit" });
    Object.assign(w.sessions.audit.time, { busy: Date.now(), idle: Date.now() });
    await w.done("audit");
    hold = 0;
    await pause(250);
    assert.deepEqual(w.pushes, []);
  } finally { w.stop(); }
});

test("a result told in other words needs no reminder, and one that was left out gets a single one", async () => {
  const w = await world({ options: { graceSeconds: { result: 0.02 } } });
  try {
    await w.worker("audit", "Audit conveyor routing");
    await w.done("audit");
    w.report("audit", "Cobalt manifests contain exactly 17 mismatched bay labels.");
    assert.equal((await w.turn("Audit conveyor routing: seventeen of the bays carry the wrong tag.")).reminder, undefined);
    await w.worker("scan", "Scan loading docks");
    await w.done("scan");
    w.report("scan", "Dock 4 has an unreadable barcode plate.");
    assert.match((await w.turn("Hello.")).reminder, /Scan loading docks/);
    for (let n = 0; n < 3; n++) assert.equal((await w.turn("Hello.")).reminder, undefined);
    await pause(40);
    assert.equal(w.notes.length, 1);
    assert.deepEqual(await w.updates.open(), []);
  } finally { w.stop(); }
});

test("a line with a task's exact title is about that task alone", () => {
  const titles = ["Convert part 1 of the archive", "Convert part 2 of the archive", "Convert part 2 of the archive for print"];
  const told = (title, reply) => tells({ kind: "result", title }, reply, titles);
  assert.deepEqual(titles.map((title) => told(title, "Convert part 2 of the archive: converted.")), [false, true, false]);
  assert.deepEqual(titles.map((title) => told(title, "Convert part 2 of the archive for print: converted.")), [false, false, true]);
  assert.equal(told(titles[0], "Convert part 1 of the archive: still running."), false);
  const long = "Compare the wholesale prices of the three garden suppliers for the spring and the summer order", kept = `${long.slice(0, 79)}…`;
  assert.equal(tells({ kind: "result", title: kept }, `${long}: the second one is cheapest.`, [kept, ...titles]), true, "a long title is kept cut off");
});

test("a wrap-up covers a result in other words, and a reminder brings up only what it left out", async () => {
  const w = await world({ options: { graceSeconds: { result: 9 } } });
  try {
    const reports = { audit: ["Audit conveyor routing", "Cobalt manifests contain exactly 17 mismatched bay labels."],
      scan: ["Scan loading docks", "Dock 4 has an unreadable barcode plate."], tidy: ["Tidy the shelf plan", "Shelf 9 is listed twice."] };
    for (const [id, [title]] of Object.entries(reports)) await w.worker(id, title);
    for (const [id, [, text]] of Object.entries(reports)) {
      await w.done(id);
      w.sessions[id].time = { busy: Date.now(), idle: Date.now() };
      w.report(id, text);
    }
    const wrap = (await w.step()).find(({ metadata }) => metadata?.source === "unbound-wrap-up");
    w.messages.push({ type: "synthetic", time: { created: Date.now() }, ...wrap });
    const { reminder } = await w.turn("Nothing needs you right now.\nAudit conveyor routing: seventeen of the bays carry the wrong tag.\nScan loading docks: completed.");
    assert.doesNotMatch(reminder, /Audit conveyor routing|Scan loading docks/);
    assert.match(reminder, /Tidy the shelf plan/);
  } finally { w.stop(); }
});

/** A finish check that records what it was asked to bring up. */
const asks = (calls, steps = []) => ({ steps: () => steps, worker: async () => false,
  coordinator: async (input) => { const ready = input.ready.filter(({ text }) => !input.told(text)).map(({ text }) => text); calls.push({ ready, checklist: input.waits ? [] : input.steps }); return false; } });
const plan = (...texts) => ({ next: async () => texts.map((text) => ({ text, mark: async () => {} })), asks: async () => false, promises: async () => [], stop: async () => false, start: async () => undefined });
const todos = (...rows) => ({ type: "assistant", content: [{ type: "tool", name: "todowrite", state: { status: "completed", input: { todos: rows.map(([content, status]) => ({ content, status })) } } }] });

test("a running worker holds the checklist, but not a ready step of the plan", async () => {
  const calls = [];
  const w = await world({ options: { news: false, finish: asks(calls, ["Pack the boxes"]), ledger: plan("Write the labels"), graceSeconds: { result: 9 } } });
  try {
    await w.worker("a", "Count the stock");
    await w.turn("The stock is being counted.", [{ kind: "subagent", childSessionID: "a", sessionID: "root" }]);
    assert.deepEqual(calls, [{ ready: ["Write the labels"], checklist: [] }]);
  } finally { w.stop(); }
});

for (const size of [199, 200, 201, 450]) {
  test(`finish leaves begun steps alone with a running worker at child ${size}`, async (t) => {
    const calls = [];
    const rows = workerPagesFixture(() => [
      ...Array.from({ length: size - 1 }, (_, i) => ({ id: `old-${i}`, parentID: "root" })), w.sessions.last,
    ]);
    const w = await world({ children: rows.list,
      options: { news: false, finish: asks(calls, ["Pack the boxes"]), ledger: plan("Write the labels") } });
    t.after(() => w.stop());
    await w.worker("last", "Count the stock");
    w.messages.push(todos(["Pack the boxes", "in_progress"]));
    await w.turn("The stock is being counted.");
    assert.deepEqual(calls, [{ ready: ["Write the labels"], checklist: [] }]);
  });
}

test("finish still sees a native busy worker before its execution event reaches Role", async (t) => {
  const calls = [];
  const sessions = { root: { id: "root" }, live: { id: "live", parentID: "root", time: { idle: 1, busy: 2 } } };
  const w = await world({ sessions, options: { news: false, finish: asks(calls, ["Pack the boxes"]), ledger: plan() } });
  t.after(() => w.stop());
  w.messages.push(todos(["Pack the boxes", "in_progress"]));
  await w.turn("Work is ongoing.");
  assert.deepEqual(calls, [{ ready: [], checklist: [] }]);
});

test("after restart recovery the unfinished checklist no longer waits for an interrupted worker", async (t) => {
  const realNow = Date.now;
  t.mock.method(Date, "now", () => realNow() + 130_000);
  const calls = [];
  const sessions = { root: { id: "root" }, cut: { id: "cut", parentID: "root", time: { idle: 1, busy: 2 } } };
  const w = await world({ sessions, options: { news: false, finish: asks(calls, ["Pack the boxes"]), ledger: plan() } });
  t.after(() => w.stop());
  w.messages.push(todos(["Pack the boxes", "in_progress"]));
  await w.turn("The work is incomplete.");
  assert.deepEqual(calls, [{ ready: [], checklist: ["Pack the boxes"] }]);
});

test("a worker that waits on a card holds only its own step", async () => {
  const calls = [];
  const w = await world({ options: { news: false, finish: asks(calls, ["Publish the shop", "Pack the boxes"]), ledger: plan("Write the labels"), graceSeconds: { needs_you: 9 } } });
  try {
    w.messages.push(todos(["Publish the shop", "in_progress"], ["Pack the boxes", "pending"]));
    await w.worker("a", "Publish the shop");
    await w.ask("a", "per_1");
    await w.turn("Publish the shop is waiting for your permission.", [{ kind: "subagent", childSessionID: "a", sessionID: "root" }]);
    assert.deepEqual(calls, [{ ready: ["Write the labels"], checklist: ["Pack the boxes"] }]);
  } finally { w.stop(); }
});

test("a step the reply asks about waits, and so does the plan behind an open question in prose", async () => {
  const calls = [];
  const w = await world({ options: { news: false, finish: asks(calls), ledger: plan("Write the labels", "Order the boxes") } });
  try {
    await w.turn("Should I order the boxes in blue?\n\nThe rest goes on.");
    await w.turn("The count is done. Shall I go ahead?");
    assert.deepEqual(calls.map(({ ready }) => ready), [["Write the labels"], []]);
  } finally { w.stop(); }
});

test("looking at the ledger or writing the same checklist again brings no second note", async () => {
  const seen = [];
  const w = await world({ options: { news: false, finish: { steps: () => ["Pack the boxes"], worker: async () => false, coordinator: async ({ listed }) => { seen.push(listed); return false; } } } });
  try {
    const list = todos(["Pack the boxes", "pending"]);
    w.messages.push(list, { type: "assistant", content: [{ type: "tool", name: "ledger", state: { status: "completed", input: {} } }] }, structuredClone(list));
    await w.turn("Looked.");
    w.messages.push(todos(["Pack the boxes", "in_progress"]));
    const at = w.messages.length - 1;
    await w.turn("Begun.");
    assert.deepEqual(seen, [0, at]);
  } finally { w.stop(); }
});

test("a held card lets ready work go first, and still opens when that goes nowhere", async () => {
  const order = [];
  let left = 1;
  const ledger = { ...plan(), next: async () => (left ? [{ text: "Write the labels", mark: async () => { left = 0; } }] : []) };
  const finish = { steps: () => [], worker: async () => false, coordinator: async ({ ready }) => { if (!ready.length) return false; order.push("step"); await ready[0].mark(); return true; } };
  const w = await world({ options: { news: false, finish, ledger, heldCard: async () => { order.push("card"); return true; } } });
  try {
    await w.turn("Which colour do you want?");
    assert.deepEqual(order, ["card"], "the open question may be about that very step");
    order.length = 0;
    await w.turn("The count is done.");
    await w.turn("The labels need the colour first.");
    assert.deepEqual(order, ["step", "card"]);
  } finally { w.stop(); }
});

test("a held card waits for work that moves, not for a worker that waits on a card itself", async () => {
  const cards = [];
  const w = await world({ options: { news: false, heldCard: async () => { cards.push(1); return true; }, graceSeconds: { needs_you: 9 } } });
  try {
    const job = [{ kind: "subagent", childSessionID: "a", sessionID: "root" }];
    await w.worker("a", "Publish the shop");
    await w.turn("Publishing.", job);
    assert.equal(cards.length, 0);
    await w.ask("a", "per_1");
    await w.turn("Publish the shop is waiting for your permission.", job);
    assert.equal(cards.length, 1);
  } finally { w.stop(); }
});

test("catch-up starts on hot activation even while old listeners and an old scan are retained", async () => {
  const listeners = Symbol.for("unbound.listeners");
  const previous = globalThis[listeners];
  const retained = new Map([["updates", new Set([{ listening: true }, { listening: true }])]]);
  globalThis[listeners] = retained;
  let scans = 0;
  let w;
  try {
    w = await world({ old: true, options: {
      settlementPage: async () => { scans++; return { data: [] }; },
    } });
    assert.equal(scans, 1);
    await w.copy();
    assert.equal(scans, 1);
  } finally {
    w?.stop();
    globalThis[listeners] = previous;
  }
});
