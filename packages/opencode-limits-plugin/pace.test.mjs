import assert from "node:assert/strict"
import test from "node:test"
import * as paceModule from "./pace.mjs"
import { readClaude, readGo, readGrok, readKimi, readMetaEvent, readOpenAI, readOpenAIHeaders } from "./readers.mjs"
import { readPass } from "./routerplus.mjs"

const HOUR = 3_600_000, DAY = 24 * HOUR, WEEK = 7 * DAY
const NOW = Date.parse("2027-02-02T20:55:00-05:00")
const RESET = Date.parse("2027-02-06T14:00:00-05:00")
const make = (percent, more = {}) => ({ id: "week", percent, reached: percent === 100, resetAt: RESET, durationMs: WEEK, ...more })
const source = "claude-agent/claude-1"
const unknown = { status: "unknown" }
const lasts = { status: "lasts-to-reset" }

function storage() {
  let state
  return { get: async () => structuredClone(state), set: async (_key, value) => { state = structuredClone(value) } }
}

test("a weekly Claude reading in Eastern time can project to Friday morning", async () => {
  const pace = await paceModule.createPace(storage())
  const week = readClaude({ rate_limits: { seven_day: { utilization: 58, resets_at: "2027-02-06T14:00:00-05:00" } } }).windows[0]
  pace.observe(source, [week], NOW)
  assert.deepEqual(pace.estimate(source, week, NOW), {
    observedAt: NOW, average: { status: "runs-out", at: Date.parse("2027-02-05T06:00:00-05:00") }, recent: unknown,
  })
})

test("equivalent reset time offsets keep one series", async () => {
  const pace = await paceModule.createPace(storage())
  const week = (utilization, resets_at) => readClaude({ rate_limits: { seven_day: { utilization, resets_at } } }).windows[0]
  pace.observe(source, [week(30, "2027-02-06T14:00:00-05:00")], NOW - 2 * HOUR)
  const latest = week(40, "2027-02-06T19:00:00Z")
  pace.observe(source, [latest], NOW)
  assert.equal(pace.estimate(source, latest, NOW).recent.status, "runs-out")
})

const chatGPT = (used_percent, reset_at, now) => readOpenAI({
  rate_limit: { primary_window: { used_percent, reset_at, limit_window_seconds: WEEK / 1000 } },
}, now).windows[0]

test("a ChatGPT page and reply one second apart in their reset keep the recent trend, including after restart", async () => {
  const disk = storage()
  const before = await paceModule.createPace(disk)
  const now = 1799104978 * 1000 - DAY
  before.observe("openai", [chatGPT(20, 1799104978, now - 2 * HOUR)], now - 2 * HOUR)
  before.observe("openai", [chatGPT(34, 1799104978, now - 5_000)], now - 5_000)
  await before.flush(disk)
  const pace = await paceModule.createPace(disk)
  const reply = readOpenAIHeaders(new Headers({
    "x-codex-primary-used-percent": "35", "x-codex-primary-window-minutes": "10080", "x-codex-primary-reset-at": "1799104979",
  }), now).windows[0]
  pace.observe("openai", [reply], now)
  assert.equal(pace.estimate("openai", reply, now).recent.status, "runs-out")
  assert.equal(pace.estimate("openai", chatGPT(35, 1799104978, now), now).recent.status, "runs-out")
})

test("ChatGPT's moving zero-use resets don't seed a recent rate when use starts", async () => {
  const pace = await paceModule.createPace(storage())
  for (const end of [1799199954, 1799200001, 1799200016]) {
    const at = end * 1000 - WEEK
    pace.observe("openai", [chatGPT(0, end, at)], at)
  }
  const at = 1799200016 * 1000 - WEEK + HOUR
  const first = chatGPT(10, 1799200016, at)
  pace.observe("openai", [first], at)
  assert.deepEqual(pace.estimate("openai", first, at).recent, unknown)
  const next = chatGPT(35, 1799200016, at + HOUR)
  pace.observe("openai", [next], at + HOUR)
  assert.equal(pace.estimate("openai", next, at + HOUR).recent.status, "runs-out")
})

