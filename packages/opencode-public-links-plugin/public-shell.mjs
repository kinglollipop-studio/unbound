import { chat, composerCSS, composerHTML, guestComposer } from "./guest-composer.mjs"
import { guestCommentStore } from "./guest-comment-store.mjs"
function interact(release) {
  const $ = (id) => document.getElementById(id)
  const frame = $("artifact"), panel = $("comment"), text = $("words")
  const add = $("add"), notice = $("notice"), post = $("post"), whole = $("whole")
  const identity = $("identity"), instruction = $("instruction"), title = $("link-title"), detail = $("link-detail")
  const cancelButton = $("cancel"), timeout = 10_000
  let csrf, receipt, allowComments, busy = false, ended = false, stale = false
  let verified = false, commentWrites = false, verifiedRelease
  const toolbar = () => {
    const picking = composer.picking()
    const action = composer.hasDraft() ? "Resume draft" : "Add comment"
    if ($("add-caption").textContent !== action) $("add-caption").textContent = action
    identity.hidden = picking || ended
    instruction.hidden = !composer.ready()
    cancelButton.hidden = whole.hidden = !picking
    add.hidden = !allowComments || picking || !panel.hidden || ended || stale
    const nextTitle = allowComments === false ? "View only" : "Public link"
    const nextDetail = "Anyone with the link can view."
    if (title.textContent !== nextTitle) title.textContent = nextTitle
    if (detail.textContent !== nextDetail) detail.textContent = nextDetail
  }
  const composer = guestComposer({
    frame, allowed: () => !ended && allowComments, busy: () => busy, changed: toolbar,
    own: { prefix: "unbound:own-comments:public:", endpoint: "/__unbound/comment-write", release, redirect: "error",
      csrf: () => csrf, verify, currentRelease: () => verifiedRelease,
      visible: () => verified && !ended,
      createEnabled: () => verified && commentWrites && !!csrf && !ended && !stale && allowComments && verifiedRelease === release,
      mutateEnabled: () => verified && commentWrites && !!csrf && !ended && allowComments,
      legacyEnabled: () => verified && !commentWrites && !!csrf && !ended && !stale && allowComments && verifiedRelease === release,
      legacyCreateEnabled: () => verified && !!csrf && !ended && !stale && allowComments && verifiedRelease === release,
      inform(message) { notice.textContent = message },
    },
    unsupportedPlacement() { notice.textContent = "This page doesn’t support choosing a spot." },
    dismissed() {
      clearTimeout(receipt)
      notice.classList.remove("sent")
      if (ended) notice.textContent = "This link is no longer available."
      else if (!stale) notice.textContent = ""
    },
  })
  function sent() {
    notice.classList.add("sent")
    notice.textContent = "Sent to the sharer"
    receipt = setTimeout(() => {
      if (notice.textContent === "Sent to the sharer") notice.textContent = ""
      notice.classList.remove("sent")
    }, 2700)
  }
  async function refreshStatus() {
    if (ended) return false
    try {
      const response = await fetch("/__unbound/status", { cache: "no-store", redirect: "error", signal: AbortSignal.timeout(timeout) })
      if (response.status === 404) {
        ended = true
        frame.remove()
        composer.hidePlacement()
        panel.hidden = !text.value
        composer.refreshOwn()
        toolbar()
        composer.wake()
        notice.textContent = text.value ? "This link is no longer available. Any unsent comment is still below." : "This link is no longer available."
        return false
      }
      if (!response.ok) return false
      const check = await response.json()
      if (!check || typeof check !== "object" || Array.isArray(check)) return false
      verifiedRelease = typeof check.release === "string" ? check.release : undefined
      verified = typeof check.allowComments === "boolean" && verifiedRelease !== undefined
      commentWrites = check.commentWrites === 2
      if (!verified) return false
      stale = check.release !== release
      csrf = typeof check.csrf === "string" && check.csrf ? check.csrf : undefined
      allowComments = check.allowComments
      if (stale) {
        composer.hidePlacement()
        notice.textContent = "This page changed. Reload it before commenting."
      } else if (!allowComments) {
        if (composer.picking()) composer.hidePlacement()
        if (!panel.hidden) notice.textContent = "Comments are now off. You can still copy your unsent comment."
      }
      composer.refreshOwn()
      toolbar()
      composer.wake()
      return allowComments && !!csrf && !ended
    } catch { return false }
  }
  async function status() {
    const active = await refreshStatus()
    return active && !stale
  }
  async function verify() {
    return await refreshStatus()
  }
  panel.addEventListener("submit", async (event) => {
    event.preventDefault()
    if (!event.isTrusted || event.submitter !== post || busy || !text.value.trim()) return
    composer.stopDictation()
    busy = post.disabled = true
    composer.wake()
    notice.textContent = ""
    try {
      const editing = composer.isEditing()
      if (!editing && !await status()) {
        if (!ended && !stale && allowComments) notice.textContent = "Comments are unavailable. Your draft is still here. Try Post again."
        return
      }
      const pin = composer.anchor()
      const body = { text: text.value, ...(pin ? { anchor: pin } : {}) }
      let idempotencyKey
      if (composer.usesOwn()) {
        const outcome = await composer.submitOwn(body)
        if (outcome === "sent") { sent(); return }
        if (outcome === "saved" || outcome !== "legacy") return
        idempotencyKey = composer.legacyKey(body)
      } else {
        if (!composer.isFreshCreate()) {
          notice.textContent = "Could not confirm delivery. Your draft is still here. Try Post again."
          return
        }
        idempotencyKey = composer.legacyKey(body)
      }
      if (!idempotencyKey) return
      composer.markLegacyFetch()
      const response = await fetch("/__unbound/comment", {
        method: "POST", redirect: "error", signal: AbortSignal.timeout(timeout), headers: { "Content-Type": "application/json", "X-Unbound-CSRF": csrf },
        body: JSON.stringify({ ...body, idempotencyKey, release }),
      })
      if (response.status !== 200 || !response.headers.get("Content-Type")?.startsWith("application/json")) {
        if ([403, 404, 409].includes(response.status)) await status()
        if (!ended && !stale && allowComments) notice.textContent = response.status === 429
          ? "Too many comments right now. Your draft is still here. Try Post again later."
          : "Comment not sent. Your draft is still here. Try Post again."
        return
      }
      // A proxy page or an interrupted body is not an acknowledgement.
      const confirmation = await response.json()
      if (!confirmation || typeof confirmation !== "object" || Array.isArray(confirmation) || Object.keys(confirmation).length) {
        notice.textContent = "Comment not sent. Your draft is still here. Try Post again."
        return
      }
      composer.confirmLegacy(body.text)
      sent()
    } catch {
      notice.textContent = "Could not confirm delivery. Your draft is still here. Try Post again."
    } finally { busy = false; composer.wake() }
  })
  document.addEventListener("visibilitychange", () => { if (!document.hidden) void status() })
  window.addEventListener("pageshow", () => void status())
  setInterval(() => { if (!ended && !document.hidden) void status() }, 60_000)
}

