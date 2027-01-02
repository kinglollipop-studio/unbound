import assert from "node:assert/strict"
import test from "node:test"
import {
  KNOWN, LOW_BALANCE, createCredits, creditTargets,
  parseDeepSeek, parseGenericCredits, parseMoonshot, parseNewApiToken, parseNewApiUnit, parseNovita,
  parseOneApiLimit, parseOneApiUsage, parseOpenRouterCredits, parseOpenRouterKey, parseOpenScale,
  parseOpenScaleLimits, parseOpenScaleWallet, parseOpenUncensored, parseRunPod, parseSiliconFlow, parseVercel,
} from "./provider-credits.mjs"

const NOW = Date.UTC(2026, 11, 31, 5, 0)
const HOUR = 3_600_000

function response(body, status = 200) {
  return { ok: status >= 200 && status < 300, status, json: async () => body }
}

/** Routes are exact URLs, origin+path, host+path, or pathname. Unknown paths answer 404. */
function server(routes, calls = []) {
  const fetchImpl = async (url, init = {}) => {
    calls.push({ url, headers: init.headers, redirect: init.redirect })
    const parsed = new URL(url)
    const hit = routes[url] ?? routes[parsed.origin + parsed.pathname + parsed.search] ?? routes[parsed.origin + parsed.pathname] ?? routes[parsed.host + parsed.pathname] ?? routes[parsed.pathname]
    if (hit === undefined) return response({ error: "not found" }, 404)
    if (hit === "network") throw new TypeError("fetch failed")
    if (hit === "timeout") throw Object.assign(new Error("timed out"), { name: "TimeoutError" })
    const value = typeof hit === "function" ? hit(url, init) : hit
    if (value === "network") throw new TypeError("fetch failed")
    if (value === "timeout") throw Object.assign(new Error("timed out"), { name: "TimeoutError" })
    if (value && (Object.hasOwn(value, "status") || Object.hasOwn(value, "body"))) return response(value.body, value.status ?? 200)
    return response(value, 200)
  }
  return { fetchImpl, calls }
}

function ctxOf(providers, connections = {}) {
  return {
    provider: { list: async () => ({ data: providers }) },
    integration: {
      list: async () => ({ data: [] }),
      connection: {
        active: async (id) => connections[id] ? { id, type: "env" } : undefined,
        resolve: async (connection) => connections[connection.id]?.resolve ?? null,
      },
    },
  }
}

const provider = (id, name, baseURL, apiKey = "fixture-key") => ({
  id, name, activation: "enabled", settings: { ...(baseURL ? { baseURL } : {}), ...(apiKey ? { apiKey } : {}) },
})

test("Parsers read each provider's documented balance shape", () => {
  assert.deepEqual(parseOpenUncensored({ data: { remaining_usd: "8.42", currency: "USD" } }), { kind: "credit", amount: 8.42, currency: "USD" })
  assert.deepEqual(parseOpenUncensored({ data: { balance_usd: 10, pending_usage_usd: 1.58 } }), { kind: "credit", amount: 8.42, currency: "USD" })
  assert.deepEqual(parseOpenScale({ balanceUusd: 12345678 }), { kind: "credit", amount: 12.345678, currency: "USD" })
  assert.deepEqual(parseOpenScale({ planCovered: true, balanceUusd: 0 }), { kind: "plan", planName: null })
  assert.deepEqual(parseOpenScale({ planCovered: true, planName: "Forge" }), { kind: "plan", planName: null })
  assert.deepEqual(parseOpenScale({ balanceUusd: 993448, spent24hUusd: 6552, runwayHours: 3639.003663003663, planCovered: false }, { plan: true }), { kind: "plan", planName: null })
  assert.deepEqual(parseOpenScaleWallet({ balanceUusd: 993448, planCovered: false }), { amount: 0.993448, currency: "USD" })
  assert.deepEqual(parseOpenScaleWallet({ balanceUusd: 1000000, planCovered: true }), { amount: 1, currency: "USD" })
  assert.equal(parseOpenScaleWallet({}), null)
  assert.deepEqual(parseOpenScaleLimits({ plan: "Crew" }), { planName: "Crew", agentsAtOnce: 16 })
  assert.deepEqual(parseOpenScaleLimits({ plan: "Pro" }), { planName: "Pro", agentsAtOnce: 8 })
  assert.deepEqual(parseOpenScaleLimits({ plan: "Plus" }), { planName: "Plus", agentsAtOnce: 4 })
  assert.deepEqual(parseOpenScaleLimits({ plan: "Lite" }), { planName: "Lite", agentsAtOnce: 2 })
  assert.deepEqual(parseOpenScaleLimits({ plan: "Enterprise" }), { planName: "Enterprise", agentsAtOnce: null })
  assert.equal(parseOpenScaleLimits(null), null)
  assert.deepEqual(parseOpenRouterCredits({ data: { total_credits: 20, total_usage: 11.58 } }), { kind: "credit", amount: 8.42, currency: "USD" })
  assert.deepEqual(parseOpenRouterKey({ data: { limit: 10, limit_remaining: 8.42, usage: 1.58 } }), { kind: "credit", amount: 8.42, currency: "USD" })
  assert.equal(parseOpenRouterKey({ data: { limit: null, usage: 1 } }), null)
  assert.deepEqual(parseDeepSeek({ is_available: true, balance_infos: [{ currency: "CNY", total_balance: "60.00" }, { currency: "USD", total_balance: "8.42" }] }), { kind: "credit", amount: 8.42, currency: "USD" })
  assert.deepEqual(parseMoonshot({ data: { available_balance: "12.30" } }, "CNY"), { kind: "credit", amount: 12.3, currency: "CNY" })
  assert.deepEqual(parseSiliconFlow({ data: { totalBalance: "8.42", balance: "7.00" } }), { kind: "credit", amount: 8.42, currency: "USD" })
  assert.deepEqual(parseNovita({ availableBalance: "84200" }), { kind: "credit", amount: 8.42, currency: "USD" })
  assert.deepEqual(parseVercel({ balance: "95.50" }), { kind: "credit", amount: 95.5, currency: "USD" })
  assert.deepEqual(parseRunPod({ balanceAmount: 42.18, billingMode: "PREPAID" }), { kind: "credit", amount: 42.18, currency: "USD" })
  assert.deepEqual(parseGenericCredits({ data: { remaining_usd: "8.42" } }), { kind: "credit", amount: 8.42, currency: "USD" })
  assert.deepEqual(parseGenericCredits({ balance: "5.00" }), { kind: "credit", amount: 5, currency: "USD" })
})

