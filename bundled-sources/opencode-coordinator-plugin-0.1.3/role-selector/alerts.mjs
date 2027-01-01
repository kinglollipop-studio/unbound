// OpenCode sends no alert for a reply that comes while one of the chat's workers still runs, because the worker's report
// starts another turn. The owner can wait an hour for that. This sends the missing one, under the id OpenCode itself uses
// for a chat's replies, so its next alert replaces ours and opening the chat clears it.

import { listen } from "./listen.mjs";
import { alertText, isQuiet, isRoutine, readable, withoutChecks } from "./news.mjs";
import { fromAgent, isAnswer, isReaction } from "./reactions.mjs";

const PREFIX = "alert:";
const EVENTS = ["session.execution.started", "session.execution.succeeded", "session.inbox.enqueued", "session.viewed", "session.deleted"];
// The Proactive plugin alerts for its own messages.
const PROACTIVE = "unbound.proactive";
// An app with the chat open reports a view as the turn ends, whether or not anyone looks. OpenCode ignores those too.
const VIEWED_MS = 5000;
const RETRY_MS = 5000;
export const DEFAULTS = { settleSeconds: 3, everyMinutes: 10 };

/** The end of a reply as plain text, cut the way the app cuts the ones in OpenCode's own alerts. */
export function preview(reply) {
  const chars = Array.from(reply.trim());
  let text = chars.slice(-500).join("").trim();
  if (chars.length > 500) {
    const start = /\n+|[.!?]\s+/.exec(text.slice(0, text.length / 2));
    text = start ? text.slice(start.index + start[0].length) : `…${text}`;
  }
  let code = false;
  const lines = text.split(/\n/).map((line) => line.trim()).filter((line) => {
    if (line.startsWith("```")) code = !code;
    return !line.startsWith("```") && /[\p{L}\p{N}]/u.test(line);
  });
  const plain = lines.map((line) => line.replace(/^(#{1,6}|>)\s+/, "").replace(/^[-*+]\s+/, "• ")
    .replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1").replace(/[*`]|(?<!\w)_|_(?!\w)/g, "")).join("\n");
  const kept = Array.from(plain);
  // OpenCode sends 200 characters of a plugin's text.
  return kept.length > 200 ? `${kept.slice(0, 199).join("").trimEnd()}…` : plain;
}

const ownerMessage = (message) => message.type === "user" && !fromAgent(message);
const ownerInput = (message) => ownerMessage(message) || isAnswer(message);
const acceptedCard = (message) => message.type === "assistant" && message.content?.some(
  ({ type, name, state }) => type === "tool" && name === "question" && state?.status === "completed",
);
// The app projects the Claude provider's text before tools as a thought, not a reply bubble.
const thought = (message) => message.model?.providerID === "claude-agent" && message.content?.some(({ type }) => type === "tool");
const textParts = (message) => thought(message) ? [] : (message.content ?? []).filter(({ type }) => type === "text")
  .map(({ text }) => String(text ?? "").trim()).filter(Boolean);
// Only known native background input proves this was not an owner turn. Unmarked continuations do not.
const cause = (message) => message.type === "user" || message.type === "synthetic";
const backgroundInput = (message) => (message?.type === "synthetic" && ["subagent", "shell", "codemode", "automation"].includes(message.metadata?.source))
  || (!!message && fromAgent(message));
const aside = (message) => message.type === "synthetic" && [undefined, "unbound-notes", "unbound-reaction", "unbound-updates", "unbound-movement"].includes(message.metadata?.source);
const literalText = (message) => readable(message, (text) => String(text ?? "").trim());

const mediaSource = (message) => message.type === "synthetic" && ["generate_image", "generate_video"].includes(message.metadata?.source);
const finished = (status) => ["completed", "error", "interrupted"].includes(status);
const toolName = (name) => String(name ?? "").replace(/^opencode[._]/, "");
const artifactID = (value) => typeof value === "string" && /^art_[A-Za-z0-9_-]+$/.test(value) ? value : undefined;

function calls(part) {
  if (part.type !== "tool") return [];
  const state = part.state;
  const inner = part.name === "execute" && Array.isArray(state?.metadata?.toolCalls) ? state.metadata.toolCalls : [];
  return [{ ...state, name: toolName(part.name) }, ...inner.map((call) => ({ ...call, name: toolName(call.tool) }))];
}

// Match the receipt that the Apple card reads, including direct, older reader-link, and Code Mode receipts.
function artifactReceipt(call) {
  if (call.status !== "completed" || !["artifact_create", "artifact_update", "artifact_delete"].includes(call.name)) return;
  const text = call.content?.find?.(({ type }) => type === "text")?.text ?? "";
  const old = /\((art_[A-Za-z0-9_-]+) via [^()\n]+\): \/api\/experimental\/artifacts\/([A-Za-z0-9_-]+)\/view\/\s*$/.exec(text);
  const id = [call.metadata?.unboundArtifact?.id, call.input?.id, old?.[1] === old?.[2] && old?.[1]].map(artifactID).find(Boolean);
  if (id) return { id, deleted: call.name === "artifact_delete" };
}

function shownArtifacts(messages) {
  const shown = new Set(), inThisTurn = new Set();
  for (const message of messages) {
    if (message.type === "idle" || message.type === "user") {
      for (const id of inThisTurn) shown.add(id);
      inThisTurn.clear();
    }
    if (message.type !== "assistant") continue;
    for (const call of (message.content ?? []).flatMap(calls)) {
      const artifact = artifactReceipt(call);
      if (artifact?.deleted) inThisTurn.delete(artifact.id);
      else if (artifact) inThisTurn.add(artifact.id);
    }
  }
  return { shown, inThisTurn };
}

function toolBlockers(messages, history, start) {
  const blockers = new Set();
  let hasArtifact = false;
  for (const message of messages) {
    if (mediaSource(message)) blockers.add("picture or video");
    if (message.type !== "assistant") continue;
    if (message.error || message.retry) blockers.add("assistant failure or interruption");
    for (const part of message.content ?? []) {
      if (part.type === "reasoning" || part.type === "text") continue;
      if (part.type !== "tool") { blockers.add("attachment or unknown output"); continue; }
      for (const call of calls(part)) {
        if (!finished(call.status) || (call.name === toolName(part.name) && call.status === "interrupted"))
          blockers.add("unfinished tool");
        if (call.name === "question") blockers.add("question card");
        if (["fill_password", "connect_1password"].includes(call.name)) blockers.add("secret card or setup");
        if (artifactReceipt(call)) hasArtifact = true;
        if (call.content?.some?.(({ type, mime }) => type === "file" &&
            !(part.name === "artifact_look" && call.status === "completed" && /^image\//.test(mime ?? ""))))
          blockers.add("attachment");
      }
    }
  }
  if (hasArtifact) {
    const { shown } = shownArtifacts(history.slice(0, start + 1)), { inThisTurn } = shownArtifacts(messages);
    if ([...inThisTurn].some((id) => !shown.has(id))) blockers.add("artifact card");
  }
  return blockers;
}

/** Find the reply for the native alert, even if another turn has finished since. */
export function nativeTurn(messages, idleID, replyText, knownFirst = false) {
  if (!idleID || !Array.isArray(messages)) return {};
  const end = messages.findIndex((message) => message.type === "idle" && message.id === idleID);
  if (end < 0) return {}; // Compaction or a partial read shouldn't silence an alert.
  const start = messages.slice(0, end).findLastIndex((message) => message.type === "idle");
  const original = messages.slice(start + 1, end), turn = withoutChecks(original);
  const trailingCheck = original.at(-1) !== turn.at(-1);
  const ownerAt = turn.findLastIndex(ownerInput);
  const card = turn.some(acceptedCard);
  const replies = turn.filter((message) => message.type === "assistant");
  const words = replies.flatMap(textParts);
  const lastVisible = replies.findLast((message) => replyText(message));
  const last = replies.at(-1);
  const complete = (start >= 0 || knownFirst) && messages[end].outcome === "succeeded" && !turn.some(({ type }) => type === "compaction");
  const routine = complete && backgroundInput(turn.find((message) => cause(message) && !aside(message))) && turn.every((message) => !cause(message) || backgroundInput(message) || aside(message))
    && ownerAt < 0 && !card && last?.finish === "stop" && words.length > 0 && words.every(isRoutine);
  const afterOwner = turn.slice(ownerAt + 1);
  const missing = ownerAt >= 0 && afterOwner.includes(last)
    && !afterOwner.some((message) => message.type === "compaction" || acceptedCard(message) || alertText(message))
    && (textParts(last).some(isRoutine) || last.finish === "stop");
  // The installed app shows written preambles as bubbles. Only a canonical quiet turn with no visible
  // receipts can be read automatically; finished ordinary tools, even errors followed by a reply, are activity.
  const blockers = toolBlockers(original, messages, start);
  if (!complete) blockers.add("failed, interrupted or incomplete turn");
  if (ownerAt >= 0) blockers.add("owner input");
  if (words.some((text) => !isRoutine(text))) blockers.add("visible text");
  if (!backgroundInput(turn.find((message) => cause(message) && !aside(message))) ||
      turn.some((message) => cause(message) && !backgroundInput(message) && !aside(message) && !ownerInput(message)))
    blockers.add("input not proven internal");
  const empty = routine && !blockers.size;
  return { routine, empty, blockers: [...blockers], missing, trailingCheck, trailingQuiet: isQuiet(words.at(-1)), lastVisible, last };
}

export async function setupAlerts(ctx, { quiet = async () => 0, quietLines = false, quietReceipt = async () => false, ...options } = {}) {
  const replyText = quietLines ? alertText : literalText;
  const settle = (options.settleSeconds ?? DEFAULTS.settleSeconds) * 1000, every = (options.everyMinutes ?? DEFAULTS.everyMinutes) * 60_000;
  // One copy of this plugin runs per folder and two of them see every event, so they share what happened. What waits is
  // in OpenCode's storage: any copy can send it, also after a restart.
  const shared = (globalThis[Symbol.for("unbound.alerts")] ??= { queue: Promise.resolve(), ended: new Map(), sent: new Map() });
  // Entries remember the hook object so a downstream skip is not mistaken for delivery.
  if (!(shared.native instanceof Map)) shared.native = new Map();
  shared.delivered ??= new Set();
  shared.deleted ??= new Set();
  shared.retries ??= new Set();
  const remember = (set, key) => {
    set.add(key);
    if (set.size > 1024) set.delete(set.values().next().value);
  };
  const timers = new Map();
  let stopped = false;
  const locked = (work) => {
    const next = shared.queue.then(work, work);
    shared.queue = next.catch(() => {});
    return next;
  };
  const quietly = (work) => work.catch((error) => console.error("unbound alerts:", error?.message ?? error));
  // The server log shows what became of each reply. Ids only, no titles or text.
  const note = (sessionID, what) => console.log(`unbound alerts: ${sessionID} ${what}`);
  const get = (sessionID) => ctx.session.get({ sessionID }).catch(() => undefined);
  const waiting = (sessionID) => ctx.storage.get(PREFIX + sessionID);
  const drop = (sessionID) => ctx.storage.remove(PREFIX + sessionID);
  const forget = async (sessionID, why) => {
    if (!(await waiting(sessionID))) return;
    await drop(sessionID);
    note(sessionID, `not needed, ${why}`);
  };

  /** The chat's latest alerts. A plugin that runs after this one can still hold one back, so `skip` is read late. */
  const sent = (sessionID) => shared.sent.get(sessionID) ?? [];
  const covered = ({ sessionID, replyID }) => !!replyID && sent(sessionID).some((one) => one.replyID === replyID && !one.event.skip);

  function later({ sessionID, due }) {
    if (stopped) return;
    clearTimeout(timers.get(sessionID));
    const timer = setTimeout(() => {
      timers.delete(sessionID);
      quietly(locked(() => take(sessionID)).then((item) => item && send(item)).catch((error) => {
        // The record stays due, so a second listener can still take it. Don't spin on a failed read or send.
        if (!shared.deleted.has(sessionID)) {
          for (const retry of shared.retries) retry(sessionID);
        }
        throw error;
      }));
    }, Math.max(0, due - Date.now()));
    timer.unref?.();
    timers.set(sessionID, timer);
  }

  /** The waiting alert, if it is time for it and still worth sending. */
  async function take(sessionID) {
    const item = await waiting(sessionID);
    if (!item) return;
    if (item.due > Date.now()) return later(item);
    const session = await ctx.session.get({ sessionID }).catch((error) => {
      if (error?._tag === "SessionNotFoundError" || error?.name === "SessionNotFoundError" || error?.status === 404) return undefined;
      throw error;
    });
    if (!session || session.time?.archived) return forget(sessionID, "the chat is gone");
    if (covered(item)) return forget(sessionID, "another alert covers it");
    // A turn that ended just now has a newer reply, or an alert of its own on the way.
    const ready = (session.time?.idle ?? 0) + settle - Date.now();
    const wait = ready > 0 ? ready : item.owner ? 0 : await quiet().catch(() => 0);
    if (wait > 0) {
      const next = { ...item, due: Date.now() + wait };
      if (ready <= 0) note(sessionID, "waits for quiet hours to end");
      await ctx.storage.set(PREFIX + sessionID, next);
      return later(next);
    }
    await drop(sessionID);
    return item;
  }

  /** Outside the queue, because asking the apps what is on screen takes seconds. */
  async function send(item) {
    const { sessionID, body } = item, from = Date.now();
    if (shared.deleted.has(sessionID)) return;
    try {
      await ctx.experimental.push.send({ id: sessionID, sessionID, body });
    } catch (error) {
      // This copy's folder may be closing. Another one can still send it.
      await locked(async () => {
        if (shared.deleted.has(sessionID) || await waiting(sessionID)) return;
        await ctx.storage.set(PREFIX + sessionID, item);
      });
      throw error;
    }
    const mine = sent(sessionID).findLast(({ at, event }) => at >= from && event.type === "plugin" && event.id === sessionID);
    if (mine && !mine.event.skip && item.replyID) remember(shared.delivered, `${sessionID}:${item.replyID}`);
    note(sessionID, mine ? (mine.event.skip ? "held back, on screen" : "sent") : "not sent, no phone is registered");
  }

  /** A main chat's turn ended while a worker of its own runs, so OpenCode stays silent. */
  async function add(sessionID, { at, owner, body, replyID }) {
    const now = Date.now(), old = await waiting(sessionID);
    if (shared.deleted.has(sessionID) || old?.at > at) return;
    const last = Math.max(0, ...sent(sessionID).filter(({ event }) => !event.skip).map((one) => one.at));
    const due = owner ? now + settle : Math.max(now + settle, last + every);
    const item = { sessionID, at, owner: owner || old?.owner === true, body, replyID, due: Math.min(due, old?.due ?? due) };
    await ctx.storage.set(PREFIX + sessionID, item);
    note(sessionID, `reply while a task runs, ${item.due <= now + settle ? "alerts now" : `grouped for ${Math.round((item.due - now) / 1000)} s`}`);
  }

  async function handle({ type, data, created = Date.now() }) {
    const { sessionID } = data, turn = shared.ended.get(sessionID);
    if (shared.deleted.has(sessionID)) return;
    switch (type) {
      case "session.execution.started":
        if (turn && turn.at < created) shared.ended.delete(sessionID);
        return;
      case "session.execution.succeeded": {
        if (turn && created >= turn.at) {
          shared.ended.delete(sessionID);
          await add(sessionID, turn);
        }
        const item = await waiting(sessionID);
        if (item) later(item);
        return;
      }
      case "session.inbox.enqueued": {
        const { type: from, payload } = data.item;
        const message = { type: from, metadata: payload?.metadata };
        if (ownerMessage(message) || isReaction(message)) await forget(sessionID, "the owner wrote");
        return;
      }
      case "session.viewed":
        if (created - data.idle >= VIEWED_MS && data.idle >= ((await waiting(sessionID))?.at ?? Infinity) &&
            !await quietReceipt(sessionID, data.idle)) await forget(sessionID, "viewed");
        return;
      case "session.deleted":
        remember(shared.deleted, sessionID);
        shared.ended.delete(sessionID);
        shared.sent.delete(sessionID);
        clearTimeout(timers.get(sessionID));
        timers.delete(sessionID);
        return drop(sessionID);
    }
  }

  /** Alerts that wait are sent by the copies that listen. */
  const waitAlong = async () => {
    for (let after; ; ) {
      const page = await ctx.storage.scan({ prefix: PREFIX, after, limit: 100 });
      for (const { value } of page.entries) later(value);
      if (!page.next) break;
      after = page.next;
    }
  };
  const listener = listen(ctx, "alerts", EVENTS, (event) => quietly(locked(() => handle(event))), () => quietly(waitAlong()));
  const retry = (sessionID) => {
    if (listener.listening && !timers.has(sessionID)) later({ sessionID, due: Date.now() + RETRY_MS });
  };

  // Also sees OpenCode's own alerts and those of other plugins. It must not wait for the queue, which sends some of them.
  await ctx.experimental.push.hook("send", async (event) => {
    const at = Date.now();
    const idleID = event.type === "turn" && event.data?.idleMessageID;
    const key = idleID && `${event.sessionID}:${idleID}`;
    if (shared.deleted.has(event.sessionID) || (key && shared.native.get(key)?.skip === false)) return void (event.skip = true);
    let replyID;
    if (event.type === "turn" && event.data?.outcome === "succeeded") {
      const messages = await ctx.session.context({ sessionID: event.sessionID }).catch(() => []);
      const turn = nativeTurn(messages, idleID, replyText);
      const quiet = quietLines && turn.empty && (turn.trailingCheck
        || (isRoutine(event.data?.text) && !!turn.last?.id && turn.last.id === event.data?.messageID));
      if (shared.deleted.has(event.sessionID) || quiet || (turn.trailingCheck && !turn.lastVisible && !turn.missing)) return void (event.skip = true);
      const missing = quietLines && turn.missing;
      replyID = (missing ? turn.last : turn.lastVisible)?.id;
      if (replyID && shared.delivered.has(`${event.sessionID}:${replyID}`)) return void (event.skip = true);
      if (missing || ((turn.trailingCheck || (quietLines && turn.trailingQuiet)) && turn.lastVisible)) {
        event.body = missing ? "The turn finished without a written answer." :
          (preview(replyText(turn.lastVisible)) || replyText(turn.lastVisible));
        event.data = { ...event.data, text: event.body, messageID: replyID };
      }
    }
    for (const [id, alerts] of shared.sent) if (alerts.at(-1).at < at - every) shared.sent.delete(id);
    shared.sent.set(event.sessionID, [...sent(event.sessionID).filter((one) => one.at >= at - every), { at, replyID, event }]);
    if (key && !event.skip) {
      shared.native.set(key, event);
      if (shared.native.size > 1024) shared.native.delete(shared.native.keys().next().value);
    }
  });

  await ctx.session.hook("experimental.idle", async ({ sessionID, background = [] }) => {
    if (shared.deleted.has(sessionID)) return;
    const at = Date.now();
    shared.ended.delete(sessionID);
    const session = await get(sessionID);
    if (!session || session.parentID) return;
    if (!background.some((job) => job.kind === "subagent" && job.sessionID === sessionID)) {
      const { data: tasks = [] } = await ctx.session.list({ parentID: sessionID, archived: false, limit: 200 });
      if (!tasks.some(({ time }) => (time?.busy ?? 0) > (time?.idle ?? 0))) return;
    }
    // While a turn runs, `idle` still holds the end of the one before.
    const turn = withoutChecks(await ctx.session.context({ sessionID })).filter((message) => (message.time?.created ?? 0) > (session.time?.idle ?? 0));
    const message = turn.findLast((message) => replyText(message));
    const reply = message && replyText(message);
    const owner = turn.some(ownerInput);
    const body = reply && preview(reply);
    if (!body || (!owner && turn.some((message) => message.metadata?.[PROACTIVE]))) return;
    shared.ended.set(sessionID, { at, owner, body, replyID: message?.id });
  });

  if (listener.listening) await waitAlong();
  shared.retries.add(retry);

  return () => {
    stopped = true;
    shared.retries.delete(retry);
    listener.stop();
    for (const timer of timers.values()) clearTimeout(timer);
  };
}
