// OpenCode sends no alert for a reply that comes while one of the chat's workers still runs, because the worker's report
// starts another turn. The owner can wait an hour for that. This sends the missing one, under the id OpenCode itself uses
// for a chat's replies, so its next alert replaces ours and opening the chat clears it.

import { alertTail, cleanAlertParts, cleanAlertText, failedWorkerWake, glancePreview, glanceReplies, noWrittenAnswer } from "./alert-preview.mjs";
import { listen } from "./listen.mjs";
import { alertText, isQuiet, isRoutine, QUIET_REPLY, readable, withoutChecks } from "./news.mjs";
import { lookAheadWake, prioritizesReply, protectsReply, quietExample, quietPrefixParts, quietSuffix, routineLookAhead } from "./quiet-suffix.mjs";
import { fromAgent, isAnswer, isReaction } from "./reactions.mjs";
import { hasChild, workerRunning } from "./workers.mjs";

const PREFIX = "alert:";
const EVENTS = ["session.execution.started", "session.execution.succeeded", "session.inbox.enqueued", "session.viewed", "session.deleted"];
// The Proactive plugin alerts for its own messages.
const PROACTIVE = "unbound.proactive";
// An app with the chat open reports a view as the turn ends, whether or not anyone looks. OpenCode ignores those too.
const VIEWED_MS = 5000;
const RETRY_MS = 5000;
export const DEFAULTS = { settleSeconds: 3, everyMinutes: 10 };

/** A short lock-screen preview, shaped independently of alert eligibility. */
export function preview(reply, quietLines = false) {
  return formatPreview(cleanAlertText(reply, { hideCanonical: quietLines }));
}

function formatPreview(clean) {
  return glancePreview(clean) || noWrittenAnswer;
}

function turnPreview(messages, project, quietLines, last) {
  const relevant = messages.slice(messages.findLastIndex(prioritizesReply) + 1);
  const protectedFailure = messages.some(failedWorkerWake);
  const opening = glanceReplies(relevant.filter((message) => !thought(message)).map(project),
    { hideCanonical: quietLines, protectedFailure });
  if (opening || !protectedFailure) return opening;
  // Without a recognizable headline, preserve the known warning's existing excerpt.
  return glancePreview(alertTail(cleanAlertParts(last?.content, { hideCanonical: quietLines }), 150));
}

const markedOwner = (message) => message.metadata?.["unbound.owner"] === true || message.metadata?.["unbound.quickAction"] === true;
const ownerMessage = (message) => message.type === "user" && (markedOwner(message) || !fromAgent(message));
const ownerInput = (message) => ownerMessage(message) || isAnswer(message) || (message.type === "synthetic" && markedOwner(message));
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
const aside = (message) => message.type === "synthetic" && [undefined, "unbound-notes", "unbound-reaction", "unbound-updates",
  "unbound-movement", "unbound-ledger"].includes(message.metadata?.source);
const literalText = (message) => readable(message, (text) => String(text ?? "").trim());
const messagePreview = (message, quietLines) => formatPreview(cleanAlertParts(message.content, { hideCanonical: quietLines }));
// A saved queue entry can outlive a reload from a version that clipped before cleaning.
const pendingPreview = ({ body, previewReady }, quietLines) => previewReady ? body :
  cleanAlertText(body, { hideCanonical: quietLines, clipped: body.startsWith("…") }) || noWrittenAnswer;
const backgroundOnly = (turn, internal = backgroundInput) => internal(turn.find((message) => cause(message) && !aside(message))) &&
  turn.every((message) => !cause(message) || internal(message) || aside(message)) &&
  !turn.some((message) => ownerInput(message) || acceptedCard(message) || message.type === "compaction");
const consistentSender = ({ type, metadata }) => type !== "user" || metadata?.sessionOrigin == null ||
  metadata["unbound.from"] == null || (metadata["unbound.from"]?.kind === "agent" &&
    metadata.sessionOrigin.sessionID === metadata["unbound.from"].sessionID);

// Fold working prose before a proved tool, not a separate finished answer.
function afterTool(message, provisional = false) {
  const content = message.content ?? [];
  const tool = content.findLastIndex((part) => part.type === "tool" && typeof part.id === "string" &&
    typeof part.name === "string" && (provisional || part.state?.status === "completed" ||
      (part.state?.status === "error" && Number.isInteger(part.time?.ran))));
  return tool > 0 ? { ...message, content: content.slice(tool + 1) } : message;
}