test("New API and One API gateway shapes", () => {
  const limited = { data: { object: "token_usage", total_granted: 5000000, total_used: 1000000, total_available: 4000000, unlimited_quota: false } }
  assert.deepEqual(parseNewApiToken(limited), { kind: "credit", amount: null, quota: 4000000 })
  assert.deepEqual(parseNewApiToken({ data: { object: "token_usage", unlimited_quota: true, user_quota: { total_available: 4250000 } } }), { kind: "credit", amount: null, quota: 4250000 })
  assert.deepEqual(parseNewApiToken({ data: { object: "token_usage", unlimited_quota: true, name: "key-name" } }), { kind: "plan", planName: null })
  assert.deepEqual(parseNewApiUnit({ data: { quota_per_unit: 500000 } }), { perUnit: 500000, rate: 1, currency: "USD" })
  assert.deepEqual(parseNewApiUnit({ data: { quota_per_unit: 1000, quota_display_type: "CNY", usd_exchange_rate: 7.2 } }), { perUnit: 1000, rate: 7.2, currency: "CNY" })
  assert.equal(parseOneApiLimit({ hard_limit_usd: 10 }), 10)
  assert.deepEqual(parseOneApiUsage(10, { total_usage: 158 }), { kind: "credit", amount: 8.42, currency: "USD" })
})

test("An unrecognized answer is unknown, never zero", () => {
  for (const reader of [parseOpenUncensored, parseOpenScale, parseOpenRouterCredits, parseOpenRouterKey, parseDeepSeek, parseMoonshot, parseSiliconFlow, parseNovita, parseVercel, parseRunPod, parseGenericCredits, parseNewApiToken, parseOneApiLimit]) {
    for (const body of [null, {}, [], "<html>", { error: "no" }, { data: {} }]) assert.equal(reader(body), null)
  }
})

test("A known provider is read at its own HTTPS host and the key is never in the row", async () => {
  const { fetchImpl, calls } = server({ "https://api.openuncensored.com/v1/credits": { data: { remaining_usd: "8.42", currency: "USD" } } })
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const ctx = ctxOf([provider("openuncensored", "OpenUncensored", "https://api.openuncensored.com/v1", "secret-key-123")])
  const rows = await credits.list(ctx, { fresh: true })
  assert.equal(calls.length, 1)
  assert.equal(calls[0].url, "https://api.openuncensored.com/v1/credits")
  assert.equal(calls[0].headers.authorization, "Bearer secret-key-123")
  assert.equal(calls[0].redirect, "error")
  assert.deepEqual(rows, [{
    provider: "openuncensored", name: "OpenUncensored", group: "openuncensored", kind: "credit", state: "ok",
    balance: { left: 8.42, currency: "USD" }, plan: null, note: null,
    billingUrl: "https://openuncensored.com/credits", checkedAt: NOW,
  }])
  assert.equal(JSON.stringify(rows).includes("secret-key-123"), false)
})

test("A custom host is never sent the key for a known provider", async () => {
  const { fetchImpl, calls } = server({})
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const ctx = ctxOf([provider("openuncensored", "OpenUncensored", "https://gateway.example/v1", "secret-key-123")])
  const [row] = await credits.list(ctx, { fresh: true })
  assert.equal(row.kind, "not-offered")
  assert.equal(row.note, "Balance isn't available with an API key")
  assert.ok(calls.length > 0)
  assert.ok(calls.every((call) => new URL(call.url).hostname === "gateway.example"))
  assert.equal(calls.some((call) => call.url.includes("openuncensored")), false)
})

test("A public non-HTTPS address gets a not-offered row and no request", async () => {
  const { fetchImpl, calls } = server({})
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const ctx = ctxOf([provider("remote", "Remote", "http://gateway.example/v1", "remote-key")])
  const [row] = await credits.list(ctx, { fresh: true })
  assert.equal(row.kind, "not-offered")
  assert.equal(row.note, "Balance isn't available over this connection")
  assert.equal(calls.length, 0)
})

