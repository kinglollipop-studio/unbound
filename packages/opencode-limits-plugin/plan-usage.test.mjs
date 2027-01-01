import assert from "node:assert/strict"
import test from "node:test"
import {
  addWait, emptyPlanUsage, localDay, normalizePlanUsage, planUsageSummary, pruneWaits, recentDays, validTimeZone,
} from "./plan-usage.mjs"

const MINUTE = 60_000
const HOUR = 3_600_000
const DAY = 24 * HOUR
const NOW = Date.UTC(2027, 0, 1, 15, 0) // 10:00 in New York, 20:30 in Kolkata
const PLAN_A = "openscale-plan"
const PLAN_B = "openscale-plan-2"
const MODEL = "deepseek/deepseek-v4.1-flash"

const prices = [
  { providerID: PLAN_A, id: MODEL, cost: [{ input: 0.06, output: 0.24, cache: { read: 0.003 } }] },
  { providerID: PLAN_B, id: MODEL, cost: [{ input: 0.06, output: 0.24, cache: { read: 0.003 } }] },
]

const report = (days, models = [
  { providerID: PLAN_A, modelID: MODEL, priced: true },
  { providerID: PLAN_B, modelID: MODEL, priced: true },
]) => ({ models, days })

test("summarises today and the last seven days from the usage report", () => {
  const state = emptyPlanUsage()
  addWait(state, PLAN_A, NOW - 5 * MINUTE, 1000, NOW)
  addWait(state, PLAN_A, NOW - 10 * MINUTE, 500, NOW)
  addWait(state, PLAN_A, NOW - 30 * MINUTE, 9000, NOW) // outside the 15-minute window
  addWait(state, PLAN_A, NOW + 2 * MINUTE, 7000, NOW) // too far ahead

  const days = [
    { date: "2027-01-01", used: [
      { model: 0, steps: 3, tokens: [1000, 230, 500, 50], cost: [0.05, 0.02, 0.001, 0.003] },
      { model: 2, steps: 9, tokens: [9999, 0, 0, 0], cost: [1, 0, 0, 0] },
    ] },
    { date: "2026-12-29", used: [{ model: 0, steps: 1, tokens: [2000, 100, 0, 0], cost: [0.1, 0.02, 0, 0] }] },
    { date: "2026-12-24", used: [{ model: 0, steps: 1, tokens: [9000000, 0, 0, 0], cost: [1, 0, 0, 0] }] }, // older than 7 days
  ]
  const models = [...prices, { providerID: "openscale", id: MODEL, cost: [{ input: 0.06, output: 0.24 }] }]
  const withOther = { ...report(days, [...report(days).models, { providerID: "openscale", modelID: MODEL, priced: true }]) }

  const a = planUsageSummary(state, withOther, PLAN_A, { now: NOW, timeZone: "America/New_York", models })
  assert.equal(a.counted, "server")
  assert.equal(a.timeZone, "America/New_York")
  assert.equal(a.today.answers, 3)
  assert.equal(a.today.tokens, 1000 + 230 + 500 + 50)
  assert.equal(a.today.costUsd, 0.074)
  assert.equal(a.last7Days.answers, 4)
  assert.equal(a.last7Days.tokens, 1780 + 2100)
  assert.equal(a.last7Days.costUsd, 0.194)
  assert.deepEqual(a.wait, { averageMs: 750, samples: 2, minutes: 15 })

  // A plan with no steps shows zero use and zero cost when its model has a price, but no wait.
  const b = planUsageSummary(state, withOther, PLAN_B, { now: NOW, timeZone: "America/New_York", models })
  assert.deepEqual(b.today, { answers: 0, tokens: 0, costUsd: 0 })
  assert.deepEqual(b.last7Days, { answers: 0, tokens: 0, costUsd: 0 })
  assert.equal(b.wait, undefined)
})

