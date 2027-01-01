// Keeps what the owner wants, and the work for it, until it is done. OpenCode's checklist holds the steps at hand, and each
// new one replaces the last. Tasks end when their chat does. This outlasts both: it is in OpenCode's plugin storage, so a
// compaction, a new conversation or a restart leaves it as it was.
//
// Each project folder has its main ledger, always open, with the goals and the owner's requests, and one more ledger for
// each larger piece of work, with its plan (see plan.mjs). What is over moves to an archive and is never deleted.

import { createHash, randomBytes } from "node:crypto";
import { existsSync } from "node:fs";
import { KINDS, OVER, STEP_STATES, ahead, brief, dateOf, day, noted, planned, planText, ready, shaken } from "./plan.mjs";
import { KEY, asking } from "./amend.mjs";
import { fromOwner, isAnswer } from "./reactions.mjs";
import { view } from "./view.mjs";
import { workerCutOff, workerRunning } from "./workers.mjs";

export const SOURCE = "unbound-ledger";
export const TOOL = "ledger";
export const RETURN = "unbound.ledgerReturn";
const REQUEST_STATES = ["open", "waiting", "promised", "parked", "done", "dropped"];
const MEANING = { open: "to do", waiting: "waits for the owner", promised: "you promised it", parked: "an idea for later" };
const SHOWN = 40, SEEN_DAYS = 60, DAY = 86_400_000;
// The list comes back whenever it changed, so plans get only this many characters of it. The tool shows them whole.
const PLANS = 4000;
// What nothing can be finished on. The model may still be wrong, but not by its own account.
const UNFINISHED = /\b(drafts?|unmerged|not (yet |been )?(merged|installed|released|live|tested|finished|done)|(is|are|still|now) (running|pending|waiting|in progress)|(is|are) (ready|open) for (review|merging))\b/i;

/** Without empty fields, which OpenCode accepts neither in storage nor in an answer. */
const plain = (value) => JSON.parse(JSON.stringify(value));
const textOf = (message) => (message.type === "assistant" ? message.content ?? [] : []).filter((part) => part.type === "text").map((part) => part.text).join("\n").trim();
const calls = (message) => (message.type === "assistant" ? message.content ?? [] : []).filter((part) => part.type === "tool" && part.state?.status === "completed");
// Tests play weeks in minutes.
const clock = () => Date.now() + (Number(process.env.UNBOUND_LEDGER_DAYS) || 0) * DAY;

/** A project is its folder. A name can change, and OpenCode gives folders without Git one project ID between them. */
const folderKey = (directory) => createHash("sha256").update(directory).digest("hex").slice(0, 16);

export const requestLine = (item) => `- ${item.id} [${MEANING[item.state] ?? item.state}] ${item.text}${item.state === "waiting" ? `. Needs: ${item.ask} (since ${day(item.at)})` : ` (${day(item.asked)})`}${item.due ? `, due ${item.due}` : ""}${item.ledger ? `, in ${item.ledger}` : ""}${item.task ? `, task ${item.task}${item.ended ? ` ${item.ended}, not checked yet` : ""}` : ""}${item.proof ? `: ${item.proof}` : ""}`;
const ledgerLine = (item) => `- ${item.id} [${item.state === "open" ? "open" : `archived, ${item.state}`}] ${item.text}${item.due ? `, due ${item.due}` : ""}${item.goals?.length ? `, for goal ${item.goals.join(", ")}` : ""}${item.review ? `. Look at its open steps again, ${item.review}` : ""}${item.proof ? `. Outcome: ${item.proof}` : ""}`;
export const itemText = (item, how) => (item.kind === "ledger" ? [ledgerLine(item), planText(item, how)].filter(Boolean).join("\n") : requestLine(item));

const order = (items) => items.sort((a, b) => REQUEST_STATES.indexOf(a.state) - REQUEST_STATES.indexOf(b.state) || a.asked - b.asked || a.id.localeCompare(b.id));
const isLedger = (item) => item.kind === "ledger";
const HORIZON = { long: "Long term", short: "Now" };

/** The goals, the open ledgers and the unfinished requests as text, or undefined when there are none. */
export function listText(items, goals = [], how = "short") {
  const unfinished = order(items.filter((item) => !OVER.has(item.state))), parts = [];
  const wanted = goals.filter((goal) => goal.state === "open");
  if (wanted.length) parts.push(`Goals:\n${Object.keys(HORIZON).flatMap((horizon) => wanted.filter((goal) => goal.horizon === horizon).map((goal) => `- ${goal.goal}. ${HORIZON[horizon]}: ${goal.text}${goal.due ? `, due ${goal.due}` : ""}`)).join("\n")}`);
  let room = how === "short" ? PLANS : Infinity;
  const ledgers = unfinished.filter(isLedger).map((item) => {
    const text = itemText(item, how);
    return (room -= text.length) >= 0 ? text : `${ledgerLine(item)}. Read its plan with \`read\``;
  });
  if (ledgers.length) parts.push(`Ledgers:\n${ledgers.join("\n")}`);
  const requests = unfinished.filter((item) => !isLedger(item));
  if (requests.length) parts.push(`The owner's requests:\n${requests.slice(0, how === "short" ? SHOWN : Infinity).map(requestLine).join("\n")}${how === "short" && requests.length > SHOWN ? `\n- and ${requests.length - SHOWN} more: call \`${TOOL}\` without anything to read them` : ""}`);
  return parts.length ? parts.join("\n\n") : undefined;
}
const ENTRY = `This project's ledgers, as you keep them with the \`${TOOL}\` tool, from this and earlier conversations. Look here before you start anything new. The owner can see them in the app, so don't recite them.`;
const UNAVAILABLE = "The current project ledger is unavailable for this return. Do not use older ledger snapshots to choose work; recheck the ledger first. The worker's report is unchanged.";

const returnInput = ({ metadata: meta } = {}) =>
  (meta?.source === "subagent" && typeof meta.childID === "string" && ["completed", "error", "cancelled"].includes(meta.state))
  || (meta?.source === "codemode" && meta.state === "cancelled")
  || (meta?.source === "unbound-updates" && meta[RETURN] === true);
const OTHER_INPUTS = new Set(["automation", "goal", "shell", "codemode", "generate_image", "generate_video",
  "unbound-reaction", "unbound-finish", "unbound-unheard", "unbound-updates", "unbound-look-ahead"]);

/** The native returns since the last completed turn, in admitted order. */
export function returnedInputs(messages, admits = () => true) {
  const returns = [];
  for (let index = messages.length - 1; index >= 0; index--) {
    const message = messages[index];
    if (message.type === "idle" || message.type === "location-switched"
      || (message.type === "assistant" && message.finish && message.finish !== "tool-calls")
      || (message.type === "synthetic" && message.metadata?.check === true)) break;
    if (message.type === "synthetic" && returnInput(message)) {
      if (message.id && admits(message)) returns.push(message);
    } else if ((message.type === "user" || (message.type === "synthetic" && OTHER_INPUTS.has(message.metadata?.source)))
      && !admits(message)) break; // A newer input not in this request cannot reopen an older return.
  }
  return returns.reverse();
}

// OpenCode rebuilds the model request from history every step. Keep a change where it was
// first shown, including on retries and summaries. Moving it into system (or removing a
// previous update) invalidates Claude's entire prefix and forks its saved conversation.
const SNAPSHOT = "unbound.ledgerSnapshot";
const REMOVED = `The context under "${SOURCE}" no longer applies. Disregard it.`;
const snapshotText = (value) => value
  ? `The context under "${SOURCE}" changed and supersedes the previous value:\n<context key="${SOURCE}">\n${value}\n</context>`
  : REMOVED;

// The installed format is plain text. Identify rows by stable IDs, not by their
// positions: a closed request can move the next forty rows up by one.
function ledgerRows(value) {
  if (!value?.startsWith(`${ENTRY}\n`)) return;
  const rows = new Map();
  let ledger;
  for (const line of value.slice(ENTRY.length).split("\n")) {
    if (!line || ["Goals:", "Ledgers:", "The owner's requests:"].includes(line)) continue;
    const item = /^- ([LR][a-f0-9]{6}) \[/.exec(line)?.[1];
    const goal = /^- (\d+)\. /.exec(line)?.[1];
    const step = /^  (\d+)\. \[/.exec(line)?.[1];
    const note = /^  (?:Risk|Decided) [\d-]+ \(note (\d+)[,)]/.exec(line)?.[1];
    if (item) ledger = item.startsWith("L") ? item : undefined;
    let key;
    if (item) key = item;
    else if (goal) key = `Goal ${goal}`;
    else if (line.startsWith("- and ")) key = "Other requests";
    else if (ledger && step) key = `${ledger} step ${step}`;
    else if (ledger && note) key = `${ledger} note ${note}`;
    else if (ledger && line.startsWith("  Plan:")) key = `${ledger} plan`;
    else if (ledger && line.startsWith("  Goal:")) key = `${ledger} goal`;
    else if (ledger && line.startsWith("  and ")) key = `${ledger} ${line.endsWith("more open") ? "other steps" : "other notes"}`;
    // An older or unfamiliar format is safer to replace in full.
    if (!key || rows.has(key)) return;
    // Old requests included a transient success suffix; the status belongs to the return note.
    const text = line.trimStart();
    rows.set(key, item?.startsWith("R") ? text.replace(/(, task ses_[A-Za-z0-9]+) ended, not checked yet$/, "$1") : text);
  }
  return rows;
}

const CHANGES = "Project ledger changes. Each line supersedes only the matching entry. Keep all other lines.";
function ledgerUpdate(previous, value) {
  if (previous === value) return;
  const before = ledgerRows(previous), after = ledgerRows(value);
  if (!before || !after) return snapshotText(value);
  const changes = [];
  for (const [key, line] of after) if (before.get(key) !== line)
    changes.push(line.startsWith(`- ${key} `) ? line : `${key}: ${line}`);
  const removed = [...before.keys()].filter((key) => !after.has(key));
  if (removed.length) changes.push(`No longer in the short view (check \`ledger\` before acting): ${removed.join(", ")}.`);
  if (changes.length) return [CHANGES, ...changes].join("\n");
}

