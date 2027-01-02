// API credit balances for connected pay-as-you-go providers.
// The key is only ever sent over HTTPS to the provider's own configured host.
// A known provider uses its documented balance endpoint; any other provider is checked
// with a small set of common OpenAI-compatible shapes on that same host.
// Shapes and endpoints learned from @slkiser/opencode-quota 6.6.0 (MIT) for OpenRouter and DeepSeek.

import { createHash } from "node:crypto"
import { isIP } from "node:net"

const SECOND = 1000
const MINUTE = 60 * SECOND
const REQUEST_TIMEOUT = 8 * SECOND
const CREDIT_FRESH = 5 * MINUTE
const NOT_OFFERED_RETRY = 30 * MINUTE
const ERROR_RETRY = 30 * SECOND
/** A credit balance at or below this many currency units is shown as low (amber). */
export const LOW_BALANCE = 5
const DEFAULT_NOTE = "Balance isn't available with an API key"
const OPENSCALE_BILLING_URL = "https://app.openscale.so/credits"
const OPENSCALE_PLAN_PREFIX = "sk-openscale-plan-"
const LOCAL_NOTE = "Balance isn't available over this connection"
const CHECKING_NOTE = "Checking balance…"
const ERROR_NOTE = "Couldn't check balance"

const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value)
const number = (value) => {
  const parsed = typeof value === "string" && value.trim() ? Number(value) : value
  return typeof parsed === "number" && Number.isFinite(parsed) ? parsed : null
}
const round = (value) => Math.round(value * 1e6) / 1e6
const currencyOf = (value, fallback = "USD") => {
  const text = typeof value === "string" ? value.trim().toUpperCase() : ""
  return /^[A-Z]{3}$/.test(text) ? text : fallback
}
const rows = (value) => Array.isArray(value) ? value : value?.data ?? []

// Parsers ---------------------------------------------------------------

export function parseOpenUncensored(body) {
  const data = isObject(body?.data) ? body.data : body
  if (!isObject(data)) return null
  let left = number(data.remaining_usd)
  if (left === null) {
    const balance = number(data.balance_usd)
    const pending = number(data.pending_usage_usd) ?? 0
    if (balance !== null) left = balance - pending
  }
  return left === null ? null : { kind: "credit", amount: round(left), currency: currencyOf(data.currency) }
}

export const OPEN_SCALE_PLAN_AGENTS = Object.freeze({ lite: 2, plus: 4, pro: 8, crew: 16 })

export function parseOpenScale(body, { plan = false } = {}) {
  const data = isObject(body?.data) ? body.data : body
  if (!isObject(data)) return null
  // The endpoint only says the plan covers usage; it names no plan and no token limit.
  // A plan key reports its pay-as-you-go wallet here with planCovered false, so plan keys
  // are identified by the provider id or key prefix before the response is read.
  if (plan || data.planCovered === true) return { kind: "plan", planName: null }
  const micro = number(data.balanceUusd)
  return micro === null ? null : { kind: "credit", amount: round(micro / 1e6), currency: "USD" }
}

/** The wallet balance in /api/cli/balance, for both pay-as-you-go and plan keys. */
export function parseOpenScaleWallet(body) {
  const data = isObject(body?.data) ? body.data : body
  if (!isObject(data)) return null
  const micro = number(data.balanceUusd)
  return micro === null ? null : { amount: round(micro / 1e6), currency: "USD" }
}

/** The plan tier in /api/cli/limits; Lite/Plus/Pro/Crew map to 2/4/8/16 agents at once. */
export function parseOpenScaleLimits(body) {
  const data = isObject(body?.data) ? body.data : body
  if (!isObject(data)) return null
  const plan = typeof data.plan === "string" ? data.plan.trim() : ""
  const agentsAtOnce = OPEN_SCALE_PLAN_AGENTS[plan.toLowerCase()] ?? number(data.agentsAtOnce) ?? null
  return { planName: plan || null, agentsAtOnce: Number.isSafeInteger(agentsAtOnce) && agentsAtOnce > 0 ? agentsAtOnce : null }
}

export function parseOpenRouterCredits(body) {
  const data = isObject(body?.data) ? body.data : body
  if (!isObject(data)) return null
  const total = number(data.total_credits)
  const used = number(data.total_usage)
  return total === null || used === null ? null : { kind: "credit", amount: round(total - used), currency: "USD" }
}

