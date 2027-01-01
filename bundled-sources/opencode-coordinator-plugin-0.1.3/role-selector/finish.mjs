// Looks at what a conversation leaves behind as it stops, and gives it one chance to finish the job.
// It only reads state: the checklist, what still runs, Git and the order of edits and commands. It never judges a reply,
// says nothing when all is well, and says nothing twice about the same state.

import { execFile } from "node:child_process";
import { QUIET_REPLY } from "./news.mjs";

export const SOURCE = "unbound-finish";
export const STEPS = "steps:";
const EDITS = new Set(["edit", "write", "patch"]);
// Text the owner reads needs no test run.
const PROSE = /\.(md|mdx|txt|rst|adoc)$/i;
// Commands that only look around or save work don't show that a change works.
const LOOKS = /^(git|gh|cd|ls|cat|pwd|echo|printf|head|tail|wc|stat|sleep|true|mkdir|cp|mv|which|export|set|grep|rg|find|sed)$/;

const status = (cwd) => new Promise((resolve) => execFile("git", ["-C", cwd, "status", "--porcelain"], {
  timeout: 5000, maxBuffer: 1 << 20, env: { ...process.env, GIT_OPTIONAL_LOCKS: "0", GIT_TERMINAL_PROMPT: "0" },
}, (error, stdout) => resolve(error ? [] : stdout.split("\n").filter(Boolean).map((line) => line.slice(3)))));

/** Whether a command runs something, instead of only looking around or saving work. */
export const runs = (command) => String(command ?? "").split(/&&|\|\||[;|\n]/).map((part) => part.trim().replace(/^(\w+=\S*\s+)+/, "").split(/\s+/)[0])
  .some((name) => name && !name.startsWith("#") && !LOOKS.test(name));

/** The files an edit changed, or a patch names. */
export const changed = ({ path, patchText } = {}) => (path ? [path] : [...String(patchText ?? "").matchAll(/^\*\*\* (?:Add|Update|Delete) File: (.+)$/gm)].map(([, name]) => name.trim()));

const list = (names) => names.slice(0, 8).map((name) => `- ${String(name).replace(/\s+/g, " ").slice(0, 160)}`).join("\n") + (names.length > 8 ? `\n- and ${names.length - 8} more` : "");

const HIDDEN = ` If the owner has already read what the steps wait for, or you only bring the checklist up to date, they need no second message: your whole reply is then exactly ${QUIET_REPLY}.`;

export const coordinatorNote = (steps, quietLines = false) => `<finish-check>\nThese steps are still open and have nothing known to hold them:\n${list(steps)}\n\nGo on with what you can do now. If a step has to wait, record what for and tell the owner in one line. If a step is done or no longer wanted, update its record${quietLines ? `.${HIDDEN}` : " and end with one short line that says so."} Never mention this note.\n</finish-check>`;

