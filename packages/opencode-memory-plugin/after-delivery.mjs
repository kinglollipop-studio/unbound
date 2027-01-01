import { AsyncLocalStorage } from "node:async_hooks";

const marker = "unbound.hindsight.delivered";
const waitMs = 125;
const maxEntries = 128;
const maxSessions = 64;
const maxLocations = 128;
const emptyRefresh = "<hindsight_page_refresh>\nNo Hindsight pages yet; hindsight_reflect answers from this project's raw memory.\n</hindsight_page_refresh>";

// OpenCode delivers agent prompts as user messages too. Check the admitted
// metadata, after the sender hook has run, and keep unlabelled owner input.
function fromAgent(metadata) {
  return metadata?.["unbound.owner"] !== true &&
    (metadata?.sessionOrigin?.sessionID || metadata?.["unbound.from"]?.kind === "agent");
}

function recallPrompt(history) {
  const latest = history.findLast((message) => message.type === "user" || message.type === "idle");
  if (latest?.type !== "user") return;
  if (!fromAgent(latest.metadata)) return latest;
  // A follow-up can arrive in the same delivery as the opening brief. Never
  // mistake the first retained message after a checkpoint for the first ever.
  if (history.some((message) => message.type === "idle" || (message.type === "compaction" && message.status === "completed")
      || (message.type === "user" && !fromAgent(message.metadata)))) return;
  return history.find((message) => message.type === "user");
}

async function waitBriefly(pending) {
  let timeout;
  try {
    await Promise.race([pending, new Promise((resolve) => { timeout = setTimeout(resolve, waitMs); })]);
  } finally {
    clearTimeout(timeout);
  }
}

