// Reconcile native worker endings without a model request, both live and after missed events.
import { createHash } from "node:crypto";
import { nativeTurn } from "./alerts.mjs";
import { alertText, isRoutine } from "./news.mjs";

const time = (message) => message?.time?.created;
const scheduled = (task) => task.id.startsWith("ses_aut_");
const ownerStarted = (task) => task?.metadata?.["unbound.ownerStart"] === task?.id;
const notSet = (task, idle) => !["unbound.keepOpen", "unbound.unread", "unbound.done", "unbound.resolved"]
  .some((key) => task.metadata?.[key] >= idle);

export function reviewable(task) {
  const idle = task?.time?.idle;
  return Boolean(task?.parentID && !ownerStarted(task) && task.outcome === "succeeded" && idle > 0 && !task.time.archived && !task.revert
    && !task.time.suspended && !task.time.compacting && (task.time.busy ?? 0) <= idle && (task.time.viewed ?? 0) < idle && notSet(task, idle));
}

// Stock 2.6.7's ascending native IDs keep the low 36 timestamp bits. Delivery can
// promote an old inbox item much later, so delivery time alone cannot identify the run.
function minted(id, at) {
  const match = /^msg_([a-f0-9]{12})[A-Za-z0-9]{14}$/.exec(id);
  if (!match || !Number.isFinite(at)) return;
  const period = 2 ** 36, low = Math.floor(Number.parseInt(match[1], 16) / 4096);
  const guess = Math.floor(at / period) * period + low;
  return guess <= at ? guess : guess - period;
}

const receipt = (message) => message.type === "synthetic" && message.metadata?.source === "subagent";
const parts = (message) => (message?.content ?? []).filter(({ type }) => type === "text")
  .map(({ text }) => text).filter((text) => typeof text === "string" && text.length);

function nativeResult(message, id) {
  if (message.metadata?.state !== "completed") return;
  const match = /^<background-result ([^\n]*)>\n([\s\S]*)\n<\/background-result>$/.exec(message.text ?? "");
  if (!match || !match[1].startsWith(`kind="subagent" sessionID="${id}" `)
      || !/^state="(?:completed|running)"/.test(match[1].slice(`kind="subagent" sessionID="${id}" `.length))) return;
  // A "running" wrapper may add a footer, but its delimiter can also appear in
  // the worker's own words. Never truncate a body to certify a held generation.
  return match[2];
}

function finals(messages) {
  const table = [];
  let last;
  for (const message of messages) {
    if (message.type === "assistant") last = message;
    if (message.type !== "idle") continue;
    table.push({ end: time(message), outcome: message.outcome,
      body: last?.time?.completed !== undefined && !last.error ? parts(last).join("\n\n") : "" });
    last = undefined;
  }
  return table;
}

// A held dispatch may span multiple successful child turns and keeps its original
// receipt ID. Mirror Stock's concatenation of terminal replies. Require the exact
// latest suffix AND exclude every older ending which could produce the same body.
function heldResult(body, issued, ending, history, complete) {
  const runs = finals(history);
  const latest = runs.at(-1);
  if (!latest?.body || latest.end !== ending || latest.outcome !== "succeeded") return false;
  if (!complete && runs.filter(({ end }) => end < issued).length < 2) return false;
  const endsWith = (index) => {
    if (!runs[index].body) return false;
    let combined = "";
    for (let at = index; at >= 0; at--) {
      if (!runs[at].body) continue;
      combined = combined ? `${runs[at].body}\n\n${combined}` : runs[at].body;
      if (combined === body) return true;
      if (combined.length >= body.length || !body.endsWith(`\n\n${combined}`)) return false;
    }
    return false;
  };
  return endsWith(runs.length - 1) && !runs.slice(0, -1).some((_, i) => endsWith(i));
}

function dispatchedHere(task, issue, coordinator, child, complete) {
  const last = child.at(-1);
  if (last?.type !== "idle" || time(last) !== task.time.idle || last.outcome !== "succeeded") return false;
  const before = child.findLastIndex(({ type }, index) => type === "idle" && index < child.length - 1);
  const prior = time(child[before]);
  if (prior !== undefined ? issue <= prior : !complete || !task.time.created || child.some(({ type }) => type === "compaction")) return false;
  const input = child.slice(before + 1).find(({ type }) => type === "user" || type === "synthetic");
  if (input?.type !== "user" || !Number.isFinite(time(input))) return false;
  return coordinator.some((row) => row.type === "assistant" && row.content?.some((part) => {
    if (part.type !== "tool" || part.name !== "subagent" || part.state?.status !== "completed"
        || part.state.metadata?.sessionID !== task.id) return false;
    const started = part.time?.ran ?? part.time?.created, ended = part.time?.completed;
    const prompt = part.state.input?.prompt;
    if (prior !== undefined && started <= prior || prior === undefined && started > task.time.created) return false;
    return started <= issue && issue <= ended && started <= time(input) && time(input) <= task.time.idle
      && issue <= task.time.busy && task.time.busy <= ended + 2000
      && typeof prompt === "string" && [prompt, `You are a subagent spawned by another session.\n${prompt}`].includes(input.text);
  }));
}

