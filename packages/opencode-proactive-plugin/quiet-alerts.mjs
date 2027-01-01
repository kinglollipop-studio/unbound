// Store only enough metadata to say what accumulated. Never replay an OpenCode notification
// as though it still had its original actions, and never keep a native send hook waiting overnight.

import { closing, visible } from "./replies.mjs"
import { ownerViewed, readOwnerViews } from "./watch.mjs"

const LEDGER = "unbound.proactive.quiet-alerts"
const SUMMARY = "unbound.proactive.quiet-summary:"
const MAX_HELD = 1000
const KEEP_MS = 7 * 24 * 60 * 60_000
const SERVER_STARTED = Date.now() - process.uptime() * 1000
const shared = (globalThis[Symbol.for(LEDGER)] ??= { flushing: false, sending: new Map(), owners: new Set(), generation: 0 })
const systemClock = { now: () => new Date(), set: setTimeout, clear: clearTimeout }
const request = (item) => item.type === "form" || item.type === "permission"
const chatAlert = (item) => item.type !== "plugin" || item.id === item.sessionID ||
  ["unbound.proactive.brief", "unbound.proactive.check"].includes(item.id)
const rows = (value) => Array.isArray(value) ? value : value?.data ?? []
const kinds = {
  turn: ["reply", "replies"],
  form: ["question", "questions"],
  interruptedForm: ["question interrupted by a restart", "questions interrupted by a restart"],
  permission: ["approval", "approvals"],
  plugin: ["other alert", "other alerts"],
}

const sameTool = (a, b) => a && b && a.messageID === b.messageID && a.id === b.id
const same = (a, b) => a.type === b.type && a.sessionID === b.sessionID && (a.id === b.id ||
  (a.type === "form" && a.replySessionID === b.replySessionID && sameTool(a.tool, b.tool)))
const sameRecord = (a, b) => same(a, b) && a.id === b.id && a.time === b.time
const fresh = (items, now) => items.filter((item) => now - item.time <= KEEP_MS)
const count = (items, type) => items.filter((item) => item.type === type).length
const summaryBody = (items) => Object.entries(kinds).flatMap(([kind, [singular, plural]]) => {
  const total = count(items, kind)
  return total ? [`${total} ${total === 1 ? singular : plural}`] : []
}).join(", ")
const optedIn = (type, settings) => type === "form" ? settings.quietAllowQuestions === true
  : type === "permission" && settings.quietAllowApprovals === true

function superseded(messages, since, idle) {
  const end = messages.findLastIndex((message) => message.type === "idle" && message.time?.created === idle &&
    message.outcome === "succeeded")
  if (end < 0) return false
  let reply = ""
  for (const message of messages.slice(0, end + 1)) {
    if (!(message.time?.created > since)) continue
    if (message.type === "assistant") reply = visible(closing(message))
    else if (message.type === "idle") {
      if (message.outcome === "succeeded" && reply) return true
      reply = ""
    } else if (["user", "synthetic"].includes(message.type)) reply = ""
  }
  return false
}

