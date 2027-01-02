import assert from "node:assert/strict";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { test } from "node:test";

import { listen } from "./listen.mjs";
import { quietReceipt, setupQuietView } from "./quiet-view.mjs";

// Standalone model of the 964eaf685 legacy root dispatch path, using the real
// listener and the old process-wide queue. A full baseline checkout can replace
// it to exercise the same tests against both complete plugin revisions.
const baseline = process.env.QUIET_VIEW_BASELINE && (await import(process.env.QUIET_VIEW_BASELINE)).setupQuietView;
async function legacyRoot(ctx) {
  const shared = globalThis[Symbol.for("unbound.quiet-view")] ??= { eligible: new Map(), attention: new Map() };
  await ctx.session.hook("experimental.idle", async ({ sessionID }) => {
    shared.eligible.delete(sessionID);
    const session = await ctx.session.get({ sessionID });
    if (!session.parentID && session.location.directory === ctx.location.directory) {
      shared.eligible.set(sessionID, { before: session.time.idle, at: Date.now(), location: session.location,
        requests: async () => [[], []] });
    }
  });
  return listen(ctx, "quiet-view", ["session.execution.succeeded"], async (event) => {
    const id = event.data.sessionID;
    const candidate = shared.eligible.get(id);
    if (!candidate || candidate.at > event.created) return;
    shared.eligible.delete(id);
    const session = await ctx.session.get({ sessionID: id });
    if (session.time.idle !== event.created || session.time.viewed >= event.created) return;
    const messages = await ctx.session.context({ sessionID: id });
    if (!messages.some((row) => row.type === "assistant" && row.content[0]?.text === "<quiet>No update.</quiet>")) return;
    await ctx.storage.set(`quiet-view:${id}`, { next: { idle: event.created, ownerViewed: session.time.viewed } });
    await fetch(`http://127.0.0.1:9/api/session/${id}/view`, { method: "POST", body: JSON.stringify({ idle: event.created }) });
  });
}