export function settlementReason(task, parentHistory, workerHistory, { complete = false } = {}) {
  if (!reviewable(task)) return;
  const idle = task.time.idle;
  let success;
  // In durable order, a failed or interrupted attempt doesn't consume the receipt,
  // but the next successful turn after delivery does. An inbox item is not history.
  for (let i = parentHistory.length - 1; i >= 0; i--) {
    const row = parentHistory[i];
    const at = time(row);
    if (at < idle) break;
    if (row.type === "idle" && row.outcome === "succeeded") success = at;
    if (!success || at > success || !receipt(row) || row.metadata.childID !== task.id) continue;
    const issued = minted(row.id, at), body = nativeResult(row, task.id);
    if (issued === undefined || issued < (task.time.created ?? 0) || body === undefined) continue;
    if (issued >= idle) return "coordinator";
    if (dispatchedHere(task, issued, parentHistory, workerHistory, complete)
        || heldResult(body, issued, idle, workerHistory, complete)) return "held";
  }
}

// Digests of the exact managed Proactive Check-in actions (readingCode, legacyReadingCode,
// and plainCode in opencode-proactive-plugin/apps.mjs). Matching prompt text alone is not provenance.
const CHECKIN_CODE = new Set([
  "6035d2a872d41c1fda45884ce20e8df980e5ca32e6e226f24b2a3d40550d478c",
  "33987e1ce42fdeb582ef8c9a46658752bb1f729a6bbc8cd9961334ae466432fb",
  "ef5973e72122cfe2696827106059c284b90d862ec18f7625bf3bdc09c6be38b9",
]);
function managedCheckIn(automation, task, run) {
  const code = automation?.action?.code;
  return automation?.id === run.id && automation.sessionID === task.parentID
    && automation.name === "Check-in" && automation.action?.type === "code" && typeof code === "string"
    && CHECKIN_CODE.has(createHash("sha256").update(code).digest("hex"));
}

// Check the immutable prompt delivered to this run as well as its live schedule.
// An automation can be edited in place; the current action cannot bless an old request.
function managedCheckPrompt(text) {
  const begin = "\n\nRun type: check\n<context>\n", close = "\n</context>";
  const split = text?.indexOf(begin) ?? -1;
  if (split < 0 || createHash("sha256").update(text.slice(0, split)).digest("hex")
    !== "d6d848c9d9dad789b3b6445b0fb0b80caf07c6e4b4c19342b9d1b3e8c05eff49") return false;
  const start = split + begin.length, end = text.indexOf(close, start);
  if (end < 0) return false;
  try {
    const data = JSON.parse(text.slice(start, end));
    if (typeof data.now !== "string" || typeof data.timeZone !== "string" || !Number.isFinite(Date.parse(data.lastRunAt))
        || !["conversations", "alreadyRaised"].every((key) => Array.isArray(data[key]))
        || !["open", "started", "dismissed"].every((key) => Array.isArray(data.suggestions?.[key]))) return false;
    const rest = text.slice(end + close.length);
    if (!rest) return true;
    const apps = /^\n<apps>\n([\s\S]*)\n<\/apps>$/.exec(rest);
    // The producer removes these delimiters from its data. Also reject attribute
    // variants so a second block cannot disguise instructions as app data.
    return !!apps && !/<\s*\/?\s*(?:context|apps)\b[^>]*>/i.test(apps[1]);
  } catch { return false; }
}

