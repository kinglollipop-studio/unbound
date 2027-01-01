// OpenCode v2.6.7 renders the recent block after loading the raw rows from keepID.
// Render that exact ordered range and require a complete match before changing it.
const join = (items) => items.filter(Boolean).join("\n\n");
const attached = ({ mime, name }) => `[Attached ${mime}${name === undefined ? "" : `: ${name}`}]`;

function truncateTool(value) {
  if (value.length <= 1250) return value;
  let end = 0;
  let count = 0;
  for (const char of value) {
    if (count++ === 1250) break;
    end += char.length;
  }
  return end === value.length ? value : `${value.slice(0, end)}\n[truncated]`;
}

export function recentText(message) {
  if (typeof message.rendered === "string") return message.rendered;
  switch (message.type) {
    case "user":
      return [
        ...(message.skills ?? []).flatMap(({ name, text }) => text === undefined ? [] : [`[Skill activated: ${name}]\n${text}`]),
        `[User]: ${message.text}`,
        ...(message.files ?? []).map(({ name, mime, source }) =>
          `[Attached ${mime}: ${name ?? (source.type === "uri" ? source.uri : "inline attachment")}]`),
      ].join("\n");
    case "assistant":
      return message.content.flatMap((part) => {
        if (part.type === "text") return [`[Assistant]: ${part.text}`];
        if (part.type !== "tool") return [];
        const { input, status, content, error } = part.state;
        const call = `[Assistant tool call]: ${part.name}(${typeof input === "string" ? input : JSON.stringify(input)})`;
        if (status === "completed") return [call, `[Tool result]: ${truncateTool(content.map((p) => p.type === "text" ? p.text : attached(p)).join("\n"))}`];
        if (status === "error") return [call, `[Tool error]: ${error.message}`];
        return [call];
      }).join("\n");
    case "synthetic": return `[Synthetic context]: ${message.text}`;
    case "skill": return `[Skill activated: ${message.name}]\n${message.text}`;
    case "location-switched": return `[User]: The working directory has been changed to ${message.location.directory}.`;
    case "shell":
      return message.metadata?.background === true ? "" : `[Shell]: ${message.command}\n${truncateTool(message.output?.output ?? "")}`;
    default: return "";
  }
}

const recentBlock = (text) => text ? `\n\n<recent-context>\n${text}\n</recent-context>` : "";

export function rewriteRecent(text, rows, hidden) {
  const kept = rows.filter((row) => !hidden.has(row.id));
  if (kept.length === rows.length) return text;
  const before = recentBlock(join(rows.map(recentText)));
  const after = recentBlock(join(kept.map(recentText)));
  if (before === after) return text;
  const at = text.indexOf(before);
  // The full rendered block must occur exactly once. Neither a person's quoted tag nor
  // an identical message elsewhere authorizes a replacement.
  if (at < 0 || text.indexOf(before, at + before.length) !== -1) return undefined;
  const tail = text.slice(at + before.length);
  if (!text.slice(0, at).includes("\n</summary>") || !(tail === "\n</conversation-checkpoint>" || tail.startsWith("\n\n")))
    return undefined;
  return text.slice(0, at) + after + tail;
}

export function hideGroup(rows, id) {
  const at = rows.findIndex((row) => row.id === id);
  const first = rows[at];
  if (!first || !["user", "assistant"].includes(first.type)) return undefined;
  const ids = [id];
  const settled = (row) => row.time?.completed != null && !row.content.some((part) =>
    part.type === "tool" && !["completed", "error"].includes(part.state.status));
  if (first.type === "assistant") return settled(first) ? ids : undefined;
  for (const row of rows.slice(at + 1)) {
    if (row.type === "idle" || row.type === "user") break;
    if (row.type !== "assistant") continue;
    if (!settled(row)) return undefined;
    ids.push(row.id);
  }
  return ids;
}

export function filterMessages(messages, hidden) {
  let callIDs = new Set();
  let changed = false;
  const result = messages.flatMap((message) => {
    const removed = hidden.has(message.id);
    // Stock lowers results directly after their assistant message. Don't use a
    // session-wide set of call IDs: a provider can reuse one in another reply.
    if (message.role !== "tool") callIDs = new Set(removed && message.role === "assistant"
      ? message.content.filter((p) => p.type === "tool-call").map((p) => p.id) : []);
    if (removed) {
      changed = true;
      return [];
    }
    if (message.role !== "tool" || !callIDs.size) return [message];
    const parts = message.content.filter((part) => part.type !== "tool-result" || !callIDs.has(part.id));
    if (parts.length === message.content.length) return [message];
    changed = true;
    return parts.length ? [{ ...message, content: parts }] : [];
  });
  return changed ? result : messages;
}

// Stock title rendering clips in UTF-16 units without splitting a surrogate pair.
const head = (s, n) => s.length <= n ? s : s.slice(0, n - Number(/[\uD800-\uDBFF]/u.test(s[n - 1])));
const tail = (s, n) => s.length <= n ? s : s.slice(s.length - n + Number(/[\uDC00-\uDFFF]/u.test(s[s.length - n])));
const name = (title) => title.length <= 100 ? title : `${head(title, 97)}...`;
const initial = (text, title) => `Here is the first message of the conversation:\n\n<message>\n${text}\n</message>\n\n${title ? `Current title: ${name(title)}\nReply with only a different title.` : "Reply with only the title."}`;
const conversation = (text, title) => `Here is the conversation so far:\n\n<conversation>\n${text}\n</conversation>\n\nCurrent title: ${name(title)}\nReply with only a different title.`;

function titleRows(rows, except) {
  return rows.flatMap((message) => {
    if (message.type === "user") return message.id === except ? [] : [{ id: message.id, value: `User: ${message.text.trim()}` }];
    if (message.type !== "assistant") return [];
    const text = message.content.flatMap((part) => part.type === "text" ? [part.text.trim()] : []).filter(Boolean).join("\n");
    return text ? [{ id: message.id, value: `Assistant: ${text}` }] : [];
  });
}

export function rewriteTitle(prompt, first, rows, title, hidden) {
  if (!first || (!hidden.has(first.id) && !rows.some((row) => hidden.has(row.id)))) return prompt;
  for (const variant of new Set([undefined, title])) {
    if (prompt === initial(first.text, variant))
      return hidden.has(first.id) ? initial(rows.find((row) => row.type === "user" && !hidden.has(row.id))?.text ?? "", variant) : prompt;
  }
  if (!title) return undefined;
  const original = `Original request:\n${head(first.text, 2000)}`;
  const recent = titleRows(rows, first.id);
  if (!recent.length) {
    return prompt === conversation(original, title) ? hidden.has(first.id) ? conversation("", title) : prompt : undefined;
  }
  const prefix = `${original}\n\nRecent conversation:\n`;
  const budget = 8000 - conversation("", title).length - prefix.length;
  const joined = join(recent.map((entry) => entry.value));
  const visible = tail(joined, budget);
  if (prompt !== conversation(prefix + visible, title)) return undefined;
  // Only remove parts already in the original request; do not backfill clipped history.
  let offset = 0;
  const items = recent.flatMap(({ id, value }) => {
    const start = offset;
    offset += value.length + 2;
    return hidden.has(id) ? [] : [value.slice(Math.max(0, joined.length - visible.length - start))];
  });
  const kept = join(items);
  return conversation(join([hidden.has(first.id) ? "" : original, kept ? `Recent conversation:\n${kept}` : ""]), title);
}