const legacyCloser = (message) => message?.finish === "stop" && textParts(message).length > 0 &&
  textParts(message).every(isRoutine);

function replyProjection(turn, replyText, quietLines, allowFold = true, evidence = false) {
  const last = turn.findLast((message) => message.type === "assistant");
  const suffix = quietLines && quietSuffix(last);
  const example = quietLines && quietExample(last);
  const first = turn.findIndex((message) => cause(message) && !aside(message));
  const folded = suffix && allowFold && first >= 0 && first < turn.findIndex((message) => message.type === "assistant") &&
    backgroundOnly(turn) && !turn.some(protectsReply) && turn.every(consistentSender);
  const protectedEnds = quietLines && turn.some(protectsReply);
  const protectedSteps = new Set();
  const protectedBackground = protectedEnds && !turn.some(ownerInput) &&
    backgroundOnly(turn.filter((message) => !protectsReply(message) || message.metadata.source === "subagent"));
  const legacy = quietLines && last && legacyCloser(last) &&
    ((allowFold && protectedBackground) || (evidence && !turn.some(ownerInput)));
  if (legacy) {
    let protect = false, ownerNote = false;
    for (const message of turn) {
      if (protectsReply(message)) {
        protect = true;
        ownerNote ||= message.metadata.source !== "subagent";
      } else if (backgroundInput(message)) protect = ownerNote;
      if (protect && message.type === "assistant") {
        protectedSteps.add(message);
        if (ownerNote && message.finish === "stop" && alertText(message)) ownerNote = false;
      }
    }
  }
  const shown = (message) => {
    if (suffix && message === last)
      return { ...message, content: folded ? [] : quietPrefixParts(message, suffix.prefix) };
    return (folded || (legacy && !protectedSteps.has(message))) && message.type === "assistant" && message !== last && !thought(message)
      ? afterTool(message) : message;
  };
  const text = (message) => message === last && (suffix || example)
    ? (folded ? "" : example || suffix.prefix) : replyText(shown(message));
  const words = (message) => message === last && (folded || example)
    ? [example || QUIET_REPLY] : textParts(shown(message));
  return { last, suffix, shown, text, words };
}

const mediaSource = (message) => message.type === "synthetic" && ["generate_image", "generate_video"].includes(message.metadata?.source);
const finished = (status) => ["completed", "error", "interrupted"].includes(status);
const toolName = (name) => String(name ?? "").replace(/^opencode[._]/, "");
// The app folds a tool's pictures into the compact disclosure when that tool
// only looked at them, rather than showing them as attachments in the chat.
const pictureTools = new Set(["read", "artifact_look", "browse.screenshot", "browse_screenshot",
  "browse.screenshot_diff", "browse_screenshot_diff", "server-chrome.browser_take_screenshot",
  "server-chrome_browser_take_screenshot", "server_chrome.browser_take_screenshot", "server_chrome_browser_take_screenshot",
  "mac-studio.look", "mac-studio_look", "mac-studio.see", "mac-studio_see",
  "mac-studio.image", "mac-studio_image", "mac-studio.capture", "mac-studio_capture"]);
const watchActions = ["windows", "look", "act", "done", "see", "image", "click", "type", "press", "hotkey",
  "scroll", "drag", "swipe", "move", "set_value", "perform_action", "paste", "app", "window", "menu", "dialog", "dock", "space"];
