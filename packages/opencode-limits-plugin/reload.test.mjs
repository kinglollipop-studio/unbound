import assert from "node:assert/strict"
import { copyFileSync, mkdtempSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test from "node:test"

const ID = "unbound.limits"
// These fixtures list a flat plan; the mock RPC has no usage service, so its usage is omitted.
const OLDER_VERSION = "0.2.2"
const OLD_FILES = ["package.json", "index.mjs", "claude.mjs", "pace.mjs", "readers.mjs", "provider-credits.mjs", "plan-usage.mjs", "live.mjs", "routerplus.mjs"]

function context(providers, capture) {
  const hooks = {}
  let api
  return {
    ctx: {
      options: {},
      location: { directory: "/fixture" },
      session: {
        hook(name, handler, options) { if (!options) hooks[name] = handler },
        list: async () => [],
      },
      integration: { connection: { active: async () => null }, list: async () => [] },
      provider: { list: async () => providers, get: async () => ({ data: { settings: {} } }) },
      agent: { list: async () => [] },
      model: { list: async () => [], default: async () => null },
      storage: { get: async () => null, set: async () => {} },
      tool: { transform() {} },
      event: {
        async *subscribe({ signal }) {
          capture?.push(signal)
          signal.addEventListener("abort", () => capture?.push("aborted"), { once: true })
          await new Promise((resolve) => signal.addEventListener("abort", resolve, { once: true }))
        },
      },
      rpc: Object.assign(() => ({ getBackground: async () => ({}), getPauses: async () => ({ pauses: [] }) }), {
        register: async (_, handlers) => {
          api = handlers
          return { events: { emit: async () => {} } }
        },
      }),
    },
    api: () => api,
  }
}

test("a new package version does not reuse an older version's limits state", async (t) => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "limits-reload-fixture-")))
  t.after(() => rmSync(root, { recursive: true, force: true }))
  const oldDir = join(root, "unbound-opencode-limits-" + OLDER_VERSION)
  mkdirSync(oldDir)
  for (const name of OLD_FILES) copyFileSync(join(import.meta.dirname, name), join(oldDir, name))
  const oldManifest = JSON.parse(readFileSync(join(oldDir, "package.json"), "utf8"))
  writeFileSync(join(oldDir, "package.json"), JSON.stringify({ ...oldManifest, version: OLDER_VERSION }, null, 2))
  delete globalThis[Symbol.for(ID)]
  t.after(() => delete globalThis[Symbol.for(ID)])

  const providers = [{ id: "deepseek", name: "DeepSeek", settings: { apiKey: "sk-fixture", baseURL: "https://api.deepseek.com" } }]
  let reads = 0
  let totalBalance = "7.00"
  t.mock.method(globalThis, "fetch", async (url) => {
    reads++
    assert.equal(String(url), "https://api.deepseek.com/user/balance")
    return { ok: true, json: async () => ({ balance_infos: [{ total_balance: totalBalance, currency: "USD" }] }) }
  })

  const oldCapture = []
  const old = context(providers, oldCapture)
  const { default: oldPlugin } = await import("file://" + join(oldDir, "index.mjs"))
  const disposeOld = await oldPlugin.setup(old.ctx)
  const oldRows = (await old.api().listLimits({ fresh: true })).balances
  assert.equal(oldRows[0].balance.left, 7)
  assert.equal(reads, 1)

  const capture = []
  const fresh = context(providers, capture)
  const { default: newPlugin } = await import("./index.mjs?reload=" + Date.now())
  const disposeNew = await newPlugin.setup(fresh.ctx)
  t.after(disposeNew)
  totalBalance = "3.00"
  const rows = (await fresh.api().listLimits({ fresh: true })).balances
  assert.equal(rows[0].balance.left, 3, "the new version keeps its own state")
  assert.equal(reads, 2)

  totalBalance = "9.00"
  assert.equal((await old.api().listLimits({ fresh: false })).balances[0].balance.left, 7)
  assert.equal((await fresh.api().listLimits({ fresh: false })).balances[0].balance.left, 3)
  assert.equal(reads, 2)

  disposeOld()
  assert.equal(oldCapture.at(-1), "aborted")
  assert.equal((await fresh.api().listLimits({ fresh: false })).balances[0].balance.left, 3)
  assert.equal(reads, 2)

  // The new version owns its state; disposing its last folder removes it from globalThis and stops its listener.
  disposeNew()
  assert.equal(capture.at(-1), "aborted")
  assert.equal(globalThis[Symbol.for(ID)], undefined)
})

test("folders of the same package version share state, and the last folder clears it", async (t) => {
  delete globalThis[Symbol.for(ID)]
  t.after(() => delete globalThis[Symbol.for(ID)])
  const providers = [{ id: "deepseek", name: "DeepSeek", settings: { apiKey: "sk-fixture", baseURL: "https://api.deepseek.com" } }]
  let reads = 0
  t.mock.method(globalThis, "fetch", async (url) => {
    reads++
    assert.equal(String(url), "https://api.deepseek.com/user/balance")
    return { ok: true, json: async () => ({ balance_infos: [{ total_balance: "7.00", currency: "USD" }] }) }
  })
  const firstCopy = context(providers)
  const secondCopy = context(providers)
  const { default: one } = await import("./index.mjs?same-version=1")
  const { default: two } = await import("./index.mjs?same-version=2")
  const disposeOne = await one.setup(firstCopy.ctx)
  const disposeTwo = await two.setup(secondCopy.ctx)
  t.after(() => { disposeOne(); disposeTwo() })
  assert.equal((await firstCopy.api().listLimits({ fresh: true })).balances[0].balance.left, 7)
  const settled = reads
  assert.ok(settled >= 1)
  assert.equal((await secondCopy.api().listLimits({ fresh: false })).balances[0].balance.left, 7)
  assert.equal(reads, settled, "same-version folders share the cached balance")
  disposeOne()
  assert.ok(globalThis[Symbol.for(ID)], "state stays while another folder of the same version is open")
  assert.equal((await secondCopy.api().listLimits({ fresh: false })).balances[0].balance.left, 7)
  disposeTwo()
  assert.equal(globalThis[Symbol.for(ID)], undefined)
})

