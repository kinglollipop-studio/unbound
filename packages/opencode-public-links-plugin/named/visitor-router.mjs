import { withGuestPlacement } from "../guest-placement.mjs"
import { isShareKey, isUUID, jsonBody, namedOrigin } from "./http-boundary.mjs"
import { canonicalEmail } from "./seat-ledger.mjs"

const paths = /^\/s\/([^/]+)(\/|\/document\/([^/]+)|\/__unbound\/(status|comment|comment-write))$/
const headers = {
  "Cache-Control": "private, no-store, no-transform", "Cloudflare-CDN-Cache-Control": "no-store",
  "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer", "X-Robots-Tag": "noindex",
  "Cross-Origin-Resource-Policy": "same-origin",
  "Permissions-Policy": "fullscreen=(), camera=(), microphone=(), geolocation=()",
}
const none = "default-src 'none'; frame-ancestors 'none'"
const freshLogin = "Sign in again to accept this invitation."
const privateWindow = "If this browser keeps signing you in, open this link in a private window and request a new code."
const signOutPage = `<!doctype html><html lang="en"><meta charset="utf-8"><title>Sign in again</title>
<main><h1>Sign in again</h1><p>${freshLogin}</p><p><a href="/cdn-cgi/access/logout">Sign out of this access session</a>, then reopen the invitation.</p>
<p>${privateWindow}</p></main></html>`
const empty = (status, extra = {}) => new Response(null, { status, headers: { ...headers,
  "Content-Security-Policy": none, ...extra } })
const html = (body, policy, extra) => new Response(body, { headers: { ...headers, ...extra,
  "Content-Type": "text/html; charset=utf-8", "Content-Security-Policy": policy,
} })

