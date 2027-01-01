import assert from "node:assert/strict"
import test from "node:test"
import plugin, { summarize } from "./index.mjs"
import { countRequests, emptyCount, passMonth, passOption, readPass } from "./routerplus.mjs"

const NOW = Date.UTC(2026, 11, 29, 23, 0)
const MINUTE = 60_000
const iso = (at) => new Date(at).toISOString()
/** One row of GET /v1/usage, as RouterPlus answers it. */
const row = (id, at, dollars, more = {}) => ({
  request_id: id, at: iso(at), outcome: "completed", cost_usd: 0, inference_cost_usd: dollars, price_snapshot_id: "pass:deepseek-peak-2026-12", ...more,
})
const running = (id, at) => row(id, at, null, { outcome: null, cost_usd: null })
/** Newest first, as the service lists them. */
const log = (...rows) => ({ balance_usd: 0, recent_attempts: rows })
const month = (state, option = { pass: 5 }, now = NOW) => readPass(state, passOption(option), now).windows[0]

test("the option names a pass, and its renewal day is optional", () => {
  assert.deepEqual(passOption({ pass: 5 }), { allowance: 125, renews: null })
  assert.equal(passOption({ pass: 10 }).allowance, 260)
  assert.equal(passOption({ pass: 50 }).allowance, 1500)
  assert.equal(passOption({ pass: 5, renews: "2027-01-29" }).renews, Date.UTC(2027, 0, 29, 12))
  assert.equal(passOption({ pass: 5, renews: "2026-12-29T18:20:00-05:00" }).renews, Date.UTC(2026, 11, 29, 23, 20))
  assert.equal(passOption({ pass: 5, renews: "soon" }).renews, null)
  for (const option of [undefined, {}, { pass: 20 }, { renews: "2027-01-29" }]) assert.equal(passOption(option), null)
})

test("a pass month follows the renewal, past short months and from a day still to come", () => {
  const renews = Date.UTC(2027, 0, 31, 12)
  assert.deepEqual(passMonth(renews, Date.UTC(2027, 1, 15)), { start: renews, end: Date.UTC(2027, 1, 28, 12) })
  assert.deepEqual(passMonth(renews, Date.UTC(2027, 2, 30)), { start: Date.UTC(2027, 1, 28, 12), end: Date.UTC(2027, 2, 31, 12) })
  assert.deepEqual(passMonth(renews, NOW), { start: Date.UTC(2026, 10, 30, 12), end: Date.UTC(2026, 11, 31, 12) })
  assert.deepEqual(passMonth(null, NOW), { start: NOW - 30 * 24 * 60 * MINUTE, end: null })
})

test("each request the pass paid for is counted once, also one that was still running", () => {
  const state = emptyCount()
  countRequests(state, log(running("c", NOW - MINUTE), row("b", NOW - 2 * MINUTE, 1.25), row("a", NOW - 3 * MINUTE, 5)), NOW)
  assert.equal(month(state).percent, 5)
  const later = log(
    row("e", NOW, 3, { price_snapshot_id: "5d2c", cost_usd: 3 }),
    row("c", NOW - MINUTE, 6.25), row("b", NOW - 2 * MINUTE, 1.25), row("a", NOW - 3 * MINUTE, 5),
  )
  countRequests(state, later, NOW)
  countRequests(state, later, NOW)
  assert.deepEqual(month(state), { id: "month", label: "Last 30 days, counted here", percent: 10, reached: false, resetAt: null })
  // A request that failed over has one row for each try.
  countRequests(state, log(row("f", NOW + 2000, 1.25), row("f", NOW + 1000, 1.25), ...later.recent_attempts), NOW)
  assert.equal(month(state).percent, 12)
})

test("only this pass month counts, and the count never says the pass is used up", () => {
  const state = emptyCount()
  countRequests(state, log(row("new", NOW, 200), row("old", NOW - 40 * MINUTE * 60 * 24, 100)), NOW)
  const renewed = month(state, { pass: 10, renews: "2026-12-29T00:00:00Z" })
  assert.equal(renewed.percent, 76.9)
  assert.equal(renewed.label, "Monthly, counted here")
  assert.equal(renewed.resetAt, Date.UTC(2027, 0, 29))
  assert.deepEqual([month(state).percent, month(state).reached], [99, false])
  assert.equal(month(state, { pass: 5, renews: "2026-12-29" }, Date.UTC(2027, 1, 1)).percent, 0)
})