export function parseOpenRouterKey(body) {
  const data = isObject(body?.data) ? body.data : body
  if (!isObject(data)) return null
  const limit = number(data.limit)
  if (limit === null || limit < 0) return null
  const remaining = number(data.limit_remaining)
  const used = number(data.usage)
  const left = remaining ?? (used === null ? null : limit - used)
  return left === null ? null : { kind: "credit", amount: round(left), currency: "USD" }
}

export function parseDeepSeek(body) {
  if (!isObject(body) || !Array.isArray(body.balance_infos)) return null
  const infos = body.balance_infos.filter((info) => isObject(info) && number(info.total_balance) !== null)
  if (!infos.length) return null
  const info = infos.find((item) => currencyOf(item.currency) === "USD") ?? infos[0]
  return { kind: "credit", amount: round(number(info.total_balance)), currency: currencyOf(info.currency) }
}

export function parseMoonshot(body, currency = "USD") {
  const data = isObject(body?.data) ? body.data : body
  if (!isObject(data)) return null
  let left = number(data.available_balance)
  if (left === null) {
    const cash = number(data.cash_balance)
    const voucher = number(data.voucher_balance)
    if (cash !== null || voucher !== null) left = (cash ?? 0) + (voucher ?? 0)
  }
  return left === null ? null : { kind: "credit", amount: round(left), currency: currencyOf(data.currency, currency) }
}

export function parseSiliconFlow(body, currency = "USD") {
  const data = isObject(body?.data) ? body.data : body
  if (!isObject(data)) return null
  const left = number(data.totalBalance) ?? number(data.balance) ?? number(data.chargeBalance)
  return left === null ? null : { kind: "credit", amount: round(left), currency: currencyOf(data.currency, currency) }
}

export function parseNovita(body) {
  const data = isObject(body?.data) ? body.data : body
  if (!isObject(data)) return null
  const micro = number(data.availableBalance)
  return micro === null ? null : { kind: "credit", amount: round(micro / 10000), currency: "USD" }
}

export function parseVercel(body) {
  const data = isObject(body?.data) ? body.data : body
  if (!isObject(data)) return null
  const left = number(data.balance)
  return left === null ? null : { kind: "credit", amount: round(left), currency: "USD" }
}

export function parseRunPod(body) {
  const data = isObject(body?.data) ? body.data : body
  if (!isObject(data)) return null
  const left = number(data.balanceAmount)
  return left === null ? null : { kind: "credit", amount: round(left), currency: "USD" }
}

/** Common flat shapes: { balance }, { remaining }, { credits }, { data: { remaining_usd } }. */
export function parseGenericCredits(body) {
  if (!isObject(body)) return null
  const roots = [body.data, body].filter(isObject)
  for (const root of roots) {
    const fields = ["remaining_usd", "balance_usd", "remaining", "balance", "credits", "available_balance", "credit_balance"]
    for (const field of fields) {
      const left = number(root[field])
      if (left !== null) {
        if (field === "balance_usd") {
          const pending = number(root.pending_usage_usd) ?? 0
          return { kind: "credit", amount: round(left - pending), currency: currencyOf(root.currency ?? body.currency) }
        }
        return { kind: "credit", amount: round(left), currency: currencyOf(root.currency ?? body.currency) }
      }
    }
  }
  return null
}

/** New API / One API key quota: GET /api/usage/token/. */
export function parseNewApiToken(body) {
  const data = isObject(body?.data) ? body.data : null
  if (!isObject(data) || data.object !== "token_usage") return null
  const unlimited = data.unlimited_quota === true
  const userQuota = isObject(data.user_quota) ? number(data.user_quota.total_available) : null
  if (unlimited) {
    if (userQuota !== null) return { kind: "credit", amount: null, quota: userQuota }
    const plan = [data.planName, data.plan_name].find((name) => typeof name === "string" && name.trim())
    return { kind: "plan", planName: plan ? plan.trim() : null, ...(plan ? { note: "No token limit" } : {}) }
  }
  const available = number(data.total_available)
  if (available !== null) return { kind: "credit", amount: null, quota: available }
  const granted = number(data.total_granted)
  const used = number(data.total_used)
  if (granted !== null && used !== null) return { kind: "credit", amount: null, quota: granted - used }
  return null
}

export function parseNewApiUnit(body) {
  const data = isObject(body?.data) ? body.data : isObject(body) ? body : null
  const perUnit = number(data?.quota_per_unit)
  const per = perUnit !== null && perUnit > 0 ? perUnit : 500000
  const cny = typeof data?.quota_display_type === "string" && data.quota_display_type.toUpperCase() === "CNY"
  const rate = number(data?.usd_exchange_rate)
  return cny && rate !== null && rate > 0 ? { perUnit: per, rate, currency: "CNY" } : { perUnit: per, rate: 1, currency: "USD" }
}

