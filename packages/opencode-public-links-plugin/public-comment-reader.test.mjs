import assert from "node:assert/strict"
import { mkdtemp, rm } from "node:fs/promises"
import { join } from "node:path"
import { pathToFileURL } from "node:url"
import { test } from "node:test"

test("public comment tombstones survive reopen and stay out of lists, destinations and owner mutations", async (t) => {
  const deps = process.env.PUBLIC_LINK_TEST_DEPS
  assert.ok(deps, "Set PUBLIC_LINK_TEST_DEPS to the local Miniflare package directory")
  const { Miniflare, convertV4MiniflareOptions } = await import(pathToFileURL(join(deps, "miniflare/dist/src/index.js")))
  const root = await mkdtemp("/tmp/opencode/public-comment-reader.")
  const here = new URL(".", import.meta.url).pathname
  const token = "local-fixture-bearer-only-not-a-real-secret"
  const pair = { artifactID: "art_source", publicationID: "art_copy", release: "05b1e214-b646-4eb6-a30f-60411ccd2558" }
  const create = () => new Miniflare(convertV4MiniflareOptions({
    host: "127.0.0.1", port: 0, cf: false, telemetry: { enabled: false },
    resourcePersistencePath: join(root, "db"),
    workers: [{ name: "control", compatibilityDate: "2026-11-01", modulesRoot: here, modules: [
      { type: "ESModule", path: join(here, "fixture-reader.mjs"), contents: `
        import control, { PublicLinks } from "./public-control.mjs"
        export class FixtureLinks extends PublicLinks {
          seedLegacy(pair) {
            this.sql.exec("DROP TABLE IF EXISTS guest_comment_receipts")
            this.sql.exec(\`WITH RECURSIVE ids(seq) AS (VALUES(1) UNION ALL SELECT seq+1 FROM ids WHERE seq<105)
              INSERT INTO comments(publication, artifact, stable_key, created, release, version, text, entry)
              SELECT ?, ?, seq, '2026-12-28T00:00:00Z', ?, 2, 'Comment ' || seq, 'index.html' FROM ids\`,
              pair.publicationID, pair.artifactID, pair.release)
          }
          markComments() {
            this.sql.exec(\`INSERT INTO guest_comment_receipts(comment, receipt_hash, create_fingerprint, deleted)
              VALUES(2,'fixture','fixture',1),(101,'fixture','fixture',1),(103,'fixture','fixture',1)\`)
            this.sql.exec(\`INSERT INTO guest_comment_receipts(comment,receipt_hash,create_fingerprint)
              VALUES(104,'fixture','fixture')\`)
          }
          receiptRows() {
            return this.rows("SELECT comment, revision, deleted, last_operation, last_fingerprint FROM guest_comment_receipts ORDER BY comment")
          }
        }
        export default {
          async fetch(request, env) {
            const fixture = env.LINKS.getByName("public-links")
            switch (new URL(request.url).pathname) {
              case "/fixture/seed": await fixture.seedLegacy(await request.json()); return new Response()
              case "/fixture/mark": await fixture.markComments(); return new Response()
              case "/fixture/receipts": return Response.json(await fixture.receiptRows())
              default: return control.fetch(request, env)
            }
          },
        }
      ` },
      ...["public-control.mjs", "guest-comment-write.mjs", "stable-assets.mjs", "stable-hosts.mjs"].map(name => ({ type: "ESModule", path: join(here, name) })),
    ], durableObjects: { LINKS: { className: "FixtureLinks", useSQLite: true } }, bindings: { OWNER_TOKEN: token } }],
  }))
  let worker = create()
  t.after(async () => { await worker.dispose(); await rm(root, { recursive: true, force: true }) })
  const call = async (path, input = {}, auth = token) => {
    const response = await worker.dispatchFetch("http://control/" + path, { method: "POST",
      headers: { Authorization: "Bearer " + auth, "Content-Type": "application/json" }, body: JSON.stringify(input) })
    return { status: response.status, data: JSON.parse(await response.text() || "null") }
  }
  const owner = (op, input = {}, auth = token) => call("owner/" + op, { ...pair, ...input }, auth)
  const read = (commentID, input = {}) => owner("readVisitorComment", { commentID, ...input })
  const existing = (id) => owner("commentExists", { id })
  const reopen = async () => { await worker.dispose(); worker = create(); await worker.ready }

  assert.equal((await call("fixture/seed", pair)).status, 200)
  await reopen()
  const initial = (await owner("list", { includeCommentState: true })).data.comments[0]
  assert.equal(initial.text, "Comment 1")
  assert.deepEqual(await read("1"), { status: 200, data: { status: "current", comment: initial } })
  assert.deepEqual(await call("fixture/receipts"), { status: 200, data: [] }, "legacy rows aren't backfilled")
  const markDone = (commentID) => owner("setVisitorCommentState", { commentID, expectedState: "open", state: "done" })
  assert.equal((await markDone("2")).status, 200)
  assert.equal((await call("fixture/mark")).status, 200)
  await reopen()

  assert.deepEqual((await call("fixture/receipts")).data, [2, 101, 103, 104].map(comment => ({
    comment, revision: 1, deleted: Number(comment !== 104), last_operation: null, last_fingerprint: null,
  })))
  assert.equal((await owner("readVisitorComment", { commentID: "2" }, "wrong")).status, 401)
  assert.deepEqual(await read("2"), { status: 200, data: { status: "deleted" } })
  for (const [id, fields] of [["2", { release: crypto.randomUUID() }], ["2", { publicationID: "art_other" }],
    ["2", { artifactID: "art_other" }], ["106", {}]]) {
    assert.equal((await read(id, fields)).data.status, "missing")
  }
  assert.equal((await read("02")).status, 400)

  const page = (await owner("list", { includeCommentState: true })).data
  assert.deepEqual(page.comments.map(({ id }) => +id), Array.from({ length: 102 }, (_, index) => index + 1).filter(id => id !== 2 && id !== 101))
  assert.equal(page.nextCursor, "102")
  const tail = (await owner("list", { after: page.nextCursor })).data
  assert.deepEqual(tail.comments.map(({ id }) => id), ["104", "105"])
  assert.equal(tail.nextCursor, undefined)
  assert.equal(tail.comments[0].state, undefined, "old list callers still omit state")
  assert.deepEqual((await read("104")).data, { status: "current", comment: { ...tail.comments[0], state: "open" } })
  assert.deepEqual((await existing("1")).data, { exists: true })
  assert.deepEqual((await existing("2")).data, { exists: false })
  assert.equal((await markDone("103")).status, 404)
  assert.equal((await markDone("104")).data.comment.state, "done")

  const bucket = "a".repeat(64)
  assert.deepEqual((await owner("claimAlert", { id: "2", bucket })).data, { claimed: false })
  assert.deepEqual((await owner("claimAlert", { id: "1", bucket })).data, { claimed: true })
  const feed = (await owner("feed", { includeCommentState: true })).data
  assert.deepEqual(feed.events.slice(0, 2).map(({ id }) => id), ["1", "2"], "creation IDs remain replayable")
  assert.equal(JSON.stringify(feed).includes("Comment 2"), false)
  assert.equal(feed.commentStateFeed.events.length, 2, "state hints survive deletion; rejected state changes don't emit one")
  assert.deepEqual((await owner("ackCommentStateFeed", { id: feed.commentStateFeed.events[1].id })).data, { after: "2" })
  assert.equal((await owner("feed")).data.after, "0", "hint checkpoint cannot advance creations")
  assert.deepEqual((await owner("ackFeed", { id: "2" })).data, { after: "2" }, "a tombstoned creation can still be acknowledged")
  assert.equal((await owner("feed")).data.events[0].id, "3")
})
