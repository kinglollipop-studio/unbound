// Fewer messages, each worth reading. A model has to end every turn with text, so a turn that only moved the work along
// ends in <quiet>…</quiet>. The app doesn't show that as a message and no alert goes out for it. In exchange, this tells
// the coordinator when the last worker of a batch is in, because by then it has answered each report on its own.

import { fromOwner, isAnswer } from "./reactions.mjs";
import { childPages, confirmChildRows, SERVER_STARTED, workerCutOff, workerRunning } from "./workers.mjs";

const PREFIX = "news:";
export const WRAP = "unbound-wrap-up";
export const MOVING = "unbound-movement";
export const UNHEARD = "unbound-unheard";
export const EARLIER = "unbound-earlier";
export const QUIET_REPLY = "<quiet>No update.</quiet>";
// One worker's result is its own news.
const BATCH = 2;
const needsWrap = (tasks) => tasks.length >= BATCH || tasks.some(({ cutOff }) => cutOff);
const LINGER = 10 * 60_000;

/** Match the app: on a finished reply, only one complete tag enclosing the entire reply hides it. */
const quietBody = (text) => /^<quiet>((?:(?!<\/quiet>)[\s\S])*)<\/quiet>$/i.exec(String(text ?? "").trim())?.[1];
export const isQuiet = (text) => quietBody(text) !== undefined;
export const isRoutine = (text) => String(text ?? "").trim() === QUIET_REPLY;
export const visible = (text) => isQuiet(text) ? "" : String(text ?? "").trim();

/** Bookkeeping at the end of a turn must not replace its owner-facing reply. */
export function withoutChecks(messages) {
  let hidden = false;
  return messages.filter((message) => {
    if (message.type === "synthetic" && message.metadata?.source === "unbound-ledger" && message.metadata.check === true) hidden = true;
    else if (["idle", "user", "synthetic"].includes(message.type)) hidden = false;
    return !hidden;
  });
}

const textParts = (message) => (message.type === "assistant" ? message.content ?? [] : []).filter((part) => part.type === "text").map((part) => part.text);
// OpenCode's Claude provider hands over what a model wrote before a tool call as a thought. On other models it is a message.
const isThought = (message) => message.model?.providerID === "claude-agent" && message.content?.some((part) => part.type === "tool");
/** What the owner reads of a message. */
export const readable = (message, show = visible) => isThought(message) ? "" : textParts(message).map(show).filter(Boolean).join("\n");
/** Alerts preserve non-routine payloads even if an older client still hides their tags. */
export const alertText = (message) => readable(message, (text) => isRoutine(text) ? "" : String(quietBody(text) || text || "").trim());
/** Button labels and requests are offers, not reports of completed work. */
export const resultWords = (message) => readable(message).split(/\r?\n/)
  .filter((line) => !/^\s*<quick_action\b[^<>]*>[^<>]*<\/quick_action>\s*$/i.test(line)).join("\n").trim();
const isOwner = (message) => fromOwner(message) || isAnswer(message);
const spoke = (message) => calls(message, "question").some(({ state }) => state?.status === "completed")
  || (message.finish !== "tool-calls" && !message.content?.some(({ type }) => type === "tool") && Boolean(readable(message)));
const taskTitle = ({ title }) => title || "Untitled task";
export function taskReference(task, parentID, section) {
  if (task?.parentID !== parentID || !task?.id || task.time?.archived || typeof task.title !== "string" || !task.title.trim() || /[\r\n]/.test(task.title)) return;
  return { section, childID: task.id, titleAtReport: task.title };
}

/** The app can only pick a task when the title in this note identifies one child. */
export function taskLinks(references) {
  const rows = references.filter(Boolean);
  const key = ({ titleAtReport }) => titleAtReport.trim().toLowerCase();
  const owners = new Map(), items = [], seen = new Set();
  for (const row of rows) {
    const title = key(row);
    if (!owners.has(title)) owners.set(title, row.childID);
    else if (owners.get(title) !== row.childID) owners.set(title, null);
  }
  for (const row of rows) {
    const id = `${row.section}:${row.childID}`;
    if (!row.section || owners.get(key(row)) !== row.childID || seen.has(id)) continue;
    items.push(row);
    if (items.length === 200) break;
    seen.add(id);
  }
  return items.length ? { "unbound.taskLinks": { version: 1, items } } : {};
}
const resultDetail = (line, title) => {
  const text = line.trim().replace(/^[-*•]\s+/, "").replaceAll("**", "");
  const label = `${String(title || "Untitled task").trim()}:`;
  return text.toLowerCase().startsWith(label.toLowerCase()) ? text.slice(label.length).trim() : "";
};
export const resultLine = (reply, title) => reply.split("\n").some((line) => Boolean(resultDetail(line, title)));
const wrapWords = (message) => message.type === "assistant"
  && message.content?.every((part) => part.type !== "tool" || ["question", "todowrite", "ledger"].includes(part.name)) ? resultWords(message) : "";
