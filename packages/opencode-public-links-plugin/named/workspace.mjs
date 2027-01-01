// The sandboxed document uses the same asynchronous workspace API as Make.
export const namedSandbox = "allow-scripts allow-forms allow-modals allow-downloads"
export const workspaceSlot = "<!--unbound:named-workspace-->"
export const packedPolicy = "default-src 'none'; script-src 'unsafe-inline' blob:; style-src 'unsafe-inline'; img-src data:; media-src data:; font-src data:; connect-src data:; worker-src 'none'; base-uri 'none'; form-action 'none'"
export const packedHead = `<meta http-equiv="Content-Security-Policy" content="${packedPolicy}">`
export const namedDocumentLimit = 1_500_000
export const statusTimeout = 10_000

// The response header must apply namedSandbox, and the outer CSP must admit only
// this grant-checked document URL. The slot is part of the approved packed bytes.
export function injectWorkspace(approvedPackedHTML) {
  const start = typeof approvedPackedHTML === "string" ? approvedPackedHTML.indexOf(workspaceSlot) : -1
  if (start < packedHead.length ||
      approvedPackedHTML.slice(start - packedHead.length, start) !== packedHead ||
      approvedPackedHTML.indexOf(workspaceSlot, start + workspaceSlot.length) !== -1)
    throw new Error("This is not an approved packed document")
  const html = approvedPackedHTML.slice(0, start) + script + approvedPackedHTML.slice(start + workspaceSlot.length)
  if (new TextEncoder().encode(html).length > namedDocumentLimit)
    throw new Error("Named document exceeds the size limit")
  return html
}

function artifact() {
  if (parent === window) return
  const channel = new MessageChannel()
  let id = 0
  const waiting = new Map()
  channel.port1.onmessage = ({ data }) => {
    const entry = waiting.get(data?.id)
    if (!entry) return
    waiting.delete(data.id)
    clearTimeout(entry.timeout)
    if (data.ok) {
      if (entry.action === "load") channel.port1.postMessage({ action: "observed", id: data.id })
      entry.resolve(data.value)
    } else entry.reject(new Error(data.message || "Saved work is not available"))
  }
  const postMessage = (message) => new Promise((resolve, reject) => {
    if (!["load", "save"].includes(message?.stateAction)) return reject(new Error("Not available on a shared page"))
    const call = ++id
    const timeout = setTimeout(() => { waiting.delete(call); reject(new Error("Saved work is not available")) }, 12_000)
    waiting.set(call, { resolve, reject, timeout, action: message.stateAction })
    channel.port1.postMessage({ id: call, action: message.stateAction, json: message.json })
  })
  Object.defineProperty(window, "webkit", { configurable: true, value: { messageHandlers: { unboundAnswers: { postMessage } } } })
  parent.postMessage({ named: "workspace" }, "*", [channel.port2])
}

const script = `<script>(${artifact})()</script>`

