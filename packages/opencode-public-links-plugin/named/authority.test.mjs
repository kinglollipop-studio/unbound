import assert from "node:assert/strict"
import { createHash } from "node:crypto"
import { mkdtempSync, readFileSync, rmSync } from "node:fs"
import { join } from "node:path"
import { DatabaseSync } from "node:sqlite"
import { test } from "node:test"
import { NamedShares, MAX_HTML_BYTES } from "./authority.mjs"
import { namedAuthority } from "./owner-connection.mjs"
import { ownerRequest } from "./owner-gateway.mjs"

const origin = "https://visitors.example.org"
const email = "friend@example.org"
const bootstrapEmail = "owner@example.org"
const audience = "test-audience"
const identity = { email, audience }
const id = "share_" + "b".repeat(64)
const text = "<html><h1>Share</h1></html>"
const anchor = { x: .2, y: .3, width: 980, height: 720, label: "title" }
const stream = (value) => new Blob([value]).stream()

function fixture(t, { seed, onChange, keep, filename = ":memory:", provider: injectedProvider } = {}) {
  let db = new DatabaseSync(filename)
  t.after(() => db.close())
  const sql = (query, ...params) => db.prepare(query).all(...params.map((value) =>
    value instanceof ArrayBuffer ? new Uint8Array(value) : value))
  const transactionSync = (fn) => {
    db.exec("BEGIN")
    try { const value = fn(); db.exec("COMMIT"); return value }
    catch (error) { db.exec("ROLLBACK"); throw error }
  }
  let policy = []
  const provider = {
    readPolicy: async () => policy,
    writePolicy: async (next) => { policy = next },
    releaseSeat: async () => true,
  }
  seed?.(sql)
  const open = () => new NamedShares({ sql, transactionSync, origin, audience, provider: injectedProvider ?? provider, bootstrapEmail, onChange })
  return keep ? { open, sql, restart() {
    db.close()
    db = new DatabaseSync(filename)
    return open()
  } } : open()
}

async function publish(shares, expectedVersion = null, data = {}) {
  return shares.putRelease(id, { expectedVersion, releaseID: crypto.randomUUID(), ...data }, stream(text))
}

const manage = (shares, share, operation, extra = {}) =>
  shares.manage(id, { expectedVersion: share.version, operation, ...extra })

test("grant needs the exact verified email and audience after policy confirmation", async (t) => {
  const shares = fixture(t)
  const { share } = await publish(shares)
  assert.equal(shares.status(share.generation, identity), null)
  assert.equal(manage(shares, share, "invite", { email: bootstrapEmail }).error, "bootstrap-owner")
  const pending = manage(shares, share, "invite", { email })
  assert.equal(pending.status, 202)
  assert.equal(pending.share.recipients[0].role, "view")
  assert.throws(() => shares.status(share.generation, identity), /confirmation unavailable/)
  await shares.reconcile()
  assert.equal(shares.status(share.generation, { email: "other@example.org", audience }), null)
  assert.equal(shares.status(share.generation, { email, audience: "wrong" }), null)
  assert.deepEqual(shares.status(share.generation, identity), {
    release: share.release, scope: pending.share.recipients[0].scope, allowComments: false, commentWrites: 2,
  })
})

test("the verified bootstrap owner can see the page without an invitation or a seat reservation", async (t) => {
  const shares = fixture(t)
  const { share } = await publish(shares, null, { allowComments: true })
  const owner = { email: bootstrapEmail, audience }
  assert.equal(shares.hasSeats(), false)
  const status = shares.status(share.generation, owner)
  assert.equal(status?.allowComments, false)
  assert.equal(status.commentWrites, 2)
  assert.ok(shares.document(share.generation, owner, share.release))
  assert.equal(shares.status(share.generation, { ...owner, audience: "wrong" }), null)
  assert.equal(shares.comment(share.generation, owner,
    { release: share.release, scope: status.scope, idempotencyKey: "owner", text: "no" }), 403)
  assert.equal(manage(shares, share, "stop").status, 200)
  assert.equal(shares.status(share.generation, owner), null)
  assert.equal(shares.hasSeats(), false)
})

test("stop locks the old handle forever and a deliberate restore creates no grants and keeps the private inbox", async (t) => {
  const shares = fixture(t)
  const { share } = await publish(shares, null, { allowComments: true, entry: "project/entry.html" })
  const invited = manage(shares, share, "invite", { email }).share
  await shares.reconcile()
  const scope = invited.recipients[0].scope
  const promoted = manage(shares, invited, "role", { email, scope, role: "comment" }).share
  const comment = { idempotencyKey: "n1", release: share.release, scope, text: "review this", anchor }
  assert.equal(shares.comment(share.generation, identity, comment), 204)
  assert.equal(shares.comment(share.generation, identity, comment), 204)
  assert.equal(shares.comment(share.generation, identity, { ...comment, text: "changed" }), 409)
  const stopped = manage(shares, promoted, "stop").share
  assert.equal(stopped.url, undefined)
  assert.equal(shares.status(share.generation, identity), null)
  assert.equal((await publish(shares)).status, 409)
  assert.equal((await publish(shares, invited.version)).status, 409)
  const restored = (await publish(shares, stopped.version)).share
  assert.notEqual(restored.generation, share.generation)
  assert.notEqual(restored.url, share.url)
  assert.equal(restored.allowComments, false)
  assert.deepEqual(restored.recipients, [])
  const inbox = shares.inbox(id).comments
  assert.deepEqual(inbox, [{ id: "1", state: "open", generation: share.generation, email, at: inbox[0].at,
    message: "review this", release: share.release, entry: "project/entry.html", anchor }])
})

test("switching back to specific people retains roles, reuses the held seat and fences the old login", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-29T16:00:00Z") })
  const shares = fixture(t)
  const { share } = await publish(shares, null, { allowComments: true })
  const invited = manage(shares, share, "invite", { email, role: "comment" }).share
  await shares.reconcile()
  const closed = manage(shares, invited, "stop", { retainRecipients: true })
  assert.equal(closed.status, 200)
  assert.equal(shares.status(share.generation, identity), null)
  assert.deepEqual(shares.canRestore(id), { status: 200, ready: true })
  const { share: restored } = await publish(shares, closed.share.version, { restoreRecipients: true })
  const loginSecond = Math.floor(Date.now() / 1000)
  assert.deepEqual(shares.status(restored.generation, { ...identity, loginAt: loginSecond }), { status: 401, signOut: true })
  t.mock.timers.tick(1000)
  const freshIdentity = { ...identity, loginAt: loginSecond + 1 }
  assert.notEqual(restored.generation, share.generation)
  assert.equal(restored.allowComments, false)
  assert.equal(restored.recipients[0].email, email)
  assert.equal(restored.recipients[0].role, "comment")
  assert.notEqual(restored.recipients[0].scope, invited.recipients[0].scope)
  assert.throws(() => shares.status(restored.generation, freshIdentity), /confirmation unavailable/)
  await shares.reconcile()
  assert.throws(() => shares.status(restored.generation, freshIdentity), /confirmation unavailable/)
  await shares.reconcile()
  assert.deepEqual(shares.status(restored.generation, identity), { status: 401 })
  assert.equal(shares.status(share.generation, freshIdentity), null)
  assert.equal(shares.status(restored.generation, freshIdentity).allowComments, false)
  const ended = manage(shares, restored, "stop").share
  const { share: fresh } = await publish(shares, ended.version, { restoreRecipients: true })
  assert.deepEqual(fresh.recipients, [])
})

test("a fresh login slightly ahead of the local clock is accepted while a far-future login is not", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-29T16:00:00Z") })
  const shares = fixture(t)
  const { share } = await publish(shares, null, { allowComments: true })
  const invited = manage(shares, share, "invite", { email, role: "comment" }).share
  await shares.reconcile()
  const closed = manage(shares, invited, "stop", { retainRecipients: true })
  const { share: restored } = await publish(shares, closed.share.version, { restoreRecipients: true })
  await shares.reconcile()
  await shares.reconcile()
  const now = Math.floor(Date.now() / 1000)
  assert.deepEqual(shares.status(restored.generation, { ...identity, loginAt: now + 120 }), { status: 401 })
  assert.equal(shares.status(restored.generation, { ...identity, loginAt: now + 5 }).allowComments, false)
})

