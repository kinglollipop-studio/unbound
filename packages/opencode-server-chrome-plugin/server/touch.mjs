// Helps the owner's fingers in the server's Chrome. A mouse wheel only turns in steps of 120 points, so the picture's
// page sends exact distances here instead. It also hears whether a tap put the cursor in something to type in.
// The page reaches this private socket with the picture's own key. One JSON message per line.
import { chmodSync, rmSync } from "node:fs"
import { createServer } from "node:net"
import { createInterface } from "node:readline"

const [socketPath, port] = process.argv.slice(2)

// Where the page starts below Chrome's own bars, and whether an open menu needs the real wheel.
const looks = `document.visibilityState === "visible" && {
  top: outerHeight - (innerHeight * devicePixelRatio) / 2, width: outerWidth,
  menu: CSS.supports("selector(:open)") && document.querySelector("select:open") !== null }`

// Never reads what is in the field.
const focused = `(() => {
  let at = document.activeElement
  const inner = () => {
    try { return at?.shadowRoot?.activeElement ?? at?.contentDocument?.activeElement } catch { return undefined }
  }
  while (inner()) at = inner()
  if (at?.tagName === "IFRAME" || at?.tagName === "FRAME") return "inside"
  if (at?.isContentEditable || at?.ownerDocument.designMode === "on") return "field"
  if (at?.tagName === "TEXTAREA") return at.readOnly ? "" : "field"
  const pressed = ["button", "checkbox", "color", "file", "image", "radio", "range", "reset", "submit"]
  return at?.tagName === "INPUT" && !at.readOnly && !pressed.includes(at.type) ? "field" : ""
})()`

/** One page or frame in Chrome. */
class Target {
  #calls = new Map()
  #last = 0
  constructor({ id, webSocketDebuggerUrl }) {
    this.id = id
    this.socket = new WebSocket(webSocketDebuggerUrl)
    this.opened = new Promise((resolve, reject) => {
      this.socket.onopen = resolve
      this.socket.onclose = this.socket.onerror = () => {
        this.closed = true
        reject(new Error("Chrome closed it"))
        for (const { reject } of this.#calls.values()) reject(new Error("Chrome closed it"))
      }
    })
    this.opened.catch(() => {})
    this.socket.onmessage = ({ data }) => {
      const { id, result } = JSON.parse(data)
      this.#calls.get(id)?.resolve(result)
    }
  }
  async send(method, params) {
    const id = ++this.#last
    let late
    try {
      return await new Promise((resolve, reject) => {
        this.#calls.set(id, { resolve, reject })
        // A page that shows an alert, or is busy, doesn't answer.
        late = setTimeout(() => reject(new Error("Chrome didn't answer")), 1000)
        this.opened.then(() => this.socket.send(JSON.stringify({ id, method, params })), reject)
      })
    } finally {
      clearTimeout(late)
      this.#calls.delete(id)
    }
  }
  async evaluate(expression) {
    return (await this.send("Runtime.evaluate", { expression, returnByValue: true }))?.result?.value
  }
  close() {
    this.socket.close()
  }
}

const targets = async () => (await fetch(`http://127.0.0.1:${port}/json/list`, { signal: AbortSignal.timeout(1000) })).json()

class Fingers {
  /** The tab in front. */
  page = undefined
  #due = undefined
  #sending = false

  // Chrome lists the tab on screen first. Asking the tabs doesn't tell them apart: while the browser tool is
  // connected, hidden ones call themselves visible too.
  async find() {
    const front = (await targets()).find(({ type }) => type === "page")
    if (this.page?.closed || this.page?.id !== front?.id) {
      this.close()
      this.page = front && new Target(front)
    }
    return this.page?.evaluate(looks).catch(() => undefined)
  }

  async precise({ y }) {
    const look = await this.find()
    this.top = look?.top
    return !!look && !look.menu && y >= look.top
  }

  // One at a time, so a slow page gets one long step instead of a queue of short ones.
  async scroll({ x, y, dx, dy }) {
    this.#due = { x, y, dx: (this.#due?.dx ?? 0) + dx, dy: (this.#due?.dy ?? 0) + dy }
    if (this.#sending) return
    this.#sending = true
    try {
      while (this.#due && this.page) {
        const { x, y, dx, dy } = this.#due
        this.#due = undefined
        await this.page.send("Input.dispatchMouseEvent", { type: "mouseWheel", x, y: y - this.top, deltaX: dx, deltaY: dy })
      }
    } finally {
      this.#sending = false
      this.#due = undefined
    }
  }

  async typing({ x, y, text }) {
    const look = await this.find()
    if (!look) return false
    // Chrome doesn't tell when its address bar has the cursor, but the bar is always in the second row, between Reload
    // and the bookmark star.
    if (y < look.top) return y > 44 && y < 84 && x > 112 && x < look.width - 116
    let found = await this.page.evaluate(focused)
    let outer = [this.page.id]
    // A field can sit in a frame from another site, which is a target of its own.
    for (let depth = 0; found === "inside" && depth < 5; depth++) {
      const frames = (await targets()).filter(({ type, parentId }) => type === "iframe" && outer.includes(parentId))
      // Chrome doesn't list a frame from a sister site, so only the shape of the mouse pointer is left.
      if (!frames.length) return text
      const answers = await Promise.all(frames.map(async (each) => {
        const frame = new Target(each)
        try { return await frame.evaluate(focused) } catch { return "" } finally { frame.close() }
      }))
      found = answers.find((each) => each === "field") ?? answers.find((each) => each === "inside")
      outer = frames.filter((_, index) => answers[index] === "inside").map(({ id }) => id)
    }
    return found === "field"
  }

  close() {
    this.page?.close()
    this.page = undefined
  }
}

const number = (value) => Number.isFinite(value)
const server = createServer((client) => {
  const fingers = new Fingers()
  const answer = (message) => client.writable && client.write(`${JSON.stringify(message)}\n`)
  client.on("error", () => client.destroy())
  client.on("close", () => fingers.close())
  createInterface({ input: client }).on("line", async (line) => {
    try {
      const { start, scroll, tapped } = JSON.parse(line)
      if (start && number(start.y)) answer({ start: start.id, precise: await fingers.precise(start).catch(() => false) })
      if (scroll && [scroll.x, scroll.y, scroll.dx, scroll.dy].every(number)) await fingers.scroll(scroll)
      if (tapped && number(tapped.x) && number(tapped.y)) {
        const ask = () => fingers.typing(tapped).catch(() => false)
        // Pages can take a moment to move the cursor.
        const typing = (await ask()) || (await new Promise((resolve) => setTimeout(resolve, 200)).then(ask))
        answer({ typing: typing === true })
      }
    } catch {
      // The page scrolls with the wheel when nothing comes back.
    }
  }).on("error", () => {})
})
rmSync(socketPath, { force: true })
server.listen(socketPath, () => chmodSync(socketPath, 0o600))
