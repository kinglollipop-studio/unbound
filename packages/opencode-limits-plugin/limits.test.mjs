import assert from "node:assert/strict"
import test from "node:test"
import { alertText, dueAlerts, merge, summarize } from "./index.mjs"
import * as read from "./readers.mjs"

const NOW = Date.UTC(2026, 11, 23, 19, 30)
const HOUR = 3_600_000
const SATURDAY = 1798322345
const ids = (reading) => reading.windows.map((window) => [window.id, window.percent, window.reached])

test("ChatGPT: the weekly window can come first, and credits are read", () => {
  const reading = read.readOpenAI({
    rate_limit: { allowed: true, limit_reached: false, primary_window: { used_percent: 83, limit_window_seconds: 604800, reset_at: SATURDAY }, secondary_window: null },
    credits: { has_credits: true, unlimited: false, balance: "2247.61" },
  }, NOW)
  assert.deepEqual(reading, { windows: [{ id: "week", label: "Weekly", percent: 83, reached: false, resetAt: SATURDAY * 1000, durationMs: 168 * HOUR }], credits: { has: true, left: 2247.61 } })
})

test("ChatGPT: a refusal marks the fullest window even below 100%", () => {
  const limit = { allowed: false, primary_window: { used_percent: 20, limit_window_seconds: 18000 }, secondary_window: { used_percent: 99, limit_window_seconds: 604800 } }
  assert.deepEqual(ids(read.readOpenAI({ rate_limit: limit }, NOW)), [["5h", 20, false], ["week", 99, true]])
})

test("ChatGPT: a model's own limit only counts for that model", () => {
  const reading = read.readOpenAI({
    rate_limit: { allowed: true, primary_window: { used_percent: 10, limit_window_seconds: 604800 } },
    additional_rate_limits: [{ limit_name: "GPT-6.3-Codex-Spark", rate_limit: { allowed: false, limit_reached: true, primary_window: { used_percent: 100, limit_window_seconds: 18000, reset_at: SATURDAY } } }],
  }, NOW)
  const entry = merge({ name: "ChatGPT" }, reading, true, NOW)
  assert.equal(summarize(entry, "gpt-6.3-astra", NOW).reached, false)
  assert.equal(summarize(entry, "gpt-6.3-codex-spark", NOW).reached, true)
  assert.equal(summarize(entry, undefined, NOW).state, "ok")
})

test("ChatGPT: reply headers and WebSocket messages", () => {
  const headers = new Headers({
    "x-codex-primary-used-percent": "96.5", "x-codex-primary-window-minutes": "10080", "x-codex-primary-reset-at": String(SATURDAY),
    "x-codex-bengalfox-primary-used-percent": "100", "x-codex-bengalfox-limit-name": "gpt-6.3-codex-spark",
    "x-codex-credits-has-credits": "True", "x-codex-credits-unlimited": "false", "x-codex-credits-balance": "12",
  })
  const reading = read.readOpenAIHeaders(headers, NOW)
  assert.deepEqual(ids(reading), [["5h:gpt-6.3-codex-spark", 100, true], ["week", 96.5, false]])
  assert.deepEqual(reading.credits, { has: true, left: 12 })
  assert.equal(read.readOpenAIHeaders(new Headers({ "content-type": "text/plain" })), null)
  const frame = (extra) => JSON.stringify({ type: "codex.rate_limits", rate_limits: { primary: { used_percent: 97, window_minutes: 10080, reset_at: SATURDAY } }, ...extra })
  assert.deepEqual(ids(read.readOpenAIFrame(frame())), [["week", 97, false]])
  assert.equal(read.readOpenAIFrame(frame({ metered_limit_name: "codex_other" })), null)
  assert.equal(read.readOpenAIFrame('{"type":"response.output_text.delta","delta":"codex.rate_limits"}'), null)
})

test("Claude: the usage answer and the note with a reply", () => {
  const reading = read.readClaude({ rate_limits: {
    five_hour: { utilization: 34, resets_at: "2026-12-23T23:10:00Z" }, seven_day: { utilization: 41, resets_at: null }, seven_day_sonnet: { utilization: 5, resets_at: null },
    model_scoped: [{ display_name: "Sonnet", utilization: 5, resets_at: null }, { display_name: "Fable", utilization: 100, resets_at: null }],
    extra_usage: { is_enabled: true, monthly_limit: 50, used_credits: 50, utilization: 100 },
  } })
  assert.deepEqual(ids(reading), [["5h", 34, false], ["week", 41, false], ["week:sonnet", 5, false], ["week:fable", 100, true]])
  assert.equal(reading.credits.has, false)
  assert.equal(read.readClaude({ rate_limits_available: false, rate_limits: null }), null)
  assert.deepEqual(ids(read.readClaudeReply({ status: "allowed_warning", rateLimitType: "five_hour", utilization: 0.96, resetsAt: SATURDAY })), [["5h", 96, false]])
  assert.deepEqual(ids(read.readClaudeReply({ status: "rejected", rateLimitType: "seven_day", resetsAt: SATURDAY })), [["week", null, true]])
  assert.equal(read.readClaudeReply(undefined), null)
})

