import assert from "node:assert/strict"
import test from "node:test"
import { parseGuestCommentWrite, guestCommentProof, sameDigest } from "./guest-comment-write.mjs"

const operationID = "11111111-1111-4111-8111-111111111111"
const release = "22222222-2222-4222-8222-222222222222"
const receipt = "01".repeat(32)
const anchorOf = value => value === undefined ? undefined : value === "malformed" ? null : { x: value.x, y: value.y }
const parse = (value, named = false) => parseGuestCommentWrite(value, { anchorOf, named })
const created = { operation: "create", operationID, receipt, release, text: "   Only this text  " }

test("guest writes have explicit operation shapes; legacy and malformed bodies cannot enable them", () => {
  assert.deepEqual(parse(created), { ...created, text: "Only this text" })
  assert.equal(parse({ ...created, idempotencyKey: operationID }), null)
  assert.equal(parse({ ...created, receipt: "01".repeat(31) }), null)
  assert.equal(parse({ ...created, receipt: "GG".repeat(32) }), null)
  assert.equal(parse({ ...created, text: "x".repeat(2001) }), null)
  assert.equal(parse({ ...created, text: "\ud800" }), null)
  assert.equal(parse({ ...created, anchor: "malformed" }), null)
  assert.equal(parse({ ...created, scope: release }), null)
  assert.equal(parse(created, true), null)
  assert.equal(parse({ ...created, scope: release }, true).scope, release)

  const edit = { ...created, operation: "edit", commentID: "42", expectedRevision: 1 }
  assert.equal(parse(edit).commentID, "42")
  assert.equal(parse({ ...edit, commentID: "042" }), null)
  assert.equal(parse({ ...edit, expectedRevision: 0 }), null)
  assert.equal(parse({ ...edit, anchor: { x: .3, y: .4 } }), null)
  const removed = { operation: "delete", operationID, receipt, release, commentID: "42", expectedRevision: 2 }
  assert.deepEqual(parse(removed), removed)
  assert.equal(parse({ ...removed, text: "" }), null)
})

test("fingerprints bind the normalized mutation but do not expose or embed the author receipt", async () => {
  const first = await guestCommentProof(parse({ ...created, anchor: { x: .2, y: .4 } }))
  const replay = await guestCommentProof(parse({ ...created, text: "Only this text", anchor: { y: .4, x: .2 } }))
  assert.deepEqual(first, replay)
  const otherReceipt = await guestCommentProof(parse({ ...created, anchor: { x: .2, y: .4 }, receipt: "ab".repeat(32) }))
  assert.match(first.receiptHash, /^[a-f0-9]{64}$/)
  assert.match(first.fingerprint, /^[a-f0-9]{64}$/)
  assert.notEqual(first.receiptHash, receipt)
  assert.notEqual(first.receiptHash, otherReceipt.receiptHash)
  assert.equal(first.fingerprint, otherReceipt.fingerprint)
  const edit = { ...created, operation: "edit", commentID: "42", expectedRevision: 1 }
  const editProof = await guestCommentProof(parse(edit))
  assert.notEqual(editProof.fingerprint, first.fingerprint)
  assert.notEqual((await guestCommentProof(parse({ ...edit, expectedRevision: 2 }))).fingerprint, editProof.fingerprint)
})
test("fixed-size digest comparison accepts only equal 64-character digests", () => {
  const digest = "a1".repeat(32)
  assert.equal(sameDigest(digest, digest), true)
  assert.equal(sameDigest(digest, "a1".repeat(31) + "a2"), false)
  assert.equal(sameDigest("b2" + digest.slice(2), "c3" + digest.slice(2)), false)
  assert.equal(sameDigest(digest.slice(0, 63), digest), false)
  assert.equal(sameDigest(digest, null), false)
  assert.equal(sameDigest(undefined, digest), false)
})
