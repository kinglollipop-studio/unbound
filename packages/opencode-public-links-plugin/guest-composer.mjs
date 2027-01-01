// The shell owns drafts and posting. The opaque frame may suggest a placement, never a write.
export function guestComposer({ frame, allowed, busy, changed, dismissed, unsupportedPlacement = () => {}, dictation = true, localPlacement, own }) {
  const $ = id => document.getElementById(id)
  const [add, cancel, whole, surface, panel, words, label, heading, post, info] =
    ["add", "cancel", "whole", "surface", "comment", "words", "label", "comment-heading", "post", "comment-info"].map($)
  const phone = matchMedia("(max-width: 599px), (pointer: coarse) and (max-height: 599px)")
  const viewport = window.visualViewport
  const grip = $("move-comment"), mic = $("dictation"), micStatus = $("dictation-status")
  const Recognition = dictation && window.isSecureContext && (window.SpeechRecognition || window.webkitSpeechRecognition)
  mic.hidden = $("dictation-privacy").hidden = !Recognition
  let recognition, ending = false
  let armed, ready = false, deadline, current, retained, moving
  let frameLoaded = !!localPlacement, automaticFallback = false
  const markers = new Map()
  let wholeDraft = { text: "" }
  const receipt = $("sent-comment"), sentText = $("sent-text"), closeButton = $("cancel-draft")
  const mine = $("mine"), ownList = $("own-comments"), receiptState = $("comment-state"), receiptDetails = $("comment-receipt-details")
  const releaseNote = $("comment-release-note")
  const actions = $("own-actions"), retryCreate = $("retry-create"), retryEdit = $("retry-edit"), edit = $("edit-comment"), remove = $("delete-comment"), undos = $("comment-undos")
  const pendingDeletes = new Map(), deleteRetries = new Map(), deleteHolds = new Map(), retryAttempted = new Set()
  let authorStore, checkedPendingDeletes = false
  let preferred, drag, dockAway = false
  const send = localPlacement?.(acceptPlacement, openMarker) ?? ((action, attempt, replaces) =>
    frame.contentWindow?.postMessage({ channel: "unbound-guest-placement", action, attempt, replaces }, "*"))
  if (!localPlacement) {
    // MobileSafari can drop taps into the sandboxed frame unless the shell
    // observes touch input too. A passive listener leaves scrolling and
    // placement entirely with the frame.
    window.addEventListener("touchstart", () => {}, { capture: true, passive: true })
    window.addEventListener("message", event => {
      if (event.isTrusted && event.source === frame.contentWindow && event.origin === "null" &&
          event.data?.channel === "unbound-guest-placement") {
        if (event.data.ready === true) readyToPick(event.data.attempt)
        else if (typeof event.data.marker === "string") openMarker(event.data.marker)
        else acceptPlacement(event.data.attempt, event.data.point)
      }
    })
  }
  function discard(attempt) {
    if (attempt) send("discard", attempt)
  }
  function stopMoving() {
    const attempt = moving
    moving = undefined
    discard(attempt)
  }
  function hidePlacement() {
    const attempt = armed
    armed = undefined
    ready = false
    automaticFallback = false
    clearTimeout(deadline)
    discard(attempt)
    stopMoving()
  }
  function requestPlacement() {
    if (!armed || !allowed() || !frameLoaded) return
    const attempt = armed
    deadline = setTimeout(() => noPlacement(attempt), 500)
    send("arm", attempt)
    if (localPlacement) readyToPick(attempt)
  }
  function markInitialFrameLoaded() {
    if (frameLoaded) return
    frameLoaded = true
    requestPlacement()
  }
  function emptyDraft() {
    return current && current.sent === undefined && !current.editing && !current.ownKey &&
      !current.authorRecord && !current.pending && !current.list && !panel.hidden && !words.value
  }
  function canPlaceEmptyDraft() {
    return emptyDraft() && !recognition && !busy() && allowed() && label.value === (current.label ?? "")
  }
  function updatePlacement() {
    const canPlace = canPlaceEmptyDraft()
    if (automaticFallback && !canPlace) hidePlacement()
    if (!canPlace || !markers.has(current.id) || markers.get(current.id) !== current || localPlacement) {
      stopMoving()
    } else if (!moving) {
      moving = crypto.randomUUID()
      send("arm", moving, current.id)
    }
  }
  function readyToPick(attempt) {
    if (!armed || attempt !== armed || ready || !allowed() || frame.hidden) return
    if (automaticFallback) {
      if (!canPlaceEmptyDraft() || current !== wholeDraft) return
      automaticFallback = false
      current = undefined
      panel.hidden = true
      dismissed()
    }
    ready = true
    clearTimeout(deadline)
    changed()
  }
  function noPlacement(attempt) {
    if (!armed || attempt !== armed || !allowed()) return
    automaticFallback = true
    show(wholeDraft, false, true)
    unsupportedPlacement()
  }
  const nearbyLabel = value => typeof value === "string" && value.length <= 160
    ? value.replace(/\s+/g, " ").trim() : ""
  const pathPattern = /^(?:\d+(?:\/\d+)*)?:[a-z][a-z0-9-]*$/
  function preciseAnchor(point) {
    const keys = ["path", "dx", "dy", "signature"]
    const has = keys.map(key => Object.hasOwn(point, key))
    if (has.every(present => !present)) return {}
    if (!has.every(Boolean)) return null
    const { path, dx, dy, signature } = point
    if (typeof path !== "string" || path.length > 1024 || !pathPattern.test(path) ||
        ![dx, dy].every(n => Number.isFinite(n) && n >= 0 && n <= 1) ||
        typeof signature !== "string" || !/^[0-9a-f]{16}$/.test(signature)) return null
    return { path, dx, dy, signature }
  }
  function acceptPlacement(attempt, point) {
    const movingDraft = moving && attempt === moving && canPlaceEmptyDraft() ? current : undefined
    if (!(movingDraft || ready && armed && attempt === armed) || !allowed() || busy() || !frame.isConnected || frame.hidden) return
    if (point?.unavailable === true) {
      if (movingDraft) { stopMoving(); changed() }
      else {
        show(wholeDraft)
        unsupportedPlacement()
      }
      return
    }
    if (![point?.x, point?.y, point?.width, point?.height].every(Number.isFinite) || point.width <= 0 || point.height <= 0) return
    const precise = preciseAnchor(point)
    if (!precise) return
    const id = attempt
    const position = n => Math.min(1, Math.max(0, n))
    const size = n => Math.min(100000, Math.max(1, Math.round(n)))
    const draft = { id, text: "", label: nearbyLabel(point.label),
      anchor: { x: position(point.x), y: position(point.y), width: size(point.width), height: size(point.height), ...precise } }
    if (movingDraft) {
      moving = undefined
      if (retained === movingDraft) retained = undefined
      markers.delete(movingDraft.id)
      discard(movingDraft.id)
    } else {
      armed = undefined
    }
    // A whole-page retry must preserve its original anchor and upload key.
    if (!movingDraft && !wholeDraft.pending && wholeDraft.text) {
      Object.assign(draft, { text: wholeDraft.text, selection: wholeDraft.selection })
      wholeDraft = { text: "" }
    }
    markers.set(id, draft)
    show(draft, true)
  }
  frame.addEventListener("load", () => {
    // A frame navigation retires its marker buttons. An open draft keeps
    // its original anchor and upload key even if the document navigates.
    markers.clear()
    stopMoving()
    if (!frameLoaded) {
      markInitialFrameLoaded()
    } else if (armed) {
      // Refuse replies from the previous document even if its window is reused.
      hidePlacement()
      show(wholeDraft)
      unsupportedPlacement()
    }
  })
  // An eager iframe may have loaded before this script attached its listener.
  // The shell's own load cannot precede its initial eager iframe.
  if (document.readyState === "complete") markInitialFrameLoaded()
  else window.addEventListener("load", markInitialFrameLoaded, { once: true })
  function sizeField() {
    words.style.height = "0px"
    words.style.height = words.scrollHeight + (words.offsetHeight - words.clientHeight) + "px"
  }
  function layout() {
    if (panel.hidden) return
    const x = viewport?.offsetLeft ?? 0, y = viewport?.offsetTop ?? 0
    const w = viewport?.width ?? document.documentElement.clientWidth, h = viewport?.height ?? window.innerHeight
    panel.style.setProperty("--visible-width", w + "px")
    panel.style.setProperty("--visible-height", h + "px")
    panel.style.setProperty("--viewport-left", x + "px")
    panel.style.setProperty("--viewport-top", y + "px")
    const narrow = phone.matches || w < 480
    panel.classList.toggle("floating", !!preferred)
    panel.classList.toggle("docked", narrow && !preferred)
    panel.classList.toggle("docked-top", narrow && !preferred && dockAway)
    panel.classList.toggle("narrow", narrow)
    const panelHeight = panel.offsetHeight
    if (preferred) {
      // Keep the user's position; only clamp the rendering while the keyboard
      // or a smaller viewport covers it. It returns when space is available.
      panel.style.left = panel.style.top = ""
      panel.style.setProperty("--preferred-left", preferred.x + "px")
      panel.style.setProperty("--preferred-top", preferred.y + "px")
      panel.style.setProperty("--bar-height", panelHeight + "px")
      panel.classList.toggle("details-below", panel.getBoundingClientRect().top - y < 140)
    } else if (!narrow) {
      const box = surface.getBoundingClientRect(), panelWidth = panel.offsetWidth
      const anchor = current?.anchor
      const spotX = anchor ? box.left + anchor.x * box.width : w - 8
      const spotY = anchor ? box.top + anchor.y * box.height : box.top + 8
      const left = spotX + 24 + panelWidth <= x + w - 8 ? spotX + 24 : spotX - panelWidth - 24
      panel.style.left = Math.max(x + 8, Math.min(left, x + w - panelWidth - 8)) + "px"
      const top = Math.max(y + 8, Math.min(spotY - 18, y + h - panelHeight - 8))
      panel.style.top = top + "px"
      panel.classList.toggle("details-below", top - y < 140)
    } else {
      panel.style.left = ""
      panel.style.top = ""
    }
  }
  function wake() {
    const viewing = current?.sent !== undefined
    const editing = !!current?.editing
    const row = current?.ownKey ? storedRow(current.ownKey) ?? current.authorRecord : current?.authorRecord
    if (current && row) current.authorRecord = row
    const writable = rowActionsEnabled(row)
    const pendingCreate = row?.pending?.operation === "create" && !row?.commentID
    const canRetryCreate = pendingCreate && !heldCreate(row) && !!row.release &&
      row.release === own.release && row.release === currentRelease() && !!own?.createEnabled?.()
    let canSubmit = false
    if (editing) canSubmit = !!row && writable
    else if (pendingCreate) canSubmit = !viewing && !!allowed() && canRetryCreate
    else if (current?.ownKey) canSubmit = !!own?.mutateEnabled?.()
    else canSubmit = !!own?.createEnabled?.() || !!own?.legacyEnabled?.() || !!current?.legacyAttempted
    words.readOnly = label.readOnly = busy()
    post.hidden = viewing
    post.disabled = viewing || busy() || !words.value.trim() || !canSubmit
    post.setAttribute("aria-label", editing ? "Save comment" : "Post comment")
    actions.hidden = !current?.ownKey || !viewing || !own?.visible() || (!row?.commentID && !canRetryCreate)
    const deleting = row?.pending?.operation === "delete"
    const undo = deleting && pendingDeletes.has(current?.ownKey)
    retryCreate.hidden = !viewing || !canRetryCreate || deleting
    retryCreate.disabled = busy()
    edit.hidden = deleting || pendingCreate
    edit.disabled = !writable || busy()
    retryEdit.hidden = !viewing || row?.pending?.operation !== "edit" || !row?.draft || deleting || pendingCreate
    retryEdit.disabled = !writable || busy()
    remove.hidden = pendingCreate
    remove.textContent = undo ? "Undo" : "Delete"
    remove.disabled = !undo && (!writable || busy() || deleting && !row.pending.failed)
    updateReleaseNote(row)
    mic.hidden = viewing || !Recognition
    mic.disabled = viewing || busy() || !allowed()
    info.hidden = viewing || !!Recognition && !!words.value && details.hidden
    if (mic.disabled && recognition) stopDictation()
    updatePlacement()
  }
  function speechStatus(message = "") {
    micStatus.textContent = message
    mic.setAttribute("aria-pressed", String(!!recognition))
    mic.setAttribute("aria-label", recognition ? "Stop dictation" : "Start dictation")
  }
  function stopDictation() {
    const active = recognition
    recognition = undefined
    ending = false
    speechStatus()
    try { active?.abort() } catch {}
  }
  mic.addEventListener("click", () => {
    if (!Recognition || mic.disabled) return
    if (recognition) {
      if (!ending) {
        ending = true
        try { recognition.stop() } catch { stopDictation() }
      }
      return
    }
    try {
      const speech = recognition = new Recognition()
      updatePlacement()
      const prefix = words.value
      speech.continuous = true
      speech.interimResults = true
      speech.lang = navigator.language || document.documentElement.lang
      speechStatus("Starting dictation…")
      speech.onstart = () => { if (recognition === speech) speechStatus("Listening…") }
      speech.onresult = event => {
        if (recognition !== speech) return
        const transcript = Array.from(event.results, result => result[0]?.transcript.trim()).filter(Boolean).join(" ")
        words.value = (prefix + (prefix && !/\s$/.test(prefix) && transcript ? " " : "") + transcript).slice(0, words.maxLength)
        // Avoid leaving half a Unicode character at the comment limit.
        if (words.value.length === words.maxLength && /[\uD800-\uDBFF]$/.test(words.value)) words.value = words.value.slice(0, -1)
        sizeField()
        layout()
        wake()
        if (words.value.length === words.maxLength && !ending) {
          ending = true
          try { speech.stop() } catch { stopDictation() }
        }
      }
      speech.onerror = event => {
        if (recognition !== speech) return
        recognition = undefined
        ending = false
        const permission = event.error === "not-allowed" || event.error === "service-not-allowed"
        speechStatus(permission ? "Microphone access was not allowed."
          : event.error === "no-speech" ? "No speech heard." : "Dictation is unavailable.")
        updatePlacement()
      }
      speech.onend = () => { if (recognition === speech) { recognition = undefined; ending = false; speechStatus(); updatePlacement() } }
      // Safari needs this in the user gesture, before any asynchronous work.
      speech.start()
    } catch {
      recognition = undefined
      ending = false
      speechStatus("Dictation is unavailable.")
      updatePlacement()
    }
  })
  addEventListener("pagehide", stopDictation)
  function select(event) {
    if (!allowed() || busy()) return
    dismissed()
    if (retained) { show(retained); return }
    panel.hidden = true
    armed = crypto.randomUUID()
    requestPlacement()
    changed()
    // A keyboard activation keeps Cancel and the whole-page action first in
    // tab order; focus can then enter the frame for ordinary keyboard scroll.
    const focus = event.detail ? frame : cancel
    focus.focus({ preventScroll: true })
  }
  function keepDraft() {
    if (!current || current.sent !== undefined) return
    current.text = words.value
    current.label = label.value
    current.selection = [words.selectionStart, words.selectionEnd, words.selectionDirection]
    const row = current.ownKey ? storedRow(current.ownKey) ?? current.authorRecord : current.authorRecord
    if (current.editing && row) {
      const baseline = row.draft ?? row.pending?.text ?? row.text
      if (words.value !== baseline) {
        if (row.pending?.operation === "edit" && words.value.trim() && own?.mutateEnabled?.()) {
          let updated
          try { updated = store().setDraft(current.ownKey, words.value) } catch { updated = undefined }
          const settled = updated && (updated.draft === words.value ||
            updated.draft === undefined && words.value.trim() ===
              (updated.pending?.operation === "edit" ? updated.pending.text : updated.text).trim())
          if (settled) {
            current.authorRecord = updated
            if (retained === current) retained = undefined
            current.editing = false
            current.sent = row.pending.text
            return
          }
        }
        retained = current
      } else {
        if (retained === current) retained = undefined
        current.editing = false
        current.sent = row.pending?.operation === "edit" ? row.pending.text : row.text
      }
      return
    }
    if (current.ownKey && row?.pending?.operation === "create" && !row.commentID) {
      if (!heldCreate(row) && current.text.trim() !== row.pending.text.trim()) {
        try {
          const updated = store().setDraft(current.ownKey, current.text.trim() ? current.text : null)
          if (updated) current.authorRecord = updated
        } catch { /* keep the exact pending envelope when storage is unavailable */ }
      }
      if (current === wholeDraft) wholeDraft = { text: "" }
      if (retained === current) retained = undefined
      return
    }
    if (current.text.trim() || current.ownKey) retained = current
    else {
      if (retained === current) retained = undefined
      current.pending = undefined
      if (current.id) {
        markers.delete(current.id)
        discard(current.id)
      }
    }
  }
  function show(draft, newPoint = false, keepAttempt = false) {
    if (!keepAttempt) hidePlacement()
    stopDictation()
    current = draft
    dockAway = !!draft.dockAway
    panel.hidden = false
    const viewing = draft.sent !== undefined
    receipt.hidden = !viewing
    sentText.textContent = viewing ? draft.sent : ""
    ownList.hidden = true
    ownList.replaceChildren()
    mine?.setAttribute("aria-expanded", String(!!draft.list))
    sentText.hidden = !!draft.list
    receiptDetails.hidden = !draft.authorRecord?.createdAt
    if (!receiptDetails.hidden) {
      const row = draft.authorRecord, time = document.createElement("time")
      time.dateTime = row.createdAt
      time.textContent = displayTime(row)
      receiptDetails.replaceChildren(time, document.createTextNode(" · " + (row.anchor ? row.anchor.label || "Pinned comment" : "Whole page")))
    }
    receiptState.textContent = draft.list ? "Your comments" : draft.result || (draft.authorRecord ? ownState(draft.authorRecord) : "Sent")
    updateReleaseNote(draft.authorRecord)
    words.hidden = heading.hidden = viewing
    words.value = viewing ? "" : draft.text
    label.value = draft.label ?? ""
    label.hidden = viewing || draft.editing || !draft.anchor
    heading.textContent = draft.editing ? "Edit comment" : draft.anchor ? "Add comment" : "Comment on the whole page"
    closeButton.setAttribute("aria-label", viewing ? "Close sent comment" : "Close comment")
    showInfo(false)
    changed()
    sizeField()
    layout()
    if (newPoint && draft.anchor && panel.classList.contains("docked")) {
      const box = surface.getBoundingClientRect()
      const spot = box.top + draft.anchor.y * box.height
      dockAway = draft.dockAway = spot >= panel.getBoundingClientRect().top - 8
      if (dockAway) layout()
    }
    wake()
    if (viewing) {
      sentText.scrollTop = 0
      closeButton.focus({ preventScroll: true })
    } else {
      words.focus({ preventScroll: true })
      if (draft.selection) words.setSelectionRange(...draft.selection)
    }
  }
  function openMarker(id) {
    if (busy() || !frame.isConnected || frame.hidden) return
    const record = markers.get(id)
    if (!record) return
    if (current === record && !panel.hidden) {
      if (emptyDraft()) words.focus({ preventScroll: true })
      else close()
      return
    }
    keepDraft()
    dismissed()
    if (record.ownKey && record.sent !== undefined) openOwn(record.ownKey, record)
    else show(record)
  }
  function close() {
    stopDictation()
    hidePlacement()
    keepDraft()
    current = undefined
    panel.hidden = true
    receipt.hidden = true
    sentText.textContent = ""
    receiptDetails.replaceChildren()
    ownList.replaceChildren()
    mine?.setAttribute("aria-expanded", "false")
    drag = undefined
    showInfo(false)
    dismissed()
    changed()
    if (!add.hidden) add.focus({ preventScroll: true })
  }
  function confirm(text) {
    if (!current) return
    current.pending = retained = undefined
    current.sent = text
    if (!current.id) wholeDraft = { text: "" }
    words.value = ""
    close()
  }
  function postKey(body) {
    if (!current || current.sent !== undefined) return
    const draft = JSON.stringify(body)
    if (current.pending?.draft !== draft) current.pending = { draft, id: crypto.randomUUID() }
    return current.pending.id
  }
  function store() {
    if (authorStore) return authorStore
    let storage
    try { storage = window.localStorage } catch { throw new Error("Comment storage is unavailable.") }
    return authorStore = guestCommentStore(own.prefix, storage, crypto)
  }
  function storedRow(key) { try { return key ? store().get(key) : undefined } catch { return undefined } }
  const displayTime = row => new Date(row.createdAt).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" })
  const currentRelease = () => own?.currentRelease?.() ?? own?.release
  const heldCreate = row => row?.pending?.operation === "create" && !row.commentID &&
    (!row.release || row.release !== currentRelease() || row.release !== own?.release)
  const unprovenRow = row => !!row?.commentID && !row.release
  const ownState = row => {
    if (row.pending?.operation === "delete") return "Not deleted yet"
    if (row.pending?.operation === "create") return heldCreate(row) ? "Held draft" : "Not saved yet"
    if (row.pending?.operation === "edit") return "Not saved yet"
    return "Sent"
  }
  const markerFor = key => [...markers.values()].find(marker => marker.ownKey === key)
  const unprovenNote = "Saved before release tracking. Edit and delete are unavailable."
  const heldNote = "Held draft from an earlier release. Start a new comment to post it."
  const rowActionsEnabled = row => !!row?.commentID && !!row?.release && !!own?.mutateEnabled?.()
  function updateReleaseNote(row) {
    if (!releaseNote) return
    let note = ""
    if (row?.conflictRevision !== undefined) note = "This comment changed. Delete again to remove it."
    else if (unprovenRow(row)) note = unprovenNote
    else if (row?.pending?.operation === "create" && heldCreate(row)) note = heldNote
    else if (row?.draft) note = row.pending?.operation === "edit"
      ? `Draft: ${row.draft}. Retry the earlier edit before saving different words.`
      : `Draft: ${row.draft}.`
    releaseNote.hidden = !note
    releaseNote.textContent = note
  }
  function openOwn(key, draft = markerFor(key), result) {
    if (!own?.visible()) return
    const row = storedRow(key)
    if (!row) return
    draft ??= { ownKey: key }
    draft.ownKey = key
    draft.authorRecord = row
    draft.sent = row.pending?.operation === "edit" ? row.pending.text : row.text
    draft.result = result
    draft.editing = false
    draft.list = undefined
    if (retained === draft) retained = undefined
    show(draft)
  }
  function openMine() {
    if (busy() || !own?.visible()) return
    if (current?.list && !panel.hidden) return close()
    let rows
    try { rows = store().list() } catch { return }
    if (!rows.length) return
    keepDraft()
    show({ list: true, sent: "", text: "" })
    renderMine(rows)
  }
  function renderMine(rows) {
    ownList.hidden = false
    ownList.replaceChildren()
    for (const row of rows) {
      const button = document.createElement("button"), state = document.createElement("small"),
        words = document.createElement("span")
      button.type = "button"
      state.append(ownState(row) + (row.anchor ? "" : " · Whole page"))
      if (row.createdAt) {
        const date = document.createElement("time")
        date.dateTime = row.createdAt
        date.textContent = displayTime(row)
        state.append(" ", date)
      }
      words.textContent = row.pending?.operation === "edit" ? row.pending.text : row.text
      button.append(state, words)
      if (row.draft) {
        const alternate = document.createElement("span")
        alternate.textContent = "Draft: " + row.draft
        button.append(alternate)
      }
      button.addEventListener("click", () => openOwn(row.key))
      ownList.append(button)
    }
    layout()
  }
  function refreshOwn() {
    if (!mine || !own) return
    if (!own.visible()) {
      mine.hidden = true
      undos.hidden = true
      if (current?.list || current?.ownKey && current.sent !== undefined) close()
      return
    }
    undos.hidden = false
    try {
      const rows = store().list()
      mine.hidden = !rows.length
      if (retained && !current && retained.ownKey) {
        const retainedRow = storedRow(retained.ownKey)
        if (retainedRow?.pending?.operation === "create") {
          if (heldCreate(retainedRow) || retainedRow.commentID) retained = undefined
        } else if (!retainedRow && !retained.editing) retained = undefined
      }
      if (own.mutateEnabled?.() && !checkedPendingDeletes) {
        checkedPendingDeletes = true
        scheduleDeleteRetries(rows)
      }
      if (current?.ownKey) {
        const fresh = storedRow(current.ownKey)
        if (fresh) current.authorRecord = fresh
      }
    } catch { mine.hidden = true }
  }
  function cancelDeleteRetry(key) {
    for (const timers of [deleteRetries, deleteHolds]) {
      const timer = timers.get(key)
      if (timer === undefined) continue
      clearTimeout(timer)
      timers.delete(key)
    }
  }
  // Without Web Locks no automatic dispatch is safe. After the original
  // deadline, hold just the expired local delete so its row stays manually
  // retryable instead of leaving Delete disabled forever.
  function holdDelete(key, operationID, { notice = true } = {}) {
    try {
      if (!own?.mutateEnabled?.()) return
      const row = storedRow(key)
      const p = row?.pending
      if (p?.operation !== "delete" || p.operationID !== operationID) return
      if (!row.release || row.release !== p.release) return
      const held = store().fail(key, operationID, { retryable: true })
      if (held?.pending?.operationID !== operationID || !held.pending.failed) return
      if (current?.ownKey === key) openOwn(key)
      else if (current?.list) renderMine(store().list())
      if (notice) own.inform("Could not delete the comment. It is still here.")
      wake()
      changed()
    } catch { /* keep the held local row when storage is unavailable */ }
  }
  function scheduleDeleteHold(row) {
    const p = row.pending
    if (p?.operation !== "delete" || p.failed || pendingDeletes.has(row.key) || deleteHolds.has(row.key)) return
    if (!row.release || row.release !== p.release || !own?.mutateEnabled?.()) return
    const wait = p.sending || Date.now() >= p.dueAt ? 0 : p.dueAt - Date.now() + 5
    if (wait === 0) { holdDelete(row.key, p.operationID); return }
    const timer = setTimeout(() => {
      deleteHolds.delete(row.key)
      holdDelete(row.key, p.operationID)
    }, wait)
    deleteHolds.set(row.key, timer)
  }
  function scheduleDeleteRetries(rows) {
    if (!own?.mutateEnabled?.()) return
    const locks = !!globalThis.navigator?.locks
    for (const row of rows) {
      const p = row.pending
      if (p?.operation !== "delete" || pendingDeletes.has(row.key)) continue
      if (!row.release || row.release !== p.release) continue
      if (!locks) { scheduleDeleteHold(row); continue }
      if (retryAttempted.has(row.key)) continue
      if (p.failed && p.retryable !== true) continue
      if (p.retryTaken || deleteRetries.has(row.key)) continue
      const wait = p.sending || p.failed || Date.now() >= p.dueAt ? 0 : p.dueAt - Date.now() + 5
      retryAttempted.add(row.key)
      const timer = setTimeout(() => {
        deleteRetries.delete(row.key)
        if (own.mutateEnabled?.()) void commitDelete(row.key, { retry: true })
      }, Math.max(0, wait))
      deleteRetries.set(row.key, timer)
    }
  }
  async function deliver(row, keepalive = false) {
    const { pending } = row
    const { operation, operationID, release, text, anchor, expectedRevision } = pending
    const response = await fetch(own.endpoint, {
      method: "POST", redirect: own.redirect, keepalive, signal: AbortSignal.timeout(10_000),
      headers: { "Content-Type": "application/json", "X-Unbound-CSRF": own.csrf() ?? "" },
      body: JSON.stringify({ operation, operationID, receipt: row.receipt, release,
        ...(own.scope && { scope: own.scope }),
        ...(row.commentID && { commentID: row.commentID, expectedRevision }),
        ...(text !== undefined && { text }), ...(anchor && { anchor }),
      }),
    })
    const marked = response.status === 404 && response.headers.get("X-Unbound-Comment-Write") === "2"
    const json = response.headers.get("Content-Type")?.startsWith("application/json")
    let answer
    if (json) { try { answer = await response.json() } catch { answer = undefined } }
    if (!response.ok) return { status: response.status, marked, ...(answer !== undefined && { answer }) }
    if (!json || answer === undefined) return { status: response.status, marked }
    return { answer, status: response.status, marked }
  }
  function usesOwn() {
    if (!current || current.sent !== undefined) return false
    if (current.editing || current.ownKey) return true
    if (current.legacyAttempted || current.legacyKey) return false
    return !!own?.createEnabled?.()
  }
  function isFreshCreate() {
    return !!current && current.sent === undefined && !current.editing && !current.ownKey
  }
  function legacyKey(body) {
    if (!current) return
    if (current.stagedKey) { current.legacyKey = current.stagedKey; return current.stagedKey }
    return postKey(body)
  }
  function markLegacyFetch() { if (current) current.legacyAttempted = true }
  function confirmLegacy(text) {
    const stagedKey = current?.stagedKey
    if (stagedKey) { try { store().dropCreate(stagedKey, stagedKey) } catch { /* keep the draft if storage is unavailable */ } }
    confirm(text)
  }
  async function submitOwn(body) {
    const draft = current
    if (!draft) return false
    const editing = !!draft.editing
    const message = editing ? "Could not save changes. Your draft is still here." :
      "Could not confirm delivery. Your draft is still here. Try Post again."
    try {
      const active = await own.verify()
      if (!active) { own.inform(message); return false }
      if (editing) {
        if (!draft.ownKey || !own.mutateEnabled?.()) { own.inform(message); return false }
        const row = storedRow(draft.ownKey)
        if (!row?.commentID) { own.inform(message); return false }
        if (!row.release) { own.inform(unprovenNote); return false }
        const pendingEdit = row.pending?.operation === "edit" ? row.pending : undefined
        if (pendingEdit && body.text.trim() !== pendingEdit.text.trim()) {
          let updated
          try { updated = store().setDraft(draft.ownKey, body.text) }
          catch { own.inform(message); return false }
          draft.authorRecord = updated
          draft.text = body.text
          if (retained === draft) retained = undefined
          own.inform("Kept as a draft. Retry the earlier edit before saving different words.")
          return false
        }
        let staged
        if (pendingEdit) staged = row
        else {
          try { staged = store().stageEdit(draft.ownKey, { text: body.text, release: row.release }) }
          catch { own.inform(message); return false }
          if (staged.pending?.operation !== "edit" || staged.pending.text.trim() !== body.text.trim()) {
            own.inform("Retry the pending edit before saving different words.")
            return false
          }
        }
        draft.ownKey = staged.key
        const outcome = await deliver(staged)
        const saved = outcome.answer?.status === "current" && store().confirm(staged.key, staged.pending.operationID, outcome.answer)
        if (!saved) { own.inform(message); return false }
        if (!own.visible()) return false
        openOwn(staged.key, draft, "Saved")
        return "saved"
      }
      const row = draft.ownKey ? storedRow(draft.ownKey) : undefined
      if (draft.ownKey && !row) {
        if (draft.legacyAttempted) return "legacy"
        own.inform(message); return false
      }
      if (row) {
        if (row.pending?.operation !== "create" || row.commentID) { own.inform(message); return false }
        if (heldCreate(row) || row.release !== own.release || row.release !== currentRelease()) {
          own.inform(heldNote); return false
        }
        if (!own.createEnabled?.()) { own.inform(message); return false }
        if (row.pending.text.trim() !== body.text.trim()) {
          own.inform("Retry the pending comment before posting different words.")
          return false
        }
        const outcome = await deliver(row)
        const saved = outcome.answer?.status === "current" && store().confirm(row.key, row.pending.operationID, outcome.answer)
        if (!saved) { own.inform(message); return false }
        if (!own.visible()) return false
        confirm(body.text)
        return "sent"
      }
      if (!own.createEnabled?.()) {
        if (own.legacyEnabled?.() || own.legacyCreateEnabled?.()) {
          if (!draft.legacyKey) {
            try { draft.legacyKey = crypto.randomUUID() } catch { draft.legacyKey = undefined }
          }
          return "legacy"
        }
        own.inform("This page changed. Reload it before commenting.")
        return false
      }
      let operationID = draft.stagedKey
      if (!operationID) {
        try { operationID = crypto.randomUUID() } catch { operationID = undefined }
      }
      if (!operationID) { own.inform(message); return false }
      draft.stagedKey = operationID
      let staged
      try {
        staged = store().stageCreate({ ...body, release: own.release, operationID })
      } catch {
        if (own.legacyCreateEnabled?.()) { draft.legacyKey = operationID; return "legacy" }
        own.inform(message); return false
      }
      draft.ownKey = staged.key
      const outcome = await deliver(staged)
      const saved = outcome.answer?.status === "current" && store().confirm(staged.key, staged.pending.operationID, outcome.answer)
      if (!saved) { own.inform(message); return false }
      if (!own.visible()) return false
      confirm(body.text)
      return "sent"
    } catch {
      own.inform(message)
      return false
    } finally {
      if (draft?.ownKey) { const fresh = storedRow(draft.ownKey); if (fresh) draft.authorRecord = fresh }
      refreshOwn(); changed()
    }
  }
  function editOwn() {
    if (!current?.ownKey || busy()) return
    const row = storedRow(current.ownKey)
    if (!row?.commentID || row.pending?.operation === "delete" && !row.pending.failed) return
    if (unprovenRow(row)) { own.inform(unprovenNote); return }
    if (!own?.mutateEnabled?.() || !row.release) return
    const record = current
    record.authorRecord = row
    record.text = row.draft ?? row.pending?.text ?? row.text
    record.sent = undefined
    record.editing = true
    show(record)
  }
  function retryPendingEdit() {
    if (!current?.ownKey || busy()) return
    const row = storedRow(current.ownKey)
    if (!row?.commentID || row.pending?.operation !== "edit" || unprovenRow(row) || !own?.mutateEnabled?.() || !row.release) return
    const record = current
    record.authorRecord = row
    record.text = row.pending.text
    record.sent = undefined
    record.editing = true
    show(record)
  }
  function retryPendingCreate() {
    if (!current?.ownKey || busy()) return
    const row = storedRow(current.ownKey)
    if (row?.commentID || row?.pending?.operation !== "create") return
    if (heldCreate(row) || !row.release || row.release !== own.release || row.release !== currentRelease() || !own?.createEnabled?.()) return
    const record = current
    record.authorRecord = row
    record.text = row.pending.text
    record.anchor = row.anchor && { ...row.anchor }
    record.label = row.anchor?.label ?? ""
    record.sent = undefined
    record.result = undefined
    record.editing = false
    record.list = undefined
    if (retained === record) retained = undefined
    show(record)
  }
  function hideUndo(key) {
    const timer = pendingDeletes.get(key)
    if (!timer) return
    const focused = timer.element.contains(document.activeElement)
    clearTimeout(timer.timeout)
    timer.element.remove()
    pendingDeletes.delete(key)
    if (focused && panel.hidden && !add.hidden) add.focus({ preventScroll: true })
  }
  function restorePin(key) {
    const marker = markerFor(key)
    if (marker) send("restore", marker.id)
  }
  function undoOwn(key) {
    try {
      if (!store().undoDelete(key)) return
      cancelDeleteRetry(key)
      hideUndo(key)
      restorePin(key)
      if (current?.ownKey === key) openOwn(key)
      else if (current?.list) renderMine(store().list())
      own.inform("Comment restored.")
      refreshOwn()
    } catch { own.inform("Could not undo the deletion.") }
  }
  function deleteOwn() {
    if (!current?.ownKey || busy()) return
    const key = current.ownKey
    if (pendingDeletes.has(key)) { undoOwn(key); return }
    if (!own?.mutateEnabled?.()) return
    try {
      const existing = storedRow(key)
      if (!existing?.commentID) return
      if (unprovenRow(existing)) { own.inform(unprovenNote); return }
      if (!rowActionsEnabled(existing)) return
      cancelDeleteRetry(key)
      const row = store().stageDelete(key, { release: existing.release })
      if (!row?.pending) return
      const marker = markerFor(key)
      if (marker) send("hide", marker.id)
      close()
      const element = document.createElement("div"), undo = document.createElement("button")
      undo.type = "button"
      undo.textContent = "Undo"
      element.append("Deleting comment…", undo)
      undo.addEventListener("click", event => { if (event.isTrusted) undoOwn(key) })
      undos.append(element)
      const timeout = setTimeout(() => void commitDelete(key), Math.max(0, row.pending.dueAt - Date.now()))
      pendingDeletes.set(key, { element, timeout })
      undo.focus({ preventScroll: true })
    } catch { own.inform("Could not delete the comment. It is still here.") }
  }
  async function commitDelete(key, { retry = false, leaving = false } = {}) {
    hideUndo(key)
    cancelDeleteRetry(key)
    let row
    let failureNotice = "Could not delete the comment. It is still here."
    try {
      if (retry) {
        row = storedRow(key)
        if (row?.pending?.operation !== "delete") return
        if (!row.release || row.release !== row.pending.release) return
        const verified = await own.verify()
        if (!verified) {
          if (own.mutateEnabled?.() && row.release === row.pending.release) {
            holdDelete(key, row.pending.operationID)
            restorePin(key)
          }
          return
        }
        if (!own.mutateEnabled?.() || row.release !== row.pending.release) return
        row = await store().takeDeleteRetry(key)
        if (!row?.pending) return
      } else {
        row = storedRow(key)
        if (row?.pending?.operation !== "delete") return
        if (!row.release || row.release !== row.pending.release) { own.inform(failureNotice); return }
        row = store().markDeleteSending(key, row.pending.operationID)
        if (!row?.pending) return
      }
      let fresh = true
      if (retry) fresh = true
      else if (leaving) fresh = !!own.mutateEnabled?.() && row.release === row.pending.release
      else fresh = await own.verify()
      const dispatch = fresh && own.mutateEnabled?.() && row.release === row.pending.release
      const outcome = dispatch ? await deliver(row, leaving) : {}
      const removed = outcome.answer?.status === "deleted" && store().confirm(key, row.pending.operationID, outcome.answer) ||
        outcome.status === 404 && outcome.marked && !leaving && await own.verify() && own.mutateEnabled?.() &&
          row.release === row.pending.release && store().confirmAbsent(key, row.pending.operationID)
      if (removed) {
        const marker = markerFor(key)
        if (marker) { markers.delete(marker.id); discard(marker.id) }
        if (current?.ownKey === key) close()
        if (current?.list) {
          const rows = store().list()
          if (rows.length) renderMine(rows)
          else close()
        }
        own.inform("Comment deleted.")
        return
      }
      const conflict = outcome.status === 409 && outcome.answer && typeof outcome.answer === "object" &&
        !Array.isArray(outcome.answer) && Object.keys(outcome.answer).length === 1 &&
        Number.isSafeInteger(outcome.answer.revision) && outcome.answer.revision > row.pending.expectedRevision
      if (conflict && store().refuseDelete(key, row.pending.operationID,
        { retryable: false, revision: outcome.answer.revision })) {
        failureNotice = "This comment changed. Delete again to remove it."
      } else if (outcome.status !== undefined) {
        const retryable = fresh && (!outcome.status || outcome.status >= 500 || outcome.status === 404)
        const refused = store().refuseDelete(key, row.pending.operationID, { retryable })
        if (!refused) store().fail(key, row.pending.operationID, { retryable })
      } else {
        store().fail(key, row.pending.operationID, { retryable: fresh })
      }
    } catch {
      if (row?.pending) try { store().fail(key, row.pending.operationID, { retryable: true }) } catch { /* keep the stored operation */ }
    } finally { refreshOwn(); changed() }
    restorePin(key)
    if (!leaving) own.inform(failureNotice)
  }
  mine?.addEventListener("click", openMine)
  retryCreate.addEventListener("click", retryPendingCreate)
  retryEdit.addEventListener("click", retryPendingEdit)
  edit.addEventListener("click", editOwn)
  remove.addEventListener("click", event => { if (event.isTrusted) deleteOwn() })
  addEventListener("pagehide", () => {
    for (const key of pendingDeletes.keys()) void commitDelete(key, { leaving: true })
  })
  const tryClose = () => { if (!busy()) close() }
  add.addEventListener("click", select)
  cancel.addEventListener("click", tryClose)
  closeButton.addEventListener("click", tryClose)
  whole.addEventListener("click", () => show(wholeDraft))
  panel.addEventListener("pointerdown", event => {
    if (!event.isPrimary || event.button !== 0 ||
        (event.target.closest("button,textarea,input,.comment-details,#sent-text,#own-comments") && !grip.contains(event.target))) return
    const box = panel.getBoundingClientRect()
    drag = { id: event.pointerId, x: event.clientX - box.left, y: event.clientY - box.top }
    // Avoid a focus change: dragging shouldn't dismiss the keyboard or select text.
    event.preventDefault()
    panel.setPointerCapture(event.pointerId)
  })
  panel.addEventListener("pointermove", event => {
    if (event.pointerId !== drag?.id) return
    drag.moved = true
    preferred = { x: event.clientX - drag.x, y: event.clientY - drag.y }
    layout()
  })
  function finishDrag(event) {
    // Remember the on-screen position, not an unreachable point past the edge.
    if (event.pointerId !== drag?.id) return
    if (drag.moved) {
      const box = panel.getBoundingClientRect()
      preferred = { x: box.left, y: box.top }
    }
    drag = undefined
  }
  panel.addEventListener("pointerup", finishDrag)
  panel.addEventListener("pointercancel", finishDrag)
  panel.addEventListener("lostpointercapture", finishDrag)
  grip.addEventListener("keydown", event => {
    const offset = { ArrowLeft: [-12, 0], ArrowRight: [12, 0], ArrowUp: [0, -12], ArrowDown: [0, 12] }[event.key]
    if (!offset) return
    event.preventDefault()
    const box = panel.getBoundingClientRect()
    preferred = { x: box.left + offset[0], y: box.top + offset[1] }
    layout()
    const actual = panel.getBoundingClientRect()
    preferred = { x: actual.left, y: actual.top }
  })
  words.addEventListener("input", () => {
    if (recognition) stopDictation()
    sizeField(); layout(); wake()
  })
  label.addEventListener("input", updatePlacement)
  const details = $("comment-details")
  function showInfo(show) {
    details.hidden = !show
    info.setAttribute("aria-expanded", String(show))
    wake()
    layout()
  }
  info.addEventListener("click", () => showInfo(details.hidden))
  document.addEventListener("keydown", event => {
    if (event.key === "Escape" && (!panel.hidden || armed)) tryClose()
  })
  viewport?.addEventListener("resize", layout)
  viewport?.addEventListener("scroll", layout)
  window.addEventListener("resize", layout)
  const commentAnchor = () => {
    const nearby = nearbyLabel(label.value)
    return current?.anchor && { ...current.anchor, ...(nearby && { label: nearby }) }
  }
  return { close, confirm, postKey, hidePlacement, stopDictation, wake, anchor: commentAnchor,
    picking: () => !!armed && !automaticFallback, ready: () => ready, hasDraft: () => !!retained,
    refreshOwn, submitOwn, usesOwn, isEditing: () => !!current?.editing, isFreshCreate,
    legacyKey, markLegacyFetch, confirmLegacy }
}