test("Grok, OpenCode Go, Kimi and Meta", () => {
  assert.deepEqual(ids(read.readGrok({ config: { creditUsagePercent: 12, billingPeriodStart: "2026-12-20T00:00:00Z", billingPeriodEnd: "2026-12-27T00:00:00Z" } })), [["week", 12, false]])
  assert.deepEqual(ids(read.readGo({ usage: { rolling: { percent: 5 }, weekly: { percent: 60 }, monthly: { percent: 100 } } })), [["5h", 5, false], ["week", 60, false], ["month", 100, true]])
  assert.deepEqual(ids(read.readKimi({ usage: { limit: "100", used: "40", resetTime: "2026-12-27T00:00:00Z" }, limits: [{ window: { duration: 300, timeUnit: "TIME_UNIT_MINUTE" }, detail: { limit: "50", remaining: "25" } }] })), [["5h", 50, false], ["week", 40, false]])
  assert.deepEqual(ids(read.readMetaEvent('data: {"type":"response.created"}\n\ndata: {"type":"response.subscription_usage","subscription":{"window":{"used_percent":12,"resets_at":1798322345,"window_duration_mins":300},"weekly":{"used_percent":20,"resets_at":1798322345}}}\n\n')), [["5h", 12, false], ["week", 20, false]])
})

test("An answer nobody recognizes is unknown, not zero", () => {
  for (const reader of [read.readOpenAI, read.readClaude, read.readGrok, read.readGo, read.readKimi, read.readMetaEvent]) {
    for (const body of [null, {}, [], "<html>", { error: "no" }, { usage: {} }, { rate_limit: {} }]) assert.equal(reader(body), null)
  }
  assert.deepEqual([summarize(undefined).reached, summarize(undefined).state, summarize(undefined).hasCredits], [null, "unknown", null])
})

test("A refusal is told apart from a brief wait", () => {
  assert.equal(read.readRefusal({ type: "provider.rate-limit", status: 429, message: "Too many requests", retryAfterMs: 2000 }), null)
  assert.equal(read.readRefusal({ type: "provider.internal", status: 500, message: "boom" }), null)
  const named = read.readRefusal({ type: "provider.rate-limit", status: 429, message: "x", response: { body: `{"error":{"type":"usage_limit_reached","resets_at":${SATURDAY}}}` } }, NOW)
  assert.equal(named.windows[0].resetAt, SATURDAY * 1000)
  assert.equal(read.readRefusal({ type: "provider.quota", message: "limit", retryAfterMs: 2 * HOUR }, NOW).windows[0].resetAt, NOW + 2 * HOUR)
  const blind = read.readRefusal({ type: "provider.quota", message: "limit" }, NOW)
  assert.deepEqual([blind.windows[0].resetAt, blind.windows[0].until], [null, NOW + HOUR])
})

const entryOf = (percent, extra = {}) => ({ name: "ChatGPT", checkedAt: NOW, windows: [{ id: "week", label: "Weekly", percent, reached: percent >= 100, resetAt: SATURDAY * 1000, ...extra }] })

test("The blocking window is the one that resets last", () => {
  const entry = { name: "Claude", checkedAt: NOW, windows: [
    { id: "5h", percent: 100, reached: true, resetAt: NOW + HOUR }, { id: "week", percent: 100, reached: true, resetAt: NOW + 50 * HOUR }] }
  const { label, resetAt, reached } = summarize(entry, "sonnet", NOW)
  assert.deepEqual([label, resetAt, reached], ["weekly Claude allowance", NOW + 50 * HOUR, true])
})

test("A reading ends with its window or its age", () => {
  assert.equal(summarize(entryOf(100), "gpt", SATURDAY * 1000 + 1).reached, null)
  assert.equal(summarize(entryOf(50), "gpt", NOW + 3 * HOUR).reached, null)
  assert.equal(summarize(entryOf(100), "gpt", NOW + 3 * HOUR).reached, true)
})

test("A reply that names one window keeps the others, and a page replaces them all", () => {
  let entry = merge({ name: "Claude" }, { windows: [{ id: "5h", percent: 10, reached: false, resetAt: null }, { id: "week", percent: 20, reached: false, resetAt: null }] }, true, NOW)
  entry = merge(entry, { windows: [{ id: "week", percent: null, reached: true, resetAt: null }] }, false, NOW)
  assert.deepEqual(entry.windows.map((window) => [window.id, window.percent, window.reached]), [["5h", 10, false], ["week", 20, true]])
  assert.equal(merge(entry, { windows: [{ id: "week", percent: 0, reached: false, resetAt: null }] }, true, NOW).windows.length, 1)
})

