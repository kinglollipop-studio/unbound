import assert from "node:assert/strict"
import { DatabaseSync } from "node:sqlite"
import { test } from "node:test"
import { RejectedWrite, SeatLedger } from "./seat-ledger.mjs"

const address = (n) => `recipient${n}@example.org`

function fixture(t) {
  const db = new DatabaseSync(":memory:")
  t.after(() => db.close())
  const sql = (query, ...params) => db.prepare(query).all(...params)
  const transactionSync = (fn) => {
    db.exec("BEGIN")
    try { const value = fn(); db.exec("COMMIT"); return value }
    catch (error) { db.exec("ROLLBACK"); throw error }
  }
  db.exec("CREATE TABLE grants (email TEXT NOT NULL)")
  let ledger
  const restart = () => (ledger = new SeatLedger({ sql, transactionSync }))
  const invite = (email) => transactionSync(() => {
    const phase = ledger.reserve(email)
    if (phase === "cap" || phase === "pending-cleanup") return phase
    sql("INSERT INTO grants VALUES (?)", email)
    return phase
  })
  const remove = (email) => transactionSync(() => {
    sql("DELETE FROM grants WHERE email = ?", email)
    ledger.queueUnreferenced()
  })
  return { restart, invite, remove, sql }
}

function fakeProvider() {
  const cloud = { emails: [], writes: 0, seatEdits: 0, seatActive: true, safe: true }
  return Object.assign(cloud, {
    readPolicy: async () => cloud.emails,
    async writePolicy(emails) {
      cloud.writes++
      cloud.emails = emails
      if (cloud.losePolicy) throw new Error("provider applied PUT but lost response")
    },
    async releaseSeat(_email, { dispatchedSeat, beforeWrite }) {
      if (!cloud.safe) return false
      if (!cloud.seatActive) return dispatchedSeat === "seat-23"
      if (dispatchedSeat) return false
      beforeWrite("seat-23")
      cloud.seatEdits++
      cloud.seatActive = false
      if (cloud.loseSeat) throw new Error("provider applied PATCH but lost response")
      return true
    },
  })
}

test("the cap counts each unique pending or active address once, including cleanup", async (t) => {
  const { restart, invite, remove } = fixture(t)
  const ledger = restart(), cloud = fakeProvider()
  for (let n = 1; n <= 40; n++) assert.equal(invite(address(n)), "pending")
  assert.equal(invite(address(1)), "pending")
  assert.equal(ledger.count(), 40)
  assert.equal(invite(address(41)), "cap")
  await ledger.reconcile(cloud)
  assert.equal(ledger.active(address(1)), true)
  cloud.safe = false
  remove(address(1))
  assert.equal(ledger.active(address(1)), false)
  await ledger.reconcile(cloud)
  assert.equal(invite(address(1)), "reused")
  assert.equal(ledger.count(), 40)
  assert.equal(invite(address(41)), "cap")
  await ledger.reconcile(cloud)
  assert.equal(ledger.active(address(1)), false)
  await ledger.reconcile(cloud)
  assert.equal(ledger.active(address(1)), true)
  remove(address(1))
  cloud.safe = true
  await ledger.reconcile(cloud)
  assert.equal(invite(address(41)), "pending")
})

test("lost policy and account seat acknowledgements are read back after restart, never replayed blindly", async (t) => {
  const { restart, invite, remove } = fixture(t)
  let ledger = restart()
  const cloud = fakeProvider(), email = address(1)
  cloud.losePolicy = cloud.loseSeat = true
  invite(email)
  await ledger.reconcile(cloud)
  assert.equal(ledger.active(email), false)
  ledger = restart()
  await ledger.reconcile(cloud)
  assert.equal(ledger.active(email), true)
  assert.equal(cloud.writes, 1)
  remove(email)
  await ledger.reconcile(cloud)
  assert.equal(cloud.writes, 2)
  assert.equal(cloud.seatEdits, 0)
  ledger = restart()
  await ledger.reconcile(cloud)
  assert.equal(ledger.count(), 1)
  assert.equal(invite(email), "pending-cleanup")
  ledger = restart()
  await ledger.reconcile(cloud)
  assert.equal(cloud.seatEdits, 1)
  assert.equal(ledger.count(), 0)
})

