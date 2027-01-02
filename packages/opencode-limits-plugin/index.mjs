// Knows how much of each connected subscription is used, tells other plugins and the app, and alerts at 95% and 100%.
// Limits come from the replies OpenCode already gets, then from the page each service shows its own apps.
import { readFileSync } from "node:fs"
import { claudeAccount, effectiveClaudeModel, readClaudeAccount, readLinkedClaude, showClaudeAccounts, subscriptionRoute } from "./claude.mjs"
import { createPace, paceSchema, paceTool } from "./pace.mjs"
import { createLiveTracker, OPEN_SCALE_LIMIT, readOpenScaleAgents } from "./live.mjs"
import { addWait, normalizePlanUsage, planUsageSummary, pruneWaits, validTimeZone } from "./plan-usage.mjs"
import { createCredits, planProviderIDs } from "./provider-credits.mjs"
import {
  readClaude, readClaudeReply, readGo, readGrok, readKimi, readMetaEvent, readOpenAI, readOpenAIFrame, readOpenAIHeaders, readRefusal,
} from "./readers.mjs"
import { countRequests, emptyCount, PASS_MODEL, passOption, readPass } from "./routerplus.mjs"

const ID = "unbound.limits"
const SETTINGS = `${ID}.settings`
const LEDGER = `${ID}.ledger`
const ROUTERPLUS = `${ID}.routerplus`
const PLAN_USAGE = `${ID}.planusage`
const LIVE = `${ID}.live`

const SECOND = 1000
const MINUTE = 60 * SECOND
const HOUR = 60 * MINUTE
const NEAR = 95
/** Below this, a limit that was near or reached counts as available again. The gap avoids repeats. */
const CLEAR = 90
const TICK = 20 * SECOND
const FRESH = 20 * SECOND
const PATIENCE = 5 * SECOND
/** How long a finished reply takes to be in a service's request log. */
const SETTLE = 3 * SECOND
const OLD = 2 * HOUR
/** Time for a busy chat to pause and ask by itself before this plugin sends its own 100% alert. */
const GRACE = 20 * SECOND
/** Live agent counts need session.step.first-token, which stock OpenCode sends from 2.7.0. */
function reportsLive(version) {
  const match = /^(\d+)\.(\d+)/.exec(String(version ?? ""))
  if (!match) return true
  const major = Number(match[1]), minor = Number(match[2])
  return major > 2 || (major === 2 && minor >= 7)
}

/** Older OpenCode builds don't emit session.step.first-token; reading a whole conversation is expensive, so at most one sample per provider per this interval. */
const WAIT_READ_GAP = 30 * SECOND

async function get(url, credential, headers = {}) {
  const response = await fetch(url, {
    headers: { authorization: `Bearer ${credential.access ?? credential.key}`, accept: "application/json", "user-agent": "opencode", ...headers },
    redirect: "error",
    signal: AbortSignal.timeout(10 * SECOND),
  })
  if (!response.ok) throw Object.assign(new Error(`http_${response.status}`), { status: response.status })
  return response.json()
}

/** What was counted so far. Every copy of the plugin changes the same object. */
async function counted(ctx) {
  const saved = shared.count ? null : await ctx.storage.get(ROUTERPLUS)
  return shared.count ??= saved ?? emptyCount()
}

/**
 * A key has no plan of its own, so the options say which pass this one belongs to.
 * Its count is made from RouterPlus's request log, and only the pass's own model draws on it.
 */
const routerPlus = {
  name: "RouterPlus",
  covers: (model) => String(model).includes(PASS_MODEL),
  async connect(ctx) {
    if (!passOption(ctx.options?.routerplus)) return null
    const provider = (await ctx.provider.get({ providerID: "routerplus" }).catch(() => null))?.data
    const { apiKey, baseURL } = provider?.settings ?? {}
    // The key is only ever sent to RouterPlus.
    return apiKey && String(baseURL).startsWith("https://api.routerplus.com/") ? { key: apiKey } : null
  },
  async read(credential, ctx) {
    const body = await get("https://api.routerplus.com/v1/usage", credential)
    const state = await counted(ctx)
    if (!countRequests(state, body)) return null
    await ctx.storage.set(ROUTERPLUS, state)
    return readPass(state, passOption(ctx.options.routerplus))
  },
  /** The request log doesn't list refusals, so one is kept with the count. */
  async refused(ctx, window) {
    const state = await counted(ctx)
    // Another pass starts a new allowance, so the refusal is remembered with the one it was about.
    state.refused = { ...window, at: Date.now(), allowance: passOption(ctx.options.routerplus).allowance }
    await ctx.storage.set(ROUTERPLUS, state)
  },
}

/** `read` asks the service itself. Without it, only replies say something. */
export const SERVICES = {
  openai: {
    name: "ChatGPT",
    oauth: true,
    read: async (credential) => readOpenAI(await get("https://chatgpt.com/backend-api/wham/usage", credential,
      credential.metadata?.accountID ? { "chatgpt-account-id": credential.metadata.accountID } : {})),
  },
  "claude-agent": {
    name: "Claude",
    slow: true,
    read: async (_, ctx) => {
      const provider = (await ctx.provider.get({ providerID: "claude-agent" }).catch(() => null))?.data
      const answer = await readLinkedClaude(provider)
      const reading = readClaude(answer?.usage)
      return reading && { ...reading, identity: answer.identity }
    },
  },
  xai: { name: "Grok", oauth: true, read: async (credential) => readGrok(await get("https://cli-chat-proxy.grok.com/v1/billing?format=credits", credential)) },
  "opencode-go": { name: "OpenCode Go", integrations: ["opencode-go", "opencode"], read: async (credential) => readGo(await get("https://opencode.ai/zen/go/v1/usage", credential)) },
  "kimi-code-plan-global": { name: "Kimi", read: async (credential) => readKimi(await get("https://api.kimi.ai/coding/v1/usages", credential)) },
  "kimi-code-plan-cn": { name: "Kimi", read: async (credential) => readKimi(await get("https://api.kimi.com/coding/v1/usages", credential)) },
  meta: { name: "Meta" },
  routerplus: routerPlus,
}

/** "Codex Spark" applies to gpt-6.3-codex-spark, and "Sonnet" to claude-sonnet-5-6 or sonnet. */
const covers = (window, model) => {
  if (!window.model) return true
  const words = window.model.toLowerCase().split(/[^a-z0-9.]+/).filter(Boolean)
  return Boolean(model) && words.every((word) => String(model).toLowerCase().includes(word))
}

