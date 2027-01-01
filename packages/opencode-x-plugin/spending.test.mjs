import assert from "node:assert/strict"
import test from "node:test"
import { charges, ledger, LimitReached } from "./spending.mjs"
import { caughtUp, idAt, timeOf } from "./x.mjs"

const start = Date.UTC(2026, 11, 30, 12)
function make(saved) {
  const clock = { now: start }
  const kept = {}
  return { clock, kept, book: ledger(saved, async (state) => { kept.state = state }, () => clock.now) }
}
const post = (id) => ({ id, cost: 5 })

test("counts a post once each UTC day", async () => {
  const { book, clock } = make()
  await book.hold("a", 50, 1000); await book.settle("a", [post("1"), post("2")])
  await book.hold("b", 50, 1000); await book.settle("b", [post("2"), post("3")])
  assert.equal(book.spent(), 15)
  clock.now += 24 * 3_600_000
  await book.hold("c", 50, 1000); await book.settle("c", [post("3")])
  assert.equal(book.spent(), 20)
})

test("never starts a call that could pass the limit, also when calls run together", async () => {
  const { book } = make()
  await book.hold("a", 60, 100)
  await assert.rejects(book.hold("b", 60, 100), LimitReached)
  await book.settle("a", [post("1")])
  await book.hold("b", 60, 100)
})

test("says since when, and starts again next month", async () => {
  const { book, clock, kept } = make({ month: "2026-12", spent: 100, day: "2026-12-30", seen: [] })
  await assert.rejects(book.hold("a", 5, 100), (error) => error.since === new Date(start).toISOString())
  clock.now += 3_600_000
  await assert.rejects(book.hold("a", 5, 100), (error) => error.since === new Date(start).toISOString())
  assert.equal(kept.state.reached, new Date(start).toISOString())
  clock.now += 2 * 24 * 3_600_000
  await book.hold("a", 5, 100)
  assert.equal(book.spent(), 0)
})

test("an answer it can't read costs all that was set aside", async () => {
  const { book } = make()
  await book.hold("a", 60, 100); await book.settle("a", undefined)
  assert.equal(book.spent(), 60)
})

test("a call that never came back lets go of its money", async () => {
  const { book, clock } = make()
  await book.hold("a", 100, 100)
  clock.now += 11 * 60_000
  await book.hold("b", 100, 100)
})

test("prices what X returned", () => {
  const cost = (reply) => charges(reply).reduce((sum, item) => sum + item.cost, 0)
  assert.equal(cost({ data: [{ id: "1", text: "a" }, { id: "2", text: "b" }], includes: { users: [{ id: "9", username: "x" }] } }), 20)
  assert.equal(cost({ data: { id: "9", username: "x" } }), 10)
  assert.equal(cost({ data: [{ trend_name: "a" }, { trend_name: "b" }] }), 10)
  assert.equal(cost({ meta: { result_count: 0 } }), 0)
})

test("an ID can stand for a moment", () => {
  assert.equal(timeOf(idAt(start)), start)
  assert.equal(caughtUp(start, idAt(start)), idAt(start))
  assert.equal(caughtUp(start, "5"), idAt(start - 600_000))
})

test("a restart in the middle of a call keeps what was set aside", async () => {
  const { book, kept } = make()
  await book.hold("a", 60, 100)
  await assert.rejects(make(kept.state).book.hold("b", 60, 100), LimitReached)
  await book.settle("a", [post("1")])
  assert.equal(kept.state.spent, 5)
})
