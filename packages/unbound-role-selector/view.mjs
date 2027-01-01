// A project's ledgers as the app shows them. Everything here is for the owner to read, so numbers of steps stay out.

import { OVER, WRITER_WAIT } from "./plan.mjs";

const REQUEST = { open: "open", waiting: "owner", promised: "open", parked: "parked" }, OLD = 50;
const stoppedEarly = (work) => work.ended === "stopped early";
const stoppedReason = (work) => stoppedEarly(work) ? "Its task stopped early." : undefined;
const stepState = (step) => step.writer === "active" ? "working" : step.writer === "unconfirmed" ? "waiting"
  : step.state === "waiting" ? (step.owner ? "owner" : "waiting") : step.state === "todo" ? "open" : step.state === "running" ? (stoppedEarly(step) ? "waiting" : "working") : "done";
const reason = (step) => step.writer === "unconfirmed" ? WRITER_WAIT
  : step.state === "waiting" ? step.waits : undefined;
const stepView = (step) => ({
  id: step.step, title: step.text, state: stepState(step), sessionID: step.task,
  reason: reason(step) ?? stoppedReason(step) ?? (step.state === "running" && step.ended ? "Its result is being checked" : undefined), until: step.until, due: step.due, messageID: step.messageID,
});

/** The steps under the milestone they lead to. What comes after the last milestone has a part without a title. */
function parts(steps) {
  const found = [];
  let before = [], reached = true;
  const add = (milestone) => {
    const done = milestone ? milestone.state === "done" : before.every((step) => step.state === "done");
    found.push({
      id: milestone?.step, title: milestone?.text, state: done ? "done" : reached ? "now" : "ahead", due: milestone?.due,
      reason: milestone && reason(milestone), steps: before.map(stepView),
    });
    if (!done) reached = false;
    before = [];
  };
  for (const step of steps.filter(({ state }) => state !== "dropped")) step.milestone ? add(step) : before.push(step);
  if (before.length) add();
  return found;
}

const ledgerView = (item) => ({
  id: item.id, title: item.text, goal: item.goal, due: item.due, goals: item.goals ?? [], state: "open", sessionID: item.sessionID, changed: item.changed,
  milestones: parts(item.steps ?? []),
  ...Object.fromEntries([["decisions", "decision"], ["risks", "risk"]].map(([name, kind]) => [name, (item.notes ?? []).filter((note) => note.kind === kind && !note.settled).map((note) => ({ id: note.note, title: note.text, [kind === "risk" ? "plan" : "why"]: note.why, goals: note.goals ?? [], at: note.at }))])),
});
/** `items` are the unfinished ones, `old` the archived ones. */
export function view({ goals, items, old }) {
  const over = old.sort((a, b) => b.changed - a.changed).map((item) => ({ id: item.id, kind: item.kind, title: item.text, state: item.state, outcome: item.proof, goals: item.goals, ended: item.changed }));
  const ledgers = items.filter(({ kind, state }) => kind === "ledger" && !OVER.has(state)).sort((a, b) => a.asked - b.asked);
  return {
    goals: goals.filter(({ state }) => state !== "dropped").map(({ goal, text, horizon, state, due }) => ({ id: goal, title: text, horizon, state, due })),
    ledgers: ledgers.map(ledgerView),
    // Only a stored external wait keeps a task open. The visual plan also calls
    // a stopped or unconfirmed writer "waiting"; neither is such a dependency.
    taskWaits: ledgers.flatMap(({ steps = [] }) => steps
      .filter((step) => step.state === "waiting" && !step.owner && step.task && (step.waits || step.until))
      .map((step) => ({ sessionID: step.task, reason: step.waits, until: step.until }))),
    // A request with a ledger is shown there.
    requests: items.filter(({ kind, ledger }) => kind !== "ledger" && !ledger).sort((a, b) => a.asked - b.asked)
      .map((item) => ({ id: item.id, title: item.text, state: item.task && item.state === "open" && !stoppedEarly(item) ? "working" : REQUEST[item.state], reason: item.ask ?? stoppedReason(item), due: item.due, sessionID: item.sessionID, messageID: item.messageID ?? item.requestID, taskID: item.task })),
    archive: over.slice(0, OLD), archived: over.length,
  };
}
