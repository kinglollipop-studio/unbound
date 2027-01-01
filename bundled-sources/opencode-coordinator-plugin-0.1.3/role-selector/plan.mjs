// The plan of a ledger (see ledger.mjs): its steps, milestones, dates, decisions and risks, for work that can run for weeks.
// Only plain functions, so all of it can be tested without OpenCode.

export const STEP_STATES = ["todo", "running", "waiting", "done", "dropped"];
export const KINDS = ["decision", "risk"];
export const OVER = new Set(["done", "dropped"]);
export const WRITER_WAIT = "confirmation that the assigned task stopped";
const DAY = 86_400_000, MOST = 200;
const LINE = 120;
// How much of a plan stands in the list that every conversation sees. The tool shows the rest.
const NEXT = 4, NOTES = 4, SOON_DAYS = 3, MILESTONE_DAYS = 7, STUCK_DAYS = 2, LOOK_DAYS = 3, STILL_MINUTES = 30;
// "The worker says it is done" is what the check is for.
const HEARSAY = /^(the |its |my )?(worker|task|agent|subagent)\b.{0,40}\b(says|said|reports?|reported|finished|completed|done)\b[^,;:]{0,30}$/i;

export const brief = (text, max = LINE) => {
  const flat = String(text ?? "").replace(/\s+/g, " ").trim();
  return flat.length > max ? `${flat.slice(0, max - 1).toWellFormed()}…` : flat;
};
export const day = (at) => new Date(at).toISOString().slice(0, 10);

/** A date as the model writes it. A day without a time counts to its end when something is due, and from its start when a wait is over. */
export function dateOf(text, end) {
  const at = /^\d{4}-\d{2}-\d{2}$/.test(text)
    ? Date.parse(`${text}T${end ? "23:59:59.999" : "00:00"}`)
    : /^\d{4}-\d{2}-\d{2}T/.test(text) ? Date.parse(text) : NaN;
  const date = String(text).slice(0, 10);
  // Date.parse can roll an impossible day into the next month.
  if (Number.isNaN(at) || new Date(`${date}T00:00Z`).toJSON()?.slice(0, 10) !== date) {
    throw new Error(`"${text}" isn't a date. Write it as 2026-03-31, or 2026-03-31T17:00 with a time.`);
  }
  return at;
}

const openSteps = (item) => (item.steps ?? []).filter((step) => !OVER.has(step.state));
const openNotes = (item, kind) => (item.notes ?? []).filter((note) => note.kind === kind && !note.settled);
/** The steps that this one needs and that aren't done. A milestone needs everything since the one before it. */
function missing(steps, step) {
  const needs = new Set(step.needs);
  if (step.milestone) for (const one of steps.slice(0, steps.indexOf(step)).reverse()) {
    if (one.milestone) break;
    needs.add(one.step);
  }
  return steps.filter((one) => needs.has(one.step) && !OVER.has(one.state));
}
/** What can start now, in the order of the plan. */
export const ready = (item) => openSteps(item).filter((step) => step.state === "todo" && !step.writer && !missing(item.steps, step).length);
export const active = (item) => openSteps(item).filter((step) => step.writer || (step.state === "running" && !step.ended) || step.state === "waiting");

/** The plan with the steps that were sent. The others stay, so a short call can't lose any. `exists` says whether there is a task with an ID. */
export async function planned(old = [], inputs = [], exists = async () => true, now = Date.now()) {
  const steps = old.map((step) => ({ ...step }));
  const sent = [];
  for (const input of inputs) {
    let step = steps.find((one) => one.step === input.step);
    if (input.step !== undefined && !step) throw new Error(`There is no step ${input.step}. Leave the number out for a new step.`);
    if (!step) {
      step = { step: Math.max(0, ...steps.map((one) => one.step)) + 1, state: "todo" };
      const at = input.before === undefined ? -1 : steps.findIndex((one) => one.step === input.before);
      steps.splice(at < 0 ? steps.length : at, 0, step);
    }
    delete step.review;
    // Left by a version that asked for special proof.
    for (const key of ["external", "optional", "receipt", "confirmation", "completion", "verification", "ownerConfirmation"]) delete step[key];
    step.text = brief(input.text ?? step.text);
    if (!step.text) throw new Error("Say in `text` what the step is.");
    if (input.milestone !== undefined) step.milestone = input.milestone || undefined;
    if (input.needs) step.needs = input.needs;
    if (input.due !== undefined) step.due = input.due && dateOf(input.due, true) ? input.due : undefined;
    const fresh = input.task && input.task !== step.task;
    if (fresh && !(await exists(input.task))) throw new Error(`There is no task ${input.task}.`);
    // Models often say what a step waits for and leave out that it waits.
    const waits = String(input.waits ?? "").trim() && !OVER.has(step.state);
    const state = input.state ?? (fresh ? "running" : waits ? "waiting" : step.state), was = step.state, checked = String(input.checked ?? "").trim();
    if (state === "waiting") {
      step.waits = brief(input.waits ?? step.waits);
      if (!step.waits) throw new Error(`Step "${step.text}": say in \`waits\` what it waits for.`);
      if (input.until !== undefined) step.until = input.until && dateOf(input.until) ? input.until : undefined;
      if (input.owner !== undefined) step.owner = input.owner || undefined;
    } else delete step.waits, delete step.until, delete step.owner, delete step.messageID, delete step.asking, delete step.sessionID;
    if (state === "done" && was !== "done" && (!checked || HEARSAY.test(checked))) throw new Error(`Step "${step.text}": look at the result yourself, then say in \`checked\` what you looked at and what it showed.`);
    step.task = input.task ?? step.task;
    step.checked = state === "done" ? brief(checked || step.checked, 200) : undefined;
    if (state !== was) step.since = now;
    step.since ??= now;
    step.state = state;
    sent.push({ input, step });
  }
  if (steps.length > MOST) throw new Error(`A plan has at most ${MOST} steps. Make them bigger, or split the request.`);
  for (const { input, step } of sent) {
    for (const needed of input.needs ?? []) if (!steps.some((one) => one.step === needed) || needed === step.step) throw new Error(`There is no step ${needed} to wait for.`);
    const first = ["running", "done"].includes(step.state) && old.find((one) => one.step === step.step)?.state !== step.state ? missing(steps, step) : [];
    if (first.length) throw new Error(`Step ${step.step}, "${step.text}", needs ${first.map((one) => `${one.step} (${one.text})`).join(", ")} first. If it doesn't any more, change its \`needs\`.`);
  }
  return steps;
}

