import { withGuestPlacement } from "./guest-placement.mjs"
import ownerWorker, { guardedComment, guardedCommentWrite } from "./public-control.mjs"
import viewer from "./public-viewer.mjs"
import { stableRole } from "./stable-hosts.mjs"

export { PublicLinks } from "./public-control.mjs"

const headers = {
  "Cache-Control": "private, no-store", "Cloudflare-CDN-Cache-Control": "no-store",
  "Content-Type": "text/plain; charset=utf-8", "X-Robots-Tag": "noindex", "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer", "X-DNS-Prefetch-Control": "off",
}
const closedPage = "This page is no longer shared."
const reply = (request, status, text) => new Response(request.method === "HEAD" ? null : text, { status, headers })
const closed = (request) => reply(request, 404, closedPage)

function assetPath(url) {
  const path = url.pathname.slice(1)
  try {
    const segments = path.split("/").map(decodeURIComponent)
    if (segments.at(-1) === "") segments[segments.length - 1] = "index.html"
    if (segments.some((s) => !s || s === "." || s === ".." || /[\x00-\x1f\x7f/\\]/.test(s)) ||
        segments[0].startsWith("__unbound") || segments[0] === "0-unbound-copy.json" || segments[0] === "cdn-cgi") return
    return segments.join("/")
  } catch { return undefined }
}

function assetResponse(raw, origin) {
  const safe = new Headers(raw.headers)
  for (const [key, value] of Object.entries(headers)) if (key !== "Content-Type") safe.set(key, value)
  for (const key of ["Set-Cookie", "Location", "ETag", "Last-Modified"]) safe.delete(key)
  safe.set("Cache-Control", "private, no-store, no-transform")
  safe.set("Access-Control-Allow-Origin", "*")
  safe.set("Permissions-Policy", "microphone=()")
  // Sandboxed pages have opaque origins. They can still retrieve their own indexed bundle, not another release's.
  // This header also limits synthetic/older HTML that does not carry the public-copy meta policy.
  safe.set("Content-Security-Policy", [
    "sandbox allow-scripts allow-forms allow-modals allow-downloads allow-popups",
    "default-src 'none'",
    `script-src ${origin} blob: 'unsafe-inline' 'unsafe-eval'`,
    `style-src ${origin} 'unsafe-inline'`,
    `img-src ${origin} data: blob:`,
    `media-src ${origin} data: blob:`,
    `font-src ${origin} data:`,
    `connect-src ${origin} data: blob:`,
    "worker-src blob:",
    "form-action 'none'",
    "base-uri 'none'",
  ].join("; "))
  return new Response(raw.body, { status: raw.status, headers: safe })
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url)
    const match = stableRole(url, env.SHARE_DOMAIN)
    if (!match) return closed(request)
    if (match.role === "owner") return ownerWorker.fetch(request, env)
    try {
      const authority = env.LINKS.getByName("public-links")
      if (match.role === "content") {
        if (request.method !== "GET" && request.method !== "HEAD") return closed(request)
        // Cloudflare can cache transformed images separately. Do not serve its image-resizing subrequest.
        if (/\bimage-resizing\b/i.test(request.headers.get("Via") ?? "")) return closed(request)
        const path = assetPath(url)
        if (!path) return closed(request)
        const file = await authority.stableAsset(match.id, path, request.method === "HEAD")
        return file ? withGuestPlacement(request, assetResponse(file, url.origin)) : closed(request)
      }

      const link = await authority.stableResolve("shell", match.id)
      if (!link) return closed(request)
      const response = await viewer.fetch(request, {
        LINK: link,
        COMMENT_BUDGET_BY_LINK: true,
        CONTROL: {
          // stableResolve already read the active link. Comments check state and release again in their write transaction.
          check: () => link,
          comment: (binding, input, ip) => guardedComment(env, binding, input, ip),
          commentWrite: (binding, input, ip) => guardedCommentWrite(env, binding, input, ip),
        },
      })
      if (response.status === 404 && response.headers.get("X-Unbound-Comment-Write") !== "2") return closed(request)
      const safe = new Headers(response.headers)
      safe.set("Cache-Control", "private, no-store, no-transform")
      safe.set("Cloudflare-CDN-Cache-Control", "no-store")
      return new Response(response.body, { status: response.status, headers: safe })
    } catch {
      return reply(request, 503, "This shared page is temporarily unavailable. Try again shortly.")
    }
  },
}