function inspectsPictures(name) {
  if (pictureTools.has(name)) return true;
  const action = watchActions.filter((one) => name.endsWith("_" + one) || name.endsWith("." + one))
    .sort((a, b) => b.length - a.length)[0];
  if (!action || !["look", "see", "image"].includes(action)) return false;
  const words = name.slice(0, -(action.length + 1)).toLowerCase().split(/[-_]/);
  return words.some((word) => ["noca", "peekaboo", "mac", "imac", "macbook"].includes(word));
}
function pictureInspection(part) {
  const state = part.state ?? {};
  if (state.status !== "completed" || state.error != null) return false;
  if (part.name !== "execute") return inspectsPictures(String(part.name ?? ""));
  if (state.metadata?.error === true) return false;
  const calls = state.metadata?.toolCalls;
  if (!Array.isArray(calls) || !calls.length) return false;
  let inspected = false;
  for (const call of calls) {
    const name = call?.tool ?? call?.name;
    if (call?.status !== "completed" || typeof name !== "string") return false;
    if (inspectsPictures(name)) inspected = true;
    else if (name !== "shell") return false;
  }
  return inspected;
}
function mediaHash(uri) {
  return typeof uri === "string" && /^media:[0-9a-f]{64}$/.test(uri);
}
function conversationPicture(file) {
  const mime = file.mime ?? (typeof file.uri === "string" && file.uri.startsWith("data:")
    ? (file.uri.slice(5).split(/[;,]/)[0] || "text/plain") : null);
  const readable = typeof file.data === "string" || mediaHash(file.uri) ||
    (typeof file.uri === "string" && file.uri.startsWith("data:"));
  return !!readable && typeof mime === "string" && /^image\//i.test(mime) && mime.toLowerCase() !== "image/svg+xml";
}
function readPaths(part) {
  if (part.name !== "execute" || part.state?.status !== "completed" || part.state?.error != null) return [];
  const calls = part.state?.metadata?.toolCalls;
  if (!Array.isArray(calls)) return [];
  return calls.filter((call) => (call?.tool ?? call?.name) === "read" && call?.status === "completed")
    .map((call) => call.input?.path).filter((path) => typeof path === "string" && path);
}
function showsAttachment(part) {
  const files = (part.state?.content ?? []).filter((file) => file?.type === "file");
  if (!files.length) return false;
  if (part.name === "artifact_look" && part.state?.status === "completed" && part.state?.error == null)
    return files.some((file) => !/^image\//i.test(file.mime ?? ""));
  if (pictureInspection(part)) return files.some((file) => !conversationPicture(file));
  // Code Mode merges every call's files into one list without saying which
  // call made them. A picture named by a completed read in this batch is only
  // something the agent looked at, even beside other calls.
  const paths = readPaths(part);
  return files.some((file) => !(conversationPicture(file) && paths.includes(file.name)));
}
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

export function toolBlockers(messages, history, start) {
  const blockers = new Set();
  let hasArtifact = false;
  for (const message of messages) {
    if (mediaSource(message)) blockers.add("picture or video");
    if (message.type !== "assistant") continue;
    if (message.error || message.retry) blockers.add("assistant failure or interruption");
    for (const part of message.content ?? []) {
      if (part.type === "reasoning" || part.type === "text") continue;
      if (part.type !== "tool") { blockers.add("attachment or unknown output"); continue; }
      if (showsAttachment(part)) blockers.add("attachment");
      for (const call of calls(part)) {
        if (!finished(call.status) || (call.name === toolName(part.name) && call.status === "interrupted"))
          blockers.add("unfinished tool");
        if (call.name === "question") blockers.add("question card");
        if (["fill_password", "connect_1password"].includes(call.name)) blockers.add("secret card or setup");
        if (artifactReceipt(call)) hasArtifact = true;
      }
    }
  }
  if (hasArtifact) {
    const { shown } = shownArtifacts(history.slice(0, start + 1)), { inThisTurn } = shownArtifacts(messages);
    if ([...inThisTurn].some((id) => !shown.has(id))) blockers.add("artifact card");
  }
  return blockers;
}

/** Use the alert's projection when deciding what counts as telling the owner. */
export function replyEvidence(messages, replyText) {
  const projected = new Map();
  let start = -1;
  for (const [end, boundary] of messages.entries()) {
    if (boundary.type !== "idle") continue;
    const original = messages.slice(start + 1, end), turn = withoutChecks(original);
    const last = turn.findLast(({ type }) => type === "assistant");
    if (quietSuffix(last) || legacyCloser(last)) {
      const complete = start >= 0 && boundary.outcome === "succeeded" && !toolBlockers(original, messages, start).size;
      const { shown } = replyProjection(turn, replyText, boundary.outcome === "succeeded", complete, true);
      for (const message of turn) if (message.type === "assistant") projected.set(message, replyText(shown(message)));
    }
    start = end;
  }
  // Neither a suffix reply nor a foldable pre-tool note is evidence before the ending.
  for (let i = start + 1; i < messages.length; i++) {
    const message = messages[i];
    if (message.type !== "assistant") continue;
    if ((!message.finish && !message.time?.completed) || quietSuffix(message)) projected.set(message, "");
    else if (!thought(message)) projected.set(message, replyText(afterTool(message, true)));
  }
  return (message) => projected.get(message) ?? replyText(message);
}

/** Find the reply for the native alert, even if another turn has finished since. */
export function nativeTurn(messages, idleID, replyText, knownFirst = false, quietLines = true) {
  if (!idleID || !Array.isArray(messages)) return {};
  const end = messages.findIndex((message) => message.type === "idle" && message.id === idleID);
  if (end < 0) return {}; // Compaction or a partial read shouldn't silence an alert.
  const start = messages.slice(0, end).findLastIndex((message) => message.type === "idle");
  const original = messages.slice(start + 1, end), turn = withoutChecks(original);
  const trailingCheck = original.at(-1) !== turn.at(-1);
  const ownerAt = turn.findLastIndex(ownerInput);
  const replies = turn.filter((message) => message.type === "assistant");
  const complete = (start >= 0 || knownFirst) && messages[end].outcome === "succeeded" && !turn.some(({ type }) => type === "compaction");
  const blockers = toolBlockers(original, messages, start);
  const projection = replyProjection(turn, replyText, quietLines && messages[end].outcome === "succeeded", complete && !blockers.size);
  const { last, suffix, text } = projection;
  const words = replies.flatMap(projection.words);
  const lastVisible = replies.findLast((message) => text(message));
  const routineInput = quietLines && routineLookAhead(original)
    ? (message) => backgroundInput(message) || lookAheadWake(message) : backgroundInput;
  const routine = complete && backgroundOnly(turn, routineInput) && last?.finish === "stop" && words.length > 0 && words.every(isRoutine);
  const afterOwner = turn.slice(ownerAt + 1);
  const missing = ownerAt >= 0 && afterOwner.includes(last)
    && !afterOwner.some((message) => message.type === "compaction" || acceptedCard(message) || alertText(message))
    && (textParts(last).some(isRoutine) || last.finish === "stop");
  // The installed app shows written preambles as bubbles. Only a canonical quiet turn with no visible
  // receipts can be read automatically; finished ordinary tools, even errors followed by a reply, are activity.
  if (!complete) blockers.add("failed, interrupted or incomplete turn");
  if (ownerAt >= 0) blockers.add("owner input");
  if (words.some((text) => !isRoutine(text))) blockers.add("visible text");
  if (!routineInput(turn.find((message) => cause(message) && !aside(message))) ||
      turn.some((message) => cause(message) && !routineInput(message) && !aside(message) && !ownerInput(message)))
    blockers.add("input not proven internal");
  const empty = routine && !blockers.size;
  return { routine, empty, blockers: [...blockers], missing, trailingCheck, trailingQuiet: isQuiet(words.at(-1)),
    get preview() { return turnPreview(afterOwner, projection.shown, quietLines, lastVisible && projection.shown(lastVisible)); },
    suffix, lastVisible, visibleText: lastVisible && text(lastVisible), visibleMessage: lastVisible && projection.shown(lastVisible), last };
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
  shared.sending ??= new Map();
  shared.resume ??= new Set();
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
  const pendingItems = (item) => {
    if (!item) return [];
    const { following = [], ...first } = item;
    return [first, ...following];
  };
  async function keepPending(sessionID, [first, ...following]) {
    if (!first) return drop(sessionID);
    await ctx.storage.set(PREFIX + sessionID, { ...first, ...(following.length && { following }) });
  }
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
    if (shared.sending.has(sessionID)) return;
    const [item, ...following] = pendingItems(await waiting(sessionID));
    if (!item) return;
    if (item.due > Date.now()) return later(item);
    const session = await ctx.session.get({ sessionID }).catch((error) => {
      if (error?._tag === "SessionNotFoundError" || error?.name === "SessionNotFoundError" || error?.status === 404) return undefined;
      throw error;
    });
    if (!session || session.time?.archived) return forget(sessionID, "the chat is gone");
    if (covered(item)) {
      await keepPending(sessionID, following);
      if (following.length) later(following[0]);
      return;
    }
    // A turn that ended just now has a newer reply, or an alert of its own on the way.
    const ready = item.priority ? 0 : (session.time?.idle ?? 0) + settle - Date.now();
    const wait = ready > 0 ? ready : item.owner ? 0 : await quiet().catch(() => 0);
    if (wait > 0) {
      const next = { ...item, due: Date.now() + wait };
      if (ready <= 0) note(sessionID, "waits for quiet hours to end");
      await keepPending(sessionID, [next, ...following]);
      return later(next);
    }
    await keepPending(sessionID, following);
    if (item.priority) shared.sending.set(sessionID, item);
    return item;
  }

  /** Outside the queue, because asking the apps what is on screen takes seconds. */
  async function send(item) {
    const { sessionID } = item, from = Date.now();
    if (shared.deleted.has(sessionID)) {
      if (shared.sending.get(sessionID) === item) shared.sending.delete(sessionID);
      return;
    }
    try {
      await ctx.experimental.push.send({ id: sessionID, sessionID, body: pendingPreview(item, quietLines) });
    } catch (error) {
      // This copy's folder may be closing. Another one can still send it.
      await locked(async () => {
        if (shared.deleted.has(sessionID)) return;
        const following = pendingItems(await waiting(sessionID));
        if (!item.priority && following.length) return;
        const next = item.priority ? { ...item, due: Date.now() + RETRY_MS } : item;
        await keepPending(sessionID, [next, ...following]);
      });
      throw error;
    } finally {
      if (shared.sending.get(sessionID) === item) shared.sending.delete(sessionID);
      if (item.priority) quietly(locked(async () => {
        const next = await waiting(sessionID);
        if (next && !shared.deleted.has(sessionID)) for (const resume of shared.resume) resume(next);
      }));
    }
    const mine = sent(sessionID).findLast(({ at, event }) => at >= from && event.type === "plugin" && event.id === sessionID);
    if (mine && !mine.event.skip && item.replyID) remember(shared.delivered, `${sessionID}:${item.replyID}`);
    note(sessionID, mine ? (mine.event.skip ? "held back, on screen" : "sent") : "not sent, no phone is registered");
  }

  /** A main chat's turn ended while a worker of its own runs, so OpenCode stays silent. */
  async function add(sessionID, { at, owner, priority, body, replyID, previewReady }, idleID) {
    const now = Date.now(), pending = pendingItems(await waiting(sessionID));
    const old = pending.find((item) => !item.priority);
    if (shared.deleted.has(sessionID) || (!priority && old?.at > at)) return;
    if (priority && pending.some((item) => item.replyID === replyID)) return;
    const last = Math.max(0, ...sent(sessionID).filter(({ event }) => !event.skip).map((one) => one.at));
    const due = owner || priority ? now + settle : Math.max(now + settle, last + every);
    const item = priority ? { sessionID, at, owner, body, replyID, due, priority, idleID, previewReady } :
      { sessionID, at, owner: owner || old?.owner === true, body, replyID, due: Math.min(due, old?.due ?? due), previewReady };
    // Ordinary progress still coalesces. Keep the actual failure or requested news ahead of it.
    const protectedItems = pending.filter((one) => one.priority);
    if (priority) protectedItems.push(item);
    const ordinary = priority ? old : item;
    await keepPending(sessionID, [...protectedItems, ...(ordinary ? [ordinary] : [])]);
    note(sessionID, `reply while a task runs, ${item.due <= now + settle ? "alerts now" : `grouped for ${Math.round((item.due - now) / 1000)} s`}`);
  }

  async function handle({ type, data, id, created = Date.now() }) {
    const { sessionID } = data, turn = shared.ended.get(sessionID);
    if (shared.deleted.has(sessionID)) return;
    switch (type) {
      case "session.execution.started":
        if (turn && turn.at < created) shared.ended.delete(sessionID);
        return;
      case "session.execution.succeeded": {
        if (turn && created >= turn.at) {
          shared.ended.delete(sessionID);
          await add(sessionID, turn, id?.replace(/^evt_/, "msg_"));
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
      case "session.viewed": {
        if (created - data.idle < VIEWED_MS) return;
        const pending = pendingItems(await waiting(sessionID));
        const unread = pending.filter((item) => item.at > data.idle);
        if (unread.length < pending.length && !await quietReceipt(sessionID, data.idle)) {
          await keepPending(sessionID, unread);
          if (unread.length) later(unread[0]);
        }
        return;
      }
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
  const resume = (item) => { if (listener.listening) later(item); };
  shared.resume.add(resume);
  const retry = (sessionID) => {
    if (listener.listening && !timers.has(sessionID)) later({ sessionID, due: Date.now() + RETRY_MS });
  };

  // Also sees OpenCode's own alerts and those of other plugins. It must not wait for the queue, which sends some of them.
  await ctx.experimental.push.hook("send", async (event) => {
    const at = Date.now();
    const idleID = event.type === "turn" && event.data?.idleMessageID;
    const key = idleID && `${event.sessionID}:${idleID}`;
    const inFlight = shared.sending.get(event.sessionID);
    if (idleID && inFlight?.idleID === idleID && event.data?.outcome === "succeeded") return void (event.skip = true);
    if (shared.deleted.has(event.sessionID) || (key && shared.native.get(key)?.skip === false)) return void (event.skip = true);
    let replyID;
    const queued = event.type === "plugin" && event.id === event.sessionID && shared.sending.get(event.sessionID);
    if (queued?.priority && queued.idleID &&
        event.body === pendingPreview(queued, quietLines))
      event.data = { ...event.data, kind: "unbound.protected-reply", idleMessageID: queued.idleID, messageID: queued.replyID };
    if (event.type === "turn" && event.data?.outcome === "succeeded") {
      const messages = await ctx.session.context({ sessionID: event.sessionID }).catch(() => []);
      const turn = nativeTurn(messages, idleID, replyText, false, quietLines);
      const quiet = quietLines && turn.empty && (turn.trailingCheck
        || ((turn.suffix || isRoutine(event.data?.text)) && !!turn.last?.id && turn.last.id === event.data?.messageID));
      if (shared.deleted.has(event.sessionID) || quiet || (turn.trailingCheck && !turn.lastVisible && !turn.missing)) return void (event.skip = true);
      const missing = quietLines && turn.missing;
      replyID = (missing ? turn.last : turn.lastVisible)?.id;
      if (replyID && shared.delivered.has(`${event.sessionID}:${replyID}`)) return void (event.skip = true);
      if (missing || ((turn.trailingCheck || (quietLines && (turn.trailingQuiet || turn.suffix))) && turn.lastVisible)) {
        event.body = missing ? noWrittenAnswer : turn.preview || messagePreview(turn.visibleMessage, quietLines);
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
      const running = await hasChild(ctx, sessionID, workerRunning).catch((error) => {
        note(sessionID, `worker check unavailable: ${error?.message ?? error}`);
      });
      // Stock may already be holding its own alert. An unreadable page cannot
      // veto a real reply; the existing native/supplemental dedupe still applies.
      if (running === false) return;
    }
    // While a turn runs, `idle` still holds the end of the one before.
    const history = await ctx.session.context({ sessionID });
    const start = history.findLastIndex((message) => message.type === "idle");
    const original = history.slice(start + 1).filter((message) => (message.time?.created ?? 0) > (session.time?.idle ?? 0));
    const turn = withoutChecks(original);
    const { text, shown } = replyProjection(turn, replyText, quietLines, start >= 0 && !toolBlockers(original, history, start).size);
    const message = turn.findLast((message) => text(message));
    const owner = turn.some(ownerInput);
    if (!message || (!owner && turn.some((message) => message.metadata?.[PROACTIVE]))) return;
    const afterOwner = turn.slice(turn.findLastIndex(ownerInput) + 1);
    const body = turnPreview(afterOwner, shown, quietLines, shown(message)) || messagePreview(shown(message), quietLines);
    // The wake carries protected news; a missing or literal quiet marker cannot change its priority.
    const priority = quietLines && turn.some(prioritizesReply);
    shared.ended.set(sessionID, { at, owner, body, replyID: message.id, priority, previewReady: true });
  });

  if (listener.listening) await waitAlong();
  shared.retries.add(retry);

  return () => {
    stopped = true;
    shared.retries.delete(retry);
    shared.resume.delete(resume);
    listener.stop();
    for (const timer of timers.values()) clearTimeout(timer);
  };
}