function latestLedger(event, last) {
  const entry = /<context key="unbound-ledger">\n([\s\S]*?)^<\/context>$|^The context under "unbound-ledger" no longer applies\. Disregard it\.$/gm;
  let value;
  const read = (part) => {
    if (part.type !== "text") return;
    for (const match of part.text.matchAll(entry)) {
      const body = match[1]?.trimEnd();
      if (!body || body.startsWith(`${ENTRY}\n`) || body === UNAVAILABLE) value = body;
    }
  };
  event.system.forEach(read);
  for (const message of event.messages) {
    if (message.role !== "system") continue;
    const anchor = message.metadata?.[SNAPSHOT];
    for (const part of message.content) {
      // Keep only the latest comparison value off the wire. If undo removed
      // that anchor, re-establish a full baseline rather than guess.
      if (anchor && part.text?.startsWith(CHANGES)) value = last?.anchor === anchor ? last.value : UNAVAILABLE;
      else read(part);
    }
  }
  return value;
}

function replayLedger(event, saved) {
  const messages = [];
  for (let i = 0; i < event.messages.length; i++) {
    const message = event.messages[i];
    messages.push(message);
    const snapshots = message.id && saved[message.id];
    if (!snapshots) continue;
    // Tool results follow their assistant message without IDs. Never split that pair.
    while (event.messages[i + 1]?.role === "tool") messages.push(event.messages[++i]);
    for (const text of snapshots) {
      if (event.messages[i + 1]?.metadata?.[SNAPSHOT] === message.id) messages.push(event.messages[++i]);
      else messages.push({ role: "system", content: [{ type: "text", text }], metadata: { [SNAPSHOT]: message.id } });
    }
  }
  event.messages = messages;
}

/** Everything since the conversation last stopped. */
function turnOf(messages) {
  const idles = messages.flatMap((message, index) => (message.type === "idle" ? [index] : []));
  return messages.slice(((messages.at(-1)?.type === "idle" ? idles.at(-2) : idles.at(-1)) ?? -1) + 1);
}
const usesLedger = (message) => calls(message).some(({ name, state }) => name === TOOL && ["goals", "ledgers", "requests"].some((key) => state.input?.[key]?.length));
/** What came after the ledger was last looked at. */
const recent = (messages) => messages.slice(messages.findLastIndex((message) => message.metadata?.source === SOURCE || usesLedger(message)) + 1);
const waitingLine = (item) => item.step ? `- ${item.ledger}, step ${item.step}: ${item.text}. Needs: ${item.ask} (since ${day(item.at)})` : requestLine(item);

/** The hidden note at the start of a turn. `missing` are messages a summary replaced, which stand beside it word for word. */
export function note({ missing = [], waiting = [], ended = [], found = [] }) {
  const parts = [
    missing.length && `This conversation was summarized, and no ledger line comes from these messages of the owner:\n${missing.map(({ text }) => `- "${brief(text, 80)}"`).join("\n")}\nIf one asks for something that is still unfinished, add a line for it. Most need none.`,
    ended.length && `These tasks have ended:\n${ended.map(({ where, text, how }) => `- ${where}: ${text} (${how})`).join("\n")}\nLook at each result yourself against the goal, and only then mark it done. What comes next is in the plan. If a result changes the plan, change it there first. A choice for the owner that stands only in a task's report is one they never see: add it as waiting, and ask them here.`,
    waiting.length && `These wait for the owner:\n${waiting.map(waitingLine).join("\n")}\nIf their message settles one, in whatever words, update its line now.`,
    found.length && `A look ahead at the ledger found this:\n${found.map(({ where, text }) => `- ${where}: ${text}`).join("\n")}\nThink a few steps further: what can start now, what has to be ready before the next date, what could go wrong, and whether the plan still serves the goals. Do what you can and bring the plan up to date. If something is held up, look why, get it moving, or tell the owner once what it waits for. Tell the owner only what needs them or changes what they count on.`,
  ].filter(Boolean);
  return `<ledger-note>\n${parts.join("\n\n")}\n\nDo this beside your other work, and never mention this note.\n</ledger-note>`;
}

/** The hidden note at the end of a turn that left something out of the ledger. */
export const checkNote = (gaps, quiet) => `<ledger-check>\nBefore you stop, the ledger is missing something:\n${gaps.map(({ text }) => `- ${text}`).join("\n")}\n\nBring it up to date now with \`${TOOL}\`, in one call if you can. Leave out what doesn't belong there: something answered, a small question, a thank-you. Start nothing else. The owner has your reply already, so don't repeat it. ${quiet ? "End with one line in <quiet>…</quiet>." : "End with two or three words."} Never mention this note.\n</ledger-check>`;

