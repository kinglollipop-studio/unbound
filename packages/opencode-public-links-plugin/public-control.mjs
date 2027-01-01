import { DurableObject, WorkerEntrypoint } from "cloudflare:workers"
import { StableAssets, stableID } from "./stable-assets.mjs"
import { parseGuestCommentWrite, preciseGuestAnchor, guestCommentProof, sameDigest } from "./guest-comment-write.mjs"

const headers = { "Cache-Control": "private, no-store" }
const reply = (status, body = {}) => Response.json(body, { status, headers })
const str = (input, pattern) => typeof input === "string" && pattern.test(input)
const artifactID = (value) => str(value, /^art_[A-Za-z0-9_-]{1,64}$/)
const uuid = (value) => str(value, /^[a-f0-9-]{36}$/)
const authority = (env) => env.LINKS.getByName("public-links")
const uploadLease = 120_000
const stoppedCleanupDelay = 5_000
const chunkRequestLimit = 768 * 1024
const manifestRequestLimit = 2560 * 1024

async function boundedJSON(request, limit) {
  if (Number(request.headers.get("Content-Length")) > limit) return result(413)
  let bytes = 0, tooLarge = false
  const stream = request.body?.pipeThrough(new TransformStream({
    transform(chunk, controller) {
      bytes += chunk.byteLength
      if (bytes <= limit) controller.enqueue(chunk)
      else {
        tooLarge = true
        controller.error(new Error("Upload request too large"))
      }
    },
  }))
  try { return result(200, await new Response(stream).json()) }
  catch { return result(tooLarge ? 413 : 400) }
}

async function commentRateKey(env, link, ip) {
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(env.OWNER_TOKEN), { name: "HMAC", hash: "SHA-256" }, false, ["sign"])
  const minute = Math.floor(Date.now() / 60_000)
  const signature = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`public-comment-rate:${link.generation}:${minute}:${ip}`))
  return Array.from(new Uint8Array(signature), (n) => n.toString(16).padStart(2, "0")).join("")
}

export async function guardedComment(env, link, input, ip) {
  return authority(env).comment(link, input, await commentRateKey(env, link, ip))
}

export async function guardedCommentWrite(env, link, input, ip) {
  return authority(env).commentWrite(link, input, await commentRateKey(env, link, ip))
}

// This entrypoint has no public route. The publisher installs it as a service binding.
export class LinkGate extends WorkerEntrypoint {
  async check(link, shell = false) { return authority(this.env).check(link, shell) }
  async comment(link, input, ip) { return guardedComment(this.env, link, input, ip) }
  async commentWrite(link, input, ip) { return guardedCommentWrite(this.env, link, input, ip) }
}

export default {
  async fetch(request, env) {
    const path = new URL(request.url).pathname
    if (!path.startsWith("/owner/")) return reply(404)
    if (typeof env.OWNER_TOKEN !== "string" || env.OWNER_TOKEN.length < 32 ||
        request.headers.get("Authorization") !== `Bearer ${env.OWNER_TOKEN}`) return reply(401)
    if (request.method === "GET" && path === "/owner/watch" && request.headers.get("Upgrade") === "websocket")
      return authority(env).fetch(request)
    if (request.method !== "POST") return reply(404)
    const limit = env.SHARE_DOMAIN && (path === "/owner/stageFileChunk" ? chunkRequestLimit
      : path === "/owner/stageFiles" ? manifestRequestLimit : 0)
    const read = limit ? await boundedJSON(request, limit) : result(200, await request.json().catch(() => undefined))
    if (read.status !== 200) return reply(read.status)
    const body = read.value
    if (!body || typeof body !== "object") return reply(400)
    const { status, value } = await authority(env).owner(path.slice(7), body)
    return reply(status, value)
  },
}