test("a strict compare fences stale role and remove operations, including after re-invite", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-29T16:00:00Z") })
  const shares = fixture(t)
  const { share } = await publish(shares, null, { allowComments: true })
  const invited = manage(shares, share, "invite", { email }).share
  await shares.reconcile()
  const scope = invited.recipients[0].scope
  const changed = manage(shares, invited, "role", { email, scope, role: "comment" }).share
  assert.equal(manage(shares, invited, "remove", { email, scope }).status, 409)
  assert.equal(shares.status(share.generation, identity).allowComments, true)
  const disabled = manage(shares, changed, "comments", { allowComments: false }).share
  assert.equal(shares.status(share.generation, identity).allowComments, false)
  assert.equal(shares.comment(share.generation, identity,
    { release: share.release, scope, idempotencyKey: "n", text: "no" }), 403)
  const removed = manage(shares, disabled, "remove", { email, scope }).share
  assert.equal(shares.status(share.generation, identity), null)
  await shares.reconcile()
  const reinvited = manage(shares, removed, "invite", { email }).share
  assert.notEqual(reinvited.recipients[0].scope, scope)
  assert.equal(manage(shares, reinvited, "role", { email, scope, role: "comment" }).status, 409)
  assert.equal(manage(shares, reinvited, "remove", { email, scope }).status, 409)
  await shares.reconcile()
  assert.deepEqual(shares.status(share.generation, identity), { status: 401 })
  const second = Math.floor(Date.now() / 1000)
  assert.deepEqual(shares.status(share.generation, { ...identity, loginAt: second }), { status: 401, signOut: true })
  t.mock.timers.tick(1000)
  assert.equal(shares.status(share.generation, { ...identity, loginAt: second + 1 }).allowComments, false)
})

test("a bounded chunked document is readable only at the live release and a failing upload cannot replace it", async (t) => {
  const shares = fixture(t)
  const packed = text + "α".repeat(550_000)
  const created = await shares.putRelease(id, { expectedVersion: null, releaseID: crypto.randomUUID() }, stream(packed))
  assert.equal(created.status, 201)
  const { share } = created
  const invited = manage(shares, share, "invite", { email }).share
  await shares.reconcile()
  const old = shares.document(share.generation, identity, share.release, false)
  assert.equal(await new Response(old.body).text(), packed)
  const oversized = new ReadableStream({
    pull(controller) { controller.enqueue(new Uint8Array(1024 * 1024)) },
  })
  assert.equal(MAX_HTML_BYTES, 1_500_000)
  assert.equal((await shares.putRelease(id, { expectedVersion: invited.version, releaseID: crypto.randomUUID() }, oversized)).status, 413)
  assert.equal(shares.status(share.generation, identity).release, share.release)
  const updated = (await publish(shares, invited.version)).share
  assert.equal(shares.document(share.generation, identity, share.release, false), null)
  assert.equal(await new Response(shares.document(share.generation, identity, updated.release, false).body).text(), text)
  assert.equal((await publish(shares, updated.version, { releaseID: share.release })).status, 409)
})

test("an update that loses its compare while streaming does not publish", async (t) => {
  const shares = fixture(t), { share } = await publish(shares)
  let finish
  const body = new ReadableStream({ start(controller) { finish = () => {
    controller.enqueue(new TextEncoder().encode(text))
    controller.close()
  } } })
  const candidate = shares.putRelease(id, { expectedVersion: share.version, releaseID: crypto.randomUUID() }, body)
  const changed = manage(shares, share, "comments", { allowComments: true }).share
  finish()
  assert.equal((await candidate).status, 409)
  assert.equal(shares.get(id).share.version, changed.version)
  assert.equal(shares.get(id).share.release, share.release)
})

test("the private inbox pages older comments without erasing closed generations", async (t) => {
  const shares = fixture(t), { share } = await publish(shares, null, { allowComments: true })
  for (let i = 0; i < 4; i++) {
    const from = { email: `guest${i}@example.org`, audience }
    const current = shares.get(id).share
    const granted = manage(shares, current, "invite", { email: from.email, role: "comment" }).share
    const scope = granted.recipients.find((row) => row.email === from.email).scope
    await shares.reconcile()
    for (let n = 0; n < 27; n++) {
      assert.equal(shares.comment(share.generation, from,
        { scope, release: share.release, idempotencyKey: `item-${i}-${n}`, text: "comment" }), 204)
    }
  }
  assert.equal(manage(shares, shares.get(id).share, "stop").status, 200)
  const latest = shares.inbox(id)
  assert.equal(latest.comments.length, 100)
  assert.equal(Number.isSafeInteger(latest.nextBefore), true)
  const earlier = shares.inbox(id, latest.nextBefore)
  assert.equal(earlier.comments.length, 8)
  assert.equal(earlier.nextBefore, undefined)
  assert.equal(earlier.comments[0].id, "1")
  assert.equal(latest.comments[0].id, "9")
  const firstFeed = shares.feedbackFeed()
  assert.equal(firstFeed.events.length, 100)
  assert.equal(firstFeed.events[0].commentID, "1")
  const laterFeed = shares.feedbackFeed(firstFeed.events.at(-1).id)
  assert.deepEqual(laterFeed.events.map(({ commentID }) => commentID), ["101", "102", "103", "104", "105", "106", "107", "108"])
})

test("named tombstones stay private across pagination, exact owner reads, and restart", async (t) => {
  const directory = mkdtempSync("/tmp/opencode/named-reader-test.")
  const { open, sql, restart } = fixture(t, { keep: true, filename: join(directory, "fixture.sqlite") })
  t.after(() => rmSync(directory, { recursive: true, force: true }))
  let shares = open()
  const id = "1".repeat(64)
  const { share } = await shares.putRelease(id, { expectedVersion: null, releaseID: crypto.randomUUID(), allowComments: true }, stream(text))
  const { generation, release } = share
  const scope = crypto.randomUUID()
  for (let seq = 1; seq <= 103; seq++) {
    sql(`INSERT INTO comments (seq,share_id,generation,scope,id,email,at,message,release,entry)
      VALUES (?,?,?,?,?,?,?,?,?,?)`, seq, id, generation, scope, "item-" + seq, email, 1234, "private text", release, "index.html")
  }
  assert.deepEqual(sql("SELECT * FROM guest_comment_receipts"), [], "pre-existing rows need no receipt")
  for (const seq of [3, 102]) {
    sql(`INSERT INTO guest_comment_receipts (comment,receipt_hash,create_fingerprint,deleted)
      VALUES (?,?,?,1)`, seq, "a".repeat(64), "b".repeat(64))
  }
  sql("INSERT INTO guest_comment_receipts (comment,receipt_hash,create_fingerprint) VALUES (103,?,?)", "e".repeat(64), "f".repeat(64))
  assert.deepEqual({ ...sql("SELECT revision,deleted,last_operation,last_fingerprint FROM guest_comment_receipts WHERE comment=103")[0] },
    { revision: 1, deleted: 0, last_operation: null, last_fingerprint: null })
  sql("INSERT INTO named_comment_events (comment_seq,kind) VALUES (102,'created'),(102,'status'),(103,'created')")
  assert.equal(shares.feedbackAck({ id: "1" }).after, "1")
  assert.deepEqual(shares.feedbackClaim({ id: "1", release, bucket: "c".repeat(64) }), { status: 200, claimed: false })
  assert.deepEqual(shares.feedbackClaim({ id: "3", release, bucket: "c".repeat(64) }), { status: 200, claimed: true })

  // The old publication still owns the tuple after Stop and republish.
  const stopped = shares.manage(id, { expectedVersion: share.version, operation: "stop" }).share
  const republished = await shares.putRelease(id, { expectedVersion: stopped.version, releaseID: crypto.randomUUID() }, stream(text))
  assert.notEqual(republished.share.generation, generation)
  shares = restart()
  const first = shares.inbox(id)
  assert.equal(first.comments.length, 100)
  assert.equal(first.nextBefore, 2)
  assert.deepEqual(shares.inbox(id, first.nextBefore).comments.map(row => row.id), ["1"])
  assert.ok(first.comments.every(row => !["3", "102"].includes(row.id)))
  assert.deepEqual(shares.feedbackFeed().events.map(row => [row.id, row.kind, row.commentID]),
    [["2", "status", "102"], ["3", "created", "103"]])
  assert.equal(shares.feedbackClaim({ id: "1", release, bucket: "d".repeat(64) }).claimed, false)
  assert.equal(shares.readComment(id, "102").status, 404)
  assert.equal(shares.updateComment(id, { id: "102", publicationID: generation, release, expectedState: "open", state: "done" }).status, 404)
  assert.equal(shares.readComment(id, "103").comment.state, "open")

  const ownerOrigin = "https://owner.example.org", ownerToken = "z".repeat(64)
  const env = { NAMED_OWNER_ORIGIN: ownerOrigin, NAMED_VISITOR_ORIGIN: origin, NAMED_OWNER_BEARER: ownerToken }
  const api = namedAuthority({ ownerOrigin, visitorOrigin: origin, ownerToken, authorityID: generation },
    (url, init) => ownerRequest(new Request(url, init), env, () => shares))
  const target = { id: "102", publicationID: generation, release }
  assert.deepEqual(await api("readVisitorComment", id, target), { status: "deleted" })
  for (const seq of ["103", "1"]) {
    assert.deepEqual(await api("readVisitorComment", id, { ...target, id: seq }),
      { status: "current", comment: shares.readComment(id, seq).comment })
  }
  for (const [key, input] of [[id, { ...target, id: "104" }], [id, { ...target, release: republished.share.release }],
    [id, { ...target, publicationID: republished.share.generation }], ["2".repeat(64), target]]) {
    await assert.rejects(api("readVisitorComment", key, input), /verify/i)
  }
  await assert.rejects(api("comment", id, target), /verify/i)
})

