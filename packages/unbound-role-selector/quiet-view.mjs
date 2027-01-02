// A quiet end is acknowledged to the installed app, but is not evidence the owner opened the conversation.
import { readFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import { listen } from "./listen.mjs";
import { unreadTurn } from "./unread-visibility.mjs";

const PREFIX = "quiet-view:";
const ROOT_CARD = "quiet-view-card:";
const ROOT_DISPATCH = "quiet-view.v3";
// A recent view does not clear a native push. Leave room for the view request itself before stock's 5s cutoff.
const ROOT_VIEW_MS = 4_000;
const CATCH_UP_TIMEOUT_MS = 5_000;
const TRANSIENT = new Set([408, 502, 503, 504]);
const sessionView = { type: "object", properties: { id: { type: "string" }, viewed: { type: "integer" } }, required: ["id", "viewed"], additionalProperties: false };
const unreadSession = { type: "object", properties: { ...sessionView.properties, idle: { type: "integer", minimum: 0 } },
  required: ["id", "viewed", "idle"], additionalProperties: false };
export const quietViewRPC = {
  id: "unbound.quiet-view", events: {},
  methods: {
    ownerViews: { input: { type: "object", properties: { sessions: { type: "array", maxItems: 250, items: sessionView } }, required: ["sessions"], additionalProperties: false }, output: { type: "object", additionalProperties: true } },
    unread: {
      input: { type: "object", properties: { sessions: { type: "array", maxItems: 32, items: unreadSession } }, required: ["sessions"], additionalProperties: false },
      output: { type: "object", additionalProperties: { type: "string", enum: ["visible", "quiet"] } },
    },
    acknowledgeReviewedTask: {
      input: { type: "object", properties: { id: { type: "string" }, parentID: { type: "string" }, idle: { type: "integer", minimum: 1 } },
        required: ["id", "parentID", "idle"], additionalProperties: false },
      output: { type: "object", properties: { acknowledged: { type: "boolean" } }, required: ["acknowledged"], additionalProperties: false },
    },
  },
};

const rows = (value) => Array.isArray(value) ? value : value?.data;
const provenance = (record, idle) => [record?.next, record?.previous].find((mark) => mark?.idle === idle);
export const quietReceipt = async (ctx, sessionID, idle) => provenance(await ctx.storage.get(PREFIX + sessionID), idle);
const forced = (session, end) => (session.metadata?.["unbound.unread"] ?? -1) >= (end || session.time.created);
const sameLocation = (a, b) => a?.directory === b?.directory && a?.workspaceID === b?.workspaceID;
const rootAt = (session, location) => session && !session.parentID && !session.time?.archived && sameLocation(location, session.location);

/** Read the whole range, not just the latest reply. Omit any result that is not proved. */
async function unreadSince(page, sessionID, viewed, end, idle, deadline) {
  const path = `/api/session/${encodeURIComponent(sessionID)}/message`;
  let query = { order: "desc", limit: "100" }, newer = [], foundEnd = false;
  const cursors = new Set();
  const atStart = () => {
    if (!foundEnd || viewed !== 0) return;
    const status = unreadTurn(newer.reverse(), { knownFirst: true });
    if (status) return { status, ...(status === "visible" && { blockedAt: newer.at(-1)?.time?.created }) };
  };
  while (Date.now() < deadline) {
    const { data, cursor } = await page(path, query);
    if (!Array.isArray(data) || Date.now() >= deadline) return;
    if (!data.length) return atStart();
    for (const message of data) {
      if (!foundEnd) {
        if ((!end || message.id === end) && message.type === "idle" && message.time?.created === idle) {
          foundEnd = true;
          newer.push(message);
        }
        continue;
      }
      if (message.type !== "idle") {
        newer.push(message);
        continue;
      }
      const ending = newer[0];
      const turn = [message, ...newer.reverse()];
      const startAt = message.time.created, endAt = ending?.time?.created;
      if (!Number.isSafeInteger(startAt) || !Number.isSafeInteger(endAt) || startAt < viewed ||
          endAt <= startAt || endAt > idle) return;
      const status = unreadTurn(turn);
      if (!status) return;
      if (status === "visible") return { status, blockedAt: endAt };
      if (startAt === viewed) return { status };
      newer = [message];
    }
    const next = cursor?.next;
    if (!next) return atStart();
    if (cursors.has(next)) return;
    cursors.add(next);
    query = { cursor: next, limit: "100" };
  }
}

async function localService() {
  const config = JSON.parse(await readFile(join(process.env.XDG_CONFIG_HOME || join(homedir(), ".config"), "opencode", "service.json"), "utf8"));
  const { hostname = "127.0.0.1", port, password } = config;
  if (!["127.0.0.1", "localhost", "::1"].includes(hostname) || !Number.isInteger(port) || port < 1 || port > 65535 || typeof password !== "string" || !password)
    throw new Error("the managed loopback service is not configured");
  // Never forward the credential anywhere else or expose it to tools, storage, or logs.
  const base = `http://${hostname === "::1" ? "[::1]" : "127.0.0.1"}:${port}`;
  const authorization = "Basic " + Buffer.from("opencode:" + password).toString("base64");
  const call = (path, init, timeout = 500) => fetch(base + path, {
    ...init, headers: { authorization, "content-type": "application/json" },
    redirect: "error", signal: AbortSignal.timeout(timeout),
  });
  // Inventory and history are read-only. During a settings save, even a loopback
  // read can take several seconds. Retry a transient failure once, not the view.
  async function read(path) {
    for (let attempt = 0; ; attempt++) {
      try {
        const response = await call(path, undefined, CATCH_UP_TIMEOUT_MS);
        if (!response.ok) {
          await response.body?.cancel().catch(() => {});
          throw new Error(`native read returned HTTP ${response.status}`, { cause: { status: response.status } });
        }
        return await response.json();
      } catch (error) {
        const transient = TRANSIENT.has(error?.cause?.status)
          || ["TimeoutError", "AbortError"].includes(error?.name)
          || ["ConnectionRefused", "ECONNREFUSED", "ECONNRESET"].includes(error?.code ?? error?.cause?.code);
        if (attempt || !transient) throw error;
      }
    }
  }
  return {
    async view(sessionID, idle, timeout) {
      const response = await call(`/api/session/${encodeURIComponent(sessionID)}/view`, { method: "POST", body: JSON.stringify({ idle }) }, timeout);
      if (!response.ok) throw new Error(`view returned HTTP ${response.status}`, { cause: { status: response.status } });
    },
    page: (path, query) => read(path + (query ? `?${new URLSearchParams(query)}` : "")),
    loadedLocations: () => read("/api/debug/location"),
    read: async (path) => (await read(path)).data,
  };
}

/** Native activity can change after the parent's pre-idle snapshot, including a descendant started by the app. */
export async function idleTaskTree(ctx, read, sessionID, { allowRecordedWork = false, pass } = {}) {
  const seen = new Set(), waiting = [sessionID];
  while (waiting.length) {
    const id = waiting.pop();
    if (seen.has(id)) return false;
    seen.add(id);
    let cursor;
    const cursors = new Set();
    for (;;) {
      const page = await ctx.session.list(cursor ? { cursor, limit: 100 } : { parentID: id, limit: 100 });
      if (!Array.isArray(page?.data) || page.data.some((row) => row.parentID !== id)) return false;
      waiting.push(...page.data.map((row) => row.id));
      const next = page.cursor?.next;
      if (!next) break;
      if (cursors.has(next)) return false;
      cursors.add(next);
      cursor = next;
    }
  }
  const query = new URLSearchParams({ sessionID, descendants: "true", status: "running" });
  const activeRead = pass ? (pass.active ??= read("/api/session/active")) : read("/api/session/active");
  const [jobs, active] = await Promise.all([read(`/api/experimental/job?${query}`), activeRead]);
  if (!Array.isArray(jobs) || !active || typeof active !== "object" || Array.isArray(active) || jobs.some((job) => job.persistent !== true && !(allowRecordedWork && job.kind === "codemode"))) return false;
  if ([...seen].some((id) => Object.hasOwn(active, id))) return false;
  // A new active descendant can appear after its parent was listed. Inspect the fresh
  // activity inventory too, caching each parent read across the whole inventory and pass.
  const unrelated = new Set();
  const parents = pass ? (pass.parents ??= new Map()) : new Map();
  const loadParent = (id) => {
    if (!parents.has(id)) parents.set(id, (async () => {
      const row = await ctx.session.get({ sessionID: id });
      return row?.id === id ? (row.parentID ?? null) : false;
    })());
    return parents.get(id);
  };
  const check = async (id) => {
    const path = new Set();
    let current = id;
    while (current && !unrelated.has(current)) {
      if (seen.has(current) || path.has(current)) return false;
      path.add(current);
      const parent = await loadParent(current);
      if (parent === false) return false;
      current = parent;
    }
    for (const known of path) unrelated.add(known);
    return true;
  };
  const ids = Object.keys(active);
  let failed = false, next = 0;
  const workers = Array.from({ length: Math.min(16, ids.length) }, async () => {
    while (!failed) {
      const index = next++;
      if (index >= ids.length) return;
      if (!await check(ids[index])) failed = true;
    }
  });
  await Promise.all(workers);
  return !failed;
}

export async function setupQuietView(ctx, { quietRoot = true, reviewedTaskReady } = {}) {
  const { read, view, page, loadedLocations } = await localService();
  const shared = (globalThis[Symbol.for("unbound.quiet-view")] ??= { eligible: new Map(), attention: new Map() });
  shared.attention ??= new Map();
  shared.acknowledging ??= new Set();
  // Only tracked, in-flight badge reads need an invalidation token. Mutations
  // can change history without advancing the idle/viewed watermarks.
  const revisions = shared.unreadRevisions ??= new Map();
  const journal = async (sessionID, idle, viewed) => {
    const previous = await quietReceipt(ctx, sessionID, viewed);
    const next = { idle, ownerViewed: previous?.ownerViewed ?? viewed };
    // A crash before the native write leaves the watermark on the previous entry.
    const key = PREFIX + sessionID;
    await ctx.storage.set(key, { next, ...(previous && { previous }) });
    return () => previous ? ctx.storage.set(key, { next: previous }) : ctx.storage.remove(key);
  };
  const acknowledge = async (task, options) => {
    const { id, parentID, outcome, time } = task, idle = time?.idle, viewed = time?.viewed ?? 0;
    if (!parentID || !idle || outcome !== "succeeded") return false;
    const sameEnd = (row) => row?.parentID === parentID && row.outcome === outcome && row.time?.idle === idle
      && sameLocation(task.location, row.location) && !row.time.archived && !row.revert && !row.time.suspended && !row.time.compacting && (row.time.busy ?? 0) <= idle
      && !forced(row, idle) && !["unbound.keepOpen", "unbound.done", "unbound.resolved"].some((key) => row.metadata?.[key] >= idle);
    const unattended = () => options?.allowRecordedWork || (shared.attention.get(id) ?? 0) <= idle;
    if (!sameEnd(task) || !unattended()) return false;
    if (viewed >= idle) return true;
    const abandon = await journal(id, idle, viewed);
    try {
      // Walk ancestry before taking fresh activity and job snapshots. The final session and card
      // recheck takes place after the inventory; a later ending still cannot inherit this view.
      const idleTree = await idleTaskTree(ctx, read, id, options);
      // Forms and permissions live in memory in the folder that owns the session. Read its own
      // permission route, and only ask forms when that folder is loaded, so a sleeping folder stays asleep.
      const [fresh, permissions] = await Promise.all([
        ctx.session.get({ sessionID: id }), read(`/api/session/${encodeURIComponent(id)}/permission`),
      ]);
      const locations = await loadedLocations();
      const forms = Array.isArray(locations) && locations.some((location) => sameLocation(location, fresh.location))
        ? await ctx.session.form.list({ sessionID: id }) : [];
      if (!idleTree || !sameEnd(fresh) || !unattended() || [forms, permissions].some((list) => !Array.isArray(rows(list)) || rows(list).length)) {
        await abandon();
        return false;
      }
      if ((fresh.time.viewed ?? 0) >= idle) {
        // No call has been sent: this watermark came from someone else.
        await abandon();
        return true;
      }
    } catch (error) {
      await abandon();
      throw error;
    }
    // Unlike a metadata replacement, this cannot overwrite a simultaneous owner mark. Stock
    // advances only to idle, so new work that races this call remains unread.
    try {
      await view(id, idle, CATCH_UP_TIMEOUT_MS);
    } catch (error) {
      // A refusal before dispatch cannot have produced a view. After a transport timeout
      // the commit is ambiguous, so keep the receipt to avoid misreporting an owner visit.
      if ([400, 401, 403, 404].includes(error.cause?.status) || error.cause?.code === "ECONNREFUSED" || error.code === "ConnectionRefused") await abandon();
      throw error;
    }
    const result = await ctx.session.get({ sessionID: id });
    return sameEnd(result) && (result.time.viewed ?? 0) >= idle;
  };
  const acknowledgeTask = async (task, options) => {
    if (shared.acknowledging.has(task.id)) return false;
    shared.acknowledging.add(task.id);
    try {
      return await acknowledge(task, options);
    } finally {
      shared.acknowledging.delete(task.id);
    }
  };
  const requestsFor = (sessionID) => Promise.all([
    ctx.session.form.list({ sessionID }), ctx.permission.list({ sessionID }),
  ]);
  const matches = (session, { idle, viewed }) => session && !session.parentID && !session.time?.archived &&
    (session.time?.idle ?? 0) === idle && (session.time?.viewed ?? 0) === viewed;
  const classify = async (boundary, deadline, loaded) => {
    const { id, idle, viewed } = boundary;
    const session = await ctx.session.get({ sessionID: id });
    if (!matches(session, boundary)) return;
    const ownerViewed = (await quietReceipt(ctx, id, viewed))?.ownerViewed ?? viewed;
    const result = session.revert ? undefined : idle > ownerViewed
      ? await unreadSince(page, id, ownerViewed, undefined, idle, deadline).catch(() => undefined)
      : { status: "quiet" };
    // Requests have their own clock. Even with no new ending, a native card
    // can be opened or answered while the session's idle/viewed pair is unchanged.
    const requests = sameLocation(session.location, ctx.location) ? (await requestsFor(id)).map(rows) : [
      // Forms live only in a loaded location. The plugin SDK's cross-location
      // form method would boot sleeping folders; the permission route will not.
      (await loaded()).some((location) => sameLocation(location, session.location))
        ? rows(await ctx.session.form.list({ sessionID: id })) : [],
      await read(`/api/session/${encodeURIComponent(id)}/permission`),
    ];
    const fresh = await ctx.session.get({ sessionID: id });
    if (!matches(fresh, boundary) || !sameLocation(fresh.location, session.location) ||
        fresh.time?.busy !== session.time?.busy || fresh.time?.updated !== session.time?.updated ||
        requests.some((list) => !Array.isArray(list))) return;
    if (requests.some((list) => list.length)) return "visible";
    if ((fresh.time?.busy ?? 0) > idle && result?.status !== "visible") return;
    return result?.status;
  };
  const rpc = await ctx.rpc.register(quietViewRPC, {
    ownerViews: async ({ sessions }) => Object.fromEntries((await Promise.all(sessions.map(async ({ id, viewed }) => {
      const receipt = await quietReceipt(ctx, id, viewed);
      return receipt ? [id, receipt.ownerViewed] : undefined;
    }))).filter(Boolean)),
    unread: async ({ sessions }) => {
      const answers = [], deadline = Date.now() + CATCH_UP_TIMEOUT_MS;
      if (!quietRoot) return {};
      let inventory;
      const loaded = () => inventory ??= loadedLocations();
      for (let start = 0; start < sessions.length && Date.now() < deadline; start += 4) {
        const batch = await Promise.all(sessions.slice(start, start + 4).map(async (boundary) => {
          try {
            const rev = revisions.get(boundary.id) ?? { readers: 0, changed: 0 };
            revisions.set(boundary.id, rev);
            rev.readers++;
            const changed = rev.changed;
            try {
              const status = await classify(boundary, deadline, loaded);
              return status && rev.changed === changed && [boundary.id, status];
            } finally {
              if (--rev.readers === 0) revisions.delete(boundary.id);
            }
          } catch {
            return undefined;
          }
        }));
        answers.push(...batch.filter(Boolean));
      }
      return Object.fromEntries(answers);
    },
    // One operator-reviewed ending, using exactly the same native view and owner provenance.
    // The caller must already have full server access, and separately verifies the recorded result.
    acknowledgeReviewedTask: async ({ id, parentID, idle }) => {
      const task = await ctx.session.get({ sessionID: id });
      const acknowledged = task?.parentID === parentID && task.time?.idle === idle
        && !!await reviewedTaskReady?.(task) && await acknowledgeTask(task);
      return { acknowledged };
    },
  });
  if (!quietRoot) return { acknowledgeTask, page, stop: () => rpc.dispose?.() };

  // In-flight root candidates and listener slots belong to one classifier version.
  // Only attention, task acknowledgement locks and the durable receipts stay shared.
  const dispatchKey = Symbol.for(`unbound.${ROOT_DISPATCH}`);
  if (!globalThis[dispatchKey]) {
    const state = { eligible: new Map(), checking: new Map(), blocked: new Map(), locations: new Set() };
    // Old listeners retain a reference to these maps. Stop them taking new
    // ownership of an upgraded location; leave other locations undisturbed.
    const previous = globalThis[Symbol.for("unbound.quiet-view.v2")];
    state.prior = [shared, previous].filter(Boolean);
    for (const { eligible } of state.prior) {
      const set = eligible.set.bind(eligible);
      eligible.set = (id, candidate) => {
        if (![...state.locations].some((location) => sameLocation(location, candidate.location))) set(id, candidate);
        return eligible;
      };
    }
    globalThis[dispatchKey] = state;
  }
  const { eligible, checking, blocked, locations } = globalThis[dispatchKey];
  const location = { ...ctx.location };
  const currentBlock = (id, session) => {
    const proof = blocked.get(id);
    if (!proof || (rootAt(session, proof.location) && proof.viewed === (session.time?.viewed ?? 0))) return proof;
    blocked.delete(id);
  };

  await ctx.session.hook("experimental.idle", async ({ sessionID }) => {
    eligible.delete(sessionID);
    checking.delete(sessionID);
    const session = await ctx.session.get({ sessionID });
    currentBlock(sessionID, session);
    if (rootAt(session, location) && !forced(session, session.time?.viewed ?? 0)) {
      // Ask the folder that ran this root only. Its workers' requests have their own cards and alerts,
      // and Proactive checks actual owner visits when scheduling reminders for them.
      const requests = () => requestsFor(sessionID);
      eligible.set(sessionID, { at: Date.now(), location, requests });
      if (eligible.size > 256) eligible.delete(eligible.keys().next().value);
    }
  });
  locations.add(location);
  for (const prior of globalThis[dispatchKey].prior) for (const pending of [prior.eligible, prior.checking]) {
    if (pending) for (const [id, candidate] of pending) if (sameLocation(location, candidate.location)) pending.delete(id);
  }
  const mutations = new Set(["session.message.content.updated", "session.revert.staged", "session.revert.cleared", "session.revert.committed"]);
  const listener = listen(ctx, ROOT_DISPATCH, ["session.execution.succeeded", "session.execution.failed", "session.execution.interrupted", "form.created", "permission.asked", "session.deleted", ...mutations], async (event) => {
    const sessionID = event.data.sessionID ?? event.data.form?.sessionID;
    if (!sessionID) return;
    if (mutations.has(event.type) || event.type === "session.deleted") {
      const revision = revisions.get(sessionID);
      if (revision) revision.changed++;
    }
    if (mutations.has(event.type)) {
      blocked.delete(sessionID);
      checking.delete(sessionID);
      return;
    }
    if (event.type === "form.created" || event.type === "permission.asked") {
      // A card opened and answered during the same turn is gone from the pending list but was real.
      if (event.created <= (shared.attention.get(sessionID) ?? 0)) return;
      const at = event.created;
      shared.attention.delete(sessionID);
      shared.attention.set(sessionID, at);
      if (shared.attention.size > 512) shared.attention.delete(shared.attention.keys().next().value);
      try {
        const session = await ctx.session.get({ sessionID });
        if (!session.parentID && at > ((await ctx.storage.get(ROOT_CARD + sessionID)) ?? 0))
          await ctx.storage.set(ROOT_CARD + sessionID, at);
      } catch (error) {
        console.error("unbound quiet view:", error?.message ?? error);
      }
      return;
    }
    if (event.type === "session.deleted") {
      eligible.delete(sessionID);
      checking.delete(sessionID);
      blocked.delete(sessionID);
      shared.attention.delete(sessionID);
      await ctx.storage.remove(ROOT_CARD + sessionID).catch(() => {});
      return;
    }
    const candidate = eligible.get(sessionID);
    if (!candidate || candidate.at > event.created) return;
    // Claim before awaiting: two loaded locations can receive the same event.
    eligible.delete(sessionID);
    if (event.type !== "session.execution.succeeded") return;
    checking.set(sessionID, candidate);
    // A newer hook or deletion invalidates this check, even if a read returns later.
    const current = () => checking.get(sessionID) === candidate;
    try {
      const session = await ctx.session.get({ sessionID });
      const idle = session.time?.idle;
      const viewed = session.time?.viewed ?? 0;
      const deadline = idle + ROOT_VIEW_MS;
      const cardAppeared = () => (shared.attention.get(sessionID) ?? 0) > viewed;
      const proof = currentBlock(sessionID, session);
      if (!rootAt(session, candidate.location) || idle !== event.created || session.revert ||
          viewed >= idle || forced(session, viewed) || cardAppeared() || Date.now() >= deadline) return;
      if (proof && proof.blockedAt <= idle) return;
      if ((await ctx.storage.get(ROOT_CARD + sessionID) ?? 0) > viewed) return;
      const end = event.id.replace(/^evt_/, "msg_");
      const result = await unreadSince(page, sessionID, viewed, end, idle, deadline);
      if (!current()) return;
      if (result?.status !== "quiet") {
        if (result?.blockedAt !== undefined) {
          blocked.set(sessionID, { viewed, location: candidate.location, blockedAt: result.blockedAt });
          if (blocked.size > 256) blocked.delete(blocked.keys().next().value);
        }
        return;
      }
      const requests = await candidate.requests();
      if (!current() || requests.some((list) => !Array.isArray(rows(list)) || rows(list).length)) return;
      const abandon = await journal(sessionID, idle, viewed);
      try {
        const fresh = await ctx.session.get({ sessionID });
        if (!current() || !rootAt(fresh, candidate.location) || fresh.revert || fresh.time?.idle !== idle || (fresh.time?.viewed ?? 0) !== viewed ||
            forced(fresh, viewed) || cardAppeared() || Date.now() >= deadline) {
          await abandon();
          return;
        }
      } catch (error) {
        await abandon();
        throw error;
      }
      try {
        await view(sessionID, idle);
      } catch (error) {
        // A refusal before dispatch cannot have produced a view. After a transport timeout
        // the commit is ambiguous, so keep the receipt to avoid misreporting an owner visit.
        if ([400, 401, 403, 404].includes(error.cause?.status) || error.cause?.code === "ECONNREFUSED" || error.code === "ConnectionRefused") await abandon();
        throw error;
      }
    } catch (error) {
      console.error("unbound quiet view:", error?.message ?? error);
    } finally {
      if (current()) checking.delete(sessionID);
    }
  });
  return { acknowledgeTask, page, stop: () => { listener.stop(); locations.delete(location); return rpc.dispose?.(); } };
}
