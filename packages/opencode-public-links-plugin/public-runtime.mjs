import { createHash } from "node:crypto"
import { feedbackAlertCopy, inLocation, ownerMethods, ownerRPC, verifiedFeedbackDestination, verifiedMainChat,
  visitorAlertMarker, visitorAlertReceipts } from "./public-owner.mjs"
import { linkKey, pendingKey, reconcilePublicLink, releaseReceiptKey } from "./guarded-publisher.mjs"
import { releaseEntry, reviewedPublish } from "./publish-intent.mjs"
import { deliverQueuedFeedback, storeOrderedFeedback } from "./public-feedback.mjs"

// Shared by every folder that loads this installed package, and by no other version: a save on a
// running server must not hand a new version to the old one, whose timers keep running old code.
const active = globalThis[Symbol.for("unbound.public-links.feeds " + new URL(".", import.meta.url).href)] ??= new Map()

const systemClock = { now: Date.now, set: setTimeout, clear: clearTimeout }
const distinctJournals = (entries) => new Map(entries.map(({ key, value }) => [value?.journalPrefix ?? key, value])).values()

async function readComment(authority, { artifactID, publicationID, release, commentID }, timeout, legacyList) {
  if (typeof commentID !== "string" || !/^[1-9]\d{0,14}$/.test(commentID)) return
  const exact = (row) => row?.id === commentID && row.publicationID === publicationID && row.release === release
  const signal = AbortSignal.timeout(timeout)
  try {
    const answer = await authority("readVisitorComment", { artifactID, publicationID, release, commentID }, signal)
    if (answer?.status === "current" && !Object.hasOwn(answer, "problem") && exact(answer.comment))
      return { status: "current", comment: answer.comment }
    if (answer?.status === "deleted" && !Object.hasOwn(answer, "comment") && !Object.hasOwn(answer, "problem"))
      return { status: "deleted", comment: null }
  } catch (error) {
    // Only the alert summary may look up a current preview on older authorities.
    // The exact read used before quoting must report a failed verification.
    if (!legacyList || ![400, 404, 409].includes(error?.status)) return
    const page = await authority("list", { artifactID, after: String(Number(commentID) - 1), ...legacyList }, signal)
      .catch(() => undefined)
    const row = page?.comments?.[0]
    if (exact(row)) return { status: "current", comment: row }
  }
}

function lane(clock, installed, job) {
  let timer, due, running = false
  const arm = () => {
    if (running || due === undefined || !installed()) return
    clock.clear(timer)
    timer = clock.set(run, Math.max(0, due - clock.now()))
    timer?.unref?.()
  }
  function schedule(delay) {
    if (!installed()) return
    due = Math.min(due ?? Infinity, clock.now() + delay)
    arm()
  }
  async function run() {
    if (running || !installed()) return
    running = true
    due = undefined
    try {
      const next = await job()
      if (next !== undefined) schedule(next)
    } catch {
      schedule(10_000)
    } finally {
      running = false
      arm()
    }
  }
  return { schedule, cancel: () => { clock.clear(timer); due = undefined } }
}