/** Adapt the reviewed upstream callback; never start it from OpenCode's pre-admission hook. */
export function afterDelivery(ctx) {
  const invocation = new AsyncLocalStorage();
  // A settings save recreates the plugin, not the conversation. Retain the
  // same bounded, in-memory lookup state per location, including pending work.
  const scope = JSON.stringify([ctx.location?.workspaceID, ctx.location?.directory, ctx.options?.package]);
  const locations = ctx.location?.directory
    ? globalThis[Symbol.for("unbound.hindsight.delivery")] ??= new Map()
    : new Map();
  const { entries, sessions } = locations.get(scope) ?? { entries: new Map(), sessions: new Map() };
  const keep = () => {
    locations.delete(scope);
    if (locations.size >= maxLocations) locations.delete(locations.keys().next().value);
    locations.set(scope, { entries, sessions });
  };
  const keyFor = (sessionID, id) => `${sessionID}/${id}`;

  function room(cache, limit, canEvict) {
    if (cache.size < limit) return true;
    for (const [key, value] of cache) {
      if (!canEvict(value)) continue;
      cache.delete(key);
      return true;
    }
    return false;
  }

  function addReady(event, allowNew = false) {
    keep();
    const messages = event.messages;
    const after = new Map();
    let emptyShown = false;
    for (const [i, message] of messages.entries()) {
      if (message.role !== "user" || message.metadata?.[marker] !== event.sessionID) continue;
      const key = keyFor(event.sessionID, message.id);
      const entry = entries.get(key);
      if (!entry?.block) continue;
      if (!entry.anchor && allowNew && sessions.get(event.sessionID)?.latest === message.id) {
        // If a tool has already run, the original prompt is in the provider's
        // prefix. Deliver the memory after the result, then replay it there.
        const at = messages.findLastIndex(({ id }) => id);
        if (at < i) continue;
        // Decide once, before the first delivery. A later request must replay
        // exactly what was shown, even if it only includes part of the history.
        if (emptyShown) {
          if (entry.block === emptyRefresh) entry.block = "";
          else if (entry.block.endsWith(`\n\n${emptyRefresh}`)) entry.block = entry.block.slice(0, -emptyRefresh.length - 2);
          if (!entry.block) continue;
        }
        entry.anchor = messages[at].id;
        let end = at;
        while (messages[end + 1]?.role === "tool") end++;
        entry.results = end - at;
      }
      if (!entry.anchor) continue;
      if (entry.block.includes("<hindsight_page_refresh>") || entry.block.includes("<hindsight_pages>"))
        emptyShown = entry.block.endsWith(emptyRefresh);
      if (entry.anchor === message.id) {
        messages[i] = { ...message, content: [...message.content, { type: "text", text: entry.block }] };
      } else {
        after.set(entry.anchor, entry);
      }
    }
    if (!after.size) return;
    const replay = [];
    for (let i = 0; i < messages.length; i++) {
      const message = messages[i];
      replay.push(message);
      const entry = after.get(message.id);
      if (!entry) continue;
      for (let n = 0; n < entry.results && messages[i + 1]?.role === "tool"; n++) replay.push(messages[++i]);
      replay.push({ role: "user", content: [{ type: "text", text: entry.block }] });
    }
    event.messages = replay;
  }

  function select(sessionID, session, id) {
    if (!session || session.latest === id) return;
    const previous = entries.get(keyFor(sessionID, session.latest));
    if (previous && !previous.anchor) {
      previous.superseded = true;
      previous.block = undefined;
    }
    session.latest = id;
  }

  async function context(event, recall) {
    if (!event.messages.some((message) => message.role === "user" && message.metadata?.[marker] === event.sessionID)) return;
    keep();
    const { sessionID } = event;
    try {
      // Synthetic messages can also have the wire role "user". Only the native transcript identifies actual user input.
      const history = await ctx.session.context({ sessionID });
      const latest = recallPrompt(history);
      let session = sessions.get(sessionID);
      if (!session && room(sessions, maxSessions, (item) => !item.tail)) {
        session = {};
        sessions.set(sessionID, session);
      }
      select(sessionID, session, latest?.id);
      if (session && latest?.metadata?.[marker] === sessionID &&
          event.messages.some((message) => message.role === "user" && message.id === latest.id &&
            message.metadata?.[marker] === sessionID)) {
        const { id, text, metadata } = latest;
        const key = keyFor(sessionID, id);
        if (!entries.has(key) && room(entries, maxEntries, (item) => !item.pending)) {
          const entry = {};
          entries.set(key, entry);
          // The upstream callback updates a per-session cache file. Serialize its work within that session,
          // without making this or any later model request wait beyond its own small optional window.
          const task = Promise.resolve(session.tail).then(async () => {
            if (session.latest !== id || entry.superseded) return;
            // Only an actual worker's opening brief qualifies, never a peer
            // prompt that happened to open a coordinator conversation.
            if (fromAgent(metadata) && !(await ctx.session.get({ sessionID }))?.parentID) return;
            // Remember only the attempt, not recalled text, so a replay or cache eviction won't recall twice.
            const attempt = `delivered/${key}`;
            if (await ctx.storage.get(attempt) === true || session.latest !== id || entry.superseded) return;
            await ctx.storage.set(attempt, true);
            if (session.latest !== id || entry.superseded) return;
            const capture = { sessionID, blocks: [] };
            await invocation.run(capture, () => recall({ sessionID, messageID: id, prompt: { text }, metadata }));
            if (session.latest === id && !entry.superseded) entry.block = capture.blocks.join("\n\n");
          }).catch(() => {
            // Optional memory must not fail a model turn or replay the network query.
          }).finally(() => {
            entry.pending = undefined;
            if (session.tail === task) session.tail = undefined;
          });
          entry.pending = session.tail = task;
          await waitBriefly(task);
        }
      }
    } catch {
      // If native history is unavailable, don't guess the current turn or inject any unseen block.
      const session = sessions.get(sessionID);
      select(sessionID, session, undefined);
    }
    addReady(event, true);
  }

  return {
    async hook(name, callback, ...options) {
      if (name !== "prompt") return ctx.session.hook(name, callback, ...options);
      await ctx.session.hook("prompt", (event) => {
        event.metadata = { ...event.metadata, [marker]: event.sessionID };
      }, ...options);
      await ctx.session.hook("context", (event) => context(event, callback));
      // Compaction can read memory already shown in this context, but must not insert a late block or start recall.
      return ctx.session.hook("compaction", (event) => addReady(event));
    },
    async synthetic(input) {
      const capture = invocation.getStore();
      if (capture?.sessionID === input.sessionID && input.description === "Hindsight memory" && input.resume === false) {
        capture.blocks.push(input.text);
        return;
      }
      return ctx.session.synthetic(input);
    },
  };
}