test("older comments migrate to open and keep a stable server ID and the original release across restart", (t) => {
  const generation = crypto.randomUUID(), release = crypto.randomUUID()
  const { open, sql } = fixture(t, { keep: true, seed(sql) {
    sql(`CREATE TABLE shares (
      id TEXT PRIMARY KEY NOT NULL, generation TEXT UNIQUE NOT NULL, version TEXT NOT NULL,
      release TEXT NOT NULL, entry TEXT NOT NULL, size INTEGER NOT NULL, allow_comments INTEGER NOT NULL,
      stopped INTEGER NOT NULL DEFAULT 0)`)
    sql("INSERT INTO shares VALUES (?,?,?,?,?,0,0,1)", id, generation, crypto.randomUUID(), crypto.randomUUID(), "new.html")
    sql(`CREATE TABLE comments (seq INTEGER PRIMARY KEY, share_id TEXT NOT NULL, generation TEXT NOT NULL, scope TEXT NOT NULL,
      id TEXT NOT NULL, email TEXT NOT NULL, at INTEGER NOT NULL, message TEXT NOT NULL,
      release TEXT NOT NULL, entry TEXT NOT NULL, anchor TEXT, UNIQUE(scope,id))`)
    sql("INSERT INTO comments VALUES (42,?,?,?,?,?,1234,?,?,?,NULL)", id, generation, crypto.randomUUID(),
      "client-idempotency-key", email, "<b>literal</b>", release, "old.html")
  } })
  let shares = open()
  assert.deepEqual(sql("SELECT * FROM guest_comment_receipts"), [], "existing databases are not backfilled")
  const item = { id: "42", generation, email, at: 1234, message: "<b>literal</b>", release, entry: "old.html", state: "open" }
  assert.deepEqual(shares.inbox(id).comments, [item])
  assert.deepEqual(shares.readComment(id, "42").comment, item)
  assert.equal(shares.feedbackFeed().events.length, 1)
  assert.deepEqual(shares.updateComment(id, { id: "42", publicationID: generation, release, expectedState: "open", state: "done" }).comment, { ...item, state: "done" })
  shares = open()
  assert.deepEqual(shares.readComment(id, "42").comment, { ...item, state: "done" })
  assert.equal(shares.readComment("other_" + id, "42").status, 404)
  assert.equal(shares.feedbackFeed().events.length, 2)
})

test("new feedback replay is ordered across artifacts, carries no private text, and claims through restarts", async (t) => {
  let signals = 0
  const { open } = fixture(t, { keep: true, onChange: () => { signals++ } })
  let shares = open()
  const two = "second_" + id
  const add = async (shareID, publishVersion) => {
    const { share } = await shares.putRelease(shareID, { expectedVersion: null, releaseID: crypto.randomUUID(),
      entry: "project/index.html", publishVersion, allowComments: true }, stream(text))
    const invited = shares.manage(shareID, { expectedVersion: share.version, operation: "invite", email, role: "comment" }).share
    const scope = invited.recipients[0].scope
    await shares.reconcile()
    const input = { idempotencyKey: "new-note", text: "<img src=x>", release: share.release, scope, anchor }
    assert.equal(shares.comment(share.generation, identity, { ...input, publishVersion: 999, status: "done" }), 204)
    assert.equal(shares.comment(share.generation, identity, input), 204)
    return { share, item: shares.inbox(shareID).comments[0] }
  }
  const first = await add(id, 7), second = await add(two, 11)
  assert.equal(signals, 2)
  assert.equal(first.item.publishVersion, 7)
  assert.equal(first.item.state, "open")
  assert.deepEqual(first.item.anchor, anchor)
  const update = await publish(shares, shares.get(id).share.version, { publishVersion: 8 })
  assert.equal(update.share.publishVersion, 8)
  assert.equal(shares.inbox(id).comments[0].publishVersion, 7)
  const completion = { id: first.item.id, publicationID: first.share.generation, release: first.share.release,
    expectedState: "open", state: "done" }
  assert.equal(shares.updateComment(id, { ...completion, release: update.share.release }).status, 409)
  assert.equal(shares.updateComment(id, { ...completion, publicationID: second.share.generation }).status, 409)
  assert.equal(shares.updateComment(id, completion).status, 200)
  assert.equal(shares.updateComment(id, completion).status, 409)
  assert.equal(shares.updateComment(id, { ...completion, expectedState: "done" }).status, 200)
  assert.equal(signals, 3)
  const { events } = shares.feedbackFeed()
  assert.deepEqual(events.map(({ kind, shareID }) => [kind, shareID]),
    [["created", id], ["created", two], ["status", id]])
  assert.deepEqual(Object.keys(events[0]).sort(), ["commentID", "generation", "id", "kind", "release", "shareID"])
  assert.equal(events[0].release, first.share.release)
  assert.equal(events[1].release, second.share.release)
  assert.deepEqual(shares.feedbackAck({ id: events[1].id }), { status: 200, after: events[1].id })
  assert.deepEqual(shares.feedbackAck({ id: events[0].id }), { status: 200, after: events[1].id })
  const bucket = "1".repeat(64)
  assert.equal(shares.feedbackClaim({ id: events[0].id, release: second.share.release, bucket }).status, 400)
  assert.equal(shares.feedbackClaim({ id: events[0].id, release: first.share.release, bucket }).claimed, true)
  shares = open()
  assert.deepEqual(shares.feedbackFeed().events, [events[2]])
  assert.equal(shares.feedbackClaim({ id: events[0].id, release: first.share.release, bucket }).claimed, false)
  assert.equal(shares.feedbackClaim({ id: events[1].id, release: second.share.release, bucket }).claimed, false)
  assert.equal(shares.feedbackClaim({ id: events[2].id, release: first.share.release, bucket }).status, 400)
})

test("manual seat release compares the exact last removal and reads only the dedicated policy", async (t) => {
  const reads = []
  let policy = [], onRead
  const shares = fixture(t, { provider: {
    async readPolicy() { reads.push("policy"); await onRead?.(); return policy },
    async writePolicy(next) { policy = next },
    async releaseSeat() { reads.push("account"); return false },
  } })
  const { share } = await publish(shares)
  const grant = manage(shares, share, "invite", { email }).share
  await shares.reconcile()
  const removed = manage(shares, grant, "remove", { email, scope: grant.recipients[0].scope }).share
  await shares.reconcile()
  const { seats: [seat] } = shares.pendingSeatReleases()
  assert.equal(seat.email, email)
  assert.equal((await shares.releaseHeldSeat({ ...seat, email: email.toUpperCase(), confirmed: true })).status, 400)
  assert.equal((await shares.releaseHeldSeat({ ...seat, confirmed: false })).status, 400)
  policy = [email]
  assert.equal((await shares.releaseHeldSeat({ ...seat, confirmed: true })).status, 409)
  policy = []
  let again
  onRead = () => { again = manage(shares, removed, "invite", { email }).share }
  assert.equal((await shares.releaseHeldSeat({ ...seat, confirmed: true })).status, 409)
  assert.equal(shares.hasSeats(), true)
  onRead = undefined
  assert.ok(again.recipients[0])
  manage(shares, again, "remove", { email, scope: again.recipients[0].scope })
  await shares.reconcile()
  const [current] = shares.pendingSeatReleases().seats
  assert.notEqual(current.token, seat.token)
  reads.length = 0
  assert.equal((await shares.releaseHeldSeat({ ...seat, confirmed: true })).status, 409)
  assert.deepEqual(await shares.releaseHeldSeat({ ...current, confirmed: true }), { status: 200, released: true })
  assert.deepEqual(reads, ["policy"])
  assert.equal(shares.hasSeats(), false)

  const otherID = "share_" + "c".repeat(64)
  const { share: other } = await shares.putRelease(otherID,
    { expectedVersion: null, releaseID: crypto.randomUUID() }, stream(text))
  const reinvited = shares.manage(otherID, { expectedVersion: other.version, operation: "invite", email })
  assert.equal(reinvited.status, 202)
  await shares.reconcile()
  assert.deepEqual(shares.status(other.generation, identity), { status: 401 })
})

