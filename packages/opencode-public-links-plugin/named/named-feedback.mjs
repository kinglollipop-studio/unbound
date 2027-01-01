import { createHash, randomBytes } from "node:crypto"
import { ARTIFACT_ID, inLocation, verifiedFeedbackAlert, verifiedFeedbackDestination, verifiedMainChat, visitorAlertMarker,
  visitorAlertReceipts } from "../public-owner.mjs"
import { NamedSharingProblem } from "./producer.mjs"
import { namedAuthority } from "./owner-connection.mjs"

// Shared by every folder that loads this installed package, and by no other version: a save on a
// running server must not hand a new version to the old one, whose timers keep running old code.
const active = globalThis[Symbol.for("unbound.named-links.feedback " + new URL(".", import.meta.url).href)] ??= new Map()
const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/
const alias = /^[a-f0-9]{64}$/
const cursor = /^(0|[1-9]\d{0,15})$/
const sessionToken = /^ses_[A-Za-z0-9_-]{1,128}$/
const hash = (value) => createHash("sha256").update(value).digest("hex")
const aliasFor = (authorityID, artifactID) => hash(JSON.stringify([authorityID, artifactID]))
const matches = (pattern, value) => typeof value === "string" && pattern.test(value)
const sequence = (value) => matches(cursor, value) && Number.isSafeInteger(+value)
const nativeSource = (record, id, scope) => inLocation(record, id, scope, "local", "local") &&
  record.location.workspaceID == null
