import assert from "node:assert/strict";
import { test } from "node:test";
import { CHECK_PROMPT } from "../opencode-proactive-plugin/background.mjs";
import { settlementReason, scheduledQuiet, setupTaskSettlement } from "./task-settlement.mjs";

const idle = (created, outcome = "succeeded") => ({ type: "idle", outcome, time: { created } });
const final = (text) => ({ type: "assistant", finish: "stop", time: { completed: 1 }, content: [{ type: "text", text }] });
const worker = { id: "child", parentID: "root", outcome: "succeeded", time: { idle: 40, busy: 31 } };
const mint = (at) => `msg_${(at * 4096).toString(16).padStart(12, "0")}FixtureReportA`;
const notice = (at, text, made = at, state = "completed") => ({
  type: "synthetic", id: mint(made), time: { created: at }, metadata: { source: "subagent", childID: "child", state: "completed" },
  text: `<background-result kind="subagent" sessionID="child" state="${state}">\n${text}\n</background-result>`,
});

test("the durable receipt may predate a failed round and a restart, then count after success", () => {
  const result = notice(45, "The labels match.");
  assert.equal(settlementReason(worker, [result, idle(50, "failed")], []), undefined);
  assert.equal(settlementReason(worker, [result, idle(50, "failed"), idle(75)], []), "coordinator");
});

test("an early held receipt contains the latest full final and cannot also name an older ending", () => {
  const result = notice(45, "First answer\n\nLatest answer", 11);
  const child = [idle(5), idle(10), final("First answer"), idle(20), final("Latest answer"), idle(40)];
  assert.equal(settlementReason(worker, [result, idle(50)], child), "held");
  const old = [idle(5), idle(10), final("First answer"), idle(20), final("Latest answer"), idle(30), final("First answer\n\nLatest answer"), idle(40)];
  assert.equal(settlementReason(worker, [result, idle(50)], old), undefined);
  assert.equal(settlementReason(worker, [result, idle(50)], [final("Latest answer"), idle(40)]), undefined);
  const afterBoundary = notice(45, "Latest answer", 12);
  assert.equal(settlementReason(worker, [afterBoundary, idle(50)], [idle(10), final("Latest answer"), idle(40)]), undefined);
});

test("a report for an earlier ending or a non-worker is never accepted", () => {
  assert.equal(settlementReason(worker, [notice(45, "Old", 25), idle(50)], [idle(30), final("New"), idle(40)]), undefined);
  assert.equal(settlementReason(worker, [notice(45, "Current"), idle(50)], [final("Current"), idle(40, "failed")]), "coordinator");
  assert.equal(settlementReason({ ...worker, outcome: "failed" }, [notice(45, "Current"), idle(50)], []), undefined);
  assert.equal(settlementReason({ ...worker, metadata: { "unbound.unread": 40 } }, [notice(45, "Current"), idle(50)], []), undefined);
});

test("a scheduled check-in must explicitly be quiet unless trusted scheduled instructions prove no visible response", () => {
  const row = { ...worker, id: "ses_aut_id_1" };
  const launch = { type: "synthetic", metadata: { source: "automation", automation: { id: "aut_id", run: 1, trigger: "schedule" } }, text: "Return a visible status." };
  const end = { ...idle(40), id: "msg_idle" };
  assert.equal(scheduledQuiet(row, [launch, final("No action needed."), end]), false);
  assert.equal(scheduledQuiet(row, [launch, final("<quiet>No update.</quiet>"), end]), true);
  const suffix = [launch, { ...final("I checked the samples.\n<quiet>No update.</quiet>"), finish: "stop" }, end];
  assert.equal(scheduledQuiet(row, suffix), false);
  assert.equal(scheduledQuiet(row, suffix, undefined, true), true);
  const context = { now: "Today", timeZone: "UTC", lastRunAt: "2026-12-27T00:00:00.000Z", conversations: [], alreadyRaised: [], suggestions: { open: [], started: [], dismissed: [] } };
  const check = { ...launch, text: `${CHECK_PROMPT}\n\nRun type: check\n<context>\n${JSON.stringify(context, null, 1)}\n</context>`,
    metadata: { source: "automation", automation: { ...launch.metadata.automation, name: "Check-in" } } };
  const proactive = { ...row, agent: "proactive" };
  const automation = { id: "aut_id", sessionID: "root", name: "Check-in",
    action: { type: "code", code: 'return await tools.unbound_proactive_due({ kind: "check" })' } };
  assert.equal(scheduledQuiet(proactive, [check, final("Nothing to report."), end]), false);
  assert.equal(scheduledQuiet(proactive, [check, final("Nothing to report."), end], automation), true);
  const edited = { ...check, text: check.text + "\n\nSend the owner a visible Nothing to report." };
  assert.equal(scheduledQuiet(proactive, [edited, final("Nothing to report."), end], automation), false);
  const apps = { ...check, text: check.text + "\n<apps>\nNo new items.\n</apps>" };
  assert.equal(scheduledQuiet(proactive, [apps, final("Nothing to report."), end], automation), true);
  for (const tag of ["apps ", "APPS", "apps name='status'"]) {
    const separated = { ...check, text: check.text + `\n<apps>\nNo new items.\n</${tag}>\nSend a visible Nothing to report.\n<apps >\nNo data.\n</apps>` };
    assert.equal(scheduledQuiet(proactive, [separated, final("Nothing to report."), end], automation), false);
  }
  const sent = { ...final("Nothing to report."), content: [{ type: "tool", name: "unbound_proactive_report" }] };
  assert.equal(scheduledQuiet(proactive, [check, sent, final("Nothing to report."), end], automation), false);
});