async function pseudonyms(secret, artifact, email, wantShare) {
  if (typeof secret !== "string" || !/^[A-Za-z0-9._~-]{32,256}$/.test(secret)) throw new Error("Workspace privacy key unavailable")
  const encoder = new TextEncoder()
  const key = await crypto.subtle.importKey("raw", encoder.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"])
  async function tag(parts) {
    const bytes = new Uint8Array(await crypto.subtle.sign("HMAC", key, encoder.encode(JSON.stringify(parts))))
    return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("")
  }
  const person = await tag(["named-workspace-viewer", artifact, email])
  return { person, ...(wantShare && { share: await tag(["named-workspace-artifact", artifact]) }) }
}

export async function visitorRequest(request, env, ctx, { render, sandbox, packedPolicy }) {
  try {
    const url = new URL(request.url), origin = namedOrigin(env.NAMED_VISITOR_ORIGIN), match = paths.exec(url.pathname)
    if (!origin || url.origin !== origin || url.search || !match || !isUUID(match[1]) ||
        (match[3] && !isUUID(match[3]))) return empty(404)
    const [, handle, tail, release, action] = match, head = request.method === "HEAD"
    const posting = action === "comment" || action === "comment-write"
    if (posting ? request.method !== "POST" : request.method !== "GET" && !head) return empty(404)

    // Cloudflare sets this context only for the direct, authenticated Worker invocation.
    // No caller header or browser cookie supplies identity, and RPC does not inherit it.
    const audience = env.NAMED_ACCESS_AUDIENCE
    if (!audience || ctx.access?.aud !== audience) return empty(401)
    const accessIdentity = await ctx.access.getIdentity()
    const email = canonicalEmail(accessIdentity?.email)
    if (!email) return empty(401)
    // Identity iat is the actual login time; the application JWT iat can
    // advance during refresh of the very same login.
    const identity = { email, audience, loginAt: accessIdentity.iat }
    const authority = env.NAMED_VISITOR_AUTHORITY

    if (release) {
      const document = await authority.document(handle, identity, release, head)
      if (!document) return empty(404)
      if (document.status === 401) return empty(401)
      return withGuestPlacement(request, html(document.body, `sandbox ${sandbox}; ${packedPolicy}; frame-ancestors 'self'`, { "X-Frame-Options": "SAMEORIGIN" }))
    }
    if (action === "comment") {
      const csrf = request.headers.get("X-Unbound-CSRF")
      const site = request.headers.get("Sec-Fetch-Site")
      if (request.headers.get("Origin") !== origin || (site && site !== "same-origin") || !isUUID(csrf)) return empty(403)
      const { status, data } = await jsonBody(request, 12 * 1024)
      if (status) return empty(status)
      // The scope is an opaque, same-origin synchronizer token. The authority
      // independently compares it to the current grant before recording anything.
      if (!data || data.scope !== csrf) return empty(403)
      const result = await authority.comment(handle, identity, data)
      return empty(result === 401 ? 410 : result)
    }
    if (action === "comment-write") {
      const csrf = request.headers.get("X-Unbound-CSRF")
      const site = request.headers.get("Sec-Fetch-Site")
      if (request.headers.get("Origin") !== origin || (site && site !== "same-origin") || !isUUID(csrf)) return empty(403)
      const { status, data } = await jsonBody(request, 12 * 1024)
      if (status) return empty(status)
      if (!data || data.scope !== csrf) return empty(403)
      if (typeof authority.commentWrite !== "function") return empty(404)
      const capability = await authority.status(handle, identity)
      if (capability?.status === 401) return empty(410)
      if (!capability || capability.commentWrites !== 2) return empty(404)
      const result = await authority.commentWrite(handle, identity, data)
      const code = result?.status === 401 ? 410 : result?.status
      if (code === 200)
        return Response.json(result.result, { headers: { ...headers, "Content-Security-Policy": none } })
      if (code === 409 && result?.result && Object.keys(result.result).length === 1 &&
          Number.isSafeInteger(result.result.revision) && result.result.revision > 0)
        return Response.json(result.result, { status: 409,
          headers: { ...headers, "Content-Security-Policy": none } })
      if (code === 404) return empty(404, { "X-Unbound-Comment-Write": "2" })
      return empty(code ?? 503)
    }

    const grant = await authority.status(handle, identity)
    if (grant?.status === 401) {
      // A superseded login cannot resume the old frame. Status and comment
      // use the shell's permanent-denial path, not its sign-in pause.
      if (action === "status") return empty(410)
      if (head) return empty(401)
      const signOut = grant.signOut === true
      return new Response(signOut ? signOutPage : `${freshLogin} ${privateWindow}`, {
        status: 401, headers: { ...headers, "Content-Type": signOut ? "text/html; charset=utf-8" : "text/plain; charset=utf-8",
          "Content-Security-Policy": none },
      })
    }
    if (!grant || !isUUID(grant.release) || !isUUID(grant.scope) || !isShareKey(grant.artifactKey)) return empty(404)
    const { person, share } = await pseudonyms(env.NAMED_WORKSPACE_KEY, grant.artifactKey, email, tail === "/")
    const { scope, allowComments } = grant
    if (action === "status") {
      const state = { release: grant.release, viewer: person, scope, allowComments,
        ...(allowComments && { csrf: scope }), ...(grant.commentWrites === 2 && { commentWrites: 2 }) }
      return head ? empty(200) : Response.json(state, { headers: { ...headers, "Content-Security-Policy": none } })
    }

    const nonce = crypto.randomUUID(), shareBase = `/s/${handle}`, documentURL = `${origin}${shareBase}/document/${grant.release}`
    const policy = `default-src 'none'; script-src 'nonce-${nonce}'; style-src 'nonce-${nonce}'; frame-src ${documentURL}; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'`
    return html(head ? null : render(nonce, documentURL, grant.release, { person, scope, share, shareBase }), policy,
      { "X-Frame-Options": "DENY", "Cross-Origin-Opener-Policy": "same-origin",
        "Permissions-Policy": "fullscreen=(), camera=(), microphone=(self), geolocation=()" })
  } catch { return empty(503) }
}
