import assert from "node:assert/strict"
import test from "node:test"
import { OPEN_SCALE_LIMIT, createLiveTracker, localDay, readOpenScaleAgents } from "./live.mjs"

const NOW = Date.UTC(2027, 0, 1, 15, 0) // 10:00 in New York
const ZONE = "America/New_York"
const PLAN = "openscale-plan"

const snapshot = (tracker, now = NOW, provider = PLAN, timeZone = ZONE) =>
  tracker.snapshot(provider, { now, timeZone, limit: OPEN_SCALE_LIMIT })

test("live counts waiting, answering and the peak of agents answering at once", () => {
  const tracker = createLiveTracker(null, { now: () => NOW })

  tracker.request({ sessionID: "s1", provider: PLAN, kind: "primary" }, NOW + 100)
  tracker.request({ sessionID: "s2", provider: PLAN, kind: "primary" }, NOW + 200)
  assert.deepEqual(snapshot(tracker), {
    limit: 16, answering: 0, waiting: 2, peak: 0, peakSince: NOW,
  })

  tracker.started({ sessionID: "s1", provider: PLAN, assistantMessageID: "m1", started: NOW + 100 }, NOW + 110)
  tracker.firstToken({ sessionID: "s1", assistantMessageID: "m1", provider: PLAN }, NOW + 500)
  tracker.firstToken({ sessionID: "s2", assistantMessageID: "m2", provider: PLAN }, NOW + 700)
  assert.equal(snapshot(tracker).answering, 2)
  assert.equal(snapshot(tracker).waiting, 0)
  assert.equal(snapshot(tracker).peak, 2)

  tracker.streamed({ sessionID: "s1", assistantMessageID: "m1" }, NOW + 1200)
  tracker.streamed({ sessionID: "s2", assistantMessageID: "m2" }, NOW + 1500)
  assert.deepEqual(snapshot(tracker), {
    limit: 16, answering: 0, waiting: 0, peak: 2, peakSince: NOW,
  })
})

test("a retry replaces its waiting request instead of counting twice", () => {
  const tracker = createLiveTracker(null, { now: () => NOW })
  tracker.request({ sessionID: "s1", provider: PLAN, kind: "primary" }, NOW + 100)
  tracker.started({ sessionID: "s1", provider: PLAN, assistantMessageID: "m1", started: NOW + 100 }, NOW + 110)
  // OpenCode fires model.request again for the retry, with the same session.
  tracker.request({ sessionID: "s1", provider: PLAN, kind: "primary" }, NOW + 900)
  assert.equal(snapshot(tracker).waiting, 1)
  tracker.started({ sessionID: "s1", provider: PLAN, assistantMessageID: "m1", started: NOW + 900 }, NOW + 910)
  tracker.firstToken({ sessionID: "s1", assistantMessageID: "m1", provider: PLAN }, NOW + 1400)
  assert.equal(snapshot(tracker).waiting, 0)
  assert.equal(snapshot(tracker).answering, 1)
  tracker.streamed({ sessionID: "s1", assistantMessageID: "m1" }, NOW + 1800)
  assert.equal(snapshot(tracker).answering, 0)
  assert.equal(snapshot(tracker).peak, 1)
})

test("failed and ended steps clear a request without raising the peak", () => {
  const tracker = createLiveTracker(null, { now: () => NOW })
  tracker.request({ sessionID: "wait", provider: PLAN, kind: "primary" }, NOW + 100)
  tracker.failed({ sessionID: "wait", assistantMessageID: "m-wait" })
  assert.equal(snapshot(tracker).waiting, 0)

  tracker.request({ sessionID: "run", provider: PLAN, kind: "primary" }, NOW + 200)
  tracker.firstToken({ sessionID: "run", assistantMessageID: "m-run", provider: PLAN }, NOW + 600)
  assert.equal(snapshot(tracker).answering, 1)
  tracker.ended({ sessionID: "run", assistantMessageID: "m-run" })
  assert.equal(snapshot(tracker).answering, 0)
  assert.equal(snapshot(tracker).peak, 1)
})

test("only primary requests count and another provider is kept apart", () => {
  const tracker = createLiveTracker(null, { now: () => NOW })
  tracker.request({ sessionID: "title", provider: PLAN, kind: "title" }, NOW + 100)
  tracker.request({ sessionID: "other", provider: "openai", kind: "primary" }, NOW + 100)
  assert.equal(snapshot(tracker).waiting, 0)
  tracker.firstToken({ sessionID: "other", assistantMessageID: "m-other", provider: "openai" }, NOW + 400)
  assert.equal(snapshot(tracker, NOW, "openai").answering, 1)
  assert.equal(snapshot(tracker).answering, 0)
})