const result = (status, value = {}) => ({ status, value })
const cursor = (input) => input === undefined ? 0 : typeof input === "string" && /^(0|[1-9]\d{0,14})$/.test(input) ? +input : -1
const commentState = (value) => value === "open" || value === "done"
const commentDTO = (row, includeState) => ({
  id: String(row.seq), publicationID: row.publication, release: row.release, entry: row.entry,
  ...(row.version === null ? {} : { version: row.version }),
  author: "Guest", text: row.text, createdAt: row.created, ...(row.anchor === null ? {} : { anchor: JSON.parse(row.anchor) }),
  ...(includeState ? { state: row.state } : {}),
})
const feedbackEvent = (row) => ({
  id: String(row.seq), artifactID: row.artifact, publicationID: row.publication, release: row.release,
})
const anchorOf = (input) => {
  if (input === undefined) return undefined
  const { x, y, width, height, label } = input ?? {}
  if (![x, y].every((n) => Number.isFinite(n) && n >= 0 && n <= 1) ||
      ![width, height].every((n) => Number.isInteger(n) && n > 0 && n <= 100_000) ||
      (label !== undefined && (typeof label !== "string" || label.length > 160))) return null
  const precise = preciseGuestAnchor(input)
  if (!precise) return null
  return { x, y, width, height, ...(label?.trim() ? { label: label.trim() } : {}), ...precise }
}

