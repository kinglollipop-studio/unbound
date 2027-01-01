// Summarises what flat plans used from @unbound/opencode-usage's server-wide counts, and keeps
// the recent wait before an answer starts from OpenCode's own step events. No database is read.
const MINUTE = 60_000
const HOUR = 60 * MINUTE
const DAY = 24 * HOUR
export const WAIT_WINDOW = 15 * MINUTE
export const WAIT_KEEP = 20 * MINUTE

const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value)
const number = (value) => typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : 0
const round = (value) => Math.round(value * 1e6) / 1e6

/** Only the recent waits are kept; usage totals live in @unbound/opencode-usage. */
export function emptyPlanUsage() {
  return { version: 2, waits: {}, savedAt: 0 }
}

/** Reads a saved state without trusting its shape. Older states had hourly buckets and are ignored. */
export function normalizePlanUsage(saved) {
  const empty = emptyPlanUsage()
  if (!isObject(saved) || saved.version !== 2) return empty
  const waits = {}
  if (isObject(saved.waits)) {
    for (const [provider, entries] of Object.entries(saved.waits)) {
      if (typeof provider !== "string" || !provider || !Array.isArray(entries)) continue
      const kept = entries
        .filter((entry) => Array.isArray(entry) && Number.isFinite(entry[0]) && Number.isFinite(entry[1]) && entry[1] >= 0)
        .map(([at, ms]) => [at, Math.round(ms)])
      if (kept.length) waits[provider] = kept
    }
  }
  return { version: 2, waits, savedAt: Number.isFinite(saved.savedAt) ? saved.savedAt : 0 }
}

export function pruneWaits(state, now = Date.now()) {
  if (!isObject(state?.waits)) return false
  let changed = false
  for (const [provider, entries] of Object.entries(state.waits)) {
    if (!Array.isArray(entries)) { delete state.waits[provider]; changed = true; continue }
    const kept = entries.filter(([at]) => Number.isFinite(at) && at >= now - WAIT_KEEP)
    if (kept.length !== entries.length) changed = true
    if (kept.length) state.waits[provider] = kept
    else { delete state.waits[provider]; changed = true }
  }
  return changed
}

/** Adds one wait sample when an answer started, for the recent average only. */
export function addWait(state, provider, at, waitMs, now = Date.now()) {
  if (!state || typeof provider !== "string" || !provider) return false
  if (!Number.isFinite(at) || !Number.isFinite(waitMs) || waitMs < 0) return false
  if (at < now - WAIT_KEEP || at > now + MINUTE) return false
  const entries = state.waits[provider] ??= []
  entries.push([at, Math.round(waitMs)])
  pruneWaits(state, now)
  return true
}

export function validTimeZone(value) {
  if (typeof value !== "string" || !value.trim()) return null
  try {
    new Intl.DateTimeFormat("en-US", { timeZone: value })
    return value
  } catch {
    return null
  }
}

const dayFormatters = new Map()
/** The local calendar date in a time zone, written YYYY-MM-DD. */
export function localDay(ms, timeZone = "UTC") {
  const zone = validTimeZone(timeZone) ?? "UTC"
  let formatter = dayFormatters.get(zone)
  if (!formatter) {
    formatter = new Intl.DateTimeFormat("en-CA", { timeZone: zone, year: "numeric", month: "2-digit", day: "2-digit" })
    dayFormatters.set(zone, formatter)
  }
  const parts = {}
  for (const part of formatter.formatToParts(ms)) if (part.type !== "literal") parts[part.type] = part.value
  return `${parts.year}-${parts.month}-${parts.day}`
}

/** Today and the six days before it in a time zone, newest first. */
export function recentDays(now, timeZone = "UTC", count = 7) {
  const [year, month, day] = localDay(now, timeZone).split("-").map(Number)
  const days = []
  for (let offset = 0; offset < count; offset++) {
    days.push(new Date(Date.UTC(year, month - 1, day - offset)).toISOString().slice(0, 10))
  }
  return days
}

const modelPrices = (model) => {
  const costs = Array.isArray(model?.cost) ? model.cost : model?.cost ? [model.cost] : []
  for (const cost of costs) {
    if (!isObject(cost) || cost.tier || cost.above) continue
    const input = Number(cost.input) || 0
    const output = Number(cost.output) || 0
    if (!(input > 0 || output > 0)) continue
    return {
      input, output,
      read: Number(cost.cache?.read ?? cost.cache_read ?? cost.input) || 0,
      write: Number(cost.cache?.write ?? cost.cache_write ?? cost.input) || 0,
    }
  }
  return null
}

function anyPriceFor(models, provider) {
  for (const model of Array.isArray(models) ? models : models?.data ?? []) {
    if (model?.providerID === provider && modelPrices(model)) return true
  }
  return false
}

/**
 * What one flat plan used today and over the last seven days, from @unbound/opencode-usage's report
 * ({ models, days: [{ date, used: [{ model, steps, tokens, cost }] }] }), plus the average wait before
 * an answer started in the last fifteen minutes. Values that aren't known are left out.
 */
export function planUsageSummary(state, report, provider, { now = Date.now(), timeZone = "UTC", models = [] } = {}) {
  if (!isObject(report) || !Array.isArray(report.days) || !Array.isArray(report.models)) return null
  if (typeof provider !== "string" || !provider) return null
  const zone = validTimeZone(timeZone) ?? "UTC"
  const dates = recentDays(now, zone, 7)
  const todayDate = dates[0]
  const inWeek = new Set(dates)
  const reportModels = report.models
  const makeBucket = () => ({ answers: 0, tokens: 0, cost: 0, priced: true, used: false })
  const today = makeBucket()
  const week = makeBucket()

  for (const day of report.days) {
    if (!isObject(day) || typeof day.date !== "string" || !inWeek.has(day.date) || !Array.isArray(day.used)) continue
    for (const used of day.used) {
      if (!isObject(used)) continue
      const model = reportModels[used.model]
      if (!model || model.providerID !== provider) continue
      const tokens = Array.isArray(used.tokens) ? used.tokens.reduce((sum, value) => sum + number(value), 0) : 0
      const steps = number(used.steps)
      const costKnown = Array.isArray(used.cost)
      const cost = costKnown ? used.cost.reduce((sum, value) => sum + (Number.isFinite(value) ? value : 0), 0) : 0
      const add = (bucket) => {
        bucket.answers += steps
        bucket.tokens += tokens
        if (tokens > 0 || steps > 0) {
          bucket.used = true
          if (costKnown) bucket.cost += cost
          else bucket.priced = false
        }
      }
      add(week)
      if (day.date === todayDate) add(today)
    }
  }

  const hasPrice = reportModels.some((model) => model?.providerID === provider && model.priced === true) || anyPriceFor(models, provider)
  const period = (bucket) => ({
    answers: bucket.answers,
    tokens: bucket.tokens,
    ...(bucket.used
      ? (bucket.priced ? { costUsd: round(bucket.cost) } : {})
      : (hasPrice ? { costUsd: 0 } : {})),
  })
  const waits = (state?.waits?.[provider] ?? [])
    .filter(([at]) => Number.isFinite(at) && at >= now - WAIT_WINDOW && at <= now + MINUTE)
  const usage = {
    counted: "server",
    timeZone: zone,
    today: period(today),
    last7Days: period(week),
  }
  if (waits.length) {
    const averageMs = Math.round(waits.reduce((sum, [, ms]) => sum + number(ms), 0) / waits.length)
    usage.wait = { averageMs, samples: waits.length, minutes: WAIT_WINDOW / MINUTE }
  }
  return usage
}
