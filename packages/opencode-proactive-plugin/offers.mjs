// Next steps that a conversation already offered in a reply, with the owner's answer. The scheduled runs leave them alone.
import { closing, endsQuietly, isOwner, visible } from "./replies.mjs"
import { shorten } from "./suggestions.mjs"

export const OFFERS_MS = 3 * 24 * 60 * 60_000
const PER_CHAT = 3
const TAIL = 400
const OFFER = /\b(want me to|(do|would) you (want|like)|if you('d)? (want|like)|if you say (yes|so)|say the word|next on (the|my) (plan|list)|shall i|should i|i (can|could) (also|then|next)|let me know|next,? i (can|could|would|suggest))\b/i

const flat = (text, limit) => shorten(String(text ?? "").replace(/\s+/g, " ").trim(), limit)
const textOf = (message) => visible((message.content ?? []).filter((part) => part.type === "text").map((part) => part.text).join("\n"))

/** The latest offers in one conversation, oldest first. `answer` is missing while the owner hasn't written since. */
export function offersIn(messages, now) {
  const found = []
  let reply = null, before = null // before: what stands if this turn ends with a hidden line
  const close = (answer) => {
    const end = reply && flat(reply.text.slice(-TAIL), TAIL)
    if (end && now - reply.at < OFFERS_MS && OFFER.test(end.replaceAll("’", "'"))) found.push({ offer: end, ...(answer ? { answer: flat(answer, 200) } : {}) })
    reply = before = null
  }
  for (const message of messages) {
    if (message.type === "assistant") {
      const text = textOf(message)
      if (endsQuietly(message)) reply = before
      else if (text) reply = { text, at: new Date(message.time?.completed ?? message.time?.created ?? 0).getTime() }
      if (visible(closing(message))) before = reply
    } else if (isOwner(message)) close(message.text)
    else if (message.type === "idle" || message.type === "synthetic") before = reply
  }
  close()
  return found.slice(-PER_CHAT)
}
