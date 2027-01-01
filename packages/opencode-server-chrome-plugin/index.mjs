import { execFile } from "node:child_process"
import { mkdir, readFile, rename, rm, stat, writeFile } from "node:fs/promises"
import { createConnection } from "node:net"
import { homedir } from "node:os"
import { join } from "node:path"

const id = "unbound.server-chrome"
const server = "server-chrome"
const holdFor = 15 * 60_000
const heldMessage =
  "The owner has taken over this Chrome. Nothing was done. Stop here and wait for them to hand it back; then look at the page again before you act, because it may have changed."

const askDescription = `Ask the owner to do one step themselves on this server's screen, such as signing in, passing a "prove you're human" check or approving something in an app. They get a card in this conversation, and an alert, with a button that opens the screen; this waits until they are done.

screen "chrome" is the Chrome that the server-chrome tools use, with its tabs as you left them, so open the right page first. screen "desktop" is the server's whole desktop, for anything outside that Chrome. Do everything you can yourself first. Use fill_password instead if it's available and the page only needs a password or code. Afterwards look again and check that the step worked.`

// The owner's screen shape replaces the normal one, so add that back before choosing it.
const resize = `m=desktop
xrandr --newmode $m 348.5 2560 2760 3032 3504 1600 1603 1609 1658
xrandr --addmode VNC-0 $m
xrandr --output VNC-0 --mode $m`

const object = (properties = {}, required = Object.keys(properties)) => ({
  type: "object",
  additionalProperties: false,
  required,
  properties,
})
const text = (maxLength, description) => ({ type: "string", minLength: 1, maxLength, ...(description ? { description } : {}) })
const screens = { type: "string", enum: ["chrome", "desktop"] }
const askOutput = object({
  id: text(100), sessionID: text(200), rootID: text(200), screen: screens, title: text(60), reason: text(200), askedAt: { type: "number" },
})
// OpenCode gives every folder its own copy of this file, and there is one owner, so the copies share this.
// A restart ends the tool call, so nothing needs to be kept.
const shared = (globalThis[Symbol.for(id)] ??= { asks: new Map(), turns: Promise.resolve() })
const asks = shared.asks
// Handing Chrome back takes a moment. Taking it again meanwhile waits, so the end of one turn can't undo the next.
const inTurn = (work) => {
  const result = shared.turns.then(work)
  shared.turns = result.catch(() => {})
  return result
}

const time = { type: ["number", "null"] }
const statusOutput = object({
  running: { type: "boolean" },
  desktop: { type: "boolean" },
  heldUntil: time,
  lastUse: { anyOf: [object({ sessionID: { type: "string" }, at: { type: "number" } }), { type: "null" }] },
})

// A socket file can outlive SSH, and SSH can listen before the Mac helper is
// reachable. The helper sends its host packet before any request starts capture.
function macAnswers(path) {
  return new Promise((resolve) => {
    const socket = createConnection(path)
    let packet = Buffer.alloc(0)
    const done = (ready) => {
      clearTimeout(deadline)
      socket.destroy()
      resolve(ready)
    }
    const deadline = setTimeout(() => done(false), 1500)
    socket.once("error", () => done(false))
    socket.once("close", () => {
      clearTimeout(deadline)
      resolve(false)
    })
    socket.on("data", (bytes) => {
      // OCScreenWire's host packet is a five-byte header and an optional 16-byte UUID.
      packet = Buffer.concat([packet, bytes.subarray(0, 21 - packet.length)])
      if (packet.length < 5) return
      const size = packet.readUInt32BE(0)
      if (packet[4] !== 1 || (size !== 0 && size !== 16)) done(false)
      else if (packet.length >= 5 + size) done(true)
    })
  })
}

