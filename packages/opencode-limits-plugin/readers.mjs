// Turns what each service reports into one shape:
// { windows: [{ id, label, percent, reached, resetAt, model? }], credits?: { has, left } }
// `percent` is 0-100 or null, `resetAt` is milliseconds or null, and `model` limits a window to one model family.
// `durationMs` is present only when the provider gives the duration or defines the window length.
// A reader that doesn't recognize an answer returns null, which means unknown and never "nothing used".

const MINUTE = 60_000
const HOUR = 60 * MINUTE
const WEEK = 7 * 24 * HOUR

const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value)
const number = (value) => {
  const parsed = typeof value === "string" && value.trim() ? Number(value) : value
  return typeof parsed === "number" && Number.isFinite(parsed) ? parsed : null
}
/** Seconds, milliseconds or a date text. */
export const timeOf = (value) => {
  const parsed = number(value)
  if (parsed !== null) return parsed <= 0 ? null : parsed < 1e11 ? parsed * 1000 : parsed
  const date = typeof value === "string" ? Date.parse(value) : NaN
  return Number.isNaN(date) ? null : date
}

const KINDS = { "5h": "5 hours", day: "Daily", week: "Weekly", month: "Monthly" }
const kindOf = (minutes) => minutes <= 12 * 60 ? "5h" : minutes <= 2 * 24 * 60 ? "day" : minutes <= 14 * 24 * 60 ? "week" : "month"

function windowOf(kind, percent, resetAt, { reached = false, model, durationMs } = {}) {
  const used = number(percent)
  if (used === null && !reached) return null
  return {
    id: model ? `${kind}:${model.toLowerCase()}` : kind,
    label: model ? `${KINDS[kind]}, ${model}` : KINDS[kind],
    percent: used === null ? null : Math.min(100, Math.max(0, used)),
    reached: reached || used >= 100,
    resetAt: timeOf(resetAt),
    ...(model ? { model } : {}),
    ...(durationMs > 0 ? { durationMs } : {}),
  }
}

/** The service can refuse without naming the window. It is then the fullest one. */
function markFullest(windows, refused) {
  if (!refused || !windows.length || windows.some((window) => window.reached)) return windows
  const fullest = windows.reduce((left, right) => (right.percent ?? 0) > (left.percent ?? 0) ? right : left)
  return windows.map((window) => window === fullest ? { ...window, reached: true } : window)
}

const result = (windows, credits) => {
  const found = windows.filter(Boolean)
  return found.length ? { windows: found, ...(credits ? { credits } : {}) } : null
}

// ChatGPT -----------------------------------------------------------------

function openaiCredits(value) {
  if (!isObject(value) || typeof value.has_credits !== "boolean") return undefined
  return { has: value.has_credits || value.unlimited === true, left: value.unlimited ? null : number(value.balance) }
}

function openaiLimit(limit, model, now) {
  if (!isObject(limit)) return []
  const windows = [["5h", limit.primary_window ?? limit.primary], ["week", limit.secondary_window ?? limit.secondary]].map(([position, value]) => {
    if (!isObject(value)) return null
    const minutes = number(value.window_minutes) ?? (number(value.limit_window_seconds) ?? 0) / 60
    const after = number(value.reset_after_seconds)
    return windowOf(minutes > 0 ? kindOf(minutes) : position, value.used_percent,
      value.reset_at ?? (after === null ? null : now + after * 1000), { model, durationMs: minutes * MINUTE })
  }).filter(Boolean)
  return markFullest(windows, limit.allowed === false || limit.limit_reached === true)
}

/** The page ChatGPT's own apps read. A model can have a limit of its own beside the plan's. */
export function readOpenAI(body, now = Date.now()) {
  if (!isObject(body?.rate_limit)) return null
  const own = Array.isArray(body.additional_rate_limits) ? body.additional_rate_limits : []
  return result([
    ...openaiLimit(body.rate_limit, undefined, now),
    ...own.flatMap((item) => typeof item?.limit_name === "string" ? openaiLimit(item.rate_limit, item.limit_name, now) : []),
  ], openaiCredits(body.credits))
}