const hasResult = (note, message) => (note?.metadata?.tasks ?? []).some((title) => resultLine(wrapWords(message), title));
const wrapAnswer = (message) => !message.error && message.finish !== "tool-calls" &&
  (wrapWords(message) || isRoutine(readable(message, (text) => String(text ?? "").trim())));

const plain = (text, length) => String(text ?? "").replace(/\s+/g, " ").trim().slice(0, length);
const calls = (message, name) => (message.type === "assistant" ? message.content ?? [] : []).filter((part) => part.type === "tool" && part.name === name);
/** Begins what a card call gets back when overview.mjs holds it. */
export const REFUSED = "The card isn't open yet";
export const LINK_REFUSED = "Use the real link or leave it out, then call question again. Don't mention this note.";
// A card the owner answered with a message fails with that message. One that was held back or not allowed never reached them.
const closed = ({ state }) => state?.status === "completed" || (state?.status === "error" && state.error?.message !== LINK_REFUSED
  && !state.error?.message?.includes(REFUSED) && !/^Permission denied/.test(state.error?.message));

/** The questions of the cards since the last wrap-up that the owner left open. */
export function leftOpen(messages) {
  const since = messages.slice(messages.findLastIndex((message) => message.metadata?.source === WRAP) + 1);
  return since.flatMap((message) => calls(message, "question")).filter(closed)
    .flatMap(({ state }) => (state.input?.questions ?? []).filter((_, at) => !state.metadata?.answers?.[at]?.length))
    .map(({ header, question }) => `${plain(header, 40)}: ${plain(question, 160)}`);
}

/** Whether the wrap-up asked for last was written and the conversation then moved on, with a card or a message from the owner. Its turn can go on for hours, so the end of the turn is no sign. */
export function wrappedUp(messages) {
  const note = messages.findLastIndex((message) => message.metadata?.source === WRAP);
  const since = withoutChecks(messages.slice(note + 1));
  const at = since.findIndex((message) => hasResult(messages[note], message));
  return at >= 0 && since.slice(at).some((message) => isOwner(message) || calls(message, "question").some(closed));
}

const REMIND = (open) => `\n\nThe owner left these open on an earlier card:\n${open.map((one) => `- ${one}`).join("\n")}\nThey don't go on a card again unless the work can't go on without them. Instead, the wrap-up ends with one line that names each of them that is still open, such as "Still open from before: the logo and the price of Rust."`;

const endStatus = (task) => task.cutOff ? "interrupted by the server restart; no result recorded" :
  task.outcome === "failed" ? "failed" : "reported back";
const interruptedText = (text) => /\b(interrupted|cut off|stopped early)\b/i.test(text) &&
  /\b(?:no|without (?:a |any )?)(?:\s*(?:verified|completed|recorded))?\s+results?\b/i.test(text);
const endedIntro = (tasks) => tasks.some(({ cutOff }) => cutOff) ?
  "These workers ended or were interrupted:" : "These have ended since your last wrap-up:";
const interruptPrompt = (tasks) => tasks.some(({ cutOff }) => cutOff) ?
  ' For a worker cut off by a restart, write "Interrupted; no result recorded." on its own titled line. Do not report it as a success.' : "";
export const wrapNote = (tasks, open = []) => `<wrap-up>\nNo worker is running any more. ${endedIntro(tasks)}\n${tasks.map((task) => `- ${taskTitle(task)}: ${endStatus(task)}`).join("\n")}\n\nIf you hand out the next piece of building now, carry on and leave the wrap-up for the end. A test or build that only runs or waits is no reason to put it off. Otherwise give one short wrap-up. Answer the owner first if they wrote. Start with "Needs you" and what they should do, or say "Nothing needs you right now." Put new failures before the wins. Under "Done" give verified changes since the last update, not old wins. End with "Still working" only for work you know is active. Put each new result or failure on its own line, starting with the native task title verbatim in plain prose and a colon.${interruptPrompt(tasks)} Don't shorten a title, invent a link or guess a status. Ask for urgent decisions right away; put other choices that only the owner can make on a card after the wrap-up.${open.length ? REMIND(open) : ""}\n\nNever mention this note.\n</wrap-up>`;
// Which message starts a turn isn't known yet at its first step, so this names both cases.
const MOVES = `<still-running>\nOther workers are still running. If the owner wrote to you, answer them. If this turn only brought routine movement and nothing for the owner, its whole final text is exactly ${QUIET_REPLY}. A failure, result the owner asked to see, or decision for them is never routine movement. Never mention this note.\n</still-running>`;