const escape = (text) => text.replaceAll("&", "&amp;").replaceAll('"', "&quot;").replaceAll("<", "&lt;")

export function shellPage(nonce, src, release) {
  return `<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>Shared artifact</title><style nonce="${nonce}">
:root{color-scheme:light dark;--paper:#f9f9f7;--panel:#fff;--subtle:#f0efeb;--line:#e5e3dc;--ink:#1f1e1c;--muted:#5f5d57;--accent:#a73f1a;--main:#1a1918;--inverse:#fff;--ring:#2e4b9f}
@media(prefers-color-scheme:dark){:root{--paper:#0c0c0c;--panel:#212121;--subtle:#282828;--line:#414141;--ink:#f4f3f1;--muted:#c3c1be;--accent:#ed906a;--main:#f4f3f1;--inverse:#1a1918;--ring:#9ec1ff}}
*{box-sizing:border-box}[hidden]{display:none!important}
body{margin:0;font:1rem/1.25 system-ui,sans-serif;display:flex;flex-direction:column;height:100dvh;color:var(--ink);background:var(--paper)}
header{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:.5rem;min-height:60px;padding:.5rem 1rem;background:var(--panel);border-bottom:1px solid var(--line)}
header strong{display:block;font-size:.875rem;color:var(--ink);margin-bottom:2px}
header div{flex:1 1 8rem;min-width:0;font-size:.8125rem;color:var(--muted);overflow-wrap:anywhere}
button,input,textarea{font:inherit;color:inherit}
button{min-height:44px;min-width:44px;border:0;border-radius:999px;background:var(--subtle);padding:.5rem .8rem;font-weight:600;cursor:pointer;overflow-wrap:anywhere}
button:disabled{opacity:.55;cursor:default}
button:focus-visible,input:focus-visible,textarea:focus-visible{outline:3px solid var(--ring);outline-offset:1px}
.primary{background:var(--main);color:var(--inverse)}
.action{color:var(--accent);background:transparent;font-size:.9375rem}
#add{display:inline-flex;align-items:center;gap:6px;font-size:.9375rem}
#whole{flex:none;border-radius:0;background:var(--panel);border-bottom:1px solid var(--line)}
#whole:focus-visible{outline-offset:-4px}
#notice{margin:0;padding:.65rem 1rem;background:var(--panel);color:var(--ink);font-size:.9375rem;border-bottom:1px solid var(--line)}
#notice:empty{position:absolute;padding:0;border:0}
#view{position:relative;flex:1;min-height:0;overflow:clip}
${composerCSS}
@media(max-width:360px){header{padding-inline:.75rem}}
@media(forced-colors:active){.primary{border:2px solid ButtonText}}
</style><header>
<div id="identity" role="status"><strong id="link-title">Public link</strong><span id="link-detail">Anyone with the link can view.</span></div>
<div id="instruction" role="status" hidden><strong>Tap a spot to place your comment</strong></div>
<button type="button" id="cancel" class="action" hidden>Cancel</button>
<button type="button" id="mine" aria-controls="comment" aria-expanded="false" hidden>Your comments</button>
<button type="button" id="add" class="primary" hidden>${chat}<span id="add-caption">Add comment</span></button></header>
<button type="button" id="whole" class="action" hidden>Comment on the whole page</button>
<p id="notice" role="status"></p>
<main id="view"><div id="surface"><iframe id="artifact" title="Shared artifact" referrerpolicy="no-referrer" allow="microphone 'none'"
sandbox="allow-scripts allow-forms allow-modals allow-downloads allow-popups" src="${escape(src)}"></iframe>
</div></main>
${composerHTML}
<script nonce="${nonce}">const guestComposer = ${guestComposer}; const guestCommentStore = ${guestCommentStore};
(${interact.toString()})(${JSON.stringify(release)})</script></html>`
}