test("A local or private-network provider costs nothing, so it gets no row at all", async () => {
  const { fetchImpl, calls } = server({})
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const rows = await credits.list(ctxOf([
    provider("omlx", "OMLX", "http://127.0.0.1:8000/v1", "local-key"),
    provider("ollama", "Ollama", "http://localhost:11434/v1", "local-key-2"),
    provider("lan", "LAN box", "http://192.168.1.20:8000/v1", "lan-key"),
    provider("office", "Office box", "https://10.0.0.4/v1", "office-key"),
    provider("mac", "Mac mini", "http://mac-studio.local:8000/v1", "mac-key"),
    provider("v6", "Loopback v6", "http://[::1]:8000/v1", "v6-key"),
    provider("mapped", "Mapped v4", "http://[::ffff:127.0.0.1]:8000/v1", "mapped-key"),
    provider("mapped-hex", "Mapped v4 hex", "http://[::ffff:7f00:1]:8000/v1", "mapped-hex-key"),
    provider("ula", "Private v6", "https://[fd00::1]/v1", "ula-key"),
  ]), { fresh: true })
  assert.deepEqual(rows, [])
  assert.deepEqual(await creditTargets(ctxOf([provider("omlx", "OMLX", "http://127.0.0.1:8000/v1", "local-key")])), [])
  assert.equal(calls.length, 0)
})

test("Providers without a key balance say so in plain words with a billing link, without a request", async () => {
  const { fetchImpl, calls } = server({})
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const ctx = ctxOf([
    provider("openai", "OpenAI", "https://api.openai.com/v1", "openai-key"),
    provider("anthropic", "Anthropic", "https://api.anthropic.com/v1", "anthropic-key"),
    provider("together", "Together", "https://api.together.xyz/v1", "together-key"),
    provider("xai", "xAI", "https://api.x.ai/v1", "xai-key"),
    provider("siliconflow-cn", "SiliconFlow CN", "https://api.siliconflow.cn/v1", "sf-key"),
    provider("runpod-dedicated", "RunPod Endpoint", "https://abc123.api.runpod.ai/v1", "rp-key"),
  ])
  const rows = await credits.list(ctx, { fresh: true })
  assert.equal(calls.length, 0)
  assert.deepEqual(rows.map((row) => [row.provider, row.kind, row.state]), [
    ["openai", "not-offered", "unavailable"], ["anthropic", "not-offered", "unavailable"],
    ["together", "not-offered", "unavailable"], ["xai", "not-offered", "unavailable"],
    ["siliconflow-cn", "not-offered", "unavailable"], ["runpod-dedicated", "not-offered", "unavailable"],
  ])
  for (const row of rows) {
    assert.equal(row.balance, null)
    assert.equal(row.plan, null)
    assert.ok(row.note && row.billingUrl.startsWith("https://"))
  }
  assert.equal(rows.find((row) => row.provider === "xai").note, "Balance needs an xAI management key")
  assert.equal(rows.find((row) => row.provider === "openai").billingUrl, "https://platform.openai.com/settings/organization/billing/overview")
})

