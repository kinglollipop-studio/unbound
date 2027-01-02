// Picks the model for everything this plugin does: the owner's model, or the fallback while that one can't be used.
// OpenAI spends purchased credits by itself once the plan's allowance is gone, with no
// setting to stop it. So a background run needs proof that allowance is left.
const PLAN_URL = "https://chatgpt.com/backend-api/wham/usage"
const PLAN_STOP_PERCENT = 95

const MINUTE = 60_000
export const PATIENCE_MS = 4 * MINUTE // the small checks come every five minutes
const FAILED_MS = 30 * MINUTE // then a model that kept failing gets another chance

// Plans reached with a key or with a sign-in outside OpenCode. Any other key is billed for each use.
const PLANS = new Set(["claude-agent", "opencode-go", "kimi-code-plan-global", "kimi-code-plan-cn"])

function split(model) {
  const [providerID, ...rest] = String(model).split("/")
  const [id, variant] = rest.join("/").split("#")
  return { providerID, id, ...(variant ? { variant } : {}) }
}

export const modelName = (model) => model?.providerID && model.id
  ? `${model.providerID}/${model.id}${model.variant && model.variant !== "default" ? `#${model.variant}` : ""}` : ""

/** Returns why this model could cost money now, or null when an included plan or the owner's own computer covers it. */
export async function planBlock(ctx, model, request = fetch) {
  const { providerID: provider, id, variant } = split(model)
  if (!provider || !id) return "model_unknown"
  if (provider !== "openai") return otherBlock(ctx, provider, id, variant)
  try {
    const connection = await ctx.integration.connection.active(provider)
    const credential = connection && await ctx.integration.connection.resolve(connection)
    if (credential?.type !== "oauth") return "model_not_on_plan"
    const account = credential.metadata?.accountID
    const response = await request(PLAN_URL, {
      headers: { authorization: `Bearer ${credential.access}`, "user-agent": "opencode", ...(account ? { "chatgpt-account-id": account } : {}) },
      redirect: "error",
      signal: AbortSignal.timeout(10_000),
    })
    if (!response.ok) return `plan_usage_unknown:${response.status}`
    const usage = await response.json()
    // A model can also have a limit of its own, named after it. A longer name is another model's: codex-spark isn't codex.
    // Any other doubt holds the run back.
    const name = id.toLowerCase()
    const family = name.split("-").at(-1)
    const own = (usage.additional_rate_limits ?? []).filter((item) => {
      const limit = String(item?.limit_name ?? "").toLowerCase()
      return !limit || (limit.includes(family) && !limit.startsWith(`${name}-`))
    })
    const limits = [usage.rate_limit, ...own.map((item) => item.rate_limit)].filter(Boolean)
    const used = limits.flatMap((limit) => [limit.primary_window, limit.secondary_window]).filter(Boolean).map((window) => window.used_percent)
    if (!usage.rate_limit || !used.length || !used.every(Number.isFinite)) return "plan_usage_unknown"
    if (limits.some((limit) => limit.allowed === false || limit.limit_reached) || Math.max(...used) >= PLAN_STOP_PERCENT) return "plan_limit"
    return null
  } catch {
    return "plan_usage_unknown"
  }
}

/** Every provider but OpenAI: only a plan or the owner's own computer is free. What can't be told apart counts as paid. */
async function otherBlock(ctx, provider, model, variant) {
  try {
    const result = await ctx.provider.get({ providerID: provider })
    const found = result?.data ?? result
    if (isOwnAddress(found?.settings?.baseURL)) return null
    if (!PLANS.has(provider) && (await ctx.integration.connection.active(found?.integrationID ?? provider))?.method !== "oauth") return "model_pay_per_use"
  } catch {
    return "model_pay_per_use"
  }
  // Some plans go on with paid extra usage once they are used up.
  const objects = { input: { type: "object" }, output: { type: "object" } }
  const limit = await Promise.resolve().then(() => ctx.rpc({ id: "unbound.limits", methods: { getLimits: objects }, events: {} }).getLimits({ provider, model, ...(variant ? { variant } : {}) })).catch(() => null)
  return limit?.state === "reached" ? "plan_limit" : null
}

/** True when the address can only be a computer of the owner's: this machine, a private network or Tailscale. */
export function isOwnAddress(url) {
  try {
    const host = new URL(url).hostname.replace(/^\[|\]$/g, "").toLowerCase()
    if (["localhost", "::1"].includes(host) || /\.(local|ts\.net)$/.test(host)) return true
    const parts = host.split(".").map(Number)
    if (parts.length !== 4 || !parts.every((part) => Number.isInteger(part) && part >= 0 && part < 256)) return false
    const [a, b] = parts
    return a === 127 || a === 10 || (a === 192 && b === 168) || (a === 172 && b >= 16 && b < 32) || (a === 100 && b >= 64 && b < 128)
  } catch {
    return false
  }
}

