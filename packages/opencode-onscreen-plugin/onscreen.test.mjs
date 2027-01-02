import assert from "node:assert/strict"
import { EventEmitter, on } from "node:events"
import test from "node:test"
import plugin from "./index.mjs"

/** Sends one alert. `asked(round, seen, answer)` runs each time the apps are asked if the conversation is on screen. */
async function skipped(type, asked, options, id = "a") {
  const events = new EventEmitter()
  let send, handlers, round = 0
  await plugin.setup({
    options: { answerMs: 40, recheckMs: 20, holdMs: 90, ...options },
    rpc: { register: async (_, given) => {
      handlers = given
      return { events: { emit: async (_, { ask, type }) => asked(++round, () => handlers.seen({ ask }), () => events.emit("event", { data: { requestID: "a" } }), type) } }
    } },
    experimental: { push: { hook: async (_, run) => { send = run } } },
    event: { async *subscribe() { for await (const [event] of on(events, "event")) yield event } },
  })
  const event = { id, type, sessionID: "ses" }
  await send(event)
  return event.skip === true
}

test("an answer skips the alert, whenever it comes", async () => {
  assert.equal(await skipped("permission", (_, seen, answer) => { answer(); seen() }), true, "on screen, while asking")
  assert.equal(await skipped("form", (_, seen, answer) => answer()), true, "not on screen, while asking")
  assert.equal(await skipped("form", (round, seen, answer) => { if (round === 2) answer(); seen() }), true, "while asking again")
  assert.equal(await skipped("form", (round, seen, answer) => { round === 2 ? answer() : seen() }), true, "just after leaving")
  assert.equal(await skipped("permission", (_, seen, answer) => { seen(); setTimeout(answer, 10) }, { recheckMs: 60_000, holdMs: 60_000 }), true, "while waiting")
})

test("without an answer, a question alerts and a reply on screen doesn't", async () => {
  assert.equal(await skipped("permission", () => {}), false)
  assert.equal(await skipped("permission", (_, seen) => seen()), false)
  assert.equal(await skipped("turn", (_, seen) => seen()), true)
  assert.equal(await skipped("turn", () => {}), false)
})

test("a catch-up after quiet hours isn't sent for a conversation on screen, other plugin alerts are", async () => {
  // Like the apps, which answer for a reply but never for a plugin's own alert.
  const app = (_, seen, answer, type) => { if (type === "turn") seen() }
  assert.equal(await skipped("plugin", app, {}, "unbound.proactive.quiet-summary:chat:ses"), true)
  assert.equal(await skipped("plugin", () => {}, {}, "unbound.proactive.quiet-summary:chat:ses"), false)
  assert.equal(await skipped("plugin", app, {}, "unbound.proactive.quiet-summary:plugin:ses"), false)
  assert.equal(await skipped("plugin", app, {}, "unbound.limits:ses"), false)
})

test("plugin cleanup ends its event subscription", async () => {
  let signal
  const stop = await plugin.setup({
    options: {},
    rpc: { register: async () => ({ events: { emit: async () => {} } }) },
    experimental: { push: { hook: async () => {} } },
    event: { async *subscribe({ signal: given } = {}) { signal = given } },
  })
  assert.equal(signal?.aborted, false)
  await stop()
  assert.equal(signal?.aborted, true)
})
