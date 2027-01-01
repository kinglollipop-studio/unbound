import { filterMessages, hideGroup, recentText, rewriteRecent, rewriteTitle } from "./history.mjs";
import { nativeReader } from "./native.mjs";

import rpc, { id } from "./rpc.mjs";

const validSession = (id) => id.startsWith("ses_");
const validMessage = (id) => id.startsWith("msg_");
const sameLocation = (info, location) => info?.location?.directory === location.directory &&
  (info.location.workspaceID ?? "") === (location.workspaceID ?? "");
const key = (sessionID) => `removed:${sessionID}`;
const empty = () => ({ revision: 0, removals: [] });
const result = (record, available = true) => ({
  available, revision: record.revision,
  removedIDs: [...new Set(record.removals.flatMap((row) => row.ids))],
  rootIDs: record.removals.map((row) => row.root),
});

// All location instances of this package share the same plugin storage.
const writes = new Map();
function serialize(sessionID, work) {
  const job = (writes.get(sessionID) ?? Promise.resolve()).catch(() => {}).then(work);
  writes.set(sessionID, job);
  return job.finally(() => { if (writes.get(sessionID) === job) writes.delete(sessionID); });
}

export default {
  id,
  async setup(ctx) {
    const api = ctx.app.version === "2.6.7" ? nativeReader(ctx.options?.origin) : undefined;
    const preserved = typeof ctx.options?.preservedMessagesKey === "string" ? Symbol.for(ctx.options.preservedMessagesKey) : undefined;
    const load = async (sessionID) => (await ctx.storage.get(key(sessionID))) ?? empty();
    const blocked = () => result(empty(), false);
    const notes = new Set();
    const ranges = new Map();
    function warn(sessionID, messageID, reason) {
      const key = `${sessionID}/${messageID}/${reason}`;
      if (notes.has(key)) return;
      if (notes.size >= 128) notes.delete(notes.values().next().value);
      notes.add(key);
      console.warn(`${id}: ${reason} (${sessionID}, ${messageID})`);
    }

    const healthy = async () => api ? api.available().catch(() => false) : false;
    let registration;
    const modify = (deleting) => (input) => serialize(input.sessionID, async () => {
      const { sessionID, messageID, revision } = input;
      try {
        if (!validSession(sessionID) || !validMessage(messageID)) return { ...blocked(), status: "not_found" };
        if (!(await healthy())) return { ...blocked(), status: "unavailable" };
        let info;
        try { info = await ctx.session.get({ sessionID }); } catch { return { ...blocked(), status: "not_found" }; }
        if (!info) return { ...blocked(), status: "not_found" };
        if (!sameLocation(info, ctx.location)) return { ...blocked(), status: "unavailable" };
        const old = await load(sessionID);
        const has = old.removals.some(({ root }) => root === messageID);
        if (has === deleting) return { ...result(old), status: "unchanged" };
        if (revision !== old.revision) return { ...result(old), status: "conflict" };
        if (deleting && await api.busy(sessionID)) return { ...result(old), status: "busy" };
        const history = deleting ? await api.history(sessionID, messageID) : [];
        const ids = deleting ? hideGroup(history, messageID) : undefined;
        if (deleting && !ids) return { ...result(old), status: "not_found" };
        if (deleting && history.slice(1).some((row) => row.type === "compaction" && row.status === "completed" &&
          (row.native?.messages !== undefined || (!row.metadata?.keepID && row.metadata?.recent))))
          return { ...result(old), status: "unsupported" };
        if (deleting && await api.busy(sessionID)) return { ...result(old), status: "busy" };
        const record = {
          revision: old.revision + 1,
          removals: deleting ? [...old.removals, { root: messageID, ids }] : old.removals.filter(({ root }) => root !== messageID),
        };
        await ctx.storage.set(key(sessionID), record);
        await registration.events.emit("changed", { sessionID }).catch(() => warn(sessionID, messageID, "change event unavailable"));
        return { ...result(record), status: "ok" };
      } catch {
        warn(sessionID, messageID, "could not change message visibility");
        return { ...blocked(), status: "unavailable" };
      }
    });

    async function loadRange(sessionID, cpID, keepID) {
      const cacheKey = `${sessionID}/${cpID}/${keepID}`;
      if (ranges.has(cacheKey)) return ranges.get(cacheKey);
      const history = await api.history(sessionID, keepID);
      const from = history.findIndex((row) => row.id === keepID);
      const end = history.findIndex((row) => row.id === cpID);
      if (from < 0 || end <= from || history[end].type !== "compaction" || history[end].status !== "completed") return undefined;
      const rows = history.slice(from, end);
      // Keep only the compacted rendering, never cached attachments or full tool output.
      const entries = rows.map((row) => ({ id: row.id, type: row.type, rendered: recentText(row) }));
      if (entries.reduce((size, row) => size + row.rendered.length, 0) <= 256_000) {
        if (ranges.size >= 16) ranges.delete(ranges.keys().next().value);
        ranges.set(cacheKey, entries);
      }
      return entries;
    }

    async function shape(sessionID, messages, hidden, isolated = false) {
      const visible = filterMessages(messages, hidden);
      const checkpoint = visible.find((m) => m.role === "user" && m.metadata?.keepID && m.content.some((part) =>
        part.type === "text" && part.text.startsWith("<conversation-checkpoint>\n")));
      // Only projected compaction messages carry this metadata. Do not rewrite a quoted tag in someone's chat.
      const keep = checkpoint?.metadata?.keepID;
      if (!keep || !checkpoint?.id) return visible;
      try {
        const rows = await loadRange(sessionID, checkpoint.id, keep);
        if (!rows) {
          warn(sessionID, checkpoint.id, "could not verify checkpoint source");
          return visible;
        }
        const candidates = isolated ? rows.filter((row) => !["synthetic", "skill", "location-switched"].includes(row.type)) : undefined;
        const content = checkpoint.content.map((part) => {
          if (part.type !== "text" || !part.text.startsWith("<conversation-checkpoint>\n")) return part;
          const text = rewriteRecent(part.text, rows, hidden) ??
            (candidates ? rewriteRecent(part.text, candidates, hidden) : undefined);
          if (text === undefined) warn(sessionID, checkpoint.id, "checkpoint did not match; left unchanged");
          return text === undefined || text === part.text ? part : { ...part, text };
        });
        return content.every((part, index) => part === checkpoint.content[index]) ? visible
          : visible.map((message) => message === checkpoint ? { ...message, content } : message);
      } catch {
        warn(sessionID, checkpoint.id, "could not read checkpoint source");
        return visible;
      }
    }

    if (api) {
      for (const name of ["context", "compaction", "generate"]) await ctx.session.hook(name, async (event) => {
        try {
          const { removedIDs } = result(await load(event.sessionID));
          if (!removedIDs.length) return;
          const hidden = new Set(removedIDs);
          // Some isolation plugins restore a previously captured message-only snapshot after
          // our hook. Apply the same removal to that snapshot, never its tools or system.
          const snapshots = preserved && globalThis[preserved];
          const baseline = snapshots instanceof WeakMap ? snapshots.get(event) : undefined;
          event.messages = await shape(event.sessionID, event.messages, hidden);
          if (Array.isArray(baseline?.messages)) baseline.messages = await shape(event.sessionID, baseline.messages, hidden, true);
        } catch {
          warn(event.sessionID, "-", "could not apply message visibility");
        }
      });
      await ctx.session.hook("title", async (event) => {
        try {
          const { removedIDs } = result(await load(event.sessionID));
          if (!removedIDs.length) return;
          const hidden = new Set(removedIDs);
          const [first, rows, info] = await Promise.all([
            api.firstUser(event.sessionID),
            ctx.session.context({ sessionID: event.sessionID }),
            ctx.session.get({ sessionID: event.sessionID }),
          ]);
          const [message] = event.messages;
          if (event.messages.length !== 1 || message?.role !== "user" || message.content.length !== 1 || message.content[0].type !== "text") {
            warn(event.sessionID, "-", "title input did not match; left unchanged");
            return;
          }
          const [part] = message.content;
          const changed = rewriteTitle(part.text, first, rows, info?.title, hidden);
          if (changed === undefined) warn(event.sessionID, "-", "title input did not match; left unchanged");
          else if (changed !== part.text) event.messages = [{ ...message, content: [{ ...part, text: changed }] }];
        } catch {
          warn(event.sessionID, "-", "could not apply title visibility");
        }
      });
    }

    registration = await ctx.rpc.register(rpc, {
      async list({ sessionID }) {
        try {
          if (!validSession(sessionID) || !(await healthy())) return blocked();
          const info = await ctx.session.get({ sessionID });
          return sameLocation(info, ctx.location) ? result(await load(sessionID)) : blocked();
        } catch { return blocked(); }
      },
      delete: modify(true),
      restore: modify(false),
    });
    const stop = new AbortController();
    (async () => {
      for await (const { data } of ctx.event.subscribe({ types: ["session.deleted"], signal: stop.signal })) {
        if (stop.signal.aborted) break;
        await serialize(data.sessionID, () => ctx.storage.remove(key(data.sessionID)))
          .catch(() => warn(data.sessionID, "-", "could not clean up message visibility"));
      }
    })().catch(() => {});
    return () => stop.abort();
  },
};