test("an unknown policy member closes the known grant and prevents a replacement PUT or seat edit", async (t) => {
  const { restart, invite, remove } = fixture(t)
  const ledger = restart(), cloud = fakeProvider()
  invite(address(1))
  await ledger.reconcile(cloud)
  assert.equal(ledger.active(address(1)), true)
  cloud.emails = [address(1), address(2)]
  await ledger.reconcile(cloud)
  assert.equal(ledger.active(address(1)), false)
  remove(address(1))
  await ledger.reconcile(cloud)
  assert.deepEqual(cloud.emails, [address(1), address(2)])
  assert.equal(ledger.count(), 1)
  assert.equal(cloud.writes, 1)
  assert.equal(cloud.seatEdits, 0)
})

test("remove while an add is in flight never opens and queues removal before account seat work", async (t) => {
  const { restart, invite, remove } = fixture(t)
  const ledger = restart(), cloud = fakeProvider(), email = address(1)
  invite(email)
  const write = cloud.writePolicy.bind(cloud)
  cloud.writePolicy = async (emails) => {
    if (emails.includes(email)) remove(email)
    await write(emails)
  }
  await ledger.reconcile(cloud)
  assert.equal(ledger.active(email), false)
  assert.equal(invite(email), "reused")
  cloud.writePolicy = write
  await ledger.reconcile(cloud)
  assert.deepEqual(cloud.emails, [])
  assert.equal(ledger.active(email), false)
  assert.equal(cloud.seatEdits, 0)
  await ledger.reconcile(cloud)
  assert.deepEqual(cloud.emails, [email])
  assert.equal(ledger.active(email), true)
})

test("an uncertain write is fenced until a bounded retry recomputes current grants", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-29T16:00:00Z") })
  const { restart, invite, remove } = fixture(t)
  let ledger = restart()
  const cloud = fakeProvider(), first = address(1), removed = address(2), replacement = address(3)
  invite(first)
  await ledger.reconcile(cloud)
  assert.equal(ledger.active(first), true)
  invite(removed)
  const write = cloud.writePolicy.bind(cloud)
  let activeAtDispatch
  cloud.writePolicy = async () => {
    cloud.writes++
    activeAtDispatch = ledger.active(first)
    throw new Error("PUT lost before applying")
  }
  await ledger.reconcile(cloud)
  assert.equal(activeAtDispatch, false, "fence before dispatch")
  ledger = restart()
  cloud.writePolicy = write
  remove(removed)
  invite(replacement)
  t.mock.timers.tick(299_999)
  await ledger.reconcile(cloud)
  assert.equal(cloud.writes, 2)
  assert.equal(ledger.active(first), true, "fresh prior readback renews only the known policy")
  assert.equal(ledger.active(removed), false)
  assert.equal(ledger.active(replacement), false)
  assert.equal(ledger.wantsFollowUp(), false)
  assert.deepEqual(ledger.pendingSeatReleases("").seats, [])
  assert.equal(restart().active(first), true, "renewal persists without another read")
  const read = cloud.readPolicy
  cloud.readPolicy = async () => { throw new Error("read failed during quarantine") }
  await ledger.reconcile(cloud)
  assert.equal(restart().active(first), false)
  cloud.readPolicy = read
  t.mock.timers.tick(1)
  await ledger.reconcile(cloud)
  assert.deepEqual(cloud.emails, [first, replacement])
  assert.equal(cloud.writes, 3)
  assert.equal(ledger.active(replacement), true)
})

test("a persisted lease lasts at most 120 seconds and a failed policy read invalidates it across restart", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-29T16:00:00Z") })
  const { restart, invite } = fixture(t)
  let ledger = restart()
  const cloud = fakeProvider(), email = address(1)
  invite(email)
  await ledger.reconcile(cloud)
  t.mock.timers.tick(120_000)
  ledger = restart()
  assert.equal(ledger.active(email), true)
  t.mock.timers.tick(1)
  assert.equal(ledger.active(email), false)
  await ledger.reconcile(cloud)
  assert.equal(ledger.active(email), true)
  cloud.readPolicy = async () => { throw new Error("read failed") }
  await ledger.reconcile(cloud)
  assert.equal(restart().active(email), false)
})

test("in-flight automatic seat evidence cannot release a reused reservation", async (t) => {
  const { restart, invite, remove } = fixture(t)
  const ledger = restart(), cloud = fakeProvider(), email = address(1)
  invite(email)
  await ledger.reconcile(cloud)
  remove(email)
  let started, release
  const reading = new Promise((resolve) => { started = resolve })
  cloud.releaseSeat = async () => {
    started()
    await new Promise((resolve) => { release = resolve })
    return true
  }
  const reconciliation = ledger.reconcile(cloud)
  await reading
  assert.equal(invite(email), "reused")
  release()
  await reconciliation
  assert.equal(ledger.count(), 1)
  assert.equal(ledger.active(email), false)
  await ledger.reconcile(cloud)
  await ledger.reconcile(cloud)
  assert.equal(ledger.active(email), true)
})