export function quietAlerts(ctx, { readSettings, isQuiet, quietEndsAt, lock, approvals, canHold = async () => true,
  clock = systemClock, serverStarted = SERVER_STARTED }) {
  const read = async () => {
    const stored = await ctx.storage.get(LEDGER)
    return Array.isArray(stored) ? { pending: stored, notified: [] } : { pending: [], notified: [], ...stored }
  }
  const change = (update) => lock(async () => {
    const old = await read()
    const next = update(old)
    if (next !== old) await ctx.storage.set(LEDGER, next)
  }, LEDGER)
  const quiet = (settings, now) => settings != null && isQuiet(settings, now)

  let started = false
  const report = () => console.warn("unbound.proactive: could not check held alerts")
  const reportDelivery = () => {
    shared.outage = true
    report()
  }
  const deferIfFlushing = () => {
    if (!shared.flushing) return false
    shared.nextArm = rearm
    return true
  }
  function cancelAlarm() {
    if (shared.alarm) shared.alarm.cancel()
    shared.alarm = undefined
  }
  async function rearm() {
    if (!started || deferIfFlushing()) return
    const revision = ++shared.generation
    shared.arming = revision
    try {
      const [settings, { pending }] = await Promise.all([readSettings(), read()])
      if (!started || revision !== shared.generation || deferIfFlushing()) return
      const now = clock.now()
      const due = !settings || !pending.length ? null : quiet(settings, now) ? quietEndsAt(settings, now) : +now
      shared.scheduleOutage = false
      if (shared.alarm?.due === due) return
      cancelAlarm()
      if (due === null) return
      const alarm = { due, owner: rearm }
      const timer = clock.set(() => {
        if (shared.alarm !== alarm) return
        shared.alarm = undefined
        if (deferIfFlushing()) return
        const at = clock.now()
        // A clock change or a suspended process can land in a different window.
        if (+at < due) { rearm(); return }
        return flush(at).then((held) => { if (held) rearm() }, reportDelivery)
      }, Math.max(0, due - +now))
      timer?.unref?.()
      alarm.cancel = () => clock.clear(timer)
      shared.alarm = alarm
    } catch {
      if (started && revision === shared.generation) {
        // Keep the last deadline as a fallback if it is still correct. The
        // next existing wake must try again even while that older timer exists.
        shared.scheduleOutage = true
        report()
      }
    } finally {
      if (shared.arming === revision) shared.arming = undefined
    }
  }
  function start() {
    started = true
    shared.owners.add(rearm)
    return rearm()
  }
  function stop() {
    started = false
    shared.owners.delete(rearm)
    if (shared.alarm?.owner === rearm) cancelAlarm()
    shared.owners.values().next().value?.()
  }
  const retry = () => {
    if (shared.flushing || shared.arming != null) return
    if (shared.scheduleOutage || (shared.outage && !shared.alarm)) return rearm()
  }

  async function hold(event, now = clock.now()) {
    const sending = event.type === "plugin" && shared.sending.get(event.id)
    if (sending && event.skip) sending.skipped = true
    if (event.skip || !["turn", "form", "permission", "plugin"].includes(event.type)) return
    const settings = await readSettings()
    const inWindow = quiet(settings, now)
    if (sending) {
      if (inWindow) {
        // The window can start again while the summary waits on an earlier send hook.
        sending.quiet = true
        event.skip = true
      } else {
        event.body = summaryBody(sending.entries.filter((entry) => !entry.withdrawn))
        if (!event.body) sending.skipped = event.skip = true
      }
      return
    }
    const source = event.type === "form" ? event.data?.source : null
    const entry = {
      id: event.id, type: event.type, sessionID: event.sessionID, time: event.time, attention: event.attention === true,
      ...(request(event) && { replySessionID: event.data?.replySessionID ?? event.sessionID }),
      ...(source?.type === "tool" && typeof source.id === "string" && typeof source.messageID === "string" &&
        { tool: { id: source.id, messageID: source.messageID } }),
    }
    if (!inWindow && !request(entry)) return
    const canRestore = request(entry) && !inWindow && fresh((await read()).pending, +now).some((item) => same(item, entry))
    const bypass = (inWindow || canRestore) && (optedIn(event.type, settings) || !await canHold())
    if (bypass && !request(entry)) return
    let held = false, retired = false
    await change((state) => {
      const previous = fresh(state.pending, +now).find((item) => same(item, entry))
      const reports = [...shared.sending.values()].flatMap(({ entries }) => entries)
      const wasInterrupted = !inWindow && reports.some(({ item, type }) => type === "interruptedForm" && same(item, entry))
      if (bypass || wasInterrupted) {
        // The native alert can carry the currently actionable request. Remove
        // its old hold, including from any live summary still in the hooks.
        for (const report of reports) {
          if (request(report) && same(report.item, entry)) report.withdrawn = true
        }
        if (!previous) return state
        retired = true
        return {
          pending: state.pending.filter((item) => !same(item, entry)),
          // A native bypass can defer Watch's reminder for this live request,
          // but has no form identity that could veto subsequent native sends.
          notified: bypass ? [...fresh(state.notified, +now), { id: entry.id, time: +now }].slice(-MAX_HELD) : state.notified,
        }
      }
      if (!inWindow) {
        const covered = state.notified.some((item) => !item.historical && item.form && same(item.form, entry) && entry.time <= item.time &&
          +now - item.time <= KEEP_MS)
        // A restored form and its catch-up share one delivery path. The
        // pending item stays claimable until dispatch is committed.
        if (!previous && !covered) return state
        if (covered && !previous) {
          held = true
          return state
        }
      }
      held = true
      if (previous && previous.time >= entry.time) return state
      const pending = [...fresh(state.pending, +now).filter((item) => !same(item, entry)), entry].slice(-MAX_HELD)
      return { ...state, pending }
    })
    if (held) {
      event.skip = true
      if (!shared.alarm || !inWindow) rearm()
    } else if (retired) rearm()
  }

  async function clearPlugin(id) {
    await change((state) => {
      const pending = state.pending.filter((item) => item.type !== "plugin" || item.id !== id)
      return pending.length === state.pending.length ? state : { ...state, pending }
    })
  }

  async function coveredRequests(now, gap = 3 * 3600_000) {
    const { pending, notified } = await read()
    return [...new Set([...fresh(pending, +now).filter(request), ...notified.filter((item) => !item.historical && +now - item.time < gap)]
      .map((item) => item.id))]
  }

  async function answeredForm(sessionID, id) {
    await change((state) => {
      const pending = state.pending.filter((item) => item.type !== "form" || item.id !== id || item.replySessionID !== sessionID)
      return pending.length === state.pending.length ? state : { ...state, pending }
    })
  }

  async function summaryKind(item, session) {
    if (item.type === "plugin") return "plugin"
    if (item.type === "turn") {
      const { idle, viewed } = session.time ?? {}
      if (viewed >= item.time + 5_000 &&
          ownerViewed(session, await readOwnerViews(ctx, [session])) >= item.time + 5_000) return
      // A later start is not a reply. A completed hidden line is not one either.
      if (idle > item.time && session.outcome === "succeeded") {
        const messages = rows(await ctx.session.context({ sessionID: item.sessionID }))
        if (superseded(messages, item.time, idle)) return
      }
      return "turn"
    }
    if (item.type === "form") {
      const forms = rows(await ctx.session.form.list({ sessionID: item.replySessionID }))
      const live = forms.find(({ id }) => id === item.id) ?? forms.find(({ metadata }) => sameTool(item.tool, metadata?.tool))
      if (live) return { type: "form", id: live.id }
      if (item.time >= serverStarted || !item.tool) return
      // Stock OpenCode can lose its in-memory form on restart. Report an
      // unfinished question as history, not as a request the owner can answer.
      const messages = rows(await ctx.session.context({ sessionID: item.replySessionID }))
      const step = messages.find(({ id }) => id === item.tool.messageID)
      const tool = step?.content?.find(({ type, id }) => type === "tool" && id === item.tool.id)
      const state = tool?.state
      if (state?.status === "running" || (state?.status === "error" && state.error?.type === "aborted" &&
        state.error.message === "Interaction cancelled because the location shut down")) return "interruptedForm"
      return
    }
    if (rows(await approvals(item.replySessionID)).some(({ id }) => id === item.id)) return "permission"
  }

  async function flush(now = clock.now()) {
    if (shared.flushing) return
    shared.flushing = true
    try {
      const settings = await readSettings()
      if (!settings) return
      if (quiet(settings, now)) return true
      shared.outage = false
      const { pending: items } = await read()
      if (!items.length) return
      const groups = new Map()
      for (const item of fresh(items, +now)) {
        // An attention-only device should not get a summary that contains ordinary replies.
        const id = `${SUMMARY}${chatAlert(item) ? "chat" : "plugin"}:${item.attention ? "attention" : "all"}:${item.sessionID}`
        if (!groups.has(id)) groups.set(id, [])
        groups.get(id).push(item)
      }

      for (const [id, group] of groups) {
        const { sessionID, attention } = group[0]
        try {
          const session = await ctx.session.get({ sessionID }).catch((error) => {
            if (error?.status === 404 || error?.name === "SessionNotFoundError" || String(error?.message).includes("SessionNotFoundError")) return null
            throw error
          })
          const known = session && session.time?.archived == null
            ? await Promise.allSettled(group.map((item) => summaryKind(item, session)))
            : group.map(() => ({ status: "fulfilled", value: false }))
          const { pending } = await read()
          const current = group.flatMap((item, i) => {
            const result = known[i]
            if (result.status !== "fulfilled" || !result.value || !pending.some((value) => sameRecord(value, item))) return []
            return [typeof result.value === "string" ? { item, type: result.value } : { item, ...result.value }]
          })
          if (known.some((result) => result.status === "rejected")) shared.outage = true
          const settled = group.filter((_, i) => known[i].status === "fulfilled")
          const sending = { quiet: false, skipped: false, entries: current }
          if (current.length) shared.sending.set(id, sending)
          try {
            if (current.length) {
              const title = chatAlert(group[0]) ? "While notifications were quiet" : "Alerts received during quiet hours"
              await ctx.experimental.push.send({ id, sessionID, attention, title, body: summaryBody(current) })
              if (sending.quiet) return true
            }
            const submitted = Math.max(+now, +clock.now())
            await change((state) => {
              const sentRequests = sending.skipped ? [] : current.filter((entry) => request(entry) && !entry.withdrawn)
              const completed = (item) => settled.some((old) => sameRecord(old, item)) ||
                sentRequests.some(({ item: old }) => old.type === "form" && same(old, item))
              const notified = sentRequests.map(({ item, type, id }) => {
                if (type === "permission") return { id: item.id, time: +now }
                const live = state.pending.find((value) => same(item, value))
                const form = live && !sameRecord(live, item) ? live : item
                return { id: form !== item ? form.id : id ?? item.id, time: submitted, form }
              })
              return {
                pending: state.pending.filter((item) => !completed(item)),
                notified: [...fresh(state.notified, +now), ...notified].slice(-MAX_HELD),
              }
            })
          } finally {
            if (current.length) shared.sending.delete(id)
          }
        } catch {
          shared.outage = true
          // An unavailable native read or send is retried on the next existing wake.
          // Native send cannot tell the plugin whether any device actually presented it.
        }
      }
      if (items.some((item) => +now - item.time > KEEP_MS)) {
        await change((state) => ({ pending: fresh(state.pending, +now), notified: fresh(state.notified, +now) }))
      }
    } finally {
      shared.flushing = false
      const next = shared.nextArm
      shared.nextArm = undefined
      // There is at most one coalesced follow-up, even when settings and an
      // alert changed while a native send hook was finishing the catch-up.
      if (next) await (shared.owners.has(next) ? next : shared.owners.values().next().value)?.()
    }
  }

  return { hold, flush, start, stop, rearm, retry, clearPlugin, answeredForm, coveredRequests }
}