export function parseOneApiLimit(body) {
  const data = isObject(body?.data) ? body.data : body
  if (!isObject(data)) return null
  const hard = number(data.hard_limit_usd)
  return hard === null ? null : hard
}

export function parseOneApiUsage(hard, body) {
  const data = isObject(body?.data) ? body.data : body
  if (!isObject(data)) return null
  const cents = number(data.total_usage)
  return cents === null ? null : { kind: "credit", amount: round(hard - cents / 100), currency: "USD" }
}

// Known hosts -----------------------------------------------------------

function simpleRead(entry) {
  return async ({ get, provider, host }) => {
    const reply = await get(entry.path)
    if (!reply.ok) {
      if (reply.error) return { failure: "network" }
      if (reply.status === 401 || reply.status === 403) return { failure: "unauthorized" }
      return { failure: "unrecognized" }
    }
    const parsed = entry.parse(reply.body, { host, provider })
    return parsed ? { result: parsed } : { failure: "unrecognized" }
  }
}

async function readOpenRouter({ get }) {
  const credits = await get("/api/v1/credits")
  if (credits.ok) {
    const parsed = parseOpenRouterCredits(credits.body)
    if (parsed) return { result: parsed }
  }
  if (credits.error) return { failure: "network" }
  if (credits.status === 401) return { failure: "unauthorized" }
  const temporary = credits.status >= 500 || credits.status === 429 || credits.status === 408
  const key = await get("/api/v1/key")
  if (key.ok) {
    const parsed = parseOpenRouterKey(key.body)
    if (parsed) return { result: parsed }
    // A valid key without a key limit and without account credits permission has no balance to show,
    // unless the credits endpoint itself is having a temporary outage.
    if (isObject(key.body?.data)) return temporary ? { failure: "network" } : { result: { kind: "unavailable", note: DEFAULT_NOTE } }
  }
  if (key.error) return { failure: "network" }
  if (key.status === 401 || key.status === 403) return { failure: "unauthorized" }
  return { failure: "unrecognized" }
}

export const KNOWN = [
  { id: "openuncensored", hosts: ["api.openuncensored.com"], path: "/v1/credits", parse: parseOpenUncensored, billingUrl: "https://openuncensored.com/credits" },
  { id: "openscale", hosts: ["api.openscale.so", "app.openscale.so"], aliases: ["openscale-plan"], read: simpleRead({ path: "/api/cli/balance", parse: parseOpenScale }), billingUrl: OPENSCALE_BILLING_URL },
  { id: "openrouter", hosts: ["openrouter.ai"], read: readOpenRouter, billingUrl: "https://openrouter.ai/settings/credits" },
  { id: "deepseek", hosts: ["api.deepseek.com"], path: "/user/balance", parse: parseDeepSeek, billingUrl: "https://platform.deepseek.com/top_up" },
  { id: "moonshot", hosts: ["api.moonshot.ai"], path: "/v1/users/me/balance", parse: (body) => parseMoonshot(body, "USD"), billingUrl: "https://platform.kimi.ai/console/account" },
  { id: "moonshot", hosts: ["api.moonshot.cn"], path: "/v1/users/me/balance", parse: (body) => parseMoonshot(body, "CNY"), billingUrl: "https://platform.kimi.com/console/account" },
  { id: "siliconflow", hosts: ["api.siliconflow.com"], path: "/v1/user/info", parse: (body) => parseSiliconFlow(body, "USD"), billingUrl: "https://cloud.siliconflow.com/account/billing" },
  { id: "novita", hosts: ["api.novita.ai"], path: "/openapi/v1/billing/balance/detail", parse: parseNovita, billingUrl: "https://novita.ai/billing" },
  { id: "vercel", hosts: ["ai-gateway.vercel.sh"], path: "/v1/credits", parse: parseVercel, billingUrl: "https://vercel.com/dashboard/ai-gateway" },
  { id: "runpod", hosts: ["api.runpod.io"], path: "/v2/billing/balance", parse: parseRunPod, billingUrl: "https://console.runpod.io/user/billing" },
  { id: "siliconflow-cn", hosts: ["api.siliconflow.cn"], notOffered: "SiliconFlow's China balance is on its website", billingUrl: "https://cloud.siliconflow.cn/account/billing" },
  { id: "runpod-endpoint", hosts: ["api.runpod.ai"], subdomains: true, notOffered: "Balance needs a RunPod account key", billingUrl: "https://console.runpod.io/user/billing" },
  { id: "openai", hosts: ["api.openai.com"], aliases: ["openai", "openai-voice"], notOffered: "Balance isn't available with an OpenAI API key", billingUrl: "https://platform.openai.com/settings/organization/billing/overview" },
  { id: "anthropic", hosts: ["api.anthropic.com"], aliases: ["anthropic"], notOffered: "Balance isn't available with an Anthropic API key", billingUrl: "https://platform.claude.com/spending/billing" },
  { id: "together", hosts: ["api.together.xyz", "api.together.ai"], aliases: ["together"], notOffered: "Together doesn't show credit balance through its API", billingUrl: "https://api.together.ai/settings/organization/~current/billing" },
  { id: "xai", hosts: ["api.x.ai"], aliases: ["xai"], notOffered: "Balance needs an xAI management key", billingUrl: "https://console.x.ai" },
  { id: "google", hosts: ["generativelanguage.googleapis.com"], aliases: ["google", "google-ai"], notOffered: "Balance isn't available with a Gemini API key", billingUrl: "https://aistudio.google.com/app/billing" },
  { id: "groq", hosts: ["api.groq.com"], aliases: ["groq"], notOffered: "Balance isn't available with a Groq API key", billingUrl: "https://console.groq.com/settings/billing" },
  { id: "mistral", hosts: ["api.mistral.ai"], aliases: ["mistral"], notOffered: "Balance isn't available with a Mistral API key", billingUrl: "https://console.mistral.ai/billing" },
]

