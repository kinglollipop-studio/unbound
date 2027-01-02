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

const wait = async (test) => {
  for (let i = 0; i < 100; i++) {
    if (await test()) return true
    await new Promise((resolve) => setTimeout(resolve, 5))
  }
  return false
}

test("a credit wallet is only shown: getLimits never reports it as reached and no-hold calls do not read it", async (t) => {
  delete globalThis[Symbol.for("unbound.limits")]
  const { default: isolated } = await import("./index.mjs?fixture=credit-wallet-only")
  let api, left = 0, reads = 0, providerLists = 0
  t.mock.method(globalThis, "fetch", async (url) => {
    assert.match(String(url), /api\.openuncensored\.com\/v1\/credits$/)
    reads++
    return { ok: true, json: async () => ({ data: { remaining_usd: String(left), currency: "USD" } }) }
  })
  const dispose = await isolated.setup({
    session: { hook() {} },
    integration: { connection: { active: async () => null }, list: async () => [] },
    provider: { list: async () => { providerLists++; return { data: [{ id: "openuncensored", name: "OpenUncensored", activation: "enabled",
      settings: { baseURL: "https://api.openuncensored.com/v1", apiKey: "fixture-key" } }] } } },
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
  // Let the initial background tick settle, then a no-hold getLimits must not touch balances at all.
  await wait(async () => reads > 0)
  const beforeLists = providerLists
  const plain = await read({})
  await new Promise((resolve) => setTimeout(resolve, 10))
  assert.equal(providerLists, beforeLists, "a request without a hold never read balances")
  assert.equal(plain.reached, null)
  assert.equal(plain.credits, undefined)
  // With a hold, the first call returns what is known immediately and refreshes in the background.
  const first = await read({ balance: true, fresh: true })
  assert.notEqual(first.reached, true)
  assert.equal(await wait(async () => (await read({ balance: true })).credits !== undefined), true)
  let empty = await read({ balance: true })
  assert.equal(empty.reached, false, "an empty wallet is never reached/blocking")
  assert.equal(empty.credits.left, 0)
  assert.equal(empty.hasCredits, null)
  const emptyAt = empty.checkedAt
  await new Promise((resolve) => setTimeout(resolve, 2))
  // A refill refreshes in the background and is visible on the next read.
  left = 8.42
  const refreshed = await read({ balance: true, fresh: true })
  assert.notEqual(refreshed.reached, true)
  assert.equal(await wait(async () => (await read({ balance: true })).credits?.left === 8.42), true)
  const topped = await read({ balance: true })
  assert.equal(topped.reached, false)
  assert.equal(topped.credits.left, 8.42)
  assert.ok(topped.checkedAt > emptyAt)
})

test("a slow balance check for one provider never delays a request for another", async (t) => {
  delete globalThis[Symbol.for("unbound.limits")]
  const { default: isolated } = await import("./index.mjs?fixture=slow-other-wallet")
  let api, slowStarted = 0
  let release
  t.mock.method(globalThis, "fetch", async (url) => {
    const target = String(url)
    if (target.includes("slow.example")) {
      slowStarted++
      await new Promise((resolve) => { release = resolve })
      return { ok: true, json: async () => ({ data: { remaining_usd: "1", currency: "USD" } }) }
    }
    return { ok: true, json: async () => ({ data: { remaining_usd: "5", currency: "USD" } }) }
  })
  const dispose = await isolated.setup({
    session: { hook() {} },
    integration: { connection: { active: async () => null }, list: async () => [] },
    provider: { list: async () => ({ data: [
      { id: "slow", name: "Slow", activation: "enabled", settings: { baseURL: "https://slow.example/v1", apiKey: "slow-key" } },
      { id: "fast", name: "Fast", activation: "enabled", settings: { baseURL: "https://fast.example/v1", apiKey: "fast-key" } },
    ] }) },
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
  t.after(() => { release?.(); dispose() })
  // Warm the slow provider so its balance check is in flight, then ask for the other provider.
  const warm = api.getLimits({ provider: "slow", model: "m", balance: true, fresh: true })
  assert.equal(await wait(async () => slowStarted > 0), true)
  await Promise.race([warm, new Promise((resolve) => setTimeout(resolve, 150))])
  const fast = await Promise.race([
    api.getLimits({ provider: "fast", model: "m", balance: true, fresh: true }),
    new Promise((resolve) => setTimeout(() => resolve({ timeout: true }), 150)),
  ])
  assert.notEqual(fast.timeout, true, "the slow provider's balance check delayed another provider")
  assert.notEqual(fast.reached, true)
})

test("a flat plan's wallet never becomes a reached limit", async (t) => {
  delete globalThis[Symbol.for("unbound.limits")]
  const { default: isolated } = await import("./index.mjs?fixture=flat-wallet")
  let api
  t.mock.method(globalThis, "fetch", async (url) => {
    const path = new URL(String(url)).pathname
    if (path === "/api/cli/limits") return { ok: true, json: async () => ({ data: { plan: "Plus" } }) }
    return { ok: true, json: async () => ({ data: { balanceUusd: 0, planCovered: false } }) }
  })
  const dispose = await isolated.setup({
    session: { hook() {} },
    integration: { connection: { active: async () => null }, list: async () => [] },
    provider: { list: async () => ({ data: [{ id: "openscale-plan", name: "OpenScale", activation: "enabled",
      settings: { baseURL: "https://api.openscale.so/v1", apiKey: "sk-openscale-plan-fixture" } }] }) },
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
  const flat = await api.getLimits({ provider: "openscale-plan", model: "deepseek/deepseek-v4.1-flash", balance: true, fresh: true })
  assert.notEqual(flat.reached, true, "a flat plan wallet never blocks")
  assert.equal(flat.credits, undefined, "a flat plan wallet is not a credit balance")
})
