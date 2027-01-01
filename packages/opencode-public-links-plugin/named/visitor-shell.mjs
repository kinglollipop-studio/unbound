import { chat, composerCSS, composerHTML, guestComposer } from "../guest-composer.mjs"
import { guestCommentStore } from "../guest-comment-store.mjs"
import { namedSandbox, statusTimeout, workspaceHost } from "./workspace.mjs"
function interact(release, shareBase, timeout) {
  const $ = (id) => document.getElementById(id)
  const frame = $("artifact"), panel = $("comment"), text = $("words")
  const add = $("add"), notice = $("notice"), post = $("post"), whole = $("whole")
  const identity = $("identity"), instruction = $("instruction"), title = $("link-title"), detail = $("link-detail")
  const cancelButton = $("cancel")
  const renew = $("renew")
  let csrf, receipt, allowComments, busy = false, ended = false, stale = false, signedOut = false
  let verified = false, commentWrites = false, verifiedRelease
  const toolbar = () => {
    const picking = composer.picking()
    const action = composer.hasDraft() ? "Resume draft" : "Add comment"
    if ($("add-caption").textContent !== action) $("add-caption").textContent = action
    identity.hidden = picking || ended
    instruction.hidden = !composer.ready()
    cancelButton.hidden = whole.hidden = !picking
    add.hidden = !allowComments || picking || !panel.hidden || ended || stale || signedOut
    const nextTitle = allowComments === false ? "View only" : "Shared with you"
    const nextDetail = "Only people who were invited can open this."
    if (title.textContent !== nextTitle) title.textContent = nextTitle
    if (detail.textContent !== nextDetail) detail.textContent = nextDetail
  }
  const composer = guestComposer({
    frame, allowed: () => !ended && allowComments && !signedOut, busy: () => busy, changed: toolbar,
    own: { prefix: "unbound:own-comments:named:" + JSON.stringify([shareBase, frame.dataset.viewer, frame.dataset.scope]) + ":",
      endpoint: shareBase + "/__unbound/comment-write", release, scope: frame.dataset.scope, redirect: "manual",
      csrf: () => csrf, verify, currentRelease: () => verifiedRelease,
      visible: () => verified && !ended && !signedOut,
      createEnabled: () => verified && commentWrites && !!csrf && !ended && !stale && !signedOut && allowComments && verifiedRelease === release,
      mutateEnabled: () => verified && commentWrites && !!csrf && !ended && !signedOut && allowComments,
      legacyEnabled: () => verified && !commentWrites && !!csrf && !ended && !stale && !signedOut && allowComments && verifiedRelease === release,
      legacyCreateEnabled: () => verified && !!csrf && !ended && !stale && !signedOut && allowComments && verifiedRelease === release,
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
  const endSession = () => {
    ended = true
    csrf = undefined
    renew.hidden = true
    frame.dispatchEvent(new Event("unbound-ended"))
    frame.remove()
    composer.hidePlacement()
    panel.hidden = !text.value
    composer.refreshOwn()
    toolbar()
    composer.wake()
    notice.textContent = text.value ? "This link is no longer available. Any unsent comment is still below." : "This link is no longer available."
    return false
  }
  const needsSignIn = response => response.type === "opaqueredirect" || response.redirected ||
    response.status === 401 || (response.status >= 300 && response.status < 400)
  const pauseForSignIn = () => {
    signedOut = true
    csrf = undefined
    // A different session cannot see the frame. Retain the mounted document so
    // the same invited person can finish an unsubmitted edit without reloading.
    frame.hidden = frame.inert = true
    composer.hidePlacement()
    if (!text.value.trim()) panel.hidden = true
    composer.refreshOwn()
    renew.hidden = false
    toolbar()
    composer.wake()
    return false
  }
  let checking
  function status() {
    if (ended) return Promise.resolve(false)
    return checking ??= checkAccess().then(active => active && !stale && !signedOut).finally(() => { checking = undefined })
  }
  function verify() {
    if (ended) return Promise.resolve(false)
    return checkAccess()
  }
  async function checkAccess() {
    if (ended) return false
    let response
    let check
    try {
      response = await fetch(shareBase + "/__unbound/status", {
        cache: "no-store", redirect: "manual", signal: AbortSignal.timeout(timeout),
      })
      if (response.status >= 500 && response.status <= 599) return false
      if (needsSignIn(response)) return pauseForSignIn()
      if (response.status !== 200) return endSession()
      const raw = await response.text()
      try { check = JSON.parse(raw) } catch { return endSession() }
    } catch { return false } // Network failure or stalled request: leave the current view as-is.
    if (!check || typeof check.allowComments !== "boolean" || typeof check.release !== "string" ||
        check.viewer !== frame.dataset.viewer || check.scope !== frame.dataset.scope) return endSession()
    if (signedOut) {
      signedOut = false
      frame.hidden = frame.inert = false
      renew.hidden = true
    }
    verifiedRelease = check.release
    verified = true
    commentWrites = check.commentWrites === 2
    stale = check.release !== release
    csrf = typeof check.csrf === "string" && check.csrf ? check.csrf : undefined
    allowComments = check.allowComments && !!csrf
    if (stale) {
      composer.hidePlacement()
      notice.textContent = "A newer version is available. You can keep editing this one; commenting is paused."
    } else if (!allowComments) {
      if (composer.picking()) composer.hidePlacement()
      if (!panel.hidden) notice.textContent = "Comments are now off. You can still copy your unsent comment."
    }
    composer.refreshOwn()
    toolbar()
    composer.wake()
    return allowComments
  }
  $("check-sign-in").addEventListener("click", () => void status())
  panel.addEventListener("submit", async (event) => {
    event.preventDefault()
    if (!event.isTrusted || event.submitter !== post || post.disabled || !text.value.trim()) return
    composer.stopDictation()
    busy = post.disabled = true
    composer.wake()
    notice.textContent = ""
    try {
      const editing = composer.isEditing()
      if (!editing && !await status()) {
        if (!ended && !stale && !signedOut && allowComments) notice.textContent = "Comments are unavailable. Your draft is still here. Try Post again."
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
      const response = await fetch(shareBase + "/__unbound/comment", {
        method: "POST", redirect: "manual", signal: AbortSignal.timeout(timeout), headers: { "Content-Type": "application/json", "X-Unbound-CSRF": csrf },
        body: JSON.stringify({ ...body, idempotencyKey, release, scope: frame.dataset.scope }),
      })
      if (needsSignIn(response)) { pauseForSignIn(); return }
      if ([404, 410].includes(response.status)) { endSession(); return }
      if (response.status === 403 || response.status === 409) {
        // Policy, active release, and CSRF can change between the status check and the write.
        await status()
        if (ended || signedOut || stale || !allowComments) return
      }
      if (response.status !== 204) {
        notice.textContent = response.status === 429
          ? "Too many comments right now. Your draft is still here. Try Post again later."
          : "Comment not sent. Your draft is still here. Try Post again."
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
  void status()
  setInterval(() => { if (!ended && !document.hidden) void status() }, 30_000)
}

const escape = (text) => text.replaceAll("&", "&amp;").replaceAll('"', "&quot;").replaceAll("<", "&lt;")

// Authority supplies a verified grant and the exact document URL. It must also
// send the shell's nonce-based CSP and enforce each write at the authority.
const json = value => JSON.stringify(value).replaceAll("<", "\\u003c")

export function namedShell(nonce, documentURL, release, state) {
  const { person, scope, share, shareBase } = state
  return `<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>Shared artifact</title><style nonce="${escape(nonce)}">
:root{color-scheme:light dark;--paper:#f9f9f7;--panel:#fff;--subtle:#f0efeb;--line:#e5e3dc;--ink:#1f1e1c;--muted:#5f5d57;--accent:#a73f1a;--main:#1a1918;--inverse:#fff;--ring:#2e4b9f}
@media(prefers-color-scheme:dark){:root{--paper:#0c0c0c;--panel:#212121;--subtle:#282828;--line:#414141;--ink:#f4f3f1;--muted:#c3c1be;--accent:#ed906a;--main:#f4f3f1;--inverse:#1a1918;--ring:#9ec1ff}}
*{box-sizing:border-box}[hidden]{display:none!important}
body{margin:0;font:1rem/1.25 system-ui,sans-serif;display:flex;flex-direction:column;height:100dvh;color:var(--ink);background:var(--paper)}
header{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:.5rem;min-height:60px;padding:.5rem 1rem;background:var(--panel);border-bottom:1px solid var(--line)}
header strong{display:block;font-size:.875rem;color:var(--ink);margin-bottom:2px}
#browser-save{display:block;margin-top:2px}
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
#renew{padding:.8rem 1rem;background:var(--panel);border-bottom:1px solid var(--line)}
#renew h2{font-size:1rem;margin:0 0 .4rem}
#renew p{margin:.2rem 0 .6rem;color:var(--muted);font-size:.9rem}
#renew-actions{display:flex;align-items:center;gap:.8rem;flex-wrap:wrap}
#renew a{color:var(--accent)}
#view{position:relative;flex:1;min-height:0;overflow:clip}
${composerCSS}
@media(max-width:360px){header{padding-inline:.75rem}}
@media(forced-colors:active){.primary{border:2px solid ButtonText}}
</style><header>
<div id="identity" role="status"><strong id="link-title">Shared with you</strong><span id="link-detail">Only people who were invited can open this.</span><span id="browser-save">Saved in this browser only. Your browser may delete saved work.</span></div>
<div id="instruction" role="status" hidden><strong>Tap a spot to place your comment</strong></div>
<button type="button" id="cancel" class="action" hidden>Cancel</button>
<button type="button" id="mine" aria-controls="comment" aria-expanded="false" hidden>Your comments</button>
<button type="button" id="add" class="primary" hidden>${chat}<span id="add-caption">Add comment</span></button></header>
<button type="button" id="whole" class="action" hidden>Comment on the whole page</button>
<p id="notice" role="status"></p>
<section id="renew" aria-live="polite" hidden><h2>Sign in again to continue</h2>
<p>Keep this tab open to keep any edits you haven’t saved.</p>
<div id="renew-actions"><a href="${escape(shareBase + "/")}" target="_blank" rel="noopener noreferrer">Sign in in a new tab</a>
<button type="button" id="check-sign-in">Check sign-in</button></div></section>
<main id="view"><div id="surface"></div></main>
${composerHTML}
<script nonce="${escape(nonce)}">const guestComposer = ${guestComposer}; const guestCommentStore = ${guestCommentStore};
${workspaceHost}
mountArtifact(document.getElementById("surface"), ${json({
    src: documentURL, person, scope, share, shareBase, sandbox: namedSandbox, timeout: statusTimeout,
  })});
(${interact})(${json(release)}, ${json(shareBase)}, ${statusTimeout})</script></html>`
}