/** The decisions and risks with the ones that were sent. */
export function noted(old = [], inputs = [], now = Date.now()) {
  const notes = old.map((note) => ({ ...note }));
  for (const input of inputs) {
    let note = notes.find((one) => one.note === input.note);
    if (input.note !== undefined && !note) throw new Error(`There is no note ${input.note}. Leave the number out for a new one.`);
    if (!note) notes.push((note = { note: Math.max(0, ...notes.map((one) => one.note)) + 1, kind: input.kind ?? "decision", at: now }));
    note.text = brief(input.text ?? note.text, 200);
    note.why = brief(input.why ?? note.why, 200);
    if (!note.text || !note.why) throw new Error(note.kind === "risk" ? "Say in `text` what could go wrong, and in `why` what you do about it." : "Say in `text` what was decided, and in `why` the reason.");
    if (input.goals) note.goals = input.goals;
    if (input.steps) note.steps = input.steps;
    if (input.settled !== undefined) note.settled = input.settled || undefined;
  }
  return notes;
}

/** Marks the open steps that a changed or withdrawn decision shaped, so they are looked at again. `sent` are the steps that came in the same call. */
export function shaken(steps, before = [], after = [], sent = []) {
  const changed = after.filter((note) => note.kind === "decision" && before.some((old) => old.note === note.note && (old.text !== note.text || !!old.settled !== !!note.settled)));
  return steps.map((step) => {
    const note = changed.find((one) => one.steps?.includes(step.step));
    return note && !OVER.has(step.state) && !sent.includes(step.step) ? { ...step, review: `decision ${note.note} changed` } : step;
  });
}

const HOW = { todo: "to do", running: "under way", done: "done", dropped: "dropped" };
function stepLine(item, step) {
  const needs = step.state === "todo" ? missing(item.steps, step) : [];
  const how = step.writer === "active" ? HOW.running
    : step.writer === "unconfirmed" ? `waits for ${WRITER_WAIT}`
    : step.ended ? `its task ${step.ended}, not checked yet` : step.state === "waiting" ? `waits for ${step.owner ? "the owner: " : ""}${step.waits}${step.until ? `, until ${step.until}` : ""}` : HOW[step.state];
  return `  ${step.step}. [${how}] ${step.milestone ? "Milestone: " : ""}${step.text}${step.due && !OVER.has(step.state) ? `, due ${step.due}` : ""}${needs.length ? `, after ${needs.map((one) => one.step).join(", ")}` : ""}${step.task && !OVER.has(step.state) ? ` (${step.task})` : ""}${step.checked ? `: ${step.checked}` : ""}${step.review ? `. Look at it again, ${step.review}` : ""}`;
}
const noteLine = (note) => `  ${note.kind === "risk" ? "Risk" : "Decided"} ${day(note.at)} (note ${note.note}${note.settled ? ", settled" : ""}${note.goals?.length ? `, goal ${note.goals.join(", ")}` : ""}${note.steps?.length ? `, step ${note.steps.join(", ")}` : ""}): ${note.text}${note.kind === "risk" ? ". Then: " : ", because "}${note.why}`;

/**
 * The plan as text. `how` is "short" for the list every conversation sees: what moves, what can start, what is due and the
 * newest decisions. "open" has every open step, with each reached milestone as one line. "all" leaves nothing out.
 */
