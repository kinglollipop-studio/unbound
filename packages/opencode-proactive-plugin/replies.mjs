// What the owner saw a conversation say. A coordinator ends a turn that has nothing for the owner with one
// <quiet>…</quiet> line, which the app hides, so the reply before it still stands.

const millis = (value) => typeof value === "number" ? value : value ? new Date(value).getTime() : 0
const join = (parts) => parts.filter((part) => part.type === "text").map((part) => part.text).join("\n").trim()

/** A text without its hidden lines, also while one is still being written. */
export const visible = (text) => String(text ?? "").replace(/<quiet>[\s\S]*?(<\/quiet>|$)/gi, "").trim()

/** What a step says after its last tool call. Text before one only comments on the work. */
export const closing = ({ content = [] }) => join(content.slice(content.findLastIndex((part) => part.type === "tool") + 1))

/** Whether this step ends its turn with nothing but a hidden line. */
export const endsQuietly = (message) => /<quiet>/i.test(closing(message)) && !visible(closing(message))

// Messages from another agent carry their sender. What the owner typed never does.
export const isOwner = (message) => message.type === "user" && !message.metadata?.["unbound.from"]

/**
 * The latest reply the owner could see: its `text`, when its turn ended (`at`), whether hidden turns came after it
 * (`quiet`), whether the owner has written since (`answered`) and its message (`id`). `idle` is when the conversation last stopped.
 */
export function lastReply(messages, idle) {
  const last = messages.findLastIndex((message) => message.type === "assistant")
  if (last < 0) return { text: "", at: idle, quiet: false, answered: false }
  if (!endsQuietly(messages[last])) return { id: messages[last].id, text: visible(join(messages[last].content ?? [])), at: idle, quiet: false, answered: false }
  const index = messages.findLastIndex((message, index) => index < last && message.type === "assistant" && visible(closing(message)))
  if (index < 0) return { text: "", at: 0, quiet: true, answered: false }
  const after = messages.slice(index + 1), next = after.find((message) => ["idle", "user", "synthetic"].includes(message.type))
  const { completed, created } = messages[index].time ?? {}
  return { id: messages[index].id, text: visible(closing(messages[index])), at: millis(next?.type === "idle" ? next.time?.created : completed ?? created), quiet: true, answered: after.some(isOwner) }
}

/** Whether a question from a turn that ended at `since` is still the last thing the owner saw, and has no answer. */
export function stillStands(messages, since) {
  const later = messages.filter((message) => millis(message.time?.created) > since)
  // A reply that is still being written doesn't count yet.
  const ended = later.slice(0, later.findLastIndex((message) => message.type === "idle") + 1)
  return !later.some(isOwner) && !ended.some((message) => message.type === "assistant" && visible(closing(message)))
}
