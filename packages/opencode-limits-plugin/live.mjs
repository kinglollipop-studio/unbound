// Live counts for flat plans, from the events OpenCode already sends: how many agents are answering
// now, how many requests are waiting for their first word, and the day's peak of answering at once.
// No service is asked and no conversation or database is read.
import { localDay, recentDays, validTimeZone } from "./plan-usage.mjs"

export { localDay }

export const OPEN_SCALE_LIMIT = 16
const MINUTE = 60_000
const HOUR = 60 * MINUTE
// OpenCode normally ends a step with streamed/ended/failed. These only clear an entry whose end event was missed.
const WAIT_STALE = 30 * MINUTE
const ANSWER_STALE = 2 * HOUR

const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value)
const finite = (value) => typeof value === "number" && Number.isFinite(value)

/** Agent counts from the openScaleAgents option, keyed by provider id; invalid entries are left out. */
export function readOpenScaleAgents(value) {
  const agents = {}
  if (!isObject(value)) return agents
  for (const [provider, count] of Object.entries(value)) {
    if (!provider || provider === "__proto__") continue
    if (!Number.isSafeInteger(count) || count < 1) continue
    agents[provider] = count
  }
  return agents
}
const providerOf = (event) => {
  const value = event?.provider ?? event?.model?.providerID
  return typeof value === "string" && value ? value : null
}
const countFor = (entries, provider) => {
  let count = 0
  for (const entry of entries.values()) if (entry.provider === provider) count += 1
  return count
}

/**
 * Keeps the active requests in memory and only the day's peak per provider on disk.
 * `saved` is the last persisted shape; `timeZone` is the owner's usage zone before the app names one;
 * `now` and `onChange` are injectable for tests and saving.
 */