async function fixture(t) {
  const home = await mkdtemp(join(process.env.TMPDIR ?? tmpdir(), "quiet-view-"));
  const previous = process.env.XDG_CONFIG_HOME;
  process.env.XDG_CONFIG_HOME = home;
  const streams = new Set(), stops = [], hooks = new Map(), store = new Map();
  const views = [], errors = [], calls = { form: 0, permission: 0 };
  const state = {
    now: Date.now(), pages: 0, delay: 0, missing: false, readError: false, viewStatus: 0, permissionReads: 0,
    location: { directory: "/fixture", workspaceID: "original" },
  };
  const session = { id: "root", time: { created: state.now - 20_000, idle: 0, viewed: 0 }, location: state.location };
  let history = [];
  t.after(async () => {
    for (const stop of stops.reverse()) stop();
    if (previous === undefined) delete process.env.XDG_CONFIG_HOME;
    else process.env.XDG_CONFIG_HOME = previous;
    for (const name of ["unbound.quiet-view", "unbound.quiet-view.v2", "unbound.quiet-view.v3", "unbound.listeners"]) delete globalThis[Symbol.for(name)];
    await rm(home, { recursive: true, force: true });
  });
  await mkdir(join(home, "opencode"));
  await writeFile(join(home, "opencode/service.json"), JSON.stringify({ port: 9, password: "fixture" }));
  t.mock.method(Date, "now", () => state.now);
  t.mock.method(console, "error", (...args) => errors.push(args.join(" ")));
  t.mock.method(globalThis, "fetch", async (address, init) => {
    const url = new URL(address);
    assert.equal(url.origin, "http://127.0.0.1:9");
    if (url.pathname === "/api/session/root/view") {
      assert.equal(init.method, "POST");
      const { idle } = JSON.parse(init.body);
      views.push(idle);
      if (state.viewStatus) return new Response(null, { status: state.viewStatus });
      session.time.viewed = Math.max(session.time.viewed, idle);
      return new Response(null, { status: 204 });
    }
    if (url.pathname === "/api/debug/location") return Response.json(state.locations ?? [state.location]);
    if (url.pathname === "/api/session/active") return Response.json({ data: {} });
    if (url.pathname === "/api/experimental/job") return Response.json({ data: [] });
    if (url.pathname === "/api/session/root/permission") {
      state.permissionReads++;
      return Response.json({ data: state.permissions ?? [] });
    }
    assert.equal(url.pathname, "/api/session/root/message");
    assert.equal(url.searchParams.get("limit"), "100");
    state.pages++;
    if (state.delay) await delay(state.delay);
    if (state.readError) return new Response(null, { status: 500 });
    if (state.missing) return Response.json({ data: [] });
    const from = Number(url.searchParams.get("cursor") ?? history.length);
    if (from === history.length) assert.equal(url.searchParams.get("order"), "desc");
    const to = Math.max(0, from - 100);
    const payload = { data: history.slice(to, from).reverse(), cursor: to ? { next: String(to) } : undefined };
    await state.beforePageReturns?.();
    return Response.json(payload);
  });

  function context(label, location) {
    const storage = {
      get: async (key) => structuredClone(store.get(key)),
      set: async (key, value) => {
        store.set(key, structuredClone(value));
        if (key.startsWith("quiet-view:")) await state.afterReceiptSet?.();
      },
      remove: async (key) => void store.delete(key),
    };
    return {
      location, storage,
      session: {
        get: async () => structuredClone(session),
        list: async () => ({ data: [] }),
        context: async () => structuredClone(history.slice(-6)),
        form: { list: async () => { calls.form++; return state.forms ?? [] } },
        hook: async (name, run) => {
          assert.equal(name, "experimental.idle");
          hooks.set(label, run);
        },
      },
      permission: { list: async () => { calls.permission++; return state.permissions ?? [] } },
      rpc: { register: async (_, methods) => (state.methods = methods, {}) },
      event: {
        async *subscribe({ signal, types }) {
          const stream = { label, types, queue: [], wake: () => {} };
          streams.add(stream);
          signal.addEventListener("abort", () => { streams.delete(stream); stream.wake(); }, { once: true });
          while (!signal.aborted) {
            const entry = stream.queue.shift();
            if (!entry) { await new Promise((resolve) => { stream.wake = resolve; }); continue; }
            try { yield entry.event; }
            finally { entry.done(); }
          }
        },
      },
    };
  }
  const active = () => [...streams].map((stream) => stream.label);
  async function emit(event, only = () => true) {
    await Promise.all([...streams].filter(({ label, types }) => only(label) && types.includes(event.type)).map((stream) =>
      new Promise((done) => { stream.queue.push({ event, done }); stream.wake(); })));
  }
  function turn(text = "<quiet>No update.</quiet>", reasoning = "") {
    const at = state.now += 10;
    history.push(
      { id: `input-${at}`, type: "synthetic", metadata: { source: "subagent" }, time: { created: at - 2 } },
      { id: `reply-${at}`, type: "assistant", finish: "stop", content: [...(reasoning ? [{ type: "reasoning", text: reasoning }] : []), { type: "text", text }], time: { created: at - 1, completed: at - 1 } },
      { id: `msg_${at}`, type: "idle", outcome: "succeeded", time: { created: at } },
    );
    session.time.idle = at;
    return { id: `evt_${at}`, type: "session.execution.succeeded", created: at, data: { sessionID: session.id } };
  }
  async function load(label, impl = setupQuietView, location = state.location) {
    const ctx = context(label, location);
    const handle = await impl(ctx);
    stops.push(() => handle.stop());
    return ctx;
  }
  async function offer(...labels) {
    for (const label of labels) await hooks.get(label)({ sessionID: session.id });
  }
  return { state, session, views, errors, calls, active, emit, turn, offer, load, resetHistory: () => { history = []; } };
}

test("the same read-only badge query covers earlier visible replies, exact quiet, requests and stale boundaries", async (t) => {
  const w = await fixture(t);
  await w.load("only");
  const read = w.turn();
  w.session.time.viewed = read.created;
  const badge = (idle = w.session.time.idle, viewed = w.session.time.viewed) =>
    w.state.methods.unread({ sessions: [{ id: w.session.id, idle, viewed }] });
  assert.deepEqual(await badge(), { root: "quiet" });
  const prose = w.turn("The answer for the other agent is visible.");
  w.turn();
  assert.deepEqual(await badge(), { root: "visible" });
  assert.deepEqual(await badge(prose.created), {});
  w.session.time.viewed = prose.created;
  assert.deepEqual(await badge(), { root: "quiet" });
  w.state.forms = [{}];
  assert.deepEqual(await badge(), { root: "visible" });
  w.state.readError = true;
  assert.deepEqual(await badge(), { root: "visible" }, "a history read error cannot hide an open card");
  w.state.readError = false;
  w.state.forms = [];
  w.state.permissions = [{}];
  assert.deepEqual(await badge(), { root: "visible" });
  w.state.permissions = [];
  w.state.beforePageReturns = async () => {
    delete w.state.beforePageReturns;
    await w.emit({ type: "session.message.content.updated", created: w.state.now, data: { sessionID: "root" } });
  };
  assert.deepEqual(await badge(), {}, "a concurrent edit invalidates quiet evidence even if the clocks do not change");
  w.state.beforePageReturns = () => w.turn("A newer ending changed the snapshot.");
  assert.deepEqual(await badge(), {});
  assert.deepEqual(w.views, []);
});

