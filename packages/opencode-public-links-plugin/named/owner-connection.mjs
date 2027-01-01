import { constants } from "node:fs"
import { open } from "node:fs/promises"
import { isAbsolute } from "node:path"
import { NamedSharingProblem } from "./producer.mjs"
import { commentID, commentState } from "./comment-wire.mjs"
import { isHeldSeat, isSeatRelease } from "./http-boundary.mjs"

const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/
const token = /^[A-Za-z0-9_-]{1,128}$/
const found = (message = "Unbound couldn’t verify private sharing.") => new NamedSharingProblem(message)

const origin = (value) => {
  const parsed = typeof value === "string" && URL.parse(value)
  return parsed && parsed.protocol === "https:" && parsed.href === parsed.origin + "/" &&
    !parsed.username && !parsed.password && value === parsed.origin ? parsed.origin : undefined
}

function valid(config) {
  return config && Object.keys(config).length === 4 && origin(config.ownerOrigin) && origin(config.visitorOrigin) &&
    config.ownerOrigin !== config.visitorOrigin && typeof config.ownerToken === "string" &&
    /^[A-Za-z0-9_-]{43,128}$/.test(config.ownerToken) && typeof config.authorityID === "string" && uuid.test(config.authorityID)
}

export async function readNamedFile(path) {
  try {
    if (typeof path !== "string" || !isAbsolute(path)) return
    const handle = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK)
    try {
      const info = await handle.stat()
      const limit = 4096
      if (!info.isFile() || info.uid !== process.geteuid?.() || info.nlink !== 1 || (info.mode & 0o077) || info.size > limit) return
      const bytes = Buffer.alloc(limit + 1)
      let start = 0
      while (start < bytes.length) {
        const { bytesRead } = await handle.read(bytes, start)
        if (!bytesRead) break
        start += bytesRead
      }
      if (start > limit) return
      const config = JSON.parse(bytes.toString("utf8", 0, start))
      return valid(config) ? config : undefined
    } finally {
      await handle.close()
    }
  } catch {
    // A filesystem or parse error may include private options.
    return
  }
}

function snapshot(result, visitorOrigin, artifactKey) {
  if (!result || Object.keys(result).length !== 1 || !Object.hasOwn(result, "share")) throw found()
  const { id, generation, url, version, release, stopped, allowComments, recipients } = result.share ?? {}
  if (id !== artifactKey || ![generation, version, release].every(x => typeof x === "string" && uuid.test(x)) ||
      typeof stopped !== "boolean" || typeof allowComments !== "boolean" ||
      !Array.isArray(recipients) || recipients.length > 40) throw found()
  if (stopped) {
    if (url !== undefined || allowComments || recipients.length) throw found()
    return { stoppedVersion: version }
  }
  if (url !== visitorOrigin + "/s/" + generation + "/") throw found()
  const seen = new Set()
  const rows = recipients.map(({ email, role, scope, state }) => {
    if (typeof email !== "string" || email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) ||
        seen.has(email) || !["view", "comment"].includes(role) ||
        typeof scope !== "string" || !token.test(scope) || !["active", "pending"].includes(state)) throw found()
    seen.add(email)
    return { email, role, scope, state }
  })
  return { share: { id: generation, url, version, release, allowComments, recipients: rows } }
}

async function readJSON(response) {
  if (!response.body) throw found()
  let size = 0
  const chunks = []
  for await (const bytes of response.body) {
    size += bytes.length
    if (size > 1024 * 1024) throw found()
    chunks.push(bytes)
  }
  return JSON.parse(Buffer.concat(chunks).toString("utf8"))
}

export function namedOwnerAdministration(config, send = fetch) {
  if (!valid(config)) throw found()
  const call = async (path, payload) => {
    try {
      const headers = { Authorization: "Bearer " + config.ownerToken }
      if (payload) headers["Content-Type"] = "application/json"
      const reply = await send(new URL(path, config.ownerOrigin), {
        method: payload ? "POST" : "GET", headers, redirect: "error", signal: AbortSignal.timeout(15_000),
        ...(payload && { body: JSON.stringify(payload) }),
      })
      if (reply.status !== 200 || reply.redirected) throw found()
      return await readJSON(reply)
    } catch { throw found() }
  }
  return {
    async checkAccess() {
      if ((await call("/access/preflight"))?.ready !== true) throw found()
    },
    async held() {
      const { seats } = await call("/seats/held") ?? {}
      if (!Array.isArray(seats) || seats.length > 40 || !seats.every(isHeldSeat) ||
          new Set(seats.map(({ email }) => email)).size !== seats.length) throw found()
      return seats.map(({ email, token }) => ({ email, token }))
    },
    async release(input) {
      if (!isSeatRelease(input)) throw found()
      if ((await call("/seats/release", input))?.released !== true) throw found()
    },
  }
}