test("OpenScale plan and credit rows share one group, read each key's wallet and plan size, and low plan balances stay plain", async () => {
  const wallets = {
    "sk-openscale-payg-fixture": { balanceUusd: 993448, spent24hUusd: 0, planCovered: false },
    "sk-openscale-plan-fixture": { balanceUusd: 993448, spent24hUusd: 0, planCovered: false },
    "sk-openscale-plan-two-fixture": { balanceUusd: 1000000, spent24hUusd: 0, planCovered: true },
    "sk-openscale-plan-low-fixture": { balanceUusd: 50000, spent24hUusd: 0, planCovered: false },
  }
  const tiers = {
    "sk-openscale-payg-fixture": "Crew",
    "sk-openscale-plan-fixture": "Crew",
    "sk-openscale-plan-two-fixture": "Pro",
    "sk-openscale-plan-low-fixture": "Enterprise",
  }
  const calls = []
  const fetchImpl = async (url, init = {}) => {
    calls.push(url)
    const key = String(init.headers?.authorization ?? "").replace(/^Bearer /, "")
    const path = new URL(url).pathname
    if (path === "/api/cli/balance") return wallets[key] ? response(wallets[key]) : response({ error: "unauthorized" }, 401)
    if (path === "/api/cli/limits") return response({ ...(tiers[key] ? { plan: tiers[key] } : {}), limits: {} })
    return response({ error: "not found" }, 404)
  }
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const ctx = ctxOf([
    provider("openscale", "OpenScale (pay as you go)", "https://api.openscale.so/v1", "sk-openscale-payg-fixture"),
    provider("openscale-plan", "OpenScale 1", "https://api.openscale.so/v1", "sk-openscale-plan-fixture"),
    provider("openscale-plan-2", "OpenScale 2", "https://api.openscale.so/v1", "sk-openscale-plan-two-fixture"),
  ])
  const rows = await credits.list(ctx, { fresh: true })
  assert.deepEqual(rows.map((row) => [row.provider, row.kind, row.state, row.group, row.balance, row.plan, row.note]), [
    ["openscale", "credit", "near", "openscale", { left: 0.993448, currency: "USD" }, null, null],
    ["openscale-plan", "plan", "ok", "openscale", { left: 0.993448, currency: "USD" }, { name: "Plan" }, null],
    ["openscale-plan-2", "plan", "ok", "openscale", { left: 1, currency: "USD" }, { name: "Plan" }, null],
  ])
  assert.deepEqual(await credits.planAgents(ctx), { "openscale-plan": 16, "openscale-plan-2": 8 })
  assert.ok(calls.some((url) => url === "https://api.openscale.so/api/cli/limits"))

  // A low wallet on a plan stays plain ok, never near or reached, because the plan does not need it.
  const [low] = await createCredits({ fetchImpl, now: () => NOW }).list(ctxOf([
    provider("openscale-plan", "OpenScale 1", "https://api.openscale.so/v1", "sk-openscale-plan-low-fixture"),
  ]), { fresh: true })
  assert.deepEqual([low.kind, low.state, low.balance.left, low.plan.name], ["plan", "ok", 0.05, "Plan"])

  // The plan key prefix identifies a plan even when the provider id is not openscale-plan.
  const [byKey] = await createCredits({ fetchImpl, now: () => NOW }).list(ctxOf([
    provider("crew", "Crew", "https://api.openscale.so/v1", "sk-openscale-plan-fixture"),
  ]), { fresh: true })
  assert.deepEqual([byKey.kind, byKey.state, byKey.group, byKey.balance, byKey.plan], ["plan", "ok", "openscale", { left: 0.993448, currency: "USD" }, { name: "Plan" }])
  assert.equal(byKey.billingUrl, "https://app.openscale.so/credits")

  // And the openscale-plan provider id stays a plan, even with an ordinary key shape,
  // a different configured host, no baseURL, or a non-HTTPS address.
  const byId = await createCredits({ fetchImpl, now: () => NOW }).list(ctxOf([
    provider("openscale-plan", "OpenScale 1", "https://api.openscale.so/v1", "fixture-key"),
    provider("openscale-plan", "OpenScale 1", "https://proxy.example/v1", "fixture-key-2"),
    provider("openscale-plan", "OpenScale 1", null, "fixture-key-3"),
    provider("openscale-plan", "OpenScale 1", "http://public.example/v1", "fixture-key-4"),
    provider("crew", "Crew", "http://public.example/v1", "sk-openscale-plan-fixture"),
  ]), { fresh: true })
  for (const row of byId) {
    assert.deepEqual([row.kind, row.state, row.group, row.plan, row.note], ["plan", "ok", "openscale", { name: "Plan" }, null])
    assert.equal(row.billingUrl, "https://app.openscale.so/credits")
  }
})

test("OpenRouter uses account credits, then falls back to a key budget when credits aren't allowed", async () => {
  const first = server({
    "https://openrouter.ai/api/v1/credits": { data: { total_credits: 20, total_usage: 11.58 } },
    "https://openrouter.ai/api/v1/key": { data: { limit: 10, limit_remaining: 4 } },
  })
  let credits = createCredits({ fetchImpl: first.fetchImpl, now: () => NOW })
  let rows = await credits.list(ctxOf([provider("openrouter", "OpenRouter", "https://openrouter.ai/api/v1", "or-key")]), { fresh: true })
  assert.equal(rows[0].balance.left, 8.42)
  assert.equal(first.calls.length, 1)

  const second = server({
    "https://openrouter.ai/api/v1/credits": { status: 403, body: { error: "management key required" } },
    "https://openrouter.ai/api/v1/key": { data: { limit: 10, limit_remaining: 4, usage: 6 } },
  })
  credits = createCredits({ fetchImpl: second.fetchImpl, now: () => NOW })
  rows = await credits.list(ctxOf([provider("openrouter", "OpenRouter", "https://openrouter.ai/api/v1", "or-key")]), { fresh: true })
  assert.equal(rows[0].balance.left, 4)
  assert.deepEqual(second.calls.map((call) => new URL(call.url).pathname), ["/api/v1/credits", "/api/v1/key"])
})

test("OpenRouter reads a zero-dollar key budget as reached, not unavailable", async () => {
  assert.deepEqual(parseOpenRouterKey({ data: { limit: 0, limit_remaining: 0, usage: 0 } }), { kind: "credit", amount: 0, currency: "USD" })
  const { fetchImpl, calls } = server({
    "https://openrouter.ai/api/v1/credits": { status: 403, body: { error: "management key required" } },
    "https://openrouter.ai/api/v1/key": { data: { limit: 0, limit_remaining: 0, usage: 0 } },
  })
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const [row] = await credits.list(ctxOf([provider("openrouter", "OpenRouter", "https://openrouter.ai/api/v1", "or-key")]), { fresh: true })
  assert.equal(row.kind, "credit")
  assert.equal(row.state, "reached")
  assert.deepEqual(row.balance, { left: 0, currency: "USD" })
  assert.deepEqual(calls.map((call) => new URL(call.url).pathname), ["/api/v1/credits", "/api/v1/key"])
})

