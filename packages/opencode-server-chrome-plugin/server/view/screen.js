// The app opens this page with #token=…&control=1 and calls window.serverChrome.
import RFB from "./novnc/core/rfb.js"
import keysyms from "./novnc/core/input/keysymdef.js"

const options = new URLSearchParams(location.hash.slice(1))
const control = options.get("control") === "1"
const desktop = options.get("desktop") === "1"
history.replaceState(null, "", location.pathname)

const tell = (message) => window.webkit?.messageHandlers?.serverChrome?.postMessage(message)
const address = new URL("websockify", location.href)
address.protocol = location.protocol === "https:" ? "wss:" : "ws:"
address.searchParams.set("token", options.get("token") ?? "")

const frame = document.getElementById("screen")
const screen = new RFB(frame, address.href, { shared: true })
screen.viewOnly = !control
screen.scaleViewport = true
// Only the person in control reshapes Chrome to their screen.
screen.resizeSession = control && !desktop
const canvas = () => frame.querySelector("canvas")

let closed = false
screen.addEventListener("connect", async () => {
  place()
  // Chrome first takes this screen's shape. Showing it before that would flash the old one.
  const latest = performance.now() + 1500
  while (screen.resizeSession && !fits() && performance.now() < latest && !closed) await pause(30)
  if (screen.resizeSession) await pause(150)
  if (closed) return
  document.documentElement.dataset.state = "connected"
  tell({ state: "connected", covers: true })
})
screen.addEventListener("disconnect", (event) => {
  closed = true
  document.documentElement.dataset.state = "disconnected"
  tell({ state: "disconnected", clean: event.detail.clean })
})
screen.addEventListener("clipboard", (event) => {
  if (control) tell({ copied: event.detail.text })
})
const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms))
const fits = () => canvas()?.width === Math.floor(innerWidth) && canvas().height === Math.floor(innerHeight)

// The picture can be larger than the window: zoomed with two fingers, or partly behind the phone's keyboard.
// Zooming happens here only, so the sites in Chrome keep their own zoom.
const view = { zoom: 1, x: 0, y: 0, covered: 0 }
const visibleHeight = () => Math.max(120, innerHeight - view.covered)
// Where the last tap was, as a part of the picture's height.
let tapped

function place({ glide = false } = {}) {
  const picture = canvas()
  if (!control || !picture?.width) return
  // Chrome takes the window's shape. The desktop keeps its own.
  const fit = desktop ? Math.min(innerWidth / picture.width, innerHeight / picture.height) : 1
  const width = (desktop ? picture.width * fit : innerWidth) * view.zoom
  const height = (desktop ? picture.height * fit : innerHeight) * view.zoom
  const within = (at, size, room) => (size <= room ? (room - size) / 2 : Math.min(0, Math.max(room - size, at)))
  view.x = within(view.x, width, innerWidth)
  view.y = within(view.y, height, visibleHeight())
  view.larger = width > innerWidth + 1 || height > visibleHeight() + 1
  Object.assign(frame.style, {
    transition: glide ? "transform 0.25s ease-out" : "none",
    width: `${width}px`, height: `${height}px`, transform: `translate(${view.x}px, ${view.y}px)`,
  })
  // Only the whole picture may shape Chrome. This asks for the shape at once, so the picture has its new size by now.
  // With the size of the zoomed one, Chrome would reshape twice and flash white.
  if (!desktop) {
    const reshapes = view.zoom === 1
    if (screen.resizeSession !== reshapes) screen.resizeSession = reshapes
  }
}
function zoom(to, x, y, from = view) {
  view.zoom = Math.min(5, Math.max(1, to))
  // Almost whole is whole, so Chrome gets its shape back.
  if (view.zoom < 1.04) view.zoom = 1
  // What was at this point stays there.
  view.x = x - ((x - from.x) * view.zoom) / from.zoom
  view.y = y - ((y - from.y) * view.zoom) / from.zoom
  place()
}
addEventListener("resize", () => {
  if (!desktop) view.zoom = 1
  place()
})

// Chrome's page follows the fingers exactly through a helper beside the picture. See touch.mjs on the server.
let helper
if (control && !desktop) {
  const beside = new URL(address)
  beside.searchParams.set("token", `${options.get("token") ?? ""}-touch`)
  helper = new WebSocket(beside, ["binary"])
  helper.binaryType = "arraybuffer"
  const text = new TextDecoder()
  let rest = ""
  helper.onmessage = ({ data }) => {
    const lines = (rest + text.decode(data, { stream: true })).split("\n")
    rest = lines.pop()
    for (const line of lines) {
      const message = JSON.parse(line)
      if (message.start === lane.id) settle(message.precise)
      if ("typing" in message) tell({ typing: message.typing })
    }
  }
}
const ask = (message) => {
  if (helper?.readyState !== WebSocket.OPEN) return false
  helper.send(new TextEncoder().encode(`${JSON.stringify(message)}\n`))
  return true
}