/** Whether a wrap-up was asked for and hasn't been written, so a question card has to wait for it. */
export function owesWrapUp(messages) {
  const asked = messages.findLastIndex((message) => message.metadata?.source === WRAP);
  return asked >= 0 && !messages.slice(asked + 1).some((message) => message.type === "idle" || hasResult(messages[asked], message) || isOwner(message));
}

export const unheardNote = "<unheard>\nThe owner wrote to you, and your turn ended without anything they can read. Tell them now, in a sentence or two, what you would have said: the answer, or what you started for them. Only if their message really needs no words, such as a plain thank you, end with a quiet line again. Never mention this note.\n</unheard>";

const EARLIER_NOTE = "<earlier-message>\nThe owner wrote again before you said anything about their message before that, so all they have is an emoji at most. Your next reply covers both: answer the new one, and say in a sentence what you started or found for the earlier one. Never mention this note.\n</earlier-message>";

/** Whether the owner wrote and has read nothing back. It is asked once for each message. */
export function unheard(messages) {
  const since = messages.slice(messages.findLastIndex(isOwner) + 1);
  if (since.length === messages.length || since.some(({ metadata }) => metadata?.source === UNHEARD)) return false;
  const last = since.findLast((message) => message.type === "assistant");
  const text = textParts(last ?? {}).join("\n").trim();
  return (isQuiet(text) || (!text && last?.finish === "stop")) && !since.some((message) => spoke(message) || readable(message));
}

/** Whether the owner wrote again before anything they could read. A thumbs-up on the first message then stays its only answer. */
export function passedOver(messages) {
  const at = messages.findLastIndex(isOwner), before = messages.slice(0, Math.max(at, 0)).findLastIndex(isOwner);
  return before >= 0 && !messages.slice(before + 1).some((message) => spoke(message) || message.type === "idle" || message.metadata?.source === EARLIER);
}

