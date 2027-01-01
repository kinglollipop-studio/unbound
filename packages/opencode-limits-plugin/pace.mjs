import { createHash, randomUUID } from "node:crypto"

const KEY = "unbound.limits.pace"
const MINUTE = 60_000
const HOUR = 60 * MINUTE
const RECENT = 3 * HOUR
const OLD = 2 * HOUR
const INTERVAL = 15 * MINUTE
const RESET_WOBBLE = 3 * MINUTE
const MAX_WINDOWS = 64

const unknown = { status: "unknown" }
const lasted = { status: "lasts-to-reset" }
const usedUp = { status: "used-up" }
const sameReset = (anchor, resetAt) => Number.isFinite(resetAt) && Math.abs(anchor - resetAt) <= RESET_WOBBLE

function project(resetAt, durationMs, [at, percent], [from, used], now, uncertainty) {
  const elapsed = at - from
  const change = percent - used
  if (elapsed < 30 * MINUTE || change < 3) return unknown
  const left = 100 - percent
  const earliest = at + Math.max(0, left - 1) * elapsed / (change + uncertainty)
  const latest = at + (left + 1) * elapsed / (change - uncertainty)
  if (earliest >= resetAt) return lasted
  if (latest >= resetAt) return unknown
  const estimate = at + left * elapsed / change
  const step = durationMs < 24 * HOUR ? INTERVAL : HOUR
  const rounded = Math.round(estimate / step) * step
  return rounded > now && rounded < resetAt ? { status: "runs-out", at: rounded } : unknown
}

/** One bounded history shared by all locations. Saved with the existing meter tick, not on each reply. */
export async function createPace(storage) {
  const saved = await storage.get(KEY).catch(() => null)
  const salt = typeof saved?.salt === "string" ? saved.salt : randomUUID()
  const windows = new Map()
  for (const entry of Array.isArray(saved?.windows) ? saved.windows.slice(-MAX_WINDOWS) : []) {
    if (!Array.isArray(entry)) continue
    const [key, row] = entry
    if (typeof key === "string" && Array.isArray(row?.latest) && Array.isArray(row.samples)) windows.set(key, row)
  }
  let dirty = false

  // Only to match successive observations of the same verified Claude login. Never retain the login itself.
  const fingerprint = (identity) => identity == null ? null : createHash("sha256").update(salt).update(identity).digest("hex")
  const keyOf = (source, id) => JSON.stringify([source, id])
  const clear = (source) => {
    for (const [key, row] of windows) if (row.source === source) {
      windows.delete(key)
      dirty = true
    }
  }

  return {
    observe(source, readings, at, identity, trackRecent = true) {
      const account = fingerprint(identity)
      if (account && [...windows.values()].some((row) => row.source === source && row.account !== account)) clear(source)
      for (const { id, percent, reached, resetAt, durationMs } of readings) {
        const key = keyOf(source, id)
        const old = windows.get(key)
        if (!Number.isFinite(resetAt) || resetAt <= at || !(durationMs > 0) || at < resetAt - durationMs ||
            (!Number.isFinite(percent) && !reached)) {
          if (windows.delete(key)) dirty = true
          continue
        }
        if (old?.latest[0] > at) continue
        // Page and reply clocks can disagree. Compare to the first reset we saw for
        // this series, so successive small changes can't drift into a new window.
        const anchor = old?.resetAnchor ?? old?.resetAt
        const same = old && old.account === account && old.resetAt > at && sameReset(anchor, resetAt) &&
          old.durationMs === durationMs && old.latest[1] !== 0 &&
          (old.latest[2] ? reached : reached || (percent > 0 && percent >= old.latest[1]))
        const samples = same ? old.samples.filter(([time]) => time >= at - RECENT) : []
        const bucket = (time) => Math.floor(time / INTERVAL)
        // Some unused windows advertise a reset that moves with the clock. Don't
        // let any of those readings become the start of a rate once use begins.
        const add = trackRecent && !reached && percent > 0 && (!samples.length || bucket(samples.at(-1)[0]) !== bucket(at))
        if (add) samples.push([at, percent])
        if (!same || add || resetAt !== old.resetAt || reached !== old.latest[2] || percent !== old.latest[1]) dirty = true
        // The most recently observed windows survive the hard global cap.
        windows.delete(key)
        windows.set(key, { source, account, resetAt, resetAnchor: same ? anchor : resetAt, durationMs, latest: [at, percent, reached], samples })
        if (windows.size > MAX_WINDOWS) windows.delete(windows.keys().next().value)
      }
    },

    estimate(source, window, now, identity) {
      const row = windows.get(keyOf(source, window.id))
      if (!row || (identity !== undefined && row.account !== fingerprint(identity)) ||
          !sameReset(row.resetAnchor ?? row.resetAt, window.resetAt) || row.durationMs !== window.durationMs) return
      const [observedAt, percent, reached] = row.latest
      if (observedAt > now || now - observedAt > OLD || row.resetAt <= now || window.resetAt <= now ||
          reached !== window.reached || (!reached && percent !== window.percent)) return
      if (reached) return { observedAt, average: usedUp, recent: usedUp }

      const { resetAt, durationMs } = window
      const from = row.samples.find(([time]) => time >= now - RECENT)
      return {
        observedAt,
        average: project(resetAt, durationMs, row.latest, [resetAt - durationMs, 0], now, 1),
        recent: from ? project(resetAt, durationMs, row.latest, from, now, 2) : unknown,
      }
    },

    clear,

    async flush(storage) {
      if (!dirty) return
      dirty = false
      try { await storage.set(KEY, { salt, windows: [...windows] }) } catch { dirty = true }
    },
  }
}