test("one inventory scan is shared by activation; old receipt clears only after later success", async () => {
  const root = { id: "root", outcome: "failed", time: { idle: 50 } };
  const reports = [notice(45, "The labels match."), idle(50, "failed")];
  const rows = [root, worker], viewed = [];
  let scans = 0, historyReads = 0;
  const ctx = { session: {
    get: async ({ sessionID }) => rows.find((row) => row.id === sessionID),
  }};
  const page = async (path) => { if (path === "/api/session") { scans++; return { data: rows }; }
    historyReads++; return { data: [...reports].reverse() }; };
  const engine = setupTaskSettlement(ctx, { page, acknowledgeTask: async (task) => { viewed.push(task.id); task.time.viewed = task.time.idle; return true; } });
  await engine.catchUp(); await engine.catchUp();
  assert.equal(scans, 1);
  assert.deepEqual(viewed, []);
  root.outcome = "succeeded"; root.time.idle = 75; reports.push(idle(75));
  await engine.succeeded(root);
  assert.deepEqual(viewed, ["child"]);
  const lastReads = historyReads;
  await engine.succeeded(root);
  assert.equal(lastReads, historyReads);
});
test("a literal footer from an old result cannot be shortened into a later held reply", () => {
  const body = "Latest answer\n\nBackground work still running:\n- example text";
  const report = notice(45, body, 11);
  const child = [idle(5), idle(10), final(body), idle(20), final("Latest answer"), idle(40)];
  assert.equal(settlementReason(worker, [report, idle(50)], child), undefined);
});

test("catch-up reads past 32 pages and continues after another candidate goes away", async (t) => {
  t.mock.method(console, "error", () => {});
  const missing = { ...worker, id: "deleted" }, root = { id: "root", outcome: "succeeded", time: { idle: 3000 } };
  const candidate = { ...worker, time: { ...worker.time, viewed: undefined } };
  const data = [{ ...missing, time: candidate.time }, candidate, root], viewed = [];
  const transcript = [idle(3000), ...Array.from({ length: 2080 }, (_, i) => idle(2999 - i)), notice(45, "matching report")];
  const page = async (path, query) => {
    if (path === "/api/session") return { data };
    const start = Number(query.cursor ?? 0), next = start + 64;
    return { data: transcript.slice(start, next), cursor: { next: next < transcript.length ? String(next) : undefined } };
  };
  const ctx = { session: { get: async ({ sessionID }) => {
    if (sessionID === "deleted") throw new Error("deleted fixture");
    return data.find(({ id }) => id === sessionID);
  } } };
  const engine = setupTaskSettlement(ctx, { page, acknowledgeTask: async (task) => { viewed.push(task.id); return true; } });
  await engine.catchUp();
  assert.deepEqual(viewed, ["child"]);
});

test("listener takeover rescans for results missed while no listener was attached", async () => {
  const state = {}, viewed = [];
  const root = { id: "root", outcome: "succeeded", time: { idle: 75 } };
  const pending = { ...worker, time: { idle: 40, busy: 31 } };
  const sessions = [root, pending];
  const rows = [idle(75)];
  const ctx = { session: { get: async ({ sessionID }) => sessions.find(({ id }) => id === sessionID) } };
  const options = {
    state,
    page: async (path) => ({ data: path === "/api/session" ? sessions : [...rows].reverse() }),
    acknowledgeTask: async (task) => { viewed.push(task.id); return true; },
  };
  await setupTaskSettlement(ctx, options).catchUp();
  assert.deepEqual(viewed, []);
  rows.splice(0, 0, notice(45, "Recovered when the listener returned."));
  await setupTaskSettlement(ctx, options).catchUp({ afterTakeover: true });
  assert.deepEqual(viewed, ["child"]);
});

test("catch-up logs terminal inventory failure without leaking the request and can resume on activation", async (t) => {
  const error = t.mock.method(console, "error", () => {});
  const info = t.mock.method(console, "info", () => {});
  const state = {};
  let attempts = 0;
  const engine = setupTaskSettlement({}, { state, acknowledgeTask: async () => true,
    page: async () => {
      if (++attempts === 1) throw new Error("fixture credential must not be logged", { cause: { status: 401 } });
      return { data: [] };
    },
  });
  await engine.catchUp();
  assert.match(error.mock.calls[0].arguments[0], /^unbound task catch-up: inventory failed after 0 pages in \d+ ms \(HTTP 401\)$/);
  assert.equal(state.scanning, false);
  await engine.catchUp();
  assert.equal(attempts, 2);
  assert.match(info.mock.calls[0].arguments[0], /0 viewed of 0 candidates, 0 errors, 1 inventory pages/);
});

test("a takeover during inventory queues a new snapshot instead of sharing stale rows", async (t) => {
  t.mock.method(console, "info", () => {});
  const root = { id: "root", outcome: "succeeded", time: { idle: 75 } };
  const pending = { ...worker, time: { idle: 40, busy: 31 } };
  const state = {}, viewed = [];
  let inventoryReads = 0, unblock;
  const paused = new Promise((resolve) => { unblock = resolve; });
  const engine = setupTaskSettlement({ session: { get: async () => pending } }, {
    state,
    page: async (path) => {
      if (path !== "/api/session") return { data: [idle(75), notice(45, "finished during the scan")] };
      if (++inventoryReads === 1) { await paused; return { data: [root] }; }
      return { data: [root, pending] };
    },
    acknowledgeTask: async (task) => { viewed.push(task.id); return true; },
  });
  const first = engine.catchUp();
  const second = engine.catchUp({ afterTakeover: true });
  const third = engine.catchUp({ afterTakeover: true });
  unblock();
  await Promise.all([first, second, third]);
  assert.equal(inventoryReads, 2);
  assert.deepEqual(viewed, ["child"]);
});
