import assert from "node:assert/strict"
import { EventEmitter, on } from "node:events"
import { test } from "node:test"
import { setTimeout as delay } from "node:timers/promises"
import plugin from "./index.mjs"

const local = { directory: "/fixture/project" }
const keyOf = ({ directory, workspaceID }) => JSON.stringify([directory, workspaceID ?? null])

// Stock has a registration stack per location and calls its newest entry.
// Disposal removes just that entry. A captured hook can still emit via its registration.
function fixture() {
  const registry = new Map()
  const events = new EventEmitter()
  const asks = []
  let wake
  const call = async (location, ask, signal) => {
    const handler = registry.get(keyOf(location)).at(-1).seen
    return handler({ ask }, { signal })
  }
  return {
    call,
    events,
    async ask() {
      while (!asks.length) await new Promise((resolve) => { wake = resolve })
      return asks.shift()
    },
    async mount(location = local, { answerMs = 1000, emit } = {}) {
      let hook, dispose
      await plugin.setup({
        location,
        options: { newsOnly: false, answerMs },
        rpc: { async register(_, handlers) {
          const key = keyOf(location)
          registry.set(key, [...(registry.get(key) ?? []), handlers])
          dispose = () => registry.set(key, registry.get(key).filter((entry) => entry !== handlers))
          return { events: { async emit(_, event) {
            asks.push(event)
            wake?.()
            if (emit) await emit()
          } } }
        } },
        experimental: { push: { async hook(_, run) { hook = run } } },
        event: { async *subscribe() { for await (const [event] of on(events, "event")) yield event } },
      })
      return { dispose, async push(fields) {
        const event = { type: "turn", id: "ses-a", sessionID: "ses-a", time: 1234, data: {}, skip: false, ...fields }
        await hook(event)
        return event
      } }
    },
  }
}

test("the newest RPC copy answers a still-running native hook in the same location", { timeout: 2500 }, async () => {
  const w = fixture()
  const old = await w.mount()
  const original = old.push({ data: { idleMessageID: "idle-a", messageID: "message-a" } })
  const ask = await w.ask()
  old.dispose()
  await w.mount()
  assert.deepEqual(await w.call(local, ask.ask), { ok: true })
  assert.deepEqual(await original, {
    type: "turn", id: "ses-a", sessionID: "ses-a", time: 1234, data: { idleMessageID: "idle-a", messageID: "message-a" }, skip: true,
  })
})

test("an older captured hook can ask after replacement without leaking to another session or location", { timeout: 2500 }, async () => {
  const w = fixture()
  const old = await w.mount()
  const newCopy = await w.mount()
  old.dispose()
  const otherPath = { directory: "/fixture/other" }
  const otherWorkspace = { ...local, workspaceID: "workspace-b" }
  await w.mount(otherPath)
  await w.mount(otherWorkspace)
  const original = old.push({})
  const other = newCopy.push({ id: "ses-b", sessionID: "ses-b" })
  const [a, b] = [await w.ask(), await w.ask()]
  assert.equal(a.sessionID, "ses-a")
  assert.equal(b.sessionID, "ses-b")
  assert.notEqual(a.ask, b.ask)
  assert.deepEqual(await w.call(otherPath, a.ask), { ok: false })
  assert.deepEqual(await w.call(otherWorkspace, a.ask), { ok: false })
  assert.deepEqual(await w.call(local, "not-an-ask"), { ok: false })
  assert.deepEqual(await w.call(local, a.ask, AbortSignal.abort()), { ok: false })
  assert.deepEqual(await w.call(local, a.ask), { ok: true })
  assert.deepEqual(await w.call(local, a.ask), { ok: false }, "a token can be consumed only once")
  assert.equal((await original).skip, true)
  assert.deepEqual(await w.call(local, b.ask), { ok: true }, "answering A does not consume B")
  assert.equal((await other).skip, true)
})

test("expiry retires the nonce even if publishing the question is blocked", { timeout: 2500 }, async () => {
  const w = fixture()
  let release
  const parked = new Promise((resolve) => { release = resolve })
  const old = await w.mount(local, { answerMs: 15, emit: () => parked })
  const pending = old.push({})
  const ask = await w.ask()
  try {
    await delay(35)
    assert.deepEqual(await w.call(local, ask.ask), { ok: false })
  } finally { release() }
  assert.equal((await pending).skip, false)
})

test("a delayed timer does not extend the nonce deadline", { timeout: 2500 }, async () => {
  const w = fixture()
  const current = await w.mount(local, { answerMs: 10 })
  const pending = current.push({})
  const { ask } = await w.ask()
  // Keep the event loop from processing the timer, then present the late RPC.
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 25)
  assert.deepEqual(await w.call(local, ask), { ok: false })
  assert.equal((await pending).skip, false)
})

test("emit failure retires the nonce and fails open", { timeout: 2500 }, async () => {
  const w = fixture()
  const old = await w.mount(local, { emit: async () => { throw new Error("fixture emit failure") } })
  const pending = old.push({})
  const { ask } = await w.ask()
  old.dispose()
  await w.mount()
  assert.equal((await pending).skip, false)
  assert.deepEqual(await w.call(local, ask), { ok: false })
})

test("a cancelled form retires only its pending screen question", { timeout: 2500 }, async () => {
  const w = fixture()
  const old = await w.mount()
  const form = old.push({ type: "form", id: "form-1", data: { replySessionID: "child-a" } })
  const ask = await w.ask()
  assert.equal(ask.openID, "child-a")
  old.dispose()
  const active = await w.mount()
  const reply = active.push({})
  const other = await w.ask()
  w.events.emit("event", { type: "form.cancelled", data: { id: "form-1" } })
  assert.equal((await Promise.race([form, delay(80, { skip: "still pending" })])).skip, true)
  assert.deepEqual(await w.call(local, ask.ask), { ok: false })
  assert.deepEqual(await w.call(local, other.ask), { ok: true })
  assert.equal((await reply).skip, true)
})
