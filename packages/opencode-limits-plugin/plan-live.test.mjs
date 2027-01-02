import assert from "node:assert/strict"
import test from "node:test"

const ID = "unbound.limits"
const NOW = Date.UTC(2027, 0, 1, 15, 0) // 10:00 in New York
const ZONE = "America/New_York"

function fixture(providers, { onSave, report = null, options = {} } = {}) {
  let api
  let deliver = null
  const inbox = []
  const hooks = new Map()
  let readyResolve
  let reads = 0
  const ready = new Promise((resolve) => { readyResolve = resolve })
  const abort = Symbol("abort")
  return {
    ready,
    reads: () => reads,
    eventHooks: () => hooks,
    emit(event) {
      if (deliver) {
        const send = deliver
        deliver = null
        send(event)
      } else inbox.push(event)
    },
    async hook(name, event) {
      for (const callback of hooks.get(name) ?? []) await callback(event)
    },
    ctx: {
      options,
      app: { version: "2.7.0" },
      location: { directory: "/fixture" },
      session: {
        hook(name, callback, options) {
          if (!hooks.has(name)) hooks.set(name, [])
          hooks.get(name).push(callback)
          return Promise.resolve()
        },
        list: async () => [],
        context: async () => { reads += 1; return [] },
      },
      integration: { connection: { active: async () => null }, list: async () => [] },
      provider: { list: async () => providers, get: async () => ({ data: { settings: {} } }) },
      agent: { list: async () => [] },
      model: { list: async () => [], default: async () => null },
      storage: { get: async () => null, set: async (key, value) => { onSave?.(key, value) } },
      tool: { transform() {} },
      event: {
        async *subscribe({ signal }) {
          const stopped = new Promise((resolve) => signal.addEventListener("abort", () => resolve(abort), { once: true }))
          readyResolve()
          while (!signal.aborted) {
            if (inbox.length) { yield inbox.shift(); continue }
            const next = await Promise.race([new Promise((resolve) => { deliver = resolve }), stopped])
            if (next === abort) return
            yield next
          }
        },
      },
      rpc: Object.assign(() => ({
        getBackground: async () => ({ settings: { timeZone: ZONE } }),
        getPauses: async () => ({ pauses: [] }),
        getUsage: async () => report,
      }), {
        register: async (_, handlers) => {
          api = handlers
          return { events: { emit: async () => {} } }
        },
      }),
    },
    api: () => api,
  }
}

function openScaleFetch({ tiers = { "sk-openscale-plan-fixture": "Crew", "sk-openscale-plan-fixture-2": "Crew" }, wallets = {}, extra } = {}) {
  return async (url, init = {}) => {
    if (extra) {
      const reply = await extra(url, init)
      if (reply) return reply
    }
    const parsed = new URL(String(url))
    const key = String(init?.headers?.authorization ?? "").replace(/^Bearer /, "")
    if (parsed.hostname === "api.openscale.so" && parsed.pathname === "/api/cli/balance") {
      const micro = wallets[key]
      return micro === undefined ? { ok: false, status: 401, json: async () => ({}) }
        : { ok: true, json: async () => ({ balanceUusd: micro, spent24hUusd: 0, planCovered: false }) }
    }
    if (parsed.hostname === "api.openscale.so" && parsed.pathname === "/api/cli/limits") {
      const plan = tiers[key]
      return { ok: true, json: async () => (plan ? { plan } : {}) }
    }
    return { ok: false, status: 404, json: async () => ({}) }
  }
}

const flush = async () => {
  for (let i = 0; i < 40; i++) await new Promise((resolve) => setImmediate(resolve))
}

const waitFor = async (condition, attempts = 200) => {
  for (let i = 0; i < attempts; i++) {
    if (await condition()) return true
    await new Promise((resolve) => setTimeout(resolve, 10))
  }
  return false
}