// Chrome is drawn at twice the size.
const devicePixels = 2
/** A place in the window as a place in Chrome, in Chrome's own points. */
function inChrome(x, y) {
  const { left, top, width, height } = canvas().getBoundingClientRect()
  return { x: ((x - left) / width) * canvas().width / devicePixels, y: ((y - top) / height) * canvas().height / devicePixels }
}

// Whether the helper scrolls what is under the fingers. Menus and Chrome's own bars need the wheel. Until the answer
// comes, the distance is kept.
const lane = { id: 0, precise: undefined, waiting: [], late: undefined }
function startLane(x, y) {
  clearTimeout(lane.late)
  Object.assign(lane, { id: lane.id + 1, precise: undefined, waiting: [] })
  if (!canvas() || !ask({ start: { id: lane.id, ...inChrome(x, y) } })) return settle(false)
  lane.late = setTimeout(() => settle(false), 400)
}
function settle(precise) {
  if (lane.precise !== undefined) return
  clearTimeout(lane.late)
  lane.precise = precise
  for (const each of lane.waiting.splice(0)) scroll(...each)
}
function scroll(dx, dy, x, y, step) {
  if (!dx && !dy) return
  if (lane.precise === undefined) return lane.waiting.push([dx, dy, x, y, step])
  if (!lane.precise) return turnWheel(dx, dy, x, y, step)
  const points = canvas().getBoundingClientRect().width / canvas().width * devicePixels
  ask({ scroll: { ...inChrome(x, y), dx: -dx / points, dy: -dy / points } })
}

// The picture's own connection only knows turns of a mouse wheel.
const left = { x: 0, y: 0 }
function turnWheel(dx, dy, x, y, step) {
  for (const [axis, delta] of [["x", dx], ["y", dy]]) {
    left[axis] += delta
    for (let turns = 0; Math.abs(left[axis]) >= step && turns < 12; turns++) {
      const way = Math.sign(left[axis])
      left[axis] -= way * step
      const wheel = new WheelEvent("wheel", { clientX: x, clientY: y, [axis === "x" ? "deltaX" : "deltaY"]: -way * 50, cancelable: true })
      own.add(wheel)
      canvas()?.dispatchEvent(wheel)
    }
  }
}
const own = new WeakSet()
// Moves the picture as far as it goes. The rest scrolls what is in it.
function move(dx, dy, x, y, step) {
  const before = { x: view.x, y: view.y }
  if (view.larger) {
    view.x += dx
    view.y += dy
    place()
  }
  const rest = { x: dx - (view.x - before.x), y: dy - (view.y - before.y) }
  scroll(rest.x, rest.y, x, y, step)
}

