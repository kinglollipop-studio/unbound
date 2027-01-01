import { parseGuestCommentWrite, preciseGuestAnchor, guestCommentProof, sameDigest } from "../guest-comment-write.mjs"
import { isShareKey, isUUID, namedOrigin } from "./http-boundary.mjs"
import { feedbackCursor, NamedFeedback } from "./feedback.mjs"
import { canonicalEmail, SeatLedger } from "./seat-ledger.mjs"

// Keep aligned with the packer's final bridged document budget.
export const MAX_HTML_BYTES = 1_500_000
const chunkBytes = 512 * 1024
const maxStoredHtml = 256 * 1024 * 1024
const mutationLimit = 30
const mutationWindow = 3_600_000
// Cloudflare Access issues iat on its edge clock; tolerate small skew against this clock.
const loginSkewSeconds = 60
const isRole = (value) => value === "view" || value === "comment"

const isEntry = (value) => typeof value === "string" && value.length > 0 && value.length <= 1024 &&
  value.isWellFormed() && !/[\\\x00-\x1f\x7f]/.test(value) && new TextEncoder().encode(value).length <= 1024 &&
  value.split("/").every((part) => part && part !== "." && part !== "..")

function commentAnchor(input) {
  if (input === undefined) return undefined
  const { x, y, width, height, label } = input ?? {}
  if (![x, y].every((n) => Number.isFinite(n) && n >= 0 && n <= 1) ||
      ![width, height].every((n) => Number.isInteger(n) && n > 0 && n <= 100_000) ||
      (label !== undefined && (typeof label !== "string" || label.length > 160 || !label.isWellFormed()))) return null
  const precise = preciseGuestAnchor(input)
  if (!precise) return null
  return { x, y, width, height, ...(label?.trim() ? { label: label.trim() } : {}), ...precise }
}

function ownerComment(row) {
  const { seq, generation, email, at, message, release, entry, anchor, state, publish_version } = row
  return { id: String(seq), generation, email, at, message, release, entry, state,
    ...(publish_version !== null && { publishVersion: publish_version }), ...(anchor && { anchor: JSON.parse(anchor) }) }
}

async function readPacked(body) {
  if (!body || body.locked) return { status: 400 }
  const reader = body.getReader()
  const deadline = AbortSignal.timeout(30_000)
  const cancel = () => { void reader.cancel().catch(() => {}) }
  deadline.addEventListener("abort", cancel, { once: true })
  const decoder = new TextDecoder("utf-8", { fatal: true })
  const chunks = []
  let buffer = new Uint8Array(chunkBytes), used = 0, size = 0
  try {
    for (;;) {
      const { value, done } = await reader.read()
      if (deadline.aborted) return { status: 408 }
      if (done) break
      if (!(value instanceof Uint8Array)) return { status: 400 }
      size += value.byteLength
      if (size > MAX_HTML_BYTES) return { status: 413 }
      for (let at = 0; at < value.length;) {
        const end = Math.min(value.length, at + chunkBytes - used)
        buffer.set(value.subarray(at, end), used)
        used += end - at
        at = end
        if (used === chunkBytes) {
          decoder.decode(buffer, { stream: true })
          chunks.push(buffer.buffer)
          buffer = new Uint8Array(chunkBytes)
          used = 0
        }
      }
    }
    decoder.decode(buffer.subarray(0, used))
    if (used) chunks.push(buffer.slice(0, used).buffer)
    return size ? { size, chunks } : { status: 400 }
  } catch { return { status: 400 } }
  finally {
    deadline.removeEventListener("abort", cancel)
    cancel()
    reader.releaseLock()
  }
}

export class NamedShares {
  #sql
  #tx
  #origin
  #audience
  #provider
  #bootstrapEmail
  #seats
  #feedback
  #onChange
  #uploading = false

