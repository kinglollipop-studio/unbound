import assert from "node:assert/strict"
import { createHash } from "node:crypto"
import { mkdtemp, rm } from "node:fs/promises"
import { join } from "node:path"
import { pathToFileURL } from "node:url"
import { test } from "node:test"

const here = new URL(".", import.meta.url).pathname
const deps = process.env.PUBLIC_LINK_TEST_DEPS
const token = "local-fixture-bearer-only-not-a-real-secret"
const sha256 = bytes => createHash("sha256").update(bytes).digest("hex")
const receiptHash = receipt => sha256(Buffer.from(receipt, "hex"))
const newReceipt = () => Array.from(crypto.getRandomValues(new Uint8Array(32)),
  byte => byte.toString(16).padStart(2, "0")).join("")
const pair = { artifactID: "art_source", publicationID: "art_copy", release: "05b1e214-b646-4eb6-a30f-60411ccd2558" }
const link = {
  ...pair, generation: "0f5f83f8-c547-4a91-8f70-85e10a44b8ae", version: 2, entry: "index.html",
  content: "https://content.example.test/index.html",
}

async function miniflare() {
  assert.ok(deps, "Set PUBLIC_LINK_TEST_DEPS to the local Miniflare package directory")
  const module = await import(pathToFileURL(join(deps, "miniflare/dist/src/index.js")))
  return module
}