test("OpenRouter without credits permission reads a new key budget on the next refresh", async () => {
  let at = NOW
  let keyBody = { data: { limit: null, usage: 1 } }
  const { fetchImpl, calls } = server({
    "https://openrouter.ai/api/v1/credits": { status: 403, body: { error: "management key required" } },
    "https://openrouter.ai/api/v1/key": () => keyBody,
  })
  const credits = createCredits({ fetchImpl, now: () => at })
  const ctx = ctxOf([provider("openrouter", "OpenRouter", "https://openrouter.ai/api/v1", "or-key")])
  let [row] = await credits.list(ctx, { fresh: true })
  assert.equal(row.kind, "not-offered")
  const requests = calls.length

  keyBody = { data: { limit: 10, limit_remaining: 4, usage: 6 } }
  at += 24 * HOUR
  ;[row] = await credits.list(ctx, { fresh: true })
  assert.equal(row.kind, "credit")
  assert.deepEqual(row.balance, { left: 4, currency: "USD" })
  assert.ok(calls.length > requests, "the earlier answer did not cache the row forever")
})

test("OpenRouter keeps the last balance during a temporary credits endpoint outage", async () => {
  let at = NOW
  let creditsStatus = 200
  const { fetchImpl } = server({
    "https://openrouter.ai/api/v1/credits": () => creditsStatus === 200
      ? { data: { total_credits: 20, total_usage: 2 } }
      : { status: creditsStatus, body: { error: "temporarily unavailable" } },
    "https://openrouter.ai/api/v1/key": { data: { limit: null, usage: 1 } },
  })
  const credits = createCredits({ fetchImpl, now: () => at })
  const ctx = ctxOf([provider("openrouter", "OpenRouter", "https://openrouter.ai/api/v1", "or-key")])
  let [row] = await credits.list(ctx, { fresh: true })
  assert.deepEqual(row.balance, { left: 18, currency: "USD" })
  const checkedAt = row.checkedAt

  for (const status of [503, 429]) {
    creditsStatus = status
    at += 10_000
    ;[row] = await credits.list(ctx, { fresh: true })
    assert.equal(row.kind, "credit")
    assert.deepEqual(row.balance, { left: 18, currency: "USD" })
    assert.equal(row.checkedAt, checkedAt)
  }
})

test("A New API gateway is recognized by its token_usage shape and quota_per_unit", async () => {
  const { fetchImpl, calls } = server({
    "https://gateway.example/api/usage/token/": { code: true, data: { object: "token_usage", total_granted: 5000000, total_used: 750000, total_available: 4250000, unlimited_quota: false } },
    "https://gateway.example/api/status": { success: true, data: { quota_per_unit: 500000 } },
  })
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const [row] = await credits.list(ctxOf([provider("my-gateway", "My Gateway", "https://gateway.example/v1", "gw-key")]), { fresh: true })
  assert.equal(row.kind, "credit")
  assert.equal(row.balance.left, 8.5)
  assert.equal(row.balance.currency, "USD")
  assert.ok(calls.every((call) => new URL(call.url).hostname === "gateway.example"))
})

test("A New API unlimited site wallet is read, and an unlimited key without a wallet becomes a flat plan", async () => {
  const wallet = server({
    "https://gateway.example/api/usage/token/": { data: { object: "token_usage", unlimited_quota: true, user_quota: { total_available: 4250000 } } },
    "https://gateway.example/api/status": { data: { quota_per_unit: 500000 } },
  })
  let credits = createCredits({ fetchImpl: wallet.fetchImpl, now: () => NOW })
  let [row] = await credits.list(ctxOf([provider("gw", "Gateway", "https://gateway.example/v1", "gw-key")]), { fresh: true })
  assert.equal(row.balance.left, 8.5)

  const flat = server({ "https://gateway.example/api/usage/token/": { data: { object: "token_usage", unlimited_quota: true } } })
  credits = createCredits({ fetchImpl: flat.fetchImpl, now: () => NOW })
  ;[row] = await credits.list(ctxOf([provider("gw", "Gateway Unlimited", "https://gateway.example/v1", "gw-key")]), { fresh: true })
  assert.equal(row.kind, "plan")
  assert.deepEqual(row.plan, { name: "Plan" })
  assert.equal(row.note, null)
  assert.equal(row.balance, null)

  const named = server({ "https://gateway.example/api/usage/token/": { data: { object: "token_usage", unlimited_quota: true, planName: "Team Plan" } } })
  credits = createCredits({ fetchImpl: named.fetchImpl, now: () => NOW })
  ;[row] = await credits.list(ctxOf([provider("gw", "Gateway", "https://gateway.example/v1", "gw-key")]), { fresh: true })
  assert.deepEqual([row.kind, row.plan, row.note], ["plan", { name: "Team Plan" }, "No token limit"])
})

test("An old One API gateway reads subscription and usage", async () => {
  const { fetchImpl, calls } = server({
    "https://one.example/api/usage/token/": { status: 404, body: {} },
    "https://one.example/v1/credits": { status: 404, body: {} },
    "https://one.example/v1/dashboard/billing/subscription": { hard_limit_usd: 10 },
    "https://one.example/v1/dashboard/billing/usage": { total_usage: 158 },
  })
  // The query string carries the date range; match the pathname regardless of it.
  const fetchWithPaths = (url, init) => {
    if (/\/dashboard\/billing\/usage\?/.test(url)) return fetchImpl("https://one.example/v1/dashboard/billing/usage", init)
    return fetchImpl(url, init)
  }
  const credits = createCredits({ fetchImpl: fetchWithPaths, now: () => NOW })
  const [row] = await credits.list(ctxOf([provider("one", "One API", "https://one.example/v1", "one-key")]), { fresh: true })
  assert.equal(row.kind, "credit")
  assert.equal(row.balance.left, 8.42)
  assert.ok(calls.every((call) => new URL(call.url).hostname === "one.example"))
})