const icon = (path, size) => `<svg aria-hidden="true" width="${size}" height="${size}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.85" stroke-linecap="round" stroke-linejoin="round"><path d="${path}"/></svg>`
export const chat = icon("M6.5 18H6a3.6 3.6 0 0 1-3.6-3.6V7A3.6 3.6 0 0 1 6 3.4h12A3.6 3.6 0 0 1 21.6 7v7.4A3.6 3.6 0 0 1 18 18h-6.2l-5.3 3.5ZM7 8.6h10M7 13h6", 17)

export const composerHTML = `<div id="comment-undos" role="status" aria-live="polite"></div><form id="comment" hidden>
<label id="comment-heading" for="words" class="comment-sr">Add comment</label>
<p id="privacy" class="comment-sr">Only the person who shared this page can see your comment.</p>
<div class="comment-row">
<button type="button" id="cancel-draft" aria-label="Close comment">${icon("m6 6 12 12M18 6 6 18", 18)}</button>
<button type="button" id="move-comment" aria-label="Move comment bar. Use the arrow keys.">${icon("M9 7h.01M15 7h.01M9 12h.01M15 12h.01M9 17h.01M15 17h.01", 19)}</button>
<div id="sent-comment" hidden><strong id="comment-state">Sent</strong><small id="comment-receipt-details" hidden></small><small id="comment-release-note" hidden></small>
<div id="sent-text" role="region" aria-label="Your sent comment" tabindex="0"></div><div id="own-comments" hidden></div>
<div id="own-actions" hidden><button type="button" id="retry-create" hidden>Retry saved comment</button><button type="button" id="retry-edit" hidden>Retry saved edit</button><button type="button" id="edit-comment">Edit</button><button type="button" id="delete-comment">Delete</button></div></div>
<textarea id="words" aria-describedby="privacy" placeholder="Comment…" rows="1" maxlength="2000" required></textarea>
<button type="button" id="comment-info" aria-label="Comment details" aria-controls="comment-details" aria-expanded="false">${icon("M12 8h.01M12 11v5m9-4a9 9 0 1 1-18 0 9 9 0 0 1 18 0", 17)}</button>
<div id="comment-details" class="comment-details" hidden><p>Only the person who shared this page can see your comment.</p>
<p id="dictation-privacy">Your browser’s speech service handles dictation audio.</p>
<input id="label" aria-label="Nearby label (optional)" placeholder="Nearby label (optional)" maxlength="160" hidden></div>
<button type="button" id="dictation" aria-label="Start dictation" aria-pressed="false" aria-describedby="dictation-privacy" hidden>${icon("M9 6a3 3 0 0 1 6 0v6a3 3 0 0 1-6 0ZM5.5 11.5a6.5 6.5 0 0 0 13 0M12 18v3m-3 0h6", 19)}</button>
<span id="dictation-status" role="status"></span>
<button type="submit" id="post" class="primary" aria-label="Post comment" disabled>${icon("M12 19V5M5.5 11.5 12 5l6.5 6.5", 20)}</button>
</div></form>`

