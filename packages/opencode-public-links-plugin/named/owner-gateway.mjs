import { MAX_HTML_BYTES } from "./authority.mjs"
import { namedAccess } from "./cloudflare-access.mjs"
import { feedbackCursor } from "./feedback.mjs"
import { isHeldSeat, isSeatRelease, isShareKey, isUUID, jsonBody, lengthStatus, namedOrigin } from "./http-boundary.mjs"

const headers = { "Cache-Control": "private, no-store", "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer", "Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'" }
const empty = (status) => new Response(null, { status, headers })
const ownerPath = /^\/shares\/([^/]+)(?:\/(release|manage|comments|restore)(?:\/([1-9][0-9]{0,15}))?)?$/
const feedbackPath = /^\/feedback\/(watch|feed|ack|claim)$/
const seatsPath = /^\/seats\/(held|release)$/
const bearer = /^[A-Za-z0-9._~-]{32,256}$/
const encoder = new TextEncoder()

async function sameBearer(expected, header) {
  const prefix = "Bearer "
  if (typeof expected !== "string" || !bearer.test(expected) || !header?.startsWith(prefix)) return false
  const received = header.slice(prefix.length)
  if (!bearer.test(received)) return false
  const importKey = (key) => crypto.subtle.importKey("raw", encoder.encode(key), { name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"])
  const [actual, configured] = await Promise.all([importKey(received), importKey(expected)])
  const message = encoder.encode("unbound named owner bearer")
  return crypto.subtle.verify("HMAC", configured, await crypto.subtle.sign("HMAC", actual, message), message)
}

function releaseRequest(request) {
  const h = request.headers
  const length = lengthStatus(request, MAX_HTML_BYTES)
  if (length) return { status: length }
  if (h.has("Content-Encoding") ||
      !/^text\/html(?:;\s*charset=utf-8)?$/i.test(h.get("Content-Type") ?? "")) return { status: 415 }
  const update = h.get("If-Match"), create = h.get("If-None-Match")
  const expectedVersion = update?.startsWith('"') && update.endsWith('"') ? update.slice(1, -1) : null
  if (!(create === "*" && update === null) && !(create === null && isUUID(expectedVersion))) return { status: 400 }

  const releaseID = h.get("X-Unbound-Release"), allow = h.get("X-Unbound-Allow-Comments")
  const sourceVersion = h.get("X-Unbound-Publish-Version")
  const restore = h.get("X-Unbound-Restore-Recipients")
  const publishVersion = sourceVersion === null ? undefined : feedbackCursor(sourceVersion)
  if (!isUUID(releaseID) || ![null, "true", "false"].includes(allow) ||
      ![null, "true"].includes(restore) || (sourceVersion !== null && publishVersion < 1))
    return { status: 400 }
  let entry
  try { if (h.has("X-Unbound-Entry")) entry = decodeURIComponent(h.get("X-Unbound-Entry")) }
  catch { return { status: 400 } }
  return { data: { expectedVersion, releaseID, ...(entry !== undefined && { entry }),
    ...(allow !== null && { allowComments: allow === "true" }), ...(publishVersion !== undefined && { publishVersion }),
    ...(restore !== null && { restoreRecipients: true }) } }
}

function reply({ status, share, comments, nextBefore, comment, after, events, claimed, error, ready }) {
  return Response.json({ ...(share && { share }), ...(comments && { comments }), ...(comment && { comment }),
    ...(nextBefore !== undefined && { nextBefore }), ...(after !== undefined && { after }), ...(events && { events }),
    ...(claimed !== undefined && { claimed }), ...(error && { error }), ...(ready === true && { ready }) }, {
    status, headers: { ...headers, ...(share && isUUID(share.version) && { ETag: `"${share.version}"` }) },
  })
}

async function feedbackRequest(request, url, operation, authority) {
  const route = `${request.method} ${operation}`
  const cursor = /^\?after=(0|[1-9][0-9]{0,15})$/.exec(url.search)
  if (url.search && (route !== "GET feed" || !cursor)) return empty(404)
  switch (route) {
    case "GET watch":
      if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") return empty(426)
      return await authority().fetch(request)
    case "GET feed":
      return reply(await authority().feedbackFeed(cursor?.[1]))
    case "POST ack":
    case "POST claim": {
      const { status, data } = await jsonBody(request)
      if (status) return empty(status)
      return reply(await (operation === "ack" ? authority().feedbackAck(data) : authority().feedbackClaim(data)))
    }
    default:
      return empty(404)
  }
}

async function seatsRequest(request, url, operation, authority) {
  if (url.search) return empty(404)
  if (operation === "held" && request.method === "GET") {
    const { status, seats } = await authority().pendingSeatReleases()
    if (status !== 200 || !Array.isArray(seats) || seats.length > 40 || !seats.every(isHeldSeat)) return empty(503)
    return Response.json({ seats: seats.map(({ email, token }) => ({ email, token })) }, { headers })
  }
  if (operation === "release" && request.method === "POST") {
    const { status, data } = await jsonBody(request)
    if (status) return empty(status)
    if (!isSeatRelease(data)) return empty(400)
    const { status: result, released } = await authority().releaseHeldSeat(data)
    if (result === 200 && released === true) return Response.json({ released: true }, { headers })
    return empty(result === 409 ? 409 : 503)
  }
  return empty(404)
}

export async function ownerRequest(request, env, authority) {
  try {
    const url = new URL(request.url), configured = namedOrigin(env.NAMED_OWNER_ORIGIN)
    const visitor = namedOrigin(env.NAMED_VISITOR_ORIGIN), match = ownerPath.exec(url.pathname)
    const feedback = feedbackPath.exec(url.pathname), seats = seatsPath.exec(url.pathname)
    const launchCheck = url.pathname === "/access/preflight" && request.method === "GET" && !url.search
    if (!configured || !visitor || configured === visitor || url.origin !== configured ||
        (!feedback && !seats && !launchCheck && (!match || !isShareKey(match[1]))) ||
        !await sameBearer(env.NAMED_OWNER_BEARER, request.headers.get("Authorization")))
      return empty(404)
    if (launchCheck) {
      // Exercise the actual production adapter and secrets without creating a
      // grant, writing policy, or revealing the app's members or API errors.
      const members = await namedAccess(env).readPolicy().catch(() => undefined)
      return reply(!members ? { status: 503 } : members.length ? { status: 409 } : { status: 200, ready: true })
    }
    if (feedback) return await feedbackRequest(request, url, feedback[1], authority)
    if (seats) return await seatsRequest(request, url, seats[1], authority)
    const [, id, endpoint, commentID] = match
    if (commentID && endpoint !== "comments") return empty(404)
    const route = `${request.method} ${commentID ? "comment" : endpoint ?? ""}`
    const cursor = /^\?before=([1-9][0-9]{0,15})$/.exec(url.search)
    if (url.search && (route !== "GET comments" || !cursor)) return empty(404)
    let result
    switch (route) {
      case "GET ":
        result = await authority().get(id)
        break
      case "GET restore":
        result = await authority().canRestore(id)
        break
      case "GET comments":
        result = await authority().inbox(id, cursor ? Number(cursor[1]) : undefined)
        break
      case "GET comment":
        result = await authority().readComment(id, commentID)
        break
      case "POST comment": {
        const { status, data } = await jsonBody(request)
        if (status) return empty(status)
        const exact = await authority().readVisitorComment(id, commentID, data)
        if (exact.status !== 200) return empty(exact.status)
        if (exact.commentStatus === "deleted") return Response.json({ status: "deleted" }, { headers })
        if (exact.commentStatus === "current" && exact.comment)
          return Response.json({ status: "current", comment: exact.comment }, { headers })
        return empty(503)
      }
      case "PATCH comments": {
        const { status, data } = await jsonBody(request)
        if (status) return empty(status)
        result = await authority().updateComment(id, data)
        break
      }
      case "PUT release": {
        const { status, data } = releaseRequest(request)
        if (status) return empty(status)
        result = await authority().putRelease(id, data, request.body)
        break
      }
      case "POST manage": {
        const { status, data } = await jsonBody(request)
        if (status) return empty(status)
        result = await authority().manage(id, data)
        break
      }
      default:
        return empty(404)
    }
    return reply(result)
  } catch { return empty(503) }
}
