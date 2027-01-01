import assert from "node:assert/strict"
import test from "node:test"
import { OFFERS_MS, offersIn } from "./offers.mjs"

const NOW = 1_800_000_000_000
const says = (text, ago = 60_000) => ({ type: "assistant", content: [{ type: "text", text }], time: { completed: NOW - ago } })
const owner = (text, metadata) => ({ type: "user", text, metadata })

test("an offer is listed with what the owner answered", () => {
  assert.deepEqual(offersIn([owner("Fix the login page"), says("It's fixed. Want me to add the notes to the guides?"), owner("No, leave it"), says("Okay.")], NOW),
    [{ offer: "It's fixed. Want me to add the notes to the guides?", answer: "No, leave it" }])
  assert.deepEqual(offersIn([says("Done. If you’d like, I can also tidy the tests.")], NOW), [{ offer: "Done. If you’d like, I can also tidy the tests." }])
})

test("plain results, old offers and messages from other agents don't count", () => {
  assert.deepEqual(offersIn([owner("Fix it"), says("It's fixed.")], NOW), [])
  assert.deepEqual(offersIn([says("Shall I book it?", OFFERS_MS + 1)], NOW), [])
  const [only] = offersIn([says("Shall I book it?"), owner("The build is done", { "unbound.from": { kind: "agent" } })], NOW)
  assert.equal(only.answer, undefined)
})

test("only the last offers are kept, and long texts are cut", () => {
  const many = Array.from({ length: 5 }, (_, n) => [says(`${"x ".repeat(400)}Shall I do step ${n}?`), owner("yes ".repeat(200))]).flat()
  const found = offersIn(many, NOW)
  assert.deepEqual(found.map((item) => item.offer.at(-2)), ["2", "3", "4"])
  assert.ok(found.every((item) => item.offer.length <= 400 && item.answer.length <= 200))
})