/** ChatGPT also reports its limits with every reply: as headers over HTTP. */
export function readOpenAIHeaders(headers, now = Date.now()) {
  const flag = (name) => ({ true: true, 1: true, false: false, 0: false })[headers.get(name)?.toLowerCase()]
  const windows = []
  for (const [name] of headers) {
    const prefix = /^(x-.+)-primary-used-percent$/i.exec(name)?.[1]
    if (!prefix) continue
    const model = prefix.toLowerCase() === "x-codex" ? undefined : headers.get(`${prefix}-limit-name`)
    if (model === null) continue
    const part = (position) => ({
      used_percent: headers.get(`${prefix}-${position}-used-percent`),
      window_minutes: headers.get(`${prefix}-${position}-window-minutes`),
      reset_at: headers.get(`${prefix}-${position}-reset-at`),
    })
    windows.push(...openaiLimit({ primary: part("primary"), secondary: part("secondary") }, model, now))
  }
  return result(windows, openaiCredits({
    has_credits: flag("x-codex-credits-has-credits"), unlimited: flag("x-codex-credits-unlimited"), balance: headers.get("x-codex-credits-balance"),
  }))
}

/** Over a WebSocket it is a message of its own. */
export function readOpenAIFrame(frame, now = Date.now()) {
  if (typeof frame !== "string" || !frame.includes("codex.rate_limits")) return null
  let event
  try { event = JSON.parse(frame) } catch { return null }
  if (event?.type === "codex.rate_limits") {
    // Another limit's windows can't be told from the plan's, so leave them to the page.
    const name = event.metered_limit_name ?? event.limit_name
    if (name && String(name).toLowerCase() !== "codex") return null
    return result(openaiLimit(event.rate_limits, undefined, now), openaiCredits(event.credits))
  }
  return null
}

// Claude ------------------------------------------------------------------

const CLAUDE = { five_hour: ["5h"], seven_day: ["week"], seven_day_opus: ["week", "Opus"], seven_day_sonnet: ["week", "Sonnet"] }
const fixedDuration = { "5h": 5 * HOUR, week: WEEK }

/** Claude Code's own usage answer. */
export function readClaude(answer) {
  const limits = answer?.rate_limits
  if (!isObject(limits)) return null
  const named = Object.entries(CLAUDE).map(([key, [kind, model]]) =>
    windowOf(kind, limits[key]?.utilization, limits[key]?.resets_at, { model, durationMs: fixedDuration[kind] }))
  const scoped = (Array.isArray(limits.model_scoped) ? limits.model_scoped : [])
    .map((item) => typeof item?.display_name === "string" ? windowOf("week", item.utilization, item.resets_at, { model: item.display_name }) : null)
  const windows = [...named, ...scoped].filter(Boolean)
  const extra = limits.extra_usage
  const limit = number(extra?.monthly_limit)
  return result(windows.filter((window, index) => windows.findIndex((other) => other.id === window.id) === index),
    typeof extra?.is_enabled === "boolean" ? { has: extra.is_enabled && !(limit !== null && (number(extra.used_credits) ?? 0) >= limit), left: null } : undefined)
}

/** Claude Code reports the limit it is closest to with a reply. There, used is a fraction. */
export function readClaudeReply(info) {
  const [kind, model] = CLAUDE[info?.rateLimitType] ?? []
  if (!kind) return null
  const extra = info.isUsingOverage === true || info.overageInUse === true
  const used = number(info.utilization)
  return result([windowOf(kind, used === null ? null : used * 100, info.resetsAt,
    { model, reached: info.status === "rejected" || extra, durationMs: fixedDuration[kind] })],
    extra ? { has: true, left: null } : undefined)
}

// Others ------------------------------------------------------------------

export function readGrok(body) {
  const config = isObject(body?.config) ? body.config : body
  if (!isObject(config)) return null
  const percent = config.creditUsagePercent ?? config.usagePercent ?? config.productUsage?.[0]?.usagePercent
  const start = timeOf(config.currentPeriod?.start ?? config.billingPeriodStart)
  const end = timeOf(config.currentPeriod?.end ?? config.billingPeriodEnd)
  const durationMs = start && end ? end - start : undefined
  return result([windowOf(durationMs > 0 ? kindOf(durationMs / MINUTE) : "week", percent, end, { durationMs })])
}