test("re-inviting on one page fences only that grant when the address is still active on another", async (t) => {
  const shares = fixture(t)
  const { share } = await publish(shares)
  const otherID = "share_" + "c".repeat(64)
  const { share: other } = await shares.putRelease(otherID,
    { expectedVersion: null, releaseID: crypto.randomUUID() }, stream(text))
  const invited = manage(shares, share, "invite", { email }).share
  const otherInvite = shares.manage(otherID, { expectedVersion: other.version, operation: "invite", email }).share
  await shares.reconcile()
  const scope = invited.recipients[0].scope
  const removed = manage(shares, invited, "remove", { email, scope }).share
  assert.equal(shares.status(other.generation, identity)?.scope, otherInvite.recipients[0].scope)
  assert.equal(shares.status(share.generation, identity), null)
  const reinvited = manage(shares, removed, "invite", { email })
  assert.equal(reinvited.status, 200)
  assert.notEqual(reinvited.share.recipients[0].scope, scope)
  assert.deepEqual(shares.status(share.generation, identity), { status: 401 })
  assert.equal(shares.status(other.generation, identity)?.scope, otherInvite.recipients[0].scope)
})

test("an automatically freed seat does not let an old login into a later grant", async (t) => {
  const { open } = fixture(t, { keep: true })
  let shares = open()
  const { share } = await publish(shares)
  const invited = manage(shares, share, "invite", { email }).share
  await shares.reconcile()
  manage(shares, invited, "remove", { email, scope: invited.recipients[0].scope })
  await shares.reconcile()
  assert.equal(shares.hasSeats(), false)
  shares = open()
  const otherID = "share_" + "c".repeat(64)
  const { share: other } = await shares.putRelease(otherID,
    { expectedVersion: null, releaseID: crypto.randomUUID() }, stream(text))
  const reinvited = shares.manage(otherID, { expectedVersion: other.version, operation: "invite", email })
  assert.equal(reinvited.status, 202)
  await shares.reconcile()
  assert.deepEqual(shares.status(other.generation, identity), { status: 401 })
})

const receiptA = "a1".repeat(32), receiptB = "b2".repeat(32)
const createBody = (share, scope, overrides = {}) => ({ operation: "create", operationID: crypto.randomUUID(),
  receipt: receiptA, release: share.release, scope, text: "Author text", ...overrides })
const editBody = (share, scope, commentID, expectedRevision, overrides = {}) => ({ operation: "edit",
  operationID: crypto.randomUUID(), receipt: receiptA, release: share.release, scope, commentID,
  expectedRevision, text: "Edited text", ...overrides })
const deleteBody = (share, scope, commentID, expectedRevision, overrides = {}) => ({ operation: "delete",
  operationID: crypto.randomUUID(), receipt: receiptA, release: share.release, scope, commentID,
  expectedRevision, ...overrides })
const sharesInbox = (shares, shareID) => shares.inbox(shareID).comments

async function inviteWriter(t, { filename, onChange, publishData } = {}) {
  const directory = filename ? mkdtempSync("/tmp/opencode/named-writer-test.") : undefined
  if (directory) t.after(() => rmSync(directory, { recursive: true, force: true }))
  const path = filename ? join(directory, filename) : undefined
  const f = fixture(t, path ? { keep: true, filename: path, onChange } : { onChange })
  let shares = path ? f.open() : f
  const { share } = await publish(shares, null, { allowComments: true, ...publishData })
  const invited = manage(shares, share, "invite", { email, role: "comment" }).share
  const scope = invited.recipients.find((row) => row.email === email).scope
  await shares.reconcile()
  return { get shares() { return shares }, set shares(value) { shares = value },
    share: shares.get(id).share, scope, ...(path && { path, sql: f.sql, restart: () => f.restart() }) }
}

test("author comment writes store only a receipt hash, edit atomically, scrub deleted text, and replay idempotently", async (t) => {
  let signals = 0
  const writer = await inviteWriter(t, { filename: "writer.sqlite", onChange: () => { signals++ } })
  const { share, scope, sql } = writer
  const create = createBody(share, scope, { anchor })
  const created = await writer.shares.commentWrite(share.generation, identity, create)
  assert.equal(created.status, 200)
  assert.deepEqual(Object.keys(created.result).sort(), ["commentID", "createdAt", "revision", "status"])
  assert.equal(created.result.status, "current")
  assert.equal(created.result.commentID, "1")
  assert.equal(created.result.revision, 1)
  assert.equal(new Date(created.result.createdAt).toISOString(), created.result.createdAt)
  assert.equal(signals, 1)
  assert.deepEqual(sharesInbox(writer.shares, id).map((row) => [row.id, row.message, row.anchor]), [["1", "Author text", anchor]])
  const receiptHash = createHash("sha256").update(Buffer.from(receiptA, "hex")).digest("hex")
  const receiptRow = sql("SELECT * FROM guest_comment_receipts WHERE comment=1")[0]
  assert.equal(receiptRow.comment, 1)
  assert.equal(receiptRow.receipt_hash, receiptHash)
  assert.match(receiptRow.create_fingerprint, /^[a-f0-9]{64}$/)
  assert.deepEqual([receiptRow.revision, receiptRow.deleted, receiptRow.last_operation, receiptRow.last_fingerprint],
    [1, 0, null, null])
  assert.notEqual(receiptHash, receiptA)
  assert.equal(JSON.stringify({ rows: sql("SELECT * FROM comments"), receipts: sql("SELECT * FROM guest_comment_receipts") })
    .includes(receiptA), false)
  assert.equal(readFileSync(writer.path).includes(Buffer.from(receiptA)), false)
  assert.deepEqual(writer.shares.feedbackFeed().events.map(({ kind }) => kind), ["created"])

  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity, create), created)
  assert.equal(sql("SELECT count(*) AS n FROM comments")[0].n, 1)
  assert.equal(signals, 1)
  assert.equal(writer.shares.feedbackFeed().events.length, 1)
  // A wrong receipt is indistinguishable from not found and cannot overwrite the stored hash or create another row.
  const beforeWrongReceipt = {
    comments: sql("SELECT count(*) AS n FROM comments")[0].n,
    receipts: sql("SELECT count(*) AS n FROM guest_comment_receipts")[0].n,
    mutations: sql("SELECT count(*) AS n FROM named_comment_mutations")[0].n,
  }
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    { ...create, receipt: receiptB }), { status: 404 })
  assert.deepEqual({
    comments: sql("SELECT count(*) AS n FROM comments")[0].n,
    receipts: sql("SELECT count(*) AS n FROM guest_comment_receipts")[0].n,
    mutations: sql("SELECT count(*) AS n FROM named_comment_mutations")[0].n,
  }, beforeWrongReceipt)
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    { ...create, text: "Other words", receipt: receiptB }), { status: 404 })
  assert.equal(sql("SELECT receipt_hash FROM guest_comment_receipts WHERE comment=1")[0].receipt_hash, receiptHash)
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    { ...create, text: "Other words" }), { status: 409 })
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity, create), created)

  const edit = editBody(share, scope, "1", 1, { text: "  Edited text  " })
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    editBody(share, scope, "1", 1, { receipt: receiptB })), { status: 404 })
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    editBody(share, scope, "999", 1)), { status: 404 })
  const edited = await writer.shares.commentWrite(share.generation, identity, edit)
  assert.equal(edited.status, 200)
  assert.deepEqual(edited.result, { status: "current", commentID: "1", revision: 2,
    createdAt: created.result.createdAt })
  assert.equal(sharesInbox(writer.shares, id).find((row) => row.id === "1").message, "Edited text")
  assert.equal(signals, 2)
  assert.deepEqual(writer.shares.feedbackFeed().events.map(({ kind }) => kind), ["created", "status"])
  const editedRow = sql("SELECT * FROM guest_comment_receipts WHERE comment=1")[0]
  assert.equal(editedRow.receipt_hash, receiptHash)
  assert.equal(editedRow.last_operation, "edit")
  assert.match(editedRow.last_fingerprint, /^[a-f0-9]{64}$/)
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity, edit), edited)
  assert.equal(signals, 2)
  assert.equal(writer.shares.feedbackFeed().events.length, 2)
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    editBody(share, scope, "1", 1, { text: "Stale words" })), { status: 409 })
  assert.equal(sharesInbox(writer.shares, id).find((row) => row.id === "1").message, "Edited text")
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity, create), {
    status: 200, result: { status: "current", commentID: "1", revision: 2, createdAt: created.result.createdAt },
  })
  assert.equal(signals, 2)
  assert.equal(writer.shares.feedbackFeed().events.length, 2)

  const del = deleteBody(share, scope, "1", 2)
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    { ...del, receipt: receiptB }), { status: 404 })
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    { ...del, commentID: "999" }), { status: 404 })
  const mutationsBeforeStale = sql("SELECT count(*) AS n FROM named_comment_mutations")[0].n
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    { ...del, expectedRevision: 1 }), { status: 409, result: { revision: 2 } })
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    { ...del, expectedRevision: 1, receipt: receiptB }), { status: 404 })
  assert.equal(sql("SELECT count(*) AS n FROM named_comment_mutations")[0].n, mutationsBeforeStale)
  const deleted = await writer.shares.commentWrite(share.generation, identity, del)
  assert.equal(deleted.status, 200)
  assert.deepEqual(deleted.result, { status: "deleted", commentID: "1", revision: 3 })
  assert.equal(signals, 3)
  assert.deepEqual(writer.shares.feedbackFeed().events.map(({ kind }) => kind), ["created", "status", "status"])
  const scrubbed = sql("SELECT message, anchor FROM comments WHERE seq=1")[0]
  assert.deepEqual([scrubbed.message, scrubbed.anchor], ["", null])
  const tombstone = sql("SELECT * FROM guest_comment_receipts WHERE comment=1")[0]
  assert.deepEqual([tombstone.revision, tombstone.deleted, tombstone.last_operation, tombstone.receipt_hash],
    [3, 1, "delete", receiptHash])
  assert.equal(sharesInbox(writer.shares, id).some((row) => row.id === "1"), false)
  assert.equal(writer.shares.readComment(id, "1").status, 404)
  assert.deepEqual(writer.shares.readVisitorComment(id, "1", { publicationID: share.generation, release: share.release }),
    { status: 200, commentStatus: "deleted" })
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity, del), deleted)
  assert.equal(signals, 3)
  assert.equal(writer.shares.feedbackFeed().events.length, 3)
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    editBody(share, scope, "1", 3, { text: "After delete" })), { status: 404 })
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity, create), {
    status: 200, result: { status: "deleted", commentID: "1", revision: 3 },
  })
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    { ...create, receipt: receiptB }), { status: 404 })

  // Reopening as the reader does not backfill or revive the deleted row.
  writer.shares = writer.restart()
  assert.equal(sharesInbox(writer.shares, id).some((row) => row.id === "1"), false)
  assert.deepEqual(writer.shares.readVisitorComment(id, "1", { publicationID: share.generation, release: share.release }),
    { status: 200, commentStatus: "deleted" })
  assert.equal(sql("SELECT count(*) AS n FROM guest_comment_receipts")[0].n, 1)
})