export const composerCSS = `
#surface,#artifact{position:absolute;inset:0;width:100%;height:100%;border:0}
#artifact:focus{outline:0}
#comment{position:fixed;z-index:3;margin:0;padding:4px 6px;width:min(26rem,calc(var(--visible-width,100vw) - 16px));border:1px solid var(--line);border-radius:24px;background:var(--panel);box-shadow:0 5px 22px #0003}
#comment.floating{--float-width:min(26rem,calc(var(--visible-width,100vw) - 16px));width:var(--float-width);
  left:clamp(calc(var(--viewport-left) + max(6px,env(safe-area-inset-left))),var(--preferred-left),calc(var(--viewport-left) + var(--visible-width) - var(--float-width) - max(6px,env(safe-area-inset-right))));
  top:clamp(calc(var(--viewport-top) + max(5px,env(safe-area-inset-top))),var(--preferred-top),calc(var(--viewport-top) + var(--visible-height) - var(--bar-height) - max(5px,env(safe-area-inset-bottom))))}
#comment.floating.narrow{--float-width:min(23rem,calc(var(--visible-width,100vw) - 18px))}
#comment.docked{left:calc(var(--viewport-left,0px) + max(6px,env(safe-area-inset-left)));top:calc(var(--viewport-top,0px) + var(--visible-height,100dvh) - max(5px,env(safe-area-inset-bottom)));transform:translateY(-100%);width:calc(var(--visible-width,100vw) - max(6px,env(safe-area-inset-left)) - max(6px,env(safe-area-inset-right)))}
#comment.docked-top{top:calc(var(--viewport-top,0px) + max(6px,env(safe-area-inset-top)));transform:none}
#comment{touch-action:none}
#comment:has(#sent-comment:not([hidden])){touch-action:auto}
#comment:has(#sent-comment:not([hidden])) .comment-row{align-items:start}
#comment #move-comment{touch-action:none}
#sent-comment{flex:1;min-width:0;padding:4px 6px 5px 0;color:var(--ink)}
#sent-comment strong{font-size:.75rem;color:var(--muted)}
#comment-receipt-details,#comment-release-note{display:block;color:var(--muted);margin:.2rem 0;font-size:.75rem}
#own-actions{display:flex;gap:.4rem;margin-top:.25rem}
#comment #own-actions button{display:inline-flex;border-radius:999px;padding:0 .65rem;font-size:.875rem}
#comment #delete-comment{background:transparent;color:var(--accent)}
#own-comments{max-height:calc(var(--visible-height,100dvh) / 3);overflow:auto;overscroll-behavior:contain;touch-action:pan-y}
#comment #own-comments button{display:block;width:100%;border-radius:.65rem;text-align:start;margin:.25rem 0;padding:.35rem .5rem}
#own-comments small,#own-comments span{display:block;overflow-wrap:anywhere}
#own-comments small{color:var(--muted);font-size:.75rem}
#own-comments time{float:inline-end}
#mine{color:var(--muted);background:transparent;font-size:.875rem;font-weight:500}
#comment-undos{position:fixed;z-index:4;bottom:max(16px,env(safe-area-inset-bottom));right:max(8px,env(safe-area-inset-right));max-width:calc(100% - 16px);display:grid;gap:.3rem}
#comment-undos:empty{display:none}
#comment-undos div{display:flex;align-items:center;gap:.45rem;border:1px solid var(--line);border-radius:1rem;padding:.15rem .45rem .15rem .75rem;background:var(--panel);box-shadow:0 4px 16px #0003}
#comment-undos button{background:transparent;color:var(--accent)}
#sent-text{max-height:min(6em,calc(var(--visible-height,100dvh) / 3));overflow:auto;overscroll-behavior:contain;touch-action:pan-y;
  white-space:pre-wrap;overflow-wrap:anywhere;font-size:1rem;line-height:1.3}
@media(prefers-color-scheme:dark){#comment #post:disabled{background:var(--subtle);color:var(--ink);opacity:.45}}
#sent-text:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
.comment-row{display:flex;gap:4px;align-items:end;min-width:0}
#words,#label{font-size:max(16px,1rem);line-height:1.3;color:var(--ink);background:var(--paper);border:1px solid var(--line);border-radius:18px;padding:10px;width:100%;min-height:44px}
#words{min-width:0;flex:1 1 auto;display:block;margin:0;padding-inline:0;border:0;border-radius:0;background:transparent;resize:none;overflow:auto;max-height:calc(4 * 1.3em + 20px)}
#words:focus{outline:0}
#comment:focus-within{border-color:var(--accent)}
#words::placeholder,#label::placeholder{color:var(--muted);opacity:1}
#comment button{min-width:44px;min-height:44px;flex:none;padding:0 6px}
#comment button{display:grid;place-items:center;border-radius:50%}
#move-comment,#comment-info,#cancel-draft,#dictation{color:var(--muted);background:transparent}
#move-comment{cursor:grab}
#move-comment:active{cursor:grabbing}
#move-comment svg{stroke-width:2.8}
#comment-info svg{opacity:.78}
#comment #dictation[aria-pressed="true"]{color:var(--accent);background:var(--subtle)}
#dictation-status{position:absolute;bottom:calc(100% + 6px);max-width:100%;right:2px;padding:5px 9px;border:1px solid var(--line);border-radius:999px;background:var(--panel);color:var(--muted);font-size:.8125rem}
#dictation-status:empty{width:1px;height:1px;padding:0;border:0;overflow:hidden}
#comment.details-below:not(.docked) #dictation-status{top:calc(100% + 6px);bottom:auto}
#dictation-privacy{margin-top:5px}
#comment:has(#dictation:not([hidden])) .comment-row{gap:0}
#comment:has(#dictation:not([hidden])) #comment-info{min-width:32px}
#words::placeholder{white-space:nowrap}
#comment #post{margin-inline:4px 2px}
.comment-details{position:absolute;bottom:calc(100% + 6px);right:4px;width:min(18rem,calc(100% - 8px));max-height:calc(var(--visible-height,100dvh) / 3);overflow:auto;background:var(--panel);border:1px solid var(--line);box-shadow:0 5px 16px #0003;border-radius:16px;padding:10px;color:var(--muted);font-size:.9rem}
#comment:not(.docked).details-below .comment-details{top:calc(100% + 6px);bottom:auto}
.comment-details p{margin:0}
#label{display:block;margin-top:6px}
.comment-sr{position:absolute;width:1px;height:1px;padding:0;margin:-1px;border:0;overflow:hidden;clip-path:inset(50%);white-space:nowrap}
#notice.sent{position:fixed;z-index:4;left:50%;bottom:max(16px,env(safe-area-inset-bottom));transform:translateX(-50%);border:1px solid var(--line);border-radius:999px;box-shadow:0 4px 16px #0003;max-width:calc(100% - 24px);text-align:center;pointer-events:none}
`