export function planText(item, how = "short") {
  const steps = item.steps ?? [], notes = item.notes ?? [], lines = [];
  if (item.goal) lines.push(`  Goal: ${item.goal}`);
  if (steps.length) {
    const open = openSteps(item), milestone = open.find((step) => step.milestone);
    lines.push(`  Plan: ${steps.filter((step) => step.state === "done").length} of ${steps.filter((step) => step.state !== "dropped").length} steps done${milestone ? `. Next milestone: ${milestone.text}${milestone.due ? `, due ${milestone.due}` : ""}` : ""}${open.length ? "" : ". If the owner has the result, archive it"}`);
    let shown;
    if (how === "short") {
      const start = ready(item).slice(0, NEXT);
      shown = open.filter((step) => step.state !== "todo" || step.writer || step.review || start.includes(step));
    } else if (how === "open") {
      // Once a milestone is reached, it stands for the steps before it.
      const reached = steps.findLastIndex((step) => step.milestone && step.state === "done");
      shown = steps.filter((step, index) => (index <= reached ? step.milestone || !OVER.has(step.state) : step.state !== "dropped"));
    } else shown = steps;
    lines.push(...shown.map((step) => stepLine(item, step)));
    const more = open.filter((step) => !shown.includes(step)).length;
    if (more) lines.push(`  and ${more} more open`);
  }
  const risks = openNotes(item, "risk"), decisions = openNotes(item, "decision");
  const kept = how === "all" ? notes : how === "open" ? [...risks, ...decisions] : [...risks.slice(-NOTES), ...decisions.slice(-NOTES)];
  lines.push(...kept.map(noteLine));
  if (how === "short" && risks.length + decisions.length > kept.length) lines.push(`  and ${risks.length + decisions.length - kept.length} older decisions and risks`);
  return lines.join("\n");
}

/**
 * What a look ahead finds in an unfinished item: a date that passed or comes close, a wait that is over or drags on, a plan
 * where nothing moves, and every few days the plan itself. The key stays the same while there is nothing new to say.
 */
export function ahead(item, now = Date.now()) {
  const found = [], add = (key, text) => found.push({ key: `${item.id}:${key}`, text });
  const open = openSteps(item);
  const when = (due, days) => (now > dateOf(due, true) ? "late" : now >= dateOf(due) ? "today" : now > dateOf(due, true) - days * DAY ? "soon" : undefined);
  // What was promised for a day, such as a reminder, comes up on that day and not before.
  const at = item.due && when(item.due, item.state === "promised" ? 0 : SOON_DAYS);
  if (at) add(`due:${item.due}:${at}`, { late: `It was due ${item.due}.`, today: "It is due today.", soon: `It is due ${item.due}.` }[at]);
  for (const step of open) {
    const name = `Step ${step.step}, "${step.text}",`;
    if (step.due) {
      const at = when(step.due, step.milestone ? MILESTONE_DAYS : SOON_DAYS), left = missing(item.steps, step);
      if (at === "late") add(`${step.step}:late:${step.due}`, `${name} was due ${step.due}.`);
      else if (at) add(`${step.step}:${at}:${step.due}`, `${name} is due ${at === "today" ? "today" : step.due}.${left.length ? ` Still open before it: ${left.slice(0, 6).map((one) => `${one.step}. ${one.text}`).join("; ")}.` : ""}`);
    }
    if (step.state === "waiting" && step.until && now >= dateOf(step.until)) add(`${step.step}:over:${step.until}`, `${name} waited for ${step.waits} until ${step.until}. See whether it is there.`);
    if (step.state === "waiting" && !step.until && now - step.since > STUCK_DAYS * DAY) add(`${step.step}:waits:${Math.floor((now - step.since) / (STUCK_DAYS * DAY))}`, `${name} has waited for ${step.waits} since ${day(step.since)}.`);
  }
  // `moved` is real time also where a test moves the days.
  for (const work of item.kind === "ledger" ? open : [item]) if (work.moved && Date.now() - work.moved > STILL_MINUTES * 60_000) add(`${work.step ?? 0}:still:${work.moved}`, `${work.step ? `Step ${work.step}, "${work.text}",` : `Its task`} has shown no progress for ${Math.round((Date.now() - work.moved) / 60_000)} minutes (${work.task}).`);
  const quiet = now - Math.max(item.changed ?? 0, ...open.map((step) => step.since ?? 0));
  if (item.state === "open" && item.steps?.length && !open.length) add(`over:${item.changed}`, "Every step is done, but it is still open. Archive it with its outcome, or add what is missing.");
  if (item.state === "open" && ready(item).length && !active(item).length && quiet > DAY / 2) add(`still:${item.changed}`, `Nothing is under way, and this can start: ${ready(item).slice(0, NEXT).map((step) => `${step.step}. ${step.text}`).join("; ")}.`);
  if (open.length > 5) {
    const round = Math.floor((now - (item.asked ?? now)) / (LOOK_DAYS * DAY));
    if (round) add(`look:${round}`, `${open.length} steps are open.`);
  }
  return found;
}