const PERIOD = { "5h": "5-hour ", day: "daily ", week: "weekly ", month: "monthly " }
export const allowanceName = (name, window) =>
  `${PERIOD[window?.id.split(":")[0]] ?? ""}${name} allowance${window?.model ? ` for ${window.model}` : ""}`

/** Windows still running. Once a window has reset, its last reading says nothing. */
export const current = (entry, now) => (entry?.windows ?? []).filter((window) => (window.until ?? window.resetAt ?? Infinity) > now)

/** One answer for one model: the window that blocks it, or else the fullest. */
export function summarize(entry, model, now = Date.now()) {
  const windows = current(entry, now).filter((window) => covers(window, model))
  const reached = windows.filter((window) => window.reached).sort((left, right) => (right.resetAt ?? 0) - (left.resetAt ?? 0))
  const fullest = windows.filter((window) => window.percent !== null).sort((left, right) => right.percent - left.percent)[0]
  const old = now - (entry?.checkedAt ?? 0) > OLD
  const window = reached[0] ?? fullest
  const state = reached.length ? "reached" : !fullest || old ? "unknown" : fullest.percent >= NEAR ? "near" : "ok"
  return {
    name: entry?.name ?? null,
    label: allowanceName(entry?.name ?? "", window).trim(),
    state,
    reached: state === "reached" ? true : state === "unknown" ? null : false,
    resetAt: window?.resetAt ?? null,
    hasCredits: entry?.credits?.has ?? null,
    checkedAt: entry?.checkedAt ?? null,
  }
}

/** A full reading replaces what was known. A reply can name one window only, so the others stay. */
export function merge(entry, reading, full, now = Date.now()) {
  const kept = full ? [] : current(entry, now).filter((window) => window.id !== "refused" && !reading.windows.some((next) => next.id === window.id))
  const windows = reading.windows.map((window) => {
    const before = window.percent === null && current(entry, now).find((other) => other.id === window.id)
    return before ? { ...window, percent: before.percent } : window
  })
  const order = ["5h", "day", "week", "month"]
  const rank = (window) => order.indexOf(window.id.split(":")[0]) + (window.model ? 10 : 0)
  return {
    ...entry,
    windows: [...kept, ...windows].sort((left, right) => rank(left) - rank(right)),
    credits: reading.credits ?? entry.credits ?? null,
    checkedAt: now,
  }
}

const levelOf = (window, told) => window.reached ? 2 : window.percent === null ? null : window.percent >= NEAR ? 1 : window.percent < CLEAR ? 0 : Math.min(told, 1)

/**
 * Compares the limits with what the owner was told. Returns the alerts due now and the ledger to save once they are sent.
 * An alert that must wait stays due, so it goes out later only if it is still true.
 */
export function dueAlerts(provider, entry, ledger, { now, quiet, muted = false, firstSeen = {}, asking = false }) {
  const alerts = []
  const next = { ...ledger }
  const windows = current(entry, now)
  const prefix = `${provider}/`
  const reachedNow = windows.some((window) => window.reached)
  const gone = Object.keys(ledger).filter((key) => key.startsWith(prefix) && !windows.some((window) => prefix + window.id === key))
  // A refusal and the service's own page can describe the same limit under two names.
  const alreadyTold = gone.some((key) => ledger[key].level === 2 && !(ledger[key].resetAt <= now))
  for (const key of gone) {
    const { level, resetAt } = ledger[key]
    if (level === 2 && resetAt && resetAt <= now && !reachedNow) {
      if (quiet && !muted) continue
      if (!muted) alerts.push({ kind: "available", window: { id: key.slice(prefix.length) } })
    } else if (resetAt && resetAt > now && !reachedNow) continue
    delete next[key]
  }
  for (const window of windows) {
    const key = prefix + window.id
    const told = ledger[key]?.level ?? 0
    const level = levelOf(window, told)
    if (level === null || level === told || (told === 2 && level === 1)) continue
    const save = () => { level ? next[key] = { level, resetAt: window.resetAt ?? window.until ?? null } : delete next[key] }
    if (muted || (level === 2 && (asking || alreadyTold)) || (level < told && told !== 2) || (level === 0 && reachedNow)) { save(); continue }
    if (quiet || (level === 2 && now - (firstSeen[key] ?? now) < GRACE)) continue
    save()
    alerts.push({ kind: level === 2 ? "reached" : level === 1 ? "near" : "available", window })
  }
  return { alerts, ledger: next }
}

export function alertText({ kind, window }, name, { timeZone, now = Date.now(), waited = false } = {}) {
  const allowance = allowanceName(name, window)
  const time = (at) => {
    const day = (value) => new Intl.DateTimeFormat("en-US", { timeZone, dateStyle: "short" }).format(value)
    const clock = new Intl.DateTimeFormat("en-US", { timeZone, hour: "numeric", minute: "2-digit" }).format(at)
    const date = at - now < 6 * 24 * HOUR ? { weekday: "long" } : { month: "long", day: "numeric" }
    return `${day(at) === day(now) ? "today" : new Intl.DateTimeFormat("en-US", { timeZone, ...date }).format(at)} at ${clock}`
  }
  const resets = window.resetAt ? `resets ${time(window.resetAt)}` : null
  if (kind === "near") return { title: `${name} is at ${Math.floor(window.percent)}%`, body: `Your ${allowance} ${resets ?? "is almost used up"}. Nothing has changed in your chats.` }
  if (kind === "reached") return { title: `${name} is used up`, body: resets ? `Your ${allowance} ${resets}.` : `Your ${allowance} has run out.` }
  return { title: `${name} is available again`, body: waited ? "Paused chats that were waiting have carried on." : `Your ${allowance} has reset.` }
}

// OpenCode runs one copy of this plugin per folder in one process. Copies of the same
// package version share what is known; a newer version starts with fresh state.
const VERSION = (() => {
  try {
    return JSON.parse(readFileSync(new URL("./package.json", import.meta.url), "utf8")).version || "unknown"
  } catch {
    return new URL(".", import.meta.url).href
  }
})()
const GLOBAL = Symbol.for(ID)
let registry
let shared
let meter