test("two retained legacy listeners neither take a new candidate nor starve its listener", async (t) => {
  const w = await fixture(t);
  for (const label of ["old-a", "old-b"]) await w.load(label, baseline || legacyRoot, { directory: `/${label}` });
  const ctx = await w.load("new");
  await w.offer("new");
  const end = w.turn();
  await w.emit(end, (label) => label.startsWith("old"));
  assert.deepEqual(w.views, [], "legacy listeners must not consume a candidate offered by the new hook");
  assert.deepEqual(w.active(), ["old-a", "old-b", "new"]);
  await w.emit(end);
  assert.deepEqual(w.views, [end.created]);
  assert.equal((await quietReceipt(ctx, "root", end.created)).ownerViewed, 0);
});

test("an old hook cannot acknowledge the same ending after its root became a worker", async (t) => {
  for (const oldHook of ["before reload", "after new hook"]) await t.test(oldHook, async (sub) => {
    const w = await fixture(sub);
    await w.load("old", baseline || legacyRoot);
    if (oldHook === "before reload") await w.offer("old");
    const ctx = await w.load("new");
    await w.offer("new");
    if (oldHook === "after new hook") await w.offer("old");
    const end = w.turn();
    w.session.parentID = "parent";
    await w.emit(end);
    assert.deepEqual(w.views, []);
    assert.equal(await quietReceipt(ctx, "root", end.created), undefined);
  });
});

test("the new listener cannot take work from a location that has not reloaded", async (t) => {
  const w = await fixture(t);
  await w.load("old", baseline || legacyRoot);
  const ctx = await w.load("new", setupQuietView, { directory: "/other" });
  await w.offer("old");
  const end = w.turn();
  await w.emit(end, (label) => label === "new");
  assert.deepEqual(w.views, []);
  await w.emit(end, (label) => label === "old");
  assert.deepEqual(w.views, [end.created]);
  assert.equal((await quietReceipt(ctx, "root", end.created)).ownerViewed, 0);
});

async function longUnread(t, impl) {
  const w = await fixture(t);
  await w.load("only", impl);
  w.session.time.viewed = w.turn().created;
  w.turn(`Earlier news the owner has not read. ${"Earlier news. ".repeat(64)}`);
  for (let n = 0; n < 350; n++) w.turn(undefined, "Quiet background progress. ".repeat(24));
  w.state.delay = 1;
  const started = performance.now(), pageCounts = [];
  for (let n = 0; n < 6; n++) {
    const prior = w.state.pages;
    await w.offer("only");
    await w.emit(w.turn());
    pageCounts.push(w.state.pages - prior);
  }
  t.diagnostic(`${pageCounts.join("+")} history pages, ${(performance.now() - started).toFixed(1)} ms`);
  assert.deepEqual(w.errors, []);
  assert.deepEqual(w.views, []);
  return pageCounts;
}

test("later quiet endings skip long history once it proves earlier unread news", async (t) => {
  if (baseline) await t.test("unmodified baseline", async (sub) => {
    assert.deepEqual(await longUnread(sub, baseline), [11, 11, 11, 11, 11, 11]);
  });
  assert.deepEqual(await longUnread(t, setupQuietView), [11, 0, 0, 0, 0, 0]);
});

test("an exact changed view timestamp invalidates the cached blocker", async (t) => {
  const w = await fixture(t);
  const ctx = await w.load("only");
  const read = w.turn();
  w.session.time.viewed = read.created;
  const news = w.turn("The result is ready.");
  await w.offer("only");
  await w.emit(w.turn());
  assert.equal(w.state.pages, 1);
  assert.deepEqual(w.views, []);

  w.session.time.viewed = news.created;
  await w.offer("only");
  const next = w.turn();
  await w.emit(next);
  assert.equal(w.state.pages, 2);
  assert.deepEqual(w.views, [next.created]);
  assert.equal((await quietReceipt(ctx, "root", next.created)).ownerViewed, news.created);
});

