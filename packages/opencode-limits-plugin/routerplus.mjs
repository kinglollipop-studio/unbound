// RouterPlus Pass is a monthly allowance, but a key can't read how much is left: only the signed-in web page shows it.
// RouterPlus's request log does say what each request took from the pass, for the last 20 requests only.
// So they are added up here as they appear. https://app.routerplus.com/docs/api-usage

export const PASS_MODEL = "deepseek-v4.1-flash"
/** Monthly price to monthly allowance, in dollars. https://app.routerplus.com/docs/pricing */
const ALLOWANCE = { 5: 125, 10: 260, 50: 1500 }
const LISTED = 20
const HOUR = 3_600_000
const DAY = 24 * HOUR

/** The plugin option `{ pass: 5, renews?: "2027-01-29" }`. Null without a pass it knows. */
export function passOption(option) {
  const allowance = ALLOWANCE[option?.pass]
  if (!allowance) return null
  // A date alone is noon UTC, so it shows as that day.
  const renews = Date.parse(/^\d{4}-\d\d-\d\d$/.test(option.renews) ? `${option.renews}T12:00:00Z` : option.renews ?? "")
  return { allowance, renews: Number.isNaN(renews) ? null : renews }
}

/** The pass month running at `now`, from any renewal. Without one it is the last 30 days, with no known reset. */
export function passMonth(renews, now) {
  if (renews === null) return { start: now - 30 * DAY, end: null }
  const known = new Date(renews), today = new Date(now)
  const renewal = (months) => {
    const year = known.getUTCFullYear(), month = known.getUTCMonth() + months
    const day = Math.min(known.getUTCDate(), new Date(Date.UTC(year, month + 1, 0)).getUTCDate())
    return Date.UTC(year, month, day) + renews % DAY
  }
  let months = (today.getUTCFullYear() - known.getUTCFullYear()) * 12 + today.getUTCMonth() - known.getUTCMonth()
  if (renewal(months) > now) months -= 1
  return { start: renewal(months), end: renewal(months + 1) }
}

export const emptyCount = () => ({ hours: {}, seen: [], pending: [] })

/** Adds what GET /v1/usage lists to `state`, each request once. False when the answer isn't recognized. */
export function countRequests(state, body, now = Date.now()) {
  const rows = body?.recent_attempts
  if (!Array.isArray(rows)) return false
  const key = (row) => `${row.request_id}|${row.at}`
  const seen = new Set(state.seen)
  const listed = new Set(rows.map(key))
  const waiting = new Set(state.pending.map(([id]) => id))
  // Missed: a request that left the list before its price was in, or a full list with nothing known in it.
  const missed = state.pending.filter(([id]) => !listed.has(id)).map(([, at]) => at)
  if (rows.length >= LISTED && !rows.some((row) => seen.has(key(row)) || waiting.has(key(row)))) missed.push(Date.parse(rows.at(-1).at))
  if (missed.length) state.missedAt = Math.max(state.missedAt ?? 0, ...missed)

  state.pending = []
  for (const row of [...rows].reverse()) {
    const id = key(row), at = Date.parse(row.at)
    if (seen.has(id) || Number.isNaN(at)) continue
    // Still running, or not written down yet.
    if (row.cost_usd === null) {
      state.pending.push([id, at])
      continue
    }
    seen.add(id)
    if (!String(row.price_snapshot_id).startsWith("pass:")) continue
    const hour = Math.floor(at / HOUR)
    state.hours[hour] = (state.hours[hour] ?? 0) + Math.round((Number(row.inference_cost_usd) || 0) * 1e6)
    // The pass is paying again.
    if (row.outcome === "completed" && at > state.refused?.at) delete state.refused
  }
  state.seen = [...seen].slice(-5 * LISTED)
  for (const hour of Object.keys(state.hours)) if (hour * HOUR < now - 40 * DAY) delete state.hours[hour]
  state.balance = typeof body.balance_usd === "number" ? body.balance_usd : null
  return true
}

/** The count in the shape every reader returns. A refusal stands beside it until it ends. */
export function readPass(state, { allowance, renews }, now = Date.now()) {
  const { start, end } = passMonth(renews, now)
  const spent = Object.entries(state.hours).reduce((sum, [hour, value]) => (Number(hour) + 1) * HOUR > start ? sum + value : sum, 0) / 1e6
  const missing = state.missedAt >= start
  const month = {
    id: "month",
    label: `${end ? "Monthly" : "Last 30 days"}, counted here${missing ? ", some missing" : ""}`,
    // Only a refusal says the pass is used up, so a count made here stops short of that.
    percent: Math.min(99, Math.floor(spent / allowance * 1000) / 10),
    reached: false,
    resetAt: end,
    ...(end && !missing && spent < allowance * 0.99 ? { durationMs: end - start } : {}),
  }
  return {
    windows: [month, ...(state.refused?.until > now && state.refused.allowance === allowance ? [state.refused] : [])],
    ...(typeof state.balance === "number" ? { credits: { has: state.balance > 0, left: null } } : {}),
  }
}