function hostOf(baseURL) {
  try {
    const url = new URL(baseURL)
    return url.hostname.toLowerCase().replace(/\.$/, "")
  } catch {
    return null
  }
}

/** A provider on this machine or a private network costs nothing, so it has no balance row. */
function isLocalHost(host) {
  if (!host) return false
  const name = host.toLowerCase().replace(/^\[|\]$/g, "").replace(/\.$/, "")
  if (name === "localhost" || name.endsWith(".localhost") || name === "host.docker.internal" || name.endsWith(".local")) return true
  // IPv4-mapped IPv6 addresses can appear dotted or in normalized hex form.
  let ip = name
  const mapped = ip.match(/^(?:::ffff:|0:0:0:0:0:ffff:)(.+)$/)
  if (mapped) {
    if (isIP(mapped[1]) === 4) ip = mapped[1]
    else {
      const groups = mapped[1].split(":")
      if (groups.length === 2 && groups.every((part) => /^[0-9a-f]{1,4}$/.test(part))) {
        const [high, low] = groups.map((part) => parseInt(part, 16))
        ip = [high >> 8, high & 255, low >> 8, low & 255].join(".")
      }
    }
  }
  if (isIP(ip) === 4) {
    const [a, b] = ip.split(".").map(Number)
    return a === 0 || a === 10 || a === 127 || (a === 169 && b === 254) ||
      (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) || (a === 100 && b >= 64 && b <= 127)
  }
  if (isIP(ip) === 6) {
    return ip === "::1" || ip === "::" || /^f[cd]/.test(ip) || /^fe[89ab]/.test(ip)
  }
  return false
}

function knownForHost(host) {
  if (!host) return null
  return KNOWN.find((entry) => entry.hosts.some((known) => host === known || (entry.subdomains && host.endsWith("." + known)))) ?? null
}

/** OpenScale Unlimited keys are flat plan keys; their balance endpoint still reports the pay-as-you-go wallet. */
function isOpenScalePlan(target) {
  return target.provider === "openscale-plan" ||
    (typeof target.key === "string" && target.key.startsWith(OPENSCALE_PLAN_PREFIX))
}

function knownForId(id) {
  return KNOWN.find((entry) => entry.id === id || entry.aliases?.includes(id)) ?? null
}

function knownForTarget(target) {
  if (target.baseURL) {
    const host = hostOf(target.baseURL)
    return host ? knownForHost(host) : null
  }
  return knownForId(target.provider)
}

// Requests --------------------------------------------------------------

async function requestJson(origin, path, key, fetchImpl) {
  let url
  try {
    url = new URL(path, origin)
  } catch {
    return { error: "unsafe" }
  }
  if (url.origin !== origin || url.protocol !== "https:") return { error: "unsafe" }
  try {
    const response = await fetchImpl(url.href, {
      method: "GET",
      headers: { authorization: `Bearer ${key}`, accept: "application/json", "user-agent": "opencode" },
      redirect: "error",
      signal: AbortSignal.timeout(REQUEST_TIMEOUT),
    })
    let body = null
    try { body = await response.json() } catch {}
    return { ok: response.ok, status: response.status, body }
  } catch (error) {
    return { error: error?.name === "TimeoutError" || error?.name === "AbortError" ? "timeout" : "network" }
  }
}