test("comment writes need the current live verified grant even with a valid author receipt", async (t) => {
  const { shares, share, scope } = await inviteWriter(t)
  const create = createBody(share, scope)
  assert.equal((await shares.commentWrite(share.generation, identity, create)).status, 200)
  const current = shares.get(id).share
  const disabled = manage(shares, current, "comments", { allowComments: false }).share
  assert.deepEqual(await shares.commentWrite(share.generation, identity, createBody(share, scope)), { status: 403 })
  assert.deepEqual(await shares.commentWrite(share.generation, identity, editBody(share, scope, "1", 1)), { status: 403 })
  assert.deepEqual(await shares.commentWrite(share.generation, identity, deleteBody(share, scope, "1", 1)), { status: 403 })
  assert.equal(shares.inbox(id).comments[0].message, "Author text")
  const enabled = manage(shares, disabled, "comments", { allowComments: true }).share
  assert.equal((await shares.commentWrite(share.generation, identity, editBody(share, scope, "1", 1))).result.revision, 2)
  const stopped = manage(shares, enabled, "stop").share
  assert.equal(stopped.stopped, true)
  assert.deepEqual(await shares.commentWrite(share.generation, identity, createBody(share, scope)), { status: 404 })
  assert.deepEqual(await shares.commentWrite(share.generation, identity,
    editBody(share, scope, "1", 2, { text: "Stopped edit" })), { status: 404 })
  assert.deepEqual(await shares.commentWrite(share.generation, identity, deleteBody(share, scope, "1", 2)), { status: 404 })
  assert.equal(shares.inbox(id).comments[0].message, "Edited text")
})

test("a removed or re-invited guest cannot write with an old scope, login or receipt", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-30T16:00:00Z") })
  const { shares, share, scope } = await inviteWriter(t)
  const create = createBody(share, scope)
  assert.equal((await shares.commentWrite(share.generation, identity, create)).status, 200)
  const edit = editBody(share, scope, "1", 1, { text: "Old scope edit" })
  const current = shares.get(id).share
  const removed = manage(shares, current, "remove", { email, scope }).share
  assert.deepEqual(await shares.commentWrite(share.generation, identity, createBody(share, scope)), { status: 404 })
  assert.deepEqual(await shares.commentWrite(share.generation, identity, edit), { status: 404 })
  assert.deepEqual(await shares.commentWrite(share.generation, identity, deleteBody(share, scope, "1", 1)), { status: 404 })
  await shares.reconcile()
  const reinvited = manage(shares, removed, "invite", { email, role: "comment" })
  assert.ok([200, 202].includes(reinvited.status))
  await shares.reconcile()
  const newScope = shares.get(id).share.recipients.find((row) => row.email === email).scope
  assert.notEqual(newScope, scope)
  assert.deepEqual(await shares.commentWrite(share.generation, identity, createBody(share, newScope)), { status: 401 })
  t.mock.timers.tick(1000)
  const freshIdentity = { ...identity, loginAt: Math.floor(Date.now() / 1000) }
  assert.deepEqual(await shares.commentWrite(share.generation, freshIdentity, edit), { status: 404 })
  assert.deepEqual(await shares.commentWrite(share.generation, freshIdentity,
    editBody(share, newScope, "1", 1, { text: "New grant old comment" })), { status: 404 })
  assert.equal(shares.inbox(id).comments[0].message, "Author text")
  const fresh = await shares.commentWrite(share.generation, freshIdentity, createBody(share, newScope, { receipt: receiptB }))
  assert.equal(fresh.status, 200)
  assert.equal(fresh.result.commentID, "2")
  const freshEdit = editBody(share, newScope, "2", 1, { receipt: receiptB, text: "Fresh edit" })
  assert.equal((await shares.commentWrite(share.generation, freshIdentity, freshEdit)).result.revision, 2)
})

test("comment writes cannot skip pending policy confirmation", async (t) => {
  const shares = fixture(t)
  const { share } = await publish(shares, null, { allowComments: true })
  const invited = manage(shares, share, "invite", { email, role: "comment" }).share
  const scope = invited.recipients[0].scope
  await assert.rejects(shares.commentWrite(share.generation, identity, createBody(share, scope)), /confirmation unavailable/)
  assert.deepEqual(shares.inbox(id).comments, [])
})

test("comment-write creation keeps the hourly and per-share limits and never backfills legacy comments", async (t) => {
  const writer = await inviteWriter(t, { filename: "limits.sqlite" })
  const { share, scope, sql } = writer
  assert.equal(writer.shares.comment(share.generation, identity,
    { idempotencyKey: "legacy", release: share.release, scope, text: "legacy" }), 204)
  assert.deepEqual(sql("SELECT * FROM guest_comment_receipts"), [])
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    editBody(share, scope, "1", 1, { text: "cannot edit legacy" })), { status: 404 })
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity, deleteBody(share, scope, "1", 1)), { status: 404 })
  assert.deepEqual(sql("SELECT * FROM guest_comment_receipts"), [])
  assert.equal(sql("SELECT count(*) AS n FROM named_comment_mutations")[0].n, 0)
  assert.equal(sharesInbox(writer.shares, id)[0].message, "legacy")

  const bodies = []
  for (let i = 0; i < 29; i++) {
    const body = createBody(share, scope, { text: "note " + i })
    bodies.push(body)
    assert.equal((await writer.shares.commentWrite(share.generation, identity, body)).status, 200)
  }
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    createBody(share, scope, { text: "over hourly" })), { status: 429 })
  assert.equal(writer.shares.comment(share.generation, identity,
    { idempotencyKey: "over-legacy", release: share.release, scope, text: "over" }), 429)
  assert.equal((await writer.shares.commentWrite(share.generation, identity, bodies[0])).status, 200)

  const other = "other@example.org"
  const invited = manage(writer.shares, writer.shares.get(id).share, "invite", { email: other, role: "comment" }).share
  const otherScope = invited.recipients.find((row) => row.email === other).scope
  await writer.shares.reconcile()
  const existing = sql("SELECT count(*) AS n FROM comments WHERE share_id=?", id)[0].n
  const need = 1000 - existing
  assert.ok(need > 0)
  sql("WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<" + need +
    ") INSERT INTO comments (share_id,generation,scope,id,email,at,message,release,entry)" +
    " SELECT ?,?,?,'seed-'||x,?,1234,'seeded',?,'index.html' FROM n",
  id, share.generation, otherScope, "seed@example.org", share.release)
  assert.equal(sql("SELECT count(*) AS n FROM comments WHERE share_id=?", id)[0].n, 1000)
  assert.equal((await writer.shares.commentWrite(share.generation, { email: other, audience },
    createBody(share, otherScope, { receipt: receiptB, text: "over share cap" }))).status, 429)
})