  constructor({ sql, transactionSync, origin, audience, provider, bootstrapEmail, onChange }) {
    if (!namedOrigin(origin) || typeof audience !== "string" || !audience || !provider)
      throw new TypeError("Named sharing is not configured")
    this.#sql = sql
    this.#tx = transactionSync
    this.#origin = origin
    this.#audience = audience
    this.#provider = provider
    this.#bootstrapEmail = bootstrapEmail
    this.#onChange = onChange
    for (const table of [
      `CREATE TABLE IF NOT EXISTS shares (
        id TEXT PRIMARY KEY NOT NULL, generation TEXT UNIQUE NOT NULL, version TEXT NOT NULL,
        release TEXT NOT NULL, entry TEXT NOT NULL, size INTEGER NOT NULL,
        allow_comments INTEGER NOT NULL, stopped INTEGER NOT NULL DEFAULT 0
      )`,
      `CREATE TABLE IF NOT EXISTS used_releases (
        share_id TEXT NOT NULL, release TEXT NOT NULL, PRIMARY KEY (share_id, release)
      )`,
      "CREATE TABLE IF NOT EXISTS used_generations (id TEXT PRIMARY KEY NOT NULL)",
      `CREATE TABLE IF NOT EXISTS release_chunks (
        generation TEXT NOT NULL, part INTEGER NOT NULL, bytes BLOB NOT NULL, PRIMARY KEY (generation, part)
      )`,
      `CREATE TABLE IF NOT EXISTS grants (
        generation TEXT NOT NULL, email TEXT NOT NULL, scope TEXT UNIQUE NOT NULL,
        role TEXT NOT NULL CHECK (role IN ('view','comment')), PRIMARY KEY (generation, email)
      )`,
      "CREATE INDEX IF NOT EXISTS grants_email ON grants(email)",
      `CREATE TABLE IF NOT EXISTS revoked_named_grants (
        share_id TEXT NOT NULL, email TEXT NOT NULL, PRIMARY KEY (share_id,email)
      )`,
      `CREATE TABLE IF NOT EXISTS paused_recipients (
        share_id TEXT NOT NULL, email TEXT NOT NULL, role TEXT NOT NULL CHECK (role IN ('view','comment')),
        PRIMARY KEY (share_id,email)
      )`,
      `CREATE TABLE IF NOT EXISTS comments (
        seq INTEGER PRIMARY KEY, share_id TEXT NOT NULL, generation TEXT NOT NULL, scope TEXT NOT NULL,
        id TEXT NOT NULL, email TEXT NOT NULL, at INTEGER NOT NULL, message TEXT NOT NULL,
        release TEXT NOT NULL, entry TEXT NOT NULL, anchor TEXT, UNIQUE (scope, id)
      )`,
      `CREATE TABLE IF NOT EXISTS guest_comment_receipts (
        comment INTEGER PRIMARY KEY, receipt_hash TEXT NOT NULL, create_fingerprint TEXT NOT NULL,
        revision INTEGER NOT NULL DEFAULT 1, deleted INTEGER NOT NULL DEFAULT 0,
        last_operation TEXT, last_fingerprint TEXT
      )`,
      `CREATE TABLE IF NOT EXISTS named_comment_mutations (
        email TEXT NOT NULL, at INTEGER NOT NULL
      )`,
      "CREATE INDEX IF NOT EXISTS named_comment_mutations_email_at ON named_comment_mutations(email,at)",
      "CREATE INDEX IF NOT EXISTS named_comment_mutations_at ON named_comment_mutations(at)",
      "CREATE INDEX IF NOT EXISTS comments_share ON comments(share_id,seq)",
      "CREATE INDEX IF NOT EXISTS comments_email_time ON comments(email,at)",
    ]) sql(table)
    if (!sql("PRAGMA table_info(grants)").some(({ name }) => name === "login_after"))
      sql("ALTER TABLE grants ADD COLUMN login_after INTEGER")
    this.#seats = new SeatLedger({ sql, transactionSync })
    this.#feedback = new NamedFeedback(sql, transactionSync)
  }