/**
 * Asking oMLX for a model loads it. The owner may have unloaded it on purpose, to free memory for other work on that
 * computer, so only a model that is already loaded is asked. A server without this status page is simply asked.
 */
export async function isLoaded({ baseURL = "", apiKey } = {}, id, request = fetch) {
  try {
    const response = await request(`${baseURL.replace(/\/$/, "")}/models/status`, {
      headers: apiKey ? { authorization: `Bearer ${apiKey}` } : {}, redirect: "error", signal: AbortSignal.timeout(5000),
    })
    if ([404, 405, 501].includes(response.status)) return true
    if (!response.ok) return false
    const status = await response.json()
    return !Array.isArray(status.models) || status.models.find((item) => item.id === id)?.loaded === true
  } catch {
    return false
  }
}

export function startModels(ctx) {
  // Checked at most once a minute per model, because every model call asks.
  const checks = new Map()
  function blocked(model) {
    const recent = checks.get(model)
    if (recent && Date.now() - recent.at < 60_000) return recent.result
    const result = planBlock(ctx, model)
    checks.set(model, { at: Date.now(), result })
    return result
  }

  /** The model a conversation runs on, or "". Without one of its own it follows its agent, then the server's default. */
  async function modelOf(session) {
    try {
      if (session?.model) return modelName(session.model)
      const agents = await ctx.agent.list()
      const agent = (agents?.data ?? agents).find((item) => session?.agent ? item.id === session.agent : !item.hidden && item.mode !== "subagent")
      if (agent?.model) return modelName(agent.model)
      const standard = await ctx.model.default()
      return modelName(standard?.data ?? standard)
    } catch {
      return ""
    }
  }

  // When a model was first found away or failing, so that a short restart doesn't send every small question to the fallback.
  const away = new Map()
  const slow = new Map()

  /** Whether the model runs on the owner's own computer, and why it can't be used now, if it can't. */
  async function look(model) {
    const { providerID, id } = split(model)
    const result = await ctx.provider.get({ providerID }).catch(() => null)
    const settings = (result?.data ?? result)?.settings
    const local = isOwnAddress(settings?.baseURL)
    const missing = local && !await isLoaded(settings, id)
    const old = away.get(model)
    if (missing) { if (!old || old.failed) away.set(model, { at: old?.at ?? Date.now() }) }
    else if (old && (!old.failed || Date.now() - old.at > FAILED_MS)) away.delete(model)
    return { model, local, reason: await blocked(model) ?? (missing ? "model_not_loaded" : null) }
  }

  /** The models that can be used now, best first. With `patience`, the fallback waits until the first one has been away that long. */
  async function usable(settings, patience, { fallbackOnTimeout = false } = {}) {
    const first = settings?.model ? await look(settings.model) : null
    const gone = away.get(settings?.model)
    const recent = gone && Date.now() - gone.at < patience
    const ready = first && !first.reason && !(patience && gone?.failed && !recent) ? [first] : []
    const timeout = fallbackOnTimeout && first?.local ? slow.get(first.model) : null
    const timedOut = timeout && Date.now() - timeout.at < FAILED_MS
    const waiting = recent && first?.reason === "model_not_loaded"
    if (settings?.fallback && (timedOut || (!ready.length && !waiting))) {
      const second = await look(settings.fallback)
      if (!second.reason) ready.unshift(second)
    }
    return { ready, reason: first?.reason ?? null }
  }

  return {
    /** Why waking this conversation could cost money now, or null. A model that can't be found counts as a cost. */
    blockedFor: async (session) => blocked(await modelOf(session)),
    blocked,
    problem: async (model) => (await look(model)).reason,

    /** The model to use now, or `model: null` with the reason the owner's choice can't be used. */
    async choose(settings, patience = 0, options) {
      const { ready, reason } = await usable(settings, patience, options)
      return ready[0] ?? { model: null, local: false, reason }
    },

    /** One answer without tools, or null when the caller should ask again later. */
    async ask(settings, prompt, ms, options) {
      const selected = (await usable(settings, PATIENCE_MS, options)).ready[0]
      if (!selected) return null
      const { model, local } = selected
      const trackTimeout = options?.fallbackOnTimeout && local && model === settings.model && settings.fallback
      let timer, timeout
      const late = new Promise((resolve) => {
        timer = setTimeout(() => {
          if (trackTimeout) {
            timeout = { at: Date.now() }
            slow.set(model, timeout)
          }
          resolve(null)
        }, ms)
      })
      const answer = ctx.experimental.generate.text({ model: split(model), prompt }).then(
        (result) => {
          away.delete(model)
          // A late answer is not used for the card, but shows the local model is answering again.
          if (trackTimeout && result?.text && (!timeout || slow.get(model) === timeout)) slow.delete(model)
          return result?.text ?? null
        },
        () => { if (!away.has(model)) away.set(model, { at: Date.now(), failed: true }); return null })
      return Promise.race([answer, late]).finally(() => clearTimeout(timer))
    },
  }
}
