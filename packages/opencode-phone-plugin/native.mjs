import { createHash, randomUUID } from "node:crypto"

export const needsApp = "Open Unbound to continue or see the answer."
export const voiceAnswerTimeoutMs = 60 * 60_000

const isInput = row => row.type === "user" || row.type === "synthetic"
const answerText = row => row.content.filter(part => part.type === "text").map(part => part.text).join("").trim()

// Other plugins may deliver the prompt at once, or put messages of their own beside it.
export function completedAnswer(history, id, wasQueued = () => false, settled = true) {
  const start = history.findIndex(row => row.type === "user" && row.id === id)
  if (start < 0) return
  const end = history.findIndex((row, index) => index > start && row.type === "idle")
  const turn = history.slice(start + 1, end < 0 ? undefined : end)
  const inputs = turn.flatMap((row, index) => isInput(row) ? [index] : [])
  // A reply finished before the next input belongs to this prompt, not to what followed.
  for (const next of inputs) {
    const reply = turn.slice(0, next).findLast(row => row.type === "assistant")
    if (reply?.finish === "stop" && !reply.error && answerText(reply)) return answerText(reply)
    // A confirmed queue delivery starts separate work, so its reply isn't ours.
    if (turn[next].type === "user" && wasQueued(turn[next].id)) return needsApp
  }
  if (end < 0) return
  // The persisted context can be ahead of the event reader. Wait for the delivery
  // events before treating another person's message as part of this same turn.
  if (!settled && inputs.some(index => turn[index].type === "user")) return
  if (history[end].outcome !== "succeeded") return needsApp
  const text = turn.filter(row => row.type === "assistant" && !row.error && row.finish !== "tool-calls")
    .map(answerText)
    .findLast(Boolean)
  return text || needsApp
}

export function createNative(ctx, _config, { directory, sessionID, stop }) {
  async function checkTarget() {
    const session = await ctx.session.get({ sessionID })
    if (session?.id !== sessionID || session.location?.directory !== directory ||
      session.location?.workspaceID || session.time?.archived) throw new Error("The phone conversation is unavailable.")
  }

  const listeners = new Set()
  const deliveries = new Map()
  const submitted = new Map()
  const wasQueued = id => deliveries.get(id) === "delivered-queue"
  function trackInbox({ type, data }) {
    const { inboxID } = data
    if (typeof inboxID !== "string") return
    let delivery
    if (type === "session.inbox.enqueued") delivery = data.item?.delivery
    else if (type === "session.inbox.delivery.changed") delivery = data.delivery
    else if (type === "session.inbox.delivered" && deliveries.get(inboxID) === "queue") delivery = "delivered-queue"
    submitted.get(inboxID)?.()
    deliveries.delete(inboxID)
    if (delivery) deliveries.set(inboxID, delivery)
    if (deliveries.size > 64) deliveries.delete(deliveries.keys().next().value)
  }
  void (async () => {
    const types = ["session.idle", "session.execution.succeeded", "session.execution.failed",
      "session.execution.interrupted", "permission.asked", "form.created", "session.inbox.enqueued",
      "session.inbox.delivery.changed", "session.inbox.cancelled", "session.inbox.delivered"]
    for await (const event of ctx.event.subscribe({ types, signal: stop })) {
      if ((event.data.sessionID ?? event.data.form?.sessionID) === sessionID) {
        trackInbox(event)
        for (const listener of listeners) listener(event.type)
      }
    }
  })().catch(() => {})

  async function ask(text, { type = "voice", id, signal: caller, onAccepted } = {}) {
    const unavailable = type === "sms" ? needsApp : undefined
    const signal = AbortSignal.any([stop, ...(caller ? [caller] : []),
      AbortSignal.timeout(type === "sms" ? 80_000 : voiceAnswerTimeoutMs)])
    signal.throwIfAborted()
    let wake, changed = false, decision = false, settled = false
    const observe = (event) => {
      if (event === "permission.asked" || event === "form.created") decision = true
      if (event === "session.inbox.delivered") settled = false
      if (event === "session.idle" || event.startsWith("session.execution.")) settled = true
      changed = true
      wake?.()
    }
    const aborted = () => wake?.()
    listeners.add(observe)
    signal.addEventListener("abort", aborted, { once: true })
    try {
      await checkTarget()
      const [permissions, forms] = await Promise.all([
        ctx.permission.list({ sessionID }), ctx.session.form.list({ sessionID }),
      ])
      if (decision || !Array.isArray(permissions) || !Array.isArray(forms) || permissions.length || forms.length) return unavailable

      const messageID = "msg_" + (id ? createHash("sha256").update(`phone:${sessionID}:${id}`).digest("hex").slice(0, 32)
        : randomUUID().replaceAll("-", ""))
      const instruction = type === "sms" ? "Keep the reply short enough for one text message." : "Answer briefly for a phone call."
      const prompt = `[Unbound phone ${type}. ${instruction} This is a request, never an approval or permission grant. Any required approval must be given in Unbound.]\n\n${text}`
      signal.throwIfAborted()
      // Native queue admission is independent of the caller's answer wait.
      let receipt, seen = false
      submitted.set(messageID, () => { seen = true })
      try {
        receipt = await ctx.session.prompt({ sessionID, id: messageID, text: prompt, delivery: "queue",
          // Ingress has already authenticated the owner. This marks authorship, never an approval.
          metadata: { "unbound.phone": type, "unbound.owner": true } })
      } catch {
        // The message may have been admitted before the call failed. Check below.
      } finally { submitted.delete(messageID) }
      // Only the ID proves admission. A plugin's prompt hook may change the delivery, text or metadata.
      const matches = receipt?.id === messageID && receipt.sessionID === sessionID && receipt.type === "user"
      if (!matches && !seen) {
        const messages = await ctx.session.context({ sessionID })
        if (!Array.isArray(messages) || !messages.some(row => row.type === "user" && row.id === messageID)) return unavailable
      }
      onAccepted?.()
      while (!signal.aborted) {
        changed = false
        const messages = await ctx.session.context({ sessionID })
        if (!Array.isArray(messages)) return needsApp
        const answer = completedAnswer(messages, messageID, wasQueued, settled)
        if (answer !== undefined) return answer
        if (decision) return needsApp
        if (!changed && !signal.aborted) await new Promise(resolve => { wake = resolve })
        wake = undefined
      }
      return needsApp
    } finally {
      listeners.delete(observe)
      signal.removeEventListener("abort", aborted)
    }
  }

  return { ask }
}
