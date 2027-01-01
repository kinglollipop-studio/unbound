// A watch can run in a different folder from the chat it inspects. Only a loaded
// copy in the chat's own location receives its events. No listener, no reuse.
const locations = globalThis[Symbol.for("unbound.proactive.facts.v1")] ??= new Map()
const locationKey = (where) => JSON.stringify([where?.directory, where?.workspaceID ?? null])
const invalidations = [
  "session.created", "session.deleted", "session.moved", "session.archived", "session.unarchived",
  "session.execution.started", "session.inbox.delivered", "session.synthetic",
  "session.compaction.ended", "session.revert.staged", "session.revert.cleared", "session.revert.committed",
]

export function trackFacts(ctx) {
  if (!ctx.event?.subscribe || !ctx.location?.directory) return () => {}
  const key = locationKey(ctx.location)
  const cache = new Map()
  const stop = new AbortController()
  const close = () => {
    cache.clear()
    if (locations.get(key) === cache) locations.delete(key)
    stop.abort()
  }
  locations.set(key, cache)
  // A folder with no cached transcript needs no subscription at all.
  cache.listen = async () => {
    delete cache.listen
    try {
      for await (const event of ctx.event.subscribe({ types: invalidations, signal: stop.signal })) {
        cache.delete(event.data.sessionID)
      }
    } finally {
      close()
    }
  }
  return close
}

function stamp(session) {
  if (!session || session.revert || session.time?.archived) return null
  const { created, updated, busy, idle } = session.time ?? {}
  return JSON.stringify([session.id, locationKey(session.location), created, updated, busy, idle, session.outcome])
}

// OpenCode advances idle on each terminal transition, not on every view.
// Never retain messages, partial turns, failed reads, or live decision state.
export async function readFacts(ctx, session, derive) {
  const { id, time = {} } = session
  const cache = locations.get(locationKey(session.location))
  const read = async () => {
    const result = await ctx.session.context({ sessionID: id })
    const messages = Array.isArray(result) ? result : result?.data
    return derive(messages ?? [], time.idle ?? 0)
  }
  if (!cache || !time.idle || !time.updated || !time.created || time.busy > time.idle || session.revert || time.archived) {
    cache?.delete(id)
    return read()
  }
  cache.listen?.().catch(() => {})
  const mark = stamp(session)
  const previous = cache.get(id)
  if (previous?.mark === mark) {
    // A scan can take seconds; recheck the listing before serving a hit. The
    // event consumer may not yet have seen a turn that started during the scan.
    const current = await ctx.session.get({ sessionID: id }).catch(() => null)
    if (cache.get(id) === previous && stamp(current) === mark) return previous.promise
    return read()
  }
  const promise = read()
  const entry = { mark, promise }
  cache.delete(id)
  if (cache.size >= 32) cache.delete(cache.keys().next().value)
  cache.set(id, entry)
  try {
    const facts = await promise
    if (facts.terminalAt !== time.idle || JSON.stringify(facts).length > 16384) {
      if (cache.get(id) === entry) cache.delete(id)
    }
    return facts
  } catch (error) {
    if (cache.get(id) === entry) cache.delete(id)
    throw error
  }
}
