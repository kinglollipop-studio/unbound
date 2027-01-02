export function guestPlacement(surface, report, tapped) {
  const root = document.documentElement
  const within = () => surface === root ? { left: 0, top: 0, width: innerWidth, height: innerHeight } : surface.getBoundingClientRect()
  const fraction = value => Math.max(0, Math.min(1, value))
  const near = (event, point, limit = 10) => Math.hypot(event.clientX - point.x, event.clientY - point.y) <= limit
  const names = "a,button,label,h1,h2,h3,h4,h5,h6,p,li,dt,dd,td,th,summary,figcaption,blockquote,pre,[aria-label],[alt]"
  const media = "img,picture,svg,video,canvas"
  const pins = new Map()
  let armed, replaces, start, consume, scheduled = 0, observation, sizes, number = 0
  const scheme = typeof matchMedia === "function" ? matchMedia("(prefers-color-scheme: dark)") : undefined
  const ink = () => scheme?.matches
    ? { fill: "#ed906a", ring: "#212121", stem: "#ed906a", focus: "#ed906a" }
    : { fill: "#a73f1a", ring: "white", stem: "#a73f1a", focus: "#a73f1a" }
  function restyle() {
    const colors = ink()
    for (const pin of pins.values()) {
      pin.shape.firstChild?.setAttribute("fill", colors.fill)
      pin.shape.firstChild?.setAttribute("stroke", colors.ring)
      pin.stem.style.background = colors.stem
      if (document.activeElement === pin.element) pin.element.style.outline = "2px solid " + colors.focus
    }
  }
  scheme?.addEventListener?.("change", restyle)

  function labelValue(value) {
    const text = (value ?? "").replace(/\s+/g, " ").trim()
    return text.length <= 160 ? text : ""
  }
  function explicitLabel(element) {
    return labelValue(element.getAttribute("aria-label")) || labelValue(element.getAttribute("alt"))
  }
  function domPath(element) {
    const way = []
    for (let at = element; at && at !== root; at = at.parentElement) way.unshift([...at.parentElement.children].indexOf(at))
    return way.join("/") + ":" + element.localName.toLowerCase()
  }
  function sharedText(element) {
    let text = ""
    const walk = node => {
      for (const child of node.childNodes) {
        if (child.nodeType === 3) text += child.data
        else if (child.nodeType === 1 && !/^(script|style|template|noscript)$/.test(child.localName.toLowerCase())) walk(child)
      }
    }
    walk(element)
    return text
  }
  function signatureOf(element) {
    const tag = element.localName.toLowerCase()
    const clean = value => (value ?? "").replace(/\s+/g, " ").trim()
    const media = /^(img|picture|video|canvas|svg)$/.test(tag)
    // Keep in sync with the artifact reader. Shares embed media URLs as data
    // URIs, so fingerprint media by stable description and markup instead.
    const label = clean(element.getAttribute("aria-label")) || clean(element.getAttribute("alt")) ||
      (media ? clean(element.querySelector?.("img")?.getAttribute("alt")) : "")
    const painting = tag === "svg" && element.classList?.contains("painting")
    const shape = media ? [
      clean(element.getAttribute("width")), clean(element.getAttribute("height")),
      painting ? "" : clean(element.getAttribute("viewBox")),
      clean(element.getAttribute("title") ?? element.querySelector?.("title")?.textContent)
    ].join("|") : ""
    const text = media || /^(script|style|template|noscript)$/.test(tag) ? "" : clean(sharedText(element))
    // Fingerprint all shared content, not just its prefix. Shares rewrite scripts and styles.
    const input = JSON.stringify([tag, label, shape, text])
    let a = 2166136261, b = 0x9e3779b9
    for (let i = 0; i < input.length; i++) {
      a = Math.imul(a ^ input.charCodeAt(i), 16777619) >>> 0
      b = Math.imul(b ^ input.charCodeAt(i), 16777619) >>> 0
    }
    return a.toString(16).padStart(8, "0") + b.toString(16).padStart(8, "0")
  }
  function distanceToBox(box, x, y) {
    const dx = x < box.left ? box.left - x : x > box.right ? x - box.right : 0
    const dy = y < box.top ? box.top - y : y > box.bottom ? y - box.bottom : 0
    return Math.hypot(dx, dy)
  }
  const nearby = 32, maxTextLabels = 24
  function textLabel(element, box, x, y) {
    const text = labelValue(element.innerText ?? element.textContent)
    if (!text) return null
    const dx = x < box.left ? box.left - x : x > box.right ? x - box.right : 0
    const range = document.createRange()
    range.selectNodeContents(element)
    let best = Infinity
    for (const rect of Array.from(range.getClientRects())) {
      if (!rect.width || !rect.height) continue
      const dy = y < rect.top ? rect.top - y : y > rect.bottom ? y - rect.bottom : 0
      const distance = Math.hypot(dx, dy)
      if (distance < best) best = distance
    }
    return best <= nearby ? { text, distance: best } : null
  }
  function candidateLabel(element, x, y) {
    const explicit = explicitLabel(element)
    if (explicit) {
      const box = element.getBoundingClientRect()
      const distance = box.width && box.height ? distanceToBox(box, x, y) : Infinity
      return distance <= nearby ? { text: explicit, distance } : null
    }
    const box = element.getBoundingClientRect()
    if ((!box.width && !box.height) || distanceToBox(box, x, y) > nearby) return null
    return textLabel(element, box, x, y)
  }
  function labelAt(hit, x, y) {
    const image = hit.closest(media)
    if (image) return explicitLabel(image)
    const root = element => element === surface || element.matches("html,body,input,textarea,select,[contenteditable]") ||
      !!element.closest("[contenteditable]:not([contenteditable=false])")
    const direct = hit.closest(names)
    if (direct) {
      const explicit = explicitLabel(direct)
      if (explicit) return explicit
      if (root(direct)) return ""
      const found = candidateLabel(direct, x, y)
      if (found) return found.text
    }
    if (root(hit)) return ""
    let best = null, reads = maxTextLabels
    let node = hit
    for (let level = 0; node && node !== surface && node !== document.body && level < 3; level++, node = node.parentElement) {
      const matches = []
      if (node.matches?.(names)) matches.push(node)
      for (const element of node.querySelectorAll?.(names) ?? []) matches.push(element)
      const explicit = [], close = []
      for (const element of matches) {
        if (element === direct || root(element)) continue
        const label = explicitLabel(element)
        if (label) {
          const box = element.getBoundingClientRect()
          const distance = box.width && box.height ? distanceToBox(box, x, y) : Infinity
          if (distance <= nearby) explicit.push({ text: label, distance })
          continue
        }
        // Read text only after the element's box is known to be near the tap.
        const box = element.getBoundingClientRect()
        if (!box.width && !box.height) continue
        const distance = distanceToBox(box, x, y)
        if (distance <= nearby) close.push({ element, box, distance })
      }
      for (const found of explicit) if (!best || found.distance < best.distance) best = found
      close.sort((left, right) => left.distance - right.distance)
      for (const candidate of close) {
        if (!reads) break
        reads--
        const found = textLabel(candidate.element, candidate.box, x, y)
        if (found && (!best || found.distance < best.distance)) best = found
      }
      if (best) break
    }
    return best?.text ?? ""
  }

  function pointInQuad(quad, x, y) {
    const points = [quad.p1, quad.p2, quad.p3, quad.p4]
    let side = 0
    for (let i = 0; i < points.length; i++) {
      const a = points[i], b = points[(i + 1) % points.length]
      const cross = (b.x - a.x) * (y - a.y) - (b.y - a.y) * (x - a.x)
      if (!cross) continue
      if (side && Math.sign(cross) !== side) return false
      side = Math.sign(cross)
    }
    return true
  }
  function hiddenOrClipped(element, x, y) {
    const rootStyle = getComputedStyle(root)
    for (let node = element; node; node = node.parentElement) {
      const style = getComputedStyle(node), clips = /^(auto|scroll|hidden|clip)$/
      if (node.hidden || style.display === "none" ||
          style.visibility === "hidden" || style.visibility === "collapse" || Number(style.opacity) === 0) return true
      if (node !== root && node !== surface) {
        let across = clips.test(style.overflowX), down = clips.test(style.overflowY)
        if (node === document.body) {
          if (rootStyle.overflowX === "visible") across = false
          if (rootStyle.overflowY === "visible") down = false
        }
        if (across || down) {
          const quads = across && down && typeof node.getBoxQuads === "function" ? node.getBoxQuads({ box: "padding" }) : null
          if (quads && quads.length) {
            if (!pointInQuad(quads[0], x, y)) return true
            continue
          }
          const rect = node.getBoundingClientRect()
          const scaleX = node.offsetWidth > 0 ? rect.width / node.offsetWidth : 1
          const scaleY = node.offsetHeight > 0 ? rect.height / node.offsetHeight : 1
          if (across && (x < rect.left + node.clientLeft * scaleX ||
              x >= rect.left + (node.clientLeft + node.clientWidth) * scaleX)) return true
          if (down && (y < rect.top + node.clientTop * scaleY ||
              y >= rect.top + (node.clientTop + node.clientHeight) * scaleY)) return true
        }
      }
      if (node === root || node === surface) break
    }
    return false
  }

  function paint() {
    scheduled = 0
    const view = within()
    const boxes = [], size = 44
    for (const [id, pin] of pins) {
      if (!surface.contains(pin.target) || !pin.target.isConnected || !pin.element.isConnected) {
        forget(id)
        continue
      }
      if (pin.hidden) {
        pin.element.style.display = "none"
        continue
      }
      const rect = pin.target.getBoundingClientRect()
      const x = rect.left + rect.width * pin.x, y = rect.top + rect.height * pin.y
      const visible = rect.width && rect.height && x >= view.left && y >= view.top &&
        x < view.left + view.width && y < view.top + view.height && !hiddenOrClipped(pin.target, x, y)
      const below = y - view.top < 34
      const tip = below ? 10 : 34
      const avoid = pin.target.closest("a,button,input,textarea,select,summary,[role=button],[role=link]")
      const box = visible && room(x - 22, y - tip, avoid?.getBoundingClientRect())
      pin.element.style.display = box ? "block" : "none"
      if (!box) continue
      pin.element.style.left = box.left + "px"
      pin.element.style.top = box.top + "px"
      // Fixed descendants of a transformed scroller still use that
      // scroller's containing block. Align to the measured viewport.
      const actual = pin.element.getBoundingClientRect()
      if (Math.abs(box.left - actual.left) > 1) pin.element.style.left = (2 * box.left - actual.left) + "px"
      if (Math.abs(box.top - actual.top) > 1) pin.element.style.top = (2 * box.top - actual.top) + "px"
      const choosingFirstSpot = !!armed && !replaces
      pin.element.style.pointerEvents = choosingFirstSpot ? "none" : "auto"
      if (pin.element.tabIndex !== (choosingFirstSpot ? -1 : 0)) pin.element.tabIndex = choosingFirstSpot ? -1 : 0
      pin.shape.style.transform = below ? "scaleY(-1)" : "none"
      pin.shape.style.top = (below ? tip : tip - 24) + "px"
      const dx = x - box.left - 22, dy = y - box.top - tip
      Object.assign(pin.stem.style, { top: tip + "px", width: Math.hypot(dx, dy) + "px",
        transform: "rotate(" + Math.atan2(dy, dx) + "rad)" })
      boxes.push(box)
    }

    function room(x, y, avoid) {
      // Keep the touch targets separate, even for two comments on the same
      // point. An offset marker's small stem still ends at its own point.
      const step = size + 2
      function tryAt(dx, dy) {
        const left = Math.max(view.left, Math.min(x + dx * step, view.left + view.width - size))
        const top = Math.max(view.top, Math.min(y + dy * step, view.top + view.height - size))
        if (avoid && avoid.right > left && avoid.left < left + size && avoid.bottom > top && avoid.top < top + size) return
        if (boxes.some(box => Math.abs(box.left - left) < size && Math.abs(box.top - top) < size)) return
        return { left, top }
      }
      const direct = tryAt(0, 0)
      if (direct) return direct
      for (let distance = 1; distance <= 6; distance++) {
        for (let dx = -distance; dx <= distance; dx++) {
          const dy = distance - Math.abs(dx)
          const box = tryAt(dx, -dy) ?? tryAt(dx, dy)
          if (box) return box
        }
      }
    }
  }

  function refresh() {
    if (pins.size && !scheduled) scheduled = requestAnimationFrame(paint)
  }

  function observe() {
    if (observation) return
    observation = new MutationObserver(records => {
      const markers = new Set(Array.from(pins.values(), pin => pin.element))
      const changed = records.filter(record => {
        if (Array.from(markers).some(marker => marker.contains(record.target))) return false
        if (record.type !== "childList") return true
        return [...record.addedNodes, ...record.removedNodes].some(node =>
          !node.matches?.("[data-unbound-guest-pin]"))
      })
      if (!changed.length) return
      for (const [id, pin] of pins) {
        // Never move a mark to a replacement node or a rewritten label.
        const lost = changed.some(record => Array.from(record.removedNodes).some(node => node.contains(pin.target)))
        const rewritten = !pin.target.matches("html,body") && pin.target !== surface &&
          changed.some(record => record.type !== "attributes" && pin.target.contains(record.target))
        if (lost || rewritten) forget(id)
      }
      refresh()
    })
    observation.observe(surface, { childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ["class", "style", "hidden", "open"] })
    sizes = new ResizeObserver(refresh)
    sizes.observe(surface)
  }

  function forget(id) {
    const pin = pins.get(id)
    if (!pin) return
    pins.delete(id)
    if (![...pins.values()].some(other => other.target === pin.target) && pin.target !== surface) sizes?.unobserve(pin.target)
    pin.element.remove()
    if (!pins.size) {
      observation?.disconnect()
      sizes?.disconnect()
      observation = sizes = undefined
    }
  }

  function place(event) {
    const view = within(), { clientX: x, clientY: y } = event
    let target = document.elementFromPoint(x, y)
    if (!surface.contains(target) || !view.width || !view.height) return
    const painted = target.closest?.("svg.painting")
    if (painted) target = painted
    const rect = target.getBoundingClientRect()
    if (!rect.width || !rect.height || x < view.left || y < view.top ||
        x >= view.left + view.width || y >= view.top + view.height) return
    const id = armed
    const path = domPath(target)
    const hasPath = path.length <= 1024 && /^(?:\d+(?:\/\d+)*)?:[a-z][a-z0-9-]*$/.test(path)
    const previous = pins.get(replaces)
    replaces = undefined
    armed = start = undefined
    consume = { x, y, until: performance.now() + 450 }
    event.stopImmediatePropagation()
    if (event.cancelable) event.preventDefault()
    // Don't let a new tap become a label-only pin. The shell can offer a whole-page draft instead.
    if (!hasPath) { report(id, { unavailable: true }); return }
    const element = document.createElement("button")
    element.type = "button"
    element.dataset.unboundGuestPin = ""
    element.setAttribute("aria-label", previous?.element.getAttribute("aria-label") ?? "Open comment " + ++number)
    Object.assign(element.style, {
      all: "initial", display: "none", position: "fixed", boxSizing: "border-box", width: "44px", height: "44px",
      cursor: "pointer", overflow: "visible", zIndex: surface === root ? "2147483647" : "2",
    })
    element.addEventListener("focus", () => { element.style.outline = "2px solid " + ink().focus })
    element.addEventListener("blur", () => { element.style.outline = "none" })
    element.addEventListener("click", event => {
      if (!event.isTrusted || (armed && !replaces)) return
      event.stopPropagation()
      tapped?.(id)
    })
    const colors = ink()
    const stem = document.createElement("span")
    stem.setAttribute("aria-hidden", "true")
    Object.assign(stem.style, {
      all: "initial", position: "absolute", left: "22px", height: "1px",
      background: colors.stem, transformOrigin: "0 0", pointerEvents: "none",
    })
    const svg = "http://www.w3.org/2000/svg"
    const shape = document.createElementNS(svg, "svg")
    shape.setAttribute("aria-hidden", "true")
    shape.setAttribute("viewBox", "0 0 20 24")
    Object.assign(shape.style, {
      all: "initial", position: "absolute", left: "12px", width: "20px", height: "24px",
      overflow: "visible", pointerEvents: "none",
    })
    const dot = document.createElementNS(svg, "path")
    dot.setAttribute("d", "M10 24 3.6 16A9 9 0 1 1 16.4 16Z")
    dot.setAttribute("fill", colors.fill)
    dot.setAttribute("stroke", colors.ring)
    dot.setAttribute("stroke-width", "1.5")
    shape.append(dot)
    element.append(stem, shape)
    const label = labelAt(target, x, y)
    const dx = Math.round(fraction((x - rect.left) / rect.width) * 1e6) / 1e6
    const dy = Math.round(fraction((y - rect.top) / rect.height) * 1e6) / 1e6
    const signature = signatureOf(target)
    // Keep swipes on a pin inside the same native scroll chain as its
    // target, rather than cutting a root-level hole in an inner scroller.
    let container = target.parentElement
    while (container && container !== root && container !== surface && container !== document.body) {
      const style = getComputedStyle(container)
      if (/(auto|scroll)/.test(style.overflowY + " " + style.overflowX)) break
      container = container.parentElement
    }
    const layer = container && container !== document.body ? container : root
    layer.append(element)
    pins.set(id, { target, element, stem, shape,
      x: fraction((x - rect.left) / rect.width), y: fraction((y - rect.top) / rect.height) })
    observe()
    sizes.observe(target)
    paint()
    report(id, { x: fraction((x - view.left) / view.width), y: fraction((y - view.top) / view.height),
      width: Math.round(view.width), height: Math.round(view.height), ...(label && { label }), path, dx, dy, signature })
  }

  addEventListener("pointerdown", event => {
    if (!event.isTrusted) return
    consume = start = undefined
    if (!armed || !event.isPrimary || event.button !== 0 || !surface.contains(event.target)) return
    if (replaces && event.target.closest?.("[data-unbound-guest-pin]")) return
    start = { pointer: event.pointerId, x: event.clientX, y: event.clientY, time: performance.now() }
  }, { capture: true, passive: true })
  addEventListener("pointermove", event => {
    // A dispatched/synthesized event is not a visitor gesture.
    if (event.isTrusted && start?.pointer === event.pointerId && !near(event, start)) start = undefined
  }, { capture: true, passive: true })
  addEventListener("pointercancel", event => {
    if (event.isTrusted && start?.pointer === event.pointerId) start = undefined
  }, { capture: true, passive: true })
  addEventListener("pointerup", event => {
    if (!event.isTrusted || start?.pointer !== event.pointerId) return
    if (armed && near(event, start) && performance.now() - start.time < 650) place(event)
    start = undefined
  }, true)
  addEventListener("click", event => {
    // Consume only the activation belonging to the completed placement tap.
    // Keyboard clicks and later, normal taps continue to work.
    if (event.isTrusted && event.detail && consume && performance.now() <= consume.until && near(event, consume)) {
      consume = undefined
      event.preventDefault()
      event.stopImmediatePropagation()
    }
  }, true)
  const interrupt = () => { start = undefined; refresh() }
  addEventListener("scroll", interrupt, { capture: true, passive: true })
  addEventListener("wheel", interrupt, { capture: true, passive: true })
  addEventListener("resize", interrupt, { passive: true })
  visualViewport?.addEventListener("resize", interrupt, { passive: true })
  visualViewport?.addEventListener("scroll", interrupt, { passive: true })
  addEventListener("load", refresh, true)

  return (action, id, previous) => {
    if (action === "arm") { armed = id; replaces = previous; start = undefined; refresh() }
    if (action === "discard") {
      if (id === armed) armed = replaces = start = undefined
      forget(id)
      refresh()
    }
    if (action === "hide" || action === "restore") {
      const pin = pins.get(id)
      if (pin) {
        pin.hidden = action === "hide"
        refresh()
      }
    }
  }
}