  reconcile() { return this.#seats.reconcile(this.#provider) }
  hasSeats() { return this.#seats.count() > 0 }
  wantsPolicyFollowUp() { return this.#seats.wantsFollowUp() }

  pendingSeatReleases() { return this.#seats.pendingSeatReleases(this.#bootstrapEmail ?? "") }

  releaseHeldSeat(data) {
    const { email, token, confirmed } = data ?? {}
    if (!email || canonicalEmail(email) !== email || !isUUID(token) || confirmed !== true ||
        Object.keys(data).length !== 3) return { status: 400 }
    if (email === this.#bootstrapEmail) return { status: 409 }
    return this.#seats.releaseHeldSeat(this.#provider, email, token)
  }

  #one(query, ...args) { return this.#sql(query, ...args)[0] }
  #share(id) {
    return this.#one(`SELECT s.*,r.publish_version FROM shares s
      LEFT JOIN used_releases r ON r.share_id=s.id AND r.release=s.release WHERE s.id=?`, id)
  }

  #snapshot(share) {
    if (!share) return undefined
    const { id, generation, version, release, entry, stopped, allow_comments, publish_version } = share
    return { id, generation, version, release, entry, stopped: !!stopped, allowComments: !!allow_comments,
      ...(publish_version !== null && { publishVersion: publish_version }),
      ...(!stopped ? { url: `${this.#origin}/s/${generation}/` } : {}),
      recipients: this.#sql("SELECT email,scope,role FROM grants WHERE generation = ? ORDER BY email", generation)
        .map((row) => ({ ...row, state: this.#seats.active(row.email) ? "active" : "pending" })),
    }
  }

  #result(status, row, error) {
    return { status, ...(row && { share: this.#snapshot(row) }), ...(error && { error }) }
  }

  get(id) {
    const share = isShareKey(id) && this.#share(id)
    return this.#result(share ? 200 : 404, share)
  }

  #paused(id) {
    return this.#sql("SELECT email,role FROM paused_recipients WHERE share_id = ? ORDER BY email", id)
  }

  #insertGrant(id, generation, email, role, requireLogin) {
    const reused = requireLogin || this.#seats.wasRemoved(email) ||
      this.#one("SELECT 1 FROM revoked_named_grants WHERE share_id=? AND email=?", id, email)
    // Access User Identity iat is in seconds. Equal could still be an
    // earlier login in the same second, so require a strictly later one.
    const loginAfter = reused ? Math.floor(Date.now() / 1000) : null
    this.#sql("INSERT INTO grants (generation,email,scope,role,login_after) VALUES (?,?,?,?,?)",
      generation, email, crypto.randomUUID(), role, loginAfter)
  }

  canRestore(id) {
    if (!isShareKey(id)) return { status: 400 }
    const share = this.#share(id)
    if (share && !share.stopped) return { status: 409 }
    const capacity = this.#seats.canReserveAll(this.#paused(id).map(({ email }) => email))
    return capacity === true ? { status: 200, ready: true } : this.#result(capacity === "cap" ? 429 : 409, share, capacity)
  }

  async putRelease(id, { expectedVersion, releaseID, entry = "index.html", allowComments, publishVersion,
    restoreRecipients = false } = {}, body) {
    if (!isShareKey(id) || !isUUID(releaseID) || !isEntry(entry) ||
        (expectedVersion !== null && !isUUID(expectedVersion)) ||
        (publishVersion !== undefined && (!Number.isSafeInteger(publishVersion) || publishVersion < 1)) ||
        (allowComments !== undefined && typeof allowComments !== "boolean") || typeof restoreRecipients !== "boolean")
      return { status: 400 }

    const conflict = (row) => (row?.version ?? null) !== expectedVersion ||
      this.#one("SELECT 1 FROM used_releases WHERE share_id = ? AND release = ?", id, releaseID) ||
      (row?.stopped && allowComments === true) || (restoreRecipients && row && !row.stopped)
    const first = this.#share(id)
    if (conflict(first)) return this.#result(409, first)
    if (this.#uploading) return { status: 503, error: "upload-busy" }
    this.#uploading = true
    try {
      const packed = await readPacked(body)
      if (packed.status) return packed
      return this.#tx(() => {
        const row = this.#share(id)
        if (conflict(row)) return this.#result(409, row)
        const paused = restoreRecipients && row?.stopped ? this.#paused(id) : []
        const capacity = this.#seats.canReserveAll(paused.map(({ email }) => email))
        if (capacity !== true) return this.#result(capacity === "cap" ? 429 : 409, row, capacity)
        const used = this.#one("SELECT coalesce(sum(size), 0) AS bytes FROM shares").bytes
        if (used - (row?.size ?? 0) + packed.size > maxStoredHtml) return { status: 507 }
        const generation = row && !row.stopped ? row.generation : crypto.randomUUID()
        const comments = row?.stopped ? false : allowComments ?? !!row?.allow_comments
        if (generation !== row?.generation) this.#sql("INSERT INTO used_generations VALUES (?)", generation)
        this.#sql("INSERT INTO used_releases (share_id,release,publish_version) VALUES (?,?,?)", id, releaseID, publishVersion ?? null)
        this.#sql(`INSERT INTO shares (id,generation,version,release,entry,size,allow_comments,stopped)
          VALUES (?,?,?,?,?,?,?,0)
          ON CONFLICT(id) DO UPDATE SET generation=excluded.generation, version=excluded.version,
          release=excluded.release, entry=excluded.entry, size=excluded.size,
          allow_comments=excluded.allow_comments, stopped=0`,
        id, generation, crypto.randomUUID(), releaseID, entry, packed.size, +comments)
        this.#sql("DELETE FROM release_chunks WHERE generation = ?", generation)
        packed.chunks.forEach((bytes, part) =>
          this.#sql("INSERT INTO release_chunks VALUES (?,?,?)", generation, part, bytes))
        for (const { email, role } of paused) {
          this.#seats.reserve(email)
          this.#insertGrant(id, generation, email, role, true)
        }
        this.#sql("DELETE FROM paused_recipients WHERE share_id = ?", id)
        return this.#result(row ? 200 : 201, this.#share(id))
      })
    } finally { this.#uploading = false }
  }

  manage(id, data) {
    if (!isShareKey(id) || !data || !isUUID(data.expectedVersion)) return { status: 400 }
    const { expectedVersion, operation, scope, role, allowComments, retainRecipients } = data
    const fields = {
      invite: ["email", "role"], role: ["email", "scope", "role"], remove: ["email", "scope"],
      comments: ["allowComments"], stop: ["retainRecipients"],
    }
    if (!Object.hasOwn(fields, operation) || Object.keys(data).some((key) =>
      !["expectedVersion", "operation", ...fields[operation]].includes(key))) return { status: 400 }
    const email = canonicalEmail(data.email)
    if ((fields[operation].includes("email") && !email) || (fields[operation].includes("scope") && !isUUID(scope)) ||
        ((operation === "role" || (operation === "invite" && role !== undefined)) && !isRole(role)) ||
        (operation === "comments" && typeof allowComments !== "boolean") ||
        (retainRecipients !== undefined && typeof retainRecipients !== "boolean")) return { status: 400 }

    return this.#tx(() => {
      const row = this.#share(id)
      if (!row) return { status: 404 }
      if (row.version !== expectedVersion || (row.stopped && (operation !== "stop" || retainRecipients)))
        return this.#result(409, row)
      const { generation } = row
      let status = 200
      if (operation === "stop") {
        this.#sql("DELETE FROM paused_recipients WHERE share_id = ?", id)
        if (retainRecipients)
          this.#sql(`INSERT INTO paused_recipients (share_id,email,role)
            SELECT ?,email,role FROM grants WHERE generation = ?`, id, generation)
        if (row.stopped) return this.#result(200, row)
        this.#sql("UPDATE shares SET stopped = 1, size = 0, allow_comments = 0 WHERE id = ?", id)
        this.#sql("DELETE FROM release_chunks WHERE generation = ?", generation)
        this.#sql(`INSERT OR IGNORE INTO revoked_named_grants (share_id,email)
          SELECT ?,email FROM grants WHERE generation=?`, id, generation)
        this.#sql("DELETE FROM grants WHERE generation = ?", generation)
        this.#seats.queueUnreferenced()
      } else if (operation === "comments") {
        this.#sql("UPDATE shares SET allow_comments = ? WHERE id = ?", +allowComments, id)
      } else {
        const grant = this.#one("SELECT scope FROM grants WHERE generation = ? AND email = ?", generation, email)
        if (operation === "invite") {
          if (email === this.#bootstrapEmail) return this.#result(409, row, "bootstrap-owner")
          if (grant) return this.#result(409, row, "already-invited")
          const phase = this.#seats.reserve(email)
          if (phase === "cap" || phase === "pending-cleanup") return this.#result(phase === "cap" ? 429 : 409, row, phase)
          this.#insertGrant(id, generation, email, role ?? "view", false)
          if (phase !== "active") status = 202
        } else {
          if (!grant || grant.scope !== scope) return this.#result(409, row)
          if (operation === "role") {
            this.#sql("UPDATE grants SET role = ? WHERE scope = ?", role, scope)
          } else {
            this.#sql("INSERT OR IGNORE INTO revoked_named_grants VALUES (?,?)", id, email)
            this.#sql("DELETE FROM grants WHERE scope = ?", scope)
            this.#seats.queueUnreferenced()
          }
        }
      }
      this.#sql("UPDATE shares SET version = ? WHERE id = ?", crypto.randomUUID(), id)
      return this.#result(status, this.#share(id))
    })
  }

  inbox(id, before = Number.MAX_SAFE_INTEGER) {
    if (!isShareKey(id) || !this.#share(id)) return { status: 404 }
    if (!Number.isSafeInteger(before) || before < 1) return { status: 400 }
    const rows = this.#sql(`SELECT c.* FROM comments c LEFT JOIN guest_comment_receipts r ON r.comment=c.seq
      WHERE c.share_id=? AND c.seq<? AND coalesce(r.deleted,0)=0 ORDER BY c.seq DESC LIMIT 101`, id, before)
    const page = rows.slice(0, 100)
    return { status: 200, ...(rows.length > 100 && { nextBefore: page[99].seq }),
      comments: page.reverse().map(ownerComment) }
  }

  readComment(id, commentID) {
    const seq = feedbackCursor(commentID)
    if (!isShareKey(id) || seq <= 0) return { status: 400 }
    const row = this.#liveComment(id, seq)
    return row ? { status: 200, comment: ownerComment(row) } : { status: 404 }
  }

  #liveComment(id, seq) {
    return this.#one(`SELECT c.* FROM comments c LEFT JOIN guest_comment_receipts r ON r.comment=c.seq
      WHERE c.share_id=? AND c.seq=? AND coalesce(r.deleted,0)=0`, id, seq)
  }

  readVisitorComment(id, commentID, data) {
    const seq = feedbackCursor(commentID)
    const { publicationID, release } = data ?? {}
    if (!isShareKey(id) || seq <= 0 || !isUUID(publicationID) || !isUUID(release) || Object.keys(data).length !== 2)
      return { status: 400 }
    const row = this.#one(`SELECT c.*, r.deleted FROM comments c LEFT JOIN guest_comment_receipts r ON r.comment=c.seq
      WHERE c.share_id=? AND c.seq=? AND c.generation=? AND c.release=?`, id, seq, publicationID, release)
    if (!row) return { status: 404 }
    return row.deleted ? { status: 200, commentStatus: "deleted" }
      : { status: 200, commentStatus: "current", comment: ownerComment(row) }
  }

  updateComment(id, data) {
    const { id: commentID, publicationID, release, expectedState, state } = data ?? {}
    const seq = feedbackCursor(commentID)
    if (!isShareKey(id) || seq <= 0 || !isUUID(publicationID) || !isUUID(release) ||
        !["open", "done"].includes(expectedState) || !["open", "done"].includes(state) || Object.keys(data).length !== 5)
      return { status: 400 }
    let changed = false
    const result = this.#tx(() => {
      const row = this.#liveComment(id, seq)
      if (!row) return { status: 404 }
      if (row.generation !== publicationID || row.release !== release || row.state !== expectedState)
        return { status: 409 }
      if (row.state !== state) {
        this.#sql("UPDATE comments SET state=? WHERE share_id=? AND seq=?", state, id, seq)
        this.#feedback.append(seq, "status")
        row.state = state
        changed = true
      }
      return { status: 200, comment: ownerComment(row) }
    })
    if (changed) this.#onChange?.()
    return result
  }

  feedbackFeed(after) { return this.#feedback.feed(after) }
  feedbackAck(data) { return this.#feedback.ack(data) }
  feedbackClaim(data) { return this.#feedback.claim(data) }

  #grant(handle, identity) {
    const email = canonicalEmail(identity?.email)
    if (!email || !isUUID(handle) || identity.audience !== this.#audience) return null
    if (email === this.#bootstrapEmail)
      return this.#one(`SELECT id,release,entry,size,generation AS scope,0 AS allow_comments,'view' AS role
        FROM shares WHERE generation = ? AND stopped = 0`, handle)
    const grant = this.#one(`SELECT s.id,s.release,s.entry,s.size,s.allow_comments,r.publish_version,g.email,g.scope,g.role,g.login_after
      FROM shares s JOIN grants g USING (generation)
      LEFT JOIN used_releases r ON r.share_id=s.id AND r.release=s.release
      WHERE s.generation = ? AND s.stopped = 0 AND g.email = ?`, handle, email)
    if (grant?.login_after != null) {
      const iat = identity.loginAt
      if (!Number.isSafeInteger(iat) || iat <= 0 || iat > Math.floor(Date.now() / 1000) + loginSkewSeconds) return { status: 401 }
      if (iat <= grant.login_after) return { status: 401, signOut: true }
    }
    if (grant && !this.#seats.active(email)) throw new Error("Named recipient access confirmation unavailable")
    return grant
  }

  status(handle, identity, withArtifact = false) {
    const grant = this.#grant(handle, identity)
    if (grant?.status === 401) return grant
    return grant ? { release: grant.release, scope: grant.scope, allowComments: !!grant.allow_comments && grant.role === "comment",
      commentWrites: 2, ...(withArtifact && { artifactKey: grant.id }) } : null
  }

  document(handle, identity, release, head) {
    const grant = this.#grant(handle, identity)
    if (grant?.status === 401) return grant
    if (!grant || grant.release !== release) return null
    let part = 0
    const count = Math.ceil(grant.size / chunkBytes)
    return { body: head ? null : new ReadableStream({
      pull: (controller) => {
        // Never hand out a reusable permit. Check again between chunks if Stop,
        // Remove or an update arrives while the stream is being consumed.
        const current = this.#grant(handle, identity)
        if (current?.release !== release || current.scope !== grant.scope) return controller.error(new Error("Document closed"))
        const next = this.#one("SELECT bytes FROM release_chunks WHERE generation = ? AND part = ?", handle, part)
        if (!next) return controller.error(new Error("Document unavailable"))
        controller.enqueue(new Uint8Array(next.bytes))
        if (++part === count) controller.close()
      },
    }, { highWaterMark: 0 }) }
  }

  #quotaReached(grant, now) {
    return this.#one("SELECT count(*) AS n FROM comments WHERE email = ? AND at > ?", grant.email, now - 3_600_000).n >= 30 ||
      this.#one("SELECT count(*) AS n FROM comments WHERE share_id = ?", grant.id).n >= 1000
  }

  // A rolling per-verified-email mutation budget shared by edits and deletes.
  // Expired charges are pruned inside the same transaction before counting.
  #mutationBudgetAllows(email, now) {
    const cutoff = now - mutationWindow
    this.#sql("DELETE FROM named_comment_mutations WHERE at <= ?", cutoff)
    return this.#one("SELECT count(*) AS n FROM named_comment_mutations WHERE email = ? AND at > ?",
      email, cutoff).n < mutationLimit
  }

  comment(handle, identity, input) {
    if (!input || !isUUID(input.scope) || !isUUID(input.release) || typeof input.idempotencyKey !== "string" ||
        !/^[A-Za-z0-9_-]{1,64}$/.test(input.idempotencyKey)) return 400
    const { idempotencyKey, release, scope } = input
    const message = typeof input.text === "string" ? input.text.trim() : ""
    const anchor = commentAnchor(input.anchor)
    if (!message || message.length > 2000 || !message.isWellFormed() || anchor === null) return 400
    const encoded = anchor ? JSON.stringify(anchor) : null
    let created = false
    const result = this.#tx(() => {
      const grant = this.#grant(handle, identity)
      if (grant?.status === 401) return 401
      if (!grant || grant.scope !== scope) return 404
      if (!grant.allow_comments || grant.role !== "comment") return 403
      if (grant.release !== release) return 409
      const old = this.#one("SELECT message,release,entry,anchor FROM comments WHERE scope = ? AND id = ?", scope, idempotencyKey)
      if (old) return old.message === message && old.release === release && old.entry === grant.entry && old.anchor === encoded ? 204 : 409
      const now = Date.now()
      if (this.#quotaReached(grant, now)) return 429
      const { seq } = this.#one(`INSERT INTO comments (share_id,generation,scope,id,email,at,message,release,entry,anchor,publish_version)
        VALUES (?,?,?,?,?,?,?,?,?,?,?) RETURNING seq`, grant.id, handle, scope, idempotencyKey, grant.email, now, message,
      release, grant.entry, encoded, grant.publish_version)
      this.#feedback.append(seq, "created")
      created = true
      return 204
    })
    if (created) this.#onChange?.()
    return result
  }

  async commentWrite(handle, identity, input) {
    const parsed = parseGuestCommentWrite(input, { anchorOf: commentAnchor, named: true })
    if (!parsed) return { status: 400 }
    const proof = await guestCommentProof(parsed)
    let changed = false
    const result = this.#tx(() => {
      const grant = this.#grant(handle, identity)
      if (grant?.status === 401) return { status: 401 }
      if (!grant || grant.scope !== parsed.scope) return { status: 404 }
      if (!grant.allow_comments || grant.role !== "comment") return { status: 403 }
      const { operation, operationID, release, text, anchor } = parsed
      if (operation === "create") {
        if (grant.release !== release) return { status: 409 }
        const encoded = anchor ? JSON.stringify(anchor) : null
        const old = this.#one(`SELECT c.seq,c.release,c.entry,c.at,c.generation,
            r.receipt_hash,r.create_fingerprint,r.revision,r.deleted
          FROM comments c LEFT JOIN guest_comment_receipts r ON r.comment=c.seq
          WHERE c.share_id=? AND c.scope=? AND c.id=?`, grant.id, grant.scope, operationID)
        if (old) {
          // Unverifiable duplicates (wrong/absent receipt or another generation)
          // are indistinguishable from an unknown mutation.
          if (old.generation !== handle || !sameDigest(old.receipt_hash, proof.receiptHash))
            return { status: 404 }
          if (!sameDigest(old.create_fingerprint, proof.fingerprint) ||
              old.release !== release || old.entry !== grant.entry)
            return { status: 409 }
          return { status: 200, result: old.deleted
            ? { status: "deleted", commentID: String(old.seq), revision: old.revision }
            : { status: "current", commentID: String(old.seq), revision: old.revision,
              createdAt: new Date(old.at).toISOString() } }
        }
        const now = Date.now()
        if (this.#quotaReached(grant, now)) return { status: 429 }
        const { seq } = this.#one(`INSERT INTO comments (share_id,generation,scope,id,email,at,message,release,entry,anchor,publish_version)
          VALUES (?,?,?,?,?,?,?,?,?,?,?) RETURNING seq`, grant.id, handle, grant.scope, operationID, grant.email, now, text,
        release, grant.entry, encoded, grant.publish_version)
        this.#sql(`INSERT INTO guest_comment_receipts (comment,receipt_hash,create_fingerprint,revision,deleted)
          VALUES (?,?,?,1,0)`, seq, proof.receiptHash, proof.fingerprint)
        this.#feedback.append(seq, "created")
        changed = true
        return { status: 200, result: { status: "current", commentID: String(seq), revision: 1,
          createdAt: new Date(now).toISOString() } }
      }
      const seq = feedbackCursor(parsed.commentID)
      const row = this.#one(`SELECT c.seq,c.at,r.revision,r.deleted,r.last_operation,r.last_fingerprint
        FROM comments c JOIN guest_comment_receipts r ON r.comment=c.seq
        WHERE c.share_id=? AND c.seq=? AND c.generation=? AND c.scope=? AND c.email=?
          AND r.receipt_hash=?`, grant.id, seq, handle, grant.scope, grant.email, proof.receiptHash)
      if (!row) return { status: 404 }
      const retry = row.last_operation === operation && row.last_fingerprint === proof.fingerprint &&
        row.revision === parsed.expectedRevision + 1
      if (retry) return operation === "edit"
        ? { status: 200, result: { status: "current", commentID: String(row.seq), revision: row.revision,
          createdAt: new Date(row.at).toISOString() } }
        : { status: 200, result: { status: "deleted", commentID: String(row.seq), revision: row.revision } }
      if (row.deleted) return { status: 404 }
      if (row.revision !== parsed.expectedRevision)
        return operation === "delete" ? { status: 409, result: { revision: row.revision } } : { status: 409 }
      const now = Date.now()
      if (!this.#mutationBudgetAllows(grant.email, now)) return { status: 429 }
      const next = operation === "edit"
        ? this.#one(`UPDATE guest_comment_receipts SET revision=revision+1,last_operation='edit',last_fingerprint=?
            WHERE comment=? AND revision=? AND deleted=0 RETURNING revision`, proof.fingerprint, row.seq, row.revision)
        : this.#one(`UPDATE guest_comment_receipts SET revision=revision+1,deleted=1,last_operation='delete',
            last_fingerprint=? WHERE comment=? AND revision=? AND deleted=0 RETURNING revision`,
        proof.fingerprint, row.seq, row.revision)
      if (!next) return { status: 409 }
      this.#sql("INSERT INTO named_comment_mutations (email, at) VALUES (?, ?)", grant.email, now)
      if (operation === "edit") {
        this.#sql("UPDATE comments SET message=? WHERE share_id=? AND seq=?", parsed.text, grant.id, row.seq)
        this.#feedback.append(row.seq, "status")
        changed = true
        return { status: 200, result: { status: "current", commentID: String(row.seq), revision: next.revision,
          createdAt: new Date(row.at).toISOString() } }
      }
      this.#sql("UPDATE comments SET message='', anchor=NULL WHERE share_id=? AND seq=?", grant.id, row.seq)
      this.#feedback.append(row.seq, "status")
      changed = true
      return { status: 200, result: { status: "deleted", commentID: String(row.seq), revision: next.revision } }
    })
    if (changed) this.#onChange?.()
    return result
  }
}