const entryName = (value) => typeof value === "string" && value.length <= 1024 && /\.(?:html|htm)$/i.test(value) &&
  !/[\\%?#\x00-\x1f\x7f]/.test(value) && !value.split("/").some(part => ["", ".", ".."].includes(part))
const systemClock = { now: Date.now, set: setTimeout, clear: clearTimeout }

function orderedPage(page) {
  const { after, events } = page ?? {}
  if (!sequence(after) || !Array.isArray(events) || events.length > 100)
    throw new Error("Invalid private feedback batch")
  let previous = after
  const rows = events.map(({ id, shareID, release, generation, kind, commentID }) => {
    if (!sequence(id) || +id <= +previous || !matches(alias, shareID) || !matches(uuid, release) ||
        !matches(uuid, generation) || !["created", "status"].includes(kind) || !sequence(commentID) || commentID === "0")
      throw new Error("Invalid private feedback order")
    previous = id
    return { id, shareID, release, generation, kind, commentID }
  })
  return { after, rows }
}

function lane(clock, live, run) {
  let timer, due, running = false
  function arm() {
    if (running || due === undefined || !live()) return
    clock.clear(timer)
    timer = clock.set(async () => {
      if (!live()) return
      due = undefined
      running = true
      try { await run() } finally { running = false; arm() }
    }, Math.max(0, due - clock.now()))
    timer?.unref?.()
  }
  return {
    schedule(delay) {
      if (!live()) return
      due = Math.min(due ?? Infinity, clock.now() + delay)
      arm()
    },
    dispose() { clock.clear(timer); due = undefined },
  }
}

function feedbackGroup(authorityID, storage, clock) {
  const peers = new Map()
  const prefix = `named:feedback:${authorityID}:`
  const queue = prefix + "inbox:"
  const checkpoint = prefix + "staged"
  const receiptPrefix = (shareKey, release) => `${prefix}receipt:${shareKey}:${release}:`
  const alerts = visitorAlertReceipts(storage, prefix + "alert:", clock.now)
  const marked = new Set()
  let socket, socketReady = false, reconnect, retry = 2_000, queueAfter, scanPending = false
  const live = () => active.get(authorityID) === group && peers.size > 0
  const primary = () => peers.values().next().value
  const receiver = lane(clock, live, async () => {
    if (!socketReady) return
    try { await receive() } catch { receiver.schedule(10_000) }
  })
  const deliveries = lane(clock, live, async () => {
    try { await deliver() } catch { deliveries.schedule(10_000) }
  })

  function connect() {
    if (!live() || socket || reconnect !== undefined) return
    let current
    try { current = primary().transport.watch() } catch { return retryConnection() }
    socket = current
    const wake = () => {
      if (live() && socket === current && socketReady) receiver.schedule(200)
    }
    const opened = () => {
      if (!live() || socket !== current) return
      retry = 2_000
      socketReady = true
      wake()
    }
    const ended = () => {
      if (socket !== current) return
      socket = undefined
      socketReady = false
      try { current.close() } catch {}
      retryConnection()
    }
    current.addEventListener("open", opened)
    current.addEventListener("message", (event) => { if (event.data === "changed") wake() })
    current.addEventListener("close", ended)
    current.addEventListener("error", ended)
  }

  function retryConnection() {
    if (!live() || reconnect !== undefined) return
    reconnect = clock.set(() => { reconnect = undefined; connect() }, retry)
    reconnect?.unref?.()
    retry = Math.min(retry * 2, 120_000)
  }

  async function receive() {
    const { transport } = primary()
    const { after, rows } = orderedPage(await transport.feed())
    let staged = await storage.get(checkpoint) ?? "0"
    if (!sequence(staged)) throw new Error("Invalid private feedback checkpoint")
    try {
      for (const row of rows) {
        if (!live()) return
        if (+row.id <= +staged) continue
        const key = queue + row.id.padStart(16, "0")
        if (!await storage.get(key)) await storage.set(key, { ...row, queuedAt: clock.now() })
        // Store before ack. A lost remote response cannot re-enqueue delivered rows.
        await storage.set(checkpoint, row.id)
        staged = row.id
      }
      if (rows.length && live()) await transport.ack(rows.at(-1).id)
    } finally {
      if (+staged > +after) deliveries.schedule(0)
    }
    if (rows.length === 100) receiver.schedule(100)
  }

  async function deliver() {
    const page = await storage.scan({ prefix: queue, after: queueAfter, limit: 30 })
    const through = await storage.get(checkpoint) ?? "0"
    if (!sequence(through)) throw new Error("Invalid private feedback checkpoint")
    queueAfter = page.next
    for (const { key, value } of page.entries) {
      if (!live()) return
      // The inbox write and checkpoint are separate native storage calls.
      // Never deliver a row a restarted runtime might still have to stage.
      if (+value.id > +through) continue
      try {
        const destination = clock.now() - value.queuedAt > 7 * 86_400_000 ? undefined : await resolve(value)
        if (destination) {
          const { peer, artifactID, sessionID, sourceSessionID, comment } = destination
          const stillHere = () => live() && peers.get(peer.scope) === peer
          if (!stillHere()) { scanPending = true; continue }
          if (!value.hinted) {
            await peer.emit({ artifactID })
            await storage.set(key, { ...value, hinted: true })
          }
          if (!stillHere()) { scanPending = true; continue }
          // Status changes invalidate the inbox only. A created event has a
          // durable claim, so an uncertain push can never cause a second send.
          if (value.kind === "created" && sessionID && !comment.deleted) {
            const key = prefix + "bucket:" + hash(JSON.stringify([peer.scope, sessionID]))
            let bucket = await storage.get(key)
            if (!matches(alias, bucket)) {
              bucket = randomBytes(32).toString("hex")
              await storage.set(key, bucket)
            }
            const { id, release } = value
            if (stillHere() && await peer.transport.claim({ id, release, bucket }) === true && stillHere()) {
              const source = await peer.native(artifactID, peer.scope)
              if (nativeSource(source, artifactID, peer.scope)) {
                const copy = await verifiedFeedbackAlert(peer.ctx, peer.native, sourceSessionID, sessionID,
                  { artifactTitle: source.data.info.title, author: comment.email, text: comment.message })
                if (copy && stillHere()) {
                  const pushID = `unbound.named-links:${authorityID}:${id}`
                  // The alert is already claimed, so it goes out unmarked when its receipt can't be saved.
                  const kept = await alerts.keep({ pushID, sessionID, sourceSessionID, scope: peer.scope, artifactID,
                    release, generation: value.generation, commentID: value.commentID }).then(() => true, () => false)
                  await peer.marking
                  // A claim prevents double sends, not a deletion racing this delivery.
                  const latest = await peer.transport.read(value.shareID, value.commentID, { generation: value.generation, release })
                  if (stillHere() && !latest?.deleted && latest?.id === comment.id && latest.release === release &&
                      latest.generation === value.generation && latest.entry === comment.entry && latest.publishVersion === comment.publishVersion) {
                    if (kept) marked.add(pushID)
                    try { await peer.ctx.experimental.push.send({ id: pushID, sessionID, ...copy }) }
                    finally { marked.delete(pushID) }
                  }
                }
              }
            }
          }
        }
        if (live()) await storage.remove(key)
      } catch { scanPending = true }
    }
    if (queueAfter) deliveries.schedule(100)
    else if (scanPending) { scanPending = false; deliveries.schedule(10_000) }
  }

  async function resolve({ shareID: shareKey, release, generation, commentID, kind }) {
    const { entries } = await storage.scan({ prefix: receiptPrefix(shareKey, release), limit: 2 })
    if (entries.length !== 1) return
    const { key, value: saved } = entries[0]
    if (saved?.authorityID !== authorityID || typeof saved.scope !== "string" ||
        key !== receiptPrefix(shareKey, release) + hash(saved.scope) ||
        !matches(ARTIFACT_ID, saved.artifactID) || aliasFor(authorityID, saved.artifactID) !== shareKey ||
        saved.shareKey !== shareKey || saved.release !== release || !entryName(saved.entry)) return
    const peer = peers.get(saved.scope)
    if (!peer) throw new Error("Private feedback project is not loaded")
    if (saved.generation !== undefined && saved.generation !== generation) return
    const comment = await peer.transport.read(shareKey, commentID, { includePreview: kind === "created", release, generation })
    // A confirmed tombstone can still invalidate the owner's inbox. It has no content or push destination.
    if (!comment?.deleted && (comment?.id !== commentID || comment.release !== release || comment.generation !== generation ||
        comment.entry !== saved.entry || comment.publishVersion !== saved.sourceVersion)) return
    if (!comment.deleted && saved.generation === undefined) await storage.set(key, { ...saved, generation })
    if (!nativeSource(await peer.native(saved.artifactID, saved.scope), saved.artifactID, saved.scope)) return
    if (comment.deleted) return { peer, artifactID: saved.artifactID, comment }
    const main = await verifiedFeedbackDestination(peer.ctx, peer.native, saved.sourceSessionID, saved.mainSessionID)
    if (main) return { peer, artifactID: saved.artifactID, comment, ...main }
  }

  const group = { peers, receiptPrefix, alerts, marked,
    start() { connect(); deliveries.schedule(0) },
    dispose() {
      receiver.dispose()
      deliveries.dispose()
      clock.clear(reconnect)
      const current = socket
      socket = undefined
      try { current?.close() } catch {}
    },
  }
  return group
}

export function installNamedFeedback(ctx, { authorityID, transport, native, emit, clock = systemClock }) {
  const scope = ctx.location?.directory
  if (typeof scope !== "string" || !scope.startsWith("/") || ctx.location.workspaceID != null ||
      !matches(uuid, authorityID)) throw new Error("Named feedback needs a verified native project location")
  const storage = ctx.storage
  let group = active.get(authorityID)
  if (!group) {
    group = feedbackGroup(authorityID, storage, clock)
    active.set(authorityID, group)
  }
  const peer = { ctx, scope, transport, native, emit }
  // Without the marker an alert still arrives, and its tap opens the chat as before.
  peer.marking = visitorAlertMarker(ctx, "unbound.named-links.visitor.v1", group.marked).catch(() => {})
  group.peers.set(scope, peer)
  const current = () => active.get(authorityID) === group && group.peers.get(scope) === peer
  group.start()

  const scopedReceipt = async ({ artifactID, shareKey, release, entry }) => {
    if (!current() || !matches(ARTIFACT_ID, artifactID) || shareKey !== aliasFor(authorityID, artifactID) ||
        !matches(uuid, release) || !entryName(entry)) return
    const prefix = group.receiptPrefix(shareKey, release)
    const key = prefix + hash(scope)
    const { entries } = await storage.scan({ prefix, limit: 2 })
    if (!current() || entries.length !== 1 || entries[0].key !== key) return
    const { value } = entries[0]
    if (value?.scope === scope && value.authorityID === authorityID && value.artifactID === artifactID &&
        value.shareKey === shareKey && value.release === release && value.entry === entry) return { key, value }
  }

  return {
    async recordRelease({ artifactID, shareKey, release, entry, sourceSessionID, sourceVersion, sourceUpdatedAt, sourceDigest }) {
      const unverified = () => new NamedSharingProblem("Unbound couldn’t verify the chat that owns this artifact version.")
      if (!current() || !matches(ARTIFACT_ID, artifactID) || shareKey !== aliasFor(authorityID, artifactID) ||
          !matches(uuid, release) || !entryName(entry) || !matches(sessionToken, sourceSessionID) ||
          (sourceVersion !== undefined && (!Number.isSafeInteger(sourceVersion) || sourceVersion < 1)) ||
          (sourceUpdatedAt !== undefined && (!Number.isSafeInteger(sourceUpdatedAt) || sourceUpdatedAt < 0)) ||
          (sourceDigest !== undefined && (!matches(alias, sourceDigest) || sourceUpdatedAt === undefined))) throw unverified()
      const source = await native(artifactID, scope)
      if (!nativeSource(source, artifactID, scope) || source.data.info.entry !== entry ||
          source.data.info.sessionID !== sourceSessionID ||
          (sourceUpdatedAt !== undefined && source.data.info.time?.updated !== sourceUpdatedAt)) throw unverified()
      if (sourceVersion !== undefined) {
        const revision = await native.revision?.(scope, artifactID, sourceVersion)
        if (!revision?.found || revision.artifactID !== artifactID || revision.revision !== sourceVersion ||
            revision.meta?.entry !== entry || !Number.isSafeInteger(source.data.info.time?.updated) ||
            revision.meta.serverUpdatedTime !== source.data.info.time.updated) throw unverified()
      }
      const { sessionID: mainSessionID } = await verifiedMainChat(ctx, sourceSessionID, native.project) ?? {}
      if (!mainSessionID || !current()) throw unverified()
      const prefix = group.receiptPrefix(shareKey, release)
      const key = prefix + hash(scope)
      const { entries } = await storage.scan({ prefix, limit: 2 })
      if (!current()) throw unverified()
      const saved = { authorityID, scope, artifactID, shareKey, release, entry, sourceSessionID, mainSessionID,
        ...(sourceVersion === undefined ? {} : { sourceVersion }),
        ...(sourceDigest === undefined ? {} : { sourceUpdatedAt, sourceDigest }) }
      if (entries.length) {
        const previous = entries[0]
        if (entries.length !== 1 || previous.key !== key ||
            Object.keys(saved).some(field => previous.value?.[field] !== saved[field]) ||
            previous.value.sourceVersion !== sourceVersion || previous.value.sourceDigest !== sourceDigest) throw unverified()
        return
      }
      await storage.set(key, saved)
    },
    async confirmRelease({ artifactID, shareKey, release, entry, generation, publishVersion, stopped }) {
      const saved = await scopedReceipt({ artifactID, shareKey, release, entry })
      if (!saved || stopped === true || !matches(uuid, generation) || publishVersion !== saved.value.sourceVersion ||
          (saved.value.generation !== undefined && saved.value.generation !== generation)) return false
      if (saved.value.generation === undefined) await storage.set(saved.key, { ...saved.value, generation })
      return true
    },
    // What a tapped alert refers to. The artifact itself may be gone by now.
    async alertDestination(input) {
      const saved = await group.alerts.read(input)
      if (!saved || !current() ||
          !await verifiedFeedbackDestination(ctx, native, saved.sourceSessionID, saved.sessionID)) return
      const { scope: directory, artifactID, sourceSessionID, release, generation, commentID } = saved
      return { directory, artifactID, sourceSessionID, release, generation, commentID }
    },
    async receiptFor(input) {
      const saved = (await scopedReceipt(input))?.value
      if (!matches(uuid, saved?.generation) ||
          !nativeSource(await native(saved.artifactID, saved.scope), saved.artifactID, saved.scope)) return
      const destination = await verifiedFeedbackDestination(ctx, native, saved.sourceSessionID, saved.mainSessionID)
      if (!destination || !current()) return
      return { ...destination, generation: saved.generation,
        ...(saved.sourceVersion === undefined ? {} : { sourceVersion: saved.sourceVersion }) }
    },
    async sourceForRelease(input) {
      const saved = (await scopedReceipt(input))?.value
      if (!matches(uuid, saved?.generation) || saved.generation !== input.generation ||
          saved.sourceVersion !== input.publishVersion || !matches(alias, saved.sourceDigest) ||
          !Number.isSafeInteger(saved.sourceUpdatedAt) || saved.sourceUpdatedAt < 0) return
      return { sourceUpdatedAt: saved.sourceUpdatedAt, sourceDigest: saved.sourceDigest,
        ...(saved.sourceVersion === undefined ? {} : { sourceVersion: saved.sourceVersion }) }
    },
    dispose() {
      if (!current()) return
      group.peers.delete(scope)
      if (group.peers.size) return
      active.delete(authorityID)
      group.dispose()
    },
  }
}
const namedOrigin = (value) => {
  const url = typeof value === "string" && URL.parse(value)
  return url && url.protocol === "https:" && url.origin === value ? value : undefined
}
const unavailable = () => new Error("Unbound couldn’t verify the private feedback service.")

export function namedFeedbackTransport(config, {
  send = fetch, connect = (url, options) => new WebSocket(url, options),
} = {}) {
  const owner = namedOrigin(config?.ownerOrigin), visitor = namedOrigin(config?.visitorOrigin)
  if (!owner || !visitor || owner === visitor || !matches(/^[A-Za-z0-9_-]{43,128}$/, config.ownerToken)) throw unavailable()
  const auth = "Bearer " + config.ownerToken
  const call = async (path, payload) => {
    try {
      const headers = { Authorization: auth }
      if (payload) headers["Content-Type"] = "application/json"
      const response = await send(new URL(path, owner), { headers, redirect: "error",
        method: payload ? "POST" : "GET", signal: AbortSignal.timeout(10_000),
        ...(payload ? { body: JSON.stringify(payload) } : {}) })
      if (!response.ok || response.redirected || !response.body) throw unavailable()
      let size = 0
      const chunks = []
      for await (const bytes of response.body) {
        size += bytes.length
        if (size > 128 * 1024) throw unavailable()
        chunks.push(bytes)
      }
      return JSON.parse(Buffer.concat(chunks).toString("utf8"))
    } catch { throw unavailable() }
  }
  return {
    watch() {
      const url = new URL("/feedback/watch", owner)
      url.protocol = "wss:"
      try { return connect(url, { headers: { Authorization: auth } }) } catch { throw unavailable() }
    },
    feed: () => call("/feedback/feed"),
    async ack(id) {
      if (!sequence(id) || id === "0") throw unavailable()
      const result = await call("/feedback/ack", { id })
      if (!sequence(result?.after) || +result.after < +id) throw unavailable()
    },
    async claim({ id, release, bucket }) {
      if (!sequence(id) || id === "0" || !matches(uuid, release) || !matches(alias, bucket)) throw unavailable()
      const result = await call("/feedback/claim", { id, release, bucket })
      if (typeof result?.claimed !== "boolean") throw unavailable()
      return result.claimed
    },
    async read(shareID, commentID, { includePreview = false, release, generation } = {}) {
      if (!matches(alias, shareID) || !sequence(commentID) || commentID === "0") throw unavailable()
      let comment
      try {
        comment = (await call("/shares/" + shareID + "/comments/" + commentID)).comment
      } catch (error) {
        // Ordinary reads hide deleted rows. Only an exact, positive answer can settle a missing read.
        if (matches(uuid, generation) && matches(uuid, release)) {
          const exact = await namedAuthority(config, send)("readVisitorComment", shareID,
            { id: commentID, publicationID: generation, release }).catch(() => undefined)
          if (exact?.status === "deleted") return { deleted: true }
        }
        throw error
      }
      if (comment?.id !== commentID || !matches(uuid, comment.release) || !matches(uuid, comment.generation) ||
          !entryName(comment.entry) || (comment.publishVersion !== undefined &&
            (!Number.isSafeInteger(comment.publishVersion) || comment.publishVersion < 1))) throw unavailable()
      return { id: commentID, release: comment.release, generation: comment.generation, entry: comment.entry,
        ...(comment.publishVersion === undefined ? {} : { publishVersion: comment.publishVersion }),
        ...(includePreview ? { email: comment.email, message: comment.message } : {}) }
    },
  }
}