test("small reset changes can't creep into a different window", async () => {
  const pace = await paceModule.createPace(storage())
  const reset = 1799104978
  const now = reset * 1000 - DAY
  pace.observe("openai", [chatGPT(20, reset, now - 2 * HOUR)], now - 2 * HOUR)
  const nearby = chatGPT(36, reset + 120, now - HOUR)
  pace.observe("openai", [nearby], now - HOUR)
  assert.equal(pace.estimate("openai", nearby, now - HOUR).recent.status, "runs-out")
  const later = chatGPT(52, reset + 240, now)
  pace.observe("openai", [later], now)
  assert.deepEqual(pace.estimate("openai", later, now).recent, unknown)
})

test("recent spikes differ from the window average and old samples aren't used", async () => {
  const pace = await paceModule.createPace(storage())
  pace.observe(source, [make(5)], NOW - 5 * HOUR)
  pace.observe(source, [make(25)], NOW - 2 * HOUR)
  pace.observe(source, [make(37)], NOW)
  const latest = pace.estimate(source, make(37), NOW)
  assert.deepEqual(latest.average, lasts)
  assert.deepEqual(latest.recent, { status: "runs-out", at: Date.parse("2027-02-03T12:00:00Z") })
  assert.deepEqual(pace.estimate(source, make(37), NOW + HOUR + 1).recent, unknown, "the first sample has aged out of the three-hour span")
})

test("too little use or elapsed time, and a rounding tie, give unknown", async () => {
  const pace = await paceModule.createPace(storage())
  pace.observe(source, [make(1)], NOW - HOUR)
  pace.observe(source, [make(2)], NOW)
  assert.deepEqual(pace.estimate(source, make(2), NOW), { observedAt: NOW, average: unknown, recent: unknown })
  const early = make(25, { resetAt: NOW + WEEK - 5 * 60_000 })
  pace.observe(source, [early], NOW)
  assert.deepEqual(pace.estimate(source, early, NOW).average, unknown)
  const tie = make(50, { resetAt: NOW + WEEK / 2 })
  pace.observe(source, [tie], NOW)
  assert.deepEqual(pace.estimate(source, tie, NOW).average, unknown)
})

test("unknown duration, expired reset and stale samples never give a projection", async () => {
  const pace = await paceModule.createPace(storage())
  for (const window of [make(50, { resetAt: null }), make(50, { durationMs: undefined }), make(50, { resetAt: NOW - 1 })]) {
    pace.observe(source, [window], NOW)
    assert.equal(pace.estimate(source, window, NOW), undefined)
  }
  pace.observe(source, [make(57)], NOW)
  assert.equal(pace.estimate(source, make(57), NOW + 2 * HOUR + 1), undefined)
  assert.equal(pace.estimate(source, make(57), RESET), undefined)
})

test("the reported end of an allowance is a fact, not a forecast", async () => {
  const pace = await paceModule.createPace(storage())
  const reached = { ...make(null), reached: true }
  pace.observe(source, [reached], NOW)
  const usedUp = { status: "used-up" }
  assert.deepEqual(pace.estimate(source, reached, NOW), { observedAt: NOW, average: usedUp, recent: usedUp })
})

test("a corrupt sample record doesn't stop the meter from starting fresh", async () => {
  const disk = { get: async () => ({ windows: [["bad", {}]] }) }
  const pace = await paceModule.createPace(disk)
  pace.observe(source, [make(57)], NOW, "verified@example.invalid")
  assert.equal(pace.estimate(source, make(57), NOW, "verified@example.invalid").average.status, "runs-out")
  const unreadable = await paceModule.createPace({ get: async () => ({ windows: "not a history" }) })
  assert.equal(unreadable.estimate(source, make(57), NOW), undefined)
})

test("the tool distinguishes an old reading from an unavailable reading", async () => {
  const tool = paceModule.paceTool(async () => [
    { name: "Plan", checkedAt: Date.now() - 3 * HOUR, windows: [{ ...make(40), resetAt: 1e30 }] },
    { name: "Claude", accounts: [{ ordinal: 2, state: "stale", windows: [] }] },
  ])
  const { content } = await tool.execute()
  assert.match(content, /40% used \(last known\); reset unknown; avg unknown, recent unknown/)
  assert.match(content, /Claude 2: usage out of date/)
})

test("a projected run-out that already passed doesn't claim the allowance is used up", async () => {
  const pace = await paceModule.createPace(storage())
  const window = make(90, { id: "5h", durationMs: 5 * HOUR, resetAt: NOW + 3 * HOUR })
  pace.observe(source, [window], NOW)
  assert.equal(pace.estimate(source, window, NOW).average.status, "runs-out")
  assert.deepEqual(pace.estimate(source, window, NOW + HOUR).average, unknown)
})