export class PublicLinks extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env)
    this.sql = ctx.storage.sql
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS links (
        publication TEXT PRIMARY KEY, artifact TEXT NOT NULL, generation TEXT NOT NULL,
        state TEXT NOT NULL, release TEXT NOT NULL, version INTEGER, enabled INTEGER NOT NULL DEFAULT 0,
        reserved_at INTEGER NOT NULL, update_release TEXT, update_started INTEGER, content TEXT, entry TEXT
      );
      CREATE UNIQUE INDEX IF NOT EXISTS one_open_link ON links(artifact) WHERE state != 'stopped';
      CREATE TABLE IF NOT EXISTS comments (
        seq INTEGER PRIMARY KEY AUTOINCREMENT, publication TEXT NOT NULL, artifact TEXT NOT NULL,
        stable_key TEXT NOT NULL, created TEXT NOT NULL, release TEXT NOT NULL, version INTEGER,
        text TEXT NOT NULL, anchor TEXT, entry TEXT NOT NULL, UNIQUE(publication, stable_key)
      );
      CREATE TABLE IF NOT EXISTS guest_comment_receipts (
        comment INTEGER PRIMARY KEY, receipt_hash TEXT NOT NULL, create_fingerprint TEXT NOT NULL,
        revision INTEGER NOT NULL DEFAULT 1, deleted INTEGER NOT NULL DEFAULT 0,
        last_operation TEXT, last_fingerprint TEXT
      );
      CREATE INDEX IF NOT EXISTS artifact_comments ON comments(artifact, seq);
      CREATE TABLE IF NOT EXISTS limits (
        publication TEXT NOT NULL, bucket TEXT NOT NULL, minute INTEGER NOT NULL, total INTEGER NOT NULL,
        PRIMARY KEY(publication, bucket, minute)
      );
      CREATE INDEX IF NOT EXISTS expired_limits ON limits(minute);
      CREATE TABLE IF NOT EXISTS sealed_releases (
        publication TEXT PRIMARY KEY, generation TEXT NOT NULL, release TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS release_attempts (generation TEXT NOT NULL, release TEXT NOT NULL, PRIMARY KEY(generation, release));
      CREATE TABLE IF NOT EXISTS feed_checkpoint (slot INTEGER PRIMARY KEY, seq INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS alert_claims (seq INTEGER PRIMARY KEY);
      CREATE TABLE IF NOT EXISTS alert_throttle (bucket TEXT PRIMARY KEY, until_time INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS comment_state_events (seq INTEGER PRIMARY KEY AUTOINCREMENT, comment INTEGER NOT NULL);
    `)
    if (!this.rows("PRAGMA table_info(comments)").some(({ name }) => name === "state"))
      this.sql.exec("ALTER TABLE comments ADD COLUMN state TEXT NOT NULL DEFAULT 'open' CHECK (state IN ('open','done'))")
    if (env.SHARE_DOMAIN) this.stable = new StableAssets(this.sql, env.SHARE_DOMAIN)
  }

  rows(query, ...bindings) { return this.sql.exec(query, ...bindings).toArray() }
  first(query, ...bindings) { return this.rows(query, ...bindings)[0] }
  link({ publicationID }) { return this.first("SELECT * FROM links WHERE publication = ?", publicationID) }

  #exactComment(id, artifact, publication, release) {
    return this.first(`SELECT c.*, r.deleted FROM comments c LEFT JOIN guest_comment_receipts r ON r.comment=c.seq
      WHERE c.seq=? AND c.artifact=? AND c.publication=? AND c.release=?`, id, artifact, publication, release)
  }

  fetch() {
    const { 0: client, 1: server } = new WebSocketPair()
    if (this.ctx.getWebSockets().length >= 4) return reply(429)
    this.ctx.acceptWebSocket(server)
    server.send("changed")
    return new Response(null, { status: 101, webSocket: client })
  }

  webSocketMessage(socket) { socket.close(1008, "Read-only feed") }

  #wakeFeedback() {
    for (const socket of this.ctx.getWebSockets()) {
      try { socket.send("changed") } catch { /* reconnect replays committed feedback */ }
    }
  }

  check(link, shell = false) {
    const row = this.link(link)
    if (row?.state !== "active" || row.generation !== link.generation) return null
    if (!shell && row.release !== link.release) return null
    return { allowComments: row.enabled === 1, release: row.release, content: row.content, entry: row.entry, commentWrites: 2 }
  }

  stableResolve(role, id) {
    const link = this.stable?.active(role, id)
    return link ? (role === "shell" ? { ...link, commentWrites: 2 } : link) : null
  }

  stableAsset(release, path, head = false) {
    if (!this.stable) return null
    return this.ctx.storage.transactionSync(() => this.stable.asset(release, path, head))
  }

  async #alarmBy(time) {
    const next = await this.ctx.storage.getAlarm()
    if (next === null || next > time) await this.ctx.storage.setAlarm(time)
  }

  #closeLink(publication) {
    this.sql.exec("UPDATE links SET state = 'stopped', enabled = 0 WHERE publication = ?", publication)
    this.sql.exec("DELETE FROM sealed_releases WHERE publication=?", publication)
  }

  #stopConflict(row, { generation, expectedRelease }) {
    return row.generation !== generation ||
      (expectedRelease !== undefined && (row.state !== "active" || row.release !== expectedRelease))
  }

  #stopStable(body) {
    return this.ctx.storage.transaction(async () => {
      const row = this.link(body)
      if (!row || row.artifact !== body.artifactID) return result(404)
      if (this.#stopConflict(row, body)) return result(409)
      this.#closeLink(row.publication)
      // The gate, cleanup queue and alarm commit together. No asset deletion is on the Stop path.
      if (this.stable.enqueueStopped(row.publication, row.generation)) await this.#alarmBy(Date.now() + stoppedCleanupDelay)
      return result(200, { stopped: true })
    })
  }

  owner(op, body, now = Date.now()) {
    const { artifactID: artifact, publicationID: pub, generation, release, version, allowComments } = body
    const stable = this.stable
    if (op === "capabilities") return result(200, { managesCommentState: true, comparesStopRelease: true })
    const stop = op === "stop" || op === "stopExpectedRelease"
    if (stop && (op === "stopExpectedRelease" || body.expectedRelease !== undefined) && !uuid(body.expectedRelease))
      return result(400)
    if (op === "purgeFiles") {
      if (!stable || !artifactID(pub) || !stableID(generation) || !stableID(release)) return result(400)
      return this.ctx.storage.transactionSync(() => result(stable.purge(body, this.link(body))))
    }
    if (op === "stageFiles" || op === "stageFileChunk") {
      if (!stable || !stableID(generation) || !stableID(release) || !artifactID(pub) || !artifactID(artifact)) return result(400)
      return this.ctx.storage.transactionSync(() => {
        const row = this.link(body)
        if (!row || row.artifact !== artifact) return result(404)
        const started = row.state === "reserved" && row.release === release ? row.reserved_at
          : row.state === "active" && row.update_release === release ? row.update_started : null
        if (row.generation !== generation || started === null || started <= now - uploadLease ||
            this.first("SELECT 1 FROM sealed_releases WHERE publication=? AND generation=? AND release=?", pub, generation, release))
          return result(409)
        return result(op === "stageFiles" ? stable.stage(body) : stable.stageChunk(body))
      })
    }
    if (op === "commentExists" || op === "readVisitorComment") {
      const id = cursor(op === "commentExists" ? body.id : body.commentID)
      if (id <= 0 || !artifactID(artifact) || !artifactID(pub) || !uuid(release)) return result(400)
      const row = this.#exactComment(id, artifact, pub, release)
      if (op === "commentExists") return result(200, { exists: !!row && row.deleted !== 1 })
      if (!row) return result(200, { status: "missing" })
      if (row.deleted === 1) return result(200, { status: "deleted" })
      return result(200, { status: "current", comment: commentDTO(row, true) })
    }
    if (op === "setVisitorCommentState") {
      const id = cursor(body.commentID)
      const { expectedState, state } = body
      if (id <= 0 || !artifactID(artifact) || !artifactID(pub) || !uuid(release) ||
          !commentState(expectedState) || !commentState(state)) return result(400)
      const outcome = this.ctx.storage.transactionSync(() => {
        // A comment's original release, not the current public link, owns the state.
        const row = this.#exactComment(id, artifact, pub, release)
        if (!row || row.deleted === 1) return result(404)
        if (row.state !== expectedState) return result(409)
        if (state !== expectedState) {
          this.sql.exec("UPDATE comments SET state=? WHERE seq=?", state, id)
          this.sql.exec("INSERT INTO comment_state_events(comment) VALUES(?)", id)
        }
        return result(200, { comment: commentDTO({ ...row, state }, true) })
      })
      if (outcome.status === 200 && state !== expectedState) this.#wakeFeedback()
      return outcome
    }
    if (op === "ackCommentStateFeed") {
      const id = cursor(body.id)
      if (id <= 0) return result(400)
      return this.ctx.storage.transactionSync(() => {
        const after = this.first("SELECT seq FROM feed_checkpoint WHERE slot=2")?.seq ?? 0
        if (id <= after) return result(200, { after: String(after) })
        if (!this.first("SELECT 1 FROM comment_state_events WHERE seq=?", id)) return result(404)
        this.sql.exec("INSERT INTO feed_checkpoint(slot,seq) VALUES(2,?) ON CONFLICT(slot) DO UPDATE SET seq=excluded.seq", id)
        this.sql.exec("DELETE FROM comment_state_events WHERE seq<=?", id)
        return result(200, { after: String(id) })
      })
    }
    if (op === "ackFeed" || op === "claimAlert") {
      const id = cursor(body.id)
      if (id <= 0) return result(400)
      return this.ctx.storage.transactionSync(() => {
        const event = this.first(`SELECT c.release, r.deleted FROM comments c
          LEFT JOIN guest_comment_receipts r ON r.comment=c.seq WHERE c.seq=?`, id)
        if (!event) return result(404)
        if (op === "ackFeed") {
          this.sql.exec("INSERT INTO feed_checkpoint(slot,seq) VALUES(1,?) ON CONFLICT(slot) DO UPDATE SET seq=max(seq,excluded.seq)", id)
          return result(200, { after: String(this.first("SELECT seq FROM feed_checkpoint WHERE slot=1").seq) })
        }
        if (release !== event.release || !str(body.bucket, /^[a-f0-9]{64}$/)) return result(400)
        if (event.deleted === 1) return result(200, { claimed: false })
        if (this.first("SELECT 1 FROM alert_claims WHERE seq=?", id)) return result(200, { claimed: false })
        // A claim (including a throttled event) is never removed while the
        // comment can replay. Neither the session nor visitor content is sent.
        this.sql.exec("INSERT INTO alert_claims(seq) VALUES(?)", id)
        this.sql.exec("DELETE FROM alert_throttle WHERE until_time <= ?", now)
        if (this.first("SELECT 1 FROM alert_throttle WHERE bucket=?", body.bucket)) return result(200, { claimed: false })
        this.sql.exec("INSERT INTO alert_throttle(bucket,until_time) VALUES(?,?)", body.bucket, now + 120_000)
        return result(200, { claimed: true })
      })
    }
    if (op === "feed" || op === "list") {
      const after = op === "feed" && body.after === undefined
        ? this.first("SELECT seq FROM feed_checkpoint WHERE slot=1")?.seq ?? 0 : cursor(body.after)
      if (after < 0 || (op === "list" && !artifactID(artifact))) return result(400)
      if (op === "feed") {
        const events = this.rows("SELECT seq, artifact, publication, release FROM comments WHERE seq>? ORDER BY seq LIMIT 100", after)
          .map(feedbackEvent)
        if (body.includeCommentState !== true) return result(200, { after: String(after), events })
        const checkpoint = this.first("SELECT seq FROM feed_checkpoint WHERE slot=2")?.seq ?? 0
        const changes = this.rows(`SELECT e.seq, c.artifact, c.publication, c.release
          FROM comment_state_events e JOIN comments c ON c.seq=e.comment WHERE e.seq>? ORDER BY e.seq LIMIT 100`, checkpoint)
        return result(200, { after: String(after), events, commentStateFeed: { after: String(checkpoint), events: changes.map(feedbackEvent) } })
      }
      const page = this.rows(`SELECT c.* FROM comments c WHERE c.artifact=? AND c.seq>?
        AND NOT EXISTS (SELECT 1 FROM guest_comment_receipts r WHERE r.comment=c.seq AND r.deleted=1)
        ORDER BY c.seq LIMIT 101`, artifact, after)
      const comments = page.slice(0, 100).map((row) => commentDTO(row, body.includeCommentState === true))
      return result(200, { comments, ...(page.length > 100 ? { nextCursor: comments.at(-1).id } : {}) })
    }
    if (!artifactID(pub) || !artifactID(artifact)) return result(400)
    if (stop && stable) return this.#stopStable(body)
    if (stable && (op === "reserve" || op === "claimUpdate" || op === "activate") &&
        (!stableID(generation) || !stableID(release) || !stable.matchesHosts(body))) return result(400)
    const mutate = () => {
      const row = this.link(body)
      const sealed = row && this.first("SELECT generation,release FROM sealed_releases WHERE publication=?", pub)
      const isSealed = sealed?.generation === generation && sealed?.release === release
      if (op === "record") return row ? result(200, { artifactID: row.artifact, generation: row.generation, state: row.state, release: row.release,
        ...(sealed ? { sealedRelease: sealed.release } : {}) }) : result(404)
      if (op === "reserve") {
        if (!uuid(generation) || !uuid(release)) return result(400)
        if (row) return result(row.artifact === artifact && row.generation === generation && row.release === release && row.state === "reserved" ? 200 : 409)
        if (stable && (this.first("SELECT 1 FROM links WHERE generation=? LIMIT 1", generation) ||
            this.first("SELECT 1 FROM release_attempts WHERE release=? LIMIT 1", release))) return result(409)
        this.sql.exec(`UPDATE links SET state = 'stopped' WHERE artifact = ? AND state = 'reserved' AND reserved_at <= ?
          AND NOT EXISTS (SELECT 1 FROM sealed_releases AS s WHERE s.publication=links.publication AND s.generation=links.generation AND s.release=links.release)`,
          artifact, now - uploadLease)
        if (this.first("SELECT 1 FROM links WHERE artifact = ? AND state != 'stopped'", artifact)) return result(409)
        if (this.first("SELECT 1 FROM release_attempts WHERE generation=? AND release=?", generation, release)) return result(409)
        this.sql.exec("INSERT INTO release_attempts(generation,release) VALUES(?,?)", generation, release)
        this.sql.exec("INSERT INTO links(publication, artifact, generation, state, release, reserved_at) VALUES (?, ?, ?, 'reserved', ?, ?)",
          pub, artifact, generation, release, now)
        return result(200)
      }
      if (!row || row.artifact !== artifact) return result(404)
      if (op === "discard") {
        if (row.generation !== generation || !uuid(release)) return result(409)
        if (row.state === "active" && row.release === release) return result(200, { discarded: false })
        if (isSealed && body.onlyUnsealed === true) return result(409)
        if (row.state === "reserved" && row.release === release)
          this.sql.exec("UPDATE links SET state = 'stopped' WHERE publication = ?", pub)
        if (row.update_release === release)
          this.sql.exec("UPDATE links SET update_release = NULL, update_started = NULL WHERE publication = ?", pub)
        if (isSealed) this.sql.exec("DELETE FROM sealed_releases WHERE publication=?", pub)
        return result(200, { discarded: true, keepShell: row.state === "active" })
      }
      if (stop) {
        if (this.#stopConflict(row, body)) return result(409)
        this.#closeLink(pub)
        return result(200, { stopped: true })
      }
      if (op === "settings" && row.state === "stopped") return result(200, { state: "closed", allowComments: false })
      if (row.state === "stopped") return result(409)
      if (op === "claimUpdate") {
        if (row.state !== "active" || row.generation !== generation || row.release !== body.previousRelease || !uuid(release) ||
            row.release === release || (row.update_release && (sealed?.release === row.update_release ||
            row.update_started > now - uploadLease))) return result(409)
        if (stable && this.first("SELECT 1 FROM release_attempts WHERE release=? LIMIT 1", release)) return result(409)
        if (this.first("SELECT 1 FROM release_attempts WHERE generation=? AND release=?", generation, release)) return result(409)
        this.sql.exec("INSERT INTO release_attempts(generation,release) VALUES(?,?)", generation, release)
        this.sql.exec("UPDATE links SET update_release = ?, update_started = ? WHERE publication = ?", release, now, pub)
        return result(200)
      }
      if (op === "seal") {
        if (row.generation !== generation || !(stable ? stableID(release) : uuid(release))) return result(409)
        const reserved = row.state === "reserved" && row.release === release
        const updating = row.state === "active" && row.release === body.previousRelease && row.update_release === release
        if (!reserved && !updating) return result(409)
        if (isSealed) {
          if (!stable) return result(200)
          const manifest = stable.manifest(body)
          return result(manifest?.sealed === 1 && manifest.entry === body.entry ? 200 : 409)
        }
        if ((reserved ? row.reserved_at : row.update_started) <= now - uploadLease) return result(409)
        if (stable && !stable.seal(body)) return result(409)
        this.sql.exec("INSERT INTO sealed_releases(publication,generation,release) VALUES(?,?,?)", pub, generation, release)
        return result(200)
      }
      if (op === "activate") {
        if (row.generation !== generation || !uuid(release) || (version !== undefined && (!Number.isSafeInteger(version) || version < 0))) return result(409)
        if (stable) {
          const manifest = stable.manifest(body)
          if (manifest?.sealed !== 1 || manifest.entry !== body.entry) return result(409)
        }
        // A delayed identical activation must not clear a newer update claim.
        if (row.state === "active" && row.release === release) return result(200)
        if (!isSealed || (row.state === "reserved" ? row.release !== release
          : row.release !== body.previousRelease || row.update_release !== release)) return result(409)
        if (typeof body.content !== "string" || typeof body.entry !== "string") return result(400)
        this.sql.exec("UPDATE links SET state = 'active', release = ?, version = ?, content = ?, entry = ?, update_release = NULL, update_started = NULL WHERE publication = ?",
          release, version ?? null, body.content, body.entry, pub)
        this.sql.exec("DELETE FROM sealed_releases WHERE publication=?", pub)
        return result(200)
      }
      if (row.state !== "active") return result(409)
      if (op === "settings") return result(200, { state: "active", allowComments: row.enabled === 1, release: row.release })
      if (op === "set" && typeof allowComments === "boolean") {
        this.sql.exec("UPDATE links SET enabled = ? WHERE publication = ?", Number(allowComments), pub)
        return result(200, { allowComments })
      }
      return result(400)
    }
    // A platform alarm can exhaust its retries. The next authenticated publish
    // or update wakes queued cleanup without adding a Durable Object call.
    if (stable && (op === "reserve" || op === "claimUpdate")) return this.ctx.storage.transaction(async () => {
      if (stable.hasQueuedCleanup()) await this.#alarmBy(Date.now() + stoppedCleanupDelay)
      return mutate()
    })
    return this.ctx.storage.transactionSync(mutate)
  }

  async comment(link, input, ipKey) {
    const text = typeof input?.text === "string" ? input.text.trim() : ""
    const anchor = anchorOf(input?.anchor)
    if (!text || text.length > 2_000 || !uuid(input?.idempotencyKey) || anchor === null) return result(400)
    const encoded = anchor ? JSON.stringify(anchor) : null
    let inserted = false
    const outcome = this.ctx.storage.transactionSync(() => {
      const gate = this.check(link)
      if (!gate) return result(this.check(link, true) ? 409 : 404)
      const { publicationID: pub, release } = link
      const row = this.link(link)
      const prior = this.first("SELECT * FROM comments WHERE publication = ? AND stable_key = ?", pub, input.idempotencyKey)
      if (prior) return prior.text === text && prior.anchor === encoded && prior.release === release ? result(200) : result(409)
      if (!gate.allowComments) return result(403)
      const now = Date.now(), minute = Math.floor(now / 60_000)
      if (this.first("SELECT count(*) AS n FROM comments WHERE publication = ?", pub).n >= 1_000) return result(429)
      const buckets = [["share", 20], [ipKey, 4]]
      for (const [bucket, max] of buckets) {
        if ((this.first("SELECT total FROM limits WHERE publication = ? AND bucket = ? AND minute = ?", pub, bucket, minute)?.total ?? 0) >= max)
          return result(429)
      }
      this.sql.exec("DELETE FROM limits WHERE minute < ?", minute - 2)
      for (const [bucket] of buckets) this.sql.exec(
        "INSERT INTO limits(publication,bucket,minute,total) VALUES(?,?,?,1) ON CONFLICT DO UPDATE SET total=total+1", pub, bucket, minute,
      )
      this.sql.exec("INSERT INTO comments(publication, artifact, stable_key, created, release, version, text, anchor, entry) VALUES (?,?,?,?,?,?,?,?,?)",
        pub, row.artifact, input.idempotencyKey, new Date(now).toISOString(), release, row.version, text, encoded, row.entry)
      inserted = true
      return result(200)
    })
    if (inserted) {
      this.#wakeFeedback()
      if (this.stable) await this.ctx.storage.transaction(() => this.#alarmBy(Date.now() + 180_000))
      else if (await this.ctx.storage.getAlarm() === null) await this.ctx.storage.setAlarm(Date.now() + 180_000)
    }
    return outcome
  }

  async commentWrite(link, input, ipKey) {
    const parsed = parseGuestCommentWrite(input, { anchorOf })
    if (!parsed) return result(400)
    const { receiptHash, fingerprint } = await guestCommentProof(parsed)
    let changed = false
    const outcome = this.ctx.storage.transactionSync(() => {
      const creating = parsed.operation === "create"
      const gateLink = creating ? { ...link, release: parsed.release } : link
      const gate = creating ? this.check(gateLink) : this.check(gateLink, true)
      if (!gate) return result(creating && this.check(gateLink, true) ? 409 : 404)
      if (!gate.allowComments) return result(403)
      const row = this.link(gateLink)
      const pub = gateLink.publicationID
      const artifact = row.artifact
      const now = Date.now(), minute = Math.floor(now / 60_000)
      const creationBuckets = [["share", 20], [ipKey, 4]]
      const mutationBuckets = [["mutation:share", 20], ["mutation:" + ipKey, 4]]
      const charge = (buckets) => {
        for (const [bucket, max] of buckets) {
          if ((this.first("SELECT total FROM limits WHERE publication = ? AND bucket = ? AND minute = ?", pub, bucket, minute)?.total ?? 0) >= max)
            return false
        }
        this.sql.exec("DELETE FROM limits WHERE minute < ?", minute - 2)
        for (const [bucket] of buckets) this.sql.exec(
          "INSERT INTO limits(publication,bucket,minute,total) VALUES(?,?,?,1) ON CONFLICT DO UPDATE SET total=total+1", pub, bucket, minute,
        )
        return true
      }
      if (parsed.operation === "create") {
        const prior = this.first("SELECT * FROM comments WHERE publication = ? AND stable_key = ?", pub, parsed.operationID)
        if (prior) {
          const receipt = this.first("SELECT * FROM guest_comment_receipts WHERE comment = ?", prior.seq)
          if (!receipt || !sameDigest(receipt.receipt_hash, receiptHash)) return result(404)
          if (receipt.create_fingerprint !== fingerprint) return result(409)
          if (receipt.deleted === 1)
            return result(200, { status: "deleted", commentID: String(prior.seq), revision: receipt.revision })
          return result(200, { status: "current", commentID: String(prior.seq), revision: receipt.revision, createdAt: prior.created })
        }
        if (this.first("SELECT count(*) AS n FROM comments WHERE publication = ?", pub).n >= 1_000) return result(429)
        if (!charge(creationBuckets)) return result(429)
        const encoded = parsed.anchor ? JSON.stringify(parsed.anchor) : null
        const created = new Date(now).toISOString()
        const inserted = this.first(`INSERT INTO comments(publication, artifact, stable_key, created, release, version, text, anchor, entry)
          VALUES (?,?,?,?,?,?,?,?,?) RETURNING seq`,
          pub, artifact, parsed.operationID, created, gateLink.release, row.version, parsed.text, encoded, row.entry)
        this.sql.exec("INSERT INTO guest_comment_receipts(comment, receipt_hash, create_fingerprint, revision, deleted) VALUES(?,?,?,1,0)",
          inserted.seq, receiptHash, fingerprint)
        changed = true
        return result(200, { status: "current", commentID: String(inserted.seq), revision: 1, createdAt: created })
      }
      const id = Number(parsed.commentID)
      const record = this.first(`SELECT c.*, r.receipt_hash, r.create_fingerprint, r.revision, r.deleted, r.last_operation, r.last_fingerprint
        FROM comments c LEFT JOIN guest_comment_receipts r ON r.comment = c.seq
        WHERE c.seq = ? AND c.artifact = ? AND c.publication = ?`, id, artifact, pub)
      if (!record || !record.receipt_hash || !sameDigest(record.receipt_hash, receiptHash)) return result(404)
      if (parsed.operation === "edit") {
        if (record.deleted === 1) return result(404)
        if (record.last_operation === "edit" && record.last_fingerprint === fingerprint)
          return result(200, { status: "current", commentID: String(record.seq), revision: record.revision, createdAt: record.created })
        if (record.revision !== parsed.expectedRevision) return result(409)
        if (!charge(mutationBuckets)) return result(429)
        this.sql.exec("UPDATE comments SET text = ? WHERE seq = ?", parsed.text, id)
        this.sql.exec("UPDATE guest_comment_receipts SET revision = ?, last_operation = 'edit', last_fingerprint = ? WHERE comment = ?",
          record.revision + 1, fingerprint, id)
        this.sql.exec("INSERT INTO comment_state_events(comment) VALUES(?)", id)
        changed = true
        return result(200, { status: "current", commentID: String(record.seq), revision: record.revision + 1, createdAt: record.created })
      }
      if (record.deleted === 1) {
        if (record.last_operation === "delete" && record.revision === parsed.expectedRevision + 1)
          return result(200, { status: "deleted", commentID: String(record.seq), revision: record.revision })
        return result(404)
      }
      if (record.revision !== parsed.expectedRevision) return result(409, { revision: record.revision })
      if (!charge(mutationBuckets)) return result(429)
      this.sql.exec("UPDATE comments SET text = '', anchor = NULL WHERE seq = ?", id)
      this.sql.exec("UPDATE guest_comment_receipts SET revision = ?, deleted = 1, last_operation = 'delete', last_fingerprint = ? WHERE comment = ?",
        record.revision + 1, fingerprint, id)
      this.sql.exec("INSERT INTO comment_state_events(comment) VALUES(?)", id)
      changed = true
      return result(200, { status: "deleted", commentID: String(record.seq), revision: record.revision + 1 })
    })
    if (changed) {
      this.#wakeFeedback()
      if (this.stable) await this.ctx.storage.transaction(() => this.#alarmBy(Date.now() + 180_000))
      else if (await this.ctx.storage.getAlarm() === null) await this.ctx.storage.setAlarm(Date.now() + 180_000)
    }
    return outcome
  }

  async alarm() {
    if (this.stable) return this.ctx.storage.transaction(async () => {
      const more = this.stable.cleanBatch()
      this.sql.exec("DELETE FROM limits WHERE minute < ?", Math.floor(Date.now() / 60_000) - 2)
      if (more) await this.#alarmBy(Date.now() + 1_000)
      else if (this.first("SELECT 1 FROM limits LIMIT 1")) await this.#alarmBy(Date.now() + 180_000)
    })
    this.sql.exec("DELETE FROM limits WHERE minute < ?", Math.floor(Date.now() / 60_000) - 2)
    if (this.first("SELECT 1 FROM limits LIMIT 1")) await this.ctx.storage.setAlarm(Date.now() + 180_000)
  }
}