test("today follows the requested time zone's calendar days", () => {
  const at = Date.UTC(2027, 0, 1, 3, 0) // Dec 31 in New York, Jan 1 in UTC
  const delayed = Date.UTC(2027, 0, 1, 3, 0)
  const reportForZone = (date) => report([{ date, used: [{ model: 0, steps: 1, tokens: [100, 10, 0, 0], cost: [0, 0, 0, 0] }] }])
  const ny = planUsageSummary(emptyPlanUsage(), reportForZone("2026-12-31"), PLAN_A, { now: delayed, timeZone: "America/New_York", models: prices })
  const utc = planUsageSummary(emptyPlanUsage(), reportForZone("2027-01-01"), PLAN_A, { now: delayed, timeZone: "UTC", models: prices })
  assert.equal(ny.today.answers, 1)
  assert.equal(ny.last7Days.answers, 1)
  assert.equal(utc.today.answers, 1)
  assert.equal(planUsageSummary(emptyPlanUsage(), reportForZone("2026-12-24"), PLAN_A, { now: at, timeZone: "UTC", models: prices }).last7Days.answers, 0)
  assert.equal(localDay(Date.UTC(2027, 0, 1, 18, 30), "Asia/Kolkata"), "2027-01-02") // 00:00 IST
  assert.deepEqual(recentDays(Date.UTC(2027, 0, 1, 15, 0), "Asia/Kolkata", 3), ["2027-01-01", "2026-12-31", "2026-12-30"])
  assert.equal(validTimeZone("Not/AZone"), null)
  assert.equal(validTimeZone("America/New_York"), "America/New_York")
})

test("a price that is missing leaves the cost out, not zero", () => {
  const unpriced = report(
    [{ date: "2027-01-01", used: [{ model: 0, steps: 1, tokens: [100, 10, 0, 0], cost: null }] }],
    [{ providerID: PLAN_A, modelID: "unpriced/model", priced: false }],
  )
  const usage = planUsageSummary(emptyPlanUsage(), unpriced, PLAN_A, { now: NOW, timeZone: "UTC", models: [] })
  assert.equal(usage.today.answers, 1)
  assert.equal(usage.today.tokens, 110)
  assert.equal(usage.today.costUsd, undefined)
  assert.equal(usage.wait, undefined)

  // Without any price known for an unused plan, its cost is unknown too.
  const noPrice = planUsageSummary(emptyPlanUsage(), report([], [{ providerID: PLAN_B, modelID: MODEL, priced: false }]), PLAN_B, { now: NOW, timeZone: "UTC", models: [] })
  assert.equal(noPrice.today.costUsd, undefined)
  const configured = planUsageSummary(emptyPlanUsage(), report([]), PLAN_B, { now: NOW, timeZone: "UTC", models: prices })
  assert.equal(configured.today.costUsd, 0)
})

test("saved waits keep only recent samples and ignore older state shapes", () => {
  const v1 = normalizePlanUsage({ version: 1, buckets: { [PLAN_A]: {} }, waits: { [PLAN_A]: [[NOW, 100]] } })
  assert.deepEqual(v1, { version: 2, waits: {}, savedAt: 0 })

  const state = emptyPlanUsage()
  assert.equal(addWait(state, PLAN_A, NOW - MINUTE, 1200.4, NOW), true)
  assert.equal(addWait(state, PLAN_A, NOW - 30 * MINUTE, 500, NOW), false)
  assert.equal(addWait(state, "", NOW - MINUTE, 10, NOW), false)
  assert.equal(addWait(state, PLAN_A, NOW - MINUTE, -1, NOW), false)
  assert.deepEqual(state.waits[PLAN_A], [[NOW - MINUTE, 1200]])

  const old = emptyPlanUsage()
  old.waits[PLAN_A] = [[NOW - 30 * MINUTE, 100], [NOW - 10 * MINUTE, 200]]
  assert.equal(pruneWaits(old, NOW), true)
  assert.deepEqual(old.waits[PLAN_A], [[NOW - 10 * MINUTE, 200]])

  const restored = normalizePlanUsage({
    version: 2,
    waits: { [PLAN_A]: [[NOW - 2 * MINUTE, 500], ["bad", 1], [NOW, -5]], [PLAN_B]: [] },
    savedAt: NOW,
  })
  assert.deepEqual(restored, { version: 2, waits: { [PLAN_A]: [[NOW - 2 * MINUTE, 500]] }, savedAt: NOW })
})

test("a malformed report yields no usage", () => {
  assert.equal(planUsageSummary(emptyPlanUsage(), null, PLAN_A), null)
  assert.equal(planUsageSummary(emptyPlanUsage(), { days: [] }, PLAN_A), null)
  assert.equal(planUsageSummary(emptyPlanUsage(), report([]), "", {}), null)
})