test("comment writes reject malformed bodies and another author's receipt with indistinguishable not-found answers", async (t) => {
  const { shares, share, scope } = await inviteWriter(t)
  const other = "other@example.org"
  const invited = manage(shares, shares.get(id).share, "invite", { email: other, role: "comment" }).share
  const otherScope = invited.recipients.find((row) => row.email === other).scope
  await shares.reconcile()
  const base = createBody(share, scope)
  const malformed = [
    null, [], "text", {},
    { ...base, scope: undefined },
    { ...base, scope: "not-a-uuid" },
    { ...base, extra: 1 },
    { ...base, receipt: receiptA.toUpperCase() },
    { ...base, receipt: receiptA.slice(1) },
    { ...base, text: " " },
    { ...base, text: "x".repeat(2001) },
    { ...base, text: "\ud800" },
    { ...base, anchor: { x: 2, y: 0, width: 1, height: 1 } },
    { ...base, operation: "edit" },
    { ...base, operation: "move" },
    editBody(share, scope, "01", 1),
    editBody(share, scope, "1", 0),
    editBody(share, scope, "1", Number.MAX_SAFE_INTEGER),
    { ...editBody(share, scope, "1", 1), anchor },
    { ...deleteBody(share, scope, "1", 1), text: "extra" },
    { ...base, release: crypto.randomUUID() },
  ]
  for (const body of malformed.slice(0, -1))
    assert.deepEqual(await shares.commentWrite(share.generation, identity, body), { status: 400 }, JSON.stringify(body))
  assert.deepEqual(await shares.commentWrite(share.generation, identity, malformed.at(-1)), { status: 409 })
  const first = base
  assert.equal((await shares.commentWrite(share.generation, identity, first)).status, 200)
  const otherIdentity = { email: other, audience }
  assert.deepEqual(await shares.commentWrite(share.generation, otherIdentity,
    editBody(share, otherScope, "1", 1, { receipt: receiptB })), { status: 404 })
  assert.deepEqual(await shares.commentWrite(share.generation, otherIdentity,
    editBody(share, otherScope, "999", 1, { receipt: receiptB })), { status: 404 })
  assert.deepEqual(await shares.commentWrite(share.generation, identity,
    editBody(share, scope, "1", 1, { receipt: receiptB })), { status: 404 })
  assert.deepEqual(await shares.commentWrite(share.generation, identity,
    editBody(share, scope, "999", 1)), { status: 404 })
  assert.deepEqual(await shares.commentWrite(share.generation, identity,
    editBody(share, scope, "1", 1, { scope: crypto.randomUUID() })), { status: 404 })
  assert.equal(shares.inbox(id).comments[0].message, "Author text")
  const second = await shares.commentWrite(share.generation, otherIdentity,
    createBody(share, otherScope, { receipt: receiptB, text: "Other author" }))
  assert.equal(second.status, 200)
  assert.deepEqual(await shares.commentWrite(share.generation, identity,
    editBody(share, scope, "2", 1, { text: "Cross author" })), { status: 404 })
  assert.equal(shares.inbox(id).comments.find((row) => row.id === "2").message, "Other author")
})

test("edit and delete share one durable rolling 30/hour mutation budget per verified email", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-30T16:00:00Z") })
  const writer = await inviteWriter(t, { filename: "mutation-budget.sqlite" })
  const { share, scope, sql } = writer
  const charged = () => sql("SELECT count(*) AS n FROM named_comment_mutations")[0].n
  const created = await writer.shares.commentWrite(share.generation, identity,
    createBody(share, scope, { text: "budgeted" }))
  assert.equal(created.status, 200)
  assert.equal(charged(), 0, "creation does not consume the edit/delete budget")
  // Refusals and legacy posting do not charge the mutation budget.
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    editBody(share, scope, "1", 1, { receipt: receiptB })), { status: 404 })
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    editBody(share, scope, "1", 2, { text: "stale" })), { status: 409 })
  assert.equal(writer.shares.comment(share.generation, identity,
    { idempotencyKey: "legacy-budget", release: share.release, scope, text: "legacy" }), 204)
  const disabled = manage(writer.shares, writer.shares.get(id).share, "comments", { allowComments: false }).share
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    editBody(share, scope, "1", 1, { text: "disabled" })), { status: 403 })
  manage(writer.shares, disabled, "comments", { allowComments: true })
  assert.equal(charged(), 0)
  assert.equal((await writer.shares.commentWrite(share.generation, identity,
    createBody(share, scope, { text: "budgeted" }))).status, 200, "exact create retry is free")
  assert.equal(charged(), 0)

  let revision = 1, lastEdit
  for (let i = 0; i < 29; i++) {
    lastEdit = editBody(share, scope, "1", revision, { text: "edited " + i })
    const answer = await writer.shares.commentWrite(share.generation, identity, lastEdit)
    assert.equal(answer.status, 200)
    revision = answer.result.revision
    assert.equal(charged(), i + 1)
  }
  assert.equal(revision, 30)
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity, lastEdit), {
    status: 200, result: { status: "current", commentID: "1", revision: 30,
      createdAt: created.result.createdAt },
  })
  assert.equal(charged(), 29, "exact edit retry does not charge")
  const del = deleteBody(share, scope, "1", 30)
  const deleted = await writer.shares.commentWrite(share.generation, identity, del)
  assert.deepEqual(deleted.result, { status: "deleted", commentID: "1", revision: 31 })
  assert.equal(charged(), 30)
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity, del), deleted)
  assert.equal(charged(), 30, "exact delete retry does not charge")
  const second = await writer.shares.commentWrite(share.generation, identity,
    createBody(share, scope, { text: "second" }))
  assert.equal(second.status, 200)
  assert.equal(charged(), 30)
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    editBody(share, scope, second.result.commentID, 1, { text: "blocked" })), { status: 429 })
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    deleteBody(share, scope, second.result.commentID, 1)), { status: 429 })
  assert.equal(charged(), 30)
  assert.equal(sharesInbox(writer.shares, id).find((row) => row.id === second.result.commentID).message, "second")

  const other = "other@example.org"
  const invited = manage(writer.shares, writer.shares.get(id).share, "invite",
    { email: other, role: "comment" }).share
  const otherScope = invited.recipients.find((row) => row.email === other).scope
  await writer.shares.reconcile()
  const otherIdentity = { email: other, audience }
  const otherCreated = await writer.shares.commentWrite(share.generation, otherIdentity,
    createBody(share, otherScope, { receipt: receiptB, text: "independent" }))
  assert.equal(otherCreated.status, 200)
  const otherEdited = await writer.shares.commentWrite(share.generation, otherIdentity,
    editBody(share, otherScope, otherCreated.result.commentID, 1, { receipt: receiptB, text: "independent edit" }))
  assert.equal(otherEdited.status, 200)
  assert.equal(otherEdited.result.revision, 2)
  assert.equal(charged(), 31)

  t.mock.timers.tick(3_600_000)
  await writer.shares.reconcile()
  const afterWindow = await writer.shares.commentWrite(share.generation, identity,
    editBody(share, scope, second.result.commentID, 1, { text: "after the hour" }))
  assert.equal(afterWindow.status, 200)
  assert.equal(afterWindow.result.revision, 2)
  assert.equal(charged(), 1, "expired charges are pruned before counting")
  assert.deepEqual(sql("SELECT email FROM named_comment_mutations").map((row) => row.email), [email])
})