test("stale waiting and answering requests are dropped", () => {
  const tracker = createLiveTracker(null, { now: () => NOW })
  tracker.request({ sessionID: "old", provider: PLAN, kind: "primary" }, NOW + 100)
  tracker.request({ sessionID: "live", provider: PLAN, kind: "primary" }, NOW + 2 * 60 * 60_000)
  tracker.firstToken({ sessionID: "live", assistantMessageID: "m", provider: PLAN }, NOW + 2 * 60 * 60_000 + 300)
  tracker.prune(NOW + 31 * 60_000)
  assert.equal(snapshot(tracker, NOW + 31 * 60_000).waiting, 0)
  assert.equal(snapshot(tracker, NOW + 31 * 60_000).answering, 1)
  tracker.prune(NOW + 5 * 60 * 60_000)
  assert.equal(snapshot(tracker, NOW + 5 * 60 * 60_000).answering, 0)
})

test("the day's peak survives a reload on the same day", () => {
  const first = createLiveTracker(null, { now: () => NOW })
  first.request({ sessionID: "s1", provider: PLAN, kind: "primary" }, NOW + 100)
  first.firstToken({ sessionID: "s1", assistantMessageID: "m1", provider: PLAN }, NOW + 500)
  first.streamed({ sessionID: "s1", assistantMessageID: "m1" }, NOW + 900)
  assert.equal(first.takeDirty(), true)
  const saved = first.stored()
  assert.equal(first.takeDirty(), false)

  const second = createLiveTracker(saved, { now: () => NOW + 60_000 })
  assert.deepEqual(snapshot(second, NOW + 60_000), {
    limit: 16, answering: 0, waiting: 0, peak: 1, peakSince: NOW,
  })
})

test("a new local day starts the peak again and knows it watched from midnight", () => {
  const beforeMidnight = Date.UTC(2027, 0, 1, 4, 59) // 23:59 in New York
  const afterMidnight = Date.UTC(2027, 0, 1, 5, 1) // 00:01 in New York
  assert.notEqual(localDay(beforeMidnight, ZONE), localDay(afterMidnight, ZONE))
  const tracker = createLiveTracker(null, { now: () => beforeMidnight })
  tracker.request({ sessionID: "s1", provider: PLAN, kind: "primary" }, beforeMidnight + 100)
  tracker.firstToken({ sessionID: "s1", assistantMessageID: "m1", provider: PLAN }, beforeMidnight + 300)
  tracker.streamed({ sessionID: "s1", assistantMessageID: "m1" }, beforeMidnight + 900)
  assert.equal(snapshot(tracker, beforeMidnight, PLAN, ZONE).peak, 1)
  assert.equal(snapshot(tracker, beforeMidnight, PLAN, ZONE).peakSince, beforeMidnight)
  tracker.takeDirty()

  const next = snapshot(tracker, afterMidnight, PLAN, ZONE)
  assert.equal(next.peak, 0)
  assert.equal(next.peakSince, undefined)
  assert.equal(tracker.takeDirty(), true)
})

test("the configured usage zone keeps the local day's peak across a UTC rollover before the first page read", () => {
  const start = Date.UTC(2027, 0, 1, 23, 0) // 6:00 PM in New York
  const three = Date.UTC(2027, 0, 1, 23, 1) // 6:01 PM in New York; the next UTC day starts at 7:00 PM
  const one = Date.UTC(2027, 0, 2, 1, 1) // 8:01 PM in New York, still January 1 locally
  assert.notEqual(localDay(three, "UTC"), localDay(one, "UTC"))
  assert.equal(localDay(three, ZONE), localDay(one, ZONE))
  const tracker = createLiveTracker(null, { now: () => start, timeZone: ZONE })
  for (const id of ["a", "b", "c"]) tracker.firstToken({ sessionID: id, assistantMessageID: "m-" + id, provider: PLAN }, three)
  for (const id of ["a", "b", "c"]) tracker.streamed({ sessionID: id, assistantMessageID: "m-" + id }, three + 1000)
  tracker.firstToken({ sessionID: "d", assistantMessageID: "m-d", provider: PLAN }, one)
  tracker.streamed({ sessionID: "d", assistantMessageID: "m-d" }, one + 1000)
  const next = snapshot(tracker, one + 60_000)
  assert.equal(next.peak, 3, "The local day's peak must not be lost when the UTC date changes.")
  assert.equal(next.peakSince, start)
})

test("answers that finish after local midnight still count toward the new day's peak", () => {
  const start = Date.UTC(2027, 0, 2, 4, 50) // 11:50 PM New York
  const before = Date.UTC(2027, 0, 2, 4, 59) // 11:59 PM New York
  const after = Date.UTC(2027, 0, 2, 5, 1) // 12:01 AM New York, still inside the streams
  assert.notEqual(localDay(before, ZONE), localDay(after, ZONE))
  const tracker = createLiveTracker(null, { now: () => start, timeZone: ZONE })
  for (const id of ["a", "b", "c"]) tracker.firstToken({ sessionID: id, assistantMessageID: "m-" + id, provider: PLAN }, before)
  assert.equal(snapshot(tracker, before).peak, 3)
  for (const id of ["a", "b", "c"]) tracker.streamed({ sessionID: id, assistantMessageID: "m-" + id }, after)
  const next = snapshot(tracker, after + 60_000)
  assert.equal(next.answering, 0)
  assert.equal(next.peak, 3, "The new day's peak must include answers that carried across midnight before they finished.")
  assert.equal(next.peakSince, undefined, "The tracker watched continuously from midnight.")
})

