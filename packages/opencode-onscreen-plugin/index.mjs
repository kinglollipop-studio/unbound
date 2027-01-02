// The last stop before an alert goes out. It passes on what the owner needs to know: an answer to them, a question,
// and the end of a whole piece of work. Then it asks the connected apps whether the conversation is on screen.
// A locked, closed or disconnected app doesn't answer, so it can't keep an alert back.

import { cleanAlertParts, cleanAlertText, glancePreview } from "./alert-preview.mjs"
import { agentOnlyChat, askedQuestion, beforeQuiet, canonicalBody, canonicalOnly, closingMessages, confirmedQuiet, kindOf, legacyMissing, mixedReply, nativeVisiblePreview, openingReply, ordinarySuccess, plainQuiet, questionReply, repairedTail, silentHandoff, terminalQuietSuffix, turnsOf, unavailableReply, visibleReply, wiped, wrappedBody } from "./news.mjs"
import { prioritizesReply, quietPrefixParts } from "./quiet-suffix.mjs"

const ID = "unbound.onscreen"
const ANSWER_MS = 2_000
const RECHECK_MS = 15_000
const HOLD_MS = 10 * 60_000
// Work is over when a chat and its tasks have been quiet this long.
const SETTLE_MS = 10 * 60_000
const LONGEST_MS = 60 * 60_000
// While the last news of a chat is unread, more news there can wait this long.
const AGAIN_MS = 4 * 60 * 60_000
// An app with the chat open reports a view as the turn ends, whether or not anyone looks. OpenCode ignores those too.
const GLANCE_MS = 5_000
const openReply = "New reply. Open the conversation to read it."
const text = { type: "string" }
// The server log then says why an alert didn't go out. No titles or text.
const note = (event, what) => console.log(`${ID}: ${event.type} ${event.id} in ${event.sessionID} ${what}`)