function embed(holder, { src, person, scope, share, shareBase, sandbox, timeout }) {
  const frame = document.createElement("iframe")
  frame.id = "artifact"
  frame.dataset.viewer = person
  frame.dataset.scope = scope
  frame.title = "Shared artifact"
  frame.referrerPolicy = "no-referrer"
  frame.setAttribute("sandbox", sandbox)
  frame.setAttribute("allow", "microphone 'none'")
  let database, active, disconnected = false
  const opened = () => database ??= new Promise((resolve, reject) => {
    const req = indexedDB.open("unbound-private-shared-work", 1)
    req.onupgradeneeded = () => req.result.createObjectStore("workspace")
    req.onsuccess = () => resolve(req.result)
    req.onerror = () => reject(req.error)
    req.onblocked = () => reject(new Error("Saved work is busy"))
  })
  const record = async (mode, use) => {
    const tx = (await opened()).transaction("workspace", mode)
    const request = use(tx.objectStore("workspace"))
    return new Promise((resolve, reject) => {
      tx.oncomplete = () => resolve(request.result)
      tx.onabort = () => reject(tx.error)
    })
  }
  const stillInvited = async () => {
    const r = await fetch(shareBase + "/__unbound/status", {
      cache: "no-store", redirect: "error", signal: AbortSignal.timeout(timeout),
    })
    if (!r.ok) return false
    const status = await r.json()
    return status && status.viewer === person && status.scope === scope &&
      typeof status.release === "string" && typeof status.allowComments === "boolean"
  }
  const key = [person, share]
  const stateOf = stored => {
    if (stored === undefined) return { stamp: null, json: "null" }
    if (typeof stored === "string") return { stamp: "legacy", json: stored }
    if (!stored || typeof stored.stamp !== "string" || typeof stored.json !== "string") throw new Error("Invalid saved work")
    return stored
  }
  async function compareAndSave(expected, json) {
    const tx = (await opened()).transaction("workspace", "readwrite")
    const table = tx.objectStore("workspace")
    const get = table.get(key)
    const next = { stamp: crypto.randomUUID(), json }
    let updated = false
    return new Promise((resolve, reject) => {
      get.onsuccess = () => {
        try {
          const present = stateOf(get.result)
          if (present.stamp === expected.stamp && present.json === expected.json) {
            table.put(next, key)
            updated = true
          }
        } catch { tx.abort() }
      }
      tx.oncomplete = () => resolve(updated ? next : null)
      tx.onabort = () => reject(tx.error)
    })
  }
  const mount = (event) => {
    if (event.source !== frame.contentWindow || event.origin !== "null" ||
        disconnected || event.data?.named !== "workspace" || event.ports.length !== 1 || !frame.isConnected) return
    // Reply only to this document's dedicated port, not to its navigable WindowProxy.
    // The shell and document CSPs must also restrict the frame and its resources.
    active?.close()
    const port = active = event.ports[0]
    let writes = Promise.resolve()
    let readToConfirm, latestLoad, observed
    const reply = (id, ok, value) => {
      if (port === active && frame.isConnected) port.postMessage({ id, ok, ...(ok ? { value } : { message: value }) })
    }
    port.onmessage = ({ data }) => {
      if (port !== active || !frame.isConnected) return
      const id = data?.id
      if (!Number.isSafeInteger(id) || id < 1) return
      if (data?.action === "observed") {
        if (readToConfirm?.id === id) {
          observed = readToConfirm.state
          readToConfirm = undefined
        }
        return
      }
      if (data?.action === "load") {
        latestLoad = id
        readToConfirm = undefined
        const precedingWrites = writes
        void (async () => {
          if (frame.hidden || !await stillInvited()) throw new Error("not invited")
          await precedingWrites
          const state = stateOf(await record("readonly", store => store.get(key)))
          if (frame.hidden || port !== active || !frame.isConnected || id !== latestLoad) throw new Error("not available")
          // Only what the document actually received before its deadline can authorize a save.
          readToConfirm = { id, state }
          reply(id, true, state.json)
        })().catch(() => reply(id, false))
        return
      }
      if (data?.action !== "save") { reply(id, false); return }
      // A mounted document can write only its own device-local key. Do not
      // make a local save wait for a status fetch, an update, or sign-in.
      const write = writes.then(async () => {
        if (!observed) throw new Error("Saved work has not loaded. This edit is still in this tab.")
        // A save invalidates any older load whose reply isn't acknowledged yet.
        latestLoad = undefined
        readToConfirm = undefined
        if (typeof data.json !== "string" ||
            new TextEncoder().encode(data.json).length > 4 * 1024 * 1024) throw new Error("bad data")
        const decoded = JSON.parse(data.json)
        if (!decoded || typeof decoded !== "object" || Array.isArray(decoded)) throw new Error("bad data")
        const next = await compareAndSave(observed, data.json)
        if (!next) throw new Error("Saved work changed in another tab. This edit is still in this tab.")
        observed = next
      })
      writes = write.then(() => reply(id, true, true), error => reply(id, false, error?.message))
    }
  }
  addEventListener("message", mount)
  const disconnect = () => {
    disconnected = true
    active?.close()
    active = undefined
    removeEventListener("message", mount)
  }
  frame.addEventListener("unbound-ended", disconnect, { once: true })
  addEventListener("pagehide", event => { if (!event.persisted) disconnect() })
  frame.src = src
  holder.prepend(frame)
}
export const workspaceHost = `const mountArtifact = ${embed};`