/** The registered state for this package version, or a fresh one registered for it. */
function acquire() {
  const existing = globalThis[GLOBAL]
  if (existing?.id === ID && existing.versions instanceof Map) registry = existing
  else {
    // A pre-versioned copy kept its state directly on globalThis. Stop its shared timer.
    if (existing?.soon) clearTimeout(existing.soon)
    registry = { id: ID, versions: new Map() }
    globalThis[GLOBAL] = registry
  }
  shared = registry.versions.get(VERSION)
  if (!shared) {
    shared = {
      version: VERSION, entries: {}, reading: new Map(), tried: {}, failed: {}, firstSeen: {}, waited: {}, connected: null, copies: new Set(), tickedAt: 0, ticking: false, ledger: null,
      planUsage: null, planUsageLoading: null, planUsageSavedAt: 0, planUsageDirty: false, planReports: new Map(), planIds: null, planIdsAt: 0, openScalePlanIds: new Set(), openScaleLoaded: false, openScalePlanFolders: new Map(), learnedPlanIds: new Set(), planNot: new Map(), waitSeen: new Set(), waitReadAt: new Map(), live: null, liveLoading: null, liveSavedAt: 0,
    }
    registry.versions.set(VERSION, shared)
  }
  meter = shared.claudeMeter ??= { slots: [], triedAt: 0, pending: null }
  return shared
}
acquire()

// Meters are server-wide. One RPC event reaches every connected client; the
// next live registration takes over automatically when a folder unloads.
function notify(provider, state) {
  shared.copies.values().next().value?.emit({ provider, state })
}

function windowView(window, pace) {
  const { id, label, percent, reached, resetAt } = window
  return { id, label, percent, reached, resetAt, ...(pace ? { pace } : {}) }
}
const accountSlots = [1, 2]
const accountSource = (ordinal) => `claude-agent/claude-${ordinal}`
const linkedClaude = "claude-agent/linked"
const nullableNumber = { type: ["number", "null"] }
const windowsSchema = { type: "array", items: { type: "object", properties: {
  id: { type: "string" }, label: { type: ["string", "null"] }, percent: nullableNumber,
  reached: { type: "boolean" }, resetAt: nullableNumber, pace: paceSchema,
} } }
const accountSchema = {
  type: "object",
  required: ["id", "ordinal", "state", "windows", "checkedAt"],
  properties: {
    id: { type: "string" },
    ordinal: { type: "integer" },
    state: { enum: ["ok", "near", "reached", "unknown", "stale"] },
    windows: windowsSchema,
    checkedAt: nullableNumber,
  },
}
const usagePeriodSchema = {
  type: "object",
  properties: { answers: { type: "integer" }, costUsd: { type: "number" }, tokens: { type: "integer" } },
}
const usageSchema = {
  type: "object",
  properties: {
    counted: { type: "string" }, timeZone: { type: "string" },
    today: usagePeriodSchema, last7Days: usagePeriodSchema,
    wait: { type: "object", properties: { averageMs: { type: "number" }, samples: { type: "integer" }, minutes: { type: "number" } } },
    live: { type: "object", properties: {
      limit: { type: "integer" }, answering: { type: "integer" }, waiting: { type: "integer" },
      peak: { type: "integer" }, peakSince: nullableNumber,
    } },
  },
}
const balanceSchema = {
  type: "object",
  properties: {
    provider: { type: "string" }, name: { type: "string" },
    kind: { enum: ["credit", "plan", "not-offered", "unknown"] },
    state: { enum: ["ok", "near", "reached", "unknown", "unavailable"] },
    balance: { type: ["object", "null"], properties: { left: { type: "number" }, currency: { type: "string" } } },
    plan: { type: ["object", "null"], properties: { name: { type: "string" } } },
    note: { type: ["string", "null"] }, billingUrl: { type: ["string", "null"] },
    checkedAt: nullableNumber,
    usage: usageSchema,
  },
}
const listLimitsOutput = {
  type: "object",
  properties: {
    providers: { type: "array", items: {
      type: "object", properties: { windows: windowsSchema, accounts: { type: "array", items: accountSchema } },
    } },
    balances: { type: "array", items: balanceSchema },
  },
}
function accountViews(now, pace) {
  return accountSlots.map((ordinal, index) => {
    const entry = meter.slots[index]?.entry
    const duplicate = index > 0 && meter.slots[0]?.identity && meter.slots[0].identity === meter.slots[index]?.identity
    const visible = duplicate ? null : entry
    const checkedAt = visible?.checkedAt ?? null
    const stale = checkedAt !== null && now - checkedAt > OLD
    return {
      id: `claude-${ordinal}`, ordinal,
      state: stale ? "stale" : summarize(visible, null, now).state,
      windows: stale ? [] : current(visible, now).map((window) =>
        windowView(window, pace?.estimate(accountSource(ordinal), window, now, meter.slots[index]?.identity))),
      checkedAt,
    }
  })
}

const selectedVariant = (variant) => typeof variant === "string" && variant && variant !== "default" ? variant : undefined

function modelRef(model, variant) {
  const raw = typeof model === "string" ? model : model && typeof model === "object" && typeof model.id === "string" ? model.id : ""
  if (!raw) return null
  const split = raw.indexOf("#")
  const id = split === -1 ? raw : raw.slice(0, split)
  if (!id) return null
  const suffix = split === -1 ? undefined : raw.slice(split + 1)
  const chosen = variant !== undefined
    ? variant
    : model && typeof model === "object" && model.variant !== undefined
      ? model.variant
      : suffix
  return { id, variant: selectedVariant(chosen) }
}

function accountState(accounts) {
  if (accounts.every((account) => account.state === "reached")) return "reached"
  if (accounts.some((account) => account.state === "ok")) return "ok"
  if (accounts.some((account) => account.state === "near")) return "near"
  return "unknown"
}