test("a new reset or a lower percentage forgets the prior trend", async () => {
  for (const latest of [make(51, { resetAt: RESET + HOUR }), make(24)]) {
    const pace = await paceModule.createPace(storage())
    pace.observe(source, [make(25)], NOW - 2 * HOUR)
    pace.observe(source, [make(40)], NOW - HOUR)
    assert.equal(pace.estimate(source, make(40), NOW - HOUR).recent.status, "runs-out")
    pace.observe(source, [latest], NOW)
    assert.deepEqual(pace.estimate(source, latest, NOW).recent, unknown)
  }
})

test("Claude profiles survive restart without sharing samples or saving the login", async () => {
  const disk = storage()
  const first = await paceModule.createPace(disk)
  const other = "claude-agent/claude-2"
  first.observe(source, [make(20)], NOW - 2 * HOUR, "first@example.invalid")
  first.observe(other, [make(35)], NOW - 2 * HOUR, "second@example.invalid")
  await first.flush(disk)
  assert.doesNotMatch(JSON.stringify(await disk.get()), /example\.invalid/)
  const reboot = await paceModule.createPace(disk)
  reboot.observe(source, [make(35)], NOW, "first@example.invalid")
  reboot.observe(other, [make(35)], NOW, "second@example.invalid")
  assert.equal(reboot.estimate(source, make(35), NOW, "first@example.invalid").recent.status, "runs-out")
  assert.deepEqual(reboot.estimate(other, make(35), NOW, "second@example.invalid").recent, unknown)
  reboot.observe(source, [make(45)], NOW + HOUR, "changed@example.invalid")
  assert.deepEqual(reboot.estimate(source, make(45), NOW + HOUR, "changed@example.invalid").recent, unknown)
})

test("frequent readings keep only a few samples and don't refresh other windows", async () => {
  const disk = storage()
  const pace = await paceModule.createPace(disk)
  const daily = make(40, { id: "day", resetAt: NOW + HOUR, durationMs: DAY })
  pace.observe(source, [daily, make(35)], NOW - 2.5 * HOUR)
  for (let minute = 149; minute >= 0; minute--) pace.observe(source, [make(35)], NOW - minute * 60_000)
  await pace.flush(disk)
  const row = (await disk.get()).windows.find(([key]) => key === JSON.stringify([source, "week"]))[1]
  assert.ok(row.samples.length <= 13, "150 observations are downsampled")
  assert.equal(pace.estimate(source, daily, NOW), undefined)
  assert.deepEqual(pace.estimate(source, make(35), NOW).recent, unknown, "a rounded flat line is not proof of zero use")
})

test("readers pass exact durations, not display bucket lengths or guessed months", () => {
  const openai = (window) => readOpenAI({ rate_limit: { primary_window: { used_percent: 40, reset_at: RESET, ...window } } }).windows[0]
  assert.equal(openai({ window_minutes: 480 }).durationMs, 8 * HOUR)
  assert.equal(openai({}).durationMs, undefined)
  assert.equal(readGrok({ usagePercent: 20, billingPeriodStart: RESET - 11 * DAY, billingPeriodEnd: RESET }).windows[0].durationMs, 11 * DAY)
  assert.equal(readGo({ rolling: { percent: 40, resetsAt: RESET } }).windows[0].durationMs, 5 * HOUR)
  assert.equal(readGo({ monthly: { percent: 40, resetsAt: RESET } }).windows[0].durationMs, undefined)
  const kimi = readKimi({ limits: [{ window: { duration: 8, timeUnit: "TIME_UNIT_HOUR" }, detail: { limit: 100, used: 40, resetTime: RESET } }] })
  assert.equal(kimi.windows[0].durationMs, 8 * HOUR)
  const meta = readMetaEvent(JSON.stringify({ type: "response.subscription_usage", subscription: { weekly: { used_percent: 30, resets_at: RESET } } }))
  assert.equal(meta.windows[0].durationMs, WEEK)
  const pass = { allowance: 125, renews: Date.parse("2027-02-01T00:00:00Z") }
  const state = { hours: {} }
  assert.equal(readPass(state, pass, NOW).windows[0].durationMs, 28 * DAY)
  assert.equal(readPass({ ...state, missedAt: NOW }, pass, NOW).windows[0].durationMs, undefined)
})
