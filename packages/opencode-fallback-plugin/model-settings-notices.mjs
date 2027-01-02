import { randomUUID } from "node:crypto"

const PREFIX = "unbound.fallback.model-settings-notice:"
const shared = globalThis[Symbol.for(PREFIX)] ??= { ledgers: new Map(), keeps: new Map() }
const WINDOW = 1000
const MAX_PENDING = 8
const KIND_ORDER = { main: 0, running: 1, queued: 2 }
const clone = (value) => structuredClone(value)
const keyOf = (root) => PREFIX + root

function serialize(map, key, work) {
  const previous = map.get(key) ?? Promise.resolve()
  const result = previous.catch(() => {}).then(work)
  map.set(key, result)
  return result.finally(() => { if (map.get(key) === result) map.delete(key) })
}

const roleKey = (item) => JSON.stringify([item.agent, item.scope])
const canonical = (value) => Array.isArray(value) ? value.map(canonical) : value && typeof value === "object"
  ? Object.fromEntries(Object.keys(value).sort().map((key) => [key, canonical(value[key])])) : value
const selectionSignature = (item) => JSON.stringify([canonical(item.from), canonical(item.to), item.selectionID, item.routeSince, item.agent, item.scope])
const compareItems = (a, b) => (KIND_ORDER[a.kind] ?? 3) - (KIND_ORDER[b.kind] ?? 3) ||
  (a.sessionID < b.sessionID ? -1 : a.sessionID > b.sessionID ? 1 : 0)
const sortItems = (items) => items.sort(compareItems)

function project(raw) {
  const notice = raw?.notice
  if (!notice) return { notice: null }
  const items = sortItems([...notice.items]).map((item) => ({
    sessionID: item.sessionID, title: item.title, kind: item.kind, toName: item.toName, billsPerUse: item.billsPerUse === true,
  }))
  return {
    notice: {
      id: notice.id, revision: notice.revision, time: notice.time, state: notice.state, items,
      keptCount: notice.items.filter((item) => item.status === "kept").length,
      skippedCount: notice.items.filter((item) => item.status === "stale").length,
    },
  }
}

function sanitize(entry) {
  if (!entry || typeof entry !== "object" || typeof entry.sessionID !== "string" || !entry.sessionID ||
    !Number.isFinite(entry.routeSince) || !Object.hasOwn(KIND_ORDER, entry.kind)) return null
  return clone({
    sessionID: entry.sessionID, kind: entry.kind, routeSince: entry.routeSince,
    title: typeof entry.title === "string" ? entry.title : "",
    from: entry.from ?? null, to: entry.to ?? null, selectionID: entry.selectionID ?? null,
    agent: typeof entry.agent === "string" ? entry.agent : "", scope: typeof entry.scope === "string" ? entry.scope : "",
    toName: typeof entry.toName === "string" ? entry.toName : "",
    billsPerUse: entry.billsPerUse === true, active: entry.active === true, status: "pending",
  })
}

// Same route revision shares a round. A second role saved in the same burst
// may differ slightly in time; the same role or a changed selection is newer.
function relation(round, item) {
  const sameSession = round.items.find((other) => other.sessionID === item.sessionID)
  if (sameSession) {
    if (selectionSignature(sameSession) === selectionSignature(item)) return "same"
    return item.routeSince >= sameSession.routeSince ? "newer" : "older"
  }
  const sameRole = round.items.find((other) => roleKey(other) === roleKey(item))
  if (sameRole) {
    if (item.routeSince === sameRole.routeSince) return "same"
    return item.routeSince > sameRole.routeSince ? "newer" : "older"
  }
  if (Math.abs(item.routeSince - round.since) <= WINDOW) return "same"
  return item.routeSince > round.since ? "newer" : "older"
}

function mergeItem(items, item) {
  const existing = items.find((candidate) => candidate.sessionID === item.sessionID)
  if (!existing) {
    items.push(item)
    sortItems(items)
    return true
  }
  if (existing.status !== "pending") return false
  let changed = false
  if (item.active && !existing.active) {
    existing.active = true
    changed = true
  }
  for (const field of ["title", "kind", "toName", "billsPerUse"]) {
    if (item[field] !== existing[field]) {
      existing[field] = item[field]
      changed = true
    }
  }
  if (changed) sortItems(items)
  return changed
}

const makePending = (item) => ({ id: randomUUID(), since: item.routeSince, items: [item] })
const makeNotice = (item) => ({ id: randomUUID(), revision: 1, time: item.routeSince, state: "ready", items: [item], startedAt: null })

