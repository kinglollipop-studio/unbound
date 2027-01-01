import { withGuestPlacement } from "./guest-placement.mjs"
import { shellPage } from "./public-shell.mjs"

const policy = "sandbox allow-scripts allow-forms allow-modals allow-downloads allow-popups"
const drawing = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; media-src data: blob:; font-src data:; base-uri 'none'; form-action 'none'"
const privateHeaders = { "Cache-Control": "private, no-store", "Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff", "X-Robots-Tag": "noindex" }
const json = (body, status = 200, headers = {}) => Response.json(body, { status, headers: { ...privateHeaders, ...headers } })
const missing = () => new Response("This link is no longer available.", { status: 404, headers: privateHeaders })
const pending = () => new Response("This page is being updated. Try again shortly.", { status: 503, headers: privateHeaders })
const cookieName = "__Host-unbound-feedback"
const cookieToken = (request) => new RegExp(`(?:^|; *)${cookieName}=([\\da-f-]{36})(?:;|$)`).exec(request.headers.get("Cookie") ?? "")?.[1]
// Two separate per-isolate burst guards for the service-bound viewer. Legacy
// POST keeps its original counter; the v2 route has its own so retries and
// invalid v2 requests cannot exhaust legacy POST. These are only defensive
// request fences, separate from the authority's durable accepted-write quotas.
let minute = 0, requests = 0, writeMinute = 0, writeRequests = 0
function acceptComment() {
  const now = Math.floor(Date.now() / 60_000)
  if (minute !== now) { minute = now; requests = 0 }
  return ++requests <= 60
}
function acceptCommentWrite() {
  const now = Math.floor(Date.now() / 60_000)
  if (writeMinute !== now) { writeMinute = now; writeRequests = 0 }
  return ++writeRequests <= 60
}

async function bodyOf(request) {
  if (Number(request.headers.get("Content-Length")) > 10_240 || !request.body) return
  const reader = request.body.getReader(), decoder = new TextDecoder("utf-8", { fatal: true })
  let size = 0, text = ""
  try {
    for (;;) {
      const { value, done } = await reader.read()
      if (done) return JSON.parse(text + decoder.decode())
      size += value.length
      if (size > 10_240) return
      text += decoder.decode(value, { stream: true })
    }
  } catch {
    return
  } finally {
    await reader.cancel().catch(() => {})
  }
}

export default {
  async fetch(request, env) {
    try { return await view(request, env) }
    catch { return pending() }
  },
}