test("flat plans report live waiting, answering and the day's peak without reading conversations", async (t) => {
  delete globalThis[Symbol.for(ID)]
  t.after(() => delete globalThis[Symbol.for(ID)])
  t.mock.timers.enable({ apis: ["setInterval", "Date"], now: NOW })
  t.mock.method(globalThis, "fetch", openScaleFetch())

  const saved = []
  const providers = [
    { id: "openscale-plan", name: "OpenScale Unlimited", settings: { apiKey: "sk-openscale-plan-fixture", baseURL: "https://api.openscale.so/v1" } },
    { id: "openscale-plan-2", name: "OpenScale 2", settings: { apiKey: "sk-openscale-plan-fixture-2", baseURL: "https://api.openscale.so/v1" } },
  ]
  const report = {
    models: [{ providerID: "openscale-plan", modelID: "m", priced: true }, { providerID: "openscale-plan-2", modelID: "m", priced: true }],
    days: [],
  }
  const harness = fixture(providers, {
    report,
    onSave: (key, value) => { if (key === ID + ".live") saved.push(structuredClone(value)) },
  })
  const { default: plugin } = await import("./index.mjs?plan-live=" + Date.now())
  const dispose = await plugin.setup(harness.ctx)
  t.after(dispose)
  await harness.ready
  await flush()
  assert.ok(harness.eventHooks().has("model.request"), "the plugin must observe request starts")

  const initial = await harness.api().listLimits({ timeZone: ZONE })
  const initialRows = Object.fromEntries(initial.balances.map((row) => [row.provider, row]))
  assert.deepEqual(initialRows["openscale-plan"].usage.live, {
    limit: 16, answering: 0, waiting: 0, peak: 0, peakSince: NOW,
  })
  assert.equal(initialRows["openscale-plan"].usage.today.answers, 0, "existing usage fields are kept")
  assert.equal(initialRows["openscale-plan-2"].usage.live.peak, 0)

  // Two requests wait for their first word, then both answer at once.
  await harness.hook("model.request", { sessionID: "s1", agent: "build", kind: "primary", model: { providerID: "openscale-plan", id: "m" } })
  await harness.hook("model.request", { sessionID: "s2", agent: "build", kind: "primary", model: { providerID: "openscale-plan", id: "m" } })
  // Non-primary requests (titles) do not use one of the sixteen agent slots.
  await harness.hook("model.request", { sessionID: "s3", agent: "title", kind: "title", model: { providerID: "openscale-plan", id: "m" } })
  let rows = Object.fromEntries((await harness.api().listLimits({ timeZone: ZONE })).balances.map((row) => [row.provider, row]))
  assert.equal(rows["openscale-plan"].usage.live.waiting, 2)
  assert.equal(rows["openscale-plan"].usage.live.answering, 0)
  assert.equal(rows["openscale-plan-2"].usage.live.waiting, 0, "each plan has its own counts")

  for (const [index, sessionID] of ["s1", "s2"].entries()) {
    const assistantMessageID = `m${index + 1}`
    const at = NOW + 500 + index * 100
    harness.emit({ type: "session.step.started", created: at, data: {
      assistantMessageID, sessionID, started: at - 300,
      model: { providerID: "openscale-plan", id: "m" },
    } })
    harness.emit({ type: "session.step.first-token", created: at, data: { assistantMessageID, sessionID } })
  }
  await flush()
  rows = Object.fromEntries((await harness.api().listLimits({ timeZone: ZONE })).balances.map((row) => [row.provider, row]))
  assert.equal(rows["openscale-plan"].usage.live.waiting, 0)
  assert.equal(rows["openscale-plan"].usage.live.answering, 2)
  assert.equal(rows["openscale-plan"].usage.live.peak, 2)

  harness.emit({ type: "session.step.streamed", created: NOW + 900, data: { assistantMessageID: "m1", sessionID: "s1" } })
  await flush()
  rows = Object.fromEntries((await harness.api().listLimits({ timeZone: ZONE })).balances.map((row) => [row.provider, row]))
  assert.equal(rows["openscale-plan"].usage.live.answering, 1)
  assert.equal(rows["openscale-plan"].usage.live.peak, 2, "the day's peak stays at two")

  harness.emit({ type: "session.step.streamed", created: NOW + 1000, data: { assistantMessageID: "m2", sessionID: "s2" } })
  harness.emit({ type: "session.step.ended", created: NOW + 2000, data: { assistantMessageID: "m1", sessionID: "s1" } })
  harness.emit({ type: "session.step.ended", created: NOW + 2000, data: { assistantMessageID: "m2", sessionID: "s2" } })
  await flush()
  rows = Object.fromEntries((await harness.api().listLimits({ timeZone: ZONE })).balances.map((row) => [row.provider, row]))
  assert.equal(rows["openscale-plan"].usage.live.answering, 0)
  assert.equal(rows["openscale-plan"].usage.live.peak, 2)

  // Tool time between streamed and ended is not counted as answering.
  assert.equal(harness.reads(), 0, "live tracking must not read conversations")

  // Only the peak is stored, and not once per event.
  t.mock.timers.tick(20_000)
  await flush()
  assert.ok(await waitFor(() => saved.some((state) => state.peaks?.["openscale-plan"]?.peak === 2)))
  assert.ok(saved.length <= 4, "peak saves stay bounded")
  assert.equal(saved.at(-1).peaks["openscale-plan-2"].peak, 0)
  assert.equal(saved.at(-1).requests, undefined, "active counts are not persisted")
})
test("OpenScale reports live counts without a usage plugin or invented totals", async (t) => {
  delete globalThis[Symbol.for(ID)]
  t.after(() => delete globalThis[Symbol.for(ID)])
  t.mock.timers.enable({ apis: ["setInterval", "Date"], now: NOW })
  t.mock.method(globalThis, "fetch", openScaleFetch())

  const providerID = "openscale-plan"
  const harness = fixture([
    { id: providerID, name: "OpenScale Unlimited", settings: { apiKey: "sk-openscale-plan-fixture", baseURL: "https://api.openscale.so/v1" } },
  ])
  const { default: plugin } = await import("./index.mjs?plan-live-no-report=" + Date.now())
  t.after(await plugin.setup(harness.ctx))
  await harness.ready
  await harness.api().listLimits({ timeZone: ZONE })
  await harness.hook("model.request", { sessionID: "s1", kind: "primary", model: { providerID, id: "m" } })
  const row = async () => (await harness.api().listLimits({ timeZone: ZONE })).balances.find((row) => row.provider === providerID)
  assert.deepEqual((await row()).usage, {
    counted: "server",
    timeZone: ZONE,
    live: { limit: 16, answering: 0, waiting: 1, peak: 0, peakSince: NOW },
  })

  harness.ctx.app.version = "2.6.7"
  assert.equal((await row()).usage, undefined, "older engines must not report invented counts")
})