const DESCRIPTION = `The project's ledgers: what the owner wants, what they asked for, and the plan for each larger piece of work. They outlast this conversation. Keeping them true is part of the work, not extra. Your checklist only holds the steps at hand.

The main ledger is always there and holds:
- \`goals\`: what the owner is after, long term and now.
- \`requests\`: one line for each thing they asked for that you won't finish in this reply, also when one message holds five. Also ideas they put off (parked) and what you say you will do or tell them later (promised). A question you answer now, a thank-you and a lasting preference need no line; preferences belong in your notes. A line is waiting when only the owner can move it on: say in \`ask\` what they have to do, and change it as soon as they answer. It is done when the owner has it: merged and installed where they use it, seen working, or they said so. A worker that stopped or a draft isn't that yet. Say in \`proof\` what shows it.

Open a ledger of its own in \`ledgers\` for a piece of work with more than a couple of steps or workers, before the first worker starts, and name it in \`ledger\` on the request it serves. It holds:
- \`goal\`: what the owner will have and how you will both know it is right, and \`goals\`, the project's goals it serves.
- \`steps\` in order up to the goal itself, each with the steps it \`needs\` first. What happens outside counts too: sending, ordering, an approval or an answer that takes days, and the day it is all for. Everything that needs nothing open can run at the same time. A step with \`milestone\` says what is true once the steps before it are done. Add the dates you know, and what a step waits for and until when. Give a step that a worker does the session ID of its \`task\`. A step is done when you have looked at the result yourself: say in \`checked\` what you looked at. What happens outside, such as sending, ordering, paying or calling, is done only once you did it with a tool of yours, or the owner or the other side says it happened. A finished list, a draft or a date that has come doesn't show that. What you can't do yourself waits for the owner, and you ask them in time. If it sets something in motion that comes back later, that is a step of its own, which waits.
- \`notes\`: decisions, yours and the owner's, also a limit they set, with their reason and the goals and steps they shape, and risks with what you do about them. When a goal or a decision changes, change it here, and the steps to look at again are marked.

Send only what changes; the rest stays as it is. When a ledger's work is over, archive it: state done or dropped, with the \`outcome\`. Nothing is deleted: \`find\` searches everything, \`read\` shows one whole, and a state of open brings it back. Call it with nothing to read what is open. The owner can see the ledgers in the app, so write every name, step and reason in words they know, without IDs or commit names. Don't recite them.`;

const text = (description) => ({ type: "string", description }), numbers = (description) => ({ type: "array", items: { type: "integer" }, description });
const list = (properties, description) => ({ type: "array", ...(description ? { description } : {}), items: { type: "object", properties, additionalProperties: false } });
const INPUT = {
  type: "object",
  properties: {
    goals: list({
      goal: { type: "integer", description: "The number of the goal to change. Leave it out for a new one." },
      text: text("The goal in one short, plain sentence."), horizon: { enum: ["long", "short"] }, due: text("A date, or empty to remove it."), state: { enum: ["open", "reached", "dropped"] },
    }),
    ledgers: list({
      id: text("The ledger to change. Leave it out for a new one."),
      text: text("A name of two to five plain words that the owner recognizes."), goal: text("What the owner will have, and how you both know it is right."),
      goals: numbers("The project goals it serves."), due: text("The date it has to be ready, such as 2026-03-31."),
      state: { enum: ["open", "done", "dropped"], description: "done or dropped archives it." }, outcome: text("For done or dropped: what came of it and what shows that."),
      reviewed: { type: "boolean", description: "You went through its open steps after a goal changed." },
      steps: list({
        step: { type: "integer", description: "The number of the step to change. Leave it out for a new one." },
        text: text("The step in a few plain words."), state: { enum: STEP_STATES, description: "Default for a new step: todo." },
        milestone: { type: "boolean" }, needs: numbers("The steps that have to be done first."), due: text("A date, or empty to remove it."),
        task: text("The session ID of the task that does it. This also marks the step as running."),
        waits: text("For waiting: what for."), until: text("For waiting: until when, if you know."), owner: { type: "boolean", description: "For waiting: only the owner can move it on. Ask them in this conversation." },
        checked: text("For done: what you looked at yourself and what it showed. For something that happens outside: which call of yours did it, or who said that it happened."),
        before: { type: "integer", description: "For a new step: the number of the step it comes before. Without it, it goes last." },
      }, "The plan, or only the steps that change."),
      notes: list({
        note: { type: "integer", description: "The number of the note to change. Leave it out for a new one." },
        kind: { enum: KINDS }, text: text("What was decided, or what could go wrong."), why: text("The reason, or what you do about the risk."),
        goals: numbers("The project goals it affects."), steps: numbers("The steps it shapes."), settled: { type: "boolean", description: "It no longer holds, or is over." },
      }),
    }),
    requests: list({
      id: text("The line to change. Leave it out for a new one."), text: text("What they asked for, in a few plain words."),
      state: { enum: REQUEST_STATES, description: "Default for a new line: open." }, ask: text("For waiting: what the owner has to do, in one short line."),
      proof: text("For done: what shows that the owner has it. For dropped: who called it off, or which line it joined."),
      ledger: text("The ledger whose work serves it: its ID, or its name if you open it in the same call."), task: text("The session ID of the one task that does it, when it needs no ledger."), automationID: text("For something promised: the ID of the automation that brings it back. Empty removes it."), due: text("A date they gave, or the day you promised it for, such as a reminder. It comes up by itself then."),
      words: text("Only when it comes from an earlier message of the owner: a few words copied exactly from it."),
    }),
    read: text("The ID of a ledger or request to read whole, archived ones too."), find: text("Words to look for in everything, archived ones too."),
  },
  additionalProperties: false,
};

