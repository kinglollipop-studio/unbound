// This function is also serialized into the outer viewer shell. Keep helpers
// inside it and keep receipts/operation envelopes out of placement messages.
export function guestCommentStore(prefix, storage, crypto, now = Date.now) {
  const unavailable = () => new Error("Comment storage is unavailable.")
  const invalid = () => new Error("The local comment operation is not available.")
  const badResponse = () => new Error("The comment response could not be verified.")
  if (typeof prefix !== "string" || !prefix) throw unavailable()
  const namespace = `unbound:guest-comments:${JSON.stringify(prefix)}:`
  const visitedDeletes = new Set()

  const object = (value) => value !== null && typeof value === "object" && !Array.isArray(value)
  const fields = (value, required, optional = []) => object(value) &&
    required.every(key => Object.hasOwn(value, key)) &&
    Reflect.ownKeys(value).every(key => required.includes(key) || optional.includes(key))
  const uuid = (value) => typeof value === "string" && /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/.test(value)
  const receiptOf = (value) => typeof value === "string" && /^[a-f0-9]{64}$/.test(value)
  const commentID = (value) => typeof value === "string" && /^[1-9][0-9]{0,14}$/.test(value)
  const revision = (value) => Number.isSafeInteger(value) && value > 0
  const wellFormed = (value) => typeof value.isWellFormed === "function"
    ? value.isWellFormed()
    : !/[\uD800-\uDFFF]/.test(value.replace(/[\uD800-\uDBFF][\uDC00-\uDFFF]/g, ""))
  const validRelease = (value) => typeof value === "string" && value.length > 0 && value.length <= 128 && wellFormed(value)
  const validText = (value) => typeof value === "string" && !!value.trim() && value.length <= 2000 && wellFormed(value)
  const anchorPath = /^(?:\d+(?:\/\d+)*)?:[a-z][a-z0-9-]*$/
  const validAnchor = (value) => {
    if (!fields(value, ["x", "y", "width", "height"], ["label", "path", "dx", "dy", "signature"]) ||
        ![value.x, value.y].every(n => Number.isFinite(n) && n >= 0 && n <= 1) ||
        ![value.width, value.height].every(n => Number.isSafeInteger(n) && n > 0 && n <= 100_000) ||
        (Object.hasOwn(value, "label") && !(typeof value.label === "string" && value.label.length <= 160 && wellFormed(value.label)))) return false
    const keys = ["path", "dx", "dy", "signature"]
    const has = keys.map(key => Object.hasOwn(value, key))
    if (has.every(present => !present)) return true
    if (!has.every(Boolean)) return false
    return typeof value.path === "string" && value.path.length <= 1024 && anchorPath.test(value.path) &&
      [value.dx, value.dy].every(n => Number.isFinite(n) && n >= 0 && n <= 1) &&
      typeof value.signature === "string" && /^[0-9a-f]{16}$/.test(value.signature)
  }

  function timestamp(value) {
    if (typeof value !== "string") return NaN
    const match = value.match(/^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.\d{1,3})?(?:Z|[+-]\d\d:\d\d)$/)
    if (!match) return NaN
    const local = new Date(match[1] + "Z")
    return Number.isFinite(+local) && local.toISOString().slice(0, 19) === match[1] ? Date.parse(value) : NaN
  }

  function validRecord(value, key) {
    if (!fields(value, ["key", "receipt", "text"], ["release", "anchor", "commentID", "revision", "createdAt", "pending",
        "suspended", "draft", "conflictRevision"]) ||
        value.key !== key || !receiptOf(value.receipt) || !validText(value.text) ||
        (Object.hasOwn(value, "release") && !validRelease(value.release)) ||
        (Object.hasOwn(value, "draft") && !validText(value.draft)) ||
        (Object.hasOwn(value, "anchor") && !validAnchor(value.anchor))) return false
    const { pending: p } = value
    const base = ["operation", "operationID", "release"]
    if (p && (!fields(p, base, ["text", "anchor", "expectedRevision", "dueAt", "sending", "failed", "retryable", "restarted", "retryTaken"]) ||
      !uuid(p.operationID) || !validRelease(p.release))) return false
    if (p?.operation === "create") {
      if (Object.hasOwn(value, "suspended") || Object.hasOwn(value, "conflictRevision")) return false
      return !["commentID", "revision", "createdAt"].some(k => Object.hasOwn(value, k)) &&
        fields(p, [...base, "text"], ["anchor"]) && p.operationID === key && p.text === value.text &&
        (!Object.hasOwn(value, "release") || p.release === value.release) &&
        JSON.stringify(p.anchor) === JSON.stringify(value.anchor)
    }
    if (!commentID(value.commentID) || !revision(value.revision) || !Number.isFinite(timestamp(value.createdAt))) return false
    if (Object.hasOwn(value, "conflictRevision") &&
        (!revision(value.conflictRevision) || value.conflictRevision <= value.revision)) return false
    const knownRevision = value.conflictRevision ?? value.revision
    if (Object.hasOwn(value, "suspended")) {
      if (p?.operation !== "delete" || !fields(value.suspended, ["operation", ...base, "expectedRevision", "text"]) ||
          value.suspended.operation !== "edit" || !uuid(value.suspended.operationID) ||
          value.suspended.operationID === key || !validRelease(value.suspended.release) ||
          value.suspended.expectedRevision !== value.revision || !validText(value.suspended.text)) return false
    }
    if (!Object.hasOwn(value, "pending")) return true
    if (!p || p.operationID === key) return false
    const mutation = [...base, "expectedRevision"]
    if (p.operation === "edit")
      return p.expectedRevision === value.revision && fields(p, [...mutation, "text"]) && validText(p.text) &&
        !Object.hasOwn(value, "suspended")
    return p.operation === "delete" && p.expectedRevision === knownRevision &&
      fields(p, [...mutation, "dueAt"], ["sending", "failed", "retryable", "restarted", "retryTaken"]) &&
      Number.isSafeInteger(p.dueAt) && p.dueAt >= 0 &&
      ["sending", "failed", "restarted", "retryTaken"].every(k => !Object.hasOwn(p, k) || p[k] === true) &&
      !(p.sending && p.failed) && (!Object.hasOwn(p, "retryable") || typeof p.retryable === "boolean") &&
      (!p.failed || typeof p.retryable === "boolean")
  }

  function storageCall(operation) {
    try { return operation() }
    catch { throw unavailable() }
  }

  const raw = (storageKey) => storageCall(() => storage.getItem(storageKey))
  function read(key) {
    if (!uuid(key)) return {}
    const before = raw(namespace + key)
    if (before === null) return { before }
    let record
    try { record = JSON.parse(before) } catch { return { before } }
    return { before, record: validRecord(record, key) ? record : undefined }
  }

  function persist(storageKey, before, after) {
    if (raw(storageKey) !== before) throw unavailable()
    try {
      if (after === null) storage.removeItem(storageKey)
      else storage.setItem(storageKey, after)
      if (storage.getItem(storageKey) !== after) throw unavailable()
    } catch {
      // A write may have succeeded before readback failed. Only restore if
      // the key still contains what we attempted; never touch another entry.
      try {
        if (storage.getItem(storageKey) === after) {
          if (before === null) storage.removeItem(storageKey)
          else storage.setItem(storageKey, before)
        }
      } catch { /* A browser denying storage cannot be repaired here. */ }
      throw unavailable()
    }
  }

  function save(key, before, record) {
    persist(namespace + key, before, record ? JSON.stringify(record) : null)
    return record
  }
  const get = (key) => read(key).record
  function list() {
    const keys = storageCall(() => {
      const found = []
      for (let i = 0, length = storage.length; i < length; i++) {
        const key = storage.key(i)
        if (key?.startsWith(namespace)) found.push(key.slice(namespace.length))
      }
      return found
    })
    return [...new Set(keys)].map(get).filter(Boolean)
  }
  function nextID() {
    const id = storageCall(() => crypto.randomUUID())
    if (!uuid(id)) throw unavailable()
    return id
  }

  function stageCreate({ text, anchor, release, operationID }) {
    if (!validText(text) || !validRelease(release) || (anchor !== undefined && !validAnchor(anchor))) throw invalid()
    if (operationID !== undefined && !uuid(operationID)) throw invalid()
    const key = operationID ?? nextID()
    const receipt = storageCall(() => Array.from(crypto.getRandomValues(new Uint8Array(32)),
      byte => byte.toString(16).padStart(2, "0")).join(""))
    if (!receiptOf(receipt)) throw unavailable()
    const placement = anchor === undefined ? {} : { anchor: { ...anchor } }
    return save(key, null, { key, receipt, release, text, ...placement,
      pending: { operation: "create", operationID: key, release, text, ...placement } })
  }

  const withoutPending = ({ pending, ...record }) => record
  function stageEdit(key, { text, release }) {
    if (!validText(text) || !validRelease(release)) throw invalid()
    const { record, before } = read(key)
    if (!record?.commentID) throw invalid()
    const p = record.pending
    if (p?.operation === "edit" && p.text === text && p.release === release) return record
    if (p) throw invalid()
    const { draft, ...rest } = record
    return save(key, before, { ...rest, ...(draft !== undefined && draft.trim() !== text.trim() && { draft }),
      pending: { operation: "edit", operationID: nextID(), release, expectedRevision: record.revision, text } })
  }

  function setDraft(key, text) {
    const { record, before } = read(key)
    if (!record) throw invalid()
    if (text !== null && text !== undefined && !validText(text)) throw invalid()
    const pending = record.pending
    const baseline = pending?.operation === "edit" ? pending.text : record.text
    const next = text === null || text === undefined || baseline.trim() === text.trim() ? undefined : text
    if (next === record.draft) return record
    const { draft: _, ...rest } = record
    return save(key, before, next === undefined ? rest : { ...rest, draft: next })
  }

  const deletePending = (record) => record?.pending?.operation === "delete" ? record.pending : undefined
  function stageDelete(key, { release }) {
    if (!validRelease(release)) throw invalid()
    const { record, before } = read(key)
    if (!record?.commentID) throw invalid()
    const prior = deletePending(record)
    const suspended = prior ? record.suspended : record.pending?.operation === "edit" ? record.pending : undefined
    if (record.pending && !prior && record.pending.operation !== "edit") throw invalid()
    if (prior && prior.release !== release) throw invalid()
    if (prior && !prior.failed) return record
    if (suspended && suspended.release !== release) throw invalid()
    const dueAt = now() + 6500
    if (!Number.isSafeInteger(dueAt) || dueAt < 0) throw invalid()
    const { failed, ...p } = prior ?? {}
    const staged = save(key, before, { ...record, ...(suspended ? { suspended } : {}), pending: {
      ...p, operation: "delete", operationID: prior?.operationID ?? nextID(),
      release, expectedRevision: record.conflictRevision ?? record.revision, dueAt, ...(prior && { restarted: true }),
    } })
    visitedDeletes.add(staged.pending.operationID)
    return staged
  }

  function undoDelete(key) {
    const { record, before } = read(key)
    const p = deletePending(record)
    if (!p || p.sending || p.failed || !(now() < p.dueAt)) return
    if (!p.restarted) {
      const { pending: _, suspended, ...rest } = record
      return save(key, before, suspended ? { ...rest, pending: suspended } : rest)
    }
    // Undo a manual retry, not the earlier delivery that may have succeeded.
    return save(key, before, { ...record, pending: { ...p, failed: true, retryable: false } })
  }

  function refuseDelete(key, operationID, { retryable = false, revision } = {}) {
    const { record, before } = read(key)
    const p = deletePending(record)
    if (!p || p.operationID !== operationID) return
    if (!p.sending && !p.failed && now() < p.dueAt) return record
    let nextConflict = record.conflictRevision
    if (revision !== undefined) {
      if (!revision || !Number.isSafeInteger(revision) || revision <= p.expectedRevision) throw badResponse()
      nextConflict = revision
    }
    if (record.suspended) {
      const { pending: _, suspended, conflictRevision: __, ...rest } = record
      return save(key, before, { ...rest, pending: suspended, ...(nextConflict !== undefined && { conflictRevision: nextConflict }) })
    }
    const { sending, failed, ...attempt } = p
    const conflictChanged = nextConflict !== undefined && nextConflict !== record.conflictRevision
    return save(key, before, {
      ...record, ...(nextConflict !== undefined && { conflictRevision: nextConflict }),
      pending: { ...attempt, ...(conflictChanged && { expectedRevision: nextConflict }),
        failed: true, retryable: retryable === true },
    })
  }

  function dropCreate(key, operationID = key) {
    const { record, before } = read(key)
    if (!record || record.pending?.operation !== "create" || record.pending.operationID !== operationID) return false
    save(key, before)
    return true
  }

  function markDeleteSending(key, operationID) {
    const { record, before } = read(key)
    const p = deletePending(record)
    if (!p || p.operationID !== operationID || p.failed || p.sending) return
    const sending = save(key, before, { ...record, pending: { ...p, sending: true } })
    visitedDeletes.add(operationID)
    return sending
  }

  const retryKey = (operationID) => namespace + "delete-retry:" + operationID
  async function takeDeleteRetry(key) {
    // Storage operations are synchronous but a read-modify-write is not
    // exclusive between tabs. Do not send an automatic retry without a lock.
    if (!uuid(key)) return
    try {
      const locks = globalThis.navigator?.locks
      if (!locks) return
      return await locks.request(namespace + key, () => {
        const { record, before } = read(key)
        const p = deletePending(record)
        if (!p || visitedDeletes.has(p.operationID) || p.retryTaken ||
            (p.failed ? p.retryable !== true : !p.sending && !(now() >= p.dueAt))) return
        const claim = retryKey(p.operationID)
        if (raw(claim) !== null) return
        // A separate, receipt-free claim stays consumed even if a concurrent
        // ordinary update to this record writes an older delivery state.
        persist(claim, null, "1")
        const { failed, ...rest } = p
        const sending = save(key, before, { ...record, pending: { ...rest, sending: true, retryTaken: true } })
        visitedDeletes.add(p.operationID)
        return sending
      })
    } catch { throw unavailable() }
  }

  function finalizeDelete(key, before, p) {
    if (!(p.sending || p.failed || p.restarted)) throw badResponse()
    save(key, before)
    // Only remove a claim after the entry itself has been durably removed.
    try { storage.removeItem(retryKey(p.operationID)) } catch { /* A stale claim is harmless. */ }
    return true
  }

  // Only call after a delete 404 and fresh verification of the same viewer,
  // grant and write capability. Absence is not itself a server acknowledgement.
  function confirmAbsent(key, operationID) {
    const { record, before } = read(key)
    const p = deletePending(record)
    if (!p || p.operationID !== operationID) throw badResponse()
    if (!Object.hasOwn(record, "release") || record.release !== p.release) throw badResponse()
    return finalizeDelete(key, before, p)
  }

  function confirm(key, operationID, answer) {
    const { record, before } = read(key)
    const p = record?.pending
    if (!p || p.operationID !== operationID) throw badResponse()
    const deleting = p.operation === "delete"
    const known = ["status", "commentID", "revision"]
    if (!fields(answer, deleting ? known : [...known, "createdAt"]) ||
        answer.status !== (deleting ? "deleted" : "current") || !commentID(answer.commentID) ||
        !revision(answer.revision) || answer.revision !== (p.expectedRevision ?? 0) + 1 ||
        (record.commentID !== undefined && answer.commentID !== record.commentID)) throw badResponse()
    if (deleting) {
      if (!Object.hasOwn(record, "release") || record.release !== p.release) throw badResponse()
      return finalizeDelete(key, before, p)
    }
    const date = timestamp(answer.createdAt)
    if (!Number.isFinite(date) || (record.createdAt !== undefined && timestamp(record.createdAt) !== date)) throw badResponse()
    const { draft, conflictRevision, ...rest } = withoutPending(record)
    const next = { ...rest, text: p.text, commentID: answer.commentID,
      revision: answer.revision, createdAt: record.createdAt ?? answer.createdAt }
    if (draft !== undefined && draft.trim() !== p.text.trim()) next.draft = draft
    if (conflictRevision !== undefined && conflictRevision > answer.revision) next.conflictRevision = conflictRevision
    return save(key, before, next)
  }

  function fail(key, operationID, { retryable }) {
    const { record, before } = read(key)
    const p = record?.pending
    if (!p || p.operationID !== operationID) return
    if (p.operation !== "delete" || (!p.sending && !p.failed && now() < p.dueAt)) return record
    const { sending, ...attempt } = p
    return save(key, before, { ...record, pending: { ...attempt, failed: true, retryable: retryable === true } })
  }

  return { list, get, stageCreate, stageEdit, stageDelete, undoDelete, markDeleteSending, takeDeleteRetry, confirm, confirmAbsent, fail,
    setDraft, refuseDelete, dropCreate }
}