if (control) {
  // One finger scrolls and taps, like on any phone. On the desktop it drags, for example a window, unless the picture
  // is larger than the window. Holding first drags anywhere, and holding without moving is a right click.
  const slop = 16
  // How far one turn of the wheel moves Chrome's page, or a usual window on the desktop, so it follows the finger.
  const step = () => ((desktop ? 60 : 240) * canvas().getBoundingClientRect().width) / canvas().width
  const touches = new Map()
  let hold, touch, coast

  const act = (kind, type, x, y) => canvas()?.dispatchEvent(new CustomEvent(kind, { detail: { type, clientX: x, clientY: y } }))
  const press = (type, x, y) => {
    const { top, height } = canvas().getBoundingClientRect()
    tapped = (y - top) / height
    act("gesturestart", type, x, y)
    act("gestureend", type, x, y)
  }
  const mark = (x, y, held) => {
    const dot = document.createElement("div")
    dot.className = held ? "touch held" : "touch"
    Object.assign(dot.style, { left: `${x}px`, top: `${y}px` })
    dot.addEventListener("animationend", () => dot.remove())
    document.body.append(dot)
  }
  const center = () => {
    const all = [...touches.values()]
    const x = all.reduce((sum, each) => sum + each.x, 0) / all.length
    const y = all.reduce((sum, each) => sum + each.y, 0) / all.length
    return { x, y, apart: all.length > 1 ? Math.hypot(all[0].x - all[1].x, all[0].y - all[1].y) : 0 }
  }

  const began = () => {
    const coasting = coast !== undefined
    cancelAnimationFrame(coast)
    coast = undefined
    clearTimeout(hold)
    if (touch?.kind === "drag") act("gestureend", "drag", touch.at.x, touch.at.y)
    const at = center()
    // A finger that stops the scrolling doesn't also tap.
    touch = { spot: at, first: at, at, kind: undefined, fingers: touches.size, taps: !coasting && !touch?.kind && (touch?.taps ?? true), path: [] }
    left.x = left.y = 0
    startLane(at.x, at.y)
    if (touches.size === 1 && !coasting) {
      const current = touch
      hold = setTimeout(() => {
        if (touch !== current || touch.kind) return
        touch.kind = "held"
        mark(at.x, at.y, true)
      }, 450)
    }
    screen.focus({ preventScroll: true })
  }

  const moved = () => {
    if (!touch || touches.size === 0 || touch.kind === "over") return
    const at = center()
    const { first } = touch
    const far = Math.hypot(at.x - first.x, at.y - first.y)
    if (!touch.kind || touch.kind === "held") {
      const pinched = touch.fingers > 1 && Math.abs(at.apart - first.apart) > slop * 2
      if (far < slop && !pinched) return
      clearTimeout(hold)
      const drags = touch.kind === "held" || (desktop && touch.fingers === 1 && !view.larger)
      touch.kind = pinched ? "pinch" : drags ? "drag" : "scroll"
      touch.from = { ...view }
      // Scrolling stays on its line. Only a zoomed picture moves both ways.
      touch.across = Math.abs(at.x - first.x) > Math.abs(at.y - first.y)
      if (touch.kind === "drag") act("gesturestart", "drag", first.x, first.y)
    }
    if (touch.kind === "pinch") {
      const from = { ...touch.from, x: touch.from.x + at.x - first.x, y: touch.from.y + at.y - first.y }
      zoom((touch.from.zoom * at.apart) / first.apart, at.x, at.y, from)
    } else if (touch.kind === "drag") {
      act("gesturemove", "drag", at.x, at.y)
    } else {
      go(at.x - touch.at.x, at.y - touch.at.y)
      touch.path.push({ x: at.x, y: at.y, time: performance.now() })
      if (touch.path.length > 12) touch.path.shift()
    }
    touch.at = at
  }
  const go = (dx, dy, { first, across } = touch) => {
    const both = view.zoom > 1
    move(across || both ? dx : 0, !across || both ? dy : 0, first.x, first.y, step())
  }

  const ended = (cancelled) => {
    clearTimeout(hold)
    if (!touch) return
    const last = touch
    // The fingers that are still down start over, without a tap at the end.
    if (touches.size > 0) {
      if (last.kind === "drag") act("gestureend", "drag", last.at.x, last.at.y)
      const at = center()
      touch = { ...last, kind: last.kind && "over", first: at, at }
      return
    }
    touch = undefined
    if (last.kind === "drag") return act("gestureend", "drag", last.at.x, last.at.y)
    if (cancelled || !last.taps) return
    const { x, y } = last.spot
    if (last.kind === "held" || (!last.kind && last.fingers === 2)) return press("twotap", x, y)
    if (!last.kind && last.fingers === 1) {
      mark(x, y)
      press("onetap", x, y)
      // The app shows its keyboard when this put the cursor in a field.
      const spot = inChrome(x, y)
      if (!desktop) setTimeout(() => ask({ tapped: { ...spot, text: textCursor() } }), 60)
      return
    }
    if (last.kind === "scroll") glide(last)
  }

  // Scrolling runs out slowly, as it does elsewhere on a phone.
  const glide = (last) => {
    const now = performance.now()
    const recent = last.path.filter((each) => now - each.time < 100)
    if (recent.length < 2) return
    const [start, end] = [recent[0], recent.at(-1)]
    const time = Math.max(16, end.time - start.time)
    const speed = { x: (end.x - start.x) / time, y: (end.y - start.y) / time }
    let before = now
    const next = (now) => {
      const passed = Math.min(50, now - before)
      before = now
      const slower = 0.998 ** passed
      speed.x *= slower
      speed.y *= slower
      if (Math.hypot(speed.x, speed.y) < 0.12) return (coast = undefined)
      go(speed.x * passed, speed.y * passed, last)
      coast = requestAnimationFrame(next)
    }
    if (Math.hypot(speed.x, speed.y) > 0.4) coast = requestAnimationFrame(next)
  }

  for (const kind of ["touchstart", "touchmove", "touchend", "touchcancel"]) {
    addEventListener(kind, (event) => {
      event.preventDefault()
      event.stopImmediatePropagation()
      for (const { identifier, clientX, clientY } of event.changedTouches) {
        if (kind === "touchstart" || (kind === "touchmove" && touches.has(identifier))) touches.set(identifier, { x: clientX, y: clientY })
        else touches.delete(identifier)
      }
      if (kind === "touchstart") began()
      else if (kind === "touchmove") moved()
      else ended(kind === "touchcancel")
    }, { capture: true, passive: false })
  }

  // A trackpad or mouse wheel.
  let rolling
  addEventListener("wheel", (event) => {
    if (own.has(event)) return
    event.preventDefault()
    event.stopImmediatePropagation()
    const lines = event.deltaMode ? 19 : 1
    clearTimeout(rolling)
    if (rolling === undefined) startLane(event.clientX, event.clientY)
    rolling = setTimeout(() => (rolling = undefined), 300)
    move(-event.deltaX * lines, -event.deltaY * lines, event.clientX, event.clientY, 50)
  }, { capture: true, passive: false })

  // Safari's own events for a trackpad pinch have the names that noVNC uses for its touches.
  let pinch
  for (const kind of ["gesturestart", "gesturechange", "gestureend"]) {
    addEventListener(kind, (event) => {
      if (event instanceof CustomEvent) return
      event.preventDefault()
      event.stopImmediatePropagation()
      if (touches.size > 0) return
      if (kind === "gesturestart") pinch = { ...view }
      else if (pinch) zoom(pinch.zoom * event.scale, event.clientX, event.clientY, pinch)
    }, { capture: true, passive: false })
  }
}