test("requests that went by unseen are said to be missing until that month is over", () => {
  const rows = (from, count) => Array.from({ length: count }, (_, index) => row(`r${from + index}`, NOW - 100 * MINUTE + (from + index) * 1000, 0.01)).reverse()
  const option = { pass: 5, renews: "2026-12-01" }
  const whole = emptyCount()
  countRequests(whole, log(...rows(0, 19)), NOW)
  countRequests(whole, log(...rows(15, 20)), NOW)
  assert.equal(month(whole, option).label, "Monthly, counted here")
  countRequests(whole, log(...rows(50, 20)), NOW)
  assert.equal(month(whole, option).label, "Monthly, counted here, some missing")
  assert.equal(month(whole, option, Date.UTC(2027, 0, 2)).label, "Monthly, counted here")
  const started = emptyCount()
  countRequests(started, log(...rows(0, 20)), NOW)
  assert.equal(month(started, option).label, "Monthly, counted here, some missing", "the first look at a full list")
  const slow = emptyCount()
  countRequests(slow, log(running("slow", NOW - MINUTE), ...rows(0, 5)), NOW)
  countRequests(slow, log(...rows(0, 19)), NOW)
  assert.equal(month(slow, option).label, "Monthly, counted here, some missing")
})

test("an answer that isn't the request log is unknown", () => {
  for (const body of [null, {}, { error: { code: "auth" } }]) assert.equal(countRequests(emptyCount(), body, NOW), false)
})

test("in the plugin: the row, the key, refusals, and a restart", async (t) => {
  const saved = new Map(), sent = []
  let emitEvent
  let rows = [row("a", Date.now() - MINUTE, 12.5)]
  t.mock.method(globalThis, "fetch", async (url, init) => {
    sent.push({ url, authorization: init.headers.authorization, redirect: init.redirect })
    return { ok: true, json: async () => ({ balance_usd: 0, recent_attempts: rows }) }
  })
  const emit = []
  async function open(option, baseURL = "https://api.routerplus.com/v1") {
    delete globalThis[Symbol.for("unbound.limits")]
    const { default: isolated } = await import(`./index.mjs?routerplus=${emit.push(1)}`)
    const hooks = {}
    let api
    const dispose = await isolated.setup({
      options: option ? { routerplus: option } : {},
      session: { hook(name, handler, options) { if (!options) hooks[name] = handler } },
      integration: { connection: { active: async () => null }, list: async () => [{ id: "routerplus", name: "RouterPlus", connections: [] }] },
      provider: { list: async () => [{ id: "routerplus" }], get: async ({ providerID }) => providerID === "routerplus" ? { data: { settings: { apiKey: "fixture-key", baseURL } } } : null },
      agent: { list: async () => [] },
      model: { list: async () => [], default: async () => null },
      storage: { get: async (key) => structuredClone(saved.get(key)) ?? null, set: async (key, value) => { saved.set(key, structuredClone(value)) } },
      tool: { transform() {} },
      event: { async *subscribe() {
        while (true) yield await new Promise((resolve) => { emitEvent = resolve })
      } },
      rpc: Object.assign(() => ({}), { register: async (_, handlers) => { api = handlers; return { events: { emit: async () => {} } } } }),
    })
    t.after(dispose)
    return { api, hooks, dispose, rows: async () => (await api.listLimits({ fresh: true })).providers }
  }

  const without = await open(null)
  assert.deepEqual(await without.rows(), [], "a key alone is paid by use")
  without.dispose()
  const elsewhere = await open({ pass: 5 }, "https://example.com/v1")
  assert.deepEqual(await elsewhere.rows(), [])
  assert.equal(sent.length, 0, "the key goes nowhere else")
  elsewhere.dispose()

  const first = await open({ pass: 5, renews: "2027-01-29" })
  const [shown] = await first.rows()
  assert.deepEqual(sent[0], { url: "https://api.routerplus.com/v1/usage", authorization: "Bearer fixture-key", redirect: "error" })
  assert.deepEqual({ ...shown, windows: shown.windows.map(({ pace, ...window }) => ({ ...window, resetAt: typeof window.resetAt })), checkedAt: typeof shown.checkedAt }, {
    provider: "routerplus", name: "RouterPlus", state: "ok", readable: true, usedBy: [], credits: { has: false, left: null }, checkedAt: "number",
    windows: [{ id: "month", label: "Monthly, counted here", percent: 10, reached: false, resetAt: "number" }],
  })

  const model = { providerID: "routerplus", id: "deepseek/deepseek-v4.1-flash-1214" }
  // A finished reply is read a moment later, without anyone asking.
  t.mock.timers.enable({ apis: ["setTimeout"] })
  const reads = sent.length
  emitEvent({ type: "session.step.started", data: { assistantMessageID: "m", model } })
  await new Promise((resolve) => setImmediate(resolve))
  emitEvent({ type: "session.step.ended", data: { assistantMessageID: "m" } })
  await new Promise((resolve) => setImmediate(resolve))
  assert.equal(sent.length, reads)
  t.mock.timers.tick(3000)
  await new Promise((resolve) => setImmediate(resolve))
  assert.equal(sent.length, reads + 1)
  t.mock.timers.reset()
  const refusal = { type: "provider.quota", status: 429, message: "pass allowance used up" }
  const settle = () => new Promise((resolve) => setImmediate(resolve))
  first.hooks.retry({ model: { providerID: "routerplus", id: "another/model" }, error: refusal })
  await settle()
  assert.equal((await first.api.getLimits({ provider: "routerplus", model: model.id })).reached, false, "another model is paid by use")
  first.hooks.retry({ model, error: { type: "provider.rate-limit", status: 429, message: "configured quota exhausted", retryAfterMs: 2000 } })
  await settle()
  assert.equal((await first.api.getLimits({ provider: "routerplus" })).reached, false, "too many at once isn't used up")
  first.hooks.retry({ model, error: refusal })
  await settle()
  await first.rows()
  assert.equal((await first.api.getLimits({ provider: "routerplus", model: model.id })).reached, true)
  first.dispose()

  const upgraded = await open({ pass: 10 })
  assert.equal((await upgraded.rows())[0].state, "ok", "a bigger pass isn't held by the old refusal")
  upgraded.dispose()
  const restarted = await open({ pass: 5 })
  const [kept] = await restarted.rows()
  assert.deepEqual([kept.state, kept.windows.map((window) => [window.id, window.percent, window.reached])], ["reached", [["refused", null, true], ["month", 10, false]]])
  // The next request the pass pays for ends the refusal.
  rows = [row("b", Date.now() + MINUTE, 12.5), ...rows]
  await restarted.api.getLimits({ provider: "routerplus", force: true })
  const [again] = await restarted.rows()
  assert.deepEqual([again.state, again.windows.map((window) => [window.id, window.percent])], ["ok", [["month", 20]]])
})

