export const OPENSCALE_HOME = "openscale-plan"
export const OPENSCALE_BACKUP = "openscale-plan-2"
export const DEFAULT_SLOTS = 16
const plans = [OPENSCALE_HOME, OPENSCALE_BACKUP]
const slotLimit = (value) => Number.isSafeInteger(value) && value > 0 ? value : DEFAULT_SLOTS
const launchTTL = 30_000
const placementBudget = 250
const headersTTL = 5 * 60_000
const streamTTL = 31 * 60_000
// OpenCode can load different copies of the plugin in different locations. The two plans are server-wide.
const shared = globalThis[Symbol.for("unbound.fallback.worker-placement")] ??= {
  open: new Map(), requestIDs: new WeakMap(), launches: new Map(),
}
const { open, requestIDs, launches } = shared
const started = shared.started ??= new Map()
const spills = shared.spills ??= new Map()
const moves = shared.moves ??= new Map()
const selectedEvents = shared.selectedEvents ??= new Map()
const placementKey = (sessionID) => `unbound.fallback.placement:${sessionID}`

const launchKey = ({ sessionID, id }) => `${sessionID}/${id}`

function finishSpill(key) {
  const spill = spills.get(key)
  spills.delete(key)
  spill?.done()
}

function count(providerID) {
  const now = Date.now()
  let total = 0
  for (const [sessionID, until] of started) if (until <= now) started.delete(sessionID)
  for (const pending of [open, launches]) {
    for (const [key, item] of pending) {
      if (item.until <= now) pending.delete(key)
      else if (item.providerID === providerID) total++
    }
  }
  return total
}

async function withinPlacementBudget(check) {
  const abort = new AbortController()
  let timer
  try {
    return await Promise.race([
      check(abort.signal),
      new Promise((resolve) => { timer = setTimeout(() => { abort.abort(); resolve(null) }, placementBudget) }),
    ])
  } finally { clearTimeout(timer) }
}

const matchesModel = (a, b) => a?.providerID === b?.providerID && a?.id === b?.id

// The native selection event is the same for an owner choice and Fallback's own switch.
// Register the exact transition before asking stock to switch, so all locations agree.
export async function switchFallbackWorker(ctx, sessionID, from, to) {
  const at = Date.now()
  for (const [id, pending] of moves) {
    const current = pending.filter((move) => move.at + launchTTL > at)
    if (current.length) moves.set(id, current)
    else moves.delete(id)
  }
  const move = { from, to, at }
  moves.set(sessionID, [...(moves.get(sessionID) ?? []), move])
  try {
    return await ctx.session.switchModel({ sessionID, model: to })
  } catch (error) {
    const pending = (moves.get(sessionID) ?? []).filter((item) => item !== move)
    if (pending.length) moves.set(sessionID, pending)
    else moves.delete(sessionID)
    throw error
  }
}

function skipModelSelection(event, before) {
  const { sessionID, previous, model } = event.data
  const now = Date.now()
  for (const [id, until] of selectedEvents) if (until <= now) selectedEvents.delete(id)
  if (event.id && selectedEvents.has(event.id)) return true
  if (event.id) selectedEvents.set(event.id, now + launchTTL)
  const pending = moves.get(sessionID)
  const i = pending?.findIndex(({ from, to, at }) => at <= before && before < at + launchTTL &&
    matchesModel(from, previous) && matchesModel(to, model)) ?? -1
  if (i < 0) return matchesModel(previous, model)
  pending.splice(i, 1)
  if (!pending.length) moves.delete(sessionID)
  return true
}

const isPlacedModel = (placement, model) =>
  placement?.modelID === model?.id && model?.providerID === OPENSCALE_BACKUP

export async function preserveWorkerPlacement(ctx, session, model) {
  const key = placementKey(session.id)
  const placed = await ctx.storage.get(key)
  if (placed?.parentID === session.parentID && isPlacedModel(placed, session.model)) {
    await ctx.storage.set(key, { ...placed, modelID: model.id })
  }
}