test("a saved usage zone is restored before the first page read", () => {
  const start = Date.UTC(2027, 0, 1, 23, 0)
  const three = Date.UTC(2027, 0, 1, 23, 1)
  const one = Date.UTC(2027, 0, 2, 1, 1)
  const first = createLiveTracker(null, { now: () => start, timeZone: ZONE })
  for (const id of ["a", "b", "c"]) first.firstToken({ sessionID: id, assistantMessageID: "m-" + id, provider: PLAN }, three)
  for (const id of ["a", "b", "c"]) first.streamed({ sessionID: id, assistantMessageID: "m-" + id }, three + 1000)
  first.takeDirty()
  const saved = first.stored()
  assert.equal(saved.timeZone, ZONE)
  // Even if the owner fallback is UTC, a restart keeps the zone the app already used.
  const second = createLiveTracker(saved, { now: () => one - 1000, timeZone: "UTC" })
  second.firstToken({ sessionID: "d", assistantMessageID: "m-d", provider: PLAN }, one)
  second.streamed({ sessionID: "d", assistantMessageID: "m-d" }, one + 1000)
  assert.equal(snapshot(second, one + 60_000).peak, 3)
})

test("a plan first seen after midnight by a tracker already watching counts from midnight", () => {
  const beforeMidnight = Date.UTC(2027, 0, 1, 4, 59) // 23:59 in New York
  const afterMidnight = Date.UTC(2027, 0, 1, 15, 0) // 10:00 in New York
  const tracker = createLiveTracker(null, { now: () => beforeMidnight })
  assert.equal(snapshot(tracker, afterMidnight, "openscale-plan-2", ZONE).peakSince, undefined)
  assert.equal(snapshot(tracker, afterMidnight, PLAN, ZONE).peakSince, undefined)

  const startedToday = afterMidnight + 60_000
  const todayTracker = createLiveTracker(null, { now: () => startedToday })
  assert.equal(snapshot(todayTracker, afterMidnight + 120_000, PLAN, ZONE).peakSince, startedToday)
})

test("a first word reported before the step starts answers without a phantom wait", () => {
  const tracker = createLiveTracker(null, { now: () => NOW })
  tracker.request({ sessionID: "s1", provider: PLAN, kind: "primary" }, NOW + 100)
  // Later OpenCode builds report first-token before started; no provider is in the event, only the wait knows it.
  tracker.firstToken({ sessionID: "s1", assistantMessageID: "m1" }, NOW + 500)
  assert.equal(snapshot(tracker).waiting, 0)
  assert.equal(snapshot(tracker).answering, 1)
  assert.equal(snapshot(tracker).peak, 1)
  tracker.started({ sessionID: "s1", assistantMessageID: "m1", provider: PLAN, started: NOW + 500 }, NOW + 510)
  assert.equal(snapshot(tracker).waiting, 0, "The step starting must not reopen a wait that already ended.")
  assert.equal(snapshot(tracker).answering, 1)
  tracker.streamed({ sessionID: "s1", assistantMessageID: "m1" }, NOW + 900)
  assert.equal(snapshot(tracker).answering, 0)
})

test("the same first word seen twice from two folders counts once", () => {
  const tracker = createLiveTracker(null, { now: () => NOW })
  tracker.request({ sessionID: "s1", provider: PLAN, kind: "primary" }, NOW + 100)
  tracker.request({ sessionID: "s1", provider: PLAN, kind: "primary" }, NOW + 105)
  assert.equal(snapshot(tracker).waiting, 1)
  tracker.firstToken({ sessionID: "s1", assistantMessageID: "m1", provider: PLAN }, NOW + 500)
  tracker.firstToken({ sessionID: "s1", assistantMessageID: "m1", provider: PLAN }, NOW + 505)
  assert.equal(snapshot(tracker).answering, 1)
  assert.equal(snapshot(tracker).peak, 1)
})

test("configured agent limits keep only positive whole numbers per provider", () => {
  assert.deepEqual(readOpenScaleAgents({ "openscale-plan": 16, "openscale-plan-2": 8, zero: 0, negative: -1, text: "8", fraction: 7.5, empty: 4 }), {
    "openscale-plan": 16, "openscale-plan-2": 8, empty: 4,
  })
  assert.deepEqual(readOpenScaleAgents(null), {})
  assert.deepEqual(readOpenScaleAgents(["openscale-plan"]), {})
})

test("a malformed saved state is ignored", () => {
  const tracker = createLiveTracker({ version: 99, peaks: { [PLAN]: { date: "bad", peak: -1 } } }, { now: () => NOW })
  assert.deepEqual(snapshot(tracker), { limit: 16, answering: 0, waiting: 0, peak: 0, peakSince: NOW })
})