const waitFor = async (condition, ms = 3000) => {
  const end = Date.now() + ms
  while (Date.now() < end) {
    if (await condition()) return true
    await new Promise((resolve) => setTimeout(resolve, 20))
  }
  return false
}

function openAIFolder(pushes, storage = new Map()) {
  const providers = [{ id: "openai", name: "OpenAI" }]
  let api
  return {
    ctx: {
      options: {},
      location: { directory: "/fixture" },
      session: {
        hook() {},
        list: async () => [{ id: "session-fixture", time: {} }],
      },
      integration: {
        connection: {
          active: async (id) => id === "openai" ? { id: "fixture", method: "oauth" } : null,
          resolve: async () => ({ access: "fixture-token" }),
        },
        list: async () => [],
      },
      provider: { list: async () => providers, get: async () => ({ data: { settings: {} } }) },
      agent: { list: async () => [] },
      model: { list: async () => [], default: async () => null },
      storage: {
        get: async (key) => storage.get(key) ?? null,
        set: async (key, value) => { storage.set(key, value) },
      },
      tool: { transform() {} },
      event: {
        async *subscribe({ signal }) {
          await new Promise((resolve) => signal.addEventListener("abort", resolve, { once: true }))
        },
      },
      experimental: { push: { send: async (payload) => { pushes.push(payload) } } },
      rpc: Object.assign(() => ({ getBackground: async () => ({}), getPauses: async () => ({ pauses: [] }) }), {
        register: async (_, handlers) => {
          api = handlers
          return { events: { emit: async () => {} } }
        },
      }),
    },
    api: () => api,
  }
}

test("a reopened module reacquires shared state and alerts once with another copy", async (t) => {
  delete globalThis[Symbol.for(ID)]
  t.after(() => delete globalThis[Symbol.for(ID)])
  let percent = 50
  let reads = 0
  t.mock.method(globalThis, "fetch", async (url) => {
    assert.equal(String(url), "https://chatgpt.com/backend-api/wham/usage")
    reads++
    return { ok: true, json: async () => ({ rate_limit: { allowed: true, limit_reached: false,
      primary_window: { used_percent: percent, limit_window_seconds: 604800, reset_at: Math.floor(Date.now() / 1000) + 3600 } } }) }
  })
  const pushes = []
  const { default: plugin } = await import("./index.mjs?reopened=" + Date.now())
  const first = openAIFolder(pushes)
  const disposeFirst = await plugin.setup(first.ctx)
  assert.ok(await waitFor(() => reads >= 1), "initial reading fetched")
  assert.equal((await first.api().getLimits({ provider: "openai" })).state, "ok")
  disposeFirst()
  assert.equal(globalThis[Symbol.for(ID)], undefined)

  percent = 96
  const second = openAIFolder(pushes)
  const disposeSecond = await plugin.setup(second.ctx)
  t.after(disposeSecond)
  assert.ok(await waitFor(() => pushes.length >= 1), "reopened folder sends the near alert")
  assert.equal(pushes[0].title, "ChatGPT is at 96%")
  assert.equal(reads, 2)
  const registry = globalThis[Symbol.for(ID)]
  assert.equal(registry?.versions?.size, 1)
  assert.equal((await second.api().getLimits({ provider: "openai" })).state, "near")

  const { default: copy } = await import("./index.mjs?reopened-copy=" + Date.now())
  const third = openAIFolder(pushes)
  const disposeThird = await copy.setup(third.ctx)
  t.after(disposeThird)
  assert.equal(globalThis[Symbol.for(ID)], registry, "second copy shares the registered state")
  await new Promise((resolve) => setTimeout(resolve, 250))
  assert.equal(pushes.length, 1, "the two copies send one alert")
  assert.equal(reads, 2, "the second copy reuses the shared reading")
  assert.equal((await third.api().getLimits({ provider: "openai" })).state, "near")
  assert.equal((await third.api().listLimits({ fresh: false })).providers[0].windows[0].percent, 96)
  disposeThird()
  assert.equal(globalThis[Symbol.for(ID)], registry, "one folder remains")
  disposeSecond()
  assert.equal(globalThis[Symbol.for(ID)], undefined)
})

test("a pre-versioned shared timer stops when a new version takes over", async (t) => {
  delete globalThis[Symbol.for(ID)]
  t.after(() => delete globalThis[Symbol.for(ID)])
  let fired = false
  const soon = setTimeout(() => { fired = true }, 10)
  globalThis[Symbol.for(ID)] = { entries: {}, copies: new Set(), soon }
  const { default: next } = await import("./index.mjs?legacy-timer=" + Date.now())
  await new Promise((resolve) => setTimeout(resolve, 30))
  assert.equal(fired, false)
  assert.notEqual(globalThis[Symbol.for(ID)]?.versions, undefined)
})
