import { homedir } from "node:os"
import { join } from "node:path"
import { setTimeout as delay } from "node:timers/promises"
import { fileStamps, isAutomationPrompt, settingsNative } from "./settings-native.mjs"

const PREFIX = "unbound.fallback.model-settings:"
/** Where a worker is noted whose model was named for its job. */
export const namedKey = (sessionID) => PREFIX + "named:" + sessionID
const shared = globalThis[Symbol.for(PREFIX)] ??= { locks: new Map(), queued: new Map(), explicit: new Map(), config: new Map(), ready: new Map(), waiters: new Map() }
// Keep Part A's inbox-ID sets compatible across in-process updates. Only
// events observed by this version carry a timestamp for a quiet receipt.
const queuedTimes = shared.queuedTimes ??= new Map()
const wasQueued = (id, at) => [...(queuedTimes.get(id)?.values() ?? [])].some((time) => time <= at)
const equal = (a, b) => a?.id === b?.id && a?.providerID === b?.providerID &&
  (a?.variant ?? "default") === (b?.variant ?? "default")

function ref(value) {
  if (typeof value === "string") {
    const parts = /^([^/#]+)\/([^#]+)(?:#([^#]+))?$/.exec(value)
    return parts && { providerID: parts[1], id: parts[2], ...(parts[3] ? { variant: parts[3] } : {}) }
  }
  const id = value?.id ?? value?.model
  if (typeof value?.providerID !== "string" || typeof id !== "string") return null
  return { providerID: value.providerID, id, ...(value.variant ? { variant: value.variant } : {}) }
}

export function pickRoute(state, agent) {
  return state?.agents && Object.hasOwn(state.agents, agent) ? state.agents[agent] : state?.defaultModel
}

// Persist only effective routing, not config text or model inventories. The
// source path helps order a file save against a later in-chat selection.
export function nextRouting(previous, snapshot, now, stamps = {}) {
  const beforeDefault = previous?.defaultModel
  function change(before, after) {
    const model = after?.model ?? null
    const source = after?.source ?? null
    if (before && equal(before.model, model)) {
      return before.source === source ? before : { ...before, source }
    }
    const written = Math.min(now, Math.max(stamps[source] ?? 0, stamps[before?.source] ?? 0))
    const changedAt = written > (before?.written ?? 0) ? written : now
    const since = previous ? Math.max(changedAt, (before?.since ?? 0) + 1) : 0
    return { model, source, since, written }
  }
  const defaultModel = change(beforeDefault, snapshot.defaultModel)
  const agents = Object.create(null)
  // The previous own role remains tracked when a selector is removed: the
  // removal, not the default's original change, supersedes older picks.
  for (const key of new Set([...Object.keys(previous?.agents ?? {}), ...Object.keys(snapshot.agents)])) {
    agents[key] = change(pickRoute(previous, key), Object.hasOwn(snapshot.agents, key) ? snapshot.agents[key] : snapshot.defaultModel)
  }
  const same = previous?.defaultModel === defaultModel &&
    Object.keys(previous.agents).length === Object.keys(agents).length &&
    Object.keys(agents).every((key) => previous.agents[key] === agents[key])
  return same ? previous : { defaultModel, agents, observed: Math.max(now, (previous?.observed ?? 0) + 1) }
}

// Seed a previously closed project from the managed configuration only
// when the effective field really came from the same document.
export function inheritRouting(state, global) {
  if (!global) return state
  const inherit = (local, inherited) => local.source && local.source === inherited?.source &&
    inherited.since > local.since && equal(local.model, inherited.model)
    ? { ...local, since: inherited.since, written: inherited.written }
    : local
  const defaultModel = inherit(state.defaultModel, global.defaultModel)
  const agents = Object.fromEntries(Object.entries(state.agents).map(([id, route]) => [id, inherit(route, pickRoute(global, id))]))
  return defaultModel === state.defaultModel && Object.keys(agents).every((id) => agents[id] === state.agents[id])
    ? state : { ...state, defaultModel, agents }
}

const configs = (directory) => [join(directory, "opencode.json"), join(directory, "opencode.jsonc")]
const locationKey = (location) => JSON.stringify([location.workspaceID ?? null, location.directory])
const configHome = () => process.env.OPENCODE_CONFIG_DIR ||
  join(process.env.XDG_CONFIG_HOME || join(homedir(), ".config"), "opencode")

async function snapshot(native, location) {
  const documents = await native.config(location)
  if (!Array.isArray(documents)) return null
  // Config documents are decoded before external plugin activation. The
  // runtime agent catalog can temporarily omit configured models until the
  // built-in config agent plugin activates; that is not a settings change.
  const paths = new Set()
  const agents = Object.create(null)
  let defaultModel, configuredDefaultAgent
  for (const { type, path, info } of documents) {
    if (type !== "document" || !info) continue
    if (typeof path === "string") paths.add(path)
    if (info.model !== undefined) defaultModel = { model: ref(info.model), source: path }
    if (typeof info.default_agent === "string") configuredDefaultAgent = info.default_agent
    for (const [agent, setting] of Object.entries(info.agents ?? {})) {
      if (setting?.model !== undefined) agents[agent] = { model: ref(setting.model), source: path }
    }
  }
  return {
    defaultModel, configuredDefaultAgent, agents, documents: paths,
    paths: [...new Set([
      ...configs(location.directory), ...configs(join(location.directory, ".opencode")), ...configs(configHome()),
      ...paths,
    ])],
  }
}

async function defaultAgentAt(ctx, location) {
  const { data } = await ctx.agent.list({ location: {
    directory: location.directory, ...(location.workspaceID ? { workspace: location.workspaceID } : {}),
  } })
  return data?.find((agent) => !agent.hidden && agent.mode !== "subagent")?.id
}

function serialize(key, run) {
  const done = (shared.locks.get(key) ?? Promise.resolve()).catch(() => {}).then(run)
  shared.locks.set(key, done)
  return done.finally(() => { if (shared.locks.get(key) === done) shared.locks.delete(key) })
}

const sameStamps = (a, b) => Object.keys(b).every((key) => a[key] === b[key])
const modelTime = (entry) => entry?.type === "model-switched" ? entry.time?.created : undefined

export function isNoticeProject(session) {
  const sidebar = session?.metadata?.["unbound.sidebar"]
  return typeof session?.id === "string" && session.parentID == null && session.fork == null &&
    session.time?.archived == null && (typeof sidebar?.primary === "boolean" || sidebar?.project === true)
}

function catalogReady(scope, at) {
  const config = shared.config.get(scope)
  if (!config || at < config) return
  shared.ready.set(scope, config)
  for (const check of shared.waiters.get(scope) ?? []) check()
}

async function waitForCatalog(scope, changedAt, signal) {
  if ((shared.ready.get(scope) ?? 0) >= changedAt || signal.aborted) return
  const waiting = shared.waiters.get(scope) ?? new Set()
  shared.waiters.set(scope, waiting)
  let check
  try {
    await Promise.race([
      new Promise((resolve) => {
        check = () => { if ((shared.ready.get(scope) ?? 0) >= changedAt) resolve() }
        waiting.add(check)
        check()
      }),
      delay(Math.max(1, 1600 - (Date.now() - changedAt)), undefined, { signal, ref: false }),
    ])
  } finally {
    waiting.delete(check)
    if (!waiting.size) shared.waiters.delete(scope)
  }
}

export async function setupSettingsRouting(ctx, {
  getSession, rootOf, noticeRootOf = rootOf, readForRestore = getSession, switchModel, restoreModel = switchModel,
  isAutomatic = async () => false, onNotice, onProjectDeleted, native = settingsNative(ctx),
}) {
  // Embedded/older engines may offer neither a native local API nor the step hook.
  if (!ctx.location?.directory || typeof ctx.event?.subscribe !== "function") return null
  const ownKey = locationKey(ctx.location)
  const scopes = new Map()
  let swept
  const stop = new AbortController()
  const sessionKey = (id) => PREFIX + "seen:" + id
  const warn = () => { if (!stop.signal.aborted) console.warn("unbound.fallback: could not reconcile a model setting") }
  const guarded = (fn) => async (...args) => {
    if (!stop.signal.aborted) try { return await fn(...args) } catch { warn() }
  }

  async function current(location, { force = false, beforeWork = false } = {}) {
    const scope = locationKey(location)
    const key = PREFIX + "scope:" + scope
    const cached = scopes.get(scope)
    const stamps = cached && await fileStamps(cached.value.paths)
    const files = stamps ?? await fileStamps([...configs(location.directory), ...configs(configHome())])
    // OpenCode publishes config.updated before its agent registry refreshes.
    // On an overlapping prompt or step, wait for the native catalog signal for
    // this file edit, not a fixed debounce guess. Quiet saves that native ignores
    // still have a bounded delay. Never wait on the ordinary unchanged path.
    const now = Date.now()
    const changedAt = Math.max(cached?.changedAt ?? 0, ...Object.entries(files)
      .filter(([path, time]) => time !== cached?.stamps[path] && now - time < 1600)
      .map(([, at]) => Math.min(now, at)))
    if (beforeWork && changedAt > 0 && now - changedAt < 1600) {
      await waitForCatalog(scope, changedAt, stop.signal)
      force = true
    }
    if (!force && cached && sameStamps(cached.stamps, files)) return cached
    const globalDir = configHome()
    const inherited = !cached && !location.workspaceID && location.directory !== globalDir
      ? (await current({ directory: globalDir }, { beforeWork }))?.state : null
    return serialize(key, async () => {
      const value = await snapshot(native, location)
      if (!value) return null
      const times = await fileStamps(value.paths)
      const before = await ctx.storage.get(key)
      // Stock drops a malformed config document. If its former source still
      // exists, retain the previous baseline until a coherent read returns.
      const missing = new Set([before?.defaultModel, ...Object.values(before?.agents ?? {})]
        .map((route) => route?.source).filter((path) => path && !value.documents.has(path)))
      if (missing.size && Object.values(await fileStamps([...missing])).some(Boolean)) return null
      const next = nextRouting(before, value, Date.now(), times)
      const state = inheritRouting(next, inherited)
      if (stop.signal.aborted) return null
      if (state !== before) await ctx.storage.set(key, state)
      const result = { state, value, stamps: times, changedAt: (shared.ready.get(scope) ?? 0) >= changedAt ? 0 : changedAt }
      scopes.set(scope, result)
      return result
    })
  }

  const belongs = (root) => root?.location && root.location.workspaceID === ctx.location.workspaceID

  async function recordSwitch({ session, root, agent, route, previous, target, active, queued, includeIdleMain = false }) {
    if (!onNotice || !(active || queued || includeIdleMain) || !isNoticeProject(root) || session.fork != null ||
      (session.id !== root.id && (await noticeRootOf(session))?.id !== root.id)) return
    const selected = await native.selection(session.id)
    if (typeof selected?.id !== "string" || selected.id === previous?.id ||
      !(modelTime(selected) >= route.since) || !equal(selected.model, target)) return
    let from = ref(selected.previous) ?? ref(session.model)
    if (!from && active && session.time?.busy) {
      // Stock's switch row has no previous field if the model was inherited.
      // The assistant row from this execution can prove which model it used.
      const assistant = await native.lastAssistant?.(session.id)
      if (assistant?.time?.created >= session.time.busy && assistant.time.created <= modelTime(selected))
        from = ref(assistant.model)
    }
    if (!from || equal(from, target) || (session.model && !equal(from, session.model))) return
    await onNotice(root, {
      sessionID: session.id, title: session.title,
      kind: session.id === root.id ? "main" : active ? "running" : "queued",
      from, to: target, selectionID: selected.id, routeSince: route.since, agent, scope: locationKey(root.location),
      active: active || queued,
    })
  }

  // The app already applies the saved Coordinator selection to its main chat.
  // Let that write share the same session lock and receipt path as the sweep;
  // a native model picker must never be inferred to be a settings save.
  async function applyToMain(projectSessionID, desired, expectedModel, expectedAgent) {
    return serialize(sessionKey(projectSessionID), async () => {
      const root = await getSession(projectSessionID)
      if (!isNoticeProject(root) || !belongs(root)) return { ok: false, error: "invalid_project" }
      const loaded = await current(root.location, { force: true, beforeWork: true })
      if (!loaded) throw new Error("routing_unavailable")
      const agent = root.agent ?? await defaultAgentAt(ctx, root.location)
      const route = pickRoute(loaded.state, agent)
      if (!equal(route?.model, desired)) return { ok: false, error: "unmanaged_model" }
      if (equal(root.model, desired)) return { ok: true }
      if (!equal(root.model, expectedModel) || (root.agent ?? null) !== expectedAgent) return { ok: false, error: "selection_changed" }
      const selection = await native.selection(root.id)
      if (route.since && modelTime(selection) > route.since && equal(selection.model, root.model) &&
        !await isAutomatic(root, selection)) return { ok: false, error: "selection_changed" }
      const currentRoot = await getSession(root.id)
      if (!isNoticeProject(currentRoot) || !belongs(currentRoot) ||
        locationKey(currentRoot.location) !== locationKey(root.location) ||
        !equal(currentRoot.model, root.model) || currentRoot.agent !== root.agent ||
        (await native.selection(root.id))?.id !== selection?.id)
        return { ok: false, error: "selection_changed" }
      if (stop.signal.aborted) throw new Error("routing_unavailable")
      const underway = (currentRoot.time?.busy ?? 0) > (currentRoot.time?.idle ?? 0)
      const target = await switchModel(currentRoot, desired, { running: underway })
      if (!target) throw new Error("routing_unavailable")
      const scope = locationKey(root.location)
      await ctx.storage.set(sessionKey(root.id), { since: route.since, agent, scope })
      if (route.since && (root.time?.created ?? Infinity) < route.since) {
        const queued = wasQueued(root.id, route.since)
        await Promise.race([recordSwitch({ session: currentRoot, root, agent, route, previous: selection, target, queued,
          active: underway && currentRoot.time.busy <= route.since, includeIdleMain: true }),
          delay(2000, undefined, { signal: stop.signal, ref: false })]).catch(warn)
      }
      return { ok: true }
    })
  }

  async function restore(projectSessionID, entry, startedAt) {
    return serialize(sessionKey(entry.sessionID), async () => {
      const session = await readForRestore(entry.sessionID)
      if (!session || session.time?.archived != null || session.fork != null) return "stale"
      const root = await noticeRootOf(session, readForRestore)
      if (root?.id !== projectSessionID || !isNoticeProject(root) || !belongs(root) ||
        locationKey(root.location) !== entry.scope) return "stale"
      const loaded = await current(root.location, { force: true, beforeWork: true })
      if (!loaded || stop.signal.aborted) throw new Error("routing_unavailable")
      const agent = session.agent ?? await defaultAgentAt(ctx, root.location)
      const route = pickRoute(loaded.state, agent)
      if (agent !== entry.agent || route?.since !== entry.routeSince) return "stale"
      const selected = await native.selection(session.id)
      // After a lost response, the latest native row can prove the same
      // transition already happened. Never write again to make a retry succeed.
      if (equal(session.model, entry.from) && modelTime(selected) >= startedAt &&
        equal(selected.previous, entry.to) && equal(selected.model, entry.from)) return "kept"
      if (!equal(session.model, entry.to) || selected?.id !== entry.selectionID) return "stale"
      const latest = await readForRestore(session.id)
      if (!latest?.location || !session.location || locationKey(latest.location) !== locationKey(session.location) ||
        latest.parentID !== session.parentID || latest.fork != null || latest.time?.archived != null ||
        latest.agent !== session.agent || !equal(latest.model, entry.to) ||
        (await native.selection(session.id))?.id !== entry.selectionID) return "stale"
      if (stop.signal.aborted || await restoreModel(latest, entry.from, { running: false }) === false)
        throw new Error("routing_unavailable")
      const restored = await native.selection(session.id)
      if (!(modelTime(restored) >= startedAt) || !equal(restored.previous, entry.to) || !equal(restored.model, entry.from))
        throw new Error("restore_unconfirmed")
      return "kept"
    })
  }
  async function reconcile(id, { running = false, queued = false, record = null, scope = null, boundaryAt, promptText } = {}) {
    await serialize(sessionKey(id), async () => {
      const session = await getSession(id)
      if (!session || session.time?.archived) return
      const root = await rootOf(session)
      if (!belongs(root) || scope && locationKey(root.location) !== scope) return
      if (queued && !await native.queued(id)) {
        shared.queued.delete(id)
        queuedTimes.delete(id)
        return
      }
      const loaded = record ?? await current(root.location, { beforeWork: true })
      if (!loaded || record && (scopes.get(locationKey(root.location))?.state.observed ?? 0) > record.state.observed) return
      const agent = session.agent ?? await defaultAgentAt(ctx, root.location)
      // A background sweep can race plugin activation too. On a mismatch,
      // leave the choice to stock's prompt/step hooks, which await activation.
      if (!session.agent && (!agent || record && loaded.value.configuredDefaultAgent &&
        agent !== loaded.value.configuredDefaultAgent)) return
      const route = pickRoute(loaded.state, agent)
      if (!route?.model || !route.since || (session.time?.created ?? Infinity) >= route.since ||
        typeof boundaryAt === "number" && boundaryAt < route.since) return
      const seen = await ctx.storage.get(sessionKey(id))
      if (seen?.since === route.since && seen?.agent === agent && seen?.scope === locationKey(root.location)) return
      const mark = (own) => ctx.storage.set(sessionKey(id), { since: route.since, agent, scope: locationKey(root.location), ...(own ? { own } : {}) })

      const explicit = shared.explicit.get(id)
      if (explicit && explicit.parentID === session.parentID && typeof promptText === "string" && explicit.prompt === promptText) {
        await mark()
        return
      }
      // A model that was named for this one job stays with it, whatever its kind is set to.
      if (session.parentID && await ctx.storage.get(namedKey(id))) return
      const selection = await native.selection(id)
      const picked = modelTime(selection) > route.since && equal(selection.model, session.model) &&
        !await isAutomatic(session, selection)
      if (!picked) {
        const latest = await getSession(id)
        if (stop.signal.aborted || !latest || !equal(latest.model, session.model) || latest.agent !== session.agent) return
        const underway = (latest.time?.busy ?? 0) > (latest.time?.idle ?? 0)
        const began = Date.now()
        const target = await switchModel(latest, route.model, { running: running || underway })
        if (target === false) return
        await mark(target && { model: target, from: began, until: Date.now() }) // this switch wasn't anybody's pick
        if (target) {
          const activeAtChange = (running || underway) && (latest.time?.busy ?? 0) <= route.since
          const queuedAtChange = wasQueued(id, route.since)
          // The switch is done. A catalog that answers late may cost the notice, never the worker's step.
          await Promise.race([recordSwitch({ session: latest, root, agent, route, previous: selection, target,
            active: activeAtChange, queued: queuedAtChange }), delay(2000, undefined, { signal: stop.signal, ref: false })])
        }
        return
      }
      await mark()
    })
  }

  // The settings round a worker's kind is in, and whether its model was chosen for it in that round, by the picker or
  // by keeping the old one.
  async function choiceOf(id) {
    const session = await getSession(id)
    const root = session && await rootOf(session)
    if (!belongs(root)) return null
    const route = pickRoute((await current(root.location, { beforeWork: true }))?.state, session.agent)
    if (!route) return null
    const selection = await native.selection(id)
    const at = modelTime(selection)
    const own = (await ctx.storage.get(sessionKey(id)))?.own
    const ours = own && equal(own.model, selection?.model) && at >= own.from && at <= own.until
    return { since: route.since, model: session.model, chosen: !ours && at > route.since &&
      equal(selection.model, session.model) && !await isAutomatic(session, selection) }
  }

  async function refresh() {
    const loaded = await current(ctx.location, { force: true })
    if (!loaded || loaded.state.observed === swept) return
    if (![loaded.state.defaultModel, ...Object.values(loaded.state.agents)].some(({ since }) => since > 0)) {
      swept = loaded.state.observed
      return
    }
    const active = new Set(await native.active())
    if (loaded.state.observed === swept) return
    swept = loaded.state.observed
    const queued = [...shared.queued].filter(([, messages]) => messages.size).map(([id]) => id)
    // Only visit stock's active inventory and pending work that was observed
    // through its inbox events. Never enumerate or rewrite historical sessions.
    await Promise.all([...new Set([...active, ...queued])].map((id) => guarded(reconcile)(id, {
      running: active.has(id), queued: !active.has(id), record: loaded, scope: ownKey,
    })))
  }

  await ctx.tool.hook("execute.before", guarded(async ({ tool, sessionID, id, input }) => {
    if (tool !== "subagent" || typeof input?.sessionID !== "string" || !ref(input.model)) return
    const child = await getSession(input.sessionID)
    if (child?.parentID !== sessionID) return
    shared.explicit.set(child.id, { parentID: sessionID, id, prompt: input.prompt })
  }))
  await ctx.tool.hook("execute.after", guarded(async ({ tool, id, input }) => {
    if (tool === "subagent" && shared.explicit.get(input?.sessionID)?.id === id) shared.explicit.delete(input.sessionID)
  }))
  // Stock admits a native subagent's prompt after permission and any explicit
  // model switch. This also covers app and direct session prompts.
  await ctx.session.hook("prompt", guarded(async ({ sessionID, prompt }) => reconcile(sessionID, { promptText: prompt?.text })))
  await ctx.session.hook("experimental.step", guarded(async ({ sessionID }) => reconcile(sessionID, { running: true })))

  const onEvent = guarded(async ({ type, data, location, created }) => {
    if (type === "config.updated" || type === "agent.updated") {
      if (location && locationKey(location) === ownKey) {
        const at = created ?? Date.now()
        if (type === "config.updated") shared.config.set(ownKey, at)
        else catalogReady(ownKey, at)
        void guarded(refresh)()
      }
      return
    }
    const id = data?.sessionID
    if (typeof id !== "string") return
    if (["session.execution.failed", "session.execution.interrupted", "session.execution.succeeded"].includes(type)) {
      for (const [child, launch] of shared.explicit) if (launch.parentID === id) shared.explicit.delete(child)
    } else if (type === "session.deleted") {
      shared.queued.delete(id)
      queuedTimes.delete(id)
      shared.explicit.delete(id)
      await ctx.storage.remove(sessionKey(id))
      await ctx.storage.remove(namedKey(id))
      await onProjectDeleted?.(id)
    } else if (type === "session.inbox.enqueued" && (data.item?.type === "user" || isAutomationPrompt(data.item))) {
      if (!shared.queued.has(id)) shared.queued.set(id, new Set())
      shared.queued.get(id).add(data.inboxID)
      if (!queuedTimes.has(id)) queuedTimes.set(id, new Map())
      const times = queuedTimes.get(id)
      if (!times.has(data.inboxID)) times.set(data.inboxID, created ?? Date.now())
      // Stock scheduled automations use synthetic admission and do not call
      // the prompt hook. Observe their earliest inbox event, then let the
      // ordinary step boundary catch a native dispatch that already began.
      if (isAutomationPrompt(data.item) && location && locationKey(location) === ownKey) void guarded(reconcile)(id)
    } else if (type === "session.inbox.delivered" || type === "session.inbox.cancelled") {
      const messages = shared.queued.get(id)
      messages?.delete(data.inboxID)
      if (!messages?.size) shared.queued.delete(id)
      const times = queuedTimes.get(id)
      times?.delete(data.inboxID)
      if (!times?.size) queuedTimes.delete(id)
    } else if (type === "session.step.ended" && location && locationKey(location) === ownKey) {
      void guarded(reconcile)(id, { running: true, boundaryAt: created })
    }
  })
  void (async () => {
    for await (const event of ctx.event.subscribe({ types: ["config.updated", "agent.updated", "session.step.ended",
      "session.inbox.enqueued", "session.inbox.delivered", "session.inbox.cancelled", "session.deleted",
      "session.execution.failed", "session.execution.interrupted", "session.execution.succeeded"], signal: stop.signal })) {
      await onEvent(event)
    }
  })().catch(warn)
  // Do not make plugin activation wait on its own Location's API.
  const baseline = setTimeout(guarded(refresh), 0)
  baseline.unref?.()
  return { applyToMain, restore, choiceOf, stop: () => { clearTimeout(baseline); stop.abort() } }
}