export function scheduledQuiet(task, history, automation, quietLines = false) {
  if (!reviewable(task) || !scheduled(task)) return false;
  const end = history.at(-1);
  if (end?.type !== "idle" || end.outcome !== "succeeded" || time(end) !== task.time.idle) return false;
  const previous = history.findLastIndex(({ type }, index) => index < history.length - 1 && type === "idle");
  const turn = history.slice(previous + 1, -1);
  const origin = turn.find(({ type }) => type === "synthetic" || type === "user");
  const run = origin?.metadata?.automation;
  if (origin?.metadata?.source !== "automation" || task.id !== `ses_${run?.id}_${run?.run}`
      || !["schedule", "manual", "event"].includes(run?.trigger)) return false;
  if (turn.some(({ content }) => content?.some(({ type, name }) => type === "tool" && name !== "todowrite"))) return false;
  const words = turn.filter(({ type }) => type === "assistant").flatMap(parts).map((text) => text.trim());
  // The built-in Proactive check-in explicitly says its bare closing line is not
  // addressed to anyone, unlike the same wording in an owner-authored status job.
  const checkIn = task.agent === "proactive" && run.name === "Check-in" && managedCheckIn(automation, task, run)
    && managedCheckPrompt(origin.text);
  if (checkIn && turn.every((message) => message === origin || message.type === "assistant")
      && turn.filter(({ type }) => type === "assistant").every((message) => !message.error && !message.retry
        && (message.content ?? []).every(({ type }) => ["text", "reasoning"].includes(type)))
      && turn.at(-1)?.finish === "stop" && words.length === 1 && words[0] === "Nothing to report.") return true;
  if (!quietLines && !words.some(isRoutine)) return false;
  return nativeTurn(history, end.id, alertText, previous < 0, quietLines).empty === true;
}

const messagePath = (id) => `/api/session/${encodeURIComponent(id)}/message`;

/** Newest first on the wire, oldest first for the rule. Bound work to the oldest eligible ending. */
async function history(page, id, since, priorEnds = 1) {
  const messages = [], used = new Set();
  let cursor;
  for (;;) {
    const data = await page(messagePath(id), cursor ? { cursor, limit: 64 } : { order: "desc", limit: 64 });
    if (!Array.isArray(data?.data)) return { messages: [], complete: false };
    for (const message of data.data) messages.push(message);
    cursor = data.cursor?.next;
    if (!cursor) return { messages: messages.reverse(), complete: true };
    if (messages.filter((message) => message.type === "idle" && time(message) < since).length >= priorEnds) break;
    if (used.has(cursor)) break;
    used.add(cursor);
  }
  return { messages: messages.reverse(), complete: false };
}