export default {
  id: ID,
  async setup(ctx) {
    const state = acquire()
    const folderKey = Symbol("limits-folder")
    const owners = registry
    const pace = await (shared.pace ??= createPace(ctx.storage))
    const credits = shared.credits ??= createCredits()
    const rows = (value) => Array.isArray(value) ? value : value?.data ?? []
    const objects = { input: { type: "object" }, output: { type: "object" } }
    const openScaleAgents = readOpenScaleAgents(ctx.options?.openScaleAgents)
    const proactive = ctx.rpc({ id: "unbound.proactive", methods: { getBackground: objects }, events: {} })
    const fallback = ctx.rpc({ id: "unbound.fallback", methods: { getPauses: objects }, events: {} })
    const usage = ctx.rpc({ id: "unbound.usage", methods: { getUsage: objects }, events: {} })
    const settings = async () => ({ alerts: true, ...await ctx.storage.get(SETTINGS) })

    /** The recent waits before flat-plan answers started. Usage totals come from @unbound/opencode-usage. */
    async function planUsage() {
      if (shared.planUsage) return shared.planUsage
      shared.planUsageLoading ??= (async () => {
        let saved = null
        try { saved = await ctx.storage.get(PLAN_USAGE) } catch {}
        shared.planUsage = normalizePlanUsage(saved)
      })().finally(() => { shared.planUsageLoading = null })
      await shared.planUsageLoading
      return shared.planUsage
    }

    async function savePlanUsage(state, force) {
      if (typeof ctx.storage.set !== "function") return
      const now = Date.now()
      if (!force && now - (shared.planUsageSavedAt ?? 0) < 3000) {
        shared.planUsageDirty = true
        return
      }
      shared.planUsageSavedAt = now
      shared.planUsageDirty = false
      state.savedAt = now
      await ctx.storage.set(PLAN_USAGE, state).catch(() => {})
    }

    /** Live counts from the events OpenCode already sends; only the day's peak is saved, at most once every 3 seconds. */
    async function liveTracker() {
      if (shared.live) return shared.live
      shared.liveLoading ??= (async () => {
        let saved = null
        try { saved = await ctx.storage.get(LIVE) } catch {}
        let timeZone
        try { timeZone = await timeZoneOf() } catch {}
        shared.live = createLiveTracker(saved, { now: () => Date.now(), timeZone })
      })().finally(() => { shared.liveLoading = null })
      await shared.liveLoading
      return shared.live
    }

    async function flushLive(force) {
      const live = shared.live
      if (!live || !live.isDirty() || typeof ctx.storage.set !== "function") return
      const now = Date.now()
      if (!force && now - (shared.liveSavedAt ?? 0) < 3000) return
      shared.liveSavedAt = now
      const state = live.stored()
      live.takeDirty()
      try {
        await ctx.storage.set(LIVE, state)
      } catch {
        live.markDirty()
      }
    }

    /** OpenScale's learned plan size wins; the openScaleAgents option covers unknown tiers or a missing Limits probe. */
    async function planAgentsNow(exclude = new Set(["opencode"]), { probe = false } = {}) {
      const merged = new Map(Object.entries(openScaleAgents))
      const learned = await credits.planAgents(ctx, { exclude, probe }).catch(() => ({}))
      for (const [provider, count] of Object.entries(learned)) {
        if (typeof provider === "string" && provider && Number.isSafeInteger(count) && count > 0) merged.set(provider, count)
      }
      return Object.fromEntries(merged)
    }

    /** Rebuilds the tracked flat-plan providers from identity and recognized balance rows. */
    function trackPlanIds(openScale, learned = shared.learnedPlanIds) {
      if (openScale) shared.openScalePlanIds = new Set(openScale)
      if (learned) shared.learnedPlanIds = new Set(learned)
      shared.planIds = new Set([...(shared.openScalePlanIds ?? []), ...(shared.learnedPlanIds ?? [])])
      shared.planIdsAt = Date.now()
      return shared.planIds
    }

    function learnPlanIds(balances) {
      if (!Array.isArray(balances)) return
      const learned = new Set(shared.learnedPlanIds ?? [])
      for (const row of balances) {
        if (typeof row?.provider !== "string" || !row.provider) continue
        if (row.kind === "plan") learned.add(row.provider)
        else if (row.kind !== "unknown") learned.delete(row.provider)
      }
      trackPlanIds(null, learned)
    }

    async function refreshPlanIds(exclude = new Set(["opencode"])) {
      const ids = await planProviderIDs(ctx, { exclude }).catch(() => null)
      if (ids) {
        // Keep each open folder's OpenScale identities so one folder's refresh cannot hide another's plans.
        shared.openScalePlanFolders.set(folderKey, new Set(ids))
        shared.openScaleLoaded = true
        const union = new Set()
        for (const set of shared.openScalePlanFolders.values()) for (const id of set) union.add(id)
        return trackPlanIds([...union], shared.learnedPlanIds)
      }
      return trackPlanIds(null, shared.learnedPlanIds)
    }

    /** Before OpenScale identities are known, keep an early request; afterwards only OpenScale plans use the 16-agent view. */
    function tracksLive(provider) {
      return !shared.openScaleLoaded || (shared.openScalePlanIds?.has(provider) ?? false)
    }

    async function isPlanProvider(provider) {
      if (shared.planIds?.has(provider)) return true
      const missedAt = shared.planNot.get(provider)
      if (missedAt && Date.now() - missedAt < 5000) return false
      const plans = await connected()
      const exclude = new Set([...Object.keys(plans), "opencode"])
      if (exclude.has(provider)) {
        shared.planNot.set(provider, Date.now())
        if (shared.planNot.size > 200) shared.planNot.delete(shared.planNot.keys().next().value)
        return false
      }
      const plan = await credits.planStatus(ctx, provider, { exclude }).catch(() => false)
      if (plan) {
        const learned = new Set(shared.learnedPlanIds ?? [])
        learned.add(provider)
        shared.planNot.delete(provider)
        trackPlanIds(null, learned)
        return true
      }
      shared.planNot.set(provider, Date.now())
      if (shared.planNot.size > 200) shared.planNot.delete(shared.planNot.keys().next().value)
      return false
    }

    /** Keeps the wait before the first token for a finished flat-plan step. */
    async function recordWait(step) {
      try {
        const { provider, assistantMessageID, sessionID, startedAt } = step
        if (!provider || !assistantMessageID || !sessionID) return
        if (shared.waitSeen.has(assistantMessageID)) return
        shared.waitSeen.add(assistantMessageID)
        if (shared.waitSeen.size > 5000) shared.waitSeen.delete(shared.waitSeen.values().next().value)
        if (!await isPlanProvider(provider)) return
        let created = startedAt
        let firstToken = step.firstTokenAt == null ? NaN : Number(step.firstTokenAt)
        if (!Number.isFinite(firstToken)) {
          // OpenCode 2.7.0+ sends session.step.first-token; older builds only record it on the message.
          const now = Date.now()
          if (now - (shared.waitReadAt.get(provider) ?? 0) < WAIT_READ_GAP) return
          shared.waitReadAt.set(provider, now)
          if (shared.waitReadAt.size > 200) shared.waitReadAt.delete(shared.waitReadAt.keys().next().value)
          const context = await ctx.session.context({ sessionID }).catch(() => null)
          const message = Array.isArray(context) ? context.find((item) => item?.id === assistantMessageID) : null
          const messageCreated = Number(message?.time?.created)
          const messageFirstToken = Number(message?.time?.firstToken)
          if (Number.isFinite(messageCreated)) created = messageCreated
          firstToken = messageFirstToken
        }
        if (!Number.isFinite(created) || !Number.isFinite(firstToken) || firstToken < created) return
        const state = await planUsage()
        if (addWait(state, provider, created, firstToken - created, Date.now())) {
          await savePlanUsage(state, false)
        }
      } catch {
        // A missing sample is better than breaking the server's events.
      }
    }

    /** Server-wide usage report from @unbound/opencode-usage, cached briefly. */
    async function usageReport(timeZone) {
      const cached = shared.planReports.get(timeZone)
      if (cached && Date.now() - cached.at < 3000) return cached.report
      try {
        const report = await waitFor(usage.getUsage({ timeZone }))
        if (report && typeof report === "object") {
          shared.planReports.set(timeZone, { at: Date.now(), report })
          if (shared.planReports.size > 8) shared.planReports.delete(shared.planReports.keys().next().value)
          return report
        }
        return cached?.report ?? null
      } catch {
        return cached?.report ?? null
      }
    }

    /** The app may name its own time zone; older apps get the owner's from Proactive, or UTC. */
    async function timeZoneOf(input) {
      const asked = validTimeZone(input)
      if (asked) return asked
      const cached = shared.ownerTimeZone
      if (cached && Date.now() - cached.at < 5 * MINUTE) return cached.value
      const value = validTimeZone((await proactive.getBackground({}).catch(() => null))?.settings?.timeZone) ?? "UTC"
      shared.ownerTimeZone = { at: Date.now(), value }
      return value
    }

    /** Subscriptions that are signed in. An API key is paid by use and has no plan, except where the key belongs to one. */
    async function connected() {
      if (shared.connected && Date.now() - shared.connected.at < MINUTE) return shared.connected.value
      const found = {}
      const known = new Set(Object.entries(SERVICES).flatMap(([id, service]) => service.integrations ?? [id]))
      for (const [id, service] of Object.entries(SERVICES)) {
        if (service.connect) {
          const plan = await service.connect(ctx)
          if (plan) found[id] = { name: service.name, ...plan }
          continue
        }
        for (const integration of service.integrations ?? [id]) {
          const connection = await ctx.integration.connection.active(integration).catch(() => undefined)
          if (!connection || (service.oauth && connection.method !== "oauth") || (id === "claude-agent" && connection.method !== "external")) continue
          found[id] = { name: service.name, connection }
          break
        }
      }
      const [integrations, providers] = await Promise.all([ctx.integration.list(), ctx.provider.list()]).then((lists) => lists.map(rows), () => [[], []])
      for (const integration of integrations) {
        if (known.has(integration.id) || !providers.some((provider) => (provider.integrationID ?? provider.id) === integration.id)) continue
        if (integration.connections?.some((connection) => connection.method === "oauth")) found[integration.id] = { name: integration.name }
      }
      shared.connected = { at: Date.now(), value: found }
      return found
    }

    function changed(provider, before) {
      const entry = shared.entries[provider]
      const view = (value) => JSON.stringify([value?.windows, value?.credits, value?.none])
      if (view(before) === view(entry)) return
      const { state } = summarize(entry)
      notify(provider, state)
    }

    function learn(provider, reading, full = false) {
      if (!reading) return false
      const before = shared.entries[provider]
      const now = Date.now()
      if (provider !== "claude-agent") pace.observe(provider, reading.windows, now)
      else if (reading.identity) pace.observe(linkedClaude, reading.windows, now, reading.identity)
      else {
        if (full) pace.clear(linkedClaude)
        // A reply does not name its login. It can describe this reading, but not a trend across requests.
        pace.observe(provider, reading.windows, now, undefined, false)
      }
      shared.entries[provider] = { ...merge(before ?? { name: SERVICES[provider]?.name ?? provider }, reading, full, now), none: false }
      changed(provider, before)
      return true
    }

    /** Even an urgent pause check joins a pending read before considering the throttle. */
    function refresh(provider, force = false) {
      const service = SERVICES[provider]
      if (!service?.read) return Promise.resolve()
      const running = shared.reading.get(provider)
      if (running) return running
      if (!force && Date.now() - (shared.tried[provider] ?? 0) < (service.slow ? 3 : 1) * FRESH) return Promise.resolve()
      shared.tried[provider] = Date.now()
      const work = (async () => {
        const plan = (await connected())[provider]
        if (!plan) return
        const credential = service.slow ? null : plan.connection ? await ctx.integration.connection.resolve(plan.connection) : plan
        if (!service.slow && !(credential?.access ?? credential?.key)) throw new Error("no_credential")
        if (!learn(provider, await service.read(credential, ctx), true)) throw new Error("not_recognized")
        shared.failed[provider] = 0
      })().catch((error) => {
        shared.failed[provider] = (shared.failed[provider] ?? 0) + 1
        // A key without the subscription isn't a plan to show.
        if (error?.status === 403 && provider === "opencode-go") shared.entries[provider] = { name: service.name, windows: [], none: true }
      }).finally(() => shared.reading.delete(provider))
      shared.reading.set(provider, work)
      return work
    }

    /** Replies that end together share one read. */
    function readSoon(provider) {
      if (shared.soon) return
      shared.soon = setTimeout(() => {
        shared.soon = null
        if (shared.reading.has(provider)) return readSoon(provider)
        refresh(provider, !shared.failed[provider])
      }, SETTLE)
      shared.soon.unref?.()
    }

    const waitFor = (work) => {
      let timer
      return Promise.race([work, new Promise((resolve) => { timer = setTimeout(resolve, PATIENCE) })]).finally(() => clearTimeout(timer))
    }

    async function canShowAccounts(plans) {
      if (!showClaudeAccounts(ctx.options?.claudeAccounts) || !plans["claude-agent"]) return false
      const provider = (await ctx.provider.get({ providerID: "claude-agent" }).catch(() => null))?.data
      return subscriptionRoute(provider)
    }

    async function claudeModel(model, variant) {
      const ref = modelRef(model, variant)
      if (!ref) return null
      const row = rows(await ctx.model?.list().catch(() => [])).find((item) => item.providerID === "claude-agent" && item.id === ref.id)
      if (!row) return null
      const effective = effectiveClaudeModel(row, ref.variant)
      const resolved = row.modelID ?? ref.id
      if (!subscriptionRoute(effective)) return { subscription: false, account: null, model: resolved }
      if (!showClaudeAccounts(ctx.options?.claudeAccounts)) return { subscription: true, account: null, model: resolved }
      const dir = effective.settings?.configDir
      const account = dir === undefined ? 1 : claudeAccount(dir)
      return { subscription: true, account, model: resolved }
    }

    function refreshAccounts(fresh = false, force = false) {
      const now = Date.now()
      if (meter.pending) return meter.pending
      const due = meter.slots.some((slot) => slot?.entry?.windows.some((window) => window.resetAt && window.resetAt > meter.triedAt && window.resetAt <= now))
      const sooner = meter.slots.some((slot) => current(slot?.entry, now).some((window) => window.reached || window.percent >= CLEAR))
      const interval = fresh || due ? MINUTE : (sooner ? 5 : 30) * MINUTE
      if (!force && now - meter.triedAt < interval) return Promise.resolve()
      meter.triedAt = now
      meter.pending = (async () => {
        const next = []
        // A step reports a limit but not the profile that produced it. These meters only learn from direct reads.
        for (const ordinal of accountSlots) {
          const previous = meter.slots[ordinal - 1]
          try {
            const answer = await readClaudeAccount(ordinal)
            const reading = readClaude(answer?.usage)
            const checkedAt = Date.now()
            if (reading) pace.observe(accountSource(ordinal), reading.windows, checkedAt, answer.identity)
            else if (!answer) pace.clear(accountSource(ordinal))
            next.push(answer && {
              identity: answer.identity,
              entry: reading ? merge({}, reading, true, checkedAt) : previous?.identity === answer.identity ? previous.entry : null,
            })
          } catch {
            next.push(previous)
          }
        }
        const before = JSON.stringify(accountViews(Date.now()))
        meter.slots = next
        const after = accountViews(Date.now())
        if (before !== JSON.stringify(after)) {
          notify("claude-agent", accountState(after))
        }
      })().finally(() => { meter.pending = null })
      return meter.pending
    }

    function isDue(provider, now) {
      const entry = shared.entries[provider]
      const failed = shared.failed[provider] ?? 0
      if (failed) return now - shared.tried[provider] > Math.min(HOUR, 2 ** failed * 5 * MINUTE)
      if (!entry?.checkedAt || entry.windows.some((window) => window.resetAt && window.resetAt <= now)) return true
      const close = entry.windows.some((window) => window.reached || window.percent >= CLEAR)
      return now - entry.checkedAt > (close ? 5 : SERVICES[provider].slow ? 30 : 15) * MINUTE
    }

    /** Alerts open the owner's main conversation, or else the latest one. */
    async function conversation() {
      const sessions = rows(await ctx.session.list({ limit: 100, archived: false })).filter((session) => !session.parentID && session.time?.archived == null)
      return sessions.find((session) => session.metadata?.["unbound.sidebar"]?.primary === true) ?? sessions[0]
    }

    async function tick() {
      const now = Date.now()
      if (shared.ticking || now - shared.tickedAt < TICK * 0.9) return
      shared.ticking = true
      shared.tickedAt = now
      try {
        const plans = await connected()
        for (const provider of Object.keys(shared.entries)) if (!plans[provider] && SERVICES[provider]?.read) delete shared.entries[provider]
        await Promise.all(Object.keys(plans).filter((provider) => SERVICES[provider]?.read && isDue(provider, now)).map((provider) => refresh(provider)))
        await alert(plans)
        const exclude = new Set([...Object.keys(plans), "opencode"])
        const balances = await credits.list(ctx, { fresh: false, exclude }).catch(() => null)
        if (balances) learnPlanIds(balances)
        await refreshPlanIds(exclude)
        const recent = await planUsage()
        pruneWaits(recent, now)
        if (shared.planUsageDirty) await savePlanUsage(recent, true)
        if (shared.live) {
          shared.live.prune(now)
          if (shared.live.isDirty()) await flushLive(true)
        }
        if (await canShowAccounts(plans)) await refreshAccounts()
      } catch {
        // The next round tries again.
      } finally {
        await pace.flush(ctx.storage)
        shared.ticking = false
      }
    }

    async function alert(plans) {
      const now = Date.now()
      const saved = shared.ledger ??= await ctx.storage.get(LEDGER) ?? {}
      const reached = Object.keys(shared.entries).filter((provider) => current(shared.entries[provider], now).some((window) => window.reached))
      const pauses = reached.length ? ((await fallback.getPauses({}).catch(() => null))?.pauses ?? [])
        .filter((pause) => pause.source !== "claude-agent/claude-2") : []
      for (const pause of pauses) if (pause.state === "waiting") shared.waited[pause.provider] = true
      const seen = {}
      for (const provider of reached) for (const window of current(shared.entries[provider], now)) {
        const key = `${provider}/${window.id}`
        if (window.reached) seen[key] = shared.firstSeen[key] ?? now
      }
      shared.firstSeen = seen

      const muted = !(await settings()).alerts
      let background, ledger = saved
      const due = []
      for (const [provider, entry] of Object.entries(shared.entries)) {
        const state = { now, muted, quiet: false, firstSeen: seen, asking: pauses.some((pause) => pause.provider === provider && pause.state === "asking") }
        let found = dueAlerts(provider, entry, ledger, state)
        if (found.alerts.length) {
          background ??= await proactive.getBackground({}).catch(() => null) ?? {}
          if (background.quietNow) found = dueAlerts(provider, entry, ledger, { ...state, quiet: true })
        }
        ledger = found.ledger
        due.push(...found.alerts.map((item) => ({ ...item, provider, name: plans[provider]?.name ?? entry.name })))
      }
      if (JSON.stringify(ledger) !== JSON.stringify(saved)) {
        // Saved first: after a crash, a missed alert is better than the same one again and again.
        await ctx.storage.set(LEDGER, ledger)
        shared.ledger = ledger
      }
      if (!due.length) return
      const session = await conversation()
      for (const item of due) {
        const text = alertText(item, item.name, { timeZone: background?.settings?.timeZone, now, waited: Boolean(shared.waited[item.provider]) })
        if (item.kind === "available") delete shared.waited[item.provider]
        // The same id replaces the earlier alert about this limit on the phone.
        if (session) await ctx.experimental.push.send({ id: `${ID}.${item.provider}.${item.window.id}`, sessionID: session.id, attention: true, ...text }).catch(() => {})
      }
    }

    // What replies say. None of these hooks changes a request or a reply, and a failure here must not reach the chat.
    const quietly = (work) => (event) => { try { work(event) } catch { /* The service's page still answers. */ } }
    await ctx.session.hook("http.response", quietly((event) => { learn("openai", readOpenAIHeaders(event.response.headers)) }), { providerID: "openai" })
    await ctx.session.hook("experimental.ws.receive", quietly((event) => { learn("openai", readOpenAIFrame(event.frame)) }), { providerID: "openai" })
    await ctx.session.hook("experimental.ws.receive", quietly((event) => { learn("meta", readMetaEvent(event.frame)) }), { providerID: "meta" })
    await ctx.session.hook("http.response", quietly((event) => {
      if (event.response.ok) event.response.clone().text().then((text) => learn("meta", readMetaEvent(text))).catch(() => {})
    }), { providerID: "meta" })
    await ctx.session.hook("retry", quietly((event) => {
      const provider = event.model.providerID
      const refusal = readRefusal(event.error, Date.now(), provider)
      if (refusal) connected().then(async (plans) => {
        // An API key that ran out of money isn't a plan.
        if (!plans[provider]) return
        const service = SERVICES[provider]
        // Other models on the same key are paid by use.
        if (service?.covers && !service.covers(event.model.id)) return
        if (provider === "claude-agent") {
          const claude = await claudeModel(event.model)
          if (claude?.subscription === false) return
          if (claude?.account === 2) return refreshAccounts(true)
          if (showClaudeAccounts(ctx.options?.claudeAccounts) && claude?.account !== 1) return
        }
        await service?.refused?.(ctx, refusal.windows[0])
        learn(provider, refusal)
        shared.tried[provider] = 0
        return refresh(provider)
      }).catch(() => {})
    }))

    const live = await liveTracker()
    // Nothing here changes a request or reply. A hook that fails must not reach the chat.
    await ctx.session.hook("model.request", (event) => {
      try {
        const provider = event?.model?.providerID
        if (event?.kind !== "primary" || typeof provider !== "string" || !provider || !tracksLive(provider)) return
        live.request({ sessionID: event.sessionID, provider, kind: event.kind }, Date.now())
      } catch {}
    })

    const stop = new AbortController()
    const stepModels = new Map()
    const routerSteps = new Set()
    const planSteps = new Map()
    ;(async () => {
      for await (const event of ctx.event.subscribe({ types: ["session.step.started", "session.step.first-token", "session.step.streamed", "session.step.ended", "session.step.failed", "credential.updated", "credential.switched"], signal: stop.signal })) {
        const { assistantMessageID, model, sessionID } = event.data
        const at = Number.isFinite(event.created) ? event.created : Date.now()
        if (event.type === "session.step.started") {
          const ref = model?.providerID === "claude-agent" ? modelRef(model) : null
          if (ref) stepModels.set(assistantMessageID, ref)
          if (stepModels.size > 200) stepModels.delete(stepModels.keys().next().value)
          if (model?.providerID === "routerplus") routerSteps.add(assistantMessageID)
          if (routerSteps.size > 200) routerSteps.delete(routerSteps.values().next().value)
          const startedAt = Number.isFinite(event.data.started) ? event.data.started : at
          if (assistantMessageID && model?.providerID) {
            planSteps.set(assistantMessageID, {
              provider: model.providerID, assistantMessageID, sessionID,
              startedAt,
              firstTokenAt: null,
            })
            if (planSteps.size > 1000) planSteps.delete(planSteps.keys().next().value)
          }
          if (!model?.providerID || tracksLive(model.providerID)) live.started({ sessionID, assistantMessageID, provider: model?.providerID, started: startedAt }, at)
        } else if (event.type === "session.step.first-token") {
          const step = planSteps.get(assistantMessageID)
          if (step && !Number.isFinite(step.firstTokenAt)) {
            step.firstTokenAt = at
          }
          const provider = step?.provider ?? model?.providerID
          if (!provider || tracksLive(provider)) live.firstToken({ sessionID, assistantMessageID, provider }, at)
        } else if (event.type === "session.step.streamed") {
          const step = planSteps.get(assistantMessageID)
          live.streamed({ sessionID: sessionID ?? step?.sessionID, assistantMessageID }, at)
        } else if (event.type === "session.step.ended" || event.type === "session.step.failed") {
          const step = stepModels.get(assistantMessageID)
          stepModels.delete(assistantMessageID)
          if (routerSteps.delete(assistantMessageID)) readSoon("routerplus")
          const started = planSteps.get(assistantMessageID)
          planSteps.delete(assistantMessageID)
          live.ended({ sessionID: sessionID ?? started?.sessionID, assistantMessageID }, at)
          if (event.type === "session.step.ended" && started) {
            void recordWait(started)
          }
          const reading = readClaudeReply(event.data.native?.["claude-agent"]?.rateLimit)
          if (!reading) continue
          const claude = step ? await claudeModel(step).catch(() => null) : null
          if (claude?.subscription === false) continue
          const split = showClaudeAccounts(ctx.options?.claudeAccounts)
          // End events do not carry a model. An unmatched step must not change the primary meter.
          if (split && claude?.account !== 1) continue
          learn("claude-agent", reading)
        } else if (event.type.startsWith("credential.")) {
          // Another account has limits of its own.
          const provider = Object.keys(SERVICES).find((id) => (SERVICES[id].integrations ?? [id]).includes(event.data.integrationID)) ?? event.data.integrationID
          credits.forget(provider)
          credits.forget(event.data.integrationID)
          shared.connected = null
          pace.clear(provider)
          if (provider === "claude-agent") pace.clear(linkedClaude)
          delete shared.entries[provider]
          delete shared.tried[provider]
          delete shared.failed[provider]
        }
        if (live.isDirty()) void flushLive(false)
      }
    })().catch(() => {})

    async function usedBy() {
      const [agents, models, standard] = await Promise.all([ctx.agent.list(), ctx.model.list(), ctx.model.default()]).catch(() => [])
      const used = [standard?.data ?? standard, ...rows(agents).filter((agent) => !agent.hidden).map((agent) => agent.model)].filter(Boolean)
      const names = {}
      for (const ref of used) {
        const name = rows(models).find((model) => model.providerID === ref.providerID && model.id === ref.id)?.name
        if (name) (names[ref.providerID] ??= new Set()).add(name)
      }
      return names
    }

    async function providerViews({ fresh, includeModels } = {}) {
      const plans = await connected()
      const showAccounts = await canShowAccounts(plans)
      if (fresh) await waitFor(Promise.all([
        ...Object.keys(plans).map((provider) => refresh(provider)),
        ...(showAccounts ? [refreshAccounts(true)] : []),
      ]))
      const names = includeModels ? await usedBy() : {}
      const now = Date.now()
      return Object.entries({ ...Object.fromEntries(Object.entries(shared.entries).map(([id, entry]) => [id, { name: entry.name }])), ...plans })
        // A key alone doesn't say whether there is a plan behind it. Show it once something is known.
        .filter(([id]) => shared.entries[id] ? !shared.entries[id].none : SERVICES[id]?.read || !SERVICES[id])
        .map(([id, { name }]) => {
          const entry = shared.entries[id]
          const accounts = id === "claude-agent" && showAccounts ? accountViews(now, pace) : null
          return {
            provider: id,
            name,
            state: summarize(entry, null, now).state,
            readable: Boolean(SERVICES[id]),
            usedBy: [...names[id] ?? []],
            windows: current(entry, now).map((window) => {
              const linked = id === "claude-agent" ? pace.estimate(linkedClaude, window, now) : undefined
              return windowView(window, linked ?? pace.estimate(id, window, now))
            }),
            credits: accounts ? null : entry?.credits ?? null,
            checkedAt: entry?.checkedAt ?? null,
            ...(accounts ? { accounts } : {}),
          }
        })
    }

    await ctx.tool.transform((editor) => {
      editor.namespace({ name: "unbound_limits", description: "Subscription meters." })
      editor.add(paceTool(providerViews))
    })

    const registration = await ctx.rpc.register({
      id: ID,
      methods: { getLimits: objects, listLimits: { ...objects, output: listLimitsOutput }, getPlanAgents: objects, updateSettings: objects },
      events: { updated: { schema: { type: "object", properties: { provider: { type: "string" }, state: { type: "string" } } } } },
    }, {
      getLimits: async (input) => {
        const provider = String(input?.provider ?? "")
        const force = input?.force === true
        const ref = modelRef(input?.model, input?.variant)
        const claude = provider === "claude-agent" ? await claudeModel(ref) : null
        if (claude?.subscription === false) return summarize({ name: SERVICES[provider]?.name }, claude.model)
        if (claude?.account === 2) {
          const name = "Claude (Account 2)"
          if (!await canShowAccounts(await connected())) return { ...summarize({ name }, claude.model), account: "claude-2" }
          if (force || input?.fresh || !meter.triedAt) await waitFor(refreshAccounts(Boolean(input?.fresh), force))
          const [first, second] = meter.slots
          const verified = second?.identity && first?.identity && second.identity !== first.identity
          const entry = verified && Date.now() - (second.entry?.checkedAt ?? 0) <= OLD ? second.entry : null
          const summary = summarize({ ...entry, name }, claude.model)
          return { ...summary, account: "claude-2" }
        }
        if (force || input?.fresh || !shared.entries[provider]) await waitFor(refresh(provider, force))
        const model = claude?.model ?? ref?.id ?? (typeof input?.model === "string" ? input.model : undefined)
        const service = SERVICES[provider]
        const entry = shared.entries[provider] ?? { name: service?.name }
        // A pass on a shared key covers only its own model; another model on the key is paid by use.
        const scoped = model && service?.covers && !service.covers(model) ? { ...entry, windows: [] } : entry
        const summary = summarize(scoped, model)
        if (summary.state !== "unknown" || service?.read) return summary
        // API-key providers have no subscription windows. Their balance is still a reading that
        // Fallback and the app can use, and a positive balance ends an old credit refusal.
        const balance = (await credits.list(ctx, { fresh: force || input?.fresh }).catch(() => []))
          .find((row) => row?.provider === provider && row.kind === "credit")
        const left = balance?.balance?.left
        if (typeof left !== "number" || !Number.isFinite(left) || balance?.checkedAt == null) return summary
        const reached = left > 0 ? false : true
        return {
          ...summary,
          name: balance.name ?? summary.name,
          label: balance.name ?? summary.label,
          state: reached ? "reached" : balance.state === "near" ? "near" : "ok",
          reached,
          checkedAt: balance.checkedAt,
          credits: { left },
        }
      },
      listLimits: async (input) => {
        const fresh = input?.fresh === true
        const plans = await connected()
        // A subscription already has its own row; the built-in OpenCode provider isn't a connected key.
        const exclude = new Set([...Object.keys(plans), "opencode"])
        const pendingCredits = credits.list(ctx, { fresh, exclude })
        const [providers, balances] = await Promise.all([
          providerViews({ fresh, includeModels: true }),
          fresh ? waitFor(pendingCredits) : pendingCredits,
        ])
        const list = balances ?? await credits.list(ctx, { fresh: false, exclude })
        learnPlanIds(list)
        const planIds = list.filter((row) => row.kind === "plan").map((row) => row.provider)
        let enriched = list
        if (planIds.length) {
          await refreshPlanIds(exclude)
          const timeZone = await timeZoneOf(input?.timeZone)
          const report = await usageReport(timeZone)
          const liveSupported = reportsLive(ctx.app?.version)
          if (report || liveSupported) {
            const state = report ? await planUsage() : null
            const now = Date.now()
            if (state) pruneWaits(state, now)
            const models = report ? rows(await ctx.model.list().catch(() => [])) : []
            const agents = liveSupported ? await planAgentsNow(exclude) : {}
            enriched = list.map((row) => {
              if (row.kind !== "plan") return row
              const usage = report ? planUsageSummary(state, report, row.provider, { now, timeZone, models }) : null
              if (!liveSupported || !shared.openScalePlanIds?.has(row.provider)) return usage ? { ...row, usage } : row
              const limit = Object.hasOwn(agents, row.provider) ? agents[row.provider] : undefined
              return { ...row, usage: {
                ...(usage ?? { counted: "server", timeZone }),
                live: live.snapshot(row.provider, { now, timeZone, limit }),
              } }
            })
            if (live.isDirty()) await flushLive(false)
          }
        }
        return { ...await settings(), providers, balances: enriched }
      },
      getPlanAgents: async () => {
        const plans = await connected().catch(() => ({}))
        return { agents: await planAgentsNow(new Set([...Object.keys(plans), "opencode"]), { probe: true }), default: OPEN_SCALE_LIMIT }
      },
      updateSettings: async (input) => {
        if (typeof input?.alerts !== "boolean") return { ok: false, error: "invalid_setting:alerts" }
        await ctx.storage.set(SETTINGS, { alerts: input.alerts })
        return { ok: true, alerts: input.alerts }
      },
    })

    const copy = { emit: (data) => registration.events.emit("updated", data).catch(() => {}) }
    state.copies.add(copy)
    const timer = setInterval(tick, TICK)
    timer.unref?.()
    tick()
    // Learn the flat plans right away, so their waits can be recorded before the first tick.
    refreshPlanIds().catch(() => {})
    return () => {
      clearInterval(timer)
      stop.abort()
      state.copies.delete(copy)
      shared.openScalePlanFolders.delete(folderKey)
      const union = new Set()
      for (const set of shared.openScalePlanFolders.values()) for (const id of set) union.add(id)
      shared.openScalePlanIds = union
      shared.planIds = new Set([...union, ...(shared.learnedPlanIds ?? [])])
      if (state.copies.size) return
      if (state.soon) {
        clearTimeout(state.soon)
        state.soon = null
      }
      if (owners.versions.get(VERSION) === state) owners.versions.delete(VERSION)
      if (!owners.versions.size && globalThis[GLOBAL] === owners) delete globalThis[GLOBAL]
    }
  },
}