test("a superseded exact PUT can land after restart without releasing a seat or rewriting unknown drift", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-29T16:00:00Z") })
  const { restart, invite, remove, sql } = fixture(t)
  let ledger = restart()
  const cloud = fakeProvider()
  const first = address(1), revoked = address(2), latest = address(3), drift = address(4)
  invite(first)
  await ledger.reconcile(cloud)
  invite(revoked)
  const attempted = []
  cloud.writePolicy = async (next) => { attempted.push(next); throw new Error("lost PUT") }
  await ledger.reconcile(cloud)
  remove(revoked)
  invite(latest)
  t.mock.timers.tick(300_000)
  const repairedFrom = []
  cloud.writePolicy = async (next, expected) => {
    repairedFrom.push(expected)
    assert.deepEqual(cloud.emails, expected)
    cloud.emails = next
  }
  await ledger.reconcile(cloud)
  assert.deepEqual(cloud.emails, [first, latest])
  assert.equal(ledger.active(latest), true)
  assert.equal(ledger.count(), 3, "the delayed target can still list the revoked address")
  assert.deepEqual(ledger.pendingSeatReleases("").seats, [])
  const token = sql("SELECT removal_token FROM named_seats WHERE email=?", revoked)[0].removal_token
  assert.deepEqual(await ledger.releaseHeldSeat(cloud, revoked, token), { status: 409 })
  assert.equal(cloud.seatEdits, 0)

  ledger = restart()
  cloud.emails = [first, revoked, drift]
  await ledger.reconcile(cloud)
  assert.equal(ledger.active(first), false)
  assert.deepEqual(repairedFrom, [[first]])
  cloud.emails = attempted[0]
  const repair = cloud.writePolicy
  cloud.writePolicy = async (next, expected) => {
    await repair(next, expected)
    throw new Error("repair applied but acknowledgement was lost")
  }
  await ledger.reconcile(cloud)
  assert.deepEqual(repairedFrom, [[first], [first, revoked]])
  assert.deepEqual(cloud.emails, [first, latest])
  assert.equal(ledger.active(latest), false)
  assert.equal(ledger.count(), 3)
  ledger = restart()
  await ledger.reconcile(cloud)
  assert.equal(ledger.active(revoked), false)
  assert.equal(ledger.active(latest), true)
  assert.equal(cloud.seatEdits, 1)
})

test("full unresolved history keeps exact prior access but does not forget or dispatch a 33rd target", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-29T16:00:00Z") })
  const { restart, invite, sql } = fixture(t)
  const ledger = restart(), cloud = fakeProvider(), first = address(1), next = address(2)
  invite(first)
  await ledger.reconcile(cloud)
  for (let n = 10; n < 42; n++)
    sql("INSERT INTO named_policy_superseded VALUES (?,1)", JSON.stringify([address(n)]))
  invite(next)
  cloud.writePolicy = async () => { cloud.writes++; throw new Error("lost PUT") }
  await ledger.reconcile(cloud)
  t.mock.timers.tick(300_000)
  await ledger.reconcile(cloud)
  assert.equal(cloud.writes, 2)
  assert.equal(ledger.active(first), true)
  assert.equal(ledger.active(next), false)
  assert.equal(sql("SELECT count(*) AS n FROM named_policy_superseded")[0].n, 32)
})

test("a rejected retry keeps the earlier ambiguous policy write's dispatch time", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-29T16:00:00Z") })
  const { restart, invite, sql } = fixture(t)
  const ledger = restart(), cloud = fakeProvider()
  invite(address(1))
  cloud.writePolicy = async () => { throw new Error("lost PUT") }
  await ledger.reconcile(cloud)
  const before = sql("SELECT dispatched_at FROM named_policy_write")[0].dispatched_at
  t.mock.timers.tick(300_000)
  cloud.writePolicy = async () => { throw new RejectedWrite("rejected before dispatch") }
  await ledger.reconcile(cloud)
  assert.equal(sql("SELECT dispatched_at FROM named_policy_write")[0].dispatched_at, before)
  let written = false
  cloud.writePolicy = async (next) => { written = true; cloud.emails = next }
  await ledger.reconcile(cloud)
  assert.equal(written, true, "the rollback does not start another full quarantine")
})