/** `busy` says whether something a task left running will wake it again soon. A server it forgot, or a script that waits for a permission, must not hold up the wrap-up. */
export function setupNews(ctx, { ignoreAgents = [], busy = () => false, backgroundActive = () => false, quietLines = false } = {}) {
  const counts = (task) => !ignoreAgents.some((name) => String(task.agent ?? "").startsWith(name));
  const read = (sessionID) => ctx.storage.get(PREFIX + sessionID);
  const write = (sessionID, state) => ctx.storage.set(PREFIX + sessionID, state);
  const drop = (sessionID) => ctx.storage.remove(PREFIX + sessionID);

  const snapshot = (tasks) => tasks.map(({ id, time, cutOff }) => ({ id, idle: time.idle, ...(cutOff ? { cutOff } : {}) }));
  const keepTiming = ({ since, nativeStart }) => nativeStart ? { since, nativeStart } : { since };
  const inBatch = (batch, task) => batch?.some(({ id, idle }) => id === task.id && idle === task.time.idle) === true;
  const unreported = (state, tasks) => tasks.filter((task) => !inBatch(state.prior, task));
  const covered = (tasks, batch) => tasks.filter((task) => task.outcome === "succeeded" && inBatch(batch, task));
  const admitted = (messages, state) => messages.findLastIndex((message) => message.metadata?.source === WRAP && message.metadata?.at === state.noted);
  const announced = (messages, state, tasks) => {
    const note = admitted(messages, state);
    if (note < 0) return [];
    const batch = tasks.filter((task) => inBatch(state.batch, task));
    return covered(tasks, state.batch).filter((task) => {
      const title = taskTitle(task);
      return batch.filter((one) => taskTitle(one).toLowerCase() === title.toLowerCase()).length === 1
        && withoutChecks(messages.slice(note + 1)).some((message) => resultLine(wrapWords(message), title));
    });
  };
  const accountedAfter = (messages, state, ended, includeOrdinary = true) => {
    const prior = new Map((state.prior ?? []).map((task) => [task.id, task]));
    const reminded = new Map((state.reminded ?? []).map((task) => [task.id, task]));
    const pending = state.batch ?? [];
    const note = admitted(messages, state);
    const replies = note >= 0 && pending.some(({ cutOff }) => cutOff)
      ? withoutChecks(messages.slice(note + 1)).filter(wrapAnswer) : [];
    const interrupted = replies.length ? ended.filter((task) => task.cutOff && inBatch(pending, task)) : [];
    const lines = replies.flatMap((message) => wrapWords(message).split("\n"));
    for (const entry of pending) {
      if (entry.cutOff) {
        if (!replies.length) continue;
        const task = interrupted.find((row) => inBatch([entry], row));
        const priorAnswer = reminded.get(entry.id)?.idle === entry.idle;
        const said = task && interrupted.filter((row) => taskTitle(row).toLowerCase() === taskTitle(task).toLowerCase()).length === 1 &&
          lines.some((line) => interruptedText(resultDetail(line, taskTitle(task))));
        // Give a missed or ambiguous interruption one more chance. Admission
        // alone doesn't count, and a later execution of the same child is new.
        if (!priorAnswer && !said) {
          reminded.set(entry.id, entry);
          continue;
        }
        reminded.delete(entry.id);
      } else if (!includeOrdinary || note < 0) continue;
      prior.set(entry.id, entry);
    }
    return { prior: [...prior.values()], reminded: [...reminded.values()] };
  };

  async function look(sessionID, { since, nativeStart }, full = false) {
    const rows = new Map();
    let running = false, complete = false, pages = 0, count = 0;
    const record = async (data) => {
      const statuses = await Promise.all(data.map(async (task) => counts(task) &&
        (workerRunning(task) || (Date.now() - (task.time?.idle ?? 0) < LINGER && await busy(task.id)))));
      data.forEach((task, i) => {
        // A child updated during the scan can reappear later. Keep its latest row once.
        rows.delete(task.id);
        rows.set(task.id, { task, running: statuses[i] });
      });
      if (statuses.some(Boolean)) running = true;
    };
    for await (const page of childPages(ctx, sessionID)) {
      if (page.data.length) pages++;
      count += page.data.length;
      await record(page.data);
      complete = page.complete;
      if (running && !full) break;
    }
    if (!running && complete) {
      const current = await confirmChildRows(ctx, sessionID, pages, count);
      if (current) {
        rows.clear();
        await record(current);
      }
    }
    // Keep the note's existing newest-first order.
    const tasks = [...rows.values()].reverse();
    // A pre-upgrade, pre-restart batch kept only the handler's timestamp, so
    // none of its unclosed pre-restart work can safely be excluded by that time.
    const legacyRecovery = !nativeStart && since < SERVER_STARTED;
    const ended = tasks.filter(({ task, running }) => counts(task) && !running).map(({ task }) => {
      if (!workerCutOff(task)) return task;
      // Track this interruption by the start of the lost execution, not the
      // previous turn's result. This row is only for the wrap-up's accounting.
      return { ...task, cutOff: true, outcome: undefined, time: { ...task.time, idle: task.time.busy } };
    }).filter((task) => (task.time?.idle ?? 0) >= since || (legacyRecovery && task.cutOff));
    return { running, ended, listed: tasks.map(({ task }) => task), complete };
  }

  return {
    /** A worker of a main conversation starts. The first one opens a batch. */
    async started(task) {
      if (!counts(task) || await read(task.parentID)) return;
      const start = task.time?.busy;
      await write(task.parentID, start ? { since: start, nativeStart: true } : { since: Date.now() - 1 });
    },

    /** What a main conversation should be told before this step, or undefined. */
    async step(sessionID, first = false, deferredOnly = false, activity) {
      let state = await read(sessionID);
      if (!state || (deferredOnly && !state.deferred)) return;
      if (state.noted) {
        const messages = await ctx.session.context({ sessionID });
        if (admitted(messages, state) < 0) {
          if (!first) return;
          // A reservation is not an admitted note. Retry only on a new execution.
          const { noted, batch, ...waiting } = state;
          state = waiting;
        } else {
          if (!wrappedUp(messages)) return;
          // What ended after the wrap-up was asked for is a new batch, and the owner hasn't read about it yet.
          const { covered: told = [] } = state;
          // Already-covered replies need their complete inventory, even while another worker runs.
          const ended = (await look(sessionID, state, true)).ended;
          state = { ...keepTiming(state), covered: snapshot([...covered(ended, told), ...announced(messages, state, ended)]),
            ...accountedAfter(messages, state, ended) };
        }
        await write(sessionID, state);
      }
      const { running, ended, listed, complete } = await look(sessionID, state);
      if (running) {
        if (!first || !quietLines) return;
        // The existing lifecycle check can use older background hints. Links need a current native execution
        // observed by this plugin, not just a completed report or a loose busy flag.
        const direct = new Set(listed.filter((task) => task.parentID === sessionID && !task.time?.archived).map(({ id }) => id));
        const canLink = complete && activity && [...activity.blocked].every((id) => direct.has(id));
        const links = canLink ? taskLinks(listed.map((task) => {
          const active = counts(task) && activity.running.has(task.id) && !activity.blocked.has(task.id)
            && workerRunning(task);
          return taskReference(task, sessionID, active ? "working" : undefined);
        })) : {};
        // The app needs fresh working links on each reply. With no links,
        // the same admitted rule already covers this batch until a checkpoint.
        if (!links["unbound.taskLinks"]) {
          const messages = await ctx.session.context({ sessionID }).catch(() => []);
          const last = messages.findLast((message) => (message.type === "compaction" && message.status === "completed") ||
            (message.type === "synthetic" && [MOVING, WRAP].includes(message.metadata?.source)));
          if (last?.metadata?.source === MOVING && last.metadata.since === state.since && last.text === MOVES) return;
        }
        return { text: MOVES, metadata: { source: MOVING, since: state.since, ...links } };
      }
      const batch = unreported(state, ended);
      if (!needsWrap(batch)) return;
      const note = wrapNote(batch, leftOpen(await ctx.session.context({ sessionID })));
      const at = Date.now();
      await write(sessionID, { ...state, deferred: false, noted: at, batch: snapshot(batch) });
      const done = new Set(batch.filter((task) => task.outcome === "succeeded" && !backgroundActive(task.id)).map(({ id }) => id));
      const links = complete ? taskLinks(listed.map((task) => taskReference(task, sessionID, done.has(task.id) ? "done" : undefined))) : {};
      return { text: note, metadata: { source: WRAP, at, tasks: batch.map(taskTitle), ...links } };
    },

    /** A main conversation stops. Returns the tasks its wrap-up covered, so none is brought up again. */
    async stopped(sessionID) {
      const state = await read(sessionID);
      if (!state) return [];
      const interrupted = state.noted && state.batch?.some(({ cutOff }) => cutOff);
      const { running, ended } = await look(sessionID, state, !!(state.covered?.length || interrupted));
      const told = covered(ended, state.covered);
      // It went on with the next piece, so the batch isn't over.
      if (running) {
        if (state.noted || state.covered) {
          const progress = interrupted ? accountedAfter(await ctx.session.context({ sessionID }), state, ended, false) :
            { prior: state.prior ?? [], reminded: state.reminded ?? [] };
          await write(sessionID, { ...keepTiming(state), ...progress });
        }
        return told.map(({ id }) => id);
      }
      if (!state.noted && needsWrap(unreported(state, ended))) return told.map(({ id }) => id);
      if (state.noted) {
        const messages = await ctx.session.context({ sessionID });
        if (admitted(messages, state) < 0) {
          const { noted, batch, ...waiting } = state;
          // Keep this batch eligible; only an admitted late note can suppress a later wrap-up.
          await write(sessionID, waiting);
          return told.map(({ id }) => id);
        }
        told.push(...announced(messages, state, ended));
        const next = { ...keepTiming(state), ...accountedAfter(messages, state, ended) };
        const remaining = unreported(next, ended);
        if (needsWrap(remaining)) {
          // An omitted interruption can be brought up on the next real turn.
          // Only new endings may trigger another turn on their own.
          next.deferred = needsWrap(remaining.filter((task) => !inBatch(state.batch, task)));
          await write(sessionID, next);
          return [...new Set(told.map(({ id }) => id))];
        }
      }
      await drop(sessionID);
      return [...new Set(told.map(({ id }) => id))];
    },

    /** What to add before a step when the owner's earlier message was passed over. */
    async earlier(sessionID) {
      return passedOver(await ctx.session.context({ sessionID })) ? { text: EARLIER_NOTE, metadata: { source: EARLIER } } : undefined;
    },

    /** Asks for a reply the owner can read when theirs got only a quiet line or none. Returns whether it did. */
    async answered(sessionID) {
      if (!unheard(await ctx.session.context({ sessionID }))) return false;
      await ctx.session.synthetic({ sessionID, text: unheardNote, metadata: { source: UNHEARD } });
      return true;
    },

    /** Whether a routine result can wait for the wrap-up, because other work goes on. */
    async waits(sessionID) {
      const state = await read(sessionID);
      return Boolean(state) && (await look(sessionID, state)).running;
    },
    drop,
  };
}