function mountGuestPlacement(install) {
  if (parent === window) return
  let shell
  document.currentScript?.remove()
  const send = data => parent.postMessage({ channel: "unbound-guest-placement", ...data }, shell)
  const control = install(document.documentElement, (attempt, point) => send({ attempt, point }),
    marker => send({ marker }))
  addEventListener("message", event => {
    const data = event.data
    if (!event.isTrusted || event.source !== parent || event.origin === "null" ||
        data?.channel !== "unbound-guest-placement" || typeof data.attempt !== "string" ||
        !/^[0-9a-f-]{36}$/.test(data.attempt) || !["arm", "discard", "hide", "restore"].includes(data.action)) return
    shell = event.origin
    control(data.action, data.attempt, typeof data.replaces === "string" && /^[0-9a-f-]{36}$/.test(data.replaces) ? data.replaces : undefined)
    if (data.action === "arm") send({ attempt: data.attempt, ready: true })
  })
}

export const guestPlacementHTML = `<script>(${mountGuestPlacement})(${guestPlacement})</script>`

// Enhance only a framed HTML response. The indexed bundle, direct response,
// named grant stream, content security policy and opaque sandbox do not change.
export function withGuestPlacement(request, response) {
  if (request.method !== "GET" || request.headers.get("Sec-Fetch-Dest") !== "iframe" ||
      response.status !== 200 || !response.body || response.headers.has("Content-Encoding") ||
      !/^text\/html\b/i.test(response.headers.get("Content-Type") ?? "")) return response
  const headers = new Headers(response.headers)
  for (const key of ["Content-Length", "Content-MD5", "Digest", "Content-Digest", "Repr-Digest"]) headers.delete(key)
  headers.append("Vary", "Sec-Fetch-Dest")
  // Keep the script in the explicit or implicit head after the author's
  // metadata. In a fragment the first body token creates the implicit body,
  // so inserting just before it preserves both the DOM and the original mode.
  const metadata = new Set(["base", "basefont", "bgsound", "link", "meta"])
  const contents = new Set(["noframes", "noscript", "script", "style", "template", "title"])
  const markup = { html: true }
  let inserted = false, inside = 0
  function insert(before) {
    if (inserted) return
    inserted = true
    before.before(guestPlacementHTML, markup)
  }
  return new HTMLRewriter().on("*", {
    element(element) {
      if (inserted) return
      const name = element.tagName
      if (contents.has(name)) {
        inside++
        element.onEndTag(() => { inside-- })
      } else if (inside || metadata.has(name) || name === "html") return
      else if (name === "head") element.onEndTag(insert)
      else insert(element)
    },
  }).onDocument({
    text(chunk) {
      if (!inside && /[^\t\n\f\r \uFEFF]/.test(chunk.text)) insert(chunk)
    },
    end(end) {
      if (!inserted) end.append(guestPlacementHTML, markup)
    },
  }).transform(new Response(response.body, { status: response.status, headers }))
}
