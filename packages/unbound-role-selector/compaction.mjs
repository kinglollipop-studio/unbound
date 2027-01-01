// Keeps earlier dialogue readable after OpenCode compacts it. A summary replaces everything before the latest messages,
// so this puts what the owner and the agent said back beside it. Long peer reports point to the original instead.

import { readdir, readFile, realpath, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { join, relative, sep } from "node:path";

import { amended, amendments } from "./amend.mjs";
import { ruling } from "./approvals.mjs";
import { isRoutine } from "./news.mjs";
import { notesFolder, plain } from "./notes.mjs";
import { isReaction } from "./reactions.mjs";

const PREFIX = "dialogue:";
const CHECKPOINT = "<conversation-checkpoint>";
const CHARS_PER_TOKEN = 4;
const SHARE = 0.12; // Of the model's context window, up to MAX_CHARS.
const MAX_CHARS = 160_000;
const CLIP = 8_000;
const PEER_EXCERPT = 360;
const READ_TOOL = "opencode_session_read";
const KEEP_CHECKPOINTS = 8;
const MAX_TASKS = 30;
const MAX_NOTES = 60;
const MESSAGE_DELETE = {
  id: "unbound.message-delete",
  methods: { list: { input: { type: "object", properties: { sessionID: { type: "string" } }, required: ["sessionID"] }, output: { type: "object" } } },
  events: {},
};
// OpenCode's personal workspace. OpenCode never loads these notes by itself.
const NOTES = join(process.env.XDG_DATA_HOME || join(homedir(), ".local/share"), "opencode/files/memory");

const stamp = (at) => `${new Date(at).toISOString().slice(0, 16).replace("T", " ")} UTC`;

/** Lists that are nice to have must never hold up or break a request. */
const within = (work, ms = 3000) => {
  let timer;
  return Promise.race([work, new Promise((resolve) => (timer = setTimeout(resolve, ms)))]).catch(() => undefined).finally(() => clearTimeout(timer));
};

const clip = (text) =>
  text.length <= CLIP ? text : `${text.slice(0, CLIP / 2).toWellFormed()}\n[… ${text.length - CLIP} characters left out …]\n${text.slice(-CLIP / 2).toWellFormed()}`;

const speaker = (metadata) => metadata?.sessionOrigin && metadata?.["unbound.owner"] !== true ? "other" : "user";
const messageIDOf = ({ messageID, id }) => messageID ?? id ?? null;

/** What people and the agent said in stored messages, the owner's reactions included, without tools or hidden notes. */
export function spoken(messages) {
  return messages.flatMap((message) => {
    const at = message.time?.created ?? 0;
    if (message.type === "user") {
      if (!message.text) return [];
      const who = speaker(message.metadata);
      return [{ messageID: message.id, who, at, text: message.text, ...(who === "other" ? { peerReport: true } : {}) }];
    }
    if (isReaction(message)) return [{ who: "user", at, text: message.text, reaction: true }];
    if (message.type !== "assistant") return [];
    return message.content.filter((part) => part.type === "text" && part.text.trim()).map((part) => ({ who: "assistant", at, text: part.text, id: message.id }));
  });
}

/** How many items are older than the text OpenCode kept beside the summary. */
export function older(items, kept) {
  // How OpenCode names each speaker there.
  const label = ({ who, reaction }) => (reaction ? "Synthetic context" : who === "assistant" ? "Assistant" : "User");
  let count = items.length;
  while (count && kept.includes(`[${label(items[count - 1])}]: ${items[count - 1].text}`)) count--;
  return count;
}

/**
 * The owner's reactions in the text OpenCode kept that the record doesn't have. One that starts the step that compacts,
 * as a thumbs up on a question can, is only ever there.
 */
export function missed(items, kept, at) {
  const known = items.slice(older(items, kept)).filter((item) => item.reaction).map((item) => item.text);
  return [...kept.matchAll(/^\[Synthetic context\]: (The owner (?:reacted|answered your question with|took back their) [^\n]*(?:\n> [^\n]*)*)/gm)].flatMap(([, text]) => {
    const index = known.indexOf(text);
    if (index < 0) return [{ who: "user", at, text, reaction: true }];
    known.splice(index, 1);
    return [];
  });
}

/** Apply attribution, amendments and excerpts once, before choosing how many rows to show. */
function dialogueRows(items, { child = false, sessionID = "", changes = [], canRead = false, losslessOnly = false } = {}) {
  const names = { user: child ? "Assignment" : "Owner", other: "Another conversation", assistant: "You" };
  return items.flatMap((item) => {
    if (losslessOnly && (typeof item.text !== "string" || !Number.isFinite(item.at) || Math.abs(item.at) > 8.64e15)) return [];
    const text = amended(item, changes);
    if ((item.who === "assistant" && isRoutine(text)) || (losslessOnly && text.length > CLIP)) return [];
    // Only stored messages with confirmed peer metadata have lookup IDs we can trust. Pending
    // prompts and old records predate that check, so they keep the previous rendering.
    const full = clip(text);
    const preview = canRead && item.peerReport && sessionID && /^msg_[A-Za-z0-9_-]+$/.test(item.messageID ?? "") && text.length > PEER_EXCERPT
      ? `${text.slice(0, PEER_EXCERPT).trimEnd().toWellFormed()}\n[… read full message ${item.messageID} …]` : full;
    const excerpt = preview.length < full.length;
    return [{ who: item.who, excerpt, text: `[${stamp(item.at)}] ${names[item.who]}: ${excerpt ? preview : full}`, messageID: messageIDOf(item) }];
  });
}

/** Old frozen rows have only their rendered time, speaker and words. Don't guess when
 * either side of the match is missing, shortened or duplicated. */
function legacyIDs(rows, items, options) {
  const key = ({ who, text }) => JSON.stringify([who, text]);
  const counts = new Map();
  for (const row of rows) {
    const match = key(row);
    counts.set(match, (counts.get(match) ?? 0) + 1);
  }
  const ids = new Map();
  for (const row of dialogueRows(items, { ...options, losslessOnly: true })) {
    const match = key(row);
    if (counts.get(match) === 1) ids.set(match, ids.has(match) ? null : row.messageID);
  }
  return (row) => row.excerpt ? null : ids.get(key(row));
}

/** The newest items that fit, oldest first. Messages to the agent get first call on half the room. */
function selectDialogue(lines, room, sessionID, keep) {
  const chosen = new Set();
  let left = room;
  const take = (wanted, floor) => {
    for (let index = lines.length - 1; index >= 0; index--) {
      if (chosen.has(index) || !wanted(lines[index])) continue;
      if (left - lines[index].text.length - 2 < floor) return;
      left -= lines[index].text.length + 2;
      chosen.add(index);
    }
  };
  take((item) => item.who !== "assistant", room / 2);
  take((item) => item.who === "assistant", 0);
  take((item) => item.who !== "assistant", 0);
  if (!chosen.size) return "";
  // Deletion only omits rows from the original selection. It does not free
  // room for older rows or change the wording of the rest of the block.
  const selected = lines.filter((_, index) => chosen.has(index));
  const shown = keep ? selected.filter(keep) : selected;
  if (!shown.length) return "";
  const note = chosen.size < lines.length ? "Some older messages are left out here." : "";
  const find = `Everything said and done in this conversation is still saved. If something from before isn't in view, find it before you answer, guess or say you don't know: in \`execute\`, call \`tools.opencode.session.search({ query: "a few distinctive words", sessionID: "${sessionID}" })\`, then \`tools.opencode.session.read\` with the messageID it returns. Leave out sessionID to search every chat in this project, your workers' included.`;
  const peer = selected.some(({ excerpt }) => excerpt)
    ? ` For an excerpt, read the complete message with \`tools.opencode.session.read({ sessionID: "${sessionID}", messageID: "the excerpt's message ID" })\`.` : "";
  return `<earlier-messages>\nEarlier dialogue, without tool calls or routine no-update replies. ${note && `${note} `}It was already handled unless the summary says otherwise. ${find}${peer}\n\n${shown.map(({ text }) => text).join("\n\n")}\n</earlier-messages>`;
}

export function render(items, room, options) {
  return selectDialogue(dialogueRows(items, options), room, options?.sessionID ?? "");
}

/** The conversation's tasks as they stood when it was compacted, open ones first. */
export function taskList(tasks, at, busy = globalThis[Symbol.for("unbound.updates")]?.busy) {
  const open = (task) => !task.outcome || task.outcome !== "succeeded" || !(task.metadata?.["unbound.resolved"] >= task.time?.idle);
  const state = ({ id, outcome }) => busy?.has(id) ? "working in the background" : ({ succeeded: "finished", failed: "failed", interrupted: "stopped" })[outcome] ?? "running or waiting";
  const shown = tasks.filter((task) => task.agent !== "explore" && task.agent !== "proactive")
    .sort((a, b) => open(b) - open(a) || (b.time?.updated ?? 0) - (a.time?.updated ?? 0)).slice(0, MAX_TASKS);
  if (!shown.length) return "";
  const lines = shown.map((task) => `- ${task.title} (${task.id}): ${state(task)}${open(task) ? "" : ", and its result was reported"}`);
  return `<tasks>\nThis conversation's tasks at ${stamp(at)}, open ones first. They may have moved on since. Read one with \`tools.opencode.session.read\`. A task that finished doesn't mean that the owner's request is done.\n\n${lines.join("\n")}\n</tasks>`;
}

/** The names and first lines of the general notes and this project's own, newest first. What other projects noted stays with them. */
export async function noteList(folder = NOTES, project = "", { notesBySession = false, projectID } = {}) {
  const wanted = plain(project ?? "");
  const id = notesBySession && typeof projectID === "string" && /^ses_[a-zA-Z0-9]+$/.test(projectID) ? projectID : undefined;
  const allowed = (name) => {
    const [top, owner, rest] = name.split(sep);
    if (!name.endsWith(".md")) return false;
    if (top.toLowerCase() !== "projects") return true;
    if (!rest) return false;
    return notesBySession ? owner === id : !!wanted && plain(owner) === wanted;
  };
  const root = await realpath(folder).catch(() => undefined);
  const names = root ? (await readdir(folder, { recursive: true }).catch(() => [])).filter(allowed) : [];
  const checked = (await Promise.all(names.map(async (name) => {
    const real = await realpath(join(folder, name)).catch(() => undefined);
    return real?.startsWith(root + sep) && allowed(relative(root, real)) ? { name, real, at: (await stat(real).catch(() => undefined))?.mtimeMs ?? 0 } : undefined;
  }))).filter(Boolean);
  const newest = checked.sort((a, b) => b.at - a.at).slice(0, MAX_NOTES);
  const lines = await Promise.all(newest.map(async ({ name, real }) => {
    const text = await readFile(real, "utf8").catch(() => "");
    const first = text.match(/^description:\s*(.+)$/m)?.[1] ?? text.split("\n").map((line) => line.replace(/^[#\-*\s]+/, "")).find(Boolean) ?? "";
    return `- ${name}: ${first.slice(0, 120).toWellFormed()}`;
  }));
  return lines.length ? `<saved-notes>\nNotes saved in ${folder}. Read the ones that bear on what you do next.\n\n${lines.join("\n")}\n</saved-notes>` : "";
}

/** The name and project folder of the main conversation a conversation or one of its tasks belongs to. */
async function projectOf(ctx, sessionID) {
  let session = await ctx.session.get({ sessionID });
  while (session?.parentID) session = await ctx.session.get({ sessionID: session.parentID });
  const sidebar = session?.metadata?.["unbound.sidebar"];
  return {
    project: sidebar ? session.title ?? undefined : undefined,
    projectID: sidebar && !sidebar.primary ? session.id : undefined,
  };
}

/** Adds the block in front of the recent text, or at the end of the checkpoint. */
export function insert(checkpoint, block) {
  const recent = checkpoint.indexOf("</summary>\n\n<recent-context>\n");
  const at = recent < 0 ? checkpoint.lastIndexOf("\n</conversation-checkpoint>") : recent + "</summary>\n".length;
  return at < 0 ? checkpoint : `${checkpoint.slice(0, at)}\n${block}${recent < 0 ? "" : "\n"}${checkpoint.slice(at)}`;
}

const textPart = (message) => message.content.findIndex((part) => part.type === "text" && part.text.startsWith(CHECKPOINT));

/**
 * Keeps one record per conversation:
 *   items        what was said, oldest first
 *   checkpoints  for each compaction, how many items it covers beyond its recent text (`count`), and how many
 *                existed when it was made (`base`), and its frozen notes, tasks, dialogue rows and per-model budgets. Items after
 *                `base` are read again from the conversation.
 *   changes      what the agent has updated in its earlier messages. A checkpoint keeps how many there were, so its text stays the same
 *   dialogueBudgets  last measured budget per model in this conversation, for the next checkpoint if lookup fails
 *   pending      a summary has started, so the next compaction will hide the messages in view
 */
export async function setupDialogue(ctx, { ledger, notesBySession = false } = {}) {
  const queues = new Map();
  const prompts = new Map();
  const abort = new AbortController();

  const load = async (sessionID) => (await ctx.storage.get(PREFIX + sessionID)) ?? { items: [], checkpoints: [], pending: false };

  const removedFor = async (sessionID) => {
    const result = await within(Promise.resolve().then(() => ctx.rpc?.(MESSAGE_DELETE)?.list?.({ sessionID })));
    if (result?.available === true && Array.isArray(result.removedIDs) && result.removedIDs.length
      && result.removedIDs.every((id) => typeof id === "string" && id.length))
      return new Set(result.removedIDs);
  };

  /** One change at a time per conversation. A failure leaves the request as OpenCode built it. */
  const locked = (sessionID, work) => {
    const next = (queues.get(sessionID) ?? Promise.resolve()).then(work).catch((error) => console.error("unbound compaction:", error?.message ?? error));
    queues.set(sessionID, next);
    return next.finally(() => queues.get(sessionID) === next && queues.delete(sessionID));
  };

  async function sync(sessionID, record, pending) {
    const messages = await ctx.session.context({ sessionID });
    const compaction = messages.find((message) => message.type === "compaction" && message.status === "completed");
    const known = record.checkpoints.findIndex((checkpoint) => checkpoint.id === compaction?.id);
    if (compaction && known < 0) {
      const kept = compaction.metadata?.recent ?? "";
      const reactions = missed(record.items, kept, compaction.time?.created ?? Date.now());
      // A message delivered in the step that compacted was never in view here, only in the text OpenCode kept.
      for (const item of prompts.get(sessionID) ?? []) if (kept.includes(`[User]: ${item.text}`)) record.items.push(item);
      record.items.push(...reactions);
      prompts.delete(sessionID);
      const [found, notes, asked] = await Promise.all([
        within(ctx.session.list?.({ parentID: sessionID, archived: false, limit: 200 })),
        within((async () => {
          const { project, projectID } = await projectOf(ctx, sessionID);
          const folder = await notesFolder(ctx).catch(() => undefined) ?? ctx.options?.notes;
          return noteList(folder, project, { notesBySession, projectID });
        })()),
        within(Promise.resolve(ledger?.(sessionID))),
      ]);
      // Written down once, so every later request repeats the same text and can reuse the prompt cache.
      record.checkpoints.push({ id: compaction.id, count: older(record.items, kept), base: record.items.length, changes: record.changes?.length ?? 0, tasks: taskList(found?.data ?? [], Date.now()), notes: notes ?? "", ledger: asked ? `<ledger>\nAs it stood at ${stamp(Date.now())}. ${asked}\n</ledger>` : "" });
      trim(record);
    } else {
      // The owner can undo back past a compaction.
      record.checkpoints.length = known + 1;
    }
    const said = spoken(messages);
    // A prompt that isn't in view yet is still waiting to be delivered.
    const waiting = (prompts.get(sessionID) ?? []).filter((item) => !said.some((other) => other.text === item.text && other.at >= item.at - 1000));
    prompts.set(sessionID, waiting);
    record.items = [...record.items.slice(0, record.checkpoints.at(-1)?.base ?? 0), ...said];
    record.changes = [...(record.changes ?? []).slice(0, record.checkpoints.at(-1)?.changes ?? 0), ...amendments(messages)];
    record.pending = pending;
    await ctx.storage.set(PREFIX + sessionID, record);
  }

  /** Drops what no later request could include. */
  function trim(record) {
    let room = MAX_CHARS * 2;
    const last = record.checkpoints.at(-1);
    let start = last.count;
    while (start > 0 && (room -= Math.min(record.items[start - 1].text.length, CLIP) + 40) > 0) start--;
    record.items.splice(0, start);
    for (const checkpoint of record.checkpoints) {
      checkpoint.count = Math.max(0, checkpoint.count - start);
      checkpoint.base = Math.max(0, checkpoint.base - start);
    }
    record.checkpoints = record.checkpoints.slice(-KEEP_CHECKPOINTS);
  }

  const modelKey = ({ providerID, id }) => JSON.stringify([providerID, id]);
  const roomFor = (window) => Math.min(MAX_CHARS, Math.floor(window * SHARE * CHARS_PER_TOKEN));

  async function measureRoom({ providerID, id }) {
    const models = await within(Promise.resolve().then(() => ctx.model.list()));
    const limit = models?.data?.find((model) => model.providerID === providerID && model.id === id)?.limit;
    const window = limit?.input || limit?.context;
    return Number.isFinite(window) && window > 0 ? roomFor(window) : undefined;
  }

  async function canReadEarlier(event, session, items) {
    if (!event.tools?.execute || !items.some(({ peerReport, text }) => peerReport && text.length > PEER_EXCERPT)) return false;
    const result = await within(Promise.resolve().then(() => Promise.all([
      ctx.tool?.list(), ctx.agent?.get({ agentID: event.agent }),
    ])));
    const [tools, found] = result ?? [];
    const agent = found?.data ?? found;
    if (!agent || !tools?.some(({ id }) => id === READ_TOOL)) return false;
    const rules = [...(agent.permissions ?? []), ...(session.permissions ?? [])];
    return ruling(rules, READ_TOOL, "*")?.effect !== "deny";
  }

  /** The same edit for normal and summary requests, so a summary reuses the prompt cache. */
  const add = async (event, session, summarizing) => {
    const index = event.messages.findIndex((message) => message.role === "user" && textPart(message) >= 0);
    if (index < 0 && !summarizing) return;
    await locked(event.sessionID, async () => {
      const record = await load(event.sessionID);
      const message = event.messages[index];
      if (summarizing || !record.checkpoints.some((checkpoint) => checkpoint.id === message.id))
        await sync(event.sessionID, record, summarizing);
      if (!message) return;
      const checkpoint = record.checkpoints.find((checkpoint) => checkpoint.id === message.id);
      if (!checkpoint) return;
      const key = modelKey(event.model);
      const existing = Array.isArray(checkpoint.dialogue?.rows) ? checkpoint.dialogue : undefined;
      const options = () => ({ child: !!session.parentID, sessionID: event.sessionID, changes: record.changes?.slice(0, checkpoint.changes) });
      let budget = existing?.budgets[key];
      if (!existing || budget === undefined) {
        // Freeze rows before sending any projection. Persist a model's budget on first use so a
        // switch to a smaller model can omit rows, and switching back selects the original bytes.
        const items = record.items.slice(0, checkpoint.count);
        const [measured, canRead] = await Promise.all([measureRoom(event.model), existing ? false : canReadEarlier(event, session, items)]);
        if (measured !== undefined) (record.dialogueBudgets ??= {})[key] = measured;
        budget = measured ?? record.dialogueBudgets?.[key];
        // Freeze rows even on a catalog failure, but do not pin a guessed budget. Without
        // a measurement, this request uses the native checkpoint and the next one tries again.
        if (!existing || budget !== undefined) {
          const rows = existing?.rows ?? dialogueRows(items, { ...options(), canRead });
          const budgets = { ...existing?.budgets };
          if (budget !== undefined) budgets[key] = budget;
          checkpoint.dialogue = { rows, budgets };
          await ctx.storage.set(PREFIX + event.sessionID, record);
        }
      }
      let said = "";
      if (budget !== undefined) {
        const rows = checkpoint.dialogue.rows;
        const removed = rows.length ? await removedFor(event.sessionID) : undefined;
        let keep;
        if (removed) {
          const legacyID = rows.some((row) => row.messageID === undefined && !row.excerpt)
            ? legacyIDs(rows, record.items.slice(0, checkpoint.count), options()) : () => null;
          // Project from the frozen originals every time, so Undo restores the same words.
          keep = (row) => !removed.has(row.messageID === undefined ? legacyID(row) : row.messageID);
        }
        said = selectDialogue(rows, budget, event.sessionID, keep);
      }
      const block = [checkpoint.notes, checkpoint.ledger, checkpoint.tasks, said].filter(Boolean).join("\n\n");
      if (!block) return;
      const at = textPart(message);
      event.messages[index] = { ...message, content: message.content.map((part, n) => (n === at ? { ...part, text: insert(part.text, block) } : part)) };
    });
  };

  // From the first summary until the conversation compacts, keep up with what is said. Later it can't be read.
  await ctx.session.hook("experimental.step", (event) =>
    locked(event.sessionID, async () => {
      const record = await load(event.sessionID);
      if (record.pending) await sync(event.sessionID, record, true);
    }));

  await ctx.session.hook("prompt", (event) => {
    const { text } = event.prompt;
    if (!text) return;
    const item = { messageID: event.messageID, who: speaker(event.metadata), at: Date.now(), text };
    prompts.set(event.sessionID, [...(prompts.get(event.sessionID) ?? []).slice(-19), item]);
  });

  (async () => {
    for await (const { data } of ctx.event.subscribe({ types: ["session.deleted"], signal: abort.signal })) {
      if (abort.signal.aborted) return;
      prompts.delete(data.sessionID);
      await locked(data.sessionID, () => ctx.storage.remove(PREFIX + data.sessionID));
    }
  })().catch((error) => abort.signal.aborted || console.error("unbound compaction:", error?.message ?? error));

  /** What was said before the newest compaction. */
  const earlier = async (sessionID) => {
    const { items, checkpoints } = await load(sessionID);
    const before = items.slice(0, checkpoints.at(-1)?.base ?? 0);
    const removed = before.length ? await removedFor(sessionID) : undefined;
    return removed ? before.filter((item) => !removed.has(messageIDOf(item))) : before;
  };
  return { add, earlier, stop: () => abort.abort() };
}