export function readGo(body) {
  const usage = isObject(body?.usage) ? body.usage : body
  if (!isObject(usage)) return null
  return result([["5h", usage.rolling], ["week", usage.weekly], ["month", usage.monthly]].map(([kind, value]) =>
    isObject(value) ? windowOf(kind, value.percent, value.resetsAt,
      { reached: value.limited === true || value.status === "rate-limited", durationMs: fixedDuration[kind] }) : null))
}

export function readKimi(body) {
  const root = isObject(body?.data?.quota) ? body.data.quota : body
  if (!isObject(root)) return null
  const ratio = (kind, value) => isObject(value) && number(value.used_ratio) !== null
    ? windowOf(kind, number(value.used_ratio) * 100, value.reset_time, { durationMs: fixedDuration[kind] }) : null
  const count = (kind, value, durationMs) => {
    const limit = number(value?.limit)
    const used = number(value?.used) ?? (number(value?.remaining) === null ? null : limit - number(value.remaining))
    return limit > 0 && used !== null ? windowOf(kind, used / limit * 100, value.resetTime ?? value.reset_time, { durationMs }) : null
  }
  const units = { TIME_UNIT_MINUTE: 1, TIME_UNIT_HOUR: 60, TIME_UNIT_DAY: 24 * 60 }
  const counted = (Array.isArray(root.limits) ? root.limits : []).map((item) => {
    const minutes = (number(item?.window?.duration) ?? 0) * (units[item?.window?.timeUnit] ?? 0)
    return minutes > 0 ? count(kindOf(minutes), item.detail, minutes * MINUTE) : null
  })
  const all = [ratio("5h", root.usages?.limit_5h), ratio("week", root.usages?.limit_7d), ratio("month", root.usages?.limit_month_total), ...counted, count("week", root.usage)].filter(Boolean)
  return result(all.filter((window, index) => all.findIndex((other) => other.id === window.id) === index))
}

/** Meta has no page for it, only a message inside its replies. */
export function readMetaEvent(text) {
  if (typeof text !== "string" || !text.includes("response.subscription_usage")) return null
  for (const line of text.split("\n")) {
    let event
    try { event = JSON.parse(line.replace(/^data:/, "")) } catch { continue }
    const plan = event?.type === "response.subscription_usage" && event.subscription
    if (!isObject(plan)) continue
    const minutes = number(plan.window?.window_duration_mins)
    return result([
      windowOf(minutes > 0 ? kindOf(minutes) : "5h", plan.window?.used_percent, plan.window?.resets_at, { durationMs: minutes * MINUTE }),
      windowOf("week", plan.weekly?.used_percent, plan.weekly?.resets_at, { durationMs: WEEK }),
    ])
  }
  return null
}

// Refusals ----------------------------------------------------------------

const QUOTA = new Set(["provider.quota", "provider.go-limit", "provider.free-limit", "provider.chatgpt-limit", "provider.chatgpt-workspace-limit"])

/** OpenCode gives every Google plan refusal the same type, so only its words tell a used-up allowance apart. It also writes the reset there, as "3d 4h". */
function googleReset(message, now) {
  const [, days, hours, minutes] = /resets in (?:(\d+)d ?)?(?:(\d+)h ?)?(?:(\d+)m)?/.exec(message) ?? []
  const wait = (days ?? 0) * 24 * HOUR + (hours ?? 0) * HOUR + (minutes ?? 0) * MINUTE
  return wait ? now + wait : null
}

/** A used-up plan, told apart from a brief "too many requests". Null when the failure is something else. */
export function readRefusal(error, now = Date.now(), provider) {
  const body = String(error?.response?.body ?? "")
  if (!QUOTA.has(error?.type) && !(error?.status === 429 && /usage_limit_reached/.test(`${body} ${error.message}`))) return null
  const google = provider === "google-ai-plan"
  if (google && !/reached your monthly/i.test(error.message ?? "")) return null
  const named = /"resets?_at"\s*:\s*"?([^",}\s]+)/i.exec(body)?.[1] ?? /"resetsAt"\s*:\s*"?([^",}\s]+)/.exec(body)?.[1]
  const wait = number(error.retryAfterMs)
  // Short waits belong to brief limits. Without a time, the plan is asked again after an hour.
  const resetAt = timeOf(named) ?? (google ? googleReset(error.message, now) : null) ?? (wait > MINUTE ? now + wait : null)
  return { windows: [{ id: "refused", label: null, percent: null, reached: true, resetAt, until: resetAt ?? now + HOUR }] }
}