test("mutation budget survives a restored grant and applies per verified email", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-30T16:00:00Z") })
  const writer = await inviteWriter(t, { filename: "restored-mutation.sqlite" })
  const { share, scope, sql } = writer
  const charged = () => sql("SELECT count(*) AS n FROM named_comment_mutations WHERE email=?", email)[0].n
  assert.equal((await writer.shares.commentWrite(share.generation, identity,
    createBody(share, scope, { text: "old grant" }))).status, 200)
  let revision = 1
  for (let i = 0; i < 29; i++) {
    const answer = await writer.shares.commentWrite(share.generation, identity,
      editBody(share, scope, "1", revision, { text: "old grant " + i }))
    assert.equal(answer.status, 200)
    revision = answer.result.revision
  }
  assert.equal(charged(), 29)
  const removed = manage(writer.shares, writer.shares.get(id).share, "remove", { email, scope }).share
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    editBody(share, scope, "1", revision, { text: "removed refusal" })), { status: 404 })
  assert.equal(charged(), 29)
  await writer.shares.reconcile()
  const reinvited = manage(writer.shares, removed, "invite", { email, role: "comment" })
  assert.ok([200, 202].includes(reinvited.status))
  await writer.shares.reconcile()
  const newScope = writer.shares.get(id).share.recipients.find((row) => row.email === email).scope
  assert.notEqual(newScope, scope)
  t.mock.timers.tick(1000)
  const freshIdentity = { ...identity, loginAt: Math.floor(Date.now() / 1000) }
  const freshComment = await writer.shares.commentWrite(share.generation, freshIdentity,
    createBody(share, newScope, { receipt: receiptB, text: "restored comment" }))
  assert.equal(freshComment.status, 200)
  const freshEdit = editBody(share, newScope, freshComment.result.commentID, 1,
    { receipt: receiptB, text: "restored edit" })
  const accepted = await writer.shares.commentWrite(share.generation, freshIdentity, freshEdit)
  assert.equal(accepted.status, 200)
  assert.equal(accepted.result.revision, 2)
  assert.equal(charged(), 30)
  assert.deepEqual(await writer.shares.commentWrite(share.generation, freshIdentity, freshEdit), accepted)
  assert.equal(charged(), 30)
  assert.deepEqual(await writer.shares.commentWrite(share.generation, freshIdentity,
    editBody(share, newScope, freshComment.result.commentID, 2, { receipt: receiptB, text: "over" })),
  { status: 429 })
  assert.deepEqual(await writer.shares.commentWrite(share.generation, freshIdentity,
    deleteBody(share, newScope, freshComment.result.commentID, 2, { receipt: receiptB })), { status: 429 })
  assert.equal(charged(), 30)
})

test("the 1000-row cap gates creation only and never disables deletes", async (t) => {
  const writer = await inviteWriter(t, { filename: "cap-delete.sqlite" })
  const { share, scope, sql } = writer
  const created = await writer.shares.commentWrite(share.generation, identity,
    createBody(share, scope, { text: "still deletable" }))
  assert.equal(created.status, 200)
  const other = "other@example.org"
  const invited = manage(writer.shares, writer.shares.get(id).share, "invite",
    { email: other, role: "comment" }).share
  const otherScope = invited.recipients.find((row) => row.email === other).scope
  await writer.shares.reconcile()
  const existing = sql("SELECT count(*) AS n FROM comments WHERE share_id=?", id)[0].n
  const need = 1000 - existing
  assert.ok(need > 0)
  sql("WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<" + need +
    ") INSERT INTO comments (share_id,generation,scope,id,email,at,message,release,entry)" +
    " SELECT ?,?,?,'cap-'||x,?,1234,'seeded',?,'index.html' FROM n",
  id, share.generation, otherScope, "seed@example.org", share.release)
  assert.equal(sql("SELECT count(*) AS n FROM comments WHERE share_id=?", id)[0].n, 1000)
  const otherIdentity = { email: other, audience }
  assert.equal((await writer.shares.commentWrite(share.generation, otherIdentity,
    createBody(share, otherScope, { receipt: receiptB, text: "over cap" }))).status, 429)
  assert.equal(writer.shares.comment(share.generation, otherIdentity,
    { idempotencyKey: "over-cap-legacy", release: share.release, scope: otherScope, text: "over" }), 429)
  const deleted = await writer.shares.commentWrite(share.generation, identity,
    deleteBody(share, scope, "1", 1))
  assert.equal(deleted.status, 200)
  assert.deepEqual(deleted.result, { status: "deleted", commentID: "1", revision: 2 })
  assert.equal(sql("SELECT count(*) AS n FROM comments WHERE share_id=?", id)[0].n, 1000,
    "tombstones keep the creation cap unchanged")
  assert.equal((await writer.shares.commentWrite(share.generation, identity,
    createBody(share, scope, { text: "still capped" }))).status, 429)
  assert.equal(sql("SELECT count(*) AS n FROM named_comment_mutations")[0].n, 1)
})

test("duplicate creates hide wrong receipts and legacy-row collisions as generic 404s without changing rows or charges", async (t) => {
  const writer = await inviteWriter(t, { filename: "duplicate-conceal.sqlite" })
  const { share, scope, sql } = writer
  const create = createBody(share, scope, { text: "original create" })
  assert.equal((await writer.shares.commentWrite(share.generation, identity, create)).status, 200)
  const legacyID = crypto.randomUUID()
  assert.equal(writer.shares.comment(share.generation, identity,
    { idempotencyKey: legacyID, release: share.release, scope, text: "legacy row" }), 204)
  const snapshot = () => ({
    comments: sql("SELECT seq,message,anchor FROM comments ORDER BY seq"),
    receipts: sql("SELECT * FROM guest_comment_receipts ORDER BY comment"),
    mutations: sql("SELECT count(*) AS n FROM named_comment_mutations")[0].n,
    events: writer.shares.feedbackFeed().events.length,
  })
  const before = snapshot()
  const unknown = await writer.shares.commentWrite(share.generation, identity,
    editBody(share, scope, "999", 1, { text: "unknown" }))
  assert.deepEqual(unknown, { status: 404 })
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    { ...create, receipt: receiptB }), unknown, "wrong receipt is not found")
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    { ...create, receipt: receiptB, text: "changed words" }), unknown,
  "wrong receipt conceals a changed fingerprint")
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    { operation: "create", operationID: legacyID, receipt: receiptA, release: share.release,
      scope, text: "legacy row" }), unknown, "legacy no-receipt key collision is not found")
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    { operation: "create", operationID: legacyID, receipt: receiptB, release: share.release,
      scope, text: "different legacy text" }), unknown)
  assert.deepEqual(snapshot(), before, "no row, receipt, event or charge changed")
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity,
    { ...create, text: "changed words" }), { status: 409 })
  assert.deepEqual(snapshot(), before)
  assert.equal((await writer.shares.commentWrite(share.generation, identity, create)).status, 200)
  assert.deepEqual(snapshot(), before)
})