export function setupTaskSettlement(ctx, {
  page, acknowledgeTask, state = {}, onSettled = async () => {}, quietLines = false,
  retryDelays = [1_000, 5_000, 30_000], sweepMs = 10 * 60_000,
}) {
  const parents = state.parents ??= new Map();
  const waiting = new Map();
  const get = (id) => ctx.session.get({ sessionID: id });
  let chain = Promise.resolve();
  let stopped = false;
  let errorTimer = null, sweepTimer = null;

  const enqueue = (work) => {
    const next = chain.then(() => stopped ? undefined : work());
    chain = next.then(() => {}, () => {});
    return next;
  };

  const clearSweepTimer = () => {
    if (sweepTimer) clearTimeout(sweepTimer);
    sweepTimer = null;
  };
  const ensureSweepTimer = () => {
    if (stopped || sweepTimer || !waiting.size || !(sweepMs > 0)) return;
    sweepTimer = setTimeout(() => {
      sweepTimer = null;
      if (stopped || !waiting.size) return;
      const keys = [...waiting.keys()];
      void enqueue(() => runBatch(keys)).finally(() => {
        if (!stopped && waiting.size) ensureSweepTimer();
      });
    }, sweepMs);
    sweepTimer.unref?.();
  };
  const scheduleErrorTimer = () => {
    if (errorTimer) { clearTimeout(errorTimer); errorTimer = null; }
    if (stopped) return;
    let earliest = Infinity;
    for (const entry of waiting.values()) if (entry.retryAt > 0 && entry.retryAt < earliest) earliest = entry.retryAt;
    if (!Number.isFinite(earliest)) return;
    errorTimer = setTimeout(() => {
      errorTimer = null;
      if (stopped) return;
      const now = Date.now(), keys = [];
      for (const [key, entry] of waiting) {
        if (entry.retryAt > 0 && entry.retryAt <= now) { entry.retryAt = 0; keys.push(key); }
      }
      if (!keys.length) { scheduleErrorTimer(); return; }
      void enqueue(() => runBatch(keys)).finally(() => scheduleErrorTimer());
    }, Math.max(0, earliest - Date.now()));
    errorTimer.unref?.();
  };
  const wait = (key, run) => {
    let entry = waiting.get(key);
    if (!entry) {
      entry = { run, attempts: 0, retryAt: 0 };
      waiting.set(key, entry);
    } else if (run) entry.run = run;
    ensureSweepTimer();
    return entry;
  };
  const unwait = (key) => {
    waiting.delete(key);
    if (!waiting.size) clearSweepTimer();
    scheduleErrorTimer();
  };
  const recordError = (key) => {
    const entry = waiting.get(key);
    if (!entry) return;
    if (entry.attempts < retryDelays.length) {
      const delay = retryDelays[entry.attempts];
      entry.attempts++;
      entry.retryAt = Date.now() + delay;
    } else {
      entry.attempts++;
      entry.retryAt = 0;
    }
    scheduleErrorTimer();
  };
  const resetErrors = (key) => {
    const entry = waiting.get(key);
    if (!entry) return;
    entry.attempts = 0;
    entry.retryAt = 0;
  };
  const immediate = async (key, work) => {
    try {
      const result = await work();
      resetErrors(key);
      return result;
    } catch (error) {
      recordError(key);
      throw error;
    }
  };
  const runBatch = async (keys, pass = {}) => {
    for (const key of keys) {
      if (stopped) return;
      const entry = waiting.get(key);
      if (!entry) continue;
      try {
        await entry.run(pass);
        resetErrors(key);
      } catch (error) {
        console.error("unbound updates:", error?.message ?? error);
        recordError(key);
      }
    }
    scheduleErrorTimer();
  };
  // Parent chains are read once per shared pass, matching idleTaskTree's cache.
  const loadParent = (id, pass) => {
    const cache = pass ? (pass.parents ??= new Map()) : new Map();
    if (!cache.has(id)) cache.set(id, (async () => {
      const row = await get(id);
      return row?.id === id ? (row.parentID ?? null) : false;
    })());
    return cache.get(id);
  };
  const isHelper = async (task, pass) => {
    if (!task?.parentID) return false;
    const parentID = await loadParent(task.parentID, pass);
    return typeof parentID === "string" && parentID.length > 0;
  };
  const mark = async (task, reason, pass) => {
    if (!await acknowledgeTask(task, { allowRecordedWork: reason !== "scheduled", pass })) return false;
    await onSettled(task, reason);
    return true;
  };

  const checkScheduledCore = async (task, pass) => {
    const key = "task:" + task.id;
    if (!reviewable(task)) { unwait(key); return false; }
    const { messages } = await history(page, task.id, task.time.idle);
    let quiet = scheduledQuiet(task, messages, undefined, quietLines);
    if (!quiet) {
      const native = messages.find(({ type, metadata }) => type === "synthetic" && metadata?.source === "automation")?.metadata.automation;
      if (task.agent !== "proactive" || native?.name !== "Check-in" || !native.id) { unwait(key); return false; }
      const directory = task.location?.directory;
      const automation = (await page(`/api/experimental/automation/${encodeURIComponent(native.id)}`,
        directory ? { "location[directory]": directory } : undefined))?.data;
      quiet = scheduledQuiet(task, messages, automation, quietLines);
    }
    if (!quiet) { unwait(key); return false; }
    if (await mark(task, "scheduled", pass)) { unwait(key); return true; }
    return false;
  };
  const retryTask = async (taskID, pass) => {
    const key = "task:" + taskID;
    const task = await get(taskID);
    if (!task || !task.parentID || !reviewable(task)) { unwait(key); return; }
    if (scheduled(task)) { await checkScheduledCore(task, pass); return; }
    if (await isHelper(task, pass)) {
      if (await mark(task, "helper", pass)) unwait(key);
      return;
    }
    // A real read error can happen before a direct child is grouped under its parent.
    unwait(key);
    const target = parents.get(task.parentID) ?? new Map();
    target.set(task.id, task.time.idle);
    parents.set(task.parentID, target);
    const pkey = "parent:" + task.parentID;
    wait(pkey, (p) => retryParent(task.parentID, p));
    return immediate(pkey, async () => {
      const parent = await get(task.parentID);
      if (!parent) { unwait(pkey); return; }
      await succeededLocked(parent, undefined, pass);
    });
  };
  const checkScheduled = (task, { pass } = {}) => enqueue(() => {
    const key = "task:" + task.id;
    wait(key, (p) => retryTask(task.id, p));
    return immediate(key, () => checkScheduledCore(task, pass ?? {}));
  });

  const noteLocked = async (task, pass) => {
    if (!task?.parentID) return false;
    const key = "task:" + task.id;
    const group = parents.get(task.parentID);
    if (group) {
      group.delete(task.id);
      if (!group.size) { parents.delete(task.parentID); unwait("parent:" + task.parentID); }
    }
    if (!reviewable(task)) { unwait(key); return false; }
    if (scheduled(task)) return false;
    let helper;
    try { helper = await isHelper(task, pass); }
    catch (error) {
      wait(key, (p) => retryTask(task.id, p));
      recordError(key);
      throw error;
    }
    if (helper) {
      wait(key, (p) => retryTask(task.id, p));
      return immediate(key, async () => {
        const ok = await mark(task, "helper", pass);
        if (ok) unwait(key);
        return ok;
      });
    }
    const target = parents.get(task.parentID) ?? new Map();
    target.set(task.id, task.time.idle);
    parents.set(task.parentID, target);
    wait("parent:" + task.parentID, (p) => retryParent(task.parentID, p));
    return false;
  };
  const note = (task, { pass } = {}) => enqueue(() => noteLocked(task, pass ?? {}));

  async function succeededLocked(parent, counts, pass) {
    const key = "parent:" + parent.id;
    const group = parents.get(parent.id);
    if (!group?.size || parent.time?.archived || parent.revert) {
      if (!group?.size) { parents.delete(parent.id); unwait(key); }
      return;
    }
    const ending = parent.time?.idle;
    if (![...group.values()].some((idle) => idle <= ending)) return;
    const oldest = Math.min(...group.values());
    const { messages, complete } = await history(page, parent.id, oldest);
    if (!messages.some((row) => row.type === "idle" && row.outcome === parent.outcome && time(row) === ending)) return;
    const covered = complete || messages.some((row) => row.type === "idle" && time(row) < oldest);
    const reported = new Map();
    for (const row of messages) if (receipt(row)) {
      const id = row.metadata.childID;
      if (!reported.has(id)) reported.set(id, []);
      reported.get(id).push(row);
    }
    let failed;
    for (const [id, expected] of [...group]) {
      if (expected > ending) continue;
      try {
        const task = await get(id);
        if (!reviewable(task) || task.parentID !== parent.id) { group.delete(id); unwait("task:" + id); continue; }
        if (task.time.idle !== expected) { await noteLocked(task, pass); continue; }
        const reports = (reported.get(id) ?? []).filter((row) => time(row) >= expected);
        if (!reports.length) {
          if (covered && group.get(id) === expected) group.delete(id);
          continue; // New native receipts will offer the ending again.
        }
        let reason = settlementReason(task, messages, []);
        if (!reason) {
          const possible = reports.map((row) => minted(row.id, time(row)))
            .filter((at) => at >= (task.time.created ?? 0) && at < expected);
          if (possible.length) {
            const child = await history(page, id, Math.min(...possible), 2);
            reason = settlementReason(task, messages, child.messages, child);
          }
        }
        if (reason && await mark(task, reason, pass)) {
          if (counts) counts.viewed++;
          if (group.get(id) === expected) group.delete(id);
        }
      } catch (error) {
        failed ??= error;
        console.error("unbound updates: could not check task ending", id);
      }
    }
    if (!group.size) { parents.delete(parent.id); unwait(key); }
    else wait(key, (p) => retryParent(parent.id, p));
    if (failed) throw failed;
  }
  const retryParent = async (parentID, pass) => {
    const key = "parent:" + parentID;
    const group = parents.get(parentID);
    if (!group?.size) { parents.delete(parentID); unwait(key); return; }
    const parent = await get(parentID);
    if (!parent) { unwait(key); return; }
    await succeededLocked(parent, undefined, pass);
  };
  const succeeded = (parent, counts, { pass } = {}) => enqueue(() => {
    const key = "parent:" + parent.id;
    wait(key, (p) => retryParent(parent.id, p));
    return immediate(key, () => succeededLocked(parent, counts, pass ?? {}));
  });

  const catchUp = ({ afterTakeover = false } = {}) => {
    if (state.scanning) {
      // A result may have arrived after the old snapshot passed its page, while
      // no new listener was watching. Coalesce handoffs into one follow-up.
      if (afterTakeover) state.rescan = true;
      return state.inventory;
    }
    if (state.inventory && !afterTakeover) return state.inventory;
    state.scanning = true;
    const started = Date.now();
    const counts = { pages: 0, candidates: 0, viewed: 0, errors: 0 };
    const scan = async () => {
      const rows = new Map(), used = new Set();
      let cursor;
      do {
        const pageData = await page("/api/session", cursor ? { cursor, limit: 200 } : { archived: false, limit: 200 });
        if (!Array.isArray(pageData?.data)) throw new Error("invalid native session inventory");
        counts.pages++;
        for (const row of pageData.data) rows.set(row.id, row);
        cursor = pageData.cursor?.next;
        if (cursor && used.has(cursor)) throw new Error("repeated native session cursor");
        if (cursor) used.add(cursor);
      } while (cursor);
      // One shared pass reads the active inventory and parent chains once for all
      // waiting tasks in this scan.
      const pass = {};
      for (const row of rows.values()) if (reviewable(row)) {
        counts.candidates++;
        if (scheduled(row)) {
          try { if (await checkScheduled(row, { pass })) counts.viewed++; }
          catch {
            counts.errors++;
            console.error("unbound updates: could not check scheduled task", row.id);
          }
        } else {
          try { if (await note(row, { pass })) counts.viewed++; }
          catch {
            counts.errors++;
            console.error("unbound updates: could not check task ending", row.id);
          }
        }
      }
      for (const id of [...parents.keys()]) {
        const row = rows.get(id);
        if (!row) continue;
        try { await succeeded(row, counts, { pass }); }
        catch {
          counts.errors++;
          console.error("unbound updates: could not reconcile completed tasks", id);
        }
      }
      const log = counts.errors ? console.error : console.info;
      log(`unbound task catch-up: ${counts.viewed} viewed of ${counts.candidates} candidates, ${counts.errors} errors, ${counts.pages} inventory pages in ${Date.now() - started} ms`);
    };
    state.inventory = scan().catch((error) => {
      state.inventory = undefined;
      const reason = error?.cause?.status ? `HTTP ${error.cause.status}` : error?.name ?? "unknown error";
      console.error(`unbound task catch-up: inventory failed after ${counts.pages} pages in ${Date.now() - started} ms (${reason})`);
    })
      .finally(() => {
        state.scanning = false;
        if (state.rescan) {
          state.rescan = false;
          return catchUp({ afterTakeover: true });
        }
      });
    return state.inventory;
  };

  return {
    note, succeeded, checkScheduled, catchUp,
    async cardAnswered(id) {
      if (!id) return;
      return enqueue(async () => {
        const task = await get(id);
        const key = "task:" + id;
        if (!reviewable(task)) { unwait(key); return; }
        if (scheduled(task)) {
          wait(key, (p) => retryTask(id, p));
          return immediate(key, () => checkScheduledCore(task, {}));
        }
        if (await isHelper(task, {})) {
          wait(key, (p) => retryTask(id, p));
          return immediate(key, async () => {
            const ok = await mark(task, "helper", {});
            if (ok) unwait(key);
            return ok;
          });
        }
        if (parents.get(task.parentID)?.has(id)) {
          const parent = await get(task.parentID);
          if (!parent) return;
          const pkey = "parent:" + parent.id;
          wait(pkey, (p) => retryParent(parent.id, p));
          return immediate(pkey, () => succeededLocked(parent, undefined, {}));
        }
      });
    },
    async wake(sessionID) {
      if (!sessionID) return;
      const ancestors = new Set();
      let current = sessionID;
      for (let depth = 0; current && depth < 64 && !ancestors.has(current); depth++) {
        ancestors.add(current);
        const row = await get(current).catch(() => undefined);
        current = row?.id === current ? row.parentID : undefined;
      }
      const keys = [];
      for (const key of waiting.keys()) {
        if (key.startsWith("task:")) {
          if (ancestors.has(key.slice(5))) keys.push(key);
        } else if (key.startsWith("parent:")) {
          const group = parents.get(key.slice(7));
          if (group && [...group.keys()].some((id) => ancestors.has(id))) keys.push(key);
        }
      }
      if (!keys.length) return;
      await enqueue(() => runBatch(keys, {}));
    },
    forget(id) {
      const taskKey = "task:" + id, parentKey = "parent:" + id;
      waiting.delete(taskKey);
      waiting.delete(parentKey);
      parents.delete(id);
      for (const [parent, group] of parents) {
        group.delete(id);
        if (!group.size) { parents.delete(parent); waiting.delete("parent:" + parent); }
      }
      if (!waiting.size) clearSweepTimer();
      scheduleErrorTimer();
    },
    stop() {
      stopped = true;
      clearSweepTimer();
      if (errorTimer) clearTimeout(errorTimer);
      errorTimer = null;
      waiting.clear();
    },
  };
}
