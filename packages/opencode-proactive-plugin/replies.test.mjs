import assert from "node:assert/strict"
import test from "node:test"
import { offersIn } from "./offers.mjs"
import { lastReply, stillStands, visible } from "./replies.mjs"
import { inspect, LIMITS } from "./watch.mjs"

const HOUR = 3_600_000, NOW = Date.UTC(2026, 11, 28, 18)
const at = (hours) => NOW - hours * HOUR
const user = (hours, text = "Plan the trip", metadata) => ({ id: `u${hours}`, type: "user", text, metadata, time: { created: at(hours) } })
const report = (hours) => ({ id: `n${hours}`, type: "synthetic", text: "A worker finished", metadata: { source: "worker" }, time: { created: at(hours) } })
const says = (hours, ...parts) => ({ id: `a${hours}`, type: "assistant", time: { created: at(hours) - 9, completed: at(hours) - 1 }, content: parts.map((part) => typeof part === "string" ? { type: "text", text: part } : part) })
const idle = (hours) => ({ id: `i${hours}`, type: "idle", outcome: "succeeded", time: { created: at(hours) } })
const TOOL = { type: "tool", name: "read", state: { status: "completed", input: {} } }
const QUIET = "<quiet>The hotel list is in, two parts are still running.</quiet>"
const ASK = "Should I book the train?"
const asked = [user(5), says(4, ASK), idle(4)]
const hidden = (hours, ...before) => [report(hours + 0.1), ...before, says(hours, QUIET), idle(hours)]
const look = (messages, time = {}) => inspect({ id: "s", title: "Trip", time: { busy: at(1.1), idle: at(1), viewed: at(5), ...time } }, { messages, requests: [] }, NOW)

test("hidden lines are taken out, also half written ones", () => {
  assert.equal(visible(`Done.\n${QUIET}`), "Done.")
  assert.equal(visible("<quiet>Still being wri"), "")
  assert.equal(visible("A quiet day."), "A quiet day.")
})

test("the last visible reply stands behind any number of hidden turns", () => {
  const messages = [...asked, ...hidden(2), ...hidden(1, says(1.05, "Let me read the report.", TOOL))]
  assert.deepEqual(lastReply(messages, at(1)), { id: "a4", text: ASK, at: at(4), quiet: true, answered: false })
  assert.deepEqual(lastReply(asked, at(4)), { id: "a4", text: ASK, at: at(4), quiet: false, answered: false })
  assert.equal(lastReply([...asked, says(1, "Reading it now.", TOOL, QUIET), idle(1)], at(1)).text, ASK) // one message for a whole turn
  assert.equal(lastReply(hidden(1), at(1)).text, "")
  // An answer to the owner within a turn that then ends with a hidden line was seen.
  assert.equal(lastReply([...asked, user(1.2), says(1.1, "The train leaves at nine."), says(1, QUIET), idle(1)], at(1)).text, "The train leaves at nine.")
})

test("a question is found under its own time, whatever hidden turns follow", () => {
  const before = look(asked, { busy: at(5), idle: at(4) }), after = look([...asked, ...hidden(2), ...hidden(1)])
  assert.equal(after.type, "unseen")
  assert.equal(after.key, before.key)
  assert.equal(after.since, at(4))
  assert.equal(look([...asked, ...hidden(1)], { viewed: at(3) }), null, "seen")
  assert.equal(look([...asked, user(2, "Yes"), ...hidden(1)]), null, "answered")
  assert.equal(look([...asked, user(2, "Report", { "unbound.from": "other" }), ...hidden(1)]).type, "unseen", "another agent's message is no answer")
})

test("a hidden line starts no guess, but a broken promise behind it still counts", () => {
  assert.equal(look([user(5), says(4, "The hotel list is ready."), idle(4), ...hidden(1)]), null)
  assert.equal(look([user(5), says(4, "I'll report when all parts are in."), idle(4), ...hidden(1)]).type, "unfinished")
  assert.ok(LIMITS.promised < HOUR)
})

test("a remembered question stands until a visible reply or an answer", () => {
  assert.equal(stillStands([...asked, ...hidden(1)], at(4)), true)
  assert.equal(stillStands([...asked, report(1), says(0.9, "It is all")], at(4)), true, "still being written")
  assert.equal(stillStands([...asked, report(1), says(0.9, "It is all booked."), idle(0.9)], at(4)), false)
  assert.equal(stillStands([...asked, user(1, "Yes")], at(4)), false)
})

test("an offer stays the last one, and a hidden line never becomes one", () => {
  const offer = "The list is ready. Want me to book it?"
  assert.deepEqual(offersIn([user(5), says(4, offer), idle(4), ...hidden(1, says(1.05, "Let me read the report.", TOOL))], NOW), [{ offer }])
  const newer = "The train is sold out. Want me to book the bus instead?"
  assert.deepEqual(offersIn([user(5), says(4, offer), idle(4), ...hidden(1, says(1.05, newer))], NOW), [{ offer: newer }])
  assert.deepEqual(offersIn([user(5), says(4, "<quiet>Want me to book it?</quiet>"), idle(4)], NOW), [])
})
