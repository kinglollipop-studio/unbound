import assert from "node:assert/strict"
import test from "node:test"

const ID = "unbound.limits"
const NOW = 1_800_000_000_000

function fixture(providers, { onSave, message, messages }) {
  let api
  let deliver = null
  const inbox = []
  let readyResolve
  let reads = 0
  const ready = new Promise((resolve) => { readyResolve = resolve })
  const abort = Symbol("abort")
  return {
    ready,
    reads: () => reads,
    emit(event) {
      if (deliver) {
        const send = deliver
        deliver = null
        send(event)
      } else inbox.push(event)
    },
    ctx: {
      options: {},
      location: { directory: "/fixture" },
      session: {
        hook() {},
        list: async () => [],
        context: async () => {
          reads += 1
          const value = messages ?? message
          return typeof value === "function" ? value() : Array.isArray(value) ? value : [value]
        },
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
        getBackground: async () => ({}),
        getPauses: async () => ({ pauses: [] }),
        getUsage: async () => null,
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

const flush = async () => {
  for (let i = 0; i < 20; i++) await new Promise((resolve) => setImmediate(resolve))
}

const waitFor = async (condition, attempts = 200) => {
  for (let i = 0; i < attempts; i++) {
    if (await condition()) return true
    await new Promise((resolve) => setTimeout(resolve, 10))
  }
  return false
}

test("wait tracking keeps flat plans recognized outside OpenScale across background refreshes", async (t) => {
  delete globalThis[Symbol.for(ID)]
  t.after(() => delete globalThis[Symbol.for(ID)])
  t.mock.timers.enable({ apis: ["setInterval", "Date"], now: NOW })
  t.mock.method(globalThis, "fetch", async (url) => {
    const parsed = new URL(String(url))
    if (parsed.hostname === "gate.example" && parsed.pathname === "/api/usage/token/") {
      return { ok: true, json: async () => ({ data: { object: "token_usage", unlimited_quota: true, planName: "Gateway Plan" } }) }
    }
    return { ok: false, status: 404, json: async () => ({}) }
  })

  const saved = []
  const providers = [{ id: "gate", name: "Gateway", settings: { apiKey: "fixture-key", baseURL: "https://gate.example/v1" } }]
  const message = { id: "step-1", time: { created: NOW + 10, firstToken: NOW + 410 } }
  const harness = fixture(providers, {
    message,
    onSave: (key, value) => { if (key === ID + ".planusage") saved.push(structuredClone(value)) },
  })
  const { default: plugin } = await import("./index.mjs?plan-wait=" + Date.now())
  const dispose = await plugin.setup(harness.ctx)
  t.after(dispose)
  await harness.ready
  await flush()

  const rows = (await harness.api().listLimits({ fresh: true })).balances
  assert.equal(rows.find((row) => row.provider === "gate")?.kind, "plan")

  // The periodic refresh only knows OpenScale by identity; the learned New API plan must survive it.
  t.mock.timers.tick(20_000)
  await flush()

  harness.emit({ type: "session.step.started", created: NOW, data: {
    assistantMessageID: "step-1", sessionID: "session-1", started: NOW,
    model: { providerID: "gate", id: "fixture-model" },
  } })
  harness.emit({ type: "session.step.ended", created: NOW + 500, data: { assistantMessageID: "step-1", sessionID: "session-1" } })

  assert.ok(await waitFor(() => saved.some((state) => state.waits?.gate?.length === 1)),
            "the finished step must record a wait for the recognized flat plan")
  assert.deepEqual(saved.at(-1).waits.gate, [[NOW + 10, 400]])
})

test("wait tracking recognizes an unlimited New API flat plan without opening the limits page", async (t) => {
  delete globalThis[Symbol.for(ID)]
  t.after(() => delete globalThis[Symbol.for(ID)])
  t.mock.method(globalThis, "fetch", async (url) => {
    const parsed = new URL(String(url))
    if (parsed.hostname === "gate.example" && parsed.pathname === "/api/usage/token/") {
      return { ok: true, json: async () => ({ data: { object: "token_usage", unlimited_quota: true, planName: "Gateway Plan" } }) }
    }
    return { ok: false, status: 404, json: async () => ({}) }
  })

  const saved = []
  const created = Date.now()
  const providers = [{ id: "gate", name: "Gateway", settings: { apiKey: "fixture-key", baseURL: "https://gate.example/v1" } }]
  const message = { id: "step-bg", time: { created, firstToken: created + 250 } }
  const harness = fixture(providers, {
    message,
    onSave: (key, value) => { if (key === ID + ".planusage") saved.push(structuredClone(value)) },
  })
  const { default: plugin } = await import("./index.mjs?plan-wait-bg=" + Date.now())
  const dispose = await plugin.setup(harness.ctx)
  t.after(dispose)
  await harness.ready
  await flush()

  // No listLimits call before the step: wait tracking must learn the plan by itself.
  harness.emit({ type: "session.step.started", created, data: {
    assistantMessageID: "step-bg", sessionID: "session-bg", started: created,
    model: { providerID: "gate", id: "fixture-model" },
  } })
  harness.emit({ type: "session.step.ended", created: created + 300, data: { assistantMessageID: "step-bg", sessionID: "session-bg" } })

  assert.ok(await waitFor(() => saved.some((state) => state.waits?.gate?.length === 1)),
            "the finished step must record a wait without a prior listLimits call")
  assert.deepEqual(saved.at(-1).waits.gate, [[created, 250]])
})

test("first-token events record 100 quick flat-plan waits without reading the conversation", async (t) => {
  delete globalThis[Symbol.for(ID)]
  t.after(() => delete globalThis[Symbol.for(ID)])
  t.mock.timers.enable({ apis: ["setInterval", "Date"], now: NOW })

  const saved = []
  const providers = [{ id: "openscale-plan", name: "OpenScale Unlimited", settings: { apiKey: "sk-openscale-plan-fixture", baseURL: "https://api.openscale.so/v1" } }]
  const harness = fixture(providers, {
    messages: [],
    onSave: (key, value) => { if (key === ID + ".planusage") saved.push(structuredClone(value)) },
  })
  const { default: plugin } = await import("./index.mjs?plan-wait-fast=" + Date.now())
  const dispose = await plugin.setup(harness.ctx)
  t.after(dispose)
  await harness.ready
  await flush()

  for (let i = 0; i < 100; i++) {
    const assistantMessageID = `step-fast-${i}`
    harness.emit({ type: "session.step.started", created: NOW + i, data: {
      assistantMessageID, sessionID: "session-fast", started: NOW + i,
      model: { providerID: "openscale-plan", id: "fixture-model" },
    } })
    harness.emit({ type: "session.step.first-token", created: NOW + i + 250, data: { assistantMessageID, sessionID: "session-fast" } })
    harness.emit({ type: "session.step.ended", created: NOW + i + 300, data: { assistantMessageID, sessionID: "session-fast" } })
  }

  await flush()
  t.mock.timers.tick(20_000)
  await flush()
  assert.ok(await waitFor(() => saved.at(-1)?.waits?.["openscale-plan"]?.length === 100),
            "all 100 waits should be kept when first-token events carry the time")
  assert.equal(harness.reads(), 0, "no session.context reads are needed with first-token events")
})

test("older servers read the conversation at most once per provider every 30 seconds", async (t) => {
  delete globalThis[Symbol.for(ID)]
  t.after(() => delete globalThis[Symbol.for(ID)])
  t.mock.timers.enable({ apis: ["setInterval", "Date"], now: NOW })

  const saved = []
  const providers = [{ id: "openscale-plan", name: "OpenScale Unlimited", settings: { apiKey: "sk-openscale-plan-fixture", baseURL: "https://api.openscale.so/v1" } }]
  const messages = Array.from({ length: 101 }, (_, i) => {
    const created = i === 100 ? NOW + 30_000 : NOW + i
    return { id: `step-slow-${i}`, time: { created, firstToken: created + 500 } }
  })
  const harness = fixture(providers, {
    messages,
    onSave: (key, value) => { if (key === ID + ".planusage") saved.push(structuredClone(value)) },
  })
  const { default: plugin } = await import("./index.mjs?plan-wait-slow=" + Date.now())
  const dispose = await plugin.setup(harness.ctx)
  t.after(dispose)
  await harness.ready
  await flush()

  for (let i = 0; i < 100; i++) {
    const assistantMessageID = `step-slow-${i}`
    harness.emit({ type: "session.step.started", created: NOW + i, data: {
      assistantMessageID, sessionID: "session-slow", started: NOW + i,
      model: { providerID: "openscale-plan", id: "fixture-model" },
    } })
    harness.emit({ type: "session.step.ended", created: NOW + i + 100, data: { assistantMessageID, sessionID: "session-slow" } })
  }
  assert.ok(await waitFor(() => saved.some((state) => state.waits?.["openscale-plan"]?.length === 1)),
            "the first step records a wait through the fallback read")
  await flush()
  assert.equal(harness.reads(), 1, "100 quick steps without first-token events must cause one context read")

  t.mock.timers.tick(30_000)
  await flush()
  const assistantMessageID = "step-slow-100"
  harness.emit({ type: "session.step.started", created: NOW + 30_000, data: {
    assistantMessageID, sessionID: "session-slow", started: NOW + 30_000,
    model: { providerID: "openscale-plan", id: "fixture-model" },
  } })
  harness.emit({ type: "session.step.ended", created: NOW + 30_100, data: { assistantMessageID, sessionID: "session-slow" } })
  assert.ok(await waitFor(() => harness.reads() === 2), "the next 30-second window allows one more read")
})