export async function isPlacedWorker(ctx, session, { awaitLaunch = false } = {}) {
  if (!session?.parentID || session.model?.providerID !== OPENSCALE_BACKUP) return false
  const key = placementKey(session.id)
  const matches = (placed) => placed?.parentID === session.parentID && isPlacedModel(placed, session.model)
  if (matches(await ctx.storage.get(key))) return true
  if (!awaitLaunch) return false
  // A child can retry before its parent's native tool returns the child ID. Wait only for
  // matching in-flight launches, then require the actual child ID in storage; never infer it.
  const pending = [...spills.values()].filter((spill) => spill.parentID === session.parentID &&
    isPlacedModel(spill, session.model))
  if (!pending.length) return false
  await withinPlacementBudget(() => Promise.all(pending.map((spill) => spill.ready)))
  return matches(await ctx.storage.get(key))
}

// Count requests up to the end of their response stream, not while their agent runs a tool.
function trackBody(response, touch, done) {
  if (!response.body) { done(); return response }
  const reader = response.body.getReader()
  const body = new ReadableStream({
    async pull(controller) {
      try {
        const next = await reader.read()
        if (next.done) { done(); controller.close() }
        else { touch(); controller.enqueue(next.value) }
      } catch (error) { done(); controller.error(error) }
    },
    cancel(reason) { done(); return reader.cancel(reason) },
  })
  try {
    return new Response(body, { status: response.status, statusText: response.statusText, headers: response.headers })
  } catch (error) {
    reader.releaseLock()
    throw error
  }
}