export const workerNote = ({ steps = [], untested = [], uncommitted = [] }) => `<finish-check>\n${[
  steps.length && `These steps on your checklist are still open:\n${list(steps)}\nDo what is left of your assignment now, and bring the checklist up to date. If a step has to stay open, say in your report why.`,
  untested.length && `You changed these files after the last command that could test them:\n${list(untested)}\nRun the check that fits, or say in your report what is untested and why.`,
  uncommitted.length && `Your worktree has changes that aren't committed:\n${list(uncommitted)}\nCommit what belongs to your assignment, or say in your report why it stays out.`,
].filter(Boolean).join("\n\n")}\n\nThen give your full report again, because the coordinator reads only your last reply. Never mention this note.\n</finish-check>`;

/** The steps of a checklist that are still to do. */
export const openOn = (todos) => (Array.isArray(todos) ? todos : []).filter((step) => !["completed", "cancelled"].includes(step.status)).map((step) => step.content);

export async function setupFinish(ctx, { quietLines = false, ledger } = {}) {
  // One copy of the plugin runs per folder, and a task can move to another folder.
  const edits = (globalThis[Symbol.for("unbound.finish")] ??= new Map());
  // A long task's checklist can leave its context in a compaction, so the last one is kept here and, for a restart, in storage.
  const lists = (globalThis[Symbol.for("unbound.finish.lists")] ??= new Map());

  await ctx.tool.hook("execute.after", async ({ sessionID, tool, input, status }) => {
    if (status !== "completed") return;
    if (tool === "todowrite") {
      const steps = openOn(input?.todos);
      lists.set(sessionID, steps);
      await (steps.length ? ctx.storage.set(STEPS + sessionID, steps) : ctx.storage.remove(STEPS + sessionID));
    }
    else if (EDITS.has(tool)) {
      const files = changed(input).filter((name) => !PROSE.test(name));
      if (files.length) edits.set(sessionID, new Set([...(edits.get(sessionID) ?? []), ...files]));
    } else if (tool === "shell" && runs(input?.command)) edits.delete(sessionID);
  });

  const send = async (sessionID, text) => {
    await ctx.session.synthetic({ sessionID, text, metadata: { source: SOURCE } });
    return true;
  };
  const noted = (messages, after) => messages.findLastIndex((message) => message.metadata?.source === SOURCE) > after;

  return {
    /** The open steps on a conversation's checklist, also when a compaction has hidden it. */
    async steps(sessionID, seen) {
      if (!lists.has(sessionID)) lists.set(sessionID, (await ctx.storage.get(STEPS + sessionID).catch(() => undefined)) ?? seen);
      return lists.get(sessionID);
    },
    forget: (sessionID) => (lists.delete(sessionID), ctx.storage.remove(STEPS + sessionID)),
    /** Sends a coordinator that stopped with open steps one note. `steps`, the plan's `ready` ones, `waits` and `told`, which says whether the owner already knows that a step waits, come from the updates module. */
    async coordinator({ sessionID, messages, steps: open, ready: plan = [], listed, waits, told }) {
      // The owner was told what this step waits for. Another note would only repeat it, after the news they came for.
      const steps = waits || noted(messages, listed) ? [] : open.filter((step) => !told?.(step));
      let inventory;
      const scheduled = () => (inventory ??= ctx.experimental.automation.list({ sessionID }).catch(() => undefined));
      const lastInput = messages.findLast(({ type }) => type === "user" || type === "synthetic");
      // Its own continuation must not queue the next batch.
      const promises = lastInput?.metadata?.source === SOURCE ? [] : (await ledger?.promises(sessionID, scheduled, waits).catch((error) => void console.error("unbound ledger:", error?.message ?? error)) ?? []).slice(0, 8);
      // The plan knows what holds a step, so a timer or a wait for something else doesn't.
      const ready = plan.filter(({ text }) => !told?.(text)).slice(0, 8);
      const planned = steps.length ? await scheduled() : [];
      // Plain checklist text has no schedule identity. Preserve its existing hold.
      const checklist = !Array.isArray(planned) || planned.some((item) => item.status === "active" && !item.action?.code?.includes("unbound_proactive_")) ? [] : steps;
      const next = [...new Set([...promises, ...ready].map(({ text }) => text).concat(checklist))];
      if (!next.length) return false;
      await send(sessionID, coordinatorNote(next, quietLines));
      for (const one of [...promises, ...ready]) await one.mark();
      return true;
    },
    /** Sends a worker that stopped with loose ends one note for each assignment. */
    async worker({ task, parent, messages, steps = [] }) {
      const untested = [...(edits.get(task.id) ?? [])];
      edits.delete(task.id);
      if (noted(messages, messages.findLastIndex((message) => message.type === "user"))) return false;
      const folder = task.location?.directory;
      // In a folder it shares with its coordinator, the changes may be someone else's.
      const uncommitted = folder && folder !== parent?.location?.directory ? await status(folder) : [];
      return steps.length || untested.length || uncommitted.length ? send(task.id, workerNote({ steps, untested, uncommitted })) : false;
    },
  };
}
