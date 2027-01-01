import { createHash } from "node:crypto"

const typed = "unbound.secret.typed"
const marked = (meta) => meta?.["unbound.owner"] === true && meta.sessionOrigin === undefined &&
  meta["unbound.from"] === undefined && meta.source === undefined && meta.automation === undefined
const digest = (text) => createHash("sha256").update(text, "utf16le").digest("hex")
const stamp = (text) => ({ length: text.length, digest: digest(text) })

// Persist the shape, not a second copy of the prompt. It survives queueing and reloads.
export function rememberOwnerText(event) {
  if (!marked(event.metadata) || typeof event.prompt.text !== "string") return
  event.metadata = { ...event.metadata, [typed]: stamp(event.prompt.text) }
}

// Stock replay attaches stored metadata only to a projection with the same row ID.
const storedOwner = (message) => message.role === "user" && typeof message.id === "string" &&
  message.id.startsWith("msg_") && message.id.length > 4 && marked(message.metadata) && Array.isArray(message.content)

const same = (part, shape) => part?.type === "text" && typeof part.text === "string" &&
  part.text.length === shape.length && digest(part.text) === shape.digest
const matching = (message, shape) => shape?.length ? message.content.flatMap((part, index) => same(part, shape) ? [index] : []) : []

function mask(messages, positionsOf) {
  const texts = new Map()
  const checkable = messages.map((message, index) => {
    if (!storedOwner(message)) return message
    const positions = positionsOf(message)
    if (!positions.length) return message
    const content = message.content.slice()
    texts.set(index, positions.map((at) => [at, content[at].text]))
    for (const at of positions) content[at] = { ...content[at], text: undefined }
    return { ...message, content }
  })
  return {
    checkable: texts.size ? checkable : messages,
    restore: (checked) => !texts.size ? checked : checked.map((message, index) => {
      const saved = texts.get(index)
      if (!saved || !Array.isArray(message.content)) return message
      const content = message.content.slice()
      for (const [at, text] of saved) content[at] = { ...content[at], text }
      return { ...message, content }
    }),
  }
}

export function ownerRequests(ctx) {
  const known = new Map()
  const limit = 8_192
  return async ({ sessionID, messages }) => {
    const key = (id) => JSON.stringify([sessionID, id])
    const projected = new Map()
    const missing = new Set()
    for (const message of messages) {
      if (!storedOwner(message)) continue
      const shape = message.metadata[typed]
      if (shape !== undefined) projected.set(message, matching(message, shape))
      if ((shape === undefined || projected.get(message)?.length > 1) && !known.has(key(message.id)))
        missing.add(message.id)
    }
    const found = new Map()
    // A fresh prompt already has a fingerprint. Only an older/imported row
    // or multiple identical parts need a context read on a cache miss.
    if (missing.size) {
      try {
        const rows = await ctx.session.context({ sessionID })
        for (const row of rows) {
          if (!missing.has(row.id)) continue
          const shape = row.type === "user" && marked(row.metadata) && typeof row.text === "string"
            ? {
                ...stamp(row.text),
                skills: (row.skills ?? []).flatMap(({ text }) => typeof text === "string" ? [stamp(text)] : []),
              }
            : null
          found.set(row.id, shape)
          known.set(key(row.id), shape)
          if (known.size > limit) known.delete(known.keys().next().value)
        }
      } catch {
        // A row we can't check stays on the normal redaction path.
      }
    }
    return mask(messages, (message) => {
      const row = found.get(message.id) ?? known.get(key(message.id))
      const candidates = projected.get(message) ?? matching(message, row)
      if (candidates.length < 2) return candidates
      // Stock puts materialized skills first. Use that position only when
      // those parts agree too; otherwise the identical copies are ambiguous.
      if (row && candidates.includes(row.skills.length) && row.skills.every((skill, index) => same(message.content[index], skill)))
        return [row.skills.length]
      return candidates
    })
  }
}
