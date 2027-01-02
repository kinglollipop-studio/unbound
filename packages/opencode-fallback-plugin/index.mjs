// Moves a conversation to its agent's fallback model when the selected model fails.
// OpenCode does the work: the `retry` hook runs after a failure, `switchModel` changes the
// conversation's model, and OpenCode's own retry repeats the step on the new one.
import net from "node:net"
import { homedir } from "node:os"
import { isAbsolute, join, resolve } from "node:path"
import { blocksRequest, isNotOnPlan, isPlanLimit, MODES, NOWHERE, serialize, sessionRoot, setupPause } from "./pause.mjs"
import { DEFAULT_SLOTS, isPlacedWorker, OPENSCALE_HOME, OPENSCALE_BACKUP, preserveWorkerPlacement, setupWorkerPlacement, switchFallbackWorker } from "./worker-placement.mjs"

import { isNoticeProject, namedKey, setupSettingsRouting } from "./settings-routing.mjs"
import { createModelSettingsNotices } from "./model-settings-notices.mjs"

const ID = "unbound.fallback"
const SETTINGS = `${ID}.settings`
const PROJECT = `${ID}.project:`
const SESSION = `${ID}.session:`
const OFF = "off"
const MINUTE = 60_000
const RETRY_AFTER = 10 * MINUTE
const LIMIT_RETRY_AFTER = 60 * MINUTE
const BUSY_RETRY_AFTER = 2 * MINUTE
const KEEP_SESSIONS = 30 * 24 * 60 * MINUTE
const PATIENCE = 30_000
const CONNECT_TIMEOUT = 3_000
const OPENSCALE_GAP_MAX = 150_000

const DEFAULTS = Object.freeze({ fallback: null, agents: {}, planLimit: "ask" })

// Proactive skips a run rather than spend money, so it never inherits a fallback.
const NO_INHERIT = new Set(["proactive"])
const canOverride = (agent) => !agent.hidden && !NO_INHERIT.has(agent.id)

// A model that declined the content must not be replaced to get another answer.
const KEEP_MODEL = new Set(["provider.content-filter"])
// OpenCode's first quick retry usually clears these.
const TRANSIENT = new Set(["provider.internal", "provider.rate-limit", "provider.invalid-output", "provider.unknown"])
const LIMITS = /limit|quota/
const UNREACHABLE = "The computer that runs this model can't be reached."