const result = {
  type: "object", required: ["status"],
  properties: { status: { enum: ["unknown", "lasts-to-reset", "runs-out", "used-up"] }, at: { type: "number" } },
}
export const paceSchema = {
  type: "object", required: ["observedAt", "average", "recent"],
  properties: { observedAt: { type: "number" }, average: result, recent: result },
}

function utc(at) {
  const date = new Date(at)
  return Number.isFinite(at) && Number.isFinite(date.getTime()) ? date.toISOString().replace(".000Z", "Z") : null
}
function forecast(estimate) {
  switch (estimate?.status) {
    case "runs-out": return utc(estimate.at) ? `runs out ~${utc(estimate.at)}` : "unknown"
    case "lasts-to-reset": return "lasts to reset"
    case "used-up": return "used up"
    default: return "unknown"
  }
}

function describe(providers) {
  const lines = []
  const now = Date.now()
  const plan = (name, { windows, checkedAt, state }) => {
    const stale = state === "stale" || (checkedAt != null && now - checkedAt > OLD)
    if (!windows.length) lines.push(`${name}: usage ${stale ? "out of date" : "unavailable"}`)
    for (const window of windows) {
      const percent = window.percent == null ? "usage unknown" : `${Math.floor(window.percent)}% used`
      const reset = utc(window.resetAt)
      const note = stale ? " (last known)" : window.reached ? " (used up)" : ""
      lines.push(`${name}${window.label ? ` · ${window.label}` : ""}: ${percent}${note}; reset ${reset ?? "unknown"}; avg ${forecast(window.pace?.average)}, recent ${forecast(window.pace?.recent)}`)
    }
  }
  for (const provider of providers) {
    if (provider.accounts) {
      for (const account of provider.accounts) plan(`${provider.name} ${account.ordinal}`, account)
    } else plan(provider.name, provider)
  }
  return lines.join("\n") || "No subscription meters."
}

export const paceTool = (providers) => ({
  name: "pace",
  description: "Read subscription usage, resets, and average and recent pace.",
  options: { namespace: "unbound_limits", codemode: { idempotent: true } },
  input: { type: "object", additionalProperties: false },
  execute: async () => ({ content: describe(await providers()) }),
})