const run = (entry, ledger, options = {}) => dueAlerts("openai", entry, ledger, { now: NOW, quiet: false, firstSeen: { "openai/week": NOW - HOUR }, ...options })
const kinds = (outcome) => outcome.alerts.map((alert) => alert.kind)

test("Each alert is sent once per limit", () => {
  const first = run(entryOf(95), {})
  assert.deepEqual(kinds(first), ["near"])
  assert.deepEqual(kinds(run(entryOf(97), first.ledger)), [])
  assert.deepEqual(kinds(run(entryOf(94), first.ledger)), [])
  assert.deepEqual(kinds(run(entryOf(95), run(entryOf(94), first.ledger).ledger)), [])
  const full = run(entryOf(100), first.ledger)
  assert.deepEqual(kinds(full), ["reached"])
  assert.deepEqual(kinds(run(entryOf(99), full.ledger)), [])
  const back = run(entryOf(1), full.ledger)
  assert.deepEqual([kinds(back), back.ledger], [["available"], {}])
})

test("A jump past 95% sends only the alert at 100%", () => assert.deepEqual(kinds(run(entryOf(100), {})), ["reached"]))

test("A pause that is asking replaces the alert at 100%", () => {
  const asked = run(entryOf(100), {}, { asking: true })
  assert.deepEqual([kinds(asked), kinds(run(entryOf(100), asked.ledger))], [[], []])
  assert.deepEqual(kinds(run(entryOf(100), {}, { firstSeen: { "openai/week": NOW } })), [], "a busy chat gets time to ask first")
})

test("Quiet hours hold an alert, and it is dropped if it stopped being true", () => {
  const held = run(entryOf(96), {}, { quiet: true })
  assert.deepEqual([kinds(held), held.ledger], [[], {}])
  assert.deepEqual(kinds(run(entryOf(96), held.ledger)), ["near"])
  assert.deepEqual(kinds(run(entryOf(2), held.ledger)), [])
})

test("Alerts that are off stay silent and don't come later", () => {
  const off = run(entryOf(96), {}, { muted: true })
  assert.deepEqual([kinds(off), kinds(run(entryOf(97), off.ledger))], [[], []])
})

test("A reset is announced also when the old window is simply gone", () => {
  const full = run(entryOf(100), {}).ledger
  const later = SATURDAY * 1000 + 1
  assert.deepEqual(kinds(run(entryOf(100), full, { now: later })), ["available"])
  assert.deepEqual(kinds(run({ name: "ChatGPT", windows: [] }, full)), [], "not before the reset")
})

test("Google: only a used-up allowance counts, not a missing model or plan", () => {
  const refusal = (message) => read.readRefusal({ type: "provider.quota", status: 402, message }, NOW, "google-ai-plan")
  const used = "You've reached your monthly Google AI Ultra allowance in third-party apps."
  assert.equal(refusal(`${used} It resets in 3d 4h. Switch to a Gemini API key`).windows[0].resetAt, NOW + 76 * HOUR)
  assert.equal(refusal(`${used} It resets in 45m.`).windows[0].resetAt, NOW + 0.75 * HOUR)
  assert.equal(refusal(`${used} Switch to a Gemini API key`).windows[0].resetAt, null)
  assert.equal(refusal("This model or feature isn't available on the Google AI Ultra plan. Switch to another Gemini model or use a Gemini API key."), null)
  assert.equal(refusal("Your Google account doesn't have an eligible Google AI Ultra plan."), null)
})

test("A refusal and the page don't alert twice for one limit", () => {
  const refused = run({ name: "ChatGPT", windows: [{ id: "refused", percent: null, reached: true, resetAt: SATURDAY * 1000 }] }, {}, { firstSeen: { "openai/refused": 0 } })
  assert.deepEqual(kinds(refused), ["reached"])
  assert.deepEqual(kinds(run(entryOf(100), refused.ledger)), [])
})

test("Alert texts", () => {
  const text = (kind, options) => alertText({ kind, window: entryOf(95.7).windows[0] }, "ChatGPT", { timeZone: "America/New_York", now: NOW, ...options })
  assert.deepEqual(text("near"), { title: "ChatGPT is at 95%", body: "Your weekly ChatGPT allowance resets Saturday at 4:59 PM. Nothing has changed in your chats." })
  assert.deepEqual(text("reached"), { title: "ChatGPT is used up", body: "Your weekly ChatGPT allowance resets Saturday at 4:59 PM." })
  assert.equal(text("available", { waited: true }).body, "Paused chats that were waiting have carried on.")
  assert.equal(alertText({ kind: "reached", window: { id: "refused" } }, "Gemini").body, "Your Gemini allowance has run out.")
})