export function createLiveTracker(saved, { now = () => Date.now(), onChange, timeZone } = {}) {
  const startedAt = now()
  const waiting = new Map()
  const answering = new Map()
  const peaks = new Map()
  let savedZone
  let entryZone
  let dirty = false

  if (isObject(saved) && saved.version === 1 && isObject(saved.peaks)) {
    savedZone = validTimeZone(saved.timeZone)
    for (const [provider, entry] of Object.entries(saved.peaks)) {
      if (typeof provider !== "string" || !provider || !isObject(entry)) continue
      if (typeof entry.date !== "string" || !/^\d{4}-\d{2}-\d{2}$/.test(entry.date)) continue
      if (!finite(entry.peak) || entry.peak < 0) continue
      const zone = validTimeZone(entry.zone)
      if (!entryZone && zone) entryZone = zone
      peaks.set(provider, {
        date: entry.date,
        zone: zone ?? undefined,
        peak: Math.floor(entry.peak),
        since: finite(entry.since) ? entry.since : undefined,
        peakAt: finite(entry.peakAt) ? entry.peakAt : undefined,
        updatedAt: finite(entry.updatedAt) ? entry.updatedAt : undefined,
        carried: true,
      })
    }
  }
  // Keep the zone the app already uses across restarts; otherwise start with the owner's setting.
  let lastZone = savedZone ?? validTimeZone(timeZone) ?? entryZone ?? "UTC"

  const touch = () => {
    dirty = true
    onChange?.()
  }

  /** Updates the day's peak, starting a new local day when the date (or zone) moved on. */
  function ensurePeak(provider, count, at, zone = lastZone) {
    if (!provider) return null
    const today = localDay(at, zone)
    let entry = peaks.get(provider)
    let changed = false
    if (!entry) {
      // Watching since before midnight means today's peak is complete from midnight, with no starting note.
      const beforeToday = localDay(startedAt, zone) !== today
      entry = { date: today, zone, peak: 0, since: beforeToday ? undefined : startedAt, peakAt: undefined, updatedAt: at, carried: false }
      peaks.set(provider, entry)
      changed = true
    } else {
      const carried = entry.carried
      const lastSeen = entry.peak > 0 && finite(entry.peakAt) ? entry.peakAt : entry.updatedAt
      const sameDay = entry.zone === zone && entry.date === today
      const seenToday = finite(lastSeen) && localDay(lastSeen, zone) === today
      if (!sameDay && !seenToday) {
        const prevDate = recentDays(at, zone, 2)[1]
        const watchedPrev = !carried && finite(lastSeen) && localDay(lastSeen, zone) === prevDate
        entry = { date: today, zone, peak: 0, since: watchedPrev ? undefined : at, peakAt: undefined, updatedAt: at, carried: false }
        peaks.set(provider, entry)
        changed = true
      } else if (!sameDay) {
        // The zone changed, or a saved date was written in another zone, but the peak belongs to today.
        entry.date = today
        entry.zone = zone
        entry.carried = false
        if (entry.since !== undefined && localDay(entry.since, zone) !== today) entry.since = at
        changed = true
      } else if (carried) {
        entry.carried = false
      }
    }
    if (entry.date === today && entry.zone === zone && count > entry.peak) {
      entry.peak = count
      entry.peakAt = at
      entry.updatedAt = at
      changed = true
    }
    if (changed) touch()
    return entry
  }

  /** Records the answering count at the completion time, then clears matching answers. */
  function dropAnswering(match, at) {
    const when = finite(at) ? at : now()
    for (const [key, entry] of answering) {
      if (!match(key, entry)) continue
      ensurePeak(entry.provider, countFor(answering, entry.provider), when)
      answering.delete(key)
    }
  }

  /** A step finished or failed: clear both its wait and its answer if either was still open. */
  function finish(event, at) {
    const messageID = event?.assistantMessageID
    const sessionID = event?.sessionID
    if (typeof messageID === "string" && messageID) {
      dropAnswering((key, entry) => key === messageID || entry.messageID === messageID, at)
      if (typeof sessionID === "string" && sessionID) {
        const wait = waiting.get(sessionID)
        if (wait && (!wait.messageID || wait.messageID === messageID)) waiting.delete(sessionID)
      } else {
        for (const [sid, wait] of waiting) if (wait.messageID === messageID) waiting.delete(sid)
      }
      return
    }
    if (typeof sessionID === "string" && sessionID) {
      waiting.delete(sessionID)
      dropAnswering((key, entry) => entry.sessionID === sessionID, at)
    }
  }

  return {
    /** A primary model request starts waiting for its first token. Retries replace the same session's wait. */
    request(event, at) {
      if (event?.kind !== "primary") return
      const provider = providerOf(event)
      const sessionID = event?.sessionID
      if (!provider || typeof sessionID !== "string" || !sessionID) return
      const when = finite(at) ? at : now()
      waiting.set(sessionID, { sessionID, provider, startedAt: when, at: when, messageID: null })
    },

    /** The assistant message exists; bind the waiting request to it, or start counting from the step's own start. */
    started(event, at) {
      const provider = providerOf(event)
      const sessionID = event?.sessionID
      const messageID = event?.assistantMessageID
      if (typeof sessionID !== "string" || !sessionID) return
      const when = finite(at) ? at : now()
      const startedAt = finite(event?.started) ? event.started : when
      // The first word can be reported just before the step itself; an answering step doesn't wait again.
      const active = typeof messageID === "string" && messageID ? answering.get(messageID) : null
      if (active) {
        if (provider) active.provider = provider
        return
      }
      const wait = waiting.get(sessionID)
      if (wait && (!messageID || !wait.messageID || wait.messageID === messageID)) {
        if (messageID) wait.messageID = messageID
        if (provider) wait.provider = provider
        if (!finite(wait.startedAt)) wait.startedAt = startedAt
        return
      }
      if (!provider && !messageID) return
      waiting.set(sessionID, {
        sessionID,
        provider,
        startedAt,
        at: when,
        messageID: typeof messageID === "string" ? messageID : null,
      })
    },

    /** The first word arrived: the request is no longer waiting but answering, and the peak may rise. */
    firstToken(event, at) {
      const provider = providerOf(event)
      const sessionID = event?.sessionID
      const messageID = event?.assistantMessageID
      if (!messageID && !sessionID) return
      const when = finite(at) ? at : now()
      let requestProvider = provider
      if (typeof sessionID === "string" && sessionID) {
        const wait = waiting.get(sessionID)
        if (wait) {
          requestProvider ??= wait.provider
          waiting.delete(sessionID)
        }
      }
      if (!requestProvider && messageID) {
        for (const [sid, wait] of waiting) {
          if (wait.messageID === messageID) {
            requestProvider = wait.provider
            waiting.delete(sid)
            break
          }
        }
      }
      if (!requestProvider) return
      const key = typeof messageID === "string" && messageID ? messageID : `session:${sessionID}`
      const existing = answering.get(key)
      if (existing) {
        existing.provider = requestProvider
        existing.at = when
        return
      }
      answering.set(key, {
        provider: requestProvider,
        sessionID: typeof sessionID === "string" ? sessionID : null,
        messageID: typeof messageID === "string" ? messageID : null,
        at: when,
      })
      ensurePeak(requestProvider, countFor(answering, requestProvider), when)
    },

    /** The stream ended (before tools): the answer is no longer being generated. */
    streamed(event, at) {
      const messageID = event?.assistantMessageID
      const sessionID = event?.sessionID
      dropAnswering((key, entry) =>
        (typeof messageID === "string" && messageID && (key === messageID || entry.messageID === messageID)) ||
        (typeof sessionID === "string" && sessionID && entry.sessionID === sessionID &&
         (!entry.messageID || !messageID || entry.messageID === messageID)), at)
    },

    ended: finish,
    failed: finish,

    /** Removes a request left behind by a missed end event. Never touches a real long wait or answer. */
    prune(at) {
      const when = finite(at) ? at : now()
      for (const [sid, wait] of waiting) if (when - wait.at > WAIT_STALE) waiting.delete(sid)
      dropAnswering((key, entry) => when - entry.at > ANSWER_STALE, when)
    },

    /** One plan's live counts and the day's peak observed so far. */
    snapshot(provider, { now: at, timeZone, limit } = {}) {
      const when = finite(at) ? at : now()
      const zone = validTimeZone(timeZone) ?? lastZone
      if (zone !== lastZone) {
        lastZone = zone
        dirty = true
      }
      const answeringNow = countFor(answering, provider)
      const entry = ensurePeak(provider, answeringNow, when, zone)
      return {
        limit: Number.isInteger(limit) && limit > 0 ? limit : OPEN_SCALE_LIMIT,
        answering: answeringNow,
        waiting: countFor(waiting, provider),
        peak: entry?.peak ?? 0,
        ...(finite(entry?.since) ? { peakSince: entry.since } : {}),
      }
    },

    /** The persisted state: only day peaks, never active request ids. */
    stored() {
      const out = {}
      for (const [provider, entry] of peaks) {
        const value = { date: entry.date, peak: entry.peak }
        if (entry.zone) value.zone = entry.zone
        if (finite(entry.since)) value.since = entry.since
        if (finite(entry.peakAt)) value.peakAt = entry.peakAt
        if (finite(entry.updatedAt)) value.updatedAt = entry.updatedAt
        out[provider] = value
      }
      return { version: 1, timeZone: lastZone, peaks: out }
    },

    isDirty() { return dirty },
    markDirty() { dirty = true },
    takeDirty() {
      const was = dirty
      dirty = false
      return was
    },
  }
}