test("Generic /v1/credits shape works on an unknown HTTPS gateway", async () => {
  const { fetchImpl, calls } = server({
    "https://credits.example/v1/credits": { balance: "8.42" },
  })
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const [row] = await credits.list(ctxOf([provider("custom", "Custom", "https://credits.example/v1", "custom-key")]), { fresh: true })
  assert.equal(row.kind, "credit")
  assert.equal(row.balance.left, 8.42)
  assert.ok(calls.every((call) => new URL(call.url).hostname === "credits.example"))
})

test("A provider with no recognizable balance shape gets a not-offered row and isn't probed again at once", async () => {
  let at = NOW
  const { fetchImpl, calls } = server({})
  const credits = createCredits({ fetchImpl, now: () => at })
  const ctx = ctxOf([provider("unknown", "Unknown", "https://unknown.example/v1", "unknown-key")])
  const [first] = await credits.list(ctx, { fresh: true })
  assert.equal(first.kind, "not-offered")
  assert.equal(first.state, "unavailable")
  assert.equal(first.note, "Balance isn't available with an API key")
  assert.equal(first.billingUrl, null)
  const requests = calls.length
  await credits.list(ctx, { fresh: true })
  assert.equal(calls.length, requests, "a negative probe is cached")
  at += 31 * 60_000
  await credits.list(ctx, { fresh: true })
  assert.ok(calls.length > requests, "it tries again after the cache period")
})

test("Network and auth failures are temporary unknown rows, not 'not offered'", async () => {
  const offline = server({
    "https://down.example/api/usage/token/": "network", "https://down.example/v1/credits": "network",
    "https://down.example/v1/dashboard/billing/subscription": "network", "https://down.example/dashboard/billing/subscription": "network",
  })
  let credits = createCredits({ fetchImpl: offline.fetchImpl, now: () => NOW })
  let [row] = await credits.list(ctxOf([provider("down", "Down", "https://down.example/v1", "k")]), { fresh: true })
  assert.equal(row.kind, "unknown")
  assert.equal(row.state, "unknown")
  assert.equal(row.note, "Couldn't check balance")
  assert.equal(row.checkedAt, null)

  const denied = server({
    "https://denied.example/api/usage/token/": { status: 401, body: {} },
    "https://denied.example/v1/credits": { status: 401, body: {} },
    "https://denied.example/v1/dashboard/billing/subscription": { status: 401, body: {} },
  })
  credits = createCredits({ fetchImpl: denied.fetchImpl, now: () => NOW })
  ;[row] = await credits.list(ctxOf([provider("denied", "Denied", "https://denied.example/v1", "k")]), { fresh: true })
  assert.equal(row.kind, "unknown")
  assert.equal(row.note, "Couldn't check balance")
})

test("Opening the page again shows a refill, and cached reads stay quiet", async () => {
  let at = NOW
  let amount = "8.42"
  const { fetchImpl, calls } = server({
    "https://api.openuncensored.com/v1/credits": () => ({ data: { remaining_usd: amount, currency: "USD" } }),
  })
  const credits = createCredits({ fetchImpl, now: () => at })
  const ctx = ctxOf([provider("openuncensored", "OpenUncensored", "https://api.openuncensored.com/v1", "key")])
  let [row] = await credits.list(ctx, { fresh: true })
  assert.equal(row.balance.left, 8.42)
  assert.equal(row.state, "ok")
  assert.equal(calls.length, 1)

  amount = "12.00"
  at += 10_000
  ;[row] = await credits.list(ctx, { fresh: false })
  assert.equal(row.balance.left, 8.42, "ordinary polling uses the cache")
  assert.equal(calls.length, 1)

  ;[row] = await credits.list(ctx, { fresh: true })
  assert.equal(row.balance.left, 12)
  assert.equal(row.checkedAt, at)
  assert.equal(calls.length, 2)

  amount = "4.00"
  at += 10_000
  ;[row] = await credits.list(ctx, { fresh: true })
  assert.equal(row.state, "near")
  amount = "0"
  at += 10_000
  ;[row] = await credits.list(ctx, { fresh: true })
  assert.equal(row.state, "reached")
  assert.ok(LOW_BALANCE > 0)
})

test("A failed refresh keeps the last good reading, and never errors with the key", async () => {
  let fail = false
  const { fetchImpl } = server({
    "https://api.openuncensored.com/v1/credits": () => {
      if (fail) return "network"
      return { data: { remaining_usd: "8.42", currency: "USD" } }
    },
  })
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const ctx = ctxOf([provider("openuncensored", "OpenUncensored", "https://api.openuncensored.com/v1", "secret-key")])
  await credits.list(ctx, { fresh: true })
  fail = true
  const [row] = await credits.list(ctx, { fresh: true })
  assert.equal(row.kind, "credit")
  assert.equal(row.balance.left, 8.42)
  assert.equal(row.checkedAt, NOW)
  assert.equal(JSON.stringify(row).includes("secret-key"), false)
})

