import test from "node:test"
import assert from "node:assert/strict"
import plugin from "./index.mjs"

test("a shared meter emits one invalidation, independent of open folders", async (t) => {
  const events = []
  async function open(directory) {
    const hooks = {}
    let api
    const dispose = await plugin.setup({
      location: { directory },
      session: { hook(name, handler, options) { if (options?.providerID === "openai") hooks[name] = handler } },
      integration: { connection: { active: async () => null }, list: async () => [] },
      provider: { list: async () => [] },
      storage: { get: async () => null },
      tool: { transform() {} },
      event: { async *subscribe() {} },
      rpc: Object.assign(() => ({}), {
        register: async (_, handlers) => {
          api = handlers
          return { events: { emit: async (name, data) => { events.push({ name, data, directory }) } } }
        },
      }),
    })
    t.after(dispose)
    return { dispose, api, report(percent) {
      hooks["experimental.ws.receive"]({ frame: JSON.stringify({
        type: "codex.rate_limits", rate_limits: { primary: { used_percent: percent, window_minutes: 10080, reset_at: 2100000000 } },
      }) })
    } }
  }
  const [first, second, third] = await Promise.all(["/first", "/second", "/third"].map(open))
  first.report(96)
  assert.equal(events.length, 1)
  assert.deepEqual(events[0].data, { provider: "openai", state: "near" })
  second.report(96)
  assert.equal(events.length, 1, "duplicate reading does not wake any client")
  first.dispose()
  second.report(100)
  assert.equal(events.length, 2)
  assert.notEqual(events[1].directory, "/first")
  assert.equal(events[1].name, "updated")
  assert.equal((await third.api.getLimits({ provider: "openai" })).reached, true)
  third.report(4)
  assert.equal(events.length, 3)
  assert.equal((await second.api.getLimits({ provider: "openai" })).reached, false)
})

test("ChatGPT pause checks share one forced read without weakening normal refresh limits", async (t) => {
  delete globalThis[Symbol.for("unbound.limits")]
  const { default: isolated } = await import("./index.mjs?fixture=openai")
  let api, calls = 0, percent = 100
  t.mock.method(globalThis, "fetch", async () => {
    calls++
    if (percent === null) throw new Error("offline")
    return { ok: true, json: async () => ({ rate_limit: { primary_window: { used_percent: percent, reset_at: 2100000000 } } }) }
  })
  const dispose = await isolated.setup({
    session: { hook() {} },
    integration: { connection: {
      active: async (id) => id === "openai" ? { method: "oauth" } : null,
      resolve: async () => ({ access: "fixture-only" }),
    }, list: async () => [] },
    provider: { list: async () => [] },
    storage: { get: async () => null },
    tool: { transform() {} },
    event: { async *subscribe() {} },
    rpc: Object.assign(() => ({}), {
      register: async (_, handlers) => {
        api = handlers
        return { events: { emit: async () => {} } }
      },
    }),
  })
  t.after(dispose)
  const read = (flags) => api.getLimits({ provider: "openai", ...flags })
  const prior = await read({ fresh: true })
  assert.equal(prior.reached, true)
  assert.equal(calls, 1)
  percent = null
  assert.deepEqual(await read({ force: true }), prior)
  assert.equal(calls, 2)
  percent = 5
  assert.deepEqual(await read({ fresh: true }), prior)
  assert.equal(calls, 2)
  const batch = await Promise.all(Array.from({ length: 10 }, () => read({ force: true })))
  assert.ok(batch.every((result) => result.reached === false))
  assert.equal(calls, 3)
  assert.equal((await api.getLimits({ provider: "meta", force: true })).reached, null)
  assert.equal(calls, 3, "a service without a usage endpoint cannot be probed")
})

test("getLimits reports an API credit balance so topping up ends a fallback credit hold", async (t) => {
  delete globalThis[Symbol.for("unbound.limits")]
  const { default: isolated } = await import("./index.mjs?fixture=credit-balance")
  let api, left = 0, reads = 0
  t.mock.method(globalThis, "fetch", async (url) => {
    assert.match(String(url), /api\.openuncensored\.com\/v1\/credits$/)
    reads++
    return { ok: true, json: async () => ({ data: { remaining_usd: String(left), currency: "USD" } }) }
  })
  const dispose = await isolated.setup({
    session: { hook() {} },
    integration: { connection: { active: async () => null }, list: async () => [] },
    provider: { list: async () => ({ data: [{ id: "openuncensored", name: "OpenUncensored", activation: "enabled",
      settings: { baseURL: "https://api.openuncensored.com/v1", apiKey: "fixture-key" } }] }) },
    storage: { get: async () => null },
    tool: { transform() {} },
    event: { async *subscribe() {} },
    rpc: Object.assign(() => ({}), {
      register: async (_, handlers) => {
        api = handlers
        return { events: { emit: async () => {} } }
      },
    }),
  })
  t.after(dispose)
  const read = (flags) => api.getLimits({ provider: "openuncensored", model: "kimi-k3.1-pro-uncensored", ...flags })
  const empty = await read({ fresh: true })
  assert.equal(reads, 1)
  assert.equal(empty.reached, true)
  assert.equal(empty.credits.left, 0)
  assert.ok(empty.checkedAt)
  left = 8.42
  const topped = await read({ fresh: true })
  assert.equal(reads, 2)
  assert.equal(topped.reached, false)
  assert.equal(topped.credits.left, 8.42)
  assert.ok(topped.checkedAt > empty.checkedAt)
  assert.equal(topped.hasCredits, null)
})
