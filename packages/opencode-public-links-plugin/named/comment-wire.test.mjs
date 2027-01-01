import assert from "node:assert/strict"
import { test } from "node:test"
import * as feedback from "./comment-wire.mjs"

const generation = "1cae00f3-b742-44ac-bb97-0f22e6116911"
const release = "42c1cbf4-9950-45bb-ac49-ca60c82a65ff"
const raw = { id: "17", generation, email: "verified@example.org", at: 1700000000000, message: "<p>Visitor wrote this</p>",
  release, entry: "index.html", anchor: { x: 0.25, y: 0.3, width: 390, height: 844, label: "Intro" }, state: "open" }

test("named comments use the public shape with a verified email, exact pin and known release state", () => {
  assert.deepEqual(feedback.publicComment(raw, { sourceVersion: 2 }), {
    id: "17", publicationID: generation, author: "verified@example.org", verifiedEmail: "verified@example.org",
    text: "<p>Visitor wrote this</p>", createdAt: "2023-11-14T22:13:20.000Z", release,
    entry: "index.html", anchor: raw.anchor, state: "open", version: 2,
  })
  assert.equal(feedback.publicComment({ ...raw, state: "done" }).state, "done")
  assert.equal(feedback.publicComment({ ...raw, version: 99 }).version, undefined)
})

test("cannot accidentally display an unverified identity or invent a location from malformed metadata", () => {
  for (const row of [
    { ...raw, email: "Typed name only" }, { ...raw, anchor: { x: -1, y: 0.1, width: 1, height: 1 } },
    { ...raw, state: "pending" }, { ...raw, generation: "" }, { ...raw, at: 8.65e15 },
  ]) assert.throws(() => feedback.publicComment(row), /verify/i)
  const whole = feedback.publicComment({ ...raw, anchor: undefined })
  assert.equal(whole.anchor, undefined)
})

test("precise anchors survive the public shape and partial groups are refused", () => {
  const precise = { x: 0.25, y: 0.3, width: 390, height: 844, label: "Intro",
    path: "1/0/2:button", dx: 0.25, dy: 0.5, signature: "467c63afad7a5783" }
  assert.deepEqual(feedback.publicComment({ ...raw, anchor: precise }).anchor, precise)
  const base = { x: 0.25, y: 0.3, width: 390, height: 844 }
  for (const partial of [
    { ...base, path: "1/0:button" }, { ...base, dx: 0.25 }, { ...base, dy: 0.5 }, { ...base, signature: "button" },
    { ...precise, dx: 1.5 }, { ...precise, dy: -0.1 }, { ...precise, path: "bad path" }, { ...precise, signature: "" },
    { ...precise, signature: "x".repeat(161) },
  ]) assert.throws(() => feedback.publicComment({ ...raw, anchor: partial }), /verify/i)
})