async function probeGeneric(target, fetchImpl, now) {
  const origin = new URL(target.baseURL).origin
  const get = (path) => requestJson(origin, path, target.key, fetchImpl)
  const seen = []
  const check = (reply) => {
    if (reply.status !== undefined || reply.error) seen.push(reply)
    return reply
  }

  let reply = check(await get("/api/usage/token/"))
  if (reply.ok) {
    const token = parseNewApiToken(reply.body)
    if (token) {
      if (token.kind === "plan") return { probe: true, result: { kind: "plan", planName: token.planName ?? null, ...(token.note ? { note: token.note } : {}) } }
      const status = check(await get("/api/status"))
      // A temporary unit lookup failure must keep the last good reading, not convert with defaults.
      if (status.error || status.status >= 500 || status.status === 429 || status.status === 408) return { failure: "network" }
      if (status.status === 401 || status.status === 403) return { failure: "unauthorized" }
      const unit = parseNewApiUnit(status.ok ? status.body : null)
      return { probe: true, result: { kind: "credit", amount: round(token.quota / unit.perUnit * unit.rate), currency: unit.currency } }
    }
  }

  reply = check(await get("/v1/credits"))
  if (reply.ok) {
    const parsed = parseGenericCredits(reply.body)
    if (parsed) return { probe: true, result: parsed }
  }

  for (const prefix of ["/v1", ""]) {
    const subscription = check(await get(prefix + "/dashboard/billing/subscription"))
    if (!subscription.ok) {
      if (subscription.status === 401 || subscription.status === 403) break
      continue
    }
    const hard = parseOneApiLimit(subscription.body)
    if (hard === null) continue
    const today = new Date(now).toISOString().slice(0, 10)
    const usage = check(await get(prefix + `/dashboard/billing/usage?start_date=2023-01-01&end_date=${today}`))
    if (usage.ok) {
      const parsed = parseOneApiUsage(hard, usage.body)
      if (parsed) return { probe: true, result: parsed }
    }
  }

  const statuses = seen.map((item) => item.status).filter((status) => status !== undefined)
  // A partial network failure means balance support wasn't ruled out, even if another route answered 404.
  if (seen.some((item) => item.error)) return { failure: "network" }
  if (statuses.some((status) => status === 401 || status === 403)) return { failure: "unauthorized" }
  if (statuses.some((status) => status >= 500 || status === 429 || status === 408)) return { failure: "network" }
  return { probe: true, result: { kind: "unavailable", note: DEFAULT_NOTE } }
}

async function readOpenScalePlan(target, fetchImpl) {
  const result = { kind: "plan", planName: null }
  if (!target.origin || !target.https) return { result, partial: false }
  const get = (path) => requestJson(target.origin, path, target.key, fetchImpl)
  const [wallet, limits] = await Promise.all([get("/api/cli/balance"), get("/api/cli/limits")])
  let partial = false
  const parsedWallet = wallet.ok ? parseOpenScaleWallet(wallet.body) : null
  if (parsedWallet) Object.assign(result, parsedWallet)
  else partial = true
  const parsedLimits = limits.ok ? parseOpenScaleLimits(limits.body) : null
  if (parsedLimits?.agentsAtOnce) result.agentsAtOnce = parsedLimits.agentsAtOnce
  else partial = true
  return { result, partial }
}

async function readTarget(target, fetchImpl, now) {
  const known = target.known
  const origin = target.origin
  if (isOpenScalePlan(target)) {
    const outcome = await readOpenScalePlan(target, fetchImpl)
    return { result: outcome.result, partial: outcome.partial, billingUrl: known?.billingUrl ?? target.billingUrl ?? OPENSCALE_BILLING_URL }
  }
  if (known?.notOffered) return { result: { kind: "unavailable", note: known.notOffered, billingUrl: known.billingUrl } }
  if (!origin) {
    if (known) return { failure: "no_host", billingUrl: known.billingUrl }
    return { result: { kind: "unavailable", note: DEFAULT_NOTE } }
  }
  if (known?.read) {
    const get = (path) => requestJson(origin, path, target.key, fetchImpl)
    const outcome = await known.read({ get, provider: target, now })
    return { ...outcome, billingUrl: outcome.billingUrl ?? known.billingUrl }
  }
  if (known?.parse) {
    const reply = await requestJson(origin, known.path, target.key, fetchImpl)
    if (!reply.ok) {
      const failure = reply.error ? "network" : reply.status === 401 || reply.status === 403 ? "unauthorized" : "unrecognized"
      return { failure, billingUrl: known.billingUrl }
    }
    const parsed = known.parse(reply.body, { host: hostOf(target.baseURL), provider: target })
    return parsed ? { result: parsed, billingUrl: known.billingUrl } : { failure: "unrecognized", billingUrl: known.billingUrl }
  }
  const outcome = await probeGeneric(target, fetchImpl, now)
  return { ...outcome, billingUrl: known?.billingUrl ?? null }
}