test("a missing viewed boundary or a history read failure does not cache a blocker", async (t) => {
  const w = await fixture(t);
  await w.load("only");
  const ownerViewed = w.turn().created;
  w.session.time.viewed = ownerViewed - 1; // A real turn exists, but there is no exact boundary.
  for (const fault of ["missing", "readError", undefined, undefined]) {
    if (fault) w.state[fault] = true;
    await w.offer("only");
    await w.emit(w.turn());
    if (fault) w.state[fault] = false;
  }
  assert.equal(w.state.pages, 4);
  assert.equal(w.errors.length, 1);
  assert.deepEqual(w.views, []);

  w.session.time.viewed = ownerViewed;
  await w.offer("only");
  const next = w.turn();
  await w.emit(next);
  assert.equal(w.state.pages, 5);
  assert.deepEqual(w.views, [next.created]);
});

test("deletion or a different location discards proof at the same viewed timestamp", async (t) => {
  for (const reason of ["delete", "workspace", "reparent"]) await t.test(reason, async (sub) => {
    const w = await fixture(sub);
    const location = w.state.location;
    await w.load("original");
    w.session.time.viewed = w.turn().created;
    w.turn("The result is ready.");
    await w.offer("original");
    await w.emit(w.turn());
    assert.equal(w.state.pages, 1);

    let label = "original";
    if (reason === "delete") {
      await w.emit({ type: "session.deleted", created: w.state.now, data: { sessionID: "root" } });
    } else if (reason === "reparent") {
      w.session.parentID = "parent";
      await w.offer("original");
      await w.emit(w.turn());
      delete w.session.parentID;
    } else {
      const moved = { ...location, workspaceID: "new" };
      await w.load("moved", setupQuietView, moved);
      w.session.location = moved;
      label = "moved";
    }
    w.resetHistory();
    w.session.time.idle = w.session.time.viewed;
    w.turn();
    await w.offer(label);
    const next = w.turn();
    await w.emit(next);
    // No view because the exact old boundary is absent; must try the history again.
    assert.equal(w.state.pages, 2);
    assert.deepEqual(w.views, []);
  });
});

test("a history read in flight cannot recreate a cache entry after deletion", async (t) => {
  const w = await fixture(t);
  await w.load("original");
  await w.load("observer", setupQuietView, { directory: "/other" });
  w.session.time.viewed = w.turn().created;
  w.turn("The result is ready.");
  await w.offer("original");
  const ending = w.turn();
  w.state.beforePageReturns = async () => {
    delete w.state.beforePageReturns;
    await w.emit({ type: "session.deleted", created: w.state.now, data: { sessionID: "root" } }, (label) => label === "observer");
  };
  await w.emit(ending, (label) => label === "original");
  assert.deepEqual(w.views, []);
  assert.equal(w.state.pages, 1);

  await w.offer("original");
  await w.emit(w.turn());
  assert.equal(w.state.pages, 2);
  assert.deepEqual(w.views, []);
});

test("a quiet receipt is rolled back when the root listener abandons its view", async (t) => {
  const w = await fixture(t);
  const ctx = await w.load("only");
  const read = w.turn();
  w.session.time.viewed = read.created;
  const news = w.turn();
  w.state.afterReceiptSet = () => { w.session.time.viewed = news.created; };
  await w.offer("only");
  await w.emit(news);
  assert.equal(await quietReceipt(ctx, "root", news.created), undefined, "an owner visit during the check leaves no receipt");
  delete w.state.afterReceiptSet;

  const next = w.turn();
  w.state.viewStatus = 400;
  await w.offer("only");
  await w.emit(next);
  assert.equal(w.errors.length, 1);
  assert.equal(await quietReceipt(ctx, "root", next.created), undefined, "a refused view leaves no receipt");
});

for (const loaded of [false, true]) test(`acknowledging a task in a ${loaded ? "loaded" : "sleeping"} folder reads its own permission route only`, async (t) => {
  const w = await fixture(t);
  w.session.parentID = "parent";
  w.session.outcome = "succeeded";
  const end = w.turn("<quiet>No update.</quiet>").created;
  w.state.locations = loaded ? [w.state.location] : [];
  await w.load("only", (context) => setupQuietView(context, { reviewedTaskReady: async () => true }));
  assert.deepEqual(await w.state.methods.acknowledgeReviewedTask({ id: "root", parentID: "parent", idle: end }), { acknowledged: true });
  assert.equal(w.state.permissionReads, 1, "the session's own permission route was checked");
  assert.equal(w.calls.permission, 0, "the plugin's own folder permissions were never queried");
  assert.equal(w.calls.form, loaded ? 1 : 0, "forms are only read when the task's folder is loaded");
  assert.deepEqual(w.views, [end]);
});
