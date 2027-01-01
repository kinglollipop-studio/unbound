// Keeps a list of worker updates the owner hasn't been told about, so a coordinator can't lose one.
// It reacts to OpenCode's own events. Schedules, quiet hours and pause belong to the Proactive plugin.

import pkg from "./package.json" with { type: "json" };
import { randomUUID } from "node:crypto";
import { openOn } from "./finish.mjs";
import { listen } from "./listen.mjs";
import { resultWords, setupNews, taskLinks, taskReference, withoutChecks, WRAP } from "./news.mjs";
import { isAnswer } from "./reactions.mjs";
import { reviewable, setupTaskSettlement } from "./task-settlement.mjs";
import { owes } from "./replies.mjs";
import { returnedInputs, RETURN as LEDGER_RETURN } from "./ledger.mjs";
import { replyEvidence } from "./alerts.mjs";
import { hasChild, workerRunning } from "./workers.mjs";

const PREFIX = "update:";
const REMINDERS = { needs_you: 2, failed: 2, stalled: 1, result: 1 };
const KEEP_DAYS = 7;
const failureID = (taskID, terminalID) => `failure:${taskID}:${terminalID}`;
// Since when failures are kept by the turn that ended. What ended before was handled by an older version.
const FAILURES_SINCE = "failures-since";
const oldFailure = (at) => at < Date.now() - KEEP_DAYS * 86_400_000;
// How often a reminder is given again after the turn that should have passed it on failed.
const RETRIES = 3;
const RESOLVED = "unbound.resolved";
const SUMMARY = "unbound.summary";
const KEPT = "unbound.keepOpen";
const UNREAD = "unbound.unread";
const DONE_MARK = "unbound.done";
// Marks a reminder that wakes a conversation whose last turn failed, which the phone has already announced.
const REPEAT = "unbound.repeat";
// What else starts a turn, apart from the owner's own message. Hidden notes that plugins add to a turn don't.
const STARTS = ["unbound-reaction", "subagent", "shell", "generate_image", "generate_video", "automation", "goal", "unbound-hidden-news", "unbound-unheard"];
const MAX_EVENTS = 1000;
const EVENTS = [
  "permission.asked", "permission.replied", "form.created", "form.replied", "form.cancelled",
  "session.execution.started", "session.execution.succeeded", "session.execution.failed", "session.execution.interrupted", "session.inbox.enqueued",
  "session.deleted",
];
const ASKS = /\b(needs?|approv\w*|permission|allow|wait(s|ing) (for|on) you|blocked|answer|decide|decision|choose|confirm|which|your (yes|ok|okay|call))\b/i;
// Says plainly that the owner still has to act.
const WAITING = /\b(only you can|(?<!nothing |longer )needs (you|your)|(still )?(waiting|awaiting|waits) (for |on )?(you|your)|(is|it's|remains|stays) (still )?open)\b/i;
// Says the request is settled, though only the owner's answer on the card can settle it.
const HANDLED = /\b(no (further |more |other )?(action|approval|answer|input)|nothing (else |more |further )?(is )?(needed|required|for you|to do)|(don't|doesn't|won't|didn't) need|not needed|authori[sz]ed|(original|earlier|previous) (authori[sz]ation|approval|permission|yes|request)|(i|i've|i have) (just |already )?(approved|confirmed|granted|allowed|passed))\b/i;
const FAILS = /\b(fail\w*|errors?|stopp?ed|crash\w*|broke\w*|unable|blocked|problem|never|(can|could|did)(not|n't| not))\b/i;
const PENDING = /\b(still|will|i'll|we'll|next|soon|later|started|starting|running|working on|looking into|asked|underway|in progress)\b/i;
const DONE = /\b(done|finish\w*|complet\w*|fixed|pass(es|ed)?|ready|merged|added|updated|written|committed|now)\b/i;
// Says a task is over without a result, which "I'll wait" or "next" elsewhere in the reply doesn't undo.
const ENDED = /\b(stopp?ed|closed|cancell?ed|ended|called off)\b/i;
const FILLER = new Set("a an and the to of in on for with from by at is it its this that as or be new task worker".split(" "));

export const DEFAULTS = {
  graceSeconds: { needs_you: 60, failed: 180, stalled: 5, result: 180 },
  // Lookups the coordinator runs for itself, and Proactive's own background checks.
  ignoreAgents: ["explore", "proactive"],
};

const words = (text) => String(text).toLowerCase().replaceAll("’", "'").match(/[\p{L}\p{N}]+/gu) ?? [];
const stem = (word) => word.replace(/(ing|ed|es|s|e)$/, "");

/** Whether a reply names the task and, for something urgent, says what is wrong with it. */
export function mentions(item, reply) {
  const wanted = [...new Set(words(item.title).filter((word) => !FILLER.has(word)).map(stem))];
  if (!wanted.length) return false;
  // Judge each paragraph on its own, so news about one task doesn't count for another.
  return String(reply).replaceAll("’", "'").split(/\n+/).some((text) => {
    const said = new Set(words(text).map(stem));
    if (wanted.filter((word) => said.has(word)).length < Math.ceil(wanted.length * (item.kind === "result" ? 0.5 : 0.6))) return false;
    if (item.kind === "needs_you") return WAITING.test(text) || (ASKS.test(text) && !HANDLED.test(text));
    if (item.kind === "failed") return FAILS.test(text);
    if (item.kind === "stalled") return true;
    return DONE.test(text) || ENDED.test(text) || !PENDING.test(text);
  });
}

/** The same for a result among other tasks. A line with a task's exact title is about that task alone. */
export function tells(item, reply, titles = []) {
  // A long title is kept cut off.
  const known = titles.map((title) => String(title ?? "").replace(/…$/, "")), own = item.title.replace(/…$/, "");
  return String(reply).split(/\n+/).some((text) => {
    const named = known.filter((title) => title && text.toLowerCase().includes(title.toLowerCase()));
    const longest = named.filter((title) => !named.some((other) => other.length > title.length && other.toLowerCase().includes(title.toLowerCase())));
    if (!longest.length) return mentions(item, text);
    // What the next sentence says about other work doesn't matter then.
    return longest.includes(own) && [text, ...text.split(/(?<=[.!?])\s+/)].some((part) => mentions(item, part));
  });
}

// A reply this long to a worker's report is the news itself, even when no paragraph repeats the task's title.
const FULL_REPLY = 200;
const WAITS = /\b(wait\w*|standing by|on hold|paused)\b/i;

const waitingOnly = (line) => /^(?:(?:i|we)(?:['’](?:m|re|ll)|\s+(?:am|are|will))\s+)?(?:still\s+)?(?:wait(?:ing)?|stand(?:ing)? by|on hold|paused)(?:(?:\s+(?:for|on|until)\s+)[^,;.!?]+)?[.!]?$/i.test(line)
  && !/\b(?:and|but|while|though|because)\b/i.test(line);
/** Whether a worker only said it is waiting, which is no result to pass on. */
export const onlyWaits = (report) => {
  const parts = String(report ?? "").split(/\n+|(?<=[.!?])\s+|;\s*/).map((part) => part.trim()).filter(Boolean);
  return parts.length > 0 && parts.every(waitingOnly);
};

/** Whether a short reply passes on what a report says. Titles go out of date when a worker gets a second job. */
export function passesOn(report, reply) {
  const stems = (text) => new Set(words(text).filter((word) => !FILLER.has(word) && word.length > 2).map(stem));
  const known = stems(report), said = [...stems(reply)];
  return said.filter((word) => known.has(word)).length >= 3 && (DONE.test(reply) || ENDED.test(reply) || !PENDING.test(reply));
}

const isReport = (message) => message.type === "synthetic" && message.metadata?.source === "subagent";

function reportIndex(item, messages) {
  return messages.findLastIndex((message) => isReport(message) && message.metadata.childID === item.taskID && (message.time?.created ?? 0) >= item.at - 5000);
}

/** A worker's own words in the message OpenCode adds to the coordinator's conversation. */
const reportText = (message) => String(message?.text ?? "").replace(/<[^>]*>/g, " ").trim();

/** Whether one reply covers a whole batch of reports, such as "All 24 parts are finished". */
function coversBatch(size, reply) {
  if (!DONE.test(reply)) return false;
  return (size === 2 && /\bboth\b/i.test(reply)) || [...reply.matchAll(/\ball (?:of (?:the |them |these )?)?(\d+)\b/gi)].some(([, count]) => Number(count) >= size);
}

/** Whether the coordinator answered this task's report, and nothing else, with a full reply or with what the report says. */
export function answered(item, transcript, quietLines = false) {
  const messages = withoutChecks(transcript);
  return answeredWith(item, messages, quietLines ? replyEvidence(transcript, resultWords) : resultWords);
}

function answeredWith(item, messages, wordsOf) {
  const at = reportIndex(item, messages);
  if (item.kind !== "result" || at < 0) return false;
  const other = (message) => message.type === "user" || isAnswer(message) || isReport(message);
  const said = messages.findIndex((message, index) => index > at && message.type === "assistant" && wordsOf(message));
  if (said > 0) {
    const start = messages.findLastIndex((message, index) => index < at && !isReport(message));
    const batch = messages.slice(start + 1, said).filter(isReport).length;
    if (batch > 1 && coversBatch(batch, wordsOf(messages[said]))) return true;
  }
  const before = messages.slice(0, at).findLast((message) => message.type === "assistant" || other(message));
  if (before && other(before)) return false;
  const next = messages.findIndex((message, index) => index > at && other(message));
  const replies = messages.slice(at + 1, next < 0 ? undefined : next).map(wordsOf).filter(Boolean);
  return (replies.at(-1)?.length ?? 0) >= FULL_REPLY || replies.some((reply) => passesOn(reportText(messages[at]), reply));
}

const textOf = (message) => message.content.filter((part) => part.type === "text").map((part) => part.text).join("\n\n").trim();

/** The first sentence of a reply, as plain text, for the app to show as the task's summary. */
export function firstSentence(reply) {
  const plain = reply.replace(/```[\s\S]*?(```|$)/g, "").replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1").replace(/[*`]|(?<!\w)_|_(?!\w)/g, "");
  const start = plain.split("\n").filter((text) => !/^\s*#/.test(text)).map((text) => text.replace(/^\s*(?:[-•>]|\d+\.)\s+/, "").trim()).find(Boolean) ?? "";
  return brief(/^.*?[.!?](?=\s|$)/.exec(start)?.[0] ?? start, 200);
}

const toolCalls = (messages, name) => messages.flatMap((message) => (message.type === "assistant" ? message.content : []))
  .filter((part) => part.type === "tool" && part.name === name);

/** A conversation's checklist, and its steps that are still to do. */
const todosOf = (messages) => toolCalls(messages, "todowrite").findLast((part) => part.state?.status === "completed")?.state.input?.todos ?? [];
const openSteps = (messages) => openOn(todosOf(messages));

const ENDS_ASKING = /\?(\s|$|[)"”*_])/;
const asksOrWaits = (reply) => ENDS_ASKING.test(reply.slice(-600)) || WAITS.test(reply) || WAITING.test(reply) || /\b(later|tomorrow|until)\b/i.test(reply);

// Says that something can't go on, in the many ways a reply puts it.
const LACKS = /\b(wait\w*|on hold|blocked|paused|hold(s|ing)? out|(is|are|still) missing|(isn't|aren't) (in|there|here)|not started|needs? (you|your)|i( also|'ll)? need|(once|until) you|your (choice|pick|call)|you'll decide|no rush|later)\b/i;
// A checklist often gives the reason after the step, such as "Cake for 40 (needs the price list)".
const stepWords = (step) => [...new Set(words(step.split(/\s\(|:\s/)[0]).filter((word) => !FILLER.has(word)).map(stem))];
const names = (step, text, share = 0.5) => {
  const wanted = stepWords(step), said = new Set(words(text).map(stem));
  return wanted.length > 0 && wanted.filter((word) => said.has(word)).length >= wanted.length * share;
};

/** A prose wait is scoped only if its subject names one checklist item unambiguously. */
function checklistWaits(reply, steps) {
  if (/\?(\s|$|[)"”*_])/.test(reply.slice(-600))) return;
  const terms = (text) => [...new Set(words(text).filter((word) => !FILLER.has(word)).map((word) => stem(word.replace(/ation$/, "e"))))];
  const named = (step, inText) => {
    const wanted = terms(step.split(/\s\(|:\s/)[0]);
    return wanted.length > 1 && wanted.filter((word) => inText.includes(word)).length >= Math.max(2, Math.ceil(wanted.length * 2 / 3));
  };
  const waiting = new Set();
  for (const line of reply.split(/\n+|(?<=[.!?])\s+/).filter(asksOrWaits)) {
    const at = line.search(LACKS);
    if (at < 0) return;
    const subject = terms(line.slice(0, at));
    const matches = steps.filter((step) => named(step, subject));
    if (matches.length !== 1) return;
    const statement = terms(line);
    if (steps.some((step) => step !== matches[0] && named(step, statement))) return;
    waiting.add(matches[0]);
  }
  return waiting.size ? waiting : undefined;
}

/**
 * Whether the owner already knows that a step waits: it was open before they last wrote, and a reply since it was listed
 * says so. Asking again would put an old line after the news they came for.
 */
export function heldOver(step, messages) {
  const owner = messages.findLastIndex((message) => (message.type === "user" && !message.metadata?.["unbound.from"]) || isAnswer(message));
  const listed = messages.findIndex((message) => toolCalls([message], "todowrite").some((part) => openOn(part.state?.input?.todos).some((other) => names(step, other, 0.6) && names(other, step, 0.6))));
  return listed >= 0 && listed < owner && messages.slice(listed).filter((message) => message.type === "assistant")
    .some((message) => textOf(message).replaceAll("’", "'").split(/\n+/).some((text) => names(step, text) && LACKS.test(text)));
}

// A morning brief starts as quiet hours end and tells the owner about held updates, so give it time to finish.
const BRIEF_MINUTES = 15;

/** Milliseconds to hold updates for the owner's quiet hours and brief, or 0. Times are "HH:MM" and may cross midnight. */
export function quietFor({ quietOn, quietStart, quietEnd, timeZone, enabled, paused, briefOn } = {}, now = new Date()) {
  if (!quietOn) return 0;
  const minutes = (time) => time.split(":").reduce((hours, rest) => Number(hours) * 60 + Number(rest));
  const clock = new Intl.DateTimeFormat("en-GB", { timeZone, hour: "2-digit", minute: "2-digit", hourCycle: "h23" }).format(now);
  const [start, quietUntil, current] = [quietStart, quietEnd, clock].map(minutes);
  const length = ((quietUntil - start + 1440) % 1440) + (enabled && !paused && briefOn ? BRIEF_MINUTES : 0);
  const passed = (current - start + 1440) % 1440;
  return passed < length ? (length - passed) * 60_000 : 0;
}

const LABEL = { needs_you: "needs the owner", failed: "failed", earlier: "failed in an earlier run", stalled: "may have been left unfinished", result: "reported back", working: "still working" };
const line = (item) => `- ${item.title}: ${LABEL[item.kind]}${item.detail ? `: ${item.detail}` : ""}`;
const brief = (text, max = 300) => {
  const flat = String(text ?? "").replace(/\s+/g, " ").trim();
  return flat.length > max ? `${flat.slice(0, max - 1)}…` : flat;
};

export function checkPrompt(item, reply) {
  return `A worker's task "${item.title}" ${LABEL[item.kind]}.${item.detail ? ` Details: ${item.detail}.` : ""}\n\nHere is what the assistant told the owner afterwards:\n<reply>\n${reply.slice(-4000)}\n</reply>\n\nDoes the reply tell the owner ${item.kind === "result" ? "the main news from this task, in any words" : `that this task ${LABEL[item.kind]}`}? A reply about something else, or one that only says the task is still running, does not count. Answer with one word: yes or no.`;
}

const checks = (items) => `These may have stopped with something left to do:\n${items.map(line).join("\n")}\n\nLook into each one first. If something is left, carry on with it if you can, and tell the owner only what is new. If nothing is left, or the owner already knows, end with one short line that says so.`;

export function reminder(items) {
  // Whether something was left undone is a guess, and the owner may have heard about it long ago.
  const guesses = items.filter((item) => item.kind === "stalled"), news = items.filter((item) => item.kind !== "stalled");
  const told = news.length && `The owner has not been told about these worker updates:\n${news.map(line).join("\n")}\n\nTell the owner now in one short message. Answer their message first if they wrote; address urgent needs immediately. For several tasks, use the plain headings "Needs you", "Done", and "Still working" in that order where applicable. Put new failures before wins and not under Done. Write each native task title verbatim in plain prose at the start of its line, followed by a colon. Don't repeat old wins, guess status or invent a link. ${news.some((item) => item.kind === "needs_you") ? "What needs the owner is still open, and only the owner can answer it, on its card. " : ""}Check the worker's report first if you need more, before you write anything.`;
  return `<task-updates>\n${[told, guesses.length && checks(guesses)].filter(Boolean).join("\n\n")}\n\nLeave out this reminder and anything you already said.\n</task-updates>`;
}

export function waiting(items) {
  return `<task-updates>\nStill waiting for the owner:\n${items.map(line).join("\n")}\n\nIf the owner's message settles one of these, act on it now and say what happened. The owner answers a permission or question on its card; say so if it is still open. Otherwise answer the message first and add one line about what is waiting, unless you just said so.\n</task-updates>`;
}

export async function setupUpdates(ctx, options = {}, check) {
  const settings = { ...DEFAULTS, ...options, graceSeconds: { ...DEFAULTS.graceSeconds, ...options.graceSeconds } };
  // OpenCode starts one copy of this plugin per folder, and two of them see every event. They share one queue so that
  // only one of them acts on an update.
  const shared = (globalThis[Symbol.for("unbound.updates")] ??= { queue: Promise.resolve(), running: new Set(), busy: new Set(), noted: new Map(), events: new Set() });
  // A list made by an older copy, before a reload, doesn't have these yet.
  shared.busy ??= new Set();
  shared.events ??= new Set();
  shared.settlementVersions ??= new Map();
  const booted = !shared.boot;
  shared.boot ??= randomUUID();
  // Until storage says since when, nothing counts as missed.
  let failuresSince = Infinity;
  const timers = new Set();

  const locked = (work) => {
    const next = shared.queue.then(work, work);
    shared.queue = next.catch(() => {});
    return next;
  };
  const quietly = (work) => work.catch((error) => console.error("unbound updates:", error?.message ?? error));
  const ledgerFailed = (error) => void console.error("unbound ledger:", error?.message ?? error);
  const backgroundActive = (id) => shared.busy.has(id) || shared.running.has(id);
  const news = settings.news === false ? undefined : setupNews(ctx, { ...settings.news, ignoreAgents: settings.ignoreAgents,
    backgroundActive, busy: async (id) => shared.busy.has(id) && !(await open((item) => item.taskID === id && item.kind === "needs_you")).length });

  async function open(filter = () => true, includeReportedFailures = false) {
    const found = [];
    for (let after; ; ) {
      const page = await ctx.storage.scan({ prefix: PREFIX, after, limit: 100 });
      found.push(...page.entries.map((entry) => entry.value));
      if (!page.next) return found.filter((item) =>
        (includeReportedFailures || !item.terminalID || !item.told) && filter(item)).sort((a, b) => a.at - b.at);
      after = page.next;
    }
  }
  const save = (item) => ctx.storage.set(PREFIX + item.id, item);
  // A finished or failed task is settled once the owner knows. A request stays until it is answered. A finding from
  // another plugin stays too, so the same one isn't added again.
  async function settle(item) {
    // A failure leaves a receipt for as long as OpenCode's own record of it could add it again.
    if (item.terminalID) return save({ ...item, told: true, toldAt: Date.now() });
    return ["needs_you", "stalled"].includes(item.kind) ? save({ ...item, told: true }) : drop(item.id);
  }
  const drop = (id) => ctx.storage.remove(PREFIX + id);
  const get = (sessionID) => ctx.session.get({ sessionID }).catch(() => undefined);

  /** What a conversation or its tasks left running that will wake it again. A server started to stay on won't. */
  async function working({ background = [] }) {
    const owners = new Set(background.filter((job) => job.kind === "shell" && job.sessionID).map((job) => job.sessionID));
    if (!owners.size) return background;
    const kept = new Map();
    for (const sessionID of owners) {
      const messages = await ctx.session.context({ sessionID }).catch(() => []);
      kept.set(sessionID, new Set(toolCalls(messages, "shell").filter((part) => part.state?.input?.persistent === true).map((part) => part.state.input.command)));
    }
    return background.filter((job) => job.kind !== "shell" || !kept.get(job.sessionID)?.has(job.command));
  }

  /** Every task with something still running in it or below it. */
  async function busyTasks(background) {
    const found = new Set();
    for (const job of background) for (let id = job.childSessionID ?? job.sessionID; id && !found.has(id); id = (await get(id))?.parentID) found.add(id);
    return found;
  }

  /** The cards the owner still has to answer in a conversation, and whether a job moves although they are open. */
  async function waitingOnCards(coordinatorID) {
    const cards = await open((item) => item.coordinatorID === coordinatorID && item.kind === "needs_you");
    const held = await busyTasks(cards.map(({ taskID }) => ({ sessionID: taskID })));
    held.delete(coordinatorID);
    return { cards, moves: (job) => !held.has(job.childSessionID ?? job.sessionID) };
  }

  async function lineage(sessionID) {
    const task = await get(sessionID);
    if (!task?.parentID) return;
    let root = task;
    while (root?.parentID) root = await get(root.parentID);
    return root && { task, root, direct: task.parentID === root.id };
  }

  const said = (messages, wordsOf, at) => messages
    .filter((message) => message.type === "assistant" && (message.time?.completed ?? message.time?.created ?? 0) >= at)
    .map(wordsOf).filter(Boolean).join("\n\n");

  // A request may be answered within seconds, and a worker's report wakes the coordinator by itself.
  const fresh = (item, messages) => Date.now() - item.at < settings.graceSeconds[item.kind] * 1000 - 5 && reportIndex(item, messages) < 0;

  /** The update as the task looks now. It may have a new name, and its summary says what a result was about. */
  function current(item, task) {
    // A finding from another plugin can have a title of its own, which stays.
    const title = task?.title && item.taskTitle === item.title ? brief(task.title, 80) : item.title;
    return { ...item, title, taskTitle: title === item.title ? item.taskTitle : title, detail: item.kind === "result" ? brief(task?.metadata?.[SUMMARY]?.text) : item.detail };
  }

  /** Marks what the coordinator has said since each update arrived, and returns the rest that is due. */
  async function untold(coordinatorID, thorough = true) {
    const all = [];
    for (const item of await open((item) => item.coordinatorID === coordinatorID, true)) {
      // By now it was told or asked for, and OpenCode's last ending of the task is too old to add it again.
      if (item.terminalID && oldFailure(item.at) && (item.told || item.reminders)) await drop(item.id);
      else all.push(item);
    }
    const items = all.filter((item) => !item.told);
    if (!items.length) return { left: [] };
    const messages = await ctx.session.context({ sessionID: coordinatorID });
    const replies = withoutChecks(messages);
    const wordsOf = settings.quietLines ? replyEvidence(messages, resultWords) : resultWords;
    const page = items.some(({ kind }) => kind === "result")
      ? await ctx.session.list({ parentID: coordinatorID, archived: false, limit: 200 }).catch(() => undefined)
      : { data: [] };
    const siblings = page?.data, titles = [...new Set([...(siblings ?? []), ...items].map(({ title }) => brief(title, 80)))];
    const failures = all.filter(({ kind }) => kind === "failed");
    const left = [];
    let waits;
    for (const stored of items) {
      const reply = said(replies, wordsOf, stored.at);
      const task = await get(stored.taskID);
      const item = current(stored, task);
      if (item.kind === "result" && onlyWaits(reportText(messages[reportIndex(item, messages)]) || item.detail)) {
        await settle(item);
        continue;
      }
      // The worker's turn ended again since, so this failure is no longer how it stands.
      const earlier = !!stored.terminalID && (failures.some((one) => one.taskID === stored.taskID && one.at > stored.at)
        || (task?.outcome !== "failed" && (task?.time?.idle ?? 0) >= stored.at));
      // Other failures that a reply since this one could mean instead.
      const rivals = !stored.terminalID ? [] : failures.filter((one) => one.id !== stored.id
        && (one.taskID === stored.taskID || one.title === stored.title) && (!one.told || one.toldAt >= stored.at));
      const ambiguous = earlier || rivals.length > 0;
      const quotes = (one, line) => !!one.detail && line.toLowerCase().includes(one.detail.toLowerCase());
      // Once a note asked for this failure, any reply that says the task failed is about it.
      const answer = stored.askedAt ? said(replies, wordsOf, stored.askedAt) : "";
      const told = (named) => {
        if (named.kind === "result") return tells(named, reply, titles);
        if (!ambiguous) return mentions(named, reply);
        return reply.split(/\n+/).some((line) => mentions(named, line) && quotes(stored, line)
            && !rivals.some((one) => one.detail?.length >= stored.detail.length && quotes(one, line)))
          || answer.split(/\n+/).some((line) => mentions(named, line) && !rivals.some((one) => quotes(one, line)));
      };
      if (reply && ([stored, item].some(told) || answeredWith(item, replies, wordsOf))) await settle(item);
      // Other work goes on, so the wrap-up at the end covers it.
      else if (item.kind === "result" && await (waits ??= news?.waits(coordinatorID))) continue;
      else if (fresh(item, messages)) continue;
      // A task that is working again replaces this with its next report.
      else if (["result", "failed"].includes(item.kind) && shared.running.has(item.taskID)) continue;
      else if (check && !ambiguous && reply && thorough && (await check(item, reply))) await settle(item);
      else left.push({ item, task, earlier });
    }
    return { left, siblings, canLinkWorking: !!siblings && siblings.length < 200 && !page.cursor?.next
      && !all.some(({ kind }) => kind === "needs_you") };
  }

  /** A long turn can be compacted before it ends, which hides earlier replies. Settle what they covered first. */
  async function settleSaid(coordinatorID) {
    const items = await open((item) => item.coordinatorID === coordinatorID && !item.told);
    if (items.length) await locked(() => untold(coordinatorID, false));
  }

  // An approval for another task may hold a batch indefinitely. Surface only the current, verified
  // result on its native return; do not wake a conversation, mark it delivered, or open another card.
  async function resultOnReturn(sessionID, messages, input, alreadyShown) {
    if (!news) return;
    const reports = returnedInputs(messages, input).filter((report) => isReport(report)
      && report.metadata.state === "completed" && !alreadyShown.has(report.id));
    if (!reports.length) return;
    const all = await open((item) => item.coordinatorID === sessionID);
    const blocked = new Set(all.filter((item) => item.kind === "needs_you" && item.taskID !== sessionID && asked(item)).map(({ taskID }) => taskID));
    if (!blocked.size) return;
    const results = [], ids = new Set();
    for (const report of reports) {
      const childID = report.metadata.childID;
      if (ids.has(report.id) || (blocked.size === 1 && blocked.has(childID)) || backgroundActive(childID)) continue;
      const item = all.find((one) => one.taskID === childID && one.kind === "result" && !one.told
        && reportIndex(one, messages) === messages.indexOf(report));
      const body = reportText(report);
      if (!item || !body || onlyWaits(body)) continue;
      const task = await get(childID);
      if (task?.parentID !== sessionID || task.outcome !== "succeeded" || !task.time?.idle || (task.time.busy ?? 0) > task.time.idle) continue;
      ids.add(report.id);
      results.push({ ...current(item, task), detail: brief(body) });
    }
    if (results.length) return { text: reminder(results), metadata: { source: "unbound-result-return", reports: [...ids] } };
  }

  async function remind(coordinatorID, idle = false, background = []) {
    const { left: untoldEntries, siblings, canLinkWorking } = await untold(coordinatorID);
    const left = [];
    for (const entry of untoldEntries) {
      const { item } = entry;
      // The coordinator has acted on the reminder. Its wording may differ, or it had nothing new to say.
      if (["result", "stalled"].includes(item.kind) && item.reminders >= REMINDERS[item.kind]) await settle(item);
      else left.push(entry);
    }
    // The worker has moved on from an earlier failure, so it is asked about once and never sent to the phone.
    const due = left.filter(({ item, earlier }) => item.reminders < (earlier ? 1 : REMINDERS[item.kind]));
    for (const { item } of due) await save({ ...item, reminders: item.reminders + 1, remindedAt: Date.now(), askedAt: Date.now(), woken: true, lost: false, push: false });
    if (due.length) {
      shared.noted.set(coordinatorID, due.map(({ item }) => item.id).join());
      const repeat = idle && (await get(coordinatorID))?.outcome === "failed";
      const references = due.map(({ item, task }) => {
        let section;
        if (task && task.id === item.taskID && item.taskTitle && item.boot === shared.boot) {
          const job = background.some((job) => (job.kind === "subagent" && job.childSessionID === task.id)
            || (job.kind === "shell" && job.sessionID === task.id));
          if (item.kind === "needs_you" && asked(item)) section = "needs";
          if (item.kind === "result") {
            if (job && canLinkWorking && siblings.some((one) => one.id === task.id && one.parentID === coordinatorID && !one.time?.archived)) section = "working";
            else if (!job && task.outcome === "succeeded" && task.time?.idle > 0
              && (task.time.busy ?? 0) <= task.time.idle && !backgroundActive(task.id)) section = "done";
          }
        }
        return taskReference(task, coordinatorID, section);
      });
      const links = taskLinks([...references, ...(siblings ?? []).map((task) => taskReference(task, coordinatorID))]);
      const text = reminder(due.map(({ item, earlier }, i) => ({ ...item,
        ...(item.taskTitle && references[i] ? { title: references[i].titleAtReport } : {}),
        kind: earlier ? "earlier" : item.taskTitle && references[i]?.section === "working" ? "working" : item.kind })));
      const metadata = { source: "unbound-updates", ...links, ...(repeat ? { [REPEAT]: true } : {}) };
      if (due.some(({ item }) => item.kind !== "needs_you")) metadata[LEDGER_RETURN] = true;
      await ctx.session.synthetic({ sessionID: coordinatorID, text, metadata });
      return true;
    }
    // The coordinator was reminded and still said nothing.
    await push(coordinatorID, left.filter(({ earlier }) => !earlier).map(({ item }) => item));
  }

  /** Reaches the owner directly, once for each update that can't wait. */
  async function push(coordinatorID, left) {
    const urgent = left.filter((item) => ["needs_you", "failed"].includes(item.kind) && !item.pushed);
    if (!urgent.length) return;
    const hold = await quiet();
    if (hold) {
      for (const item of urgent) {
        const next = { ...item, push: true, lost: false };
        await save(next);
        later(next, hold + settings.graceSeconds[item.kind] * 1000);
      }
      return;
    }
    for (const item of urgent) {
      await ctx.experimental.push.send({
        id: `unbound-${item.id}`, sessionID: coordinatorID, title: item.title, attention: true,
        body: item.kind === "needs_you" ? `Needs you${item.detail ? `: ${item.detail}` : ""}` : "Failed",
      });
      await save({ ...item, pushed: true, push: false, lost: false });
    }
  }

  /** Gives reminders again that a failed turn swallowed, each time a little later. */
  async function again(coordinatorID, since = 0, schedule = true) {
    const lost = await open((item) => item.coordinatorID === coordinatorID && !item.told && !item.lost && !item.pushed && !item.push && item.remindedAt > since);
    const given = [];
    for (const item of lost) {
      const losses = (item.losses ?? 0) + 1;
      if (losses > RETRIES) given.push(item);
      else {
        const delay = settings.graceSeconds[item.kind] * 1000 * 2 ** losses;
        const next = { ...item, losses, lost: true, reminders: Math.max(0, item.reminders - 1), retryAt: Date.now() + delay };
        await save(next);
        if (schedule) later(next, delay);
      }
    }
    await push(coordinatorID, given);
  }

  /** Whether a request can still be answered. OpenCode keeps its cards in memory, so a restart takes them and no event says so. */
  const asked = (item) => item.kind !== "needs_you" || !item.boot || item.boot === shared.boot || !/^(per|frm)_/.test(item.id);

  /** The requests that still have a card. A task that lost its card and isn't working needs a look instead. */
  async function stillAsked(items) {
    const found = [];
    for (const item of items) {
      if (asked(item)) found.push(item);
      else if (item.taskID !== item.coordinatorID && shared.running.has(item.taskID)) await drop(item.id);
      else {
        const next = {
          id: item.id, coordinatorID: item.coordinatorID, taskID: item.taskID, title: item.title,
          ...(item.taskTitle !== undefined ? { taskTitle: item.taskTitle } : {}),
          kind: "stalled", detail: "its question to the owner was lost when the server restarted",
          at: Date.now(), told: false, reminders: 0, boot: shared.boot,
        };
        await save(next);
        found.push(next);
      }
    }
    return found;
  }

  /** Keeps the task's latest summary in its metadata, so a list of tasks can show it without loading every chat. */
  async function summarize({ id }) {
    const reply = (await ctx.session.context({ sessionID: id })).filter((message) => message.type === "assistant").map(textOf).findLast(Boolean);
    const text = firstSentence(reply ?? ""), task = await get(id);
    if (text && task && task.metadata?.[SUMMARY]?.text !== text) await ctx.session.update({ sessionID: id, metadata: { ...task.metadata, [SUMMARY]: { text, at: Date.now() } } });
  }

  /** The app's markers apply to this idle end only. */
  const settled = ({ metadata, time }) => metadata?.[RESOLVED] >= time.idle || metadata?.[KEPT] >= time.idle
    || metadata?.[UNREAD] >= time.idle || metadata?.[DONE_MARK] >= time.idle;

  // A settings save replaces locations independently. The new package can activate
  // before it has a listener, while an older package still holds its scan promise.
  const settlementState = shared.settlementVersions.get(pkg.version) ?? {};
  shared.settlementVersions.set(pkg.version, settlementState);
  const settlement = settings.settlementPage && settings.acknowledgeTask && setupTaskSettlement(ctx, {
    page: settings.settlementPage, acknowledgeTask: settings.acknowledgeTask, state: settlementState, quietLines: settings.quietLines === true,
    onSettled: async (task) => {
      // Only the old ordinary result is consumed; cards, failed runs and findings stay separate.
      const pending = await ctx.storage.get(PREFIX + `end:${task.id}`);
      const current = await get(task.id);
      if (pending?.kind === "result" && current?.time?.idle === task.time.idle
          && (current.time.busy ?? 0) <= task.time.idle) await settle(pending);
    },
  });

  /** Gives a conversation that stops with loose ends one chance to finish. Returns whether it goes on. */
  async function finishing({ sessionID }, background) {
    if (!settings.finish) return false;
    const task = await get(sessionID);
    if (!task || settings.ignoreAgents.some((name) => String(task.agent ?? "").startsWith(name))) return false;
    if (task.parentID && background.length) return false;
    const messages = await ctx.session.context({ sessionID });
    const steps = await settings.finish.steps(sessionID, openSteps(messages));
    if (task.parentID) return settings.finish.worker({ task, parent: await get(task.parentID), messages, steps });
    if (await settings.paused?.(sessionID).catch(() => false)) return false;
    const { cards, moves } = await waitingOnCards(sessionID);
    const moving = background.some(moves) || await hasChild(ctx, sessionID,
      (child) => (workerRunning(child) || backgroundActive(child.id)) && moves({ sessionID: child.id }));
    // A checklist is plain text and doesn't say what a step waits for, so it stands still while something moves. Beside an
    // open card, only what nobody has begun can go on. The plan knows, so there each step stands on its own.
    const begun = moving || cards.length ? todosOf(messages).filter(({ status }) => status === "in_progress").map(({ content }) => content) : [];
    const free = (step) => !begun.includes(step);
    const checklist = moving ? [] : steps.filter(free);
    const next = (await settings.ledger?.next(sessionID, !moving).catch(ledgerFailed) ?? []).filter(({ text }) => free(text));
    // Looking at the ledger or writing the same list again is no progress, so it doesn't ask for the note again.
    let listed = -1, list;
    messages.forEach((message, index) => {
      for (const part of toolCalls([message], "todowrite")) if (part.state?.status === "completed" && list !== (list = JSON.stringify(part.state.input?.todos))) listed = index;
    });
    // What a reply says about an open card is about that card alone.
    const reply = (withoutChecks(messages).filter((message) => message.type === "assistant").map(textOf).findLast(Boolean) ?? "")
      .split(/\n+/).filter((text) => !cards.some((card) => card.taskID !== sessionID && mentions(card, text))).join("\n");
    const scoped = checklist.length ? checklistWaits(reply, checklist) : undefined;
    // "Shall I go ahead?" may mean any step. A question the ledger keeps, or one that names its step, holds only that.
    const lines = reply.split(/\n+|(?<=[.!?])\s+/).filter(asksOrWaits);
    let ready = next.filter(({ text }) => !lines.some((line) => names(text, line)));
    if (ready.length === next.length && ENDS_ASKING.test(reply.slice(-600)) && !(await settings.ledger?.asks(sessionID).catch(() => false))) ready = [];
    return settings.finish.coordinator({ sessionID, messages, steps: checklist, ready, listed, waits: !scoped && asksOrWaits(reply),
      told: (step) => scoped?.has(step) || heldOver(step, messages) });
  }
  /** What the owner said for good and a main conversation didn't save. */
  async function saving(sessionID) {
    if (!settings.saved) return;
    const session = await get(sessionID);
    if (!session || session.parentID || settings.ignoreAgents.some((name) => String(session.agent ?? "").startsWith(name))) return;
    return settings.saved({ messages: await ctx.session.context({ sessionID }) });
  }

  const quiet = async () => (await settings.quiet?.().catch(() => 0)) ?? 0;

  function later(item, delay = settings.graceSeconds[item.kind] * 1000) {
    const timer = setTimeout(() => {
      timers.delete(timer);
      quietly(locked(async () => {
        const current = await ctx.storage.get(PREFIX + item.id);
        // Another copy of the plugin, or the end of a turn, may have reminded the coordinator already.
        if (!current || current.at !== item.at || (current.losses ?? 0) !== (item.losses ?? 0) || (asked(current) && (current.told || (!current.lost && !current.push && (current.woken || current.reminders))))) return;
        // A running coordinator is checked when it stops. Look again later in case it is interrupted instead.
        if (shared.running.has(item.coordinatorID)) return later(current);
        // Proactive's morning brief may cover this first. Look again once quiet hours are over.
        const hold = await quiet();
        if (hold) return later(current, hold + settings.graceSeconds[item.kind] * 1000);
        if (!current.push && await settings.paused?.(item.coordinatorID).catch(() => false)) return later(current);
        const [still] = await stillAsked([current]);
        if (!still) return;
        // A task that is working again reports by itself.
        if (["result", "failed"].includes(still.kind) && shared.running.has(still.taskID)) return;
        if (still.push) return push(item.coordinatorID, [still]);
        await remind(item.coordinatorID, true);
      }));
    }, delay);
    timer.unref?.();
    timers.add(timer);
  }

  async function add(sessionID, kind, id, detail, at = Date.now(), terminalID) {
    const family = await lineage(sessionID);
    if (!family || (kind !== "needs_you" && !family.direct)) return;
    if (settings.ignoreAgents.some((name) => String(family.task.agent ?? "").startsWith(name))) return;
    const known = await ctx.storage.get(PREFIX + id);
    // The same turn can't fail twice.
    if (known && terminalID) return;
    const title = brief(family.task.title || "Untitled task", 80);
    const item = known?.kind === kind && at - known.at < 2000 ? known : {
      id, coordinatorID: family.root.id, taskID: sessionID, title, taskTitle: title, kind,
      detail: brief(detail), at, told: false, reminders: 0, boot: shared.boot, ...(terminalID ? { terminalID } : {}),
    };
    if (item !== known) await save(item);
    later(item);
  }

  async function failed(sessionID, terminalID, detail, at = Date.now()) {
    if (!terminalID) return add(sessionID, "failed", `end:${sessionID}`, detail, at);
    if (oldFailure(at)) return;
    await add(sessionID, "failed", failureID(sessionID, terminalID), detail, at, terminalID);
    // A task that runs into the same error again is one piece of news.
    for (const old of await open((item) => item.taskID === sessionID && item.terminalID && item.terminalID !== terminalID
      && item.at <= at && item.detail === brief(detail))) await drop(old.id);
  }

  /** Adds a failure that no event brought here, from OpenCode's own record of the turn. */
  async function recoverFailure(task) {
    if (!task?.parentID || task.outcome !== "failed" || !task.time?.idle || oldFailure(task.time.idle) || task.time.idle < failuresSince
      || settings.ignoreAgents.some((name) => String(task.agent ?? "").startsWith(name))) return;
    // The task's idle time is that of the turn, or a moment later.
    if ((await open((item) => item.taskID === task.id && item.terminalID && Math.abs(item.at - task.time.idle) < 2000, true)).length) return;
    const messages = await ctx.session.context({ sessionID: task.id }).catch(() => []);
    const terminal = messages.findLast(({ type }) => type === "idle");
    if (terminal?.outcome === "failed" && typeof terminal.id === "string" && terminal.id.startsWith("msg_")
      && Number.isFinite(terminal.time?.created)) {
      await failed(task.id, terminal.id, terminal.error?.message, terminal.time.created);
    }
  }

  async function recoverFailures(coordinatorID) {
    const { data = [] } = await ctx.session.list({ parentID: coordinatorID, archived: false, limit: 200 }).catch(() => ({}));
    for (const task of data) if (task.parentID === coordinatorID) await recoverFailure(task);
  }

  /** Adds something another plugin found that no event reports. Does nothing when the key is already listed. */
  async function find({ sessionID, kind, key, note, title }) {
    if (await ctx.storage.get(PREFIX + key)) return false;
    const task = await get(sessionID);
    const family = (await lineage(sessionID)) ?? (task && !task.parentID && { task, root: task });
    if (!family) return false;
    for (const old of await open((item) => item.kind === "stalled" && item.told && Date.now() - item.at > KEEP_DAYS * 86_400_000)) await drop(old.id);
    const item = {
      id: key, coordinatorID: family.root.id, taskID: sessionID, title: brief(title || family.task.title || "Untitled task", 80), kind,
      detail: brief(note), at: Date.now(), told: false, reminders: 0, boot: shared.boot,
    };
    await save(item);
    later(item);
    return true;
  }

  const clearTask = async (taskID, kinds) => {
    for (const item of await open((item) => item.taskID === taskID && kinds.includes(item.kind))) await drop(item.id);
  };

  async function handle(event) {
    const { type, data, id, created } = event;
    const { sessionID } = data;
    switch (type) {
      case "session.inbox.enqueued": {
        const metadata = data.item?.payload?.metadata;
        if (settlement && data.item?.type === "synthetic" && metadata?.source === "subagent"
            && metadata.state === "completed" && typeof metadata.childID === "string") {
          const childID = metadata.childID;
          void quietly((async () => {
            const child = await get(childID);
            if (child) await settlement.note(child);
          })());
        }
        return;
      }
      case "permission.asked": return add(sessionID, "needs_you", data.id, `wants permission for ${data.action} ${data.resources.join(", ")}`);
      case "form.created": {
        const { form } = data;
        const field = form.fields?.[0];
        return add(form.sessionID, "needs_you", form.id, `asks ${field?.description || field?.title || form.title || "a question"}`);
      }
      case "permission.replied":
      case "form.replied":
      case "form.cancelled": {
        await drop(data.requestID ?? data.id);
        if (settlement) void quietly(settlement.cardAnswered(sessionID));
        return;
      }
      case "session.execution.started":
        shared.running.add(sessionID);
        shared.busy.delete(sessionID);
        // A worker that is moving again is no longer left unfinished, and its old ending belongs to the turn before. A coordinator starts just to read the reminder.
        const task = await get(sessionID), parent = task?.parentID && await get(task.parentID);
        if (parent && !parent.parentID) {
          await quietly(recoverFailure(task));
          await news?.started(task);
        }
        for (const item of await open((item) => item.taskID === sessionID && item.coordinatorID !== sessionID && (["result", "failed"].includes(item.kind) || (item.kind === "stalled" && !item.told)))) {
          if (!item.terminalID) await drop(item.id);
          // The phone alert told the owner. One that quiet hours still hold is out of date now.
          else if (item.pushed) await settle(item);
          else if (item.push) await save({ ...item, push: false });
        }
        return;
      case "session.deleted":
        shared.running.delete(sessionID);
        shared.busy.delete(sessionID);
        shared.noted.delete(sessionID);
        settlement?.forget(sessionID);
        await news?.drop(sessionID);
        await settings.finish?.forget?.(sessionID);
        for (const item of await open((item) => item.taskID === sessionID || item.coordinatorID === sessionID, true)) await drop(item.id);
        return;
    }
    shared.running.delete(sessionID);
    const task = await get(sessionID);
    if (!task) return;
    const succeeded = type === "session.execution.succeeded";
    const scheduled = succeeded && sessionID.startsWith("ses_aut_");
    if (settlement && succeeded && created === task.time?.idle) {
      // Clearing must never hold up alerts or the events behind them.
      void quietly(settlement.succeeded(task));
      if (scheduled) void quietly(settlement.checkScheduled(task));
      else void quietly(settlement.note(task));
    }
    if (!task.parentID) {
      if (succeeded) {
        for (const item of await open((item) => item.coordinatorID === sessionID && !item.told && item.remindedAt)) await save({ ...item, remindedAt: 0 });
      } else if (type === "session.execution.failed" || data.reason === "inactivity" || (type === "session.execution.interrupted" && await settings.paused?.(sessionID).catch(() => false))) {
        await again(sessionID);
      }
      return;
    }
    // A server shutdown leaves open cards in storage so the next start reports them as lost.
    if (type === "session.execution.interrupted" && data.reason === "shutdown") return;
    // A stopped task can no longer receive the answer it was waiting for. A script it left running still can.
    if (type !== "session.execution.succeeded" || !shared.busy.has(sessionID)) await clearTask(sessionID, ["needs_you"]);
    if (type === "session.execution.failed") {
      // Stock derives the terminal message ID from the durable event ID.
      const terminalID = typeof id === "string" && id.startsWith("evt_") ? id.replace(/^evt_/, "msg_") : undefined;
      return failed(sessionID, terminalID, data.error?.message, Number.isFinite(created) ? created : undefined);
    }
    if (type === "session.execution.interrupted") {
      if (data.reason === "inactivity") return add(sessionID, "failed", `end:${sessionID}`, "stopped responding");
      // Preserve the original explicit Stop marker. This is not an automatic acknowledgement.
      if (data.reason !== "user") return;
      const root = (await lineage(sessionID))?.root;
      if (!(await settings.paused?.(root?.id).catch(() => false))) {
        const current = await get(sessionID);
        const idle = current?.time?.idle;
        if (idle && !settled(current)) await ctx.session.update({ sessionID, metadata: { ...current.metadata, [RESOLVED]: idle } });
      }
      return;
    }
    await quietly(summarize(task));
    // Native automation children report to no one; leave a nonquiet or uncertain one open without
    // creating a synthetic ordinary result that would wake its coordinator.
    if (scheduled) return;
    // It wakes again when what it started ends, and OpenCode sends its finished report then.
    if (shared.busy.has(sessionID)) return;
    // A worker's own helper reports to that worker, never to the owner.
    if ((await get(task.parentID))?.parentID) return;
    return add(sessionID, "result", `end:${sessionID}`);
  }

  // Two copies get the same events. The first one handles an event, and marks it only once that worked.
  const once = async (event) => {
    if (event.id && shared.events.has(event.id)) {
      // This copy only waits along, in case the other folder closes before the reminder is due.
      const task = event.data.sessionID ?? event.data.form?.sessionID;
      for (const item of await open((item) => item.taskID === task && !item.lost && !item.remindedAt)) later(item);
      return;
    }
    await handle(event);
    const ended = ["session.execution.succeeded", "session.execution.failed", "session.execution.interrupted"].includes(event.type);
    if (ended && settlement) void quietly(settlement.wake(event.data.sessionID));
    if (!event.id) return;
    shared.events.add(event.id);
    if (shared.events.size > MAX_EVENTS) shared.events.delete(shared.events.values().next().value);
  };

  // Reminders wait in the copies that listen, so the one that takes over has to set them again.
  const waitAlong = async () => {
    for (const item of await open((item) => !item.told && (item.lost || item.push || !(item.woken || item.reminders)))) {
      later(item, item.lost && item.retryAt ? Math.max(0, item.retryAt - Date.now()) : undefined);
    }
  };
  const listener = listen(ctx, "updates", EVENTS, (event) => quietly(locked(() => once(event))), () => {
    void quietly(locked(waitAlong));
    if (settlement) void quietly(settlement.catchUp({ afterTakeover: true }));
  });

  // OpenCode announces every failed turn. One that only repeats a reminder after a failure would announce it again.
  await ctx.experimental.push.hook("send", (event) =>
    quietly((async () => {
      if (event.type !== "turn" || event.data?.outcome !== "failed") return;
      const messages = await ctx.session.context({ sessionID: event.sessionID });
      const cause = messages.findLast(({ type, metadata }) => type === "user" || metadata?.[REPEAT] || (type === "synthetic" && STARTS.includes(metadata?.source)));
      if (cause?.metadata?.[REPEAT]) event.skip = true;
    })()));

  await ctx.session.hook("experimental.idle", async (event) => {
    const owner = await get(event.sessionID), child = owner?.parentID;
    await quietly((async () => {
      const background = await working(event);
      if (background.length) shared.busy.add(event.sessionID);
      else shared.busy.delete(event.sessionID);
      await locked(async () => {
        if (owner && !child) await quietly(recoverFailures(event.sessionID));
        if (!child && news) {
          const sent = await quietly((async () => {
            const covered = await news.stopped(event.sessionID);
            for (const item of await open((item) => item.coordinatorID === event.sessionID && item.kind === "result" && covered.includes(item.taskID))) await settle(item);
            if (await news.answered(event.sessionID)) return true;
            const next = await news.step(event.sessionID, false, true);
            if (!next) return false;
            await ctx.session.synthetic({ sessionID: event.sessionID, ...next });
            return true;
          })());
          if (sent) return;
        }
        if (!child && await quietly(remind(event.sessionID, false, background))) return;
        // Once it opens, a card stops the conversation, so it comes after what can go on without it.
        const card = async () => !(background.length && background.some((await waitingOnCards(event.sessionID)).moves)) && await settings.heldCard?.(event.sessionID);
        const opens = () => card().catch((error) => void console.error("unbound overview:", error?.message ?? error));
        const ready = !child && (await settings.ledger?.next(event.sessionID).catch(ledgerFailed))?.length;
        if (!child && !ready && await opens()) return;
        // Something wrong with this check must not keep an update from the owner.
        if (await finishing(event, background).catch((error) => void console.error("unbound finish:", error?.message ?? error))) return;
        if (child || (ready && await opens())) return;
        await settings.ledger?.stop(event.sessionID).catch((error) => void console.error("unbound ledger:", error?.message ?? error));
      });
    })());
  });

  // Stock can admit the return after the first step hook. If so, add the same note here, to this request only.
  const shownReturns = (messages) => new Set(messages.flatMap(({ metadata }) =>
    metadata?.source === "unbound-result-return" && Array.isArray(metadata.reports) ? metadata.reports : []));
  await ctx.session.hook("context", (event) => quietly((async () => {
    if (!news) return;
    const projected = event.messages?.filter(({ id, metadata }) => id && metadata?.source === "subagent");
    if (!projected?.length) return;
    const native = new Set(projected.map(({ id }) => id));
    const messages = await ctx.session.context({ sessionID: event.sessionID });
    const admitted = new Set(event.messages.map(({ id }) => id).filter(Boolean));
    const note = await resultOnReturn(event.sessionID, messages, (message) =>
      (isReport(message) && message.metadata.state === "completed" ? native : admitted).has(message.id), shownReturns(event.messages));
    const text = note?.text;
    if (!text || event.system.some((part) => part.text === text)
      || event.messages.some(({ content }) => Array.isArray(content) && content.some((part) => part.text === text))) return;
    event.system.push({ type: "text", text });
    const copied = event.options?.claudeCodeInstructions;
    if (typeof copied === "string" && !copied.includes(text)) event.options.claudeCodeInstructions = [copied, text].join("\n\n");
  })()));

  // The owner may be answering something that is still open, or talking about something else.
  await ctx.session.hook("experimental.step", (event) =>
    quietly((async () => {
      // Reuse the pending-card read for both note paths; an unreadable or unscoped card cannot certify working.
      const coordinator = news && !(await get(event.sessionID))?.parentID;
      const { requests, due } = await locked(async () => {
        const requests = event.first && await quietly(open((item) => item.coordinatorID === event.sessionID && item.kind === "needs_you"));
        const activity = requests && { running: shared.running, blocked: new Set(requests.map(({ taskID }) => taskID)) };
        const due = coordinator && await news.step(event.sessionID, event.first, false, activity)
          .catch((error) => void console.error("unbound news:", error?.message ?? error));
        return { requests, due };
      });
      if (due) event.messages.push(due);
      const earlier = news && !(await get(event.sessionID))?.parentID && await news.earlier(event.sessionID).catch((error) => void console.error("unbound news:", error?.message ?? error));
      if (earlier && !event.messages.some(({ text }) => text === earlier.text)) event.messages.push(earlier);
      if (!event.first) return settleSaid(event.sessionID);
      const unsaved = await saving(event.sessionID).catch((error) => void console.error("unbound notes:", error?.message ?? error));
      // One copy of the plugin runs per folder, and each sees this step.
      if (unsaved && !event.messages.some(({ text }) => text === unsaved.text)) event.messages.push(unsaved);
      const kept = await settings.ledger?.start(event.sessionID).catch((error) => void console.error("unbound ledger:", error?.message ?? error));
      if (kept && !event.messages.some(({ metadata }) => metadata?.source === kept.metadata.source)) event.messages.push(kept);
      const messages = await ctx.session.context({ sessionID: event.sessionID }).catch(() => []);
      const owed = owes(messages);
      if (owed && !event.messages.some(({ text }) => text === owed.text)) event.messages.push(owed);
      if (!requests) return;
      if (requests.length) {
        const note = await resultOnReturn(event.sessionID, messages, () => true, shownReturns(event.messages));
        if (note && !event.messages.some((part) => part.text === note.text)) event.messages.push(note);
      }
      const items = (await stillAsked(requests)).filter((item) => item.kind === "needs_you");
      const key = items.map((item) => item.id).join();
      if (!key || shared.noted.get(event.sessionID) === key) return;
      shared.noted.set(event.sessionID, key);
      event.messages.push({ text: waiting(items), metadata: { source: "unbound-updates" } });
    })()));

  // A turn that was to pass something on may have ended with the server.
  await locked(async () => {
    await quietly((async () => {
      const since = await ctx.storage.get(FAILURES_SINCE) ?? Date.now();
      await ctx.storage.set(FAILURES_SINCE, since);
      failuresSince = since;
    })());
    if (booted) {
      await stillAsked(await open((item) => !asked(item)));
      const items = await open((item) => !item.told);
      for (const id of new Set(items.map((item) => item.coordinatorID))) {
        if (shared.running.has(id)) continue;
        const { outcome, time } = (await get(id)) ?? {};
        // A server that was killed leaves the outcome of the turn before.
        if (outcome !== "succeeded" || items.some((item) => item.coordinatorID === id && item.remindedAt > (time?.idle ?? 0))) {
          await again(id, outcome === "succeeded" ? (time?.idle ?? 0) : 0, false);
        }
      }
    }
    if (listener.listening) await waitAlong();
  });

  if (settlement) void quietly(settlement.catchUp({ afterTakeover: listener.first }));

  return {
    open: () => open(),
    add: (finding) => locked(() => find(finding)),
    reviewedTaskReady: async (task) => {
      if (!reviewable(task) || shared.running.has(task.id)) return false;
      const family = await lineage(task.id);
      if (!family) return false;
      const [context, requests] = await Promise.all([
        ctx.session.context({ sessionID: task.id }),
        open((item) => item.coordinatorID === family.root.id && item.kind === "needs_you"),
      ]);
      const end = context.findLast(({ type }) => type === "idle");
      return end?.outcome === "succeeded" && end.time?.created === task.time.idle
        && !(await busyTasks(requests.map(({ taskID }) => ({ sessionID: taskID })))).has(task.id)
        && !openSteps(context).length && !(await settings.finish?.steps(task.id, []))?.length;
    },
    markTold: (ids) => locked(async () => {
      for (const item of await open((item) => ids.includes(item.id))) await settle(item);
    }),
    stop() {
      listener.stop();
      for (const timer of timers) clearTimeout(timer);
      settlement?.stop();
    },
  };
}