test("a used-up pass doesn't hold another RouterPlus model that pays by use", async (t) => {
  const saved = new Map()
  let emitEvent
  const rows = [row("a", Date.now() - MINUTE, 12.5)]
  t.mock.method(globalThis, "fetch", async () => ({ ok: true, json: async () => ({ balance_usd: 0, recent_attempts: rows }) }))
  delete globalThis[Symbol.for("unbound.limits")]
  const { default: isolated } = await import(`./index.mjs?routerplus-payg=${Date.now()}`)
  const hooks = {}
  let api
  const dispose = await isolated.setup({
    options: { routerplus: { pass: 5, renews: "2027-01-29" } },
    session: { hook(name, handler, options) { if (!options) hooks[name] = handler } },
    integration: { connection: { active: async () => null }, list: async () => [{ id: "routerplus", name: "RouterPlus", connections: [] }] },
    provider: { list: async () => [{ id: "routerplus" }], get: async ({ providerID }) => providerID === "routerplus" ? { data: { settings: { apiKey: "fixture-key", baseURL: "https://api.routerplus.com/v1" } } } : null },
    agent: { list: async () => [] },
    model: { list: async () => [], default: async () => null },
    storage: { get: async (key) => structuredClone(saved.get(key)) ?? null, set: async (key, value) => { saved.set(key, structuredClone(value)) } },
    tool: { transform() {} },
    event: { async *subscribe() {
      while (true) yield await new Promise((resolve) => { emitEvent = resolve })
    } },
    rpc: Object.assign(() => ({}), { register: async (_, handlers) => { api = handlers; return { events: { emit: async () => {} } } } }),
  })
  t.after(dispose)
  const model = { providerID: "routerplus", id: "deepseek/deepseek-v4.1-flash-1214" }
  hooks.retry({ model, error: { type: "provider.quota", status: 429, message: "pass allowance used up" } })
  await new Promise((resolve) => setImmediate(resolve))
  await api.getLimits({ provider: "routerplus", model: model.id, force: true })
  assert.equal((await api.getLimits({ provider: "routerplus", model: model.id })).reached, true)
  const paid = await api.getLimits({ provider: "routerplus", model: "gpt-5" })
  assert.equal(paid.reached, null, "another model is paid by use, not held by the pass")
  assert.equal(paid.state, "unknown")
  assert.equal((await api.getLimits({ provider: "routerplus" })).reached, true, "the provider row still shows the pass used up")
})