export default {
  id: ID,
  async setup(ctx) {
    const answerMs = ctx.options?.answerMs ?? ANSWER_MS
    const recheckMs = ctx.options?.recheckMs ?? RECHECK_MS
    const holdMs = ctx.options?.holdMs ?? HOLD_MS
    const settleMs = ctx.options?.settleMs ?? SETTLE_MS
    const longestMs = ctx.options?.longestMs ?? LONGEST_MS
    const newsOnly = ctx.options?.newsOnly !== false
    const quietLines = ctx.options?.quietLines === true
    // Stock keeps the original hook chain alive across a reload. Share live
    // grouping by session, not the legacy replay slots or persisted previews.
    const { ends, unread } = globalThis[Symbol.for("unbound.onscreen.live-news")] ??=
      { ends: new Map(), unread: new Map() }
    const started = Date.now()
    const againMs = ctx.options?.againMs ?? AGAIN_MS
    const alerted = new Map()
    const lateReplies = new Map()
    const seen = new Map()
    const glanced = new Map()
    // Stock routes RPC to the newest registration in the location, even if
    // an older push hook is still asking. Share only live, location-bound nonces.
    const asking = globalThis[Symbol.for("unbound.onscreen.live-asks")] ??= new Map()
    const scope = typeof ctx.location?.directory === "string"
      ? JSON.stringify([ctx.location.directory, ctx.location.workspaceID ?? null])
      : Symbol()
    const holding = new Map()

    const rpc = await ctx.rpc.register({
      id: ID,
      methods: {
        seen: {
          input: { type: "object", required: ["ask"], properties: { ask: text }, additionalProperties: false },
          output: { type: "object", required: ["ok"], properties: { ok: { type: "boolean" } } },
        },
      },
      events: {
        asking: {
          schema: {
            type: "object",
            required: ["ask", "id", "type", "sessionID", "openID"],
            properties: { ask: text, id: text, type: text, sessionID: text, openID: text },
          },
        },
      },
    }, {
      seen: async ({ ask }, { signal } = {}) => {
        const pending = asking.get(ask)
        if (!pending || pending.scope !== scope || signal?.aborted) return { ok: false }
        return { ok: pending.finish(true) }
      },
    })

    async function onScreen(event, signal) {
      if (signal?.aborted) return false
      const ask = crypto.randomUUID()
      const deadline = performance.now() + answerMs
      let resolve
      const answer = new Promise((done) => { resolve = done })
      const pending = { scope, finish }
      function finish(seen) {
        if (asking.get(ask) !== pending) return false
        asking.delete(ask)
        clearTimeout(timer)
        const accepted = seen && !signal?.aborted && performance.now() < deadline
        resolve(accepted)
        return accepted
      }
      const cancel = () => finish(false)
      asking.set(ask, pending)
      const timer = setTimeout(cancel, answerMs)
      signal?.addEventListener("abort", cancel, { once: true })
      try {
        // A plugin's alert under the conversation's own id, or Proactive's catch-up after quiet hours, is about what
        // stands in the conversation, so the app answers for it as for a reply.
        const update = event.type === "plugin" && (event.id === event.sessionID || event.id.startsWith("unbound.proactive.quiet-summary:chat:"))
        await rpc.events.emit("asking", {
          ask, id: event.id, type: update ? "turn" : event.type, sessionID: event.sessionID,
          // A worker's question is announced under its main conversation, but may be open on its own.
          openID: event.data?.replySessionID ?? event.sessionID,
        })
        return await answer
      } finally {
        cancel()
        signal?.removeEventListener("abort", cancel)
      }
    }

    const get = (sessionID) => ctx.session.get({ sessionID }).catch((error) => {
      if (error?.status === 404 || error?.name === "SessionNotFoundError") return undefined
      throw error
    })
    const seenOf = ({ id, time }) => (time?.viewed === glanced.get(id) ? seen.get(id) : time?.viewed) ?? 0
    const rememberSeen = (id, idle) => seen.set(id, Math.max(seen.get(id) ?? 0, idle))
    const coveredThrough = (session) => Math.max(seenOf(session), seen.get(session.id) ?? 0, alerted.get(session.id) ?? 0)
    const running = ({ time }) => (time?.busy ?? 0) > (time?.idle ?? 0)
    const waitingAfter = (pending, next) => pending && (next.idle === undefined ||
      pending.idle > next.idle || next.following?.includes(pending.idleID))

    function repairNativePreview(event, messages, turn, proven) {
      if (!event.data?.messageID || !event.data.text) return
      const message = messages.find(({ id }) => id === event.data.messageID)
      const closing = turn?.messages.includes(message)
        ? closingMessages(turn, quietLines).find(({ id }) => id === message.id)
        : message
      const preview = nativeVisiblePreview(message, event.data.text, closing, quietLines)
      if (!preview) return
      proven.native = true
      if (event.data.outcome === "succeeded" && message && (turn?.messages.includes(message) || !newsOnly)) {
        proven.opening = openingReply(turn ?? { messages: [message] }, quietLines)
      }
      if (!preview.changed) return
      const { text, ...data } = event.data
      event.data = preview.text ? { ...data, text: preview.text } : data
      return preview
    }

    function showMissingReply(event, turn) {
      const body = turn && askedQuestion(turn) ? questionReply : unavailableReply
      event.body = body
      if (event.type === "turn") event.data = { ...event.data, text: body }
    }

    function fallbackForUnmatched(event, literal = false) {
      if (literal) return
      const text = event.type === "turn" ? event.data?.text : event.body
      if (canonicalBody(text) || legacyMissing(text) || plainQuiet(text) === "") {
        if (event.data?.outcome === "failed") {
          const { text, ...data } = event.data
          event.data = data
        } else showMissingReply(event)
      } else if (event.type === "turn" && text) {
        const prose = plainQuiet(text)
        if (prose) event.data = { ...event.data, text: prose }
      }
    }

    /** What an alert about a reply is worth: `now`, `wait` until the work is over, or neither. */
    async function worth(event, proven) {
      const { sessionID } = event
      const session = await get(sessionID)
      if (!session || session.time?.archived) return { skip: "chat is gone" }
      const messages = await ctx.session.context({ sessionID })
      const turns = turnsOf(messages)
      const native = event.type === "turn"
      if (quietLines && !native && event.data?.kind === "unbound.protected-reply" && event.data.idleMessageID && event.data.messageID) {
        proven.protected = true
        const at = turns.findIndex((turn) => turn.idleID === event.data.idleMessageID)
        const scoped = turns[at]
        if (scoped?.messages.some(prioritizesReply) &&
            scoped.messages.some((message) => message.id === event.data.messageID && message.type === "assistant")) {
          if (/^\s*(?:…|\.\.\.)/.test(event.body ?? "")) proven.opening = openingReply(scoped, quietLines)
          return { now: true, idle: scoped.idle, idleID: scoped.idleID, following: turns.slice(at + 1).map(({ idleID }) => idleID) }
        }
        // Role already has this reply's prose; compaction cannot assign it to a different ending.
        return { now: true }
      }
      const index = native && event.data?.idleMessageID ? turns.findIndex((turn) => turn.idleID === event.data.idleMessageID) : turns.length - 1
      const nativeText = native ? event.data?.text : undefined
      const repaired = native && repairNativePreview(event, messages, turns[index], proven)
      const literalNative = quietLines && native && !repaired && wrappedBody(messages, nativeText) === "literal"
      if (literalNative) proven.native = true
      const nativeCanonical = quietLines && native && !literalNative &&
        (canonicalBody(nativeText) || legacyMissing(nativeText) ||
          (!repaired && turns[index]?.idleID === event.data?.idleMessageID && nativeText === unavailableReply))
      const suffix = quietLines && !native && terminalQuietSuffix(turns[index])
      const matchingSuffix = suffix && event.body === suffix.body
      if (matchingSuffix && !suffix.fold) {
        const parts = quietPrefixParts(suffix.reply, suffix.prefix)
        event.body = glancePreview(cleanAlertParts(parts, { hideCanonical: quietLines })) || unavailableReply
        proven.body = true
      }
      const wrapped = quietLines && !native ? wrappedBody(messages, event.body) : undefined
      if (wrapped === "literal") proven.body = true
      const canonical = quietLines && !native && wrapped !== "literal" &&
        ((matchingSuffix && suffix.fold) || canonicalBody(event.body) || (legacyMissing(event.body) &&
          (!turns[index] || visibleReply(turns[index])?.text !== event.body)))
      if (index < 0) {
        if (quietLines) {
          if (!native && wrapped === "wrapped" && !canonical) event.body = plainQuiet(event.body) || unavailableReply
          if (!repaired || !event.data?.text) {
            if (repaired && event.data?.outcome !== "failed") showMissingReply(event)
            else fallbackForUnmatched(event, literalNative || wrapped === "literal")
          }
        }
        return { now: true }
      }
      const turn = turns[index], { idle } = turn
      const failed = event.data?.outcome === "failed"
      const matched = native ? event.data?.idleMessageID === turn.idleID
        : session.time?.idle === idle && messages.at(-1)?.id === turn.idleID
      if (!failed && matched && ordinarySuccess(turn) && agentOnlyChat(session, messages)) {
        return { skip: "reply in an agent-only chat" }
      }
      const position = { idle, idleID: turn.idleID, following: turns.slice(index + 1).map(({ idleID }) => idleID) }
      const kind = kindOf(turns, index, quietLines)
      const emptyNative = quietLines && native && (repaired?.empty ||
        (!nativeText && canonicalOnly(closingMessages(turn, true))))
      const routine = quietLines && confirmedQuiet(turn)
      const matchedSuffix = quietLines && native && terminalQuietSuffix(turn)
      const knownSuffix = matchedSuffix?.fold && matchedSuffix.reply.id === event.data?.messageID
      const quiet = !failed && routine && (knownSuffix || index < turns.length - 1 || !running(session)) &&
        (native ? (emptyNative || nativeCanonical) && event.data?.idleMessageID === turn.idleID && !!event.data.messageID &&
          turn.messages.some(({ id, type }) => type === "assistant" && id === event.data?.messageID)
          : session.time?.idle === idle && messages.at(-1)?.id === turn.idleID)
      if (!failed && native && event.data?.idleMessageID && lateReplies.get(sessionID)?.id === event.data.idleMessageID) {
        return { skip: "reply already announced" }
      }
      if (!native && quiet && (canonical || wrapped !== "wrapped")) {
        const late = beforeQuiet(turns, event.body)
        if (late?.idleMessageID && late.idle > coveredThrough(session)) {
          event.body = late.opening || unavailableReply
          proven.body = true
          return { now: true, idle: late.idle, idleID: late.idleMessageID, late: late.idleMessageID }
        }
        if (canonical || late) return {}
      }
      if (native && quiet) return {}
      let restoredNative = false
      if (quietLines && !failed) {
        // Keep the preview and message identity together without changing which turn the push is for.
        const visible = ((nativeCanonical || emptyNative) ? visibleReply(turn) : undefined) ?? mixedReply(turn)
        if (visible && native && (repaired || nativeCanonical || event.data?.messageID !== visible.messageID)) {
          if (nativeCanonical && event.body === event.data?.text) {
            event.body = visible.text
            proven.body = true
          }
          event.data = { ...event.data, text: visible.text, messageID: visible.messageID }
          restoredNative = true
          proven.native = true
          proven.opening = visible.opening
        }
        if (visible && canonical && wrappedBody(turn.messages, event.body) === "wrapped") {
          event.body = visible.opening || unavailableReply
          proven.body = true
        } else if (!native && wrapped === "wrapped" && !canonical && plainQuiet(event.body)) {
          event.body = plainQuiet(event.body)
        } else if ((canonical || emptyNative || nativeCanonical ||
                    (!native && wrapped === "wrapped" && plainQuiet(event.body) === "")) && !(native && visible)) {
          // Only suppress a native turn proved to belong to a quiet handoff; a card or owner-facing tool still matters.
          if (native && event.data?.idleMessageID === turn.idleID &&
              (index < turns.length - 1 || !running(session)) && silentHandoff(turn)) return {}
          showMissingReply(event, turn)
          return { now: true, ...position }
        }
      }
      if (quietLines && native && !repaired && !restoredNative) fallbackForUnmatched(event, literalNative)
      // The coordinator plugin's alert can stand for an earlier reply, when another turn followed at once.
      const since = Math.max(seenOf(session), alerted.get(sessionID) ?? started)
      if (!kind || (kind === "silent" && routine) || kind === "answer" ||
          (!native && turns.some((turn, i) => turn.idle > since && kindOf(turns, i, quietLines) === "answer"))) return { now: true, ...position }
      if (kind === "end" || failed) return { wait: true, ...position, failed }
      const missed = wiped(turns, index, seenOf(session), quietLines)
      if (!missed) return {}
      if (native) {
        event.data = { ...event.data, text: missed.text, messageID: missed.messageID, idleMessageID: missed.idleMessageID }
        proven.native = true
        proven.opening = missed.opening
      }
      return { wait: true, ...position, answer: true }
    }

    /** Waits until the chat and its tasks are quiet. Returns why the alert isn't needed, if so. */
    async function settled({ sessionID, type }, { idle, failed, answer }, mine) {
      const from = Date.now()
      for (;;) {
        await new Promise((resolve) => { setTimeout(resolve, Math.min(recheckMs, settleMs)) })
        if (!failed && ends.get(sessionID) !== mine) return "a newer reply took its place"
        if ((seen.get(sessionID) ?? 0) >= idle) return "viewed"
        const session = await get(sessionID)
        if (!session || session.time?.archived) return "chat is gone"
        if (failed && seenOf(session) >= idle) return "viewed"
        const { data: tasks = [] } = await ctx.session.list({ parentID: sessionID, archived: false, limit: 200 })
        if (!failed && ends.get(sessionID) !== mine) return "a newer reply took its place"
        // OpenCode found no task running when it sent its own alert. One that still looks so was cut off by a crash.
        const working = running(session) || tasks.some((task) => running(task) && (type !== "turn" || task.time.busy > idle)), late = Date.now() - from >= longestMs
        if (working && !(late && (answer || failed))) {
          // Its next report brings another alert.
          if (late) return "work goes on"
          continue
        }
        if (!late && Date.now() - (session.time?.idle ?? 0) < settleMs) continue
        if (failed) return
        const last = unread.get(sessionID)
        if (!answer && last && last.idle > seenOf(session) && Date.now() - last.at < againMs) return "the last one is still unread"
        unread.set(sessionID, { idle, at: Date.now() })
        return
      }
    }

    await ctx.experimental.push.hook("send", async (event) => {
      if (event.skip) return
      const reply = event.type === "turn" || (event.type === "plugin" && event.id === event.sessionID)
      const stockTail = event.type === "turn" && typeof event.data?.text === "string" &&
        Array.from(event.data.text).length === 500
      const question = event.type === "form" || event.type === "permission"
      // Listens from the start, because an answer can also come while the apps are being asked.
      const screenCheck = question ? new AbortController() : undefined
      let answered = false
      const answer = new Promise((resolve) => {
        if (question) holding.set(event.id, () => { answered = true; screenCheck.abort(); resolve() })
      })
      const skip = (why) => {
        event.skip = true
        note(event, why)
      }
      const { sessionID } = event
      const nativeFailure = event.type === "turn" && event.data?.outcome === "failed"
      const error = event.data?.error
      // A terminal rejection of the provider credentials needs the owner.
      // Leave retryable, unclassified and ordinary turn failures alone.
      const needsCredentials = nativeFailure && error?.type === "provider.auth" && error.status === 401 && error.retryAfterMs == null
      let idle, late, mine
      const proven = {}
      try {
        if (reply && newsOnly) {
          const found = await worth(event, proven).catch((error) => {
            note(event, `can't be judged, ${error?.message ?? error}`)
            if (quietLines) fallbackForUnmatched(event)
            return { now: true }
          })
          idle = found.idle
          late = found.late
          if (found.skip) return skip(`not sent, ${found.skip}`)
          if (!found.now && !found.wait) return skip("not sent, nothing for the owner")
          if (late) {
            if (idle <= Math.max(alerted.get(sessionID) ?? 0, lateReplies.get(sessionID)?.idle ?? 0)) return skip("not sent, reply already announced")
            // Claim before asking the app, so concurrent Role and native pushes can't repeat this reply.
            lateReplies.set(sessionID, { id: late, idle })
          }
          if (found.now) {
            const pending = ends.get(sessionID)
            // A failed or unscoped push isn't a newer reply just because its hook arrived last.
            if (!nativeFailure && !waitingAfter(pending, found)) {
              unread.delete(sessionID)
              if (found.idle !== undefined) ends.delete(sessionID)
            }
          } else {
            if (await onScreen(event)) { rememberSeen(sessionID, idle); return skip("not sent, on screen") }
            const later = waitingAfter(ends.get(sessionID), found)
            if (later && !found.failed) return skip("not sent, a newer reply took its place")
            // A native failure has its own callback and never owns the
            // ordinary reply's grouping slot.
            if (!found.failed) {
              mine = { idle, idleID: found.idleID }
              ends.set(sessionID, mine)
            }
            note(event, "waiting, until the work is over")
            const why = await settled(event, found, mine)
            if (why) return skip(`not sent, ${why}`)
          }
        } else if (event.type === "turn" && event.data?.text) {
          const messages = await ctx.session.context({ sessionID }).catch(() => [])
          if (!repairNativePreview(event, messages, undefined, proven) && quietLines && nativeFailure) {
            fallbackForUnmatched(event, wrappedBody(messages, event.data.text) === "literal")
          }
        }
        const open = await onScreen(event, screenCheck?.signal)
        if (mine && ends.get(sessionID) !== mine) return skip("not sent, a newer reply took its place")
        if (answered) return skip("not sent, answered")
        if (event.type === "turn" && event.data?.outcome !== "failed" && event.data?.idleMessageID &&
            lateReplies.get(sessionID)?.id === event.data.idleMessageID) {
          return skip("not sent, reply already announced")
        }
        if (!open) {
          if (nativeFailure && idle !== undefined) {
            const session = await get(sessionID)
            if (mine && ends.get(sessionID) !== mine) return skip("not sent, a newer reply took its place")
            if (!session || session.time?.archived) return skip("not sent, chat is gone")
            if (Math.max(seen.get(sessionID) ?? 0, seenOf(session)) >= idle) return skip("not sent, viewed")
          }
          if (late) {
            const session = await get(sessionID)
            if (!session || session.time?.archived) return skip("not sent, chat is gone")
            if (idle <= coveredThrough(session)) return skip("not sent, reply already seen")
          }
          if (idle) { alerted.set(sessionID, Math.max(alerted.get(sessionID) ?? 0, idle)); note(event, "passed on") }
          return
        }
        if (idle) rememberSeen(sessionID, idle)
        // A reply on screen has been seen. A question still needs an answer, so it waits here
        // and alerts as usual once nobody has the conversation open.
        if (!question) return skip("not sent, on screen")
        note(event, "waiting, on screen")
        const until = Date.now() + holdMs
        while (Date.now() < until) {
          let timer
          await Promise.race([answer, new Promise((resolve) => { timer = setTimeout(resolve, recheckMs) })])
          clearTimeout(timer)
          const open = !answered && await onScreen(event, screenCheck.signal)
          if (answered) return skip("not sent, answered")
          if (!open) return note(event, "sent, no longer on screen")
        }
        note(event, "sent, waited long enough")
      } catch (error) {
        // An alert too many is better than one that never arrives.
        note(event, `sent, unchecked: ${error?.message ?? error}`)
      } finally {
        // Missing or ambiguous history can't prove what was clipped. Drop identifiable control
        // fragments without borrowing prose from a different turn or changing alert eligibility.
        if (reply && !event.skip) {
          if (proven.opening) {
            event.body = proven.opening
            proven.body = true
          }
          if (!nativeFailure && !proven.opening && (stockTail && !proven.native && event.body === "Finished" ||
              !proven.protected && event.type === "plugin" && /^\s*(?:…|\.\.\.)/.test(event.body ?? ""))) {
            event.body = openReply
            proven.body = true
          }
          if (!proven.body && event.body) event.body = cleanAlertText(event.body, {
            hideCanonical: quietLines, clipped: event.body.startsWith("…"),
          }) || unavailableReply
          if (proven.protected) event.body = event.body?.replace(/^\s*(?:…|\.\.\.)\s*/, "") || unavailableReply
          if (event.type === "turn" && !proven.native && event.data?.text) {
            const { text, ...data } = event.data
            const safe = cleanAlertText(text, {
              hideCanonical: quietLines, clipped: text.startsWith("…") || Array.from(text).length === 500,
            })
            event.data = safe ? { ...data, text: repairedTail(safe) } : nativeFailure ? data : { ...data, text: unavailableReply }
          }
          // The Apple "Finished" renderer drops previews with no letters or numbers.
          // Pass symbols through the ordinary body without changing the native alert.
          const text = event.type === "turn" && event.data?.text
          if (event.body === "Finished" && text && !/[\p{L}\p{N}]/u.test(text)) event.body = text
        }
        if (!event.skip && event.type === "form" && event.data?.kind === "question") {
          const field = event.data.fields?.[0]
          const question = field?.description || field?.title || event.body
          if (typeof question === "string") event.body = glancePreview(cleanAlertText(question), { question: true }) || questionReply
        }
        if (!event.skip && event.type === "permission") {
          const reason = event.data?.message
          if (typeof reason === "string") {
            const opening = glancePreview(cleanAlertText(reason), { limit: 140 })
            if (opening) event.body = `Approve: ${opening}`
          }
        }
        if (needsCredentials && !event.skip) {
          event.attention = true
          // Older apps show the native title/body without the new privacy rule.
          event.title = "Unbound needs you"
          event.body = "Open Unbound to continue."
        }
        holding.delete(event.id)
        if (mine && ends.get(sessionID) === mine) ends.delete(sessionID)
      }
    })

    const events = new AbortController()
    ;(async () => {
      const types = ["permission.replied", "form.replied", "form.cancelled", "session.viewed"]
      for await (const { type, data, created = Date.now() } of ctx.event.subscribe({ types, signal: events.signal })) {
        if (type === "session.viewed") {
          if (created - data.idle < GLANCE_MS) glanced.set(data.sessionID, data.idle)
          else rememberSeen(data.sessionID, data.idle)
        }
        else holding.get(data.requestID ?? data.id)?.()
      }
    })().catch(() => {})
    return () => events.abort()
  },
}