export const refOf = (value) => {
  const match = /^([^/#\s]+)\/([^#\s]+?)(?:#([^#\s]+))?$/.exec(typeof value === "string" ? value : "")
  return match && { providerID: match[1], id: match[2], ...(match[3] ? { variant: match[3] } : {}) }
}
export const nameOf = (ref) => `${ref.providerID}/${ref.id}`
const same = (left, right) => Boolean(left && right) && nameOf(left) === nameOf(right)
const sameSelection = (left, right) => same(left, right) && (left.variant ?? "default") === (right.variant ?? "default")
const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value)

function mergeAgents(current, patch) {
  const next = new Map(Object.entries(current ?? {}))
  for (const [agent, value] of Object.entries(patch ?? {})) {
    if (value === null) next.delete(agent)
    else if (value === OFF || refOf(value)) next.set(agent, value)
    else throw new Error(`invalid_model:${agent}`)
  }
  return Object.fromEntries(next)
}

export function mergeSettings(current, patch = {}) {
  const next = { ...current }
  if (Object.hasOwn(patch, "fallback")) {
    if (patch.fallback !== null && !refOf(patch.fallback)) throw new Error("invalid_model:fallback")
    next.fallback = patch.fallback
  }
  if (Object.hasOwn(patch, "planLimit")) {
    if (!MODES.includes(patch.planLimit)) throw new Error("invalid_setting:planLimit")
    next.planLimit = patch.planLimit
  }
  if (Object.hasOwn(patch, "placeOpenScaleWorkers")) {
    if (typeof patch.placeOpenScaleWorkers !== "boolean") throw new Error("invalid_setting:placeOpenScaleWorkers")
    next.placeOpenScaleWorkers = patch.placeOpenScaleWorkers
  }
  next.agents = mergeAgents(current.agents, patch.agents)
  return next
}

/** The agent's own choice wins. Without one it uses the default fallback. */
export function fallbackFor(settings, agent) {
  const own = Object.hasOwn(settings.agents, agent) ? settings.agents[agent] : undefined
  if (own === OFF) return null
  return refOf(own ?? (NO_INHERIT.has(agent) ? null : settings.fallback))
}

export function reasonFor(error, provider) {
  if (isNotOnPlan(error, provider)) return "failed"
  const type = String(error?.type ?? "")
  if (LIMITS.test(type) || error?.status === 429) return "limit"
  if (type === "provider.auth") return "sign_in"
  if (error?.message === UNREACHABLE || type === "provider.transport" || type === "provider.timeout" || type === "provider.no-route") return "unreachable"
  return /memory/i.test(String(error?.message)) || error?.status === 507 ? "memory" : "failed"
}

/** A hosted service drops a connection now and then. A computer that doesn't answer is asleep. */
const isTransient = (error, hosted) => error?.message !== UNREACHABLE &&
  ((TRANSIENT.has(error?.type) && reasonFor(error) !== "memory") || (hosted && error?.type === "provider.transport"))

/** True while OpenCode's own retry on the same model is still the better choice. The first failure is attempt 2. */
export function shouldWait(event, hosted = false) {
  return event.attempt <= (hosted ? 3 : 2) && event.decision.retry && event.decision.delay <= PATIENCE && isTransient(event.error, hosted)
}

/** OpenScale Unlimited plans share the plan key prefix; the first plan's provider id stays valid. */
export const isOpenScalePlan = (providerID, key) =>
  providerID === "openscale-plan" ||
  (typeof key === "string" && key.startsWith("sk-openscale-plan-"))

/** Reads a provider's key without returning it to logs. */
async function providerKey(ctx, providerID) {
  const provider = (await ctx.provider.get({ providerID }).catch(() => null))?.data
  return providerCredential(ctx, providerID, provider)
}

async function providerCredential(ctx, providerID, provider) {
  const settings = isObject(provider?.settings) ? provider.settings : {}
  if (typeof settings.apiKey === "string" && settings.apiKey.trim()) return settings.apiKey.trim()
  const integrationID = provider?.integrationID ?? providerID
  try {
    const connection = await ctx.integration?.connection?.active(integrationID)
    if (!connection) return null
    const credential = await ctx.integration.connection.resolve(connection)
    if (typeof credential?.key === "string" && credential.key.trim() && (!credential.type || credential.type === "key")) return credential.key.trim()
  } catch {}
  return null
}

// Require the effective endpoint, not a name that a custom provider can borrow.
// A model or variant can override its provider's endpoint and credential.
function billingSettings(provider, model, ref) {
  const variant = model?.variants?.find(({ id }) => id === ref.variant)
  const baseURL = variant?.settings?.baseURL ?? model?.settings?.baseURL ?? provider?.settings?.baseURL
  let hostname
  if (typeof baseURL === "string") {
    try {
      const url = new URL(baseURL)
      if (url.protocol === "https:" && !url.username && !url.password && !url.port) hostname = url.hostname
    } catch {}
  }
  return { hostname, apiKey: variant?.settings?.apiKey ?? model?.settings?.apiKey }
}

function paysPerUse({ hostname, apiKey }, ref, credential) {
  if (hostname === "api.openuncensored.com") return true
  const key = apiKey ?? credential
  return hostname === "api.openscale.so" && !isOpenScalePlan(ref.providerID, key) &&
    typeof key === "string" && key.startsWith("sk-openscale-payg-")
}

export function meteredModelHost(provider, model, ref, credential) {
  return paysPerUse(billingSettings(provider, model, ref), ref, credential)
}

export async function oldModelBillsPerUse(ctx, model, ref, location) {
  const { data: provider } = await ctx.provider.get({ providerID: ref.providerID, location })
  const settings = billingSettings(provider, model, ref)
  // Reuse the provider from this exact location. Only resolve a stored
  // provider credential when the effective OpenScale route needs it.
  const credential = settings.hostname === "api.openscale.so" && settings.apiKey == null && !isOpenScalePlan(ref.providerID)
    ? await providerCredential(ctx, ref.providerID, provider) : undefined
  return paysPerUse(settings, ref, credential)
}

const pairedPlan = (providerID) => providerID === OPENSCALE_HOME || providerID === OPENSCALE_BACKUP
function rateLimitCode(error) {
  if (error?.type !== "provider.rate-limit") return null
  try { return JSON.parse(error.response?.body ?? "")?.error?.code }
  catch { return null }
}

export async function isOpenScaleCapacity(ctx, { model, error }, extraWorkerWait, code = rateLimitCode(error)) {
  if (!model?.id || !code) return false
  const capacity = error.status === 200 && code === "model_at_capacity"
  const ordinary = capacity && model.id.startsWith("deepseek/")
  if (!ordinary && (!(pairedPlan(model.providerID) && (capacity || (error.status === 429 && code === "plan_slots_busy"))) ||
      !await extraWorkerWait?.())) return false
  if (model.providerID === "openscale-plan") return true
  return isOpenScalePlan(model.providerID, await providerKey(ctx, model.providerID))
}

/** A sleeping computer on a private network accepts nothing, and OpenCode would wait five minutes for it. */
export function isPrivateHost(host) {
  const name = host.replace(/^\[|\]$/g, "")
  if (/^(localhost|.*\.(local|ts\.net))$/i.test(name)) return true
  const [a, b] = name.split(".").map(Number)
  if (net.isIPv4(name)) return a === 10 || a === 127 || (a === 192 && b === 168) || (a === 172 && b >= 16 && b < 32) || (a === 100 && b >= 64 && b < 128)
  return net.isIPv6(name) && /^(::1$|f[cd])/i.test(name)
}

function canConnect(url) {
  return new Promise((resolve) => {
    const socket = net.connect({ host: url.hostname.replace(/^\[|\]$/g, ""), port: Number(url.port) || (url.protocol === "https:" ? 443 : 80) })
    const finish = (value) => { socket.destroy(); resolve(value) }
    socket.setTimeout(CONNECT_TIMEOUT, () => finish(false))
    socket.once("connect", () => finish(true))
    socket.once("error", () => finish(false))
  })
}

/** Match stock's explicit variant and settings precedence without opening a credential directory. */
function claudeRoute(provider, model, variant) {
  const selected = variant && variant !== "default" ? model.variants?.find((row) => row.id === variant) : undefined
  if (variant && variant !== "default" && !selected) return null
  const layers = [selected?.settings, model.settings, provider.settings]
  const get = (key) => layers.find((settings) => settings?.[key] !== undefined)?.[key]
  // A directory does not identify the account when a model overrides credentials or request authentication.
  if (["apiKey", "authToken"].some((key) => typeof get(key) === "string") ||
    [model, selected].some((row) => Object.keys(row?.headers ?? {}).length || Object.keys(row?.body ?? {}).length)) return null
  const url = get("baseURL")
  if (typeof url === "string" && url.includes("${")) return null
  const dirs = [get("configDir")].flat().filter((dir) => typeof dir === "string")
  const inherited = process.env.CLAUDE_CONFIG_DIR
  if (!dirs.length && inherited && isAbsolute(inherited)) dirs.push(inherited)
  const folders = [...new Set(dirs.map((dir) => resolve(dir.startsWith("~/") ? join(homedir(), dir.slice(2)) : dir)))]
  return folders.length > 1 ? null : { folder: folders[0], url }
}

/** The model refused what this conversation sent, so it still works in the others. A missing model (404) doesn't. */
export const isAboutConversation = (error) => error?.type === "provider.invalid-request" && error.status !== 404

/** How long to leave a model alone after it failed. */
export function restFor({ error, decision }, provider, hosted = false) {
  if (isPlanLimit(error, provider)) return LIMIT_RETRY_AFTER
  if (reasonFor(error, provider) !== "limit") return hosted && isTransient(error, hosted) ? BUSY_RETRY_AFTER : RETRY_AFTER
  // Too many requests at once clears quickly, unless the provider names a longer wait.
  return Math.min(LIMIT_RETRY_AFTER, Math.max(BUSY_RETRY_AFTER, decision?.retry ? decision.delay : 0))
}

// Shared by every folder this server has open. A model rests for everyone, or for one conversation.
const restingUntil = new Map()
const restKey = (ref, sessionID) => sessionID ? `${nameOf(ref)} ${sessionID}` : nameOf(ref)
const isResting = (ref, sessionID, includeCapacity = true) => [restKey(ref), restKey(ref, sessionID)].some((key) => {
  const rest = restingUntil.get(key)
  return rest?.until > Date.now() && (includeCapacity || !rest.capacityBusy)
})
function rest(ref, sessionID, time, capacityBusy) {
  for (const [key, { until }] of restingUntil) if (until <= Date.now()) restingUntil.delete(key)
  restingUntil.set(restKey(ref, sessionID), { until: Date.now() + time, capacityBusy })
}
function wakeModel(ref, sessionID) {
  restingUntil.delete(restKey(ref))
  restingUntil.delete(restKey(ref, sessionID))
}

/** OpenCode fails the owner's message when a hook throws, so an error here is only logged. */
const quietly = (name, run) => async (event) => {
  try { await run(event) } catch (error) { console.error(`${ID} ${name}:`, error?.message ?? error) }
}

export default {
  id: ID,
  async setup(ctx) {
    const rows = (value) => Array.isArray(value) ? value : value?.data ?? []
    const objects = { input: { type: "object" }, output: { type: "object" } }
    const limits = ctx.rpc({ id: "unbound.limits", methods: { getPlanAgents: objects }, events: {} })
    const PLAN_AGENTS_TTL = 30_000
    const PLAN_AGENTS_RETRY = 1_000
    const DEFAULT_PLAN_AGENTS = Object.freeze({ default: DEFAULT_SLOTS, agents: {} })
    let planAgentsCache = null
    let planAgentsAt = 0
    let planAgentsFailedAt = 0
    let planAgentsLoading = null

    /** Learn per-plan agent counts from Limits in the background; placement uses the known 16 default until it arrives. */
    function refreshPlanAgents() {
      if (planAgentsLoading) return planAgentsLoading
      planAgentsLoading = Promise.resolve().then(() => limits.getPlanAgents({})).catch(() => null).then((reply) => {
        if (!isObject(reply)) {
          planAgentsFailedAt = Date.now()
          return planAgentsCache
        }
        const agents = {}
        if (isObject(reply.agents)) {
          for (const [provider, count] of Object.entries(reply.agents)) {
            if (typeof provider !== "string" || !provider || !Number.isSafeInteger(count) || count < 1) continue
            agents[provider] = count
          }
        }
        const fallback = Number.isSafeInteger(reply.default) && reply.default > 0 ? reply.default : DEFAULT_SLOTS
        planAgentsCache = { default: fallback, agents }
        planAgentsAt = Date.now()
        planAgentsFailedAt = 0
        return planAgentsCache
      }).catch(() => {
        planAgentsFailedAt = Date.now()
        return planAgentsCache
      }).finally(() => { planAgentsLoading = null })
      return planAgentsLoading
    }

    function openScalePlanAgents() {
      const now = Date.now()
      const due = planAgentsCache
        ? now - planAgentsAt >= PLAN_AGENTS_TTL
        : !planAgentsFailedAt || now - planAgentsFailedAt >= PLAN_AGENTS_RETRY
      if (due) refreshPlanAgents()
      return planAgentsCache ?? DEFAULT_PLAN_AGENTS
    }
    async function readForRestore(sessionID) {
      if (typeof sessionID !== "string" || !sessionID) return null
      const session = await ctx.session.get({ sessionID }).catch((error) => {
        if (error?.status === 404 || error?.name === "SessionNotFoundError" || error?._tag === "SessionNotFoundError") return null
        throw error
      })
      return session?.id === sessionID ? session : null
    }
    const getSession = (sessionID) => readForRestore(sessionID).catch(() => null)

    async function readStoredSettings() {
      const raw = await ctx.storage.get(SETTINGS)
      return { revision: raw?.revision ?? 0, settings: raw?.settings ?? {} }
    }

    function effectiveSettings(raw) {
      const placement = ctx.options?.placeOpenScaleWorkers === true ? { placeOpenScaleWorkers: true } : {}
      return { revision: raw.revision, settings: { ...DEFAULTS, ...placement, ...raw.settings } }
    }

    async function readSettings() {
      return effectiveSettings(await readStoredSettings())
    }

    async function readProject(projectSessionID) {
      // Separate from legacy settings so old plugin versions can still read and write them.
      const raw = await ctx.storage.get(PROJECT + projectSessionID)
      return { revision: raw?.revision ?? 0, projectAgents: raw?.projectAgents ?? {} }
    }

    async function requireProject(projectSessionID) {
      const root = await getSession(projectSessionID)
      if (!root || root.parentID != null || root.fork != null) throw new Error("invalid_project")
      return root
    }

    async function readProjectSettings(projectSessionID) {
      const [{ settings }, project] = await Promise.all([readSettings(), readProject(projectSessionID)])
      return { projectSessionID, settings, ...project }
    }

    async function agentsAt(session) {
      const location = session.location && { directory: session.location.directory, workspace: session.location.workspaceID }
      // Stock inherits the caller's workspace when none is supplied; do not look up a local root there.
      if (ctx.location?.workspaceID && !location?.workspace) throw new Error("invalid_project")
      return rows(await ctx.agent.list(location ? { location } : undefined))
    }

    async function fallbackIn(settings, agent, session) {
      if (agent && !NO_INHERIT.has(agent)) {
        const root = await sessionRoot(session, getSession, true)
        if (root) {
          const { projectAgents } = await readProject(root.id)
          if (Object.hasOwn(projectAgents, agent) &&
            (await agentsAt(root)).some((row) => row.id === agent && canOverride(row))) {
            return refOf(projectAgents[agent])
          }
        }
      }
      return fallbackFor(settings, agent)
    }

    /** Returns the fallback only when it can take over now. */
    async function usableFallback(settings, agent, current, session) {
      if (!current) return null
      const target = await fallbackIn(settings, agent, session)
      const sessionID = session?.id
      if (!target || same(target, current) || isResting(target, sessionID)) return null
      const models = rows(await ctx.model.list())
      const targetModel = models.find((model) => same(model, target) && model.enabled !== false)
      if (!targetModel) return null
      if (current.providerID === "claude-agent" && target.providerID === current.providerID) {
        const currentModel = models.find((model) => same(model, current))
        const provider = (await ctx.provider.get({ providerID: current.providerID }).catch(() => null))?.data
        if (!currentModel || !provider) return null
        const before = claudeRoute(provider, currentModel, current.variant)
        const after = claudeRoute(provider, targetModel, target.variant)
        if (!before || !after || before.folder !== after.folder || before.url !== after.url) return null
      }
      if (settings.planLimit !== "continue" && (await pause.limitOf(target)).reached === true) return null
      return target
    }

    async function agentOf(session) {
      const agents = rows(await ctx.agent.list())
      return agents.find((agent) => session.agent ? agent.id === session.agent : !agent.hidden && agent.mode !== "subagent")
    }

    /** A conversation without a model of its own follows its agent, then the server's default. */
    async function modelOf(session) {
      if (session.model) return session.model
      const chosen = (await agentOf(session))?.model
      if (chosen) return chosen
      const standard = await ctx.model.default()
      return standard?.data ?? standard
    }

    async function move(session, current, target, reason) {
      const key = SESSION + session.id
      const record = await ctx.storage.get(key)
      const from = record?.active && same(record.active.to, current) ? record.active.from : current
      if (session.parentID && ctx.options?.placeOpenScaleWorkers === true) {
        await switchFallbackWorker(ctx, session.id, current, target)
      } else {
        await ctx.session.switchModel({ sessionID: session.id, model: target })
      }
      const change = { at: Date.now(), from: current, to: target, reason }
      await ctx.storage.set(key, {
        active: same(from, target) ? null : { from, to: target },
        changes: [...(record?.changes ?? []), change].slice(-20),
      })
    }

    const labelOf = async (ref) => rows(await ctx.model.list()).find((model) => same(model, ref))?.name ?? ref.id
    const pause = await setupPause(ctx, { readSettings, usableFallback, agentOf, move, nameOf, labelOf })

    let noticeChanged = async () => {}
    let routing
    const notices = createModelSettingsNotices({
      storage: ctx.storage,
      restore: (...args) => {
        if (!routing) throw new Error("routing_unavailable")
        return routing.restore(...args)
      },
      changed: (change) => noticeChanged(change),
    })
    async function noticeProject(projectSessionID) {
      const root = await getSession(projectSessionID)
      if (!isNoticeProject(root) || root.location?.directory !== ctx.location?.directory ||
        root.location?.workspaceID !== ctx.location?.workspaceID) throw new Error("invalid_project")
      return root
    }
    async function recordNotice(root, entry) {
      let toName = entry.to.id, billsPerUse = false
      try {
        const location = { directory: root.location.directory,
          ...(root.location.workspaceID ? { workspace: root.location.workspaceID } : {}) }
        const models = rows(await ctx.model.list({ location }))
        toName = models.find((model) => same(model, entry.to))?.name ?? toName
        const before = models.find((model) => same(model, entry.from))
        billsPerUse = await oldModelBillsPerUse(ctx, before, entry.from, location)
      } catch { /* Catalog activation or billing data can be unavailable. The receipt still applies. */ }
      await notices.record(root.id, { ...entry, toName, billsPerUse })
    }

    async function workerRoute(parentID, workerID, selected) {
      const explicit = refOf(selected)
      if (selected != null && selected !== "" && explicit?.providerID !== OPENSCALE_HOME) return null
      if ((await readSettings()).settings.placeOpenScaleWorkers === false) return null
      const parent = await getSession(parentID)
      const root = await sessionRoot(parent, getSession, true)
      if (!root) return null
      if ((await modelOf(root))?.providerID === OPENSCALE_BACKUP) return null
      const { projectAgents } = await readProject(root.id)
      const configured = Object.hasOwn(projectAgents, workerID) ? projectAgents[workerID] : undefined
      if (configured === OFF) return null
      const worker = rows(await ctx.agent.list()).find((row) => row.id === workerID && row.mode !== "primary" && canOverride(row))
      if (!worker) return null
      const home = explicit ?? worker.model ?? (await modelOf(parent))
      if (home?.providerID !== OPENSCALE_HOME) return null
      const target = refOf(configured)
      // The project's own model, filled in for a worker outside the project's folder, wasn't named by anybody.
      const inherited = explicit && root.location?.directory !== parent.location?.directory &&
        sameSelection(explicit, (await agentsAt(root)).find((row) => row.id === workerID)?.model)
      const backup = (!explicit || inherited) && target?.providerID === OPENSCALE_BACKUP && target.id === home.id
        ? target
        : { ...home, providerID: OPENSCALE_BACKUP }
      const usable = async () => {
        const model = rows(await ctx.model.list()).find((row) => same(row, backup) && row.enabled !== false)
        if (!model || (backup.variant && backup.variant !== "default" && !model.variants?.some((v) => v.id === backup.variant))) return false
        const keys = await Promise.all([home, backup].map((ref) => providerKey(ctx, ref.providerID)))
        if (!keys.every((key) => key?.startsWith("sk-openscale-plan-")) || keys[0] === keys[1]) return false
        const { settings } = await readSettings()
        if (settings.placeOpenScaleWorkers === false || isResting(backup) ||
          (settings.planLimit !== "continue" && blocksRequest(await pause.limitOf(backup)))) return false
        return (await readSettings()).settings.placeOpenScaleWorkers !== false
      }
      const config = openScalePlanAgents()
      const slotOf = (providerID) => Object.hasOwn(config?.agents ?? {}, providerID)
        ? config.agents[providerID] : (config?.default ?? DEFAULT_SLOTS)
      return { home, backup, usable, slots: { home: slotOf(home.providerID), backup: slotOf(backup.providerID) } }
    }

    async function resumeWorker(parentID, childID, selected) {
      const request = refOf(selected)
      if (request?.providerID !== OPENSCALE_HOME) return null
      const child = await getSession(childID)
      if (child?.parentID !== parentID || child.model?.id !== request.id || !await isPlacedWorker(ctx, child)) return null
      let variant = child.model.variant
      if (request.variant && request.variant !== variant) {
        const model = rows(await ctx.model.list()).find((row) => same(row, child.model))
        if (request.variant === "default" || model?.variants?.some((item) => item.id === request.variant)) variant = request.variant
      }
      return `${nameOf(child.model)}${variant && variant !== "default" ? `#${variant}` : ""}`
    }

    async function pairedWorkerWait(event) {
      if (ctx.options?.placeOpenScaleWorkers !== true) return false
      const session = await getSession(event.sessionID)
      if (!session?.parentID) return false
      const model = await modelOf(session)
      if (!same(model, event.model)) return false
      if (await isPlacedWorker(ctx, { ...session, model }, { awaitLaunch: true })) return true
      const { settings } = await readSettings()
      if (settings.placeOpenScaleWorkers === false) return false
      const root = await sessionRoot(session, getSession, true)
      if (!root || (await modelOf(root))?.providerID === OPENSCALE_BACKUP) return false
      const target = await fallbackIn(settings, event.agent, session)
      const otherPlan = event.model.providerID === OPENSCALE_HOME ? OPENSCALE_BACKUP : OPENSCALE_HOME
      return target?.providerID === otherPlan
    }

    // A worker that moved to its own worktree has left the project's settings behind, so OpenCode would start its helpers
    // on the main setting for their kind. They still belong to the project. Runs before placement, which needs the model.
    async function projectModel(parentID, workerID) {
      const parent = await getSession(parentID)
      const root = await sessionRoot(parent, getSession, true)
      if (!root?.location || root.id === parent.id || root.location.directory === parent.location?.directory) return null
      const [wanted, here] = await Promise.all([root, parent].map(async (session) =>
        (await agentsAt(session)).find((row) => row.id === workerID)?.model))
      if (!wanted || sameSelection(wanted, here)) return null
      return asReference(wanted)
    }
    const asReference = (model) => `${nameOf(model)}${model.variant && model.variant !== "default" ? `#${model.variant}` : ""}`
    // A worker that got a named model for one follow-up goes back to its kind's model with the next one. A worker that
    // was started with a named model is that job, so it keeps it.
    async function afterNamedFollowUp(sessionID) {
      const note = await ctx.storage.get(namedKey(sessionID))
      if (!note?.followUp) return null
      const worker = await getSession(sessionID)
      const root = worker?.parentID ? await sessionRoot(worker, getSession, true) : null
      // A model that was kept or picked for it counts until its kind's setting changes again.
      const kept = note.kept && (await routing?.choiceOf?.(sessionID))?.since === note.kept.since ? note.kept.model : null
      const model = note.model ?? kept ?? (root && (await agentsAt(root)).find((row) => row.id === worker.agent)?.model)
      if (note.model) await ctx.storage.set(namedKey(sessionID), { at: note.at, model: note.model })
      else await ctx.storage.remove(namedKey(sessionID))
      return model && !sameSelection(model, worker.model) ? asReference(model) : null
    }
    // Remembered before this plugin fills in a model of its own, so only one that the caller named counts.
    const naming = new Map()
    if (ctx.tool?.hook) {
      await ctx.tool.hook("execute.before", quietly("project model", async (event) => {
        if (event.tool !== "subagent" || typeof event.input?.agent !== "string") return
        if (event.input.model) {
          const key = `${event.sessionID}/${event.id}`
          naming.set(key, null)
          const choice = event.input.sessionID && !await ctx.storage.get(namedKey(event.input.sessionID))
            ? await routing?.choiceOf?.(event.input.sessionID) : null
          if (choice?.chosen) naming.set(key, { model: choice.model, since: choice.since })
          return
        }
        const model = event.input.sessionID ? await afterNamedFollowUp(event.input.sessionID)
          : await projectModel(event.sessionID, event.input.agent)
        if (model) event.input = { ...event.input, model }
      }))
      await ctx.tool.hook("execute.after", quietly("named model", async (event) => {
        const call = `${event.sessionID}/${event.id}`
        if (event.tool !== "subagent" || !naming.has(call)) return
        const chosen = naming.get(call)
        naming.delete(call)
        const sessionID = event.status === "completed" && event.result?.metadata?.sessionID
        if (!sessionID) return
        // `model` is the one the worker was started with, when that was named.
        const before = event.input?.sessionID ? await ctx.storage.get(namedKey(sessionID)) : null
        const model = event.input?.sessionID ? before?.model : (await getSession(sessionID))?.model
        const kept = chosen ?? before?.kept
        await ctx.storage.set(namedKey(sessionID), { at: Date.now(), ...(model ? { model } : {}), ...(kept ? { kept } : {}),
          ...(event.input?.sessionID ? { followUp: true } : {}) })
      }))
    }

    let stopPlacement
    if (ctx.options?.placeOpenScaleWorkers === true) {
      openScalePlanAgents()
      await quietly("worker placement setup", async () => {
        stopPlacement = await setupWorkerPlacement(ctx, { candidate: workerRoute, resume: resumeWorker, quietly })
      })()
    }

    routing = ctx.options?.followModelSettings !== false && await setupSettingsRouting(ctx, {
      getSession, rootOf: (session) => sessionRoot(session, getSession, true),
      readForRestore, noticeRootOf: (session, read = getSession) => sessionRoot(session, read),
      onNotice: recordNotice, onProjectDeleted: (projectSessionID) => notices.remove(projectSessionID),
      restoreModel: async (session, model) => {
        await ctx.session.switchModel({ sessionID: session.id, model })
      },
      isAutomatic: async (session, selection) => {
        const { changes } = await ctx.storage.get(SESSION + session.id) ?? {}
        return changes?.some(({ at, from, to }) => Math.abs(at - selection.time.created) <= 250 &&
          sameSelection(from, selection.previous) && sameSelection(to, selection.model))
      },
      switchModel: async (session, desired, { running }) => {
        let target = desired
        const placed = ctx.options?.placeOpenScaleWorkers === true && await isPlacedWorker(ctx, session)
        // Only a worker that placement itself moved to the second plan stays there. Any other one follows the setting.
        if (running && placed && desired.providerID === OPENSCALE_HOME) {
          target = { ...desired, providerID: session.model.providerID }
        }
        const changed = !sameSelection(session.model, target)
        if (changed) {
          if (target.providerID !== desired.providerID) {
            const scope = { directory: session.location.directory,
              ...(session.location.workspaceID ? { workspace: session.location.workspaceID } : {}) }
            const available = rows(await ctx.model.list({ location: scope })).find((model) => same(model, target) && model.enabled !== false)
            if (!available || target.variant && target.variant !== "default" &&
              !available.variants?.some(({ id }) => id === target.variant)) return false
          }
          if (session.parentID && ctx.options?.placeOpenScaleWorkers === true) {
            await switchFallbackWorker(ctx, session.id, session.model, target)
            if (placed && target.providerID === OPENSCALE_BACKUP) await preserveWorkerPlacement(ctx, session, target)
          } else await ctx.session.switchModel({ sessionID: session.id, model: target })
        }
        const key = SESSION + session.id
        const record = await ctx.storage.get(key)
        if (record?.active) await ctx.storage.set(key, { ...record, active: null })
        return changed ? target : null
      },
    }).catch(() => { console.warn("unbound.fallback: model settings hook not available") })

    // Before a turn: go back to the chosen model when it had time to recover, or skip one known to fail.
    await ctx.session.hook("prompt", quietly("prompt", async (event) => {
      const { settings } = await readSettings()
      const session = await ctx.session.get({ sessionID: event.sessionID })
      let current = await modelOf(session)
      if (!current) return
      await pause.onPrompt(event, session)

      const key = SESSION + session.id
      const record = await ctx.storage.get(key)
      if (record?.active && !sameSelection(record.active.to, current)) {
        // A model or effort picked by the owner replaces the active fallback.
        await ctx.storage.set(key, { ...record, active: null })
        wakeModel(current, session.id)
      } else if (record?.active && !isResting(record.active.from, session.id) &&
        (settings.planLimit === "continue" || !blocksRequest(await pause.limitOf(record.active.from)))) {
        await move(session, current, record.active.from, "recovered")
        current = record.active.from
      }

      // Ordinary workers can rest a model after a capacity refusal. That isn't a reason to
      // move a placed worker away on its next prompt, but real failures still apply.
      const resting = isResting(current, session.id) &&
        (isResting(current, session.id, false) || ctx.options?.placeOpenScaleWorkers !== true || !await isPlacedWorker(ctx, session))
      const reason = resting && !await pause.tryWithoutCredits(current) ? "resting"
        : await pause.leaves(session, current) ? "limit" : null
      if (!reason) return
      const target = await usableFallback(settings, (await agentOf(session))?.id, current, session)
      if (target) await move(session, current, target, reason)
    }))

    // Models on a private network. The others are hosted.
    const watched = new Set()
    await ctx.session.hook("retry", quietly("retry", async (event) => {
      if (KEEP_MODEL.has(event.error.type) || await pause.onRetry(event)) return
      const extraWorkerWait = () => pairedWorkerWait(event)
      const code = rateLimitCode(event.error)
      if (ctx.options?.waitForOpenScaleCapacity === true && await isOpenScaleCapacity(ctx, event, extraWorkerWait, code)) {
        // Keep this turn on the plan. Stock keeps its ten-retry cap and owns the step's tool history.
        // 5, 10, 20, 40, 80, then five 150 second waits, plus a little jitter.
        if (event.decision.retry) {
          const delay = Math.min(OPENSCALE_GAP_MAX, 5000 * 2 ** (event.attempt - 2))
          event.decision = { retry: true, delay: Math.max(event.decision.delay, Math.ceil(delay * (1 + 0.05 * Math.random()))) }
        }
        return
      }
      if (shouldWait(event, !watched.has(event.model.providerID))) return
      const session = await ctx.session.get({ sessionID: event.sessionID })
      // Titles and summaries can use a model of their own. Their failure says nothing about the conversation's.
      if (!same(await modelOf(session), event.model) || event.agent !== (await agentOf(session))?.id) return
      const reason = reasonFor(event.error, event.model.providerID)
      const capacityBusy = pairedPlan(event.model.providerID) &&
        (event.error.status === 429 && code === "plan_slots_busy" || event.error.status === 200 && code === "model_at_capacity")
      rest(event.model, isAboutConversation(event.error) ? session.id : undefined,
        restFor(event, event.model.providerID, !watched.has(event.model.providerID)), capacityBusy)
      const { settings } = await readSettings()
      const target = await usableFallback(settings, event.agent, event.model, session)
      if (!target) return
      await move(session, event.model, target, reason)
      event.decision = { retry: true, delay: 0 }
    }))

    // Checks only computers on a private network, and only when a fallback could take over.
    const reachedAt = new Map()
    await ctx.session.hook("model.request", quietly("model.request", async (event) => {
      const { providerID } = event.model
      // A plan-limit pause redirects requests to NOWHERE; don't mistake that for a private host.
      if (watched.has(providerID) || event.baseURL === NOWHERE || !URL.canParse(event.baseURL) || !isPrivateHost(new URL(event.baseURL).hostname)) return
      watched.add(providerID)
      await ctx.session.hook("http.request", quietly("http.request", async (request) => {
        const url = new URL(request.request.url)
        if (Date.now() - (reachedAt.get(url.origin) ?? 0) < MINUTE / 2) return
        const { settings } = await readSettings()
        const session = await getSession(request.sessionID)
        if (!await fallbackIn(settings, request.agent, session)) return
        if (await canConnect(url)) {
          reachedAt.set(url.origin, Date.now())
          return
        }
        if (!await usableFallback(settings, request.agent, request.model, session)) return
        request.response = Response.json({ error: { message: UNREACHABLE } }, { status: 503 })
      }), { providerID })
    }))

    const stop = new AbortController()
    ;(async () => {
      for await (const { type, data } of ctx.event.subscribe({ types: ["session.step.ended", "session.model.selected", "credential.updated", "credential.switched"], signal: stop.signal })) {
        if (type.startsWith("session.")) {
          if (!restingUntil.size) continue
          const session = await ctx.session.get({ sessionID: data.sessionID }).catch(() => null)
          // Any good answer shows that the model works again, and a model the owner picks gets a try.
          // This plugin's own moves never go to a resting model.
          const model = type === "session.step.ended" ? session && await modelOf(session).catch(() => null) : !session?.parentID && data.model
          if (model) wakeModel(model, data.sessionID)
          continue
        }
        // Another account or a fresh sign-in has limits and errors of its own.
        for (const key of restingUntil.keys()) if (key.startsWith(`${data.integrationID}/`)) restingUntil.delete(key)
        pause.forget(data.integrationID)
      }
    })().catch((error) => stop.signal.aborted || console.error(`${ID}:`, error?.message ?? error))

    const old = await ctx.storage.scan({ prefix: SESSION, limit: 1000 })
    for (const { key, value } of old.entries) {
      if ((value?.changes?.at(-1)?.at ?? 0) < Date.now() - KEEP_SESSIONS) await ctx.storage.remove(key)
    }

    const projectError = (input, error) => ({
      ok: false,
      ...(typeof input?.projectSessionID === "string" ? { projectSessionID: input.projectSessionID } : {}),
      error: String(error?.message ?? error),
    })
    const registered = await ctx.rpc.register({
      id: ID,
      methods: { getFallbacks: objects, updateFallbacks: objects, getProjectFallbacks: objects, updateProjectFallbacks: objects,
        getChanges: objects, getPauses: objects,
        getModelSettingsNotice: objects, keepModelSettingsNotice: objects, applyProjectModelSettings: objects },
      events: { pause: { schema: { type: "object" } }, modelSettingsNotice: { schema: { type: "object" } } },
    }, {
      getFallbacks: readSettings,
      getPauses: async () => ({ pauses: await pause.list() }),
      getModelSettingsNotice: async (input) => {
        try {
          const root = await noticeProject(input?.projectSessionID)
          if (!routing) return { notice: null }
          return await notices.read(root.id, async (sessionID) => Boolean(await readForRestore(sessionID)))
        } catch { return { ok: false, error: "notice_unavailable" } }
      },
      keepModelSettingsNotice: async (input) => {
        try {
          await noticeProject(input?.projectSessionID)
          if (!routing) return { ok: false, error: "notice_unavailable" }
          return await notices.keep(input)
        } catch { return { ok: false, error: "notice_unavailable" } }
      },
      applyProjectModelSettings: async (input) => {
        try {
          const root = await noticeProject(input?.projectSessionID)
          if (!routing) return { ok: false, error: "unmanaged_model" }
          const model = (value) => {
            if (typeof value?.providerID !== "string" || typeof value?.id !== "string" ||
              (value.variant != null && typeof value.variant !== "string")) return null
            const ref = refOf(`${value.providerID}/${value.id}${value.variant ? "#" + value.variant : ""}`)
            return sameSelection(ref, value) ? ref : null
          }
          const desired = model(input.model)
          const expected = input.expectedModel === null ? null : model(input.expectedModel)
          if (!desired || (input.expectedModel !== null && !expected)) return { ok: false, error: "invalid_model" }
          const expectedAgent = input.expectedAgent
          if (expectedAgent !== null && typeof expectedAgent !== "string") return { ok: false, error: "invalid_agent" }
          return await routing.applyToMain(root.id, desired, expected, expectedAgent)
        } catch { return { ok: false, error: "routing_unavailable" } }
      },
      // RPC errors reach the app without their text, so return the reason instead.
      updateFallbacks: (input) => serialize(SETTINGS, async () => {
        const current = await readStoredSettings()
        if (Number.isInteger(input?.expectedRevision) && input.expectedRevision !== current.revision) throw new Error("settings_conflict")
        const next = { revision: current.revision + 1, settings: mergeSettings(current.settings, input?.settings) }
        await ctx.storage.set(SETTINGS, next)
        return { ok: true, ...effectiveSettings(next) }
      }).catch((error) => ({ ok: false, error: String(error?.message ?? error) })),
      getProjectFallbacks: async (input) => {
        try {
          const root = await requireProject(input?.projectSessionID)
          return await readProjectSettings(root.id)
        } catch (error) { return projectError(input, error) }
      },
      updateProjectFallbacks: async (input) => {
        try {
          const root = await requireProject(input?.projectSessionID)
          const patch = input.settings
          if (!isObject(patch) || !Object.hasOwn(patch, "agents") || !isObject(patch.agents) ||
            Object.keys(patch).some((key) => key !== "agents")) throw new Error("invalid_setting:agents")
          return await serialize(PROJECT + root.id, async () => {
            const current = await readProjectSettings(root.id)
            if (input.expectedRevision !== undefined && input.expectedRevision !== current.revision) throw new Error("settings_conflict")
            const changed = Object.entries(patch.agents).filter(([, value]) => value !== null)
            if (changed.length) {
              const agents = await agentsAt(root)
              for (const [id] of changed) {
                if (!agents.some((agent) => agent.id === id && canOverride(agent))) throw new Error(`invalid_agent:${id}`)
              }
            }
            const next = { revision: current.revision + 1, projectAgents: mergeAgents(current.projectAgents, patch.agents) }
            await ctx.storage.set(PROJECT + root.id, next)
            return { ok: true, ...current, ...next }
          })
        } catch (error) { return projectError(input, error) }
      },
      getChanges: async (input) => {
        const changes = (await ctx.storage.get(SESSION + input?.sessionID))?.changes ?? []
        if (!changes.length) return { changes }
        const models = rows(await ctx.model.list())
        const label = (ref) => models.find((model) => same(model, ref))?.name ?? ref.id
        return { changes: changes.map((change) => ({ ...change, fromName: label(change.from), toName: label(change.to) })) }
      },
    })
    pause.onChange((change) => registered.events.emit("pause", change))
    noticeChanged = (change) => registered.events.emit("modelSettingsNotice", change)
    return () => {
      routing?.stop?.()
      stop.abort()
      stopPlacement?.()
      pause.stop()
    }
  },
}