test("public comment writer enforces receipts, revisions, limits and reader-compatible tombstones", async (t) => {
  const { Miniflare, convertV4MiniflareOptions } = await miniflare()
  const root = await mkdtemp("/tmp/opencode/public-comment-writer.")
  const create = () => new Miniflare(convertV4MiniflareOptions({
    host: "127.0.0.1", port: 0, cf: false, telemetry: { enabled: false },
    resourcePersistencePath: join(root, "db"),
    workers: [{ name: "control", compatibilityDate: "2026-11-01", modulesRoot: here, modules: [
      { type: "ESModule", path: join(here, "fixture-writer.mjs"), contents: `
        import control, { PublicLinks } from "./public-control.mjs"
        export class FixtureLinks extends PublicLinks {
          inspect(seq) {
            return {
              comment: this.first("SELECT * FROM comments WHERE seq=?", seq),
              receipt: this.first("SELECT * FROM guest_comment_receipts WHERE comment=?", seq),
            }
          }
          snapshot() {
            return {
              comments: this.rows("SELECT * FROM comments ORDER BY seq"),
              receipts: this.rows("SELECT * FROM guest_comment_receipts ORDER BY comment"),
              limits: this.rows("SELECT * FROM limits ORDER BY publication,bucket,minute"),
            }
          }
          primeLimit(publication, bucket, total, minutes) {
            for (const minute of minutes) this.sql.exec(
              "INSERT INTO limits(publication,bucket,minute,total) VALUES(?,?,?,?) ON CONFLICT(publication,bucket,minute) DO UPDATE SET total=excluded.total",
              publication, bucket, minute, total)
          }
          clearLimits(publication) { this.sql.exec("DELETE FROM limits WHERE publication=?", publication) }
          limitsFor(publication) { return this.rows("SELECT * FROM limits WHERE publication=? ORDER BY bucket,minute", publication) }
          stateEvents(comment) { return this.rows("SELECT * FROM comment_state_events WHERE comment=? ORDER BY seq", comment) }
          publicationState(publication) {
            return {
              comments: this.first("SELECT count(*) AS n FROM comments WHERE publication=?", publication).n,
              stateEvents: this.rows("SELECT e.seq, e.comment FROM comment_state_events e JOIN comments c ON c.seq=e.comment WHERE c.publication=? ORDER BY e.seq", publication),
            }
          }
          seedLegacy(publication, artifact, release, count) {
            this.sql.exec(\`WITH RECURSIVE ids(seq) AS (VALUES(1) UNION ALL SELECT seq+1 FROM ids WHERE seq<?)
              INSERT INTO comments(publication, artifact, stable_key, created, release, version, text, entry)
              SELECT ?, ?, 'legacy-' || seq, '2026-12-28T00:00:00Z', ?, 2, 'Legacy ' || seq, 'index.html' FROM ids\`,
              count, publication, artifact, release)
          }
        }
        export default {
          async fetch(request, env) {
            const fixture = env.LINKS.getByName("public-links")
            const path = new URL(request.url).pathname
            if (path === "/fixture/ask") {
              const body = await request.json()
              const value = await fixture[body.method](...body.args)
              return Response.json(value === undefined ? null : value)
            }
            return control.fetch(request, env)
          },
        }
      ` },
      ...["public-control.mjs", "guest-comment-write.mjs", "stable-assets.mjs", "stable-hosts.mjs"]
        .map(name => ({ type: "ESModule", path: join(here, name) })),
    ], durableObjects: { LINKS: { className: "FixtureLinks", useSQLite: true } }, bindings: { OWNER_TOKEN: token } }],
  }))
  let worker = create()
  t.after(() => rm(root, { recursive: true, force: true }))
  const call = async (path, body = {}) => {
    const response = await worker.dispatchFetch("http://control" + path, { method: "POST",
      headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" }, body: JSON.stringify(body) })
    return { status: response.status, data: JSON.parse(await response.text() || "null") }
  }
  const owner = (op, extra = {}) => call("/owner/" + op, { ...link, ...extra })
  const ask = async (method, ...args) => (await call("/fixture/ask", { method, args })).data
  const write = async (input, ipKey = "ip-one") => {
    const answer = await ask("commentWrite", link, input, ipKey)
    return { status: answer.status, data: answer.value }
  }
  const legacy = async (input, ipKey = "ip-one") => {
    const answer = await ask("comment", link, input, ipKey)
    return { status: answer.status, data: answer.value }
  }
  const createInput = (overrides = {}) => ({ operation: "create", operationID: crypto.randomUUID(),
    receipt: newReceipt(), release: link.release, text: "  First comment  ",
    anchor: { x: 0.2, y: 0.4, width: 32, height: 24, label: "  Heading  " }, ...overrides })

  try {
    assert.equal((await owner("reserve")).status, 200)
    assert.equal((await owner("seal")).status, 200)
    assert.equal((await owner("activate")).status, 200)
    assert.equal((await owner("set", { allowComments: true })).status, 200)

    // Existing POST retry/idempotency and older rows remain untouched.
    const legacyKey = crypto.randomUUID()
    const legacyInput = { idempotencyKey: legacyKey, release: link.release, text: "Old row" }
    assert.equal((await legacy(legacyInput)).status, 200)
    assert.equal((await legacy(legacyInput)).status, 200)
    assert.equal((await legacy({ ...legacyInput, text: "Changed old row" })).status, 409)
    const old = await ask("inspect", 1)
    assert.equal(old.comment.text, "Old row")
    assert.equal(old.receipt, undefined, "legacy rows are not backfilled")
    assert.equal((await write({ operation: "edit", operationID: crypto.randomUUID(), receipt: newReceipt(),
      release: link.release, commentID: "1", expectedRevision: 1, text: "No receipt" })).status, 404)

    // Create records only the receipt digest and returns a typed acknowledgement.
    const first = createInput()
    const created = await write(first)
    assert.equal(created.status, 200)
    assert.deepEqual(Object.keys(created.data).sort(), ["commentID", "createdAt", "revision", "status"])
    assert.equal(created.data.status, "current")
    assert.equal(created.data.commentID, "2")
    assert.equal(created.data.revision, 1)
    assert.match(created.data.createdAt, /^\d{4}-\d{2}-\d{2}T/)
    const saved = await ask("inspect", 2)
    assert.equal(saved.comment.text, "First comment")
    assert.deepEqual(JSON.parse(saved.comment.anchor), { x: 0.2, y: 0.4, width: 32, height: 24, label: "Heading" })
    assert.equal(saved.receipt.receipt_hash, receiptHash(first.receipt))
    assert.match(saved.receipt.create_fingerprint, /^[a-f0-9]{64}$/)
    assert.equal(saved.receipt.revision, 1)
    assert.equal(saved.receipt.deleted, 0)
    assert.equal((await ask("snapshot")).comments.length, 2)
    assert.equal(JSON.stringify(await ask("snapshot")).includes(first.receipt), false, "raw receipt is never stored")
    const feedAfterCreate = await owner("feed", { includeCommentState: true })
    assert.deepEqual(feedAfterCreate.data.events.map(({ id }) => id), ["1", "2"])
    assert.deepEqual(feedAfterCreate.data.commentStateFeed.events, [])

    // Exact create replay is read-only; a different receipt or payload cannot replace it.
    assert.deepEqual(await write(first), created)
    const differentReceipt = await write({ ...first, receipt: newReceipt() })
    assert.equal(differentReceipt.status, 404)
    assert.deepEqual(differentReceipt.data, {})
    assert.deepEqual((await ask("inspect", 2)).receipt, saved.receipt, "a retry cannot replace the stored receipt hash")
    assert.equal((await write({ ...first, text: "Different text" })).status, 409)
    assert.equal((await ask("inspect", 2)).comment.text, "First comment")
    assert.deepEqual(await write(first), created)
    assert.equal((await write({ ...first, release: crypto.randomUUID() })).status, 409)

    // Comments-off and placeholder failures are checked before any replay.
    assert.equal((await owner("set", { allowComments: false })).status, 200)
    assert.equal((await write(first)).status, 403)
    assert.equal((await owner("set", { allowComments: true })).status, 200)
    assert.deepEqual(await write(first), created)

    // Negative edit cases look the same as a missing target.
    const editBody = { operation: "edit", operationID: crypto.randomUUID(), receipt: first.receipt,
      release: link.release, commentID: "2", expectedRevision: 1, text: "  Edited text  " }
    const wrongEdit = await write({ ...editBody, receipt: newReceipt() })
    const missingEdit = await write({ ...editBody, commentID: "999" })
    assert.equal(wrongEdit.status, 404)
    assert.deepEqual(wrongEdit.data, {})
    assert.deepEqual(missingEdit, wrongEdit)
    const legacyEdit = await write({ ...editBody, commentID: "1" })
    assert.equal(legacyEdit.status, 404)
    assert.equal((await ask("inspect", 2)).comment.text, "First comment")

    // Edit checks revision atomically, preserves original metadata and only emits a state hint.
    const edited = await write(editBody)
    assert.equal(edited.status, 200)
    assert.deepEqual(edited.data, { status: "current", commentID: "2", revision: 2, createdAt: created.data.createdAt })
    const afterEdit = await ask("inspect", 2)
    assert.equal(afterEdit.comment.text, "Edited text")
    assert.equal(afterEdit.comment.anchor, saved.comment.anchor)
    assert.equal(afterEdit.comment.created, saved.comment.created)
    assert.equal(afterEdit.comment.release, link.release)
    assert.equal(afterEdit.receipt.revision, 2)
    assert.equal(afterEdit.receipt.last_operation, "edit")
    assert.equal(afterEdit.receipt.receipt_hash, saved.receipt.receipt_hash)
    const stale = await write({ ...editBody, operationID: crypto.randomUUID(), text: "Stale text", expectedRevision: 1 })
    assert.equal(stale.status, 409)
    assert.equal((await ask("inspect", 2)).comment.text, "Edited text")
    const feedAfterEdit = await owner("feed", { includeCommentState: true })
    assert.deepEqual(feedAfterEdit.data.events.map(({ id }) => id), ["1", "2"], "edit creates no new comment event")
    assert.equal(feedAfterEdit.data.commentStateFeed.events.length, 1)
    assert.deepEqual(await write(editBody), edited, "exact edit replay returns the same acknowledgement")
    assert.equal((await owner("feed", { includeCommentState: true })).data.commentStateFeed.events.length, 1)
    assert.deepEqual(await write(first), { status: 200, data: {
      status: "current", commentID: "2", revision: 2, createdAt: created.data.createdAt } }, "create replay stays immutable after edit")
    assert.equal((await ask("inspect", 2)).comment.text, "Edited text")

    // Delete verifies receipt and revision, scrubs text and anchor, and is idempotent.
    const deleteBody = { operation: "delete", operationID: crypto.randomUUID(), receipt: first.receipt,
      release: link.release, commentID: "2", expectedRevision: 2 }
    const wrongDelete = await write({ ...deleteBody, receipt: newReceipt() })
    const missingDelete = await write({ ...deleteBody, commentID: "999" })
    assert.equal(wrongDelete.status, 404)
    assert.deepEqual(wrongDelete.data, {})
    assert.deepEqual(missingDelete, wrongDelete)
    const staleDeleteBody = await write({ ...deleteBody, expectedRevision: 1 })
    assert.equal(staleDeleteBody.status, 409)
    assert.deepEqual(staleDeleteBody.data, { revision: 2 })
    assert.equal((await write({ ...deleteBody, text: "undeclared" })).status, 400)
    const deleted = await write(deleteBody)
    assert.equal(deleted.status, 200)
    assert.deepEqual(Object.keys(deleted.data).sort(), ["commentID", "revision", "status"])
    assert.deepEqual(deleted.data, { status: "deleted", commentID: "2", revision: 3 })
    const tombstone = await ask("inspect", 2)
    assert.equal(tombstone.comment.text, "")
    assert.equal(tombstone.comment.anchor, null)
    assert.equal(tombstone.comment.created, saved.comment.created)
    assert.equal(tombstone.comment.release, link.release)
    assert.equal(tombstone.receipt.deleted, 1)
    assert.equal(tombstone.receipt.revision, 3)
    assert.equal(tombstone.receipt.last_operation, "delete")
    assert.equal(tombstone.receipt.receipt_hash, saved.receipt.receipt_hash)
    assert.deepEqual(await write(deleteBody), deleted, "same authorized delete succeeds again")
    assert.equal((await ask("inspect", 2)).receipt.revision, 3)
    const feedAfterDelete = await owner("feed", { includeCommentState: true })
    assert.deepEqual(feedAfterDelete.data.events.map(({ id }) => id), ["1", "2"], "feed includes only creation rows")
    assert.equal(feedAfterDelete.data.commentStateFeed.events.length, 2)
    assert.deepEqual(await write({ ...deleteBody, text: "not allowed" }), { status: 400, data: {} })
    assert.equal((await owner("readVisitorComment", { commentID: "2" })).data.status, "deleted")
    assert.equal((await owner("commentExists", { id: "2" })).data.exists, false)
    assert.equal((await owner("list")).data.comments.some(({ id }) => id === "2"), false)
    assert.equal((await owner("setVisitorCommentState", { commentID: "2", expectedState: "open", state: "done" })).status, 404)
    assert.equal((await write({ ...editBody, expectedRevision: 3 })).status, 404, "edit cannot resurrect a tombstone")
    assert.deepEqual(await write(first), { status: 200, data: { status: "deleted", commentID: "2", revision: 3 } },
      "create replay returns the terminal deleted acknowledgement")
    assert.equal((await ask("inspect", 2)).comment.text, "")

    // Creation keeps the existing buckets; edit/delete use a separate equivalent mutation budget.
    await ask("clearLimits", link.publicationID)
    const legacyCount = { idempotencyKey: crypto.randomUUID(), release: link.release, text: "Shared bucket" }
    assert.equal((await legacy(legacyCount, "ip-shared")).status, 200)
    const extra = createInput({ text: "Counted write" })
    const extraCreated = await write(extra, "ip-shared")
    assert.equal(extraCreated.status, 200)
    let limits = (await ask("snapshot")).limits
    const total = async bucket => (await ask("snapshot")).limits.filter(row => row.bucket === bucket)
      .reduce((sum, row) => sum + row.total, 0)
    assert.equal(await total("share"), 2)
    assert.equal(await total("ip-shared"), 2)
    assert.equal(await total("mutation:share"), 0)

    await ask("clearLimits", link.publicationID)
    const limited = createInput({ text: "Limit target" })
    const limitedCreated = await write(limited, "ip-limit")
    assert.equal(limitedCreated.status, 200)
    const limitedDelete = { operation: "delete", operationID: crypto.randomUUID(), receipt: limited.receipt,
      release: link.release, commentID: limitedCreated.data.commentID, expectedRevision: 1 }
    assert.equal((await write(limitedDelete, "ip-limit")).status, 200)
    limits = (await ask("snapshot")).limits
    assert.equal(await total("share"), 1, "delete does not consume or refund the creation bucket")
    assert.equal(await total("ip-limit"), 1)
    assert.equal(await total("mutation:share"), 1)
    assert.equal(await total("mutation:ip-limit"), 1)

    await ask("clearLimits", link.publicationID)
    const budgetInput = createInput({ text: "Budget target" })
    const budget = await write(budgetInput, "ip-budget")
    assert.equal(budget.status, 200)
    const budgetEdit = { operation: "edit", operationID: crypto.randomUUID(), receipt: budgetInput.receipt,
      release: link.release, commentID: budget.data.commentID, expectedRevision: 1, text: "Budget edited" }
    assert.equal((await write({ ...budgetEdit, receipt: newReceipt() }, "ip-budget")).status, 404)
    assert.equal((await write({ ...budgetEdit, commentID: "999" }, "ip-budget")).status, 404)
    const staleBudgetEdit = await write({ ...budgetEdit, expectedRevision: 2 }, "ip-budget")
    assert.equal(staleBudgetEdit.status, 409)
    assert.deepEqual(staleBudgetEdit.data, {})
    assert.equal((await owner("set", { allowComments: false })).status, 200)
    assert.equal((await write(budgetEdit, "ip-budget")).status, 403)
    assert.equal((await owner("set", { allowComments: true })).status, 200)
    limits = (await ask("snapshot")).limits
    assert.equal(await total("share"), 1)
    assert.equal(await total("ip-budget"), 1)
    assert.equal(await total("mutation:share"), 0, "failed writes consume no mutation budget")
    const budgetEdited = await write(budgetEdit, "ip-budget")
    assert.equal(budgetEdited.status, 200)
    assert.deepEqual(budgetEdited.data, { status: "current", commentID: budget.data.commentID, revision: 2,
      createdAt: budget.data.createdAt })
    limits = (await ask("snapshot")).limits
    assert.equal(await total("share"), 1)
    assert.equal(await total("mutation:share"), 1)
    assert.equal(await total("mutation:ip-budget"), 1)
    assert.deepEqual(await write(budgetEdit, "ip-budget"), budgetEdited)
    assert.equal(await total("mutation:share"), 1, "exact edit replay consumes no mutation budget")
    assert.equal((await write({ ...budgetEdit, operationID: crypto.randomUUID(), text: "Stale" }, "ip-budget")).status, 409)
    assert.equal(await total("mutation:share"), 1)
    const budgetDelete = { operation: "delete", operationID: crypto.randomUUID(), receipt: budgetInput.receipt,
      release: link.release, commentID: budget.data.commentID, expectedRevision: 2 }
    assert.equal((await write({ ...budgetDelete, receipt: newReceipt() }, "ip-budget")).status, 404)
    const staleBudgetDelete = await write({ ...budgetDelete, operationID: crypto.randomUUID(), expectedRevision: 1 }, "ip-budget")
    assert.equal(staleBudgetDelete.status, 409)
    assert.deepEqual(staleBudgetDelete.data, { revision: 2 })
    assert.equal(await total("mutation:share"), 1)
    assert.equal((await write(budgetDelete, "ip-budget")).status, 200)
    assert.equal(await total("share"), 1)
    assert.equal(await total("mutation:share"), 2)
    assert.equal((await write(budgetDelete, "ip-budget")).status, 200)
    assert.equal(await total("mutation:share"), 2, "exact delete replay consumes no mutation budget")

    await ask("clearLimits", link.publicationID)
    const minute = Math.floor(Date.now() / 60_000)
    const overWindow = [minute, minute + 1]
    await ask("primeLimit", link.publicationID, "share", 20, overWindow)
    assert.equal((await write(createInput({ text: "Over limit" }), "ip-over")).status, 429)
    await ask("clearLimits", link.publicationID)
    await ask("primeLimit", link.publicationID, "ip-over", 4, overWindow)
    assert.equal((await write(createInput({ text: "Over ip limit" }), "ip-over")).status, 429)
    assert.equal((await write(createInput({ text: "Other ip" }), "ip-other")).status, 200)
    await ask("clearLimits", link.publicationID)
    const retryInput = createInput({ text: "Retry target" })
    const retry = await write(retryInput, "ip-retry")
    assert.equal(retry.status, 200)
    const retryEdit = { operation: "edit", operationID: crypto.randomUUID(), receipt: retryInput.receipt,
      release: link.release, commentID: retry.data.commentID, expectedRevision: 1, text: "Retry edit" }
    const retryEdited = await write(retryEdit, "ip-retry")
    assert.equal(retryEdited.status, 200)
    await ask("primeLimit", link.publicationID, "mutation:share", 20, overWindow)
    await ask("primeLimit", link.publicationID, "mutation:ip-retry", 4, overWindow)
    assert.equal((await write(createInput({ text: "Separate creation" }), "ip-separate")).status, 200,
      "creation still works when the mutation budget is full")
    assert.deepEqual(await write(retryEdit, "ip-retry"), retryEdited, "exact edit replay succeeds over a full mutation budget")
    await ask("clearLimits", link.publicationID)
    const retryDelete = { operation: "delete", operationID: crypto.randomUUID(), receipt: retryInput.receipt,
      release: link.release, commentID: retry.data.commentID, expectedRevision: 2 }
    const retryDeleted = await write(retryDelete, "ip-retry")
    assert.equal(retryDeleted.status, 200)
    await ask("primeLimit", link.publicationID, "mutation:share", 20, overWindow)
    await ask("primeLimit", link.publicationID, "mutation:ip-retry", 4, overWindow)
    assert.equal((await write(retryDelete, "ip-retry")).status, 200, "exact delete replay succeeds over a full mutation budget")
    await ask("clearLimits", link.publicationID)
    const mutateOnlyInput = createInput({ text: "Mutate only" })
    const mutateOnly = await write(mutateOnlyInput, "ip-seed")
    assert.equal(mutateOnly.status, 200)
    await ask("clearLimits", link.publicationID)
    await ask("primeLimit", link.publicationID, "share", 20, overWindow)
    await ask("primeLimit", link.publicationID, "ip-mut", 4, overWindow)
    const mutationEdit = { operation: "edit", operationID: crypto.randomUUID(), receipt: mutateOnlyInput.receipt,
      release: link.release, commentID: mutateOnly.data.commentID, expectedRevision: 1, text: "Mutation over creation cap" }
    assert.equal((await write(mutationEdit, "ip-mut")).status, 200,
      "mutations use their own budget when creation is over its limit")
    await ask("primeLimit", link.publicationID, "mutation:share", 20, overWindow)
    await ask("primeLimit", link.publicationID, "mutation:ip-full", 4, overWindow)
    const blockedEdit = { operation: "edit", operationID: crypto.randomUUID(), receipt: mutateOnlyInput.receipt,
      release: link.release, commentID: mutateOnly.data.commentID, expectedRevision: 2, text: "Blocked edit" }
    assert.equal((await write(blockedEdit, "ip-full")).status, 429)
    const blockedDelete = { operation: "delete", operationID: crypto.randomUUID(), receipt: mutateOnlyInput.receipt,
      release: link.release, commentID: mutateOnly.data.commentID, expectedRevision: 2 }
    assert.equal((await write(blockedDelete, "ip-full")).status, 429)
    const blockedRow = await ask("inspect", Number(mutateOnly.data.commentID))
    assert.equal(blockedRow.comment.text, "Mutation over creation cap")
    assert.equal(blockedRow.receipt.deleted, 0)
    assert.equal(blockedRow.receipt.revision, 2)
    await ask("clearLimits", link.publicationID)
    const oldMinutes = [minute - 5, minute - 4]
    await ask("primeLimit", link.publicationID, "share", 999, oldMinutes)
    await ask("primeLimit", link.publicationID, "mutation:share", 999, oldMinutes)
    const expiryInput = createInput({ text: "After expiry" })
    const expiryCreated = await write(expiryInput, "ip-expiry")
    assert.equal(expiryCreated.status, 200, "expired buckets do not block new writes")
    limits = (await ask("snapshot")).limits
    assert.equal(limits.some(row => oldMinutes.includes(row.minute)), false, "expired buckets are pruned")
    await ask("primeLimit", link.publicationID, "mutation:share", 999, oldMinutes)
    await ask("primeLimit", link.publicationID, "mutation:ip-expiry", 999, oldMinutes)
    const expiryEdit = { operation: "edit", operationID: crypto.randomUUID(), receipt: expiryInput.receipt,
      release: link.release, commentID: expiryCreated.data.commentID, expectedRevision: 1, text: "After expiry edit" }
    assert.equal((await write(expiryEdit, "ip-expiry")).status, 200, "expired mutation buckets do not block edits")
    await ask("clearLimits", link.publicationID)

    // Existing row cap remains 1,000; mutations do not require a new row.
    const cap = { ...link, artifactID: "art_capped", publicationID: "art_capped_copy",
      generation: crypto.randomUUID(), release: crypto.randomUUID() }
    assert.equal((await owner("reserve", cap)).status, 200)
    assert.equal((await owner("seal", cap)).status, 200)
    assert.equal((await owner("activate", cap)).status, 200)
    assert.equal((await owner("set", { ...cap, allowComments: true })).status, 200)
    await ask("seedLegacy", cap.publicationID, cap.artifactID, cap.release, 999)
    const capped = createInput({ release: cap.release, text: "Row 1000" })
    const overCap = createInput({ release: cap.release, text: "Row 1001" })
    // Use the same request helper but point it at the capped link.
    const writeAt = async (target, input, ipKey) => {
      const answer = await ask("commentWrite", target, input, ipKey)
      return { status: answer.status, data: answer.value }
    }
    const cappedCreated = await writeAt(cap, capped, "ip-cap")
    assert.equal(cappedCreated.status, 200)
    assert.equal((await writeAt(cap, overCap, "ip-cap-2")).status, 429)
    const cappedEdit = { operation: "edit", operationID: crypto.randomUUID(), receipt: capped.receipt,
      release: cap.release, commentID: cappedCreated.data.commentID, expectedRevision: 1, text: "Edited at cap" }
    assert.equal((await writeAt(cap, cappedEdit, "ip-cap-edit")).status, 200,
      "the lifetime row cap does not block edits")
    const cappedDelete = { operation: "delete", operationID: crypto.randomUUID(), receipt: capped.receipt,
      release: cap.release, commentID: cappedCreated.data.commentID, expectedRevision: 2 }
    assert.equal((await writeAt(cap, cappedDelete, "ip-cap-delete")).status, 200,
      "the lifetime row cap does not block deletes")

    // Malformed shapes and hostile values are rejected without writes or charges.
    const beforeInvalid = await ask("snapshot")
    for (const bad of [
      { ...createInput(), operation: "other" },
      { ...createInput(), operationID: "not-a-uuid" },
      { ...createInput(), receipt: "01".repeat(31) },
      { ...createInput(), receipt: "GG".repeat(32) },
      { ...createInput(), release: "not-a-uuid" },
      { ...createInput(), text: "   " },
      { ...createInput(), text: "x".repeat(2001) },
      { ...createInput(), text: "\ud800" },
      { ...createInput(), anchor: { x: 2, y: 0, width: 1, height: 1 } },
      { ...createInput(), anchor: null },
      { ...createInput(), scope: crypto.randomUUID() },
      { ...createInput(), operation: "edit", commentID: "2", expectedRevision: 1, text: "x" },
      { ...editBody, commentID: "02" },
      { ...editBody, expectedRevision: 0 },
      { ...editBody, expectedRevision: 1.5 },
      { ...deleteBody, text: "no" },
      { ...deleteBody, expectedRevision: Number.MAX_SAFE_INTEGER },
    ]) {
      const answer = await write(bad, "ip-invalid")
      assert.equal(answer.status, 400, JSON.stringify(bad))
      assert.deepEqual(answer.data, {})
    }
    assert.deepEqual(await ask("snapshot"), beforeInvalid, "invalid requests change nothing")
    await ask("clearLimits", link.publicationID)

    // The same tombstone remains readable after restart and remains hidden from readers.
    await worker.dispose()
    worker = create()
    await worker.ready
    assert.equal((await owner("readVisitorComment", { commentID: "2" })).data.status, "deleted")
    assert.equal((await owner("list")).data.comments.some(({ id }) => id === "2"), false)
    assert.equal((await ask("inspect", 1)).receipt, undefined, "no backfill after reopen")
    assert.equal((await owner("stop")).status, 200)
    assert.equal((await write(first)).status, 404, "stopped links fail before replay")
    assert.equal((await write(deleteBody)).status, 404)

    await t.test("persisted two-release mutations keep immutable placement, refuse old creates and report stale deletes", async () => {
      const firstRelease = crypto.randomUUID(), secondRelease = crypto.randomUUID()
      const two = { ...link, artifactID: "art_two", publicationID: "art_two_copy",
        generation: crypto.randomUUID(), release: firstRelease }
      for (const [op, extra] of [["reserve"], ["seal"], ["activate"], ["set", { allowComments: true }]]) {
        assert.equal((await owner(op, { ...two, ...extra })).status, 200, op)
      }
      const firstInput = createInput({ release: firstRelease, text: "First release row" })
      const firstRow = await writeAt(two, firstInput, "ip-two")
      assert.equal(firstRow.status, 200)
      const firstID = firstRow.data.commentID
      const firstOriginal = await ask("inspect", Number(firstID))
      assert.equal(firstOriginal.comment.release, firstRelease)
      const secondInput = createInput({ release: firstRelease, text: "Second release row" })
      const secondRow = await writeAt(two, secondInput, "ip-two")
      assert.equal(secondRow.status, 200)
      const secondID = secondRow.data.commentID
      const secondOriginal = await ask("inspect", Number(secondID))
      const stopInput = createInput({ release: firstRelease, text: "Stop test row" })
      const stopRow = await writeAt(two, stopInput, "ip-two")
      assert.equal(stopRow.status, 200)
      const stopID = stopRow.data.commentID
      const stopOriginal = await ask("inspect", Number(stopID))
      const update = { ...two, release: secondRelease, previousRelease: firstRelease }
      assert.equal((await owner("claimUpdate", update)).status, 200)
      assert.equal((await owner("seal", update)).status, 200)
      assert.equal((await owner("activate", update)).status, 200)
      await worker.dispose()
      worker = create()
      await worker.ready
      await ask("clearLimits", two.publicationID)

      // An unconfirmed create from the old release cannot post on the new release.
      const beforeOldCreate = await ask("publicationState", two.publicationID)
      const oldCreate = createInput({ release: firstRelease, text: "Unconfirmed old create" })
      const oldCreateAnswer = await writeAt(two, oldCreate, "ip-two-create")
      assert.equal(oldCreateAnswer.status, 409)
      assert.deepEqual(oldCreateAnswer.data, {})
      assert.deepEqual(await ask("publicationState", two.publicationID), beforeOldCreate)
      assert.deepEqual(await ask("limitsFor", two.publicationID), [])

      // The author of an old-release row can edit, then delete it on the same active link.
      const firstEdit = { operation: "edit", operationID: crypto.randomUUID(), receipt: firstInput.receipt,
        release: secondRelease, commentID: firstID, expectedRevision: 1, text: "Edited old row" }
      const edited = await writeAt(two, firstEdit, "ip-two-first")
      assert.equal(edited.status, 200)
      assert.deepEqual(edited.data, { status: "current", commentID: firstID, revision: 2,
        createdAt: firstRow.data.createdAt })
      const afterEdit = await ask("inspect", Number(firstID))
      assert.equal(afterEdit.comment.text, "Edited old row")
      assert.equal(afterEdit.comment.release, firstRelease, "edit keeps the original release")
      assert.equal(afterEdit.comment.anchor, firstOriginal.comment.anchor, "edit keeps the original pin")
      assert.equal(afterEdit.comment.entry, firstOriginal.comment.entry)
      assert.equal(afterEdit.comment.version, firstOriginal.comment.version)
      assert.equal(afterEdit.comment.created, firstOriginal.comment.created)
      assert.equal(afterEdit.receipt.revision, 2)
      assert.equal(afterEdit.receipt.last_operation, "edit")
      let state = await ask("publicationState", two.publicationID)
      assert.equal(state.comments, 3)
      assert.equal(state.stateEvents.length, 1, "edit emits only the state hint")
      assert.deepEqual(await ask("inspect", Number(secondID)), secondOriginal)
      assert.deepEqual(await ask("inspect", Number(stopID)), stopOriginal)
      let limits = await ask("limitsFor", two.publicationID)
      assert.deepEqual(limits.map(({ bucket, total }) => ({ bucket, total })),
        [{ bucket: "mutation:ip-two-first", total: 1 }, { bucket: "mutation:share", total: 1 }])
      assert.deepEqual(await writeAt(two, firstEdit, "ip-two-first"), edited, "exact edit retry is idempotent")
      assert.equal((await ask("publicationState", two.publicationID)).stateEvents.length, 1)
      assert.equal((await ask("limitsFor", two.publicationID)).reduce((sum, row) => sum + row.total, 0), 2)

      const firstDelete = { operation: "delete", operationID: crypto.randomUUID(), receipt: firstInput.receipt,
        release: secondRelease, commentID: firstID, expectedRevision: 2 }
      const deleted = await writeAt(two, firstDelete, "ip-two-first")
      assert.equal(deleted.status, 200)
      assert.deepEqual(deleted.data, { status: "deleted", commentID: firstID, revision: 3 })
      const afterDelete = await ask("inspect", Number(firstID))
      assert.equal(afterDelete.comment.text, "")
      assert.equal(afterDelete.comment.anchor, null)
      assert.equal(afterDelete.comment.release, firstRelease)
      assert.equal(afterDelete.comment.entry, firstOriginal.comment.entry)
      assert.equal(afterDelete.comment.version, firstOriginal.comment.version)
      assert.equal(afterDelete.receipt.deleted, 1)
      assert.equal(afterDelete.receipt.revision, 3)
      assert.equal((await ask("publicationState", two.publicationID)).stateEvents.length, 2)
      assert.deepEqual(await writeAt(two, firstDelete, "ip-two-first"), deleted, "exact delete retry is idempotent")
      assert.equal((await ask("publicationState", two.publicationID)).stateEvents.length, 2)
      assert.equal((await ask("limitsFor", two.publicationID)).reduce((sum, row) => sum + row.total, 0), 4)

      // Failure paths on a live old-release row leave row, budget and state-only feed unchanged.
      await ask("clearLimits", two.publicationID)
      const secondEdit = { operation: "edit", operationID: crypto.randomUUID(), receipt: secondInput.receipt,
        release: firstRelease, commentID: secondID, expectedRevision: 1, text: "Second edited" }
      assert.equal((await writeAt(two, secondEdit, "ip-two-second")).status, 200)
      const stateAfterSecondEdit = await ask("publicationState", two.publicationID)
      const rowAfterSecondEdit = await ask("inspect", Number(secondID))
      const limitsAfterSecondEdit = await ask("limitsFor", two.publicationID)
      const staleEdit = { operation: "edit", operationID: crypto.randomUUID(), receipt: secondInput.receipt,
        release: secondRelease, commentID: secondID, expectedRevision: 1, text: "Stale edit" }
      const wrongEdit = { ...staleEdit, receipt: newReceipt() }
      for (const [failure, expected] of [[staleEdit, 409], [wrongEdit, 404]]) {
        const answer = await writeAt(two, failure, "ip-two-fail")
        assert.equal(answer.status, expected)
        assert.deepEqual(answer.data, {})
      }
      assert.deepEqual(await ask("inspect", Number(secondID)), rowAfterSecondEdit)
      assert.deepEqual(await ask("publicationState", two.publicationID), stateAfterSecondEdit)
      assert.deepEqual(await ask("limitsFor", two.publicationID), limitsAfterSecondEdit)

      // Wrong receipt never receives the stale-delete revision hint.
      const staleDelete = { operation: "delete", operationID: crypto.randomUUID(), receipt: secondInput.receipt,
        release: secondRelease, commentID: secondID, expectedRevision: 1 }
      const wrongDelete = await writeAt(two, { ...staleDelete, receipt: newReceipt() }, "ip-two-fail")
      assert.equal(wrongDelete.status, 404)
      assert.deepEqual(wrongDelete.data, {})
      assert.equal(Object.hasOwn(wrongDelete.data, "revision"), false)
      const staleDeleteAnswer = await writeAt(two, staleDelete, "ip-two-fail")
      assert.equal(staleDeleteAnswer.status, 409)
      assert.deepEqual(Object.keys(staleDeleteAnswer.data), ["revision"])
      assert.equal(staleDeleteAnswer.data.revision, 2)
      assert.deepEqual(await ask("inspect", Number(secondID)), rowAfterSecondEdit)
      assert.deepEqual(await ask("publicationState", two.publicationID), stateAfterSecondEdit)
      assert.deepEqual(await ask("limitsFor", two.publicationID), limitsAfterSecondEdit)

      // A copied comment ID on another active link is still absent, with no revision hint.
      const other = { ...link, artifactID: "art_other_link", publicationID: "art_other_link_copy",
        generation: crypto.randomUUID(), release: crypto.randomUUID() }
      for (const [op, extra] of [["reserve"], ["seal"], ["activate"], ["set", { allowComments: true }]]) {
        assert.equal((await owner(op, { ...other, ...extra })).status, 200, op)
      }
      const copiedEdit = await writeAt(other, { ...secondEdit, operationID: crypto.randomUUID(),
        release: other.release, expectedRevision: 2, text: "Copied edit" }, "ip-two-other")
      assert.equal(copiedEdit.status, 404)
      assert.deepEqual(copiedEdit.data, {})
      const copiedDelete = { ...staleDelete, operationID: crypto.randomUUID(), release: other.release }
      const copiedDeleteAnswer = await writeAt(other, copiedDelete, "ip-two-other")
      assert.equal(copiedDeleteAnswer.status, 404)
      assert.deepEqual(copiedDeleteAnswer.data, {})
      assert.deepEqual(await ask("inspect", Number(secondID)), rowAfterSecondEdit)
      assert.deepEqual(await ask("publicationState", two.publicationID), stateAfterSecondEdit)
      assert.deepEqual(await ask("limitsFor", two.publicationID), limitsAfterSecondEdit)

      // The stale-delete hint supports only a deliberate fresh revision-2 delete.
      const freshDelete = { operation: "delete", operationID: crypto.randomUUID(), receipt: secondInput.receipt,
        release: secondRelease, commentID: secondID, expectedRevision: 2 }
      const freshDeleted = await writeAt(two, freshDelete, "ip-two-second")
      assert.equal(freshDeleted.status, 200)
      assert.deepEqual(freshDeleted.data, { status: "deleted", commentID: secondID, revision: 3 })
      assert.equal((await ask("publicationState", two.publicationID)).stateEvents.length, 4)
      assert.equal((await ask("limitsFor", two.publicationID)).reduce((sum, row) => sum + row.total, 0), 4)

      // Stop revokes the whole link, including old-release rows with valid receipts.
      const beforeStopState = await ask("publicationState", two.publicationID)
      const beforeStopRow = await ask("inspect", Number(stopID))
      const beforeStopLimits = await ask("limitsFor", two.publicationID)
      assert.equal((await owner("stop", { ...two })).status, 200)
      const stopEdit = { operation: "edit", operationID: crypto.randomUUID(), receipt: stopInput.receipt,
        release: secondRelease, commentID: stopID, expectedRevision: 1, text: "Stopped edit" }
      const stoppedEdit = await writeAt(two, stopEdit, "ip-two-stop")
      assert.equal(stoppedEdit.status, 404)
      assert.deepEqual(stoppedEdit.data, {})
      const stoppedDelete = { ...staleDelete, operationID: crypto.randomUUID(), receipt: stopInput.receipt,
        commentID: stopID, expectedRevision: 1, release: secondRelease }
      const stoppedDeleteAnswer = await writeAt(two, stoppedDelete, "ip-two-stop")
      assert.equal(stoppedDeleteAnswer.status, 404)
      assert.deepEqual(stoppedDeleteAnswer.data, {})
      assert.equal(Object.hasOwn(stoppedDeleteAnswer.data, "revision"), false)
      assert.deepEqual(await ask("inspect", Number(stopID)), beforeStopRow)
      assert.deepEqual(await ask("publicationState", two.publicationID), beforeStopState)
      assert.deepEqual(await ask("limitsFor", two.publicationID), beforeStopLimits)
    })
    await t.test("precise anchors round-trip and partial groups are refused", async () => {
      const link2 = { ...link, artifactID: "art_precise", publicationID: "art_precise_copy", release: crypto.randomUUID() }
      const share = (op, extra = {}) => owner(op, { ...link2, ...extra })
      for (const [op, extra] of [["reserve"], ["seal"], ["activate"], ["set", { allowComments: true }]]) {
        assert.equal((await share(op, extra)).status, 200, op)
      }
      const write = async (input, ipKey = "ip-precise") => {
        const answer = await ask("commentWrite", link2, input, ipKey)
        return { status: answer.status, data: answer.value }
      }
      const legacy = async (input, ipKey = "ip-precise-legacy") => {
        const answer = await ask("comment", link2, input, ipKey)
        return { status: answer.status, data: answer.value }
      }
      const precise = { x: 0.2, y: 0.4, width: 32, height: 24, label: "  Heading  ",
        path: "1/0/2:button", dx: 0.25, dy: 0.5, signature: "37b78bd3d8d8449f" }
      const canonical = { x: 0.2, y: 0.4, width: 32, height: 24, label: "Heading",
        path: "1/0/2:button", dx: 0.25, dy: 0.5, signature: "37b78bd3d8d8449f" }
      const createInput = (overrides = {}) => ({ operation: "create", operationID: crypto.randomUUID(),
        receipt: newReceipt(), release: link2.release, text: "  First comment  ", anchor: precise, ...overrides })
      const first = createInput()
      const created = await write(first)
      assert.equal(created.status, 200)
      assert.deepEqual(JSON.parse((await ask("inspect", Number(created.data.commentID))).comment.anchor), canonical)
      assert.deepEqual(await write(first), created)
      for (const partial of [
        { x: 0.2, y: 0.4, width: 32, height: 24, path: "1/0/2:button" },
        { ...precise, signature: undefined }, { ...precise, dx: 2 },
        { ...precise, dy: -0.1 }, { ...precise, path: "bad path" }, { ...precise, signature: "" },
      ]) {
        const anchor = Object.fromEntries(Object.entries(partial).filter(([, value]) => value !== undefined))
        assert.equal((await write(createInput({ anchor }))).status, 400)
      }
      const legacyInput = { idempotencyKey: crypto.randomUUID(), release: link2.release, text: "Old precise row", anchor: precise }
      assert.equal((await legacy(legacyInput)).status, 200)
      assert.equal((await legacy(legacyInput)).status, 200)
      assert.deepEqual(JSON.parse((await ask("snapshot")).comments.find(row => row.stable_key === legacyInput.idempotencyKey).anchor), canonical)
      assert.equal((await legacy({ ...legacyInput, anchor: { ...precise, dx: undefined } })).status, 400)
    })
    await worker.dispose()
  } finally {
    await worker.dispose().catch(() => {})
  }
})

async function stableHarness(root, { oldCapability = false } = {}) {
  const { Miniflare, convertV4MiniflareOptions } = await miniflare()
  const names = ["stable-router", "stable-hosts", "public-viewer", "public-shell", "guest-composer",
    "guest-comment-store", "guest-placement", "public-control", "guest-comment-write", "stable-assets"]
  const modules = names.map(name => ({ type: "ESModule", path: join(here, name + ".mjs") }))
  if (oldCapability) modules.unshift({ type: "ESModule", path: join(here, "fixture-old-authority.mjs"), contents: `
    import { PublicLinks as Current } from "./public-control.mjs"
    export { default } from "./stable-router.mjs"
    export class PublicLinks extends Current {
      stableResolve(role, id) {
        const link = super.stableResolve(role, id)
        if (!link) return null
        const { commentWrites, ...withoutWrites } = link
        return withoutWrites
      }
    }
  ` })
  return new Miniflare(convertV4MiniflareOptions({
    host: "127.0.0.1", cf: false, telemetry: { enabled: false }, resourcePersistencePath: join(root, "db"),
    workers: [{ name: "stable", compatibilityDate: "2026-11-01", modulesRoot: here, modules,
      durableObjects: { LINKS: { className: "PublicLinks", useSQLite: true } },
      bindings: { SHARE_DOMAIN: "sharing.fixture.test", OWNER_TOKEN: token } }],
  }))
}

test("the public router advertises writes only when the authority supports them and keeps the legacy path", async (t) => {
  const root = await mkdtemp("/tmp/opencode/public-comment-route.")
  const domain = "sharing.fixture.test", suffix = "unbound-share." + domain
  const ownerHost = "https://owner-" + suffix
  const routeLink = {
    ...pair, generation: "11111111-1111-4111-8111-111111111111", release: "22222222-2222-4222-8222-222222222222",
    entry: "index.html", shell: "https://page-11111111111141118111111111111111-" + suffix,
    content: "https://content-22222222222242228222222222222222-" + suffix,
  }
  let cf = await stableHarness(root)
  t.after(() => rm(root, { recursive: true, force: true }))
  try {
    const send = async (url, init) => (await cf.getWorker("stable")).fetch(url, init)
    const owner = (op, extra = {}) => send(ownerHost + "/owner/" + op, {
      method: "POST", headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
      body: JSON.stringify({ ...routeLink, ...extra }),
    })
    const html = "<h1>Route fixture</h1>"
    for (const [op, extra] of [
      ["reserve"], ["stageFiles", { files: [{ path: "index.html", type: "text/html", size: html.length }] }],
      ["stageFileChunk", { path: "index.html", index: 0, base64: Buffer.from(html).toString("base64") }],
      ["seal"], ["activate"], ["set", { allowComments: true }],
    ]) assert.equal((await owner(op, extra)).status, 200, op)
    const status = () => send(routeLink.shell + "/__unbound/status", { headers: { "Sec-Fetch-Site": "same-origin" } })
    let session = await status()
    const { csrf, ...statusBody } = await session.json()
    assert.deepEqual(statusBody, { allowComments: true, release: routeLink.release, commentWrites: 2 })
    const cookie = session.headers.get("Set-Cookie").split(";")[0]
    const guest = (path, body, headers = {}) => cf.dispatchFetch(routeLink.shell + path, { method: "POST",
      headers: { Origin: routeLink.shell, Cookie: cookie, "X-Unbound-CSRF": csrf, "Content-Type": "application/json", ...headers },
      body: typeof body === "string" ? body : JSON.stringify(body) })
    const createBody = { operation: "create", operationID: crypto.randomUUID(), receipt: newReceipt(),
      release: routeLink.release, text: "Routed comment" }
    assert.equal((await guest("/__unbound/comment-write", createBody, { Origin: "null" })).status, 403)
    assert.equal((await guest("/__unbound/comment-write", createBody, { "X-Unbound-CSRF": "wrong" })).status, 403)
    assert.equal((await guest("/__unbound/comment-write", createBody, { "Content-Type": "text/plain" })).status, 403)
    assert.equal((await guest("/__unbound/comment-write", "x".repeat(10_241))).status, 400)
    assert.equal((await guest("/__unbound/comment-write", "{\"receipt\":")).status, 400)
    assert.equal((await guest("/__unbound/comment-write", { ...createBody, receipt: "bad" })).status, 400)
    const writeGet = await send(routeLink.shell + "/__unbound/comment-write")
    assert.equal(writeGet.status, 404)
    assert.equal(writeGet.headers.get("X-Unbound-Comment-Write"), null)
    const closedText = await writeGet.text()
    assert.equal(closedText, "This page is no longer shared.")
    const createdResponse = await guest("/__unbound/comment-write", createBody)
    assert.equal(createdResponse.status, 200)
    assert.match(createdResponse.headers.get("Cache-Control"), /^private, no-store/)
    const createdText = await createdResponse.text()
    assert.equal(createdText.includes(createBody.receipt), false, "receipt is never returned")
    const created = JSON.parse(createdText)
    assert.deepEqual(Object.keys(created).sort(), ["commentID", "createdAt", "revision", "status"])
    assert.equal(created.commentID, "1")
    assert.equal((await guest("/__unbound/comment-write", createBody)).status, 200)
    const wrong = await guest("/__unbound/comment-write", { ...createBody, receipt: newReceipt() })
    assert.equal(wrong.status, 404)
    assert.equal(wrong.headers.get("X-Unbound-Comment-Write"), "2")
    assert.deepEqual(await wrong.json(), {})
    const editBody = { operation: "edit", operationID: crypto.randomUUID(), receipt: createBody.receipt,
      release: routeLink.release, commentID: created.commentID, expectedRevision: 1, text: "Routed edit" }
    const edited = await guest("/__unbound/comment-write", editBody)
    assert.equal(edited.status, 200)
    assert.deepEqual(await edited.json(), { status: "current", commentID: "1", revision: 2, createdAt: created.createdAt })
    const staleDelete = { operation: "delete", operationID: crypto.randomUUID(), receipt: createBody.receipt,
      release: routeLink.release, commentID: created.commentID, expectedRevision: 1 }
    const staleDeleteAnswer = await guest("/__unbound/comment-write", staleDelete)
    assert.equal(staleDeleteAnswer.status, 409)
    assert.equal(staleDeleteAnswer.headers.get("X-Unbound-Comment-Write"), null)
    assert.deepEqual(await staleDeleteAnswer.json(), { revision: 2 })
    const deleteBody = { operation: "delete", operationID: crypto.randomUUID(), receipt: createBody.receipt,
      release: routeLink.release, commentID: created.commentID, expectedRevision: 2 }
    const deleted = await guest("/__unbound/comment-write", deleteBody)
    assert.equal(deleted.status, 200)
    assert.deepEqual(await deleted.json(), { status: "deleted", commentID: "1", revision: 3 })

    // Legacy POST remains identical and returns its original {} acknowledgement.
    const legacyBody = { idempotencyKey: crypto.randomUUID(), release: routeLink.release, text: "Legacy route" }
    const oldPost = () => guest("/__unbound/comment", legacyBody)
    assert.equal((await oldPost()).status, 200)
    assert.deepEqual(await (await oldPost()).json(), {})
    assert.equal((await guest("/__unbound/comment", { ...legacyBody, text: "Changed" })).status, 409)

    // Comments-off hides the write capability from status; old authorities fail closed.
    assert.equal((await owner("set", { allowComments: false })).status, 200)
    session = await status()
    const off = await session.json()
    assert.equal(off.allowComments, false)
    assert.equal(Object.hasOwn(off, "commentWrites"), false)
    assert.equal((await owner("set", { allowComments: true })).status, 200)

    await cf.dispose()
    cf = await stableHarness(root, { oldCapability: true })
    session = await status()
    const old = await session.json()
    assert.equal(old.allowComments, true)
    assert.equal(Object.hasOwn(old, "commentWrites"), false)
    const oldCookie = session.headers.get("Set-Cookie").split(";")[0]
    const oldWrite = await cf.dispatchFetch(routeLink.shell + "/__unbound/comment-write", { method: "POST",
      headers: { Origin: routeLink.shell, Cookie: oldCookie, "X-Unbound-CSRF": old.csrf, "Content-Type": "application/json" },
      body: JSON.stringify({ ...createBody, operationID: crypto.randomUUID(), receipt: newReceipt() }) })
    assert.equal(oldWrite.status, 404)
    assert.equal(oldWrite.headers.get("X-Unbound-Comment-Write"), null)
    assert.equal(await oldWrite.text(), closedText)
  } finally {
    await cf.dispose().catch(() => {})
  }
})

test("the legacy service-bound viewer exposes the same writer contract", async (t) => {
  const { Miniflare, convertV4MiniflareOptions } = await miniflare()
  const root = await mkdtemp("/tmp/opencode/public-comment-legacy-viewer.")
  const legacyLink = { ...pair, generation: "2c1f43ab-88d8-4e7a-9e4d-32950260b3e7",
    release: "a154d75c-78d0-4744-9fd1-9c20d5367a32", version: 2, entry: "index.html",
    shell: "https://shell.example.test", content: "https://content.example.test" }
  const cf = new Miniflare(convertV4MiniflareOptions({
    host: "127.0.0.1", cf: false, telemetry: { enabled: false }, resourcePersistencePath: join(root, "db"),
    workers: [
      { name: "viewer", compatibilityDate: "2026-11-01", modulesRoot: here, modules: [
        { type: "ESModule", path: join(here, "public-viewer.mjs") },
        { type: "ESModule", path: join(here, "public-shell.mjs") },
        { type: "ESModule", path: join(here, "guest-composer.mjs") },
        { type: "ESModule", path: join(here, "guest-comment-store.mjs") },
        { type: "ESModule", path: join(here, "guest-placement.mjs") },
      ], serviceBindings: { CONTROL: { name: "control", entrypoint: "LinkGate" } }, bindings: { LINK: legacyLink } },
      { name: "control", compatibilityDate: "2026-11-01", modulesRoot: here, modules: [
        { type: "ESModule", path: join(here, "fixture-control.mjs"), contents: `
          export { default, LinkGate, PublicLinks } from "./public-control.mjs"
        ` },
        ...["public-control.mjs", "guest-comment-write.mjs", "stable-assets.mjs", "stable-hosts.mjs"]
          .map(name => ({ type: "ESModule", path: join(here, name) })),
      ], durableObjects: { LINKS: { className: "PublicLinks", useSQLite: true } }, bindings: { OWNER_TOKEN: token } },
    ],
  }))
  t.after(() => rm(root, { recursive: true, force: true }))
  try {
    const control = await cf.getWorker("control")
    const owner = (op, extra = {}) => control.fetch("http://control/owner/" + op, { method: "POST",
      headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
      body: JSON.stringify({ ...legacyLink, ...extra }) })
    for (const [op, extra] of [["reserve"], ["seal"], ["activate"], ["set", { allowComments: true }]]) {
      assert.equal((await owner(op, extra)).status, 200, op)
    }
    const status = await cf.dispatchFetch(legacyLink.shell + "/__unbound/status", { headers: { "Sec-Fetch-Site": "same-origin" } })
    const { csrf, ...body } = await status.json()
    assert.deepEqual(body, { allowComments: true, release: legacyLink.release, commentWrites: 2 })
    const cookie = status.headers.get("Set-Cookie").split(";")[0]
    const write = body => cf.dispatchFetch(legacyLink.shell + "/__unbound/comment-write", { method: "POST",
      headers: { Origin: legacyLink.shell, Cookie: cookie, "X-Unbound-CSRF": csrf, "Content-Type": "application/json" },
      body: JSON.stringify(body) })
    const create = { operation: "create", operationID: crypto.randomUUID(), receipt: newReceipt(),
      release: legacyLink.release, text: "Legacy viewer comment" }
    const created = await write(create)
    assert.equal(created.status, 200)
    assert.deepEqual(Object.keys(await created.json()).sort(), ["commentID", "createdAt", "revision", "status"])
    assert.equal((await write({ ...create, text: "Other text" })).status, 409)
    const wrongReceipt = await write({ ...create, receipt: newReceipt() })
    assert.equal(wrongReceipt.status, 404)
    assert.equal(wrongReceipt.headers.get("X-Unbound-Comment-Write"), "2")
    assert.deepEqual(await wrongReceipt.json(), {})
    const legacyGet = await cf.dispatchFetch(legacyLink.shell + "/__unbound/comment-write")
    assert.equal(legacyGet.status, 404)
    assert.equal(legacyGet.headers.get("X-Unbound-Comment-Write"), null)
    let saturated
    for (let i = 0; i < 130; i++) {
      const response = await write({})
      if (response.status === 429) { saturated = response; break }
      assert.equal(response.status, 400)
    }
    assert.ok(saturated, "the v2 service-bound burst guard saturates separately")
    const legacyBody = { idempotencyKey: crypto.randomUUID(), release: legacyLink.release, text: "Legacy POST after v2 burst" }
    const legacyPost = () => cf.dispatchFetch(legacyLink.shell + "/__unbound/comment", { method: "POST",
      headers: { Origin: legacyLink.shell, Cookie: cookie, "X-Unbound-CSRF": csrf, "Content-Type": "application/json" },
      body: JSON.stringify(legacyBody) })
    assert.equal((await legacyPost()).status, 200, "a saturated v2 burst guard does not exhaust legacy POST")
    assert.equal((await legacyPost()).status, 200)
  } finally {
    await cf.dispose().catch(() => {})
  }
})