export function namedAuthority(config, send = fetch) {
  if (!valid(config)) throw found()
  return async (operation, id, payload) => {
    if (typeof id !== "string" || !/^[0-9a-f]{64}$/.test(id)) throw found()
    const url = new URL("/shares/" + id, config.ownerOrigin)
    const request = {
      method: "GET", redirect: "error", signal: AbortSignal.timeout(10_000),
      headers: { Authorization: "Bearer " + config.ownerToken },
    }
    switch (operation) {
      case "state":
      case "receipt":
        break
      case "canRestore":
        url.pathname += "/restore"
        break
      case "publish":
        url.pathname += "/release"
        request.method = "PUT"
        request.headers["Content-Type"] = "text/html; charset=utf-8"
        request.headers["X-Unbound-Release"] = payload.release
        request.headers["X-Unbound-Entry"] = encodeURIComponent(payload.entry)
        if (payload.restoreRecipients === true) request.headers["X-Unbound-Restore-Recipients"] = "true"
        if (payload.sourceVersion !== undefined)
          request.headers["X-Unbound-Publish-Version"] = String(payload.sourceVersion)
        if (payload.expectedVersion === undefined) request.headers["If-None-Match"] = "*"
        else request.headers["If-Match"] = '"' + payload.expectedVersion + '"'
        request.body = payload.html
        break
      case "manage":
        url.pathname += "/manage"
        request.method = "POST"
        request.headers["Content-Type"] = "application/json"
        request.body = JSON.stringify(payload)
        break
      case "comments":
        url.pathname += "/comments"
        if (payload?.before !== undefined) {
          if (typeof payload.before !== "string" || !/^[1-9][0-9]{0,15}$/.test(payload.before)) throw found()
          url.searchParams.set("before", payload.before)
        }
        break
      case "comment":
        if (!commentID(payload?.id)) throw found()
        url.pathname += "/comments/" + payload.id
        break
      case "readVisitorComment":
        if (!commentID(payload?.id) || !uuid.test(payload.publicationID ?? "") || !uuid.test(payload.release ?? "")) throw found()
        url.pathname += "/comments/" + payload.id
        request.method = "POST"
        request.headers["Content-Type"] = "application/json"
        request.body = JSON.stringify({ publicationID: payload.publicationID, release: payload.release })
        break
      case "commentState":
        if (!commentID(payload?.id) || !uuid.test(payload.publicationID ?? "") || !uuid.test(payload.release ?? "") ||
            !commentState(payload.expectedState) || !commentState(payload.state)) throw found()
        url.pathname += "/comments"
        request.method = "PATCH"
        request.headers["Content-Type"] = "application/json"
        request.body = JSON.stringify(payload)
        break
      default: throw found()
    }
    let reply
    try { reply = await send(url, request) } catch { throw found() }
    if (reply.status === 409 || reply.status === 412) {
      const data = await readJSON(reply).catch(() => undefined)
      if (data?.error === "pending-cleanup")
        throw found("Unbound is still clearing earlier access. Try again when that’s finished.")
      throw found("Sharing changed. Review it again before making changes.")
    }
    if (reply.status === 429) {
      const data = await readJSON(reply).catch(() => undefined)
      if (data?.error === "cap")
        throw found("You’ve reached the 40-person limit across all artifacts. Removing someone ends their access, but doesn’t free a place right now.")
      throw found()
    }
    const missing = reply.status === 404 && (operation === "state" || operation === "comments" || operation === "receipt")
    if ((!reply.ok && !missing) || reply.redirected) throw found()
    try {
      const data = await readJSON(reply)
      if (missing && data && Object.getPrototypeOf(data) === Object.prototype && Object.keys(data).length === 0)
        return operation === "comments" ? { comments: [] } : {}
      if (missing) throw found()
      if (operation === "comments") {
        if (!Array.isArray(data.comments) || data.comments.length > 100 ||
            (data.nextBefore !== undefined && (!Number.isSafeInteger(data.nextBefore) || data.nextBefore < 1))) throw found()
        return { comments: data.comments, ...(data.nextBefore !== undefined ? { nextBefore: String(data.nextBefore) } : {}) }
      }
      if (operation === "comment" || operation === "commentState") {
        const { comment } = data
        if (comment?.id !== payload.id) throw found()
        return comment
      }
      if (operation === "readVisitorComment") {
        if (reply.status !== 200) throw found()
        if (data.status === "deleted" && Object.keys(data).length === 1) return { status: "deleted" }
        const { comment } = data
        if (data.status !== "current" || Object.keys(data).length !== 2 || comment?.id !== payload.id ||
            comment.generation !== payload.publicationID || comment.release !== payload.release) throw found()
        return { status: "current", comment }
      }
      if (operation === "canRestore") {
        if (data?.ready !== true) throw found()
        return { ready: true }
      }
      const verified = snapshot(data, config.visitorOrigin, id)
      if (operation !== "receipt") return verified
      if (!verified.share) return verified
      const { entry, publishVersion } = data.share
      if (typeof entry !== "string" || !entry || (publishVersion !== undefined &&
          (!Number.isSafeInteger(publishVersion) || publishVersion < 1))) throw found()
      return { share: verified.share, entry, publishVersion }
    } catch { throw found() }
  }
}