export async function installPublicOwner(ctx, { authority, native, identity, clock = systemClock, feedbackWait }) {
  const scope = ctx.location?.directory
  if (!scope || ctx.location.workspaceID) throw new Error("Public links needs a native project location")
  const namespace = `public:${identity}:`
  const storage = ctx.storage
  const pending = namespace + pendingKey, queue = namespace + "inbox:", stateQueue = namespace + "state-inbox:"
  const review = reviewedPublish({ native, storage, scope, authority, namespace,
    channel: (id) => verifiedMainChat(ctx, id, native.project), revision: (id, version) => native.revision(scope, id, version),
    publishedReceipt: (release) => storage.get(releaseReceiptKey(namespace, release)),
  })
  let group = active.get(identity)
  if (!group) {
    group = { scopes: new Map(), retry: 2_000, marked: new Set() }
    active.set(identity, group)
  }
  const same = { storage, authority, native }
  const reconcile = async (id) => {
    const page = await storage.scan({ prefix: pending + id + ":", limit: 20 })
    for (const value of distinctJournals(page.entries))
      if (value?.scope === scope) await reconcilePublicLink(same, value, clock.now)
  }
  const confirm = async (input, release, generation) => {
    const receipt = await storage.get(releaseReceiptKey(namespace, release))
    const guard = receipt?.guard
    if (guard?.artifactID !== input.artifactID || guard.publicationID !== input.publicationID) return false
    const artifact = await native(input.publicationID, scope)
    if (!inLocation(artifact, input.publicationID, scope, "cloudflare", "public") ||
        artifact.data.info.entry !== releaseEntry(guard.proof, guard.entry)) return false
    const source = receipt.sourceWitness
    if (source?.scope !== scope || guard.release !== release || typeof generation !== "string" || guard.generation !== generation ||
        !Number.isSafeInteger(source.sourceUpdatedAt) || source.sourceUpdatedAt < 0 ||
        typeof source.sourceDigest !== "string" || !/^[a-f0-9]{64}$/.test(source.sourceDigest)) return true
    // Read back after checking the native entry. A release can be replaced or
    // stopped while local receipt and publication checks are in flight.
    const current = await authority("record", input).catch(() => undefined)
    if (current?.state !== "active" || current.artifactID !== input.artifactID ||
        current.generation !== generation || current.release !== release) return true
    const { sourceUpdatedAt, sourceDigest, sourceVersion } = source
    return { witness: { sourceUpdatedAt, sourceDigest,
      ...(sourceVersion === guard.version && Number.isSafeInteger(sourceVersion) && sourceVersion >= 1 ? { sourceVersion } : {}) } }
  }
  const releaseAtScope = async ({ artifactID, publicationID, release }) => {
    if (!/^[a-f0-9-]{36}$/.test(release)) return
    const saved = await storage.get(linkKey(namespace, release))
    if (saved?.scope === scope && saved.artifactID === artifactID && saved.publicationID === publicationID) return saved
  }
  // Legacy receipts can pin a verified root without recording its original
  // author. Never invent a root; use the current native author only if its
  // actual chain still reaches that same previously confirmed root.
  const receiptAuthor = (saved, source) =>
    Object.hasOwn(saved, "sourceSessionID") ? saved.sourceSessionID : source?.data?.info?.sessionID
  const destination = async ({ artifactID, publicationID, release, commentID }, source) => {
    if (!/^[1-9]\d{0,14}$/.test(commentID)) return {}
    const saved = await releaseAtScope({ artifactID, publicationID, release })
    if (!saved?.owner) return {}
    try {
      if (!(await authority("commentExists", { artifactID, publicationID, release, id: commentID })).exists) return {}
      return await verifiedFeedbackDestination(ctx, native, receiptAuthor(saved, source), saved.owner) ?? {}
    } catch { return {} } // never guess a destination, even if native or the feed is unavailable
  }
  const alerts = visitorAlertReceipts(storage, namespace + "alert:", clock.now)
  const alert = async (input) => {
    try {
      const saved = await alerts.read(input)
      if (!saved || !await verifiedFeedbackDestination(ctx, native, saved.sourceSessionID, saved.sessionID)) return {}
      const { pushID, sessionID, sourceSessionID, artifactID, publicationID, release, commentID } = saved
      // Visitor text is never stored here. Read the exact comment again.
      const found = await readComment(authority, { artifactID, publicationID, release, commentID }, 5_000, {})
      const opened = { pushID, sessionID, artifactID, directory: saved.scope, sourceSessionID }
      if (found?.status === "deleted") return { ...opened, commentDeleted: true, comment: null, problem: null }
      if (!found?.comment) return opened
      // Alert taps still get the old preview shape; review state belongs to the exact read.
      const { state, ...comment } = found.comment
      return { ...opened, comment }
    } catch { return {} } // an unverified chat is never named
  }
  const rpc = await ctx.rpc.register(ownerRPC, ownerMethods({
    authority, native, scope, reconcile, confirm, destination, ownsCommentRelease: releaseAtScope, alert, prepare: review.prepare,
    readComment: (input) => readComment(authority, input, 5_000),
  }))
  await visitorAlertMarker(ctx, "unbound.public-links.visitor.v1", group.marked)
  const peer = { ctx, rpc, same }
  group.scopes.set(scope, peer)
  const installed = () => group.scopes.size > 0 && active.get(identity) === group

  function open() {
    if (!installed() || group.socket || group.reconnect) return
    let socket
    try { socket = group.scopes.values().next().value.same.authority.watch() } catch { return retry() }
    group.socket = socket
    const wake = () => group.replay.schedule(200)
    socket.addEventListener("open", () => { group.retry = 2_000; wake() })
    socket.addEventListener("message", wake)
    const ended = () => {
      if (group.socket !== socket) return
      group.socket = undefined
      try { socket.close() } catch {}
      retry()
    }
    socket.addEventListener("close", ended)
    socket.addEventListener("error", ended)
  }

  function retry() {
    if (!installed() || group.reconnect) return
    group.reconnect = clock.set(() => { group.reconnect = undefined; open() }, group.retry)
    group.reconnect?.unref?.()
    group.retry = Math.min(group.retry * 2, 2 * 60_000)
  }

  async function stagePending() {
    const page = await storage.scan({ prefix: pending, after: group.pendingAfter, limit: 20 })
    group.pendingAfter = page.next
    const jobs = await Promise.allSettled(Array.from(distinctJournals(page.entries), async (value) => {
      if (!value?.guard) return
      const primary = group.scopes.values().next().value?.same
      const local = group.scopes.get(value.scope)?.same
      const owner = local?.cleanup ? local : primary
      if (!owner?.cleanup) throw new Error("Publication provider not ready")
      await reconcilePublicLink(owner, value, clock.now)
    }))
    if (!jobs.length) return
    return jobs.every((job) => job.status === "rejected") ? 20_000 : 1_500
  }

  async function receivePage(authority, { after, events }, prefix, ack) {
    if (!/^(0|[1-9]\d{0,14})$/.test(after) || !Array.isArray(events) || events.length > 100)
      throw new Error("Invalid visitor feedback batch")
    let through
    await storeOrderedFeedback({ after, events,
      enqueue: async (event) => {
        const key = prefix + event.id.padStart(15, "0")
        if (!await storage.get(key)) await storage.set(key, { ...event, queuedAt: clock.now() })
      },
      checkpoint: (id) => { through = id },
    })
    if (through !== undefined) {
      try { await authority(ack, { id: through }) }
      finally { group.delivery.schedule(0) } // The durable inbox must drain even if the ACK reply was lost.
    }
    return events.length === 100
  }

  async function receive() {
    const { authority } = group.scopes.values().next().value.same
    const feed = await authority("feed", { includeCommentState: true })
    const commentsFull = await receivePage(authority, feed, queue, "ackFeed")
    const stateFull = feed.commentStateFeed && await receivePage(authority, feed.commentStateFeed, stateQueue, "ackCommentStateFeed")
    return commentsFull || stateFull ? 100 : undefined
  }

  async function deliveryPage(prefix, cursor, hintOnly) {
    const page = await storage.scan({ prefix, after: group[cursor], limit: 30 })
    group[cursor] = page.next
    await deliverQueuedFeedback(page.entries, {
      feedbackWait, now: clock.now,
      claim: async ({ id, release }, sessionID) => {
        const bucket = createHash("sha256").update(identity + ":" + sessionID).digest("hex")
        const current = group.scopes.values().next().value?.same.authority ?? authority
        return (await current("claimAlert", { id, release, bucket })).claimed === true
      },
      finish: (key) => storage.remove(key),
      resolve: async (event) => {
        const saved = await storage.get(linkKey(namespace, event.release))
        if (!saved || saved.artifactID !== event.artifactID || saved.publicationID !== event.publicationID) return
        const source = await native(event.artifactID, saved.scope)
        if (!source) return
        if (!inLocation(source, event.artifactID, saved.scope, "local", "local")) return
        const target = group.scopes.get(saved.scope)
        if (!target) throw new Error("Artifact location not ready")
        const hint = () => target.rpc.events.emit("visitorCommentsChanged", { artifactID: event.artifactID })
        if (hintOnly) return { hint }
        const author = receiptAuthor(saved, source)
        const verify = () => verifiedFeedbackDestination(target.ctx, target.same.native, author, saved.owner)
        const { sessionID } = await verify() ?? {}
        return {
          sessionID, hint,
          send: async () => {
            const { id, artifactID, publicationID, release } = event
            const input = { artifactID, publicationID, release, commentID: id }
            const read = (legacyList) => readComment(target.same.authority, input, 1_500, legacyList)
            if ((await read())?.status === "deleted") return
            const main = await verifiedMainChat(target.ctx, author, target.same.native.projectDetails ?? target.same.native.project)
            if (main?.sessionID !== sessionID) return
            const pushID = `unbound.public-links:${identity}:${id}`
            // The alert is already claimed, so it goes out unmarked when its receipt can't be saved.
            const kept = await alerts.keep({ pushID, sessionID, sourceSessionID: author, scope: saved.scope,
              artifactID, publicationID, release, commentID: id }).then(() => true, () => false)
            // Recheck after native verification and receipt storage, just before sending.
            const found = await read({})
            if (found?.status === "deleted") return
            const copy = feedbackAlertCopy(main.projectName, { artifactTitle: source.data.info.title, author: "Guest",
              text: found?.comment?.text })
            if (kept) group.marked.add(pushID)
            try { await target.ctx.experimental.push.send({ id: pushID, sessionID, ...copy }) }
            finally { group.marked.delete(pushID) }
          },
        }
      },
    })
    return page.entries.length ? (page.next ? 250 : 20_000) : Infinity
  }

  async function deliveries() {
    // A state hint is never readable by an older runtime's new-comment queue.
    const next = Math.min(...await Promise.all([
      deliveryPage(queue, "queueAfter", false), deliveryPage(stateQueue, "stateQueueAfter", true),
    ]))
    return Number.isFinite(next) ? next : undefined
  }

  group.staging ??= lane(clock, installed, stagePending)
  group.replay ??= lane(clock, installed, receive)
  group.delivery ??= lane(clock, installed, deliveries)
  // The three lanes may wake one another but never wait for one another.
  // Opening/reconnecting the socket wakes replay, not a periodic poll.
  open()
  group.staging.schedule(300)
  group.delivery.schedule(300)
  return { namespace, review, wake: () => group.staging.schedule(300), setCleanup: (cleanup) => {
    same.cleanup = cleanup
    group.staging.schedule(300)
  }, dispose: () => {
    if (group.scopes.get(scope) === peer) group.scopes.delete(scope)
    if (group.scopes.size) return
    if (active.get(identity) === group) active.delete(identity)
    group.staging.cancel()
    group.replay.cancel()
    group.delivery.cancel()
    clock.clear(group.reconnect)
    group.socket?.close()
  } }
}