// Providers and cache ---------------------------------------------------

/** Resolve an API key without ever returning it to the app or logs. */
async function credentialOf(ctx, provider) {
  const settings = isObject(provider.settings) ? provider.settings : {}
  if (typeof settings.apiKey === "string" && settings.apiKey.trim()) return settings.apiKey.trim()
  const integrationID = provider.integrationID ?? provider.id
  try {
    const connection = await ctx.integration.connection.active(integrationID)
    if (!connection) return null
    const credential = await ctx.integration.connection.resolve(connection)
    if (typeof credential?.key === "string" && credential.key.trim() && (!credential.type || credential.type === "key")) return credential.key.trim()
  } catch {}
  return null
}

/** Providers that are OpenScale Unlimited flat plans, by provider id or plan key shape. */
export async function planProviderIDs(ctx, { exclude = new Set() } = {}) {
  const targets = await creditTargets(ctx, { exclude })
  return targets.filter(isOpenScalePlan).map((target) => target.provider)
}

export async function creditTargets(ctx, { exclude = new Set(), only = null } = {}) {
  const [providers, integrations] = await Promise.all([
    ctx.provider.list().then(rows, () => []),
    only ? Promise.resolve([]) : ctx.integration.list().then(rows, () => []),
  ])
  const names = new Map(integrations.map((item) => [item.id, item.name]))
  const targets = []
  for (const provider of providers) {
    if (!provider?.id || exclude.has(provider.id) || (only && provider.id !== only)) continue
    if (provider.activation === "disabled") continue
    const rawURL = isObject(provider.settings) ? provider.settings.baseURL : null
    let baseURL = null
    if (typeof rawURL === "string" && rawURL.trim()) {
      try {
        const url = new URL(rawURL.trim())
        baseURL = url.toString()
      } catch {}
    }
    if (isLocalHost(hostOf(baseURL))) continue
    const key = await credentialOf(ctx, provider)
    if (!key) continue
    const target = {
      provider: provider.id,
      name: provider.name || names.get(provider.integrationID ?? provider.id) || provider.id,
      baseURL,
      key,
    }
    const known = knownForTarget(target)
    target.known = known
    target.billingUrl = known?.billingUrl ?? null
    if (baseURL) {
      try {
        const url = new URL(baseURL)
        target.origin = url.protocol === "https:" ? url.origin : null
        target.https = url.protocol === "https:"
      } catch {}
    } else {
      target.origin = null
      target.https = false
    }
    targets.push(target)
  }
  return targets
}

const keyHash = (key) => createHash("sha256").update(key).digest("hex")
// Cache identity includes a one-way fingerprint of the key, never the key itself.
const fingerprintOf = (target) => `${target.provider}\u0000${target.baseURL ?? ""}\u0000${keyHash(target.key)}`
const providerPrefix = (provider) => `${provider}\u0000`

function baselineEntry(target, now) {
  const billingUrl = target.billingUrl ?? null
  const fingerprint = fingerprintOf(target)
  // Flat plan identity applies even without an HTTPS address; with one, OpenScale's wallet and plan tier are read.
  if (isOpenScalePlan(target)) {
    const readable = Boolean(target.origin && target.https)
    return { fingerprint, result: { kind: "plan", planName: null, billingUrl: billingUrl ?? OPENSCALE_BILLING_URL }, checkedAt: readable ? null : now, nextAt: readable ? 0 : Infinity, static: !readable, source: readable ? "pending" : "table" }
  }
  if (target.known?.notOffered) {
    return { fingerprint, result: { kind: "unavailable", note: target.known.notOffered, billingUrl }, checkedAt: now, nextAt: Infinity, static: true, source: "table" }
  }
  if (!target.baseURL) {
    return target.known
      ? { fingerprint, result: { kind: "unknown", note: ERROR_NOTE, billingUrl }, checkedAt: null, nextAt: Infinity, static: true, source: "error" }
      : { fingerprint, result: { kind: "unavailable", note: DEFAULT_NOTE }, checkedAt: now, nextAt: Infinity, static: true, source: "table" }
  }
  if (!target.https) {
    return { fingerprint, result: { kind: "unavailable", note: LOCAL_NOTE, billingUrl }, checkedAt: now, nextAt: Infinity, static: true, source: "local" }
  }
  return { fingerprint, result: { kind: "unknown", note: CHECKING_NOTE, billingUrl }, checkedAt: null, nextAt: 0, static: false, source: "pending" }
}