export async function setupLedger(ctx, { quiet = false, check: checking = quiet, marks = false, changed = () => {}, earlier = async () => [] } = {}) {
  // One copy of the plugin runs per folder, and two conversations can share a project.
  const shared = (globalThis[Symbol.for("unbound.ledger")] ??= { queue: Promise.resolve(), spoke: new Set(), counted: new Map() });
  const locked = (work) => {
    const next = shared.queue.then(work, work);
    shared.queue = next.catch(() => {});
    return next;
  };

  async function scan(prefix) {
    const found = [];
    for (let after; ; ) {
      const page = await ctx.storage.scan({ prefix, after, limit: 100 });
      found.push(...page.entries);
      if (!page.next) return found;
      after = page.next;
    }
  }
  const values = async (prefix) => (await scan(prefix)).map(({ value }) => value);

  /** The folder a main conversation belongs to. Tasks have no ledger of their own. */
  async function mainFolder(sessionID) {
    const session = await ctx.session.get({ sessionID });
    return session && !session.parentID && session.agent !== "proactive" ? session.location?.directory : undefined;
  }
  // A server can stop between two writes. What stands under `open` is always the newest, also when it is over already.
  const itemsIn = async (directory) => (await values(`open:${folderKey(directory)}:`)).filter((item) => !OVER.has(item.state));
  async function archivedIn(directory) {
    const [open, old] = [await values(`open:${folderKey(directory)}:`), await values(`archive:${folderKey(directory)}:`)], ids = new Set(open.map(({ id }) => id));
    return [...open.filter((item) => OVER.has(item.state)), ...old.filter(({ id }) => !ids.has(id))];
  }
  const itemOf = async (directory, id) => (await ctx.storage.get(`open:${folderKey(directory)}:${id}`)) ?? (await ctx.storage.get(`archive:${folderKey(directory)}:${id}`));
  const goalsIn = async (directory) => (await ctx.storage.get(`goals:${folderKey(directory)}`)) ?? [];
  async function save(item) {
    const key = `${folderKey(item.directory)}:${item.id}`;
    await ctx.storage.set(`open:${key}`, item);
    // It is saved now. The rest only tidies up, so a failure there must not look like a lost change.
    try {
      if (OVER.has(item.state)) await ctx.storage.set(`archive:${key}`, item), await ctx.storage.remove(`open:${key}`);
      else await ctx.storage.remove(`archive:${key}`);
    } catch (error) { console.error("unbound ledger:", error?.message ?? error); }
  }

  /** Undefined when there is no such conversation, and null when that can't be told right now. */
  const taskOf = (sessionID) => ctx.session.get({ sessionID }).catch((error) => (/not.?found/i.test(`${error?._tag} ${error?.name} ${error?.message}`) ? undefined : null));
  /** The owner's main conversations aren't tasks. */
  const isTask = async (sessionID) => { const task = await taskOf(sessionID); return task === null || !!task?.parentID; };
  /** Adds to a step or a request with a task whether that has ended. */
  async function live(items) {
    const busy = globalThis[Symbol.for("unbound.updates")]?.busy;
    const one = async (work, moving, checkWriter = false) => {
      if (!work.task || (!moving && !checkWriter)) return work;
      const task = await taskOf(work.task);
      const active = task && (workerRunning(task) || busy?.has(work.task));
      const cutOff = task && workerCutOff(task);
      // A reopened step can still have an assigned writer. Project its status without making it a stored step or wait.
      if (checkWriter) {
        if (active) return { ...work, writer: "active" };
        if (task === null || (task && !task.time?.idle && !cutOff)) return { ...work, writer: "unconfirmed" };
        return work;
      }
      if (task === null) return work;
      if (!task) return { ...work, ended: "is gone" };
      if (active || (!cutOff && !task.time?.idle)) return { ...work, moved: Math.max(task.time?.updated ?? 0, task.time?.busy ?? 0, task.time?.idle ?? 0) };
      if (cutOff) return { ...work, ended: "stopped early", idle: task.time.busy, parentID: task.parentID };
      return { ...work, ended: task.outcome === "succeeded" ? "ended" : "stopped early", idle: task.time.idle, parentID: task.parentID };
    };
    return Promise.all(items.map(async (item) => {
      if (!isLedger(item)) return one(item, !OVER.has(item.state));
      const steps = await Promise.all((item.steps ?? []).map((step) => one(step, step.state === "running", step.state === "todo")));
      return { ...item, steps };
    }));
  }
  /** What only the owner can move on: requests, and steps of a plan. */
  const waitingIn = (items) => [
    ...order(items.filter((item) => item.state === "waiting")),
    ...items.filter((item) => isLedger(item) && item.state === "open").flatMap((item) => (item.steps ?? []).filter((step) => step.state === "waiting" && step.owner).map((step) => ({ ...step, id: `${item.id}:${step.step}`, ledger: item.id, ask: step.waits, at: step.since, asked: step.since, sessionID: step.sessionID ?? item.sessionID, directory: item.directory }))),
  ];
  const fingerprint = (text) => createHash("sha256").update(text, "utf8").digest("hex");
  const endedIn = (items) => items.filter((item) => !OVER.has(item.state)).flatMap((item) => (isLedger(item) ? item.steps : [item]).filter((work) => work.ended)
    .map((work) => ({ key: `ended:${item.id}:${work.step ?? 0}:${work.task}:${work.idle ?? 0}`, owners: [item.sessionID, work.parentID], where: isLedger(item) ? `${item.id}, "${item.text}", step ${work.step}` : item.id, text: work.text, how: work.ended })));
  const aheadIn = (items) => items.filter((item) => !OVER.has(item.state)).flatMap((item) => ahead(item, clock()).map((one) => ({ ...one, sessionID: item.sessionID, directory: item.directory, where: `${item.id}, "${item.text}"` })));

  const seenKey = (directory) => `seen:${folderKey(directory)}`;
  const seenIn = async (directory) => (await ctx.storage.get(seenKey(directory))) ?? {};
  const mark = (directory, keys) => locked(async () => {
    const seen = await seenIn(directory);
    await ctx.storage.set(seenKey(directory), { ...Object.fromEntries(Object.entries(seen).filter(([, at]) => clock() - at < SEEN_DAYS * DAY)), ...Object.fromEntries(keys.map((key) => [key, clock()])) });
  });

  /** Makes the change to one item, or says what is wrong with it. */
  async function change(old, input, { kind, sessionID, directory, requestID, goals, ledgers }) {
    const state = input.state ?? old?.state ?? "open", now = clock(), name = brief(input.text ?? old?.text), proof = String((kind === "ledger" ? input.outcome : input.proof) ?? "").trim();
    if (!name) throw new Error("Say in `text` what it is.");
    if (input.due) dateOf(input.due, true);
    if (OVER.has(state) && (proof || state !== old?.state)) {
      if (!proof) throw new Error(`"${name}": say in \`${kind === "ledger" ? "outcome" : "proof"}\` ${state === "done" ? "what shows that the owner has it" : "why it is dropped"}.`);
      if (state === "done" && UNFINISHED.test(proof)) throw new Error(`"${name}" isn't done yet by your own account ("${brief(proof)}"). Leave it open, or waiting if only the owner can move it on.`);
    }
    const item = {
      kind, id: old?.id ?? (await freshID(directory, kind)), text: name, state, sessionID: state === "waiting" && old?.messageID ? old.sessionID : sessionID, directory, asked: old?.asked ?? now, changed: now,
      requestID: old?.requestID ?? requestID, due: (input.due ?? old?.due) || undefined, proof: OVER.has(state) ? brief(proof || old?.proof, 300) : undefined,
    };
    if (kind === "ledger") {
      const known = (numbers) => { for (const number of numbers ?? []) if (!goals.some((goal) => goal.goal === number)) throw new Error(`There is no goal ${number}.`); return numbers; };
      const notes = noted(old?.notes, input.notes, now);
      for (const one of input.notes ?? []) known(one.goals);
      const steps = shaken(await planned(input.reviewed ? old?.steps?.map(({ review, ...step }) => step) : old?.steps, input.steps, isTask, now), old?.notes, notes, (input.steps ?? []).map((step) => step.step));
      for (const one of input.notes ?? []) for (const number of one.steps ?? []) if (!steps.some((step) => step.step === number)) throw new Error(`There is no step ${number}.`);
      const open = steps.filter((step) => !OVER.has(step.state));
      if (state === "done" && open.length) throw new Error(`"${name}" still has open steps: ${open.slice(0, 8).map((step) => `${step.step}. ${step.text}`).join("; ")}. Finish or drop them first.`);
      const next = { ...item, goal: brief(input.goal ?? old?.goal, 300) || undefined, goals: known(input.goals) ?? old?.goals, review: input.reviewed ? undefined : old?.review, steps, notes };
      // Work that comes back from the archive missed what changed meanwhile.
      const moved = OVER.has(old?.state) && !OVER.has(state) && !input.reviewed ? goals.filter((goal) => goal.changed > old.changed).map(({ goal }) => goal) : [];
      return plain(doubted(next, moved) ?? next);
    }
    const ask = brief(input.ask ?? (old?.state === "waiting" ? old.ask : "")), began = state === "waiting" && old?.state === "waiting";
    if (state === "waiting" && !ask) throw new Error(`"${name}": say in \`ask\` what the owner has to do.`);
    // Two can have the same name. The one that was opened last is meant.
    const ledger = input.ledger && (ledgers.find((one) => one.id === input.ledger) ?? ledgers.toSorted((a, b) => b.asked - a.asked).find((one) => one.text === brief(input.ledger)));
    if (input.ledger && !ledger) throw new Error(`There is no ledger ${input.ledger}.`);
    if (input.task && !(await isTask(input.task))) throw new Error(`There is no task ${input.task}.`);
    if (input.automationID) {
      const scheduled = await ctx.experimental?.automation?.list({ sessionID }).catch(() => undefined);
      if (!Array.isArray(scheduled) || !scheduled.some(({ id, sessionID: owner }) => id === input.automationID && owner === sessionID)) {
        throw new Error("Use the ID of an automation in this conversation.");
      }
    }
    return plain({
      ...item, ledger: ledger?.id ?? old?.ledger, task: input.task ?? old?.task,
      automationID: (input.automationID ?? old?.automationID) || undefined, promiseNotice: old?.promiseNotice,
      ...(state === "waiting" ? { ask, at: began ? old.at : now, messageID: began ? old.messageID : undefined, asking: began ? old.asking : undefined } : {}),
    });
  }

  async function freshID(directory, kind) {
    for (;;) {
      const id = `${kind === "ledger" ? "L" : "R"}${randomBytes(3).toString("hex")}`;
      if (!(await itemOf(directory, id))) return id;
    }
  }

  /** The ledger with a mark on what changed goals put in question, or undefined when they don't touch it. */
  function doubted(item, moved) {
    const touched = moved.filter((goal) => item.goals?.includes(goal) || item.notes?.some((entry) => entry.goals?.includes(goal)));
    if (!touched.length) return;
    const shapes = (goal, step) => item.notes?.some((entry) => entry.goals?.includes(goal) && !entry.settled && entry.steps?.includes(step.step));
    const mark = (goals, before) => [...new Set([...(before?.split(", ") ?? []), ...goals.map((goal) => `goal ${goal} changed`)])].join(", ");
    return { ...item, review: mark(touched, item.review), steps: item.steps?.map((step) => { const mine = OVER.has(step.state) ? [] : touched.filter((goal) => shapes(goal, step)); return mine.length ? { ...step, review: mark(mine, step.review) } : step; }) };
  }

  async function changeGoals(old, inputs, tried) {
    const goals = old.map((goal) => ({ ...goal })), moved = [];
    for (const input of inputs) await tried(async () => {
      let goal = goals.find((one) => one.goal === input.goal);
      if (input.goal !== undefined && !goal) throw new Error(`There is no goal ${input.goal}. Leave the number out for a new one.`);
      if (!brief(input.text ?? goal?.text, 200)) throw new Error("Say in `text` what the goal is.");
      const before = goal && JSON.stringify([goal.text, goal.state]);
      if (!goal) goals.push((goal = { goal: Math.max(0, ...goals.map((one) => one.goal)) + 1, horizon: "long", state: "open", at: clock() }));
      goal.text = brief(input.text ?? goal.text, 200), goal.horizon = input.horizon ?? goal.horizon, goal.state = input.state ?? goal.state;
      if (input.due !== undefined) goal.due = input.due && dateOf(input.due, true) ? input.due : undefined;
      if (before && before !== JSON.stringify([goal.text, goal.state]) && goal.state !== "reached") goal.changed = clock(), moved.push(goal.goal);
    });
    return { goals: plain(goals), moved };
  }

  async function update(sessionID, input) {
    const directory = await mainFolder(sessionID);
    if (!directory) throw new Error("Only the project's main conversation keeps the ledger. Tell your coordinator what belongs there.");
    const items = new Map((await itemsIn(directory)).map((item) => [item.id, item])), saved = new Set(), failed = [];
    let goals = await goalsIn(directory);
    const tried = async (work) => { try { await work(); } catch (error) { failed.push(error.message); } };
    // Read before anything is written, so a failure here leaves nothing half done for the next try.
    const messages = input.requests?.length || input.ledgers?.length ? await ctx.session.context({ sessionID }) : [], settled = [], next = [];
    if (input.goals?.length) await tried(async () => {
      const next = await changeGoals(goals, input.goals, tried);
      // A goal that moved puts the work for it and the decisions made for it in question. The marks come first: with the goal
      // saved and a mark missing, a second try would find nothing changed.
      for (const item of [...items.values()].filter(isLedger)) {
        const marked = doubted(item, next.moved);
        if (marked) await save(marked), items.set(item.id, marked), saved.add(item.id);
      }
      await ctx.storage.set(`goals:${folderKey(directory)}`, next.goals);
      goals = next.goals;
    });
    for (const [kind, inputs] of [["ledger", input.ledgers ?? []], ["request", input.requests ?? []]]) {
      for (const one of inputs) await tried(async () => {
        const old = one.id ? items.get(one.id) ?? (await itemOf(directory, one.id)) : undefined;
        if (one.id && old?.kind !== kind) throw new Error(`There is no ${kind} ${one.id}. Leave the ID out for a new one.`);
        const words = one.words?.trim();
        const message = messages.findLast((entry) => fromOwner(entry) && (!words || entry.text?.includes(words))) ?? (words ? undefined : messages.findLast(fromOwner));
        const item = await change(old, one, { kind, sessionID, directory, requestID: message?.id, goals, ledgers: [...items.values()].filter(isLedger) });
        await save(item);
        items.set(item.id, item), saved.add(item.id);
        settled.push(...answered(old, item)), next.push(...afterwards(old, item, goals));
      });
    }
    return { directory, goals, settled, next, items: [...items.values()], saved: [...saved].map((id) => items.get(id)), failed };
  }

  /** What to think of right after a change. A model remembers it here better than from a long description. */
  function afterwards(old, item, goals) {
    const comesBack = (text) => `"${text}" is over. If it happens outside, such as sending, ordering or calling: which call of yours did it, or who told you? If neither, it only is ready: set it back to waiting for the owner, and don't tell them that it happened. Did it start something that comes back later, such as an approval, an answer or a delivery? Then add that as a step that waits, with its date, unless the plan has it.`;
    if (!isLedger(item) && item.state === "promised" && !item.due && !item.task && !item.ledger && !item.automationID) {
      return [`Nothing brings "${item.text}" back to you. Add its \`due\`, \`task\` or \`automationID\`.`];
    }
    if (!isLedger(item)) return old?.state === "waiting" && item.state === "done" ? [comesBack(item.text)] : [];
    if (item.state !== "open") {
      const served = old?.state === "open" ? goals.filter(({ goal, state }) => state === "open" && item.goals?.includes(goal)) : [];
      return served.length ? [`"${item.text}" is over, and it served ${served.map(({ goal, text }) => `goal ${goal} (${text})`).join(", ")}. If one is reached or no longer wanted now, mark it.`] : [];
    }
    // Also when the owner says more about a step that was done already, such as that they sent off what was ready.
    const moved = item.steps.filter((step) => {
      const was = old?.steps?.find((one) => one.step === step.step);
      return step.state === "done" && (was?.state === "waiting" || (was?.state === "done" && was.checked !== step.checked));
    });
    const decided = item.notes.filter((entry) => entry.kind === "decision" && !entry.settled && !old?.notes?.some(({ note }) => note === entry.note)), loose = decided.filter(({ goals }) => !goals?.length);
    const finished = item.steps.some((step) => step.state === "done" && old?.steps?.some((one) => one.step === step.step && one.state !== "done"));
    const results = old && item.steps.some(({ state }) => state === "done");
    return [
      ...(!old && item.steps.length > 2 ? [`Look the plan of "${item.text}" over once, from the goal backwards. Does it hold everything that has to happen until the goal is reached, also outside this project: sending, ordering, each answer or number that someone waits for by a date, answers that take days, and the day itself? Is anything one step that someone else has to do half of? Add or split what is missing. If nothing is, go on.`] : []),
      ...moved.map((step) => comesBack(step.text)),
      ...(finished && item.due && dateOf(item.due) <= clock() ? [`The date of "${item.text}" has come. If its goal is reached, archive it with its outcome, also when steps are left that serve something later: put those in a request or a ledger of their own. Mark a goal of the project that is reached, too.`] : []),
      ...(decided.length && results ? [`Decision ${decided.map(({ note }) => note).join(", ")} of "${item.text}" came after some results were finished. If it changes anything, go through all of them, not only those that come to mind, and correct each one it touches before you say it is carried through.`] : []),
      ...(loose.length && goals.some(({ state }) => state === "open") ? [`Decision ${loose.map(({ note }) => note).join(", ")} of "${item.text}" names no goal. Where one helps or holds back a goal, long term ones too, send its number with \`goals\`, so that a change of the goal brings it up again.`] : []),
    ];
  }

  /** What the owner was asked in a reply and has settled now. The app crosses it out there. */
  function answered(old, item) {
    const pairs = isLedger(item) ? (old?.steps ?? []).map((step) => [step, item.steps.find((one) => one.step === step.step)]) : old ? [[old, item]] : [];
    return pairs.filter(([was, is]) => was.state === "waiting" && was.messageID && was.asking && is.state !== "waiting")
      .map(([was, is]) => ({ messageID: was.messageID, words: was.asking, all: false, now: is.state === "dropped" ? "No longer needed." : "Settled.", by: item.id }));
  }

  /** Every item, archived ones too, that holds the most of the words. */
  async function find(directory, words) {
    const wanted = [...new Set(words.toLowerCase().match(/[\p{L}\p{N}]{3,}/gu) ?? [])];
    const scored = [...(await live(await itemsIn(directory))), ...(await archivedIn(directory))].map((item) => {
      const whole = itemText(item, "all").toLowerCase();
      return { item, whole, score: wanted.filter((word) => whole.includes(word)).length };
    }).filter(({ score }) => score).sort((a, b) => b.score - a.score || b.item.changed - a.item.changed).slice(0, 8);
    return scored.map(({ item }) => {
      const lines = itemText(item, "all").split("\n");
      return [lines[0], ...lines.slice(1).filter((entry) => wanted.some((word) => entry.toLowerCase().includes(word))).slice(0, 6)].join("\n");
    }).join("\n") || "Nothing in the ledgers holds these words.";
  }

  await ctx.tool.transform((editor) => editor.add({
    name: TOOL, description: DESCRIPTION, options: { codemode: false }, input: INPUT, output: { type: "object" },
    execute: async (input, { sessionID }) => {
      const { directory, goals, items, saved, failed, settled, next } = await locked(() => update(sessionID, input));
      if (saved.length || input.goals?.length) changed(directory);
      const changes = ["goals", "ledgers", "requests"].some((name) => input[name]?.length), content = [];
      if (failed.length && !saved.length && !input.goals?.length) throw new Error(failed.join("\n"));
      if (input.goals?.length) content.push(...goals.map((goal) => `Goal ${goal.goal} (${goal.state}): ${goal.text}`));
      content.push(...(await live(saved)).map((item) => itemText(item, "short")));
      try {
        if (input.read) {
          const item = await itemOf(directory, input.read);
          content.push(item ? itemText((await live([item]))[0], "all") : `There is no ${input.read}.`);
        }
        if (input.find) content.push(await find(directory, input.find));
      } catch (error) {
        // The changes are saved, so the call must not look as if it failed.
        if (!changes) throw error;
        content.push(`The changes are saved, but reading failed: ${error?.message ?? error}`);
      }
      if (!changes && !input.read && !input.find) {
        const lately = (await archivedIn(directory)).sort((a, b) => b.changed - a.changed).slice(0, 15);
        content.push(listText(await live(items), goals, "open") ?? "Nothing is open.", ...(lately.length ? [`Archived lately:\n${lately.map((item) => itemText(item, "short").split("\n")[0]).join("\n")}`] : []));
      }
      content.push(...failed.map((error) => `Not saved. ${error}`), ...next);
      return { output: { items: saved.map(({ id, state, text }) => ({ id, state, text })) }, content: content.join("\n"), ...(marks && settled.length ? { metadata: { [KEY]: settled } } : {}) };
    },
  }));

  // The same for a summary as for a normal request, so the prompt cache still fits.
  for (const name of ["context", "compaction", "generate"]) {
    await ctx.session.hook(name, async (event) => {
      const returns = event.messages?.filter(returnInput);
      if (!event.tools?.[TOOL] && !event.messages?.length) return;
      const directory = await mainFolder(event.sessionID);
      if (!directory) {
        if (event.tools?.[TOOL]) delete event.tools[TOOL];
        return;
      }
      if (!event.messages?.length) return;
      const key = `ledger-updates:${folderKey(directory)}:${event.sessionID}`;
      const saved = await ctx.storage.get(key).then((value) => value ?? {}, () => null);
      if (saved) replayLedger(event, saved);
      if (name !== "context") return;
      const latest = event.messages.findLast(({ role }) => role === "user");
      if (!returns.length && !latest?.id) return;
      const projected = new Set(event.messages.map(({ id }) => id).filter(Boolean));
      const history = await ctx.session.context({ sessionID: event.sessionID }).catch(() => undefined);
      let value;
      if (history) {
        const admitted = returnedInputs(history, ({ id }) => projected.has(id));
        const prompt = history.at(-1);
        const fresh = latest?.id && prompt?.id === latest.id && (prompt.type === "user"
          || (prompt.type === "synthetic" && ["automation", "goal"].includes(prompt.metadata?.source)));
        if (!fresh && !admitted.some(({ id }) => returns.some((message) => message.id === id))) return;
        value = await currentIn(directory).catch(() => UNAVAILABLE);
      } else {
        // An unreadable boundary cannot turn a quoted or historical report into a new return.
        if (!latest?.id || !returnInput(latest)) return;
        value = UNAVAILABLE;
      }
      // Once the anchor of the last update is outside the window, the summary
      // may disagree with the initial instruction even if a change was reverted.
      const reset = history?.some((message) => message.type === "compaction" && message.status === "completed")
        && !event.messages.some((message) => message.metadata?.[SNAPSHOT]);
      const before = latestLedger(event, saved?.last);
      const change = reset && (value || before || saved?.last) ? snapshotText(value) : ledgerUpdate(before, value);
      if (!change) return;
      const anchor = event.messages.findLast(({ id }) => id)?.id;
      if (!anchor) return;
      const snapshots = [...(saved?.[anchor] ?? []), change];
      // A failed read is not an empty history. Do not overwrite snapshots we could not load.
      if (saved) {
        const updates = Object.fromEntries(Object.entries(saved).filter(([id]) => projected.has(id)));
        updates[anchor] = snapshots;
        if (change.startsWith(CHANGES)) updates.last = { anchor, value };
        await ctx.storage.set(key, updates).catch(() => console.error("unbound ledger: could not save the return snapshot"));
      }
      replayLedger(event, { [anchor]: snapshots });
    });
  }

  async function current(sessionID) {
    const directory = await mainFolder(sessionID);
    if (!directory) return;
    return currentIn(directory);
  }

  async function currentIn(directory) {
    // Successful worker stops have their own return and start() note. Keep the
    // request stable across pauses; tools and the app still see live status.
    const items = await live(await itemsIn(directory));
    const requests = items.map((item) => item.ended === "ended" ? { ...item, ended: undefined } : item);
    const body = listText(requests, await goalsIn(directory));
    return body && `${ENTRY}\n\n${body}`;
  }
  // Seed a new conversation once. Updating the instruction entry on every prompt
  // would repeat the full ledger even after the return already delivered a change.
  await ctx.session.hook("prompt", async ({ sessionID, metadata }) => {
    // As its turn starts, the conversation doesn't hold the new message yet.
    if (fromOwner({ type: "user", metadata })) shared.spoke.add(sessionID);
    if (!(await mainFolder(sessionID))) return;
    if ((await ctx.session.instructions.entry.list({ sessionID })).some((entry) => entry.key === SOURCE)) return;
    const value = await current(sessionID);
    if (value) await ctx.session.instructions.entry.put({ sessionID, key: SOURCE, value });
  });

  // The reply that asked the owner for something is known only once the turn is over.
  await ctx.session.hook("experimental.idle", ({ sessionID }) => locked(async () => {
    const directory = await mainFolder(sessionID);
    if (!directory) return;
    const asked = (work) => work.state === "waiting" && !work.messageID && (work.ask || work.owner);
    const items = (await itemsIn(directory)).filter((item) => item.sessionID === sessionID && (asked(item) || item.steps?.some(asked)));
    const turn = items.length ? turnOf(await ctx.session.context({ sessionID })) : [], reply = turn.findLast(textOf);
    if (!reply) return;
    // A line from an earlier turn was asked in an earlier reply.
    const now = turn.flatMap(calls).filter(({ name }) => name === TOOL).map(({ state }) => JSON.stringify(state)).join();
    const link = (work) => (asked(work) ? { ...work, sessionID, messageID: reply.id, asking: asking(textOf(reply), work.ask ?? work.waits) } : work);
    for (const item of items) if (now.includes(item.id)) await save(plain(isLedger(item) ? { ...item, steps: item.steps.map(link) } : link(item)));
  }));

  /** What the owner wrote before the newest summary that no line comes from, each brought up once. */
  async function unlisted(directory, sessionID, items, seen) {
    const wrote = (await earlier(sessionID)).filter(({ who, messageID, text, reaction }) => who === "user" && messageID && !reaction && !seen[`request:${messageID}`] && text.trim().split(/\s+/).length > 2);
    if (!wrote.length) return [];
    const known = new Set([...items, ...await archivedIn(directory)].map((item) => item.requestID));
    return wrote.filter(({ messageID }) => !known.has(messageID)).slice(-SHOWN);
  }

  /** What a turn left out of the ledger. Each gap has a key, so it is brought up once. */
  async function gapsIn(directory, messages, items) {
    const turn = turnOf(messages), gaps = [];
    const linked = new Set(items.flatMap((item) => [item.task, ...(item.steps ?? []).map((step) => step.task)])), started = new Map();
    for (const part of turn.flatMap(calls)) {
      const id = part.name === "subagent" && part.state.input?.agent !== "explore" ? part.state.metadata?.sessionID ?? part.state.output?.sessionID ?? JSON.stringify(part.state).match(/ses_[A-Za-z0-9]+/)?.[0] : undefined;
      if (id && !linked.has(id)) started.set(id, brief(part.state.input?.description ?? part.state.input?.prompt, 80));
    }
    // A tool call may save some changes and reject others. Only an exact saved
    // link counts, including work already finished or archived in this turn.
    if (started.size) for (const item of await archivedIn(directory)) {
      started.delete(item.task);
      for (const step of item.steps ?? []) started.delete(step.task);
      if (!started.size) break;
    }
    if (started.size) gaps.push({ kind: "task", key: `task:${[...started.keys()].join()}`, text: `You handed out work that no step or request names: ${[...started].map(([id, name]) => `"${name}" (${id})`).join(", ")}.${started.size > 2 ? " This is a larger piece of work, so open a ledger with its plan." : ""}` });
    const answers = turn.flatMap((message, index) => (calls(message).some(({ name }) => name === "question") && !turn.slice(index).some(usesLedger) ? [message.id] : []));
    if (answers.length && items.length) gaps.push({ kind: "decision", key: `decision:${answers.at(-1)}`, text: "The owner answered a question. If that decides something that shapes the work, note it with its reason and the goals and steps it touches." });
    for (const one of endedIn(items)) if (turn.some(textOf)) gaps.push({ kind: "step", key: `check:${one.key}`, owners: one.owners, text: `${one.where}: ${one.text}: its task has ${one.how === "ended" ? "ended" : one.how}. Look at the result and mark it, or say what is still missing.` });
    for (const item of items) if (isLedger(item) && item.state === "open" && item.steps?.length && item.steps.every((step) => OVER.has(step.state))) gaps.push({ kind: "stale", key: `${item.id}:over:${item.changed}`, owners: [item.sessionID], text: `${item.id}, "${item.text}": every step is done, but it is still open. Archive it with its outcome, or add what is missing.` });
    return gaps;
  }

  const count = (model, kinds, turn) => locked(async () => {
    const key = `count:${model}`, old = (await ctx.storage.get(key)) ?? { model, turns: 0, asked: 0, kinds: {} };
    await ctx.storage.set(key, { ...old, turns: old.turns + (turn ? 1 : 0), asked: old.asked + (kinds.length ? 1 : 0), kinds: kinds.reduce((all, kind) => ({ ...all, [kind]: (all[kind] ?? 0) + 1 }), old.kinds) });
  });

  return {
    /** What a conversation should be told as a new turn starts, or undefined. */
    async start(sessionID) {
      const spoke = shared.spoke.delete(sessionID), directory = await mainFolder(sessionID);
      if (!directory) return;
      const [items, messages, seen] = [await live(await itemsIn(directory)), await ctx.session.context({ sessionID }), await seenIn(directory)];
      const answer = recent(messages).some(isAnswer);
      const pending = spoke || answer ? waitingIn(items).slice(0, SHOWN) : [];
      // A delta carries the whole waiting set's fingerprints, not just the
      // changed lines. Only an admitted note in the retained context counts.
      const last = pending.length && !answer && messages.findLast((message) => (message.type === "compaction" && message.status === "completed") ||
        (message.type === "synthetic" && message.metadata?.source === SOURCE && Array.isArray(message.metadata.waiting)));
      const shown = new Set(last?.metadata?.waiting);
      const hashes = pending.map((item) => fingerprint(JSON.stringify([item.at, waitingLine(item)])));
      const waiting = pending.filter((_, i) => !shown.has(hashes[i]));
      const ended = endedIn(items).filter((one) => one.owners.includes(sessionID) && !seen[one.key]);
      const found = aheadIn(items).filter((one) => one.sessionID === sessionID && !seen[one.key]);
      const missing = await unlisted(directory, sessionID, items, seen);
      const keys = [...ended, ...found].map(({ key }) => key).concat(missing.map(({ messageID }) => `request:${messageID}`));
      if (keys.length) await mark(directory, keys);
      return waiting.length || keys.length ? { text: note({ missing, waiting, ended, found }),
        metadata: { source: SOURCE, ...(pending.length ? { waiting: hashes } : {}) } } : undefined;
    },
    /** Sends a conversation that stops with something missing from the ledger one hidden note. Returns whether it goes on. */
    async stop(sessionID) {
      const directory = await mainFolder(sessionID);
      if (!directory) return false;
      const messages = await ctx.session.context({ sessionID }), model = messages.findLast((message) => message.type === "assistant")?.model;
      const sent = messages.findLastIndex((message) => message.metadata?.check === true);
      // Its own note started this turn, so it may not send another.
      if (sent >= 0 && !messages.slice(sent + 1).some((message) => message.type === "user" || (message.type === "synthetic" && message.metadata?.source !== SOURCE))) return false;
      const items = await live(await itemsIn(directory)), seen = await seenIn(directory);
      const gaps = (await gapsIn(directory, messages, items)).filter((gap) => !seen[gap.key] && (!gap.owners || gap.owners.includes(sessionID)));
      const name = model ? `${model.providerID}/${model.id ?? model.modelID}` : "unknown";
      const reply = messages.findLast((message) => message.type === "assistant")?.id;
      if (!reply || shared.counted.get(sessionID) !== reply) shared.counted.set(sessionID, reply), await count(name, gaps.map(({ kind }) => kind), true);
      if (!gaps.length || !checking) return false;
      console.error(`unbound ledger: ${sessionID} asked for ${gaps.map(({ kind }) => kind).join(", ")} (${name})`);
      await ctx.session.synthetic({ sessionID, text: checkNote(gaps, quiet), metadata: { source: SOURCE, check: true } });
      // Only now, so a note that didn't get through is sent the next time.
      await mark(directory, gaps.map(({ key }) => key));
      return true;
    },
    text: current,
    /**
     * Steps of this conversation's plans that nothing holds, each with a mark that it was brought up. A step comes up once.
     * When everything is `still`, the ones left over come up again after each step that got done, and not before.
     */
    async next(sessionID, still = true) {
      const directory = await mainFolder(sessionID);
      if (!directory) return [];
      const mine = (await live(await itemsIn(directory))).filter((item) => isLedger(item) && item.state === "open" && item.sessionID === sessionID), seen = await seenIn(directory);
      return mine.flatMap((item) => {
        const progress = `ready:${item.id}:${item.steps.filter((step) => OVER.has(step.state)).length} done`;
        return ready(item).map((step) => ({ text: step.text, key: `ready:${item.id}:${step.step}:${step.since}` }))
          .filter(({ key }) => !seen[key] || (still && !seen[progress]))
          .map(({ text, key }) => ({ text, mark: () => mark(directory, still ? [key, progress] : [key]) }));
      });
    },
    /** Whether the owner was asked something here that the ledger keeps, so a question in a reply is known. */
    async asks(sessionID) {
      const directory = await mainFolder(sessionID);
      return !!directory && waitingIn(await itemsIn(directory)).some((item) => item.sessionID === sessionID);
    },
    /** Promises get one finish check on a later idle, not a wake of their own. */
    async promises(sessionID, scheduled, waits) {
      const directory = await mainFolder(sessionID);
      if (!directory) return [];
      const items = (await itemsIn(directory)).flatMap((item) => {
        if (isLedger(item) || item.sessionID !== sessionID || item.state !== "promised") return [];
        // Without a timer of its own, only its date brings it back here. Its plan or the owner's card may hold it too.
        if (!item.automationID && (waits || item.ledger || !item.due || clock() < dateOf(item.due))) return [];
        const key = fingerprint(JSON.stringify([item.text, item.automationID, item.due]));
        return item.promiseNotice === key ? [] : [{ ...item, key }];
      });
      if (!items.length) return [];
      const planned = await scheduled();
      if (!Array.isArray(planned)) return [];
      // OpenCode forgets a timer that was deleted, and deleting it is how a wait ends.
      const over = (automationID) => {
        const timer = planned.find(({ id }) => id === automationID);
        return !timer || (timer.sessionID === sessionID && timer.status === "done" && !timer.running);
      };
      return (await live(items)).flatMap((item) => {
        if ((item.task && !item.ended) || (item.automationID && !over(item.automationID))) return [];
        const { key } = item;
        return [{ text: item.text, mark: () => locked(async () => {
          const saved = await itemOf(directory, item.id);
          if (saved?.state === "promised" && saved.text === item.text && saved.automationID === item.automationID &&
              saved.due === item.due && saved.sessionID === sessionID) await save({ ...saved, promiseNotice: key });
        }) }];
      });
    },
    /** Every project's unfinished requests and ledgers, for other plugins. A project whose folder is gone has nobody working on it. */
    async all() {
      const items = order((await values("open:")).filter((item) => !OVER.has(item.state) && existsSync(item.directory)));
      return plain({
        items: [...items.filter((item) => !isLedger(item)), ...waitingIn(items).filter(({ step }) => step)].map(({ id, directory, sessionID, state, text, ask, ledger, due, requestID, messageID, asked, at }) => ({ id, directory, sessionID, state, text: ask ?? text, request: text, ledger, due, requestID, messageID, at: at ?? asked })),
        ledgers: items.filter(isLedger).map(({ id, directory, sessionID, text, goal, due, steps = [], changed }) => ({ id, directory, sessionID, text, goal, due, changed, done: steps.filter((step) => step.state === "done").length, steps: steps.filter((step) => step.state !== "dropped").length })),
      });
    },
    /** One project's ledgers for the app. */
    async view(directory) {
      return plain(view({ goals: await goalsIn(directory), items: await live(await itemsIn(directory)), old: await archivedIn(directory) }));
    },
    /** What a look ahead finds, one entry for each conversation, for the plugin that owns the timers. */
    async ahead() {
      const items = (await values("open:")).filter((item) => !OVER.has(item.state) && existsSync(item.directory)), found = [];
      for (const one of aheadIn(await live(items))) if (!(await seenIn(one.directory))[one.key]) found.push(one);
      return [...Map.groupBy(found, ({ sessionID }) => sessionID)].map(([sessionID, all]) => ({ sessionID, directory: all[0].directory, keys: all.map(({ key }) => key), text: note({ found: all }) }));
    },
    markAhead: ({ directory, keys }) => mark(directory, keys),
    /** How often each model needed the check at the end of a turn. */
    counts: () => values("count:"),
  };
}