export function createModelSettingsNotices({ storage, restore, changed = async () => {}, now = Date.now }) {
  const load = async (root) => {
    const raw = await storage.get(keyOf(root))
    return raw && typeof raw === "object" ? clone(raw) : null
  }
  const invalidate = async (root) => {
    try { await changed({ projectSessionID: root }) } catch {}
  }
  const save = async (root, before, beforeJson, next) => {
    const after = project(next)
    if (JSON.stringify(next) === beforeJson) return after
    await storage.set(keyOf(root), next)
    if (JSON.stringify(before) !== JSON.stringify(after)) await invalidate(root)
    return after
  }

  async function record(root, entry) {
    return serialize(shared.ledgers, root, async () => {
      const item = sanitize(entry)
      const raw = await load(root)
      const before = project(raw)
      if (!item) return before
      const beforeJson = JSON.stringify(raw)
      const next = raw ? clone(raw) : { notice: null, pending: null }
      const notice = next.notice
      const noticeRound = notice && { since: notice.time, items: notice.items }
      const againstNotice = noticeRound ? relation(noticeRound, item) : "newer"
      // Freeze the exact set the owner saw, including after a partial failure or
      // restart. Actual newer settings are still recorded, even mid-restore.
      if (againstNotice === "older" || againstNotice === "same" &&
        (notice.state !== "ready" || notice.startedAt != null)) return before
      const pending = next.pending

      if (item.active) {
        let matched = null
        let newerThanPending = false
        if (pending) {
          const rel = relation(pending, item)
          if (rel === "older") return before
          if (rel === "same") matched = pending
          else newerThanPending = true
        }
        if (matched) {
          const items = [...matched.items]
          mergeItem(items, item)
          next.notice = { id: matched.id, revision: 1, time: matched.since, state: "ready", items: sortItems(items), startedAt: null }
          next.pending = null
        } else if (newerThanPending || againstNotice === "newer") {
          next.notice = makeNotice(item)
          next.pending = null
        } else {
          next.pending = null
          if (notice.state === "ready" && mergeItem(notice.items, item)) notice.revision++
          sortItems(notice.items)
        }
      } else if (item.kind === "main") {
        if (pending) {
          const rel = relation(pending, item)
          if (rel === "older") return before
          if (rel === "same") {
            mergeItem(pending.items, item)
            if (pending.items.length > MAX_PENDING) pending.items.length = MAX_PENDING
          } else {
            next.pending = makePending(item) // newer inactive main replaces older pending evidence
          }
          return save(root, before, beforeJson, next)
        }
        if (!notice) next.pending = makePending(item)
        else if (againstNotice === "same") {
          if (notice.state === "ready" && mergeItem(notice.items, item)) notice.revision++
          sortItems(notice.items)
        } else next.pending = makePending(item)
      } else {
        if (pending || againstNotice !== "same") return before
        if (mergeItem(notice.items, item)) notice.revision++
        sortItems(notice.items)
      }
      return save(root, before, beforeJson, next)
    })
  }

  // A worker that was deleted since has nothing left to keep. Once a restore began, the stored set stays as it is and
  // the deleted one is only left out of what is shown.
  async function read(root, exists) {
    const shown = await load(root)
    if (!exists || !shown?.notice) return project(shown)
    const gone = new Set()
    for (const { sessionID } of shown.notice.items) if (!await exists(sessionID)) gone.add(sessionID)
    if (!gone.size) return project(shown)
    const left = (raw) => {
      const items = raw.notice.items.filter(({ sessionID }) => !gone.has(sessionID))
      return project({ ...raw, notice: items.length ? { ...raw.notice, items } : null })
    }
    if (shown.notice.state !== "ready" || shown.notice.startedAt != null) return left(shown)
    return serialize(shared.ledgers, root, async () => {
      const raw = await load(root)
      if (raw?.notice?.id !== shown.notice.id || raw.notice.state !== "ready" || raw.notice.startedAt != null)
        return raw?.notice ? left(raw) : project(raw)
      raw.notice.items = raw.notice.items.filter(({ sessionID }) => !gone.has(sessionID))
      if (raw.notice.items.length) raw.notice.revision++
      else raw.notice = null
      await storage.set(keyOf(root), raw)
      return project(raw)
    })
  }

  async function keep({ projectSessionID: root, noticeID, revision } = {}) {
    return serialize(shared.keeps, root, async () => {
      const matches = (raw) => raw?.notice?.id === noticeID && raw.notice.revision === revision
      const conflict = (raw) => ({ ...project(raw), ok: false, error: "notice_conflict" })
      const prepared = await serialize(shared.ledgers, root, async () => {
        const raw = await load(root)
        if (!matches(raw)) return { result: conflict(raw) }
        const notice = raw.notice
        if (notice.state !== "ready") return { result: { ...project(raw), ok: true } }
        if (notice.startedAt == null) {
          notice.startedAt = now()
          await storage.set(keyOf(root), raw)
        }
        return { raw }
      })
      if (prepared.result) return prepared.result

      let current = prepared.raw
      for (;;) {
        const pending = current.notice.items.find((item) => item.status === "pending")
        if (!pending) break
        const latest = await load(root)
        if (!matches(latest)) return conflict(latest)
        const { status: _status, ...entry } = pending
        let outcome
        try {
          outcome = await restore(root, clone(entry), current.notice.startedAt)
          if (outcome !== "kept" && outcome !== "stale") throw new Error("restore returned an invalid outcome")
        } catch {
          const readback = await load(root)
          return matches(readback) ? { ...project(readback), ok: false, error: "restore_failed" } : conflict(readback)
        }
        const updated = await serialize(shared.ledgers, root, async () => {
          const raw = await load(root)
          if (!matches(raw)) return { raw }
          const notice = raw.notice
          const item = notice.items.find((candidate) => candidate.sessionID === pending.sessionID &&
            candidate.selectionID === pending.selectionID && candidate.routeSince === pending.routeSince && candidate.status === "pending")
          if (!item) return { raw }
          item.status = outcome
          if (!notice.items.some((candidate) => candidate.status === "pending")) {
            notice.state = notice.items.some((candidate) => candidate.status === "kept") ? "kept" : "superseded"
          }
          await storage.set(keyOf(root), raw)
          return { raw, wrote: true }
        })
        current = updated.raw
        if (!matches(current)) return conflict(current)
        if (updated.wrote) await invalidate(root)
      }
      return { ...project(current), ok: true }
    })
  }

  async function remove(root) {
    return serialize(shared.ledgers, root, async () => {
      const raw = await load(root)
      const before = project(raw)
      if (raw) {
        await storage.remove(keyOf(root))
        if (before.notice) await invalidate(root)
      }
      return { notice: null }
    })
  }

  return { record, read, keep, remove }
}