/** The mouse pointer is the bar that means text: narrow, and held at its middle. */
function textCursor() {
  const { rgbaPixels: pixels, w, h, hoty } = screen._cursorImage ?? {}
  if (!pixels?.length) return false
  let [minX, maxX, minY, maxY] = [w, -1, h, -1]
  for (let at = 0; at < w * h; at++) {
    if (pixels[at * 4 + 3] < 128) continue
    const x = at % w
    const y = (at - x) / w
    ;[minX, maxX, minY, maxY] = [Math.min(minX, x), Math.max(maxX, x), Math.min(minY, y), Math.max(maxY, y)]
  }
  const tall = maxY - minY + 1
  const middle = (hoty - minY) / tall
  return tall > 4 && maxX - minX + 1 < tall * 0.75 && middle > 0.3 && middle < 0.7
}

const keys = {
  Escape: 0xff1b, Tab: 0xff09, Enter: 0xff0d, Backspace: 0xff08, Delete: 0xffff,
  ArrowLeft: 0xff51, ArrowUp: 0xff52, ArrowRight: 0xff53, ArrowDown: 0xff54,
  Home: 0xff50, End: 0xff57, PageUp: 0xff55, PageDown: 0xff56,
}
const modifiers = { ctrl: 0xffe3, alt: 0xffe9, shift: 0xffe1 }
const press = (keysym, held = []) => {
  for (const name of held) screen.sendKey(modifiers[name], null, true)
  screen.sendKey(keysym, null)
  for (const name of [...held].reverse()) screen.sendKey(modifiers[name], null, false)
}

window.serverChrome = {
  type(text, held = []) {
    for (const character of text.replace(/\r\n?/g, "\n")) {
      if (character === "\n") press(keys.Enter, held)
      else if (character === "\t") press(keys.Tab, held)
      // The desktop's server drops the Shift of a capital letter, which would spoil a password.
      else if (desktop && /\p{Lu}/u.test(character) && !held.includes("shift"))
        press(keysyms.lookup(character.codePointAt(0)), [...held, "shift"])
      else press(keysyms.lookup(character.codePointAt(0)), held)
    }
  },
  key(name, held = []) {
    if (keys[name]) press(keys[name], held)
  },
  /** The app's keyboard covers this much of the bottom. The picture slides up, so the last tap stays in sight. */
  cover(height) {
    view.covered = Math.max(0, height)
    const size = canvas()?.getBoundingClientRect().height ?? 0
    if (height > 0 && tapped !== undefined) {
      view.y = Math.min(view.y, visibleHeight() - Math.min(140, visibleHeight() / 3) - tapped * size)
    }
    place({ glide: true })
  },
  close() {
    helper?.close()
    screen.disconnect()
  },
}