export default {
  id,
  async setup(ctx) {
    const state = ctx.options?.stateDir ?? join(homedir(), ".local/state/server-chrome")
    const display = ctx.options?.display ?? ":21"
    const file = (name) => join(state, name)

    // OpenCode loads the plugin once per folder, so what they share is kept in files.
    const read = async (name) => {
      try {
        return JSON.parse(await readFile(file(name), "utf8"))
      } catch (error) {
        if (error.code === "ENOENT") return null
        throw error
      }
    }
    const write = async (name, value) => {
      await mkdir(state, { recursive: true, mode: 0o700 })
      const next = file(`${name}.${process.pid}.${Math.random().toString(36).slice(2)}`)
      await writeFile(next, JSON.stringify(value), { mode: 0o600 })
      await rename(next, file(name))
    }
    const heldUntil = async () => {
      const until = (await read("hold.json"))?.until
      return until > Date.now() ? until : null
    }
    const token = async (screen = "vnc") => {
      try {
        await stat(file(`${screen}.sock`))
        const lines = (await readFile(file("token"), "utf8")).split("\n")
        return lines.find((line) => line.endsWith(`/${screen}.sock`))?.split(":")[0] ?? null
      } catch (error) {
        if (error.code === "ENOENT") return null
        throw error
      }
    }
    const desktopSize = () =>
      new Promise((resolve) => {
        const env = { ...process.env, DISPLAY: display, XAUTHORITY: file("Xauthority") }
        execFile("sh", ["-c", resize], { env, timeout: 5000 }, resolve)
      })

    const handBack = async () => {
      await desktopSize()
      await rm(file("hold.json"), { force: true })
    }

    await ctx.tool.hook("execute.before", async (event) => {
      // Unbound's password tool types into this Chrome too, so it stays out while the owner has it.
      const uses = event.tool.startsWith(`${server}_`) || (event.tool === "fill_password" && event.input?.browser === "server")
      if (!uses) return
      const hold = await read("hold.json")
      if (hold?.until > Date.now()) throw new Error(heldMessage)
      if (hold) {
        // The owner's phone went away without handing Chrome back, so it still has the phone's size.
        await inTurn(async () => {
          if (await heldUntil()) throw new Error(heldMessage)
          await handBack()
        })
        // The owner may have taken it again while this waited.
        if (await heldUntil()) throw new Error(heldMessage)
      }
      await write("use.json", { sessionID: event.sessionID, at: Date.now() })
    })

    const rootOf = async (sessionID) => {
      let current = sessionID
      for (let depth = 0; depth < 10; depth++) {
        const parent = (await ctx.session.get({ sessionID: current }).catch(() => undefined))?.parentID
        if (!parent) break
        current = parent
      }
      return current
    }
    let events
    const changed = ({ sessionID, rootID }) => events?.emit("changed", { sessionID, rootID })?.catch?.(() => {})

    await ctx.tool.transform((tools) => {
      tools.add({
        name: "ask_takeover",
        description: askDescription,
        options: { codemode: false },
        input: object({
          screen: screens,
          title: text(60, "What the owner should do, such as: Sign in to Google"),
          reason: text(200, "One short sentence for the owner: why it is needed now"),
        }),
        execute: async ({ screen, title, reason }, call) => {
          // Without an app that shows the card, a conversation would wait for nothing.
          if (!(await read("app.json"))) throw new Error("The owner's app can't show this card yet. Tell them in your reply what to do, and that Computer > Take over opens the screen.")
          if (!(await token(screen === "desktop" ? "desktop" : "vnc"))) throw new Error("That screen isn't running on this server.")
          const answer = Promise.withResolvers()
          const ask = {
            id: crypto.randomUUID(), sessionID: call.sessionID, rootID: await rootOf(call.sessionID),
            screen, title, reason, askedAt: Date.now(),
          }
          const stop = () => answer.resolve("stopped")
          call.signal.addEventListener("abort", stop)
          if (call.signal.aborted) stop()
          asks.set(ask.id, { ask, finish: answer.resolve })
          try {
            changed(ask)
            ctx.experimental?.push?.send({ id: ask.id, sessionID: ask.rootID, body: `${title}. ${reason}`, attention: true })?.catch?.(() => {})
            const outcome = await answer.promise
            if (outcome === "stopped") throw new Error("This was stopped before the owner answered.")
            return {
              content: outcome === "done"
                ? "The owner used the screen and handed it back. Look again before you act, and check that the step worked."
                : "The owner chose not to do this now. Don't ask again unless they bring it up. Continue with what doesn't need it.",
            }
          } finally {
            asks.delete(ask.id)
            call.signal.removeEventListener("abort", stop)
            changed(ask)
            ctx.experimental?.push?.clear([ask.id])?.catch?.(() => {})
          }
        },
      })
    })

    const registration = await ctx.rpc.register(
      {
        id,
        methods: {
          status: { input: object(), output: statusOutput },
          watch: { input: object(), output: object({ token: { type: ["string", "null"] } }) },
          take: { input: object({ turn: text(100) }, []), output: object({ token: { type: ["string", "null"] }, heldUntil: time }) },
          desktop: { input: object(), output: object({ token: { type: ["string", "null"] } }) },
          mac: { input: object(), output: object({ token: { type: ["string", "null"] }, name: { type: ["string", "null"] } }) },
          release: { input: object({ turn: text(100) }, []), output: object({ released: { type: "boolean" } }) },
          asks: { input: object(), output: object({ items: { type: "array", items: askOutput } }) },
          answer: { input: object({ id: text(100), done: { type: "boolean" } }), output: object({ found: { type: "boolean" } }) },
        },
        events: { changed: { schema: object({ sessionID: text(200), rootID: text(200) }) } },
      },
      {
        status: async () => ({
          running: (await token()) !== null,
          desktop: (await token("desktop")) !== null,
          heldUntil: await heldUntil(),
          lastUse: await read("use.json"),
        }),
        watch: async () => ({ token: await token() }),
        // Conversations have no tool for the desktop, so nobody has to be kept out.
        desktop: async () => ({ token: await token("desktop") }),
        // A picture only. The helper starts recording only when a viewer asks for it.
        mac: async () => {
          const ticket = await token("mac")
          return {
            token: ticket && await macAnswers(file("mac.sock")) ? ticket : null,
            name: ctx.options?.macName ?? null,
          }
        },
        // The app repeats this while the owner is there, so a lost phone can't hold Chrome for good.
        take: ({ turn }) => inTurn(async () => {
          const current = await token()
          if (!current) return { token: null, heldUntil: null }
          const until = Date.now() + holdFor
          await write("hold.json", { until, turn })
          return { token: current, heldUntil: until }
        }),
        // A late release from a screen that was closed leaves a newer turn alone.
        release: ({ turn }) => inTurn(async () => {
          const hold = await read("hold.json")
          if (!turn || !hold?.turn || hold.turn === turn) await handBack()
          return { released: true }
        }),
        asks: async () => {
          // Only an app that shows the card reads this list.
          if (!(await read("app.json"))) await write("app.json", { showsAsks: true })
          return { items: [...asks.values()].map(({ ask }) => ask) }
        },
        answer: async ({ id, done }) => {
          const entry = asks.get(id)
          entry?.finish(done ? "done" : "declined")
          return { found: entry !== undefined }
        },
      },
    )
    events = registration?.events
  },
}