test("other flat plans keep counted usage without the OpenScale agent limit", async (t) => {
  delete globalThis[Symbol.for(ID)]
  t.after(() => delete globalThis[Symbol.for(ID)])
  t.mock.timers.enable({ apis: ["setInterval", "Date"], now: NOW })
  t.mock.method(globalThis, "fetch", openScaleFetch({
    extra: async (url) => {
      const parsed = new URL(String(url))
      if (parsed.hostname === "gate.example" && parsed.pathname === "/api/usage/token/") {
        return { ok: true, json: async () => ({ data: { object: "token_usage", unlimited_quota: true, planName: "Gateway Plan" } }) }
      }
      return null
    },
  }))

  const saved = []
  const providers = [
    { id: "openscale-plan", name: "OpenScale Unlimited", settings: { apiKey: "sk-openscale-plan-fixture", baseURL: "https://api.openscale.so/v1" } },
    { id: "gate", name: "Gateway", settings: { apiKey: "fixture-key", baseURL: "https://gate.example/v1" } },
  ]
  const report = {
    models: [{ providerID: "openscale-plan", modelID: "m", priced: true }, { providerID: "gate", modelID: "m", priced: true }],
    days: [],
  }
  const harness = fixture(providers, {
    report,
    onSave: (key, value) => { if (key === ID + ".live") saved.push(structuredClone(value)) },
  })
  const { default: plugin } = await import("./index.mjs?plan-live-gate=" + Date.now())
  const dispose = await plugin.setup(harness.ctx)
  t.after(dispose)
  await harness.ready
  await flush()

  const rows = async () => Object.fromEntries((await harness.api().listLimits({ fresh: true, timeZone: ZONE })).balances.map((row) => [row.provider, row]))
  const initial = await rows()
  assert.equal(initial.gate.kind, "plan")
  assert.ok(initial.gate.usage, "counted usage belongs on every flat plan")
  assert.equal(initial.gate.usage.live, undefined, "16 concurrent agents is an OpenScale limit, not a generic flat-plan limit")
  assert.deepEqual(initial["openscale-plan"].usage.live, {
    limit: 16, answering: 0, waiting: 0, peak: 0, peakSince: NOW,
  })

  const saves = saved.length
  await harness.hook("model.request", { sessionID: "gs", agent: "build", kind: "primary", model: { providerID: "gate", id: "m" } })
  harness.emit({ type: "session.step.started", created: NOW + 500, data: {
    assistantMessageID: "gm1", sessionID: "gs", started: NOW + 200, model: { providerID: "gate", id: "m" },
  } })
  harness.emit({ type: "session.step.first-token", created: NOW + 500, data: { assistantMessageID: "gm1", sessionID: "gs" } })
  harness.emit({ type: "session.step.streamed", created: NOW + 900, data: { assistantMessageID: "gm1", sessionID: "gs" } })
  await flush()
  assert.equal(saved.length, saves, "live peaks are only recorded for OpenScale plans")
  assert.equal((await rows()).gate.usage.live, undefined)
  assert.equal(saved.at(-1).peaks?.gate, undefined)
})
test("each OpenScale plan reports its own configured agent limit beside the other", async (t) => {
  delete globalThis[Symbol.for(ID)]
  t.after(() => delete globalThis[Symbol.for(ID)])
  t.mock.timers.enable({ apis: ["setInterval", "Date"], now: NOW })
  t.mock.method(globalThis, "fetch", openScaleFetch({ tiers: {} }))

  const providers = [
    { id: "openscale-plan", name: "OpenScale Unlimited", settings: { apiKey: "sk-openscale-plan-fixture", baseURL: "https://api.openscale.so/v1" } },
    { id: "openscale-plan-2", name: "OpenScale 2", settings: { apiKey: "sk-openscale-plan-fixture-2", baseURL: "https://api.openscale.so/v1" } },
  ]
  const harness = fixture(providers, {
    options: { openScaleAgents: { "openscale-plan": 16, "openscale-plan-2": 8 } },
    report: { models: [{ providerID: "openscale-plan", modelID: "m", priced: true }, { providerID: "openscale-plan-2", modelID: "m", priced: true }], days: [] },
  })
  const { default: plugin } = await import("./index.mjs?plan-live-agents=" + Date.now())
  const dispose = await plugin.setup(harness.ctx)
  t.after(dispose)
  await harness.ready
  await flush()

  const rows = Object.fromEntries((await harness.api().listLimits({ timeZone: ZONE })).balances.map((row) => [row.provider, row]))
  assert.equal(rows["openscale-plan"].usage.live.limit, 16)
  assert.equal(rows["openscale-plan-2"].usage.live.limit, 8)
  assert.deepEqual(await harness.api().getPlanAgents({}), {
    agents: { "openscale-plan": 16, "openscale-plan-2": 8 }, default: 16,
  })

  await harness.hook("model.request", { sessionID: "a1", agent: "build", kind: "primary", model: { providerID: "openscale-plan-2", id: "m" } })
  await harness.hook("model.request", { sessionID: "a2", agent: "build", kind: "primary", model: { providerID: "openscale-plan-2", id: "m" } })
  harness.emit({ type: "session.step.first-token", created: NOW + 500, data: { assistantMessageID: "am1", sessionID: "a1", model: { providerID: "openscale-plan-2", id: "m" } } })
  harness.emit({ type: "session.step.first-token", created: NOW + 600, data: { assistantMessageID: "am2", sessionID: "a2", model: { providerID: "openscale-plan-2", id: "m" } } })
  await flush()
  const next = Object.fromEntries((await harness.api().listLimits({ timeZone: ZONE })).balances.map((row) => [row.provider, row]))
  assert.equal(next["openscale-plan-2"].usage.live.limit, 8)
  assert.equal(next["openscale-plan-2"].usage.live.answering, 2)
  assert.equal(next["openscale-plan"].usage.live.limit, 16)
  assert.equal(next["openscale-plan"].usage.live.answering, 0)
})
test("each OpenScale plan learns its own agent limit and wallet from OpenScale", async (t) => {
  delete globalThis[Symbol.for(ID)]
  t.after(() => delete globalThis[Symbol.for(ID)])
  t.mock.timers.enable({ apis: ["setInterval", "Date"], now: NOW })
  t.mock.method(globalThis, "fetch", openScaleFetch({
    tiers: { "sk-openscale-plan-fixture": "Crew", "sk-openscale-plan-fixture-2": "Pro" },
    wallets: { "sk-openscale-plan-fixture": 993448, "sk-openscale-plan-fixture-2": 1000000 },
  }))

  const providers = [
    { id: "openscale-plan", name: "OpenScale 1", settings: { apiKey: "sk-openscale-plan-fixture", baseURL: "https://api.openscale.so/v1" } },
    { id: "openscale-plan-2", name: "OpenScale 2", settings: { apiKey: "sk-openscale-plan-fixture-2", baseURL: "https://api.openscale.so/v1" } },
  ]
  const harness = fixture(providers, {
    report: { models: [{ providerID: "openscale-plan", modelID: "m", priced: true }, { providerID: "openscale-plan-2", modelID: "m", priced: true }], days: [] },
  })
  const { default: plugin } = await import("./index.mjs?plan-live-learned=" + Date.now())
  const dispose = await plugin.setup(harness.ctx)
  t.after(dispose)
  await harness.ready
  await flush()

  const rows = Object.fromEntries((await harness.api().listLimits({ fresh: true, timeZone: ZONE })).balances.map((row) => [row.provider, row]))
  assert.equal(rows["openscale-plan"].usage.live.limit, 16)
  assert.equal(rows["openscale-plan-2"].usage.live.limit, 8)
  assert.deepEqual(rows["openscale-plan"].balance, { left: 0.993448, currency: "USD" })
  assert.deepEqual(rows["openscale-plan-2"].balance, { left: 1, currency: "USD" })
  assert.equal(rows["openscale-plan"].group, "openscale")
  assert.equal(rows["openscale-plan-2"].group, "openscale")
  // A plan's small wallet stays plain ok; it does not become a low-balance warning.
  assert.deepEqual([rows["openscale-plan"].state, rows["openscale-plan-2"].state], ["ok", "ok"])
  assert.deepEqual(await harness.api().getPlanAgents({}), {
    agents: { "openscale-plan": 16, "openscale-plan-2": 8 }, default: 16,
  })
})
test("one folder's refresh does not drop live counts for another folder's OpenScale provider", async (t) => {
  delete globalThis[Symbol.for(ID)]
  t.after(() => delete globalThis[Symbol.for(ID)])
  t.mock.timers.enable({ apis: ["setInterval", "Date"], now: NOW })
  t.mock.method(globalThis, "fetch", openScaleFetch())

  const a = fixture([
    { id: "openscale-plan", name: "OpenScale 1", settings: { apiKey: "sk-openscale-plan-fixture", baseURL: "https://api.openscale.so/v1" } },
  ], { report: { models: [{ providerID: "openscale-plan", modelID: "m", priced: true }], days: [] } })
  const b = fixture([
    { id: "gate", name: "Gateway", settings: { apiKey: "fixture-key", baseURL: "https://gate.example/v1" } },
  ], { report: { models: [], days: [] } })
  const { default: plugin } = await import("./index.mjs?plan-live-folders=" + Date.now())
  const disposeA = await plugin.setup(a.ctx)
  const disposeB = await plugin.setup(b.ctx)
  t.after(disposeB)
  t.after(disposeA)
  await a.ready
  await b.ready
  await flush()

  await b.api().listLimits({ fresh: true, timeZone: ZONE })
  a.emit({ type: "session.step.started", created: NOW + 500, data: {
    assistantMessageID: "am1", sessionID: "as1", started: NOW + 300, model: { providerID: "openscale-plan", id: "m" },
  } })
  a.emit({ type: "session.step.first-token", created: NOW + 500, data: { assistantMessageID: "am1", sessionID: "as1" } })
  await flush()
  const rows = Object.fromEntries((await a.api().listLimits({ fresh: true, timeZone: ZONE })).balances.map((row) => [row.provider, row]))
  assert.equal(rows["openscale-plan"].usage.live.answering, 1)
  assert.equal(rows["openscale-plan"].usage.live.peak, 1)
})
test("each folder's getPlanAgents probes its own OpenScale key", async (t) => {
  delete globalThis[Symbol.for(ID)]
  t.after(() => delete globalThis[Symbol.for(ID)])
  t.mock.timers.enable({ apis: ["setInterval", "Date"], now: NOW })
  t.mock.method(globalThis, "fetch", openScaleFetch({
    tiers: { "sk-openscale-plan-fixture": "Crew", "sk-openscale-plan-fixture-2": "Lite" },
    wallets: { "sk-openscale-plan-fixture": 100000, "sk-openscale-plan-fixture-2": 100000 },
  }))
  const a = fixture([
    { id: "openscale-plan", name: "Crew account", settings: { apiKey: "sk-openscale-plan-fixture", baseURL: "https://api.openscale.so/v1" } },
  ], { report: { models: [], days: [] } })
  const b = fixture([
    { id: "openscale-plan", name: "Lite account", settings: { apiKey: "sk-openscale-plan-fixture-2", baseURL: "https://api.openscale.so/v1" } },
  ], { report: { models: [], days: [] } })
  const { default: plugin } = await import("./index.mjs?plan-live-probe-folders=" + Date.now())
  const disposeA = await plugin.setup(a.ctx)
  const disposeB = await plugin.setup(b.ctx)
  t.after(disposeB)
  t.after(disposeA)
  await a.ready
  await b.ready
  await flush()

  // The shared tick probes only one folder; the other still learns its own plan size when placement asks.
  assert.deepEqual(await b.api().getPlanAgents({}), { agents: { "openscale-plan": 2 }, default: 16 })
  assert.deepEqual(await a.api().getPlanAgents({}), { agents: { "openscale-plan": 16 }, default: 16 })
})
