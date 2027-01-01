import { DurableObject, WorkerEntrypoint } from "cloudflare:workers"
import { NamedShares } from "./authority.mjs"
import { namedAccess } from "./cloudflare-access.mjs"
import { ownerRequest } from "./owner-gateway.mjs"

const ledger = (env) => env.NAMED_SHARES.getByName("named-account-authority")
const feedbackSocket = "named-feedback"
const noStore = { "Cache-Control": "private, no-store" }

export class NamedShareAuthority extends DurableObject {
  #shares

  constructor(ctx, env) {
    super(ctx, env)
    ctx.blockConcurrencyWhile(async () => {
      const storage = ctx.storage
      const sql = (query, ...args) => storage.sql.exec(query, ...args).toArray()
      const provider = namedAccess(env)
      // Guard against accidentally reusing a live registry with another account,
      // app, worker, policy or canonical visitor host; rotate credentials freely.
      const target = JSON.stringify([env.NAMED_ACCESS_ACCOUNT, env.NAMED_ACCESS_APP, env.NAMED_ACCESS_POLICY, env.NAMED_ACCESS_OTP_ID,
        env.NAMED_ACCESS_POLICY_NAME, env.NAMED_VISITOR_WORKER_ID, env.NAMED_VISITOR_ORIGIN,
        env.NAMED_ACCESS_AUDIENCE, env.NAMED_BOOTSTRAP_EMAIL])
      sql("CREATE TABLE IF NOT EXISTS authority_target (pinned TEXT PRIMARY KEY)")
      const previous = sql("SELECT pinned FROM authority_target")[0]?.pinned
      if (previous !== undefined && previous !== target) throw new Error("Named authority target has changed")
      if (previous === undefined) sql("INSERT INTO authority_target VALUES (?)", target)
      this.#shares = new NamedShares({ sql, transactionSync: (fn) => storage.transactionSync(fn), provider,
        origin: env.NAMED_VISITOR_ORIGIN, audience: env.NAMED_ACCESS_AUDIENCE,
        bootstrapEmail: env.NAMED_BOOTSTRAP_EMAIL, onChange: () => this.#notifyFeedback() })
      if (this.#shares.hasSeats()) await this.#arm()
    })
  }

  async #arm(soon = false) {
    const storage = this.ctx.storage, existing = await storage.getAlarm()
    const next = Date.now() + (soon ? 1500 : 60_000)
    if (existing === null || (soon && existing > next)) await storage.setAlarm(next)
  }

  async alarm() {
    if (!this.#shares.hasSeats()) return
    // Put the next wake-up on disk before Cloudflare policy or seat I/O.
    await this.#arm()
    await this.#shares.reconcile()
    // A reused seat may need one verified removal before it can be added
    // again. Accelerate only after successful reconciliation, not on failure.
    if (this.#shares.wantsPolicyFollowUp()) await this.#arm(true)
  }

  // Only the authenticated owner gateway forwards an upgrade here. The
  // visitor entrypoint below is not routed to this fetch handler.
  fetch(request) {
    const url = new URL(request.url)
    if (request.method !== "GET" || url.origin !== this.env.NAMED_OWNER_ORIGIN || url.pathname !== "/feedback/watch" ||
        url.search || request.headers.get("Upgrade")?.toLowerCase() !== "websocket")
      return new Response(null, { status: 404, headers: noStore })
    if (this.ctx.getWebSockets(feedbackSocket).length >= 4)
      return new Response(null, { status: 429, headers: noStore })
    const { 0: client, 1: server } = new WebSocketPair()
    this.ctx.acceptWebSocket(server, [feedbackSocket])
    server.send("changed")
    return new Response(null, { status: 101, headers: noStore, webSocket: client })
  }

  webSocketMessage(socket) { socket.close(1008, "Read-only feed") }

  #notifyFeedback() {
    for (const socket of this.ctx.getWebSockets(feedbackSocket)) {
      try { socket.send("changed") } catch { /* reconnect replays committed feedback */ }
    }
  }

  get(id) { return this.#shares.get(id) }
  canRestore(id) { return this.#shares.canRestore(id) }
  pendingSeatReleases() { return this.#shares.pendingSeatReleases() }
  releaseHeldSeat(data) { return this.#shares.releaseHeldSeat(data) }
  inbox(id, before) { return this.#shares.inbox(id, before) }
  readComment(id, comment) { return this.#shares.readComment(id, comment) }
  readVisitorComment(id, comment, data) { return this.#shares.readVisitorComment(id, comment, data) }
  updateComment(id, data) { return this.#shares.updateComment(id, data) }
  feedbackFeed(after) { return this.#shares.feedbackFeed(after) }
  feedbackAck(data) { return this.#shares.feedbackAck(data) }
  feedbackClaim(data) { return this.#shares.feedbackClaim(data) }
  async putRelease(id, data, body) {
    if (data.restoreRecipients) await this.#arm(true)
    return this.#shares.putRelease(id, data, body)
  }

  async manage(id, data) {
    // Commit the wake-up before any mutation that can reserve or queue a seat.
    if (["invite", "remove", "stop"].includes(data?.operation)) await this.#arm(true)
    return this.#shares.manage(id, data)
  }

  status(handle, identity) { return this.#shares.status(handle, identity, true) }
  comment(handle, identity, data) { return this.#shares.comment(handle, identity, data) }
  commentWrite(handle, identity, data) { return this.#shares.commentWrite(handle, identity, data) }
  document(handle, identity, release, head) {
    const document = this.#shares.document(handle, identity, release, head)
    if (document?.status === 401) return new Response(null, { status: 401 })
    return document ? new Response(document.body) : null
  }
}

// Only the named visitor Worker binds this entrypoint. It has no owner methods,
// credentials, generic fetch forwarding or public hostname of its own.
export class NamedVisitorAuthority extends WorkerEntrypoint {
  status(...args) { return ledger(this.env).status(...args) }
  document(...args) { return ledger(this.env).document(...args) }
  comment(...args) { return ledger(this.env).comment(...args) }
  commentWrite(...args) { return ledger(this.env).commentWrite(...args) }
}

export default {
  fetch(request, env) { return ownerRequest(request, env, () => ledger(env)) },
}