test("Connected API-key providers are found through config keys and env connections; OAuth and disabled providers are skipped", async () => {
  const ctx = ctxOf([
    provider("direct", "Direct", "https://direct.example/v1", "direct-key"),
    provider("envprov", "Env Provider", "https://env.example/v1", null),
    provider("oauth", "OAuth Provider", "https://oauth.example/v1", null),
    { ...provider("disabled", "Disabled", "https://disabled.example/v1", "disabled-key"), activation: "disabled" },
    provider("opencode", "OpenCode", "https://opencode.ai/inference/v1", "built-in-key"),
  ], {
    envprov: { resolve: { type: "key", key: "env-secret" } },
    oauth: { resolve: { type: "oauth", access: "oauth-token" } },
  })
  const targets = await creditTargets(ctx, { exclude: new Set(["opencode"]) })
  assert.deepEqual(targets.map((target) => [target.provider, target.name, target.key]), [
    ["direct", "Direct", "direct-key"],
    ["envprov", "Env Provider", "env-secret"],
  ])
  const credits = createCredits({ fetchImpl: server({}).fetchImpl, now: () => NOW })
  const rows = await credits.list(ctx, { fresh: true, exclude: new Set(["opencode"]) })
  assert.deepEqual(rows.map((row) => row.provider), ["direct", "envprov"])
})

test("A provider named like a known vendor still uses a custom host's probes, and id fallback only applies without an address", async () => {
  const calls = []
  const { fetchImpl } = server({}, calls)
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const rows = await credits.list(ctxOf([
    provider("openai", "My OpenAI-compatible gateway", "https://custom.example/v1", "k"),
    provider("openai-voice", "OpenAI Voice", null, "k2"),
  ]), { fresh: true })
  assert.equal(rows[0].provider, "openai")
  assert.equal(rows[0].kind, "not-offered")
  assert.ok(calls.length > 0 && calls.every((call) => new URL(call.url).hostname === "custom.example"))
  assert.equal(rows[1].kind, "not-offered")
  assert.equal(rows[1].billingUrl, "https://platform.openai.com/settings/organization/billing/overview")
})

test("A New API unit lookup failure keeps the last good reading", async () => {
  let failStatus = false
  const { fetchImpl } = server({
    "https://gateway.example/api/usage/token/": { data: { object: "token_usage", total_available: 1000 } },
    "https://gateway.example/api/status": () => failStatus
      ? "network"
      : { data: { quota_per_unit: 1000, quota_display_type: "CNY", usd_exchange_rate: 7.2 } },
  })
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const ctx = ctxOf([provider("gateway", "Gateway", "https://gateway.example/v1", "gateway-key")])
  const [first] = await credits.list(ctx, { fresh: true })
  assert.equal(first.kind, "credit")
  assert.deepEqual(first.balance, { left: 7.2, currency: "CNY" })

  failStatus = true
  const [during] = await credits.list(ctx, { fresh: true })
  assert.equal(during.kind, "credit")
  assert.deepEqual(during.balance, { left: 7.2, currency: "CNY" })
  assert.equal(during.checkedAt, first.checkedAt)

  failStatus = false
  const [after] = await credits.list(ctx, { fresh: true })
  assert.deepEqual(after.balance, { left: 7.2, currency: "CNY" })
  assert.equal(after.state, "ok")
})

test("A mix of 404 and network failure is unknown, not not-offered", async () => {
  let fail = true
  const { fetchImpl, calls } = server({
    "https://mixed.example/api/usage/token/": { status: 404, body: {} },
    "https://mixed.example/v1/credits": () => fail ? "network" : { balance: "7.50" },
  })
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const ctx = ctxOf([provider("mixed", "Mixed", "https://mixed.example/v1", "mixed-key")])
  const [row] = await credits.list(ctx, { fresh: true })
  assert.equal(row.kind, "unknown")
  assert.equal(row.state, "unknown")
  assert.equal(row.note, "Couldn't check balance")
  assert.equal(row.checkedAt, null)
  assert.ok(calls.length >= 2)
  fail = false
  const [retry] = await credits.list(ctx, { fresh: true })
  assert.equal(retry.kind, "credit")
  assert.equal(retry.balance.left, 7.5)
})