test("the same live grant edits and deletes an original-generation row after a new release without moving its metadata", async (t) => {
  let signals = 0
  const writer = await inviteWriter(t, { filename: "release-parity.sqlite", onChange: () => { signals++ },
    publishData: { entry: "docs/entry.html", publishVersion: 7 } })
  const { share: original, scope, sql } = writer
  const shares = writer.shares
  const created = await shares.commentWrite(original.generation, identity,
    createBody(original, scope, { anchor, text: "Original comment" }))
  assert.equal(created.status, 200)
  assert.equal(signals, 1)
  assert.deepEqual(shares.feedbackFeed().events.map(({ kind }) => kind), ["created"])
  const rowBefore = sql("SELECT * FROM comments WHERE seq=1")[0]
  assert.deepEqual([rowBefore.release, rowBefore.entry, rowBefore.anchor, rowBefore.publish_version, rowBefore.generation],
    [original.release, "docs/entry.html", JSON.stringify(anchor), 7, original.generation])

  const updated = (await publish(shares, shares.get(id).share.version)).share
  assert.notEqual(updated.release, original.release)
  assert.equal(updated.generation, original.generation)
  assert.equal(updated.entry, "index.html")
  assert.equal(shares.status(original.generation, identity).release, updated.release)
  const mutationsBefore = sql("SELECT count(*) AS n FROM named_comment_mutations")[0].n
  const snapshot = () => ({ comments: sql("SELECT * FROM comments ORDER BY seq"),
    receipts: sql("SELECT * FROM guest_comment_receipts ORDER BY comment"),
    mutations: sql("SELECT count(*) AS n FROM named_comment_mutations")[0].n,
    events: shares.feedbackFeed().events.length })
  const beforeOldCreate = snapshot()
  assert.deepEqual(await shares.commentWrite(original.generation, identity,
    createBody(original, scope, { text: "Old release create" })), { status: 409 })
  assert.deepEqual(snapshot(), beforeOldCreate)

  const edit = editBody(original, scope, "1", 1, { release: updated.release, text: "Edited on new release" })
  const edited = await shares.commentWrite(original.generation, identity, edit)
  assert.equal(edited.status, 200)
  assert.deepEqual(edited.result, { status: "current", commentID: "1", revision: 2, createdAt: created.result.createdAt })
  assert.equal(signals, 2)
  assert.deepEqual(shares.feedbackFeed().events.map(({ kind }) => kind), ["created", "status"])
  assert.deepEqual(await shares.commentWrite(original.generation, identity, edit), edited)
  assert.equal(signals, 2)
  const rowEdited = sql("SELECT * FROM comments WHERE seq=1")[0]
  assert.equal(rowEdited.message, "Edited on new release")
  assert.deepEqual([rowEdited.release, rowEdited.entry, rowEdited.anchor, rowEdited.publish_version, rowEdited.generation],
    [original.release, "docs/entry.html", JSON.stringify(anchor), 7, original.generation])
  assert.equal(sql("SELECT count(*) AS n FROM named_comment_mutations")[0].n, mutationsBefore + 1)

  assert.deepEqual(await shares.commentWrite(original.generation, identity,
    editBody(original, scope, "1", 2, { receipt: receiptB, release: updated.release, text: "Wrong receipt" })), { status: 404 })
  assert.deepEqual(await shares.commentWrite(original.generation, identity,
    editBody(original, scope, "1", 2, { scope: crypto.randomUUID(), release: updated.release, text: "Wrong scope" })), { status: 404 })
  assert.deepEqual(await shares.commentWrite(original.generation, identity,
    editBody(original, scope, "1", 1, { release: updated.release, text: "Stale edit" })), { status: 409 })
  assert.deepEqual(await shares.commentWrite(original.generation, identity,
    deleteBody(original, scope, "1", 1, { release: updated.release })), { status: 409, result: { revision: 2 } })
  assert.deepEqual(await shares.commentWrite(original.generation, identity,
    deleteBody(original, scope, "1", 1, { receipt: receiptB, release: updated.release })), { status: 404 })
  assert.equal(sql("SELECT message FROM comments WHERE seq=1")[0].message, "Edited on new release")
  assert.equal(sql("SELECT count(*) AS n FROM named_comment_mutations")[0].n, mutationsBefore + 1)
  assert.equal(signals, 2)
  assert.equal(shares.feedbackFeed().events.length, 2)

  const del = deleteBody(original, scope, "1", 2)
  const deleted = await shares.commentWrite(original.generation, identity, del)
  assert.equal(deleted.status, 200)
  assert.deepEqual(deleted.result, { status: "deleted", commentID: "1", revision: 3 })
  assert.equal(signals, 3)
  assert.deepEqual(shares.feedbackFeed().events.map(({ kind }) => kind), ["created", "status", "status"])
  const rowDeleted = sql("SELECT * FROM comments WHERE seq=1")[0]
  assert.deepEqual([rowDeleted.release, rowDeleted.entry, rowDeleted.anchor, rowDeleted.publish_version,
    rowDeleted.generation, rowDeleted.message],
  [original.release, "docs/entry.html", null, 7, original.generation, ""])
  assert.deepEqual(await shares.commentWrite(original.generation, identity, del), deleted)
  assert.equal(signals, 3)
  assert.equal(sql("SELECT count(*) AS n FROM named_comment_mutations")[0].n, mutationsBefore + 2)

  const fresh = await shares.commentWrite(original.generation, identity,
    createBody(updated, scope, { text: "New release create" }))
  assert.equal(fresh.status, 200)
  assert.equal(fresh.result.revision, 1)
  assert.equal(sql("SELECT release FROM comments WHERE seq=2")[0].release, updated.release)
  assert.deepEqual(shares.feedbackFeed().events.map(({ kind }) => kind),
    ["created", "status", "status", "created"])

  sql("UPDATE comments SET generation=? WHERE seq=2", crypto.randomUUID())
  assert.deepEqual(await shares.commentWrite(original.generation, identity,
    editBody(updated, scope, "2", 1, { text: "Wrong generation" })), { status: 404 })
  assert.equal(sql("SELECT message FROM comments WHERE seq=2")[0].message, "New release create")
  assert.equal(sql("SELECT count(*) AS n FROM named_comment_mutations")[0].n, mutationsBefore + 2)
  assert.equal(shares.status(original.generation, identity).commentWrites, 2)
})

test("stopped, removed and re-invited grants stay refused after a new release", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: new Date("2026-12-30T16:00:00Z") })
  const writer = await inviteWriter(t, { filename: "release-grants.sqlite" })
  const { share: first, scope, sql } = writer
  const shares = writer.shares
  assert.equal((await shares.commentWrite(first.generation, identity, createBody(first, scope))).status, 200)
  const updated = (await publish(shares, shares.get(id).share.version)).share
  assert.notEqual(updated.release, first.release)
  assert.deepEqual(await shares.commentWrite(first.generation, identity,
    editBody(first, scope, "1", 1, { release: updated.release, scope: crypto.randomUUID() })), { status: 404 })
  const removed = manage(shares, shares.get(id).share, "remove", { email, scope }).share
  assert.deepEqual(await shares.commentWrite(first.generation, identity,
    editBody(first, scope, "1", 1, { release: updated.release })), { status: 404 })
  assert.deepEqual(await shares.commentWrite(first.generation, identity,
    deleteBody(first, scope, "1", 1, { release: updated.release })), { status: 404 })
  await shares.reconcile()
  const invited = manage(shares, removed, "invite", { email, role: "comment" })
  assert.ok([200, 202].includes(invited.status))
  await shares.reconcile()
  const newScope = shares.get(id).share.recipients.find((row) => row.email === email).scope
  assert.notEqual(newScope, scope)
  assert.deepEqual(await shares.commentWrite(first.generation, identity,
    editBody(first, newScope, "1", 1, { release: updated.release })), { status: 401 })
  t.mock.timers.tick(1000)
  const fresh = { ...identity, loginAt: Math.floor(Date.now() / 1000) }
  assert.deepEqual(await shares.commentWrite(first.generation, fresh,
    editBody(first, newScope, "1", 1, { release: updated.release })), { status: 404 })
  assert.equal(shares.inbox(id).comments[0].message, "Author text")
  const freshCreate = await shares.commentWrite(first.generation, fresh,
    createBody(updated, newScope, { receipt: receiptB }))
  assert.equal(freshCreate.status, 200)
  const stopped = manage(shares, shares.get(id).share, "stop").share
  assert.equal(stopped.stopped, true)
  assert.deepEqual(await shares.commentWrite(first.generation, fresh,
    editBody(updated, newScope, freshCreate.result.commentID, 1,
      { receipt: receiptB, release: updated.release, text: "After stop" })), { status: 404 })
  assert.equal(shares.inbox(id).comments.find((row) => row.id === freshCreate.result.commentID).message, "Author text")
  assert.equal(sql("SELECT count(*) AS n FROM named_comment_mutations")[0].n, 0)
})

test("precise anchors are stored, listed and only accepted as a complete group", async (t) => {
  const writer = await inviteWriter(t)
  const { share, scope } = writer
  const precise = { ...anchor, path: "1/0/2:button", dx: 0.25, dy: 0.5, signature: "6ed0920b13096a27" }
  const create = createBody(share, scope, { anchor: precise })
  const created = await writer.shares.commentWrite(share.generation, identity, create)
  assert.equal(created.status, 200)
  assert.deepEqual(sharesInbox(writer.shares, id).map((row) => row.anchor), [precise])
  assert.deepEqual(await writer.shares.commentWrite(share.generation, identity, create), created)
  const legacyInput = { idempotencyKey: "precise-legacy", release: share.release, scope, text: "Legacy precise", anchor: precise }
  assert.equal(writer.shares.comment(share.generation, identity, legacyInput), 204)
  assert.equal(writer.shares.comment(share.generation, identity, legacyInput), 204)
  assert.deepEqual(sharesInbox(writer.shares, id).map((row) => row.anchor), [precise, precise])
  const partials = [
    { x: 0.2, y: 0.3, width: 980, height: 720, path: "1/0/2:button" },
    { ...precise, dx: undefined }, { ...precise, dy: 1.5 }, { ...precise, path: "bad path" }, { ...precise, signature: "" },
  ]
  for (const partial of partials) {
    const written = await writer.shares.commentWrite(share.generation, identity, createBody(share, scope, { anchor: partial }))
    assert.equal(written.status, 400)
    assert.equal(writer.shares.comment(share.generation, identity,
      { ...legacyInput, idempotencyKey: "precise-bad", anchor: partial }), 400)
  }
  assert.equal(sharesInbox(writer.shares, id).length, 2)
})