async function view(request, env) {
  const url = new URL(request.url), link = env.LINK
  const host = url.origin === link.shell && link.shellWorker !== false ? "shell" : url.origin === link.content ? "content" : undefined
  if (!host) return missing()
  // Never forward a credential, conditional request, or cache directive to the public asset store.
  const get = request.method === "GET" || request.method === "HEAD"
  if (host === "content") {
    if (!get || url.pathname.startsWith("/__unbound")) return missing()
    const gate = await env.CONTROL.check(link)
    if (!gate) return missing()
    const response = await env.ASSETS.fetch(new Request(url, { method: request.method }))
    // A static redirect may only point back into this guarded host.
    const redirect = response.headers.get("Location")
    if (redirect && new URL(redirect, url).origin !== link.content) return missing()
    const headers = new Headers(response.headers)
    for (const [name, value] of Object.entries(privateHeaders)) headers.set(name, value)
    if (/\bno-transform\b/i.test(response.headers.get("Cache-Control") ?? "")) headers.append("Cache-Control", "no-transform")
    headers.delete("Set-Cookie")
    headers.delete("ETag")
    headers.set("Access-Control-Allow-Origin", "*")
    headers.append("Permissions-Policy", "microphone=()")
    // Keep the publisher's sandbox and extra drawing rules even when the binding doesn't forward _headers.
    headers.set("Content-Security-Policy", /\.(svg|xhtml|xht|xml)$/i.test(url.pathname) ||
      /^(image\/svg\+xml|application\/(?:xhtml\+xml|xml)|text\/xml)\b/i.test(headers.get("Content-Type") ?? "") ? `${policy}, ${drawing}` : policy)
    return withGuestPlacement(request, new Response(response.body, { status: response.status, headers }))
  }
  if (url.pathname === "/__unbound/status" && get) {
    if (request.headers.get("Sec-Fetch-Site") !== "same-origin") return json({}, 403)
    const gate = await env.CONTROL.check(link, true)
    if (!gate) return missing()
    if (!gate.allowComments) return json({ allowComments: false, release: gate.release })
    const prior = cookieToken(request), csrf = prior ?? crypto.randomUUID()
    return json({ allowComments: true, release: gate.release, csrf, ...(gate.commentWrites === 2 ? { commentWrites: 2 } : {}) }, 200, prior ? {} : {
      "Set-Cookie": `${cookieName}=${csrf}; Path=/; Secure; HttpOnly; SameSite=Strict`,
    })
  }
  if (url.pathname === "/__unbound/comment-write") {
    if (request.method !== "POST") return missing()
    const csrf = cookieToken(request)
    if (request.headers.get("Origin") !== link.shell || !csrf || request.headers.get("X-Unbound-CSRF") !== csrf ||
        request.headers.get("Content-Type") !== "application/json") return json({}, 403)
    const gate = await env.CONTROL.check(link, true)
    if (!gate || gate.commentWrites !== 2 || typeof env.CONTROL.commentWrite !== "function") return json({}, 404)
    const input = await bodyOf(request)
    if (!input || typeof input !== "object" || Array.isArray(input)) return json({}, 400)
    if (!env.COMMENT_BUDGET_BY_LINK && !acceptCommentWrite()) return json({}, 429)
    const { status, value } = await env.CONTROL.commentWrite(link, input, request.headers.get("CF-Connecting-IP") ?? "unknown")
    return json(value, status, status === 404 ? { "X-Unbound-Comment-Write": "2" } : {})
  }
  if (url.pathname === "/__unbound/comment" && request.method === "POST") {
    const csrf = cookieToken(request)
    if (request.headers.get("Origin") !== link.shell || !csrf || request.headers.get("X-Unbound-CSRF") !== csrf ||
        request.headers.get("Content-Type") !== "application/json") return json({}, 403)
    const input = await bodyOf(request)
    if (!input || typeof input.text !== "string" || !input.text.trim() || input.text.length > 2000 ||
        !/^[0-9a-f-]{36}$/.test(input.release) || !/^[0-9a-f-]{36}$/.test(input.idempotencyKey)) return json({}, 400)
    // The fixed router shares an isolate across links; its durable rate limit is per link.
    if (!env.COMMENT_BUDGET_BY_LINK && !acceptComment()) return json({}, 429)
    const { status, value } = await env.CONTROL.comment({ ...link, release: input.release }, input, request.headers.get("CF-Connecting-IP") ?? "unknown")
    // No row, link state or type of rate-limit bucket is disclosed.
    return json(value, status)
  }
  if (!get || url.pathname !== "/") return missing()
  const gate = await env.CONTROL.check(link, true)
  if (!gate) return missing()
  const nonce = crypto.randomUUID()
  const src = gate.content + "/" + gate.entry.split("/").map(encodeURIComponent).join("/")
  const csp = `default-src 'none'; script-src 'nonce-${nonce}'; style-src 'nonce-${nonce}'; frame-src ${gate.content}; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'`
  return new Response(request.method === "HEAD" ? null : shellPage(nonce, src, gate.release), { headers: {
    ...privateHeaders, "Content-Type": "text/html; charset=utf-8", "Content-Security-Policy": csp,
    "Permissions-Policy": "fullscreen=(), camera=(), microphone=(self), geolocation=()", "X-Frame-Options": "DENY",
    "Cross-Origin-Opener-Policy": "same-origin",
  } })
}
