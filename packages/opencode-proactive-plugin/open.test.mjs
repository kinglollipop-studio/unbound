import assert from "node:assert/strict"
import test from "node:test"
import { describe, forBrief, merge, questionIn, REMIND, reminder, told } from "./open.mjs"

const HOUR = 3_600_000, DAY = 24 * HOUR, T = Date.parse("2026-12-25T14:00:00Z")
const card = (id, more = {}) => ({ id, sessionID: `s-${id}`, rootID: `r-${id}`, chat: `Chat ${id}`, what: "Which account?", since: T, first: 3 * HOUR, done: 0, ...more })
/** Every hour for ten days, as the watch would. Returns the hours in which a reminder went out. */
const run = (state, hours = 240) => {
  const sent = []
  for (let hour = 0; hour <= hours; hour++) {
    const now = T + hour * HOUR, note = reminder(state, now, REMIND)
    if (note) { sent.push([hour, note.ids.length]); state = told(state, note.ids, now, REMIND) }
  }
  return sent
}

test("one question is reminded with longer gaps, then left alone", () => {
  assert.deepEqual(run({ items: [card("a")] }), [[3, 1], [24, 1], [72, 1], [168, 1]])
})

test("several questions share one reminder, and a new one isn't reminded again right after", () => {
  const items = [card("a"), card("b", { since: T + 2 * HOUR })]
  const note = reminder({ items }, T + 3 * HOUR, REMIND)
  assert.equal(note.title, "2 things still need you")
  assert.equal(note.body, "Chat a: Which account?\nChat b: Which account?")
  assert.equal(note.sessionID, "r-a")
  assert.deepEqual(run({ items }).slice(0, 2), [[3, 2], [24, 2]])
})

test("two reminders are never closer than the gap", () => {
  const sent = run({ items: [card("a"), card("b", { since: T + 4 * HOUR, first: HOUR / 3 })] })
  for (let i = 1; i < sent.length; i++) assert.ok(sent[i][0] - sent[i - 1][0] >= 3)
})

test("the morning brief stands in for the next day's reminder, but not for a question that is minutes old", () => {
  const at8 = T + 20 * HOUR
  const old = told({ items: [card("a")] }, ["a"], at8, REMIND, true)
  assert.deepEqual(run(old).map(([hour]) => hour), [72, 168])
  const fresh = { items: [card("a", { since: at8 - 60_000 })] }
  assert.equal(told(fresh, ["a"], at8, REMIND, true).items[0].done, 0)
  const brief = forBrief({ items: [card("a"), card("b", { done: 2 }), card("c", { task: "Deploy" })] }, at8)
  assert.deepEqual(brief.new.map((item) => item.key), ["open:a", "open:c"])
  assert.equal(brief.older, 1)
  assert.equal(brief.new[0].hours, 20)
  assert.equal(forBrief({ items: [] }, at8), null)
})

test("an answered question is gone, and a restart keeps the age of one that is asked again", () => {
  const items = [card("a", { boot: 1, done: 2 }), card("b", { boot: 1 })]
  assert.deepEqual(merge(items, [card("a")], 1).map(({ id, done }) => [id, done]), [["a", 2]])
  const again = card("a2", { sessionID: "s-a", since: T + DAY })
  assert.deepEqual(merge(items, [again], 2).map(({ id, done, since }) => [id, done, since]), [["a2", 2, T]])
  assert.equal(merge(items, [again], 1)[0].done, 0, "the same question asked anew without a restart is new")
})

test("what the coordinator plugin is about to tell waits", () => {
  assert.equal(reminder({ items: [card("a")] }, T + 4 * HOUR, REMIND, new Set(["a"])), null)
})

test("requests and replies are described in a few words", () => {
  assert.equal(describe({ action: "bash", resources: ["npm publish"] }), "approval for bash: npm publish")
  assert.equal(describe({ title: "Pick", fields: [{ key: "x", title: "Which\ncolor?" }] }), "Which color?")
  assert.equal(questionIn("I checked both. The first is cheaper.\n\n**Should I book it?**"), "Should I book it?")
  assert.equal(questionIn("Let me know which one."), "Let me know which one.")
})