test("Two projects with different keys for one provider keep separate cached balances", async () => {
  const auths = []
  const { fetchImpl } = server({
    "https://api.openuncensored.com/v1/credits": (url, init) => {
      const key = init.headers.authorization.split(" ")[1]
      auths.push(key)
      return { body: { data: { remaining_usd: key === "project-a-key" ? "9.00" : "2.50", currency: "USD" } } }
    },
  })
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const a = ctxOf([provider("openuncensored", "OpenUncensored", "https://api.openuncensored.com/v1", "project-a-key")])
  const b = ctxOf([provider("openuncensored", "OpenUncensored", "https://api.openuncensored.com/v1", "project-b-key")])
  const [rowA] = await credits.list(a, { fresh: true })
  assert.equal(rowA.balance.left, 9)
  // An ordinary poll for the second project must not reuse the first project's row.
  const [uncachedB] = await credits.list(b, { fresh: false })
  assert.notEqual(uncachedB.balance?.left, 9)
  const [rowB] = await credits.list(b, { fresh: true })
  assert.equal(rowB.balance.left, 2.5)
  assert.deepEqual(auths.slice(0, 2), ["project-a-key", "project-b-key"])
  assert.equal(JSON.stringify([rowA, rowB]).includes("project-a-key"), false)
  assert.equal(JSON.stringify([rowA, rowB]).includes("project-b-key"), false)
  const [cachedA] = await credits.list(a, { fresh: false })
  const [cachedB] = await credits.list(b, { fresh: false })
  assert.deepEqual([cachedA.balance.left, cachedB.balance.left], [9, 2.5])

  // Simultaneous fresh reads don't join each other's request either.
  const before = auths.length
  const both = await Promise.all([credits.list(a, { fresh: true }), credits.list(b, { fresh: true })])
  assert.deepEqual(both.map((rows) => rows[0].balance.left), [9, 2.5])
  assert.deepEqual(auths.slice(before).sort(), ["project-a-key", "project-b-key"])
})

test("Credential changes forget cached rows", async () => {
  let amount = "1.00"
  const { fetchImpl } = server({
    "https://api.openuncensored.com/v1/credits": () => ({ data: { remaining_usd: amount, currency: "USD" } }),
  })
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const ctx = ctxOf([provider("openuncensored", "OpenUncensored", "https://api.openuncensored.com/v1", "key")])
  let [row] = await credits.list(ctx, { fresh: true })
  assert.equal(row.balance.left, 1)
  amount = "7.00"
  credits.forget("openuncensored")
  ;[row] = await credits.list(ctx, { fresh: true })
  assert.equal(row.balance.left, 7)
})
test("learned plan sizes stay scoped to each folder's key for the same provider id", async () => {
  const lite = { balanceUusd: 100000, planCovered: false }
  const crew = { balanceUusd: 200000, planCovered: false }
  const fetchImpl = async (url, init = {}) => {
    const key = String(init.headers?.authorization ?? "").replace(/^Bearer /, "")
    const path = new URL(url).pathname
    if (path === "/api/cli/balance") return response(key === "key-lite" ? lite : crew)
    if (path === "/api/cli/limits") return response({ plan: key === "key-lite" ? "Lite" : "Crew" })
    return response({ error: "not found" }, 404)
  }
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const liteCtx = ctxOf([provider("openscale-plan", "Lite account", "https://api.openscale.so/v1", "key-lite")])
  const crewCtx = ctxOf([provider("openscale-plan", "Crew account", "https://api.openscale.so/v1", "key-crew")])
  await credits.list(liteCtx, { fresh: true })
  await credits.list(crewCtx, { fresh: true })
  assert.deepEqual(await credits.planAgents(liteCtx), { "openscale-plan": 2 })
  assert.deepEqual(await credits.planAgents(crewCtx), { "openscale-plan": 16 })
  // The cached Lite folder still sees its own key's plan size after the Crew folder refreshed.
  const cached = await credits.list(liteCtx, { fresh: false })
  assert.equal(cached[0].balance.left, 0.1)
  assert.deepEqual(await credits.planAgents(liteCtx), { "openscale-plan": 2 })
})
test("a failed refresh keeps the last learned plan size and wallet", async () => {
  let fail = false
  const fetchImpl = async (url) => {
    if (fail) return response({ error: "unavailable" }, 503)
    const path = new URL(url).pathname
    if (path === "/api/cli/balance") return response({ balanceUusd: 100000, planCovered: false })
    if (path === "/api/cli/limits") return response({ plan: "Lite" })
    return response({ error: "not found" }, 404)
  }
  const credits = createCredits({ fetchImpl, now: () => NOW })
  const ctx = ctxOf([provider("openscale-plan", "OpenScale 1", "https://api.openscale.so/v1", "key-lite")])
  const first = await credits.list(ctx, { fresh: true })
  assert.deepEqual([first[0].balance.left, await credits.planAgents(ctx)], [0.1, { "openscale-plan": 2 }])

  fail = true
  const second = await credits.list(ctx, { fresh: true })
  assert.deepEqual([second[0].kind, second[0].state, second[0].balance.left], ["plan", "ok", 0.1])
  assert.deepEqual(await credits.planAgents(ctx), { "openscale-plan": 2 })
})
test("a due plan refresh picks up a changed plan tier on the same key", async () => {
  let tier = "Crew"
  let now = NOW
  const fetchImpl = async (url) => {
    const path = new URL(url).pathname
    if (path === "/api/cli/balance") return response({ balanceUusd: 100000, planCovered: false })
    if (path === "/api/cli/limits") return response({ plan: tier })
    return response({ error: "not found" }, 404)
  }
  const credits = createCredits({ fetchImpl, now: () => now })
  const ctx = ctxOf([provider("openscale-plan", "OpenScale 1", "https://api.openscale.so/v1", "key-plan")])
  assert.deepEqual(await credits.planAgents(ctx, { probe: true }), { "openscale-plan": 16 })

  tier = "Lite"
  now += 6 * 60 * 1000
  assert.deepEqual(await credits.planAgents(ctx, { probe: true }), { "openscale-plan": 2 })
})