function groupOf(target) {
  if (isOpenScalePlan(target)) return "openscale"
  return target.known?.id ?? (hostOf(target.baseURL) || target.provider)
}

function viewOf(target, entry) {
  const result = entry?.result
  const billingUrl = result?.billingUrl ?? target.billingUrl ?? null
  const base = { provider: target.provider, name: target.name, group: groupOf(target), billingUrl, checkedAt: entry?.checkedAt ?? null }
  if (!entry || result?.kind === "unknown") {
    return { ...base, kind: "unknown", state: "unknown", balance: null, plan: null, note: result?.note ?? CHECKING_NOTE }
  }
  if (result.kind === "unavailable") {
    return { ...base, kind: "not-offered", state: "unavailable", balance: null, plan: null, note: result.note ?? DEFAULT_NOTE }
  }
  if (result.kind === "plan") {
    const balance = result.amount == null ? null : { left: result.amount, currency: result.currency ?? "USD" }
    // A plan does not need its wallet, so a low balance stays plain and never becomes a warning or alert.
    return { ...base, kind: "plan", state: "ok", balance, plan: { name: result.planName || "Plan" }, note: result.note ?? null }
  }
  const left = result.amount
  const state = left <= 0 ? "reached" : left <= LOW_BALANCE ? "near" : "ok"
  return { ...base, kind: "credit", state, balance: { left, currency: result.currency ?? "USD" }, plan: null, note: result.note ?? null }
}