export async function setupWorkerPlacement(ctx, { candidate, resume, quietly }) {
  const owner = {}
  let ready = false
  const abort = new AbortController()
  const track = ({ request }) => request.method === "POST" && new URL(request.url).pathname === "/v1/chat/completions"
  await ctx.session.hook("model.request", quietly("worker placement retry cleanup", (event) => {
    if (!ready) return
    // A new attempt of the same kind replaces unmatched pre-header attempts, not responding streams
    // or a different request kind (for example a background summary during a primary turn).
    for (const [key, request] of open) {
      if (request.sessionID === event.sessionID && request.kind === event.kind && !request.responded) open.delete(key)
    }
  }))

  for (const providerID of plans) {
    await ctx.session.hook("http.request", quietly("worker placement request", (event) => {
      if (!ready || event.response || !track(event)) return
      count(providerID) // Sweep expired reservations and requests, even when no new workers are launching.
      const id = {}
      requestIDs.set(event.request, id)
      const at = Date.now()
      open.set(id, { owner, providerID, sessionID: event.sessionID, kind: event.kind, at, until: at + headersTTL })
      if (event.kind !== "primary") return
      if (launches.size) started.set(event.sessionID, at + launchTTL)
      for (const [key, item] of launches) {
        if (item.childID === event.sessionID) launches.delete(key)
      }
    }), { providerID })
    await ctx.session.hook("http.response", quietly("worker placement response", (event) => {
      const id = requestIDs.get(event.request)
      const item = open.get(id)
      if (!item) return
      item.responded = true
      const touch = () => { item.until = Date.now() + streamTTL }
      touch()
      try {
        event.response = trackBody(event.response, touch, () => open.delete(id))
      } catch (error) {
        open.delete(id)
        throw error
      }
    }), { providerID })
  }

  await ctx.tool.hook("execute.before", quietly("worker placement launch", async (event) => {
    if (!ready || event.tool !== "subagent" || typeof event.input?.agent !== "string") return
    const { sessionID: child, model: selected, agent } = event.input
    if (child) {
      const model = await withinPlacementBudget(() => resume?.(event.sessionID, child, selected))
      if (model && ready) event.input = { ...event.input, model }
      return
    }
    const key = launchKey(event)
    await withinPlacementBudget(async (signal) => {
      const route = await candidate(event.sessionID, agent, selected)
      if (!ready || signal.aborted || !route || route.home.providerID !== OPENSCALE_HOME ||
        route.backup.providerID !== OPENSCALE_BACKUP || route.home.id !== route.backup.id) return
      const { home, backup } = route
      const homeSlots = slotLimit(route.slots?.home)
      const backupSlots = slotLimit(route.slots?.backup)
      const canUseBackup = !launches.has(key) && count(home.providerID) >= homeSlots &&
        count(backup.providerID) < backupSlots && await route.usable()
      if (!ready || signal.aborted) return
      // When home has space the fast path does not yield. In either path, a decision and its
      // reservation are synchronous, so later launches in this batch see the new counts.
      const existing = launches.get(key)
      const homeCount = count(home.providerID), backupCount = count(backup.providerID)
      const pickBackup = canUseBackup && homeCount >= homeSlots && backupCount < backupSlots
      const model = existing?.model ?? (pickBackup ? backup : home)
      const at = Date.now()
      if (!existing && pickBackup) {
        let done
        const ready = new Promise((resolve) => { done = resolve })
        spills.set(key, { owner, at, homeCount, backupCount, parentID: event.sessionID, modelID: model.id, ready, done })
      }
      launches.set(key, { owner, providerID: model.providerID, model, at, until: at + launchTTL })
      if (model.providerID === OPENSCALE_BACKUP) {
        event.input = { ...event.input, model: `${model.providerID}/${model.id}${model.variant && model.variant !== "default" ? `#${model.variant}` : ""}` }
      }
    })
  }))

  await ctx.tool.hook("execute.after", quietly("worker placement finish", async (event) => {
    if (!ready || event.tool !== "subagent") return
    const key = launchKey(event)
    const item = launches.get(key)
    const childID = event.result?.metadata?.sessionID
    const spill = spills.get(key)
    // The child can send and finish before this tool returns its ID.
    if (item) {
      if (event.status === "error" || !childID || (started.get(childID) ?? 0) > Date.now()) {
        launches.delete(key)
      } else {
        item.childID = childID
      }
    }
    if (!spill || spill.finishing) return
    spill.finishing = true
    try {
      if (event.status !== "completed" || !childID) return
      const child = await ctx.session.get({ sessionID: childID })
      if (spills.get(key) !== spill || child?.parentID !== spill.parentID || !isPlacedModel(spill, child.model)) return
      const { at, homeCount, backupCount, parentID, modelID } = spill
      console.info(`${new Date(at).toISOString()} unbound.fallback.openscale-spill ${OPENSCALE_HOME}=${homeCount} ${OPENSCALE_BACKUP}=${backupCount}`)
      await ctx.storage.set(placementKey(childID), { at, parentID, modelID })
    } finally {
      finishSpill(key)
    }
  }))

  const events = ctx.event.subscribe({ types: ["session.execution.interrupted", "session.execution.failed",
    "session.execution.succeeded", "session.model.selected", "session.deleted"], signal: abort.signal })
  ready = true
  ;(async () => {
    for await (const event of events) {
      const { sessionID } = event.data
      const before = Number.isFinite(event.created) ? event.created : Date.now()
      if (event.type !== "session.model.selected") {
        // Keep attribution beyond the capacity reservation's TTL while the native tool is still
        // running (for example, awaiting permission). Ending the parent's turn bounds its lifetime.
        for (const [key, spill] of spills) {
          if (!spill.finishing && spill.parentID === sessionID && spill.at <= before) finishSpill(key)
        }
      }
      if (event.type === "session.execution.succeeded") continue
      if (event.type === "session.model.selected" || event.type === "session.deleted") {
        if (event.type === "session.model.selected" && skipModelSelection(event, before)) continue
        if (event.type === "session.deleted") moves.delete(sessionID)
        const key = placementKey(sessionID)
        const placed = await ctx.storage.get(key).catch(() => null)
        if (placed && placed.at <= before) await ctx.storage.remove(key).catch(() => {})
        continue
      }
      for (const [id, request] of open) {
        if (request.sessionID === sessionID && request.at <= before) open.delete(id)
      }
      for (const [key, item] of launches) {
        if (item.childID === sessionID && item.at <= before) launches.delete(key)
      }
    }
  })().catch(() => { ready = false; abort.abort() })

  return () => {
    ready = false
    abort.abort()
    for (const pending of [open, launches]) {
      for (const [key, item] of pending) if (item.owner === owner) pending.delete(key)
    }
    for (const [key, spill] of spills) if (spill.owner === owner) finishSpill(key)
  }
}
