import assert from "node:assert/strict"
import { chmod, mkdir, mkdtemp, readFile, rename, stat, symlink, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { test } from "node:test"
import { createVoiceBudget } from "./budget.mjs"

const MINUTE = 60_000
const WINDOW = 15 * MINUTE
const START = Date.parse("2026-12-28T10:00:00Z")
const MIDNIGHT = Date.parse("2026-12-29T00:00:00Z")

async function fixture(time = START) {
  const directory = await mkdtemp(join(tmpdir(), "phone-budget-test-"))
  const options = { directory, now: () => time }
  return {
    directory,
    statePath: join(directory, ".voice-budget", "state.json"),
    create: (limits) => createVoiceBudget({ ...options, ...limits }),
    setTime: (at) => { time = at },
  }
}

test("the default allowance grants three 20-minute calls per UTC day", async () => {
  const { create } = await fixture()
  const budget = create()
  const granted = []
  for (let i = 0; i < 5; i++) granted.push(await budget.tryReserve())
  assert.deepEqual(granted, [1200, 1200, 1200, 0, 0])
})

test("a new budget instance charges the full old reservation without any mint or completion", async () => {
  const { create } = await fixture()
  const limits = { callMinutes: 2, dailyMinutes: 5 }
  assert.equal(await create(limits).tryReserve(), 120)
  const restarted = create(limits)
  assert.equal(await restarted.tryReserve(), 120)
  assert.equal(await restarted.tryReserve(), 60)
  assert.equal(await restarted.tryReserve(), 0)
})

test("parallel reserves across budget instances cannot overspend", async () => {
  const { create } = await fixture()
  const limits = { callMinutes: 4, dailyMinutes: 9 }
  const first = create(limits), second = create(limits)
  const results = await Promise.all(Array.from({ length: 24 }, (_, index) =>
    (index % 2 === 0 ? first : second).tryReserve()))
  assert.deepEqual(results.sort((a, b) => b - a), [240, 240, 60, ...Array(21).fill(0)])
})

test("raising the limits carries forward usage written by the original 120/300-second budget", async () => {
  const { create, directory, statePath } = await fixture()
  await mkdir(join(directory, ".voice-budget"), { mode: 0o700 })
  await writeFile(statePath, JSON.stringify({
    dayStart: Date.parse("2026-12-28T00:00:00Z"),
    usedSeconds: 300,
    failures: [],
    lockedUntil: 0,
    updatedAt: START,
  }), { mode: 0o600 })

  const budget = create()
  assert.equal(await budget.tryReserve(), 1200)
  assert.equal(await budget.tryReserve(), 1200)
  assert.equal(await budget.tryReserve(), 900)
  assert.equal(await budget.tryReserve(), 0)
})

test("lowering the cap below used time denies calls until midnight without blocking PIN checks", async () => {
  const { create, setTime, statePath } = await fixture()
  assert.equal(await create({ callMinutes: 6, dailyMinutes: 12 }).tryReserve(), 360)
  const limits = { callMinutes: 2, dailyMinutes: 5 }
  const lowered = create(limits)
  assert.equal(await lowered.tryReserve(), 0)
  assert.equal(await lowered.checkPin(true), true)
  assert.equal(await lowered.recordPinFailure(), true)
  assert.equal(JSON.parse(await readFile(statePath, "utf8")).usedSeconds, 360)

  const restarted = create(limits)
  setTime(MIDNIGHT - MINUTE)
  assert.equal(await restarted.tryReserve(), 0)
  setTime(MIDNIGHT)
  assert.equal(await restarted.tryReserve(), 120)
})

test("the maximum allowance is one hour per call and a full UTC day", async () => {
  const { create } = await fixture(MIDNIGHT)
  const limits = { callMinutes: 60, dailyMinutes: 1440 }
  const budget = create(limits)
  for (let i = 0; i < 24; i++) assert.equal(await budget.tryReserve(), 3600)
  assert.equal(await create(limits).tryReserve(), 0)
  assert.equal(await create(limits).checkPin(true), true)
})

test("voice limits reject non-integer and out-of-range minutes", async () => {
  const { create } = await fixture()
  for (const value of [0, -1, 1.5, NaN, Infinity, "5", null, 1441]) {
    assert.throws(() => create({ callMinutes: value, dailyMinutes: 1440 }), /callMinutes/)
    assert.throws(() => create({ callMinutes: 1, dailyMinutes: value }), /dailyMinutes/)
  }
  assert.throws(() => create({ callMinutes: 61, dailyMinutes: 1440 }), /callMinutes/)
  assert.throws(() => create({ callMinutes: 6, dailyMinutes: 5 }), /dailyMinutes/)
  assert.equal(await create({ callMinutes: 1, dailyMinutes: 1 }).tryReserve(), 60)
})

test("UTC midnight starts a new daily allowance after budget exhaustion", async () => {
  const { create, setTime } = await fixture()
  const budget = create()
  for (let i = 0; i < 3; i++) await budget.tryReserve()

  setTime(MIDNIGHT - 1)
  assert.equal(await budget.tryReserve(), 0)
  setTime(MIDNIGHT)
  assert.equal(await budget.tryReserve(), 1200)
})

test("a reservation cannot run beyond UTC midnight", async () => {
  const { create, setTime } = await fixture(MIDNIGHT - 10_001)
  const budget = create({ callMinutes: 2, dailyMinutes: 5 })
  assert.equal(await budget.tryReserve(), 10)
  setTime(MIDNIGHT - 999)
  assert.equal(await budget.tryReserve(), 0)
  setTime(MIDNIGHT)
  assert.equal(await budget.tryReserve(), 120)
})

test("three failures in a rolling window lock for 15 minutes from the third, across midnight and restart", async () => {
  const first = MIDNIGHT - 10 * MINUTE
  const { create, setTime } = await fixture(first)
  const budget = create()
  assert.equal(await budget.allowPin(), true)
  assert.equal(await budget.recordPinFailure(), true)
  setTime(first + 7 * MINUTE)
  assert.equal(await budget.recordPinFailure(), true)
  assert.equal(await budget.allowPin(), true)
  setTime(MIDNIGHT)
  assert.equal(await create().recordPinFailure(), true)
  const restarted = create()

  assert.equal(await restarted.allowPin(), false)
  assert.equal(await restarted.tryReserve(), 0)
  setTime(MIDNIGHT + WINDOW - 1)
  assert.equal(await restarted.allowPin(), false)
  assert.equal(await restarted.recordPinFailure(), true)
  setTime(MIDNIGHT + WINDOW)
  assert.equal(await create().allowPin(), true)
  assert.equal(await restarted.recordPinFailure(), true)
  assert.equal(await restarted.allowPin(), true)
})

test("a failure exactly 15 minutes old does not count toward lockout", async () => {
  const { create, setTime } = await fixture()
  const budget = create()
  await budget.recordPinFailure()
  setTime(START + MINUTE)
  await budget.recordPinFailure()
  setTime(START + WINDOW)
  await budget.recordPinFailure()
  assert.equal(await budget.allowPin(), true)
  await budget.recordPinFailure()
  assert.equal(await budget.allowPin(), false)
})

test("a final matching PIN result cannot pass three concurrent failures queued ahead of it", async () => {
  const { create } = await fixture()
  const budget = create()
  assert.equal(await budget.checkPin(true), true)
  const failures = Array.from({ length: 3 }, () => budget.checkPin(false))
  const checked = await Promise.all([...failures, budget.checkPin(true)])
  assert.deepEqual(checked, [false, false, false, false])
  assert.equal(await create().allowPin(), false)
})

test("an invalid or regressed clock cannot grant a call or clear the lock", async () => {
  const { create, setTime } = await fixture()
  const budget = create()
  for (let i = 0; i < 3; i++) await budget.recordPinFailure()
  for (const invalid of [START - 1, NaN, Infinity]) {
    setTime(invalid)
    assert.equal(await budget.tryReserve(), 0)
    assert.equal(await budget.allowPin(), false)
    assert.equal(await budget.recordPinFailure(), false)
  }
  setTime(START + WINDOW)
  assert.equal(await budget.allowPin(), true)
})

test("state stores only timestamps and counters, with private filesystem permissions", async () => {
  const { create, directory, statePath } = await fixture()
  const budget = create({ callMinutes: 2, dailyMinutes: 5 })
  await budget.recordPinFailure()
  assert.equal(await budget.tryReserve(), 120)
  const state = JSON.parse(await readFile(statePath, "utf8"))
  assert.deepEqual(state, {
    dayStart: Date.parse("2026-12-28T00:00:00Z"),
    usedSeconds: 120,
    failures: [START],
    lockedUntil: 0,
    updatedAt: START,
  })
  assert.equal((await stat(join(directory, ".voice-budget"))).mode & 0o777, 0o700)
  assert.equal((await stat(statePath)).mode & 0o777, 0o600)
})

test("a restart denies when the previous write was interrupted", async () => {
  const { create, directory } = await fixture()
  assert.equal(await create().tryReserve(), 1200)
  await writeFile(join(directory, ".voice-budget", "pending.json"), "{", { mode: 0o600 })
  const restarted = create()
  assert.equal(await restarted.tryReserve(), 0)
  assert.equal(await restarted.allowPin(), false)
  assert.equal(await restarted.recordPinFailure(), false)
})

test("a missing, replaced, or unwritable state location denies instead of starting fresh", async () => {
  const { create, directory, statePath } = await fixture()
  assert.equal(await create().tryReserve(), 1200)
  await rename(statePath, statePath + ".held")

  const restarted = create()
  assert.equal(await restarted.tryReserve(), 0)
  assert.equal(await restarted.allowPin(), false)
  assert.equal(await restarted.recordPinFailure(), false)
  assert.equal(await restarted.checkPin(true), false)
  await symlink(statePath + ".held", statePath)
  assert.equal(await restarted.tryReserve(), 0)

  const inaccessible = join(directory, "not-writable")
  await mkdir(inaccessible, { mode: 0o700 })
  await chmod(inaccessible, 0o500)
  const other = createVoiceBudget({ directory: inaccessible })
  assert.equal(await other.allowPin(), false)
  assert.equal(await other.tryReserve(), 0)
  const absent = createVoiceBudget({ directory: join(directory, "absent") })
  assert.equal(await absent.tryReserve(), 0)
})

test("malformed persisted state fails closed without resetting or overwriting it", async () => {
  const { create, statePath } = await fixture()
  assert.equal(await create().tryReserve(), 1200)
  const valid = JSON.parse(await readFile(statePath, "utf8"))
  for (const invalid of [
    "{", "{}", JSON.stringify({ ...valid, usedSeconds: -1 }),
    JSON.stringify({ ...valid, usedSeconds: 86_401 }),
    JSON.stringify({ ...valid, dayStart: 0 }),
    JSON.stringify({ ...valid, failures: [START + 1] }),
    JSON.stringify({ ...valid, lockedUntil: START - 1 }),
    JSON.stringify({ ...valid, extra: 1 }),
  ]) {
    await writeFile(statePath, invalid)
    const budget = create()
    assert.equal(await budget.tryReserve(), 0)
    assert.equal(await budget.allowPin(), false)
    assert.equal(await budget.recordPinFailure(), false)
    assert.equal(await readFile(statePath, "utf8"), invalid)
  }
})

test("a finished call is charged its real minutes, rounded up, without exceeding the reservation", async () => {
  const { create, setTime, statePath } = await fixture()
  const budget = create()
  const used = async () => JSON.parse(await readFile(statePath, "utf8")).usedSeconds
  let at = START, total = 0
  for (const [elapsed, charged] of [[0, 60], [30_000, 60], [60_000, 60], [60_001, 120], [20 * MINUTE, 1200], [21 * MINUTE, 1200]]) {
    setTime(at)
    assert.equal(await budget.tryReserve(), 1200)
    assert.equal(await used(), total + 1200)
    setTime(at + elapsed)
    assert.equal(await budget.settle(1200, at), true)
    total += charged
    assert.equal(await used(), total)
    at += elapsed
  }
  assert.equal(total, 2700)
  assert.equal(await create().tryReserve(), 900, "the daily cap still counts the real minutes")
  assert.equal(await budget.tryReserve(), 0)
})

test("settling after midnight or with an invalid start never credits the new day", async () => {
  const start = MIDNIGHT - 5 * MINUTE
  const { create, setTime, statePath } = await fixture(start)
  const budget = create()
  assert.equal(await budget.tryReserve(), 300)
  setTime(MIDNIGHT + 1)
  assert.equal(await budget.tryReserve(), 1200)
  assert.equal(await budget.settle(300, start), true)
  for (const [seconds, startedAt] of [[1200, MIDNIGHT + 2], [1200, NaN], [0, MIDNIGHT], [-60, MIDNIGHT], [1.5, MIDNIGHT]]) {
    assert.equal(await budget.settle(seconds, startedAt), false)
  }
  assert.equal(JSON.parse(await readFile(statePath, "utf8")).usedSeconds, 1200)
})

test("settling the call that caused a lockout keeps the lock and a readable state", async () => {
  const { create, setTime } = await fixture()
  const budget = create()
  assert.equal(await budget.tryReserve(), 1200)
  for (let i = 0; i < 3; i++) await budget.checkPin(false)
  setTime(START + 1_000)
  assert.equal(await budget.settle(1200, START), true)
  setTime(START + WINDOW - 1)
  assert.equal(await create().allowPin(), false)
  setTime(START + WINDOW)
  const restarted = create()
  assert.equal(await restarted.allowPin(), true)
  assert.equal(await restarted.tryReserve(), 1200)
})


test("a trusted reservation bypasses only the PIN lock, not the daily or per-call limits", async () => {
  const { create } = await fixture()
  const options = { callMinutes: 2, dailyMinutes: 3 }
  const budget = create(options)
  for (let i = 0; i < 3; i++) await budget.checkPin(false)
  const restarted = create(options)
  assert.equal(await restarted.tryReserve(), 0)
  assert.equal(await restarted.tryReserve({ skipPin: false }), 0)
  assert.equal(await restarted.tryReserve({ skipPin: "true" }), 0)
  assert.equal(await restarted.tryReserve({ skipPin: true }), 120)
  assert.equal(await restarted.tryReserve({ skipPin: true }), 60)
  assert.equal(await restarted.tryReserve({ skipPin: true }), 0)
  assert.equal(await restarted.allowPin(), false)
})