export function createCredits({ fetchImpl = fetch, now = Date.now } = {}) {
  const entries = new Map()
  const reading = new Map()
  const versions = new Map()
  const clock = typeof now === "function" ? now : () => now

  function refresh(target, fingerprint) {
    const running = reading.get(fingerprint)
    if (running) return running
    const version = versions.get(fingerprint) ?? 0
    const work = (async () => {
      let outcome
      try {
        outcome = await readTarget(target, fetchImpl, clock())
      } catch (error) {
        outcome = { failure: "network" }
      }
      if ((versions.get(fingerprint) ?? 0) !== version) return
      const at = clock()
      const previous = entries.get(fingerprint)
      const billingUrl = outcome.billingUrl ?? target.billingUrl ?? null
      if (outcome.result) {
        let result = { ...outcome.result, billingUrl: outcome.result.billingUrl ?? billingUrl }
        if (result.kind === "plan" && previous?.result?.kind === "plan") {
          // Keep the last good wallet or plan size when one endpoint fails; retry soon rather than caching the gap.
          if (result.amount == null && previous.result.amount != null) {
            result = { ...result, amount: previous.result.amount, currency: previous.result.currency }
          }
          if (result.agentsAtOnce == null && previous.result.agentsAtOnce != null) result.agentsAtOnce = previous.result.agentsAtOnce
        }
        // Permanent caching is only for facts from the provider table or the address itself,
        // never for an answer a provider could change (such as a key that now has a limit).
        const knownStatic = Boolean(target.known?.notOffered) || !target.baseURL || !target.https
        const staticRow = knownStatic
        const wait = outcome.partial ? ERROR_RETRY : result.kind === "credit" || result.kind === "plan" ? CREDIT_FRESH : outcome.probe ? NOT_OFFERED_RETRY : ERROR_RETRY
        entries.set(fingerprint, {
          fingerprint,
          result,
          checkedAt: at,
          nextAt: staticRow ? Infinity : at + wait,
          static: staticRow,
          source: outcome.probe ? "probe" : outcome.result.kind === "unavailable" && !knownStatic && !target.known ? "probe" : "table",
        })
        return
      }
      const failure = outcome.failure ?? "unrecognized"
      if (previous && previous.fingerprint === fingerprint && previous.checkedAt && previous.result.kind !== "unknown") {
        previous.nextAt = at + (failure === "network" ? ERROR_RETRY : 60 * SECOND)
        return
      }
      entries.set(fingerprint, {
        fingerprint,
        result: { kind: "unknown", note: ERROR_NOTE, billingUrl },
        checkedAt: null,
        nextAt: at + ERROR_RETRY,
        static: false,
        source: "error",
      })
    })().finally(() => {
      if (reading.get(fingerprint) === work) reading.delete(fingerprint)
    })
    reading.set(fingerprint, work)
    return work
  }

  function shouldRefresh(entry, fresh, at) {
    if (entry.static) return false
    if (fresh) {
      if (entry.source === "probe" && entry.result.kind === "unavailable" && at < entry.nextAt) return false
      return true
    }
    return at >= entry.nextAt
  }

  async function list(ctx, { fresh = false, exclude = new Set() } = {}) {
    const targets = await creditTargets(ctx, { exclude })
    const at = clock()
    const waits = []
    for (const target of targets) {
      const fingerprint = fingerprintOf(target)
      let entry = entries.get(fingerprint)
      if (!entry || entry.fingerprint !== fingerprint) {
        entry = baselineEntry(target, at)
        entries.set(fingerprint, entry)
      }
      if (shouldRefresh(entry, fresh, at)) {
        const work = refresh(target, fingerprint)
        if (fresh) waits.push(work)
      }
    }
    if (fresh && waits.length) await Promise.all(waits)
    return targets.map((target) => viewOf(target, entries.get(fingerprintOf(target))))
  }

  /**
   * One provider's already-known balance, without waiting for a network refresh. A stale entry
   * starts that provider's refresh in the background; other providers are never resolved or read.
   */
  async function peek(ctx, provider, { exclude = new Set(), fresh = false } = {}) {
    if (!provider) return null
    const targets = await creditTargets(ctx, { exclude, only: provider }).catch(() => [])
    const target = targets.find((item) => item.provider === provider)
    if (!target) return null
    const fingerprint = fingerprintOf(target)
    const at = clock()
    let entry = entries.get(fingerprint)
    if (!entry || entry.fingerprint !== fingerprint) {
      entry = baselineEntry(target, at)
      entries.set(fingerprint, entry)
    }
    if (shouldRefresh(entry, fresh, at)) void refresh(target, fingerprint)
    return viewOf(target, entries.get(fingerprint) ?? entry)
  }

  /** Whether one provider is a flat plan, waiting for its first probe if it hasn't finished. */
  async function planStatus(ctx, provider, { exclude = new Set() } = {}) {
    if (!provider) return false
    const targets = await creditTargets(ctx, { exclude }).catch(() => [])
    const target = targets.find((item) => item.provider === provider)
    if (!target) return false
    const fingerprint = fingerprintOf(target)
    let entry = entries.get(fingerprint)
    if (!entry || entry.fingerprint !== fingerprint) {
      entry = baselineEntry(target, clock())
      entries.set(fingerprint, entry)
    }
    if (entry.source === "pending" && entry.result?.kind === "unknown") {
      await refresh(target, fingerprint)
      entry = entries.get(fingerprint) ?? entry
    }
    return entry.result?.kind === "plan"
  }

  /** Learned plan sizes for this folder's current providers, resolved by credential fingerprint. */
  async function planAgents(ctx, { exclude = new Set(), probe = false } = {}) {
    const targets = await creditTargets(ctx, { exclude })
    if (probe) {
      // A folder that hasn't won the shared tick still needs its own keys probed before placement decides.
      const at = clock()
      const waits = []
      for (const target of targets) {
        if (!isOpenScalePlan(target)) continue
        const fingerprint = fingerprintOf(target)
        let entry = entries.get(fingerprint)
        if (!entry || entry.fingerprint !== fingerprint) {
          entry = baselineEntry(target, at)
          entries.set(fingerprint, entry)
        }
        if (shouldRefresh(entry, false, at)) waits.push(refresh(target, fingerprint))
      }
      if (waits.length) await Promise.all(waits)
    }
    const out = {}
    for (const target of targets) {
      if (!isOpenScalePlan(target)) continue
      const count = entries.get(fingerprintOf(target))?.result?.agentsAtOnce
      if (Number.isSafeInteger(count) && count > 0) out[target.provider] = count
    }
    return out
  }

  function forget(provider) {
    if (!provider) return
    const prefix = providerPrefix(provider)
    const ids = new Set()
    for (const map of [entries, reading, versions]) {
      for (const id of map.keys()) if (id.startsWith(prefix)) ids.add(id)
    }
    for (const id of ids) {
      versions.set(id, (versions.get(id) ?? 0) + 1)
      entries.delete(id)
      reading.delete(id)
    }
  }

  return { list, peek, forget, planStatus, planAgents }
}
