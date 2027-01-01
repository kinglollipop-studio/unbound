// The Mac password card against a stand-in for Unbound's part on the Mac. The sealing and the window itself are tested in Swift.
import assert from "node:assert/strict"
import { existsSync, mkdtempSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test from "node:test"
import { generateKeyPairSync } from "node:crypto"
import plugin from "./index.mjs"
import { isHiding } from "./hide.mjs"
import { macWindow, seal } from "./mac.mjs"
import { shared } from "./shared.mjs"

const open = { state: "open", app: "Safari", text: "Sign in with your passkey?", key: "a2V5" }

/** `lines` are what the Mac says at first, `answers` what it says after each password. "exit" ends the connection. */
async function load(t, lines, answers = [], { folder = "/projects/mine", sealed = true, ...more } = {}) {
  t.after(() => shared.macRefused.splice(0))
  const script = join(mkdtempSync(join(tmpdir(), "mac-")), "mac.mjs")
  writeFileSync(script, `
    const say = (lines) => { for (const line of lines) line === "exit" ? process.exit() : console.log(JSON.stringify(line)) }
    const answers = ${JSON.stringify(answers)}
    say(${JSON.stringify(lines)})
    process.stdin.on("data", (data) => say(answers.shift() ?? [{ state: data.toString() === "sealed\\n" ? "entered" : "damaged" }, "exit"]))
    process.stdin.on("end", () => process.exit())
    process.on("SIGUSR2", () => say([{ state: "closed" }, "exit"]))`)
  const tools = {}
  let rpc
  const alerts = []
  const changes = []
  const sessions = { worker: { parentID: "main", location: { directory: "/elsewhere/worktree" } }, main: { location: { directory: folder } } }
  await plugin.setup({
    options: { mac: { name: "Test Mac", folders: ["/projects/mine"], command: [process.execPath, script], sealed }, ...more },
    session: { hook: async () => {}, get: async ({ sessionID }) => sessions[sessionID] },
    tool: { hook: async () => {}, transform: async (change) => change({ add: (tool) => (tools[tool.name] = tool) }) },
    rpc: Object.assign(() => ({}), { register: async (_, methods) => ((rpc = methods), { events: { emit: async (...event) => changes.push(event) } }) }),
    experimental: { push: { send: async (alert) => alerts.push(alert), clear: async () => {} } },
  })
  const stop = new AbortController()
  const call = tools.fill_mac_password.execute({}, { sessionID: "worker", signal: stop.signal })
  call.catch(() => {})
  t.after(async () => {
    stop.abort()
    await call.catch(() => {})
  })
  const until = async (check) => {
    for (;;) {
      const [item] = (await rpc.pending()).items
      if (item && check(item)) return item
      await new Promise((resolve) => setTimeout(resolve, 10))
    }
  }
  return { tools, rpc, call, until, alerts, stop }
}

test("the card shows what the Mac read, and only the sealed value passes through", async (t) => {
  const { tools, rpc, call, until, alerts } = await load(t, [open])
  assert.deepEqual(Object.keys(tools), ["fill_mac_password"])
  assert.deepEqual(tools.fill_mac_password.input.properties, {})
  const { id, askedAt, ...card } = await until(() => true)
  assert.deepEqual(card, { sessionID: "worker", rootID: "main", kind: "mac_password", service: "Safari", reason: open.text, key: open.key, browser: "Test Mac" })
  assert.equal(alerts[0].body, "Safari needs your Mac password.")
  assert.deepEqual(await rpc.answer({ id, value: "sealed" }), { status: "filled" })
  assert.match((await call).content, /password window of Safari on Test Mac, and the window closed\. That doesn't prove/)
  assert.equal(isHiding(), false)
  assert.equal(shared.pending.size, 0)
})
test("a wrong password keeps the card, with the window's new words and key", async (t) => {
  const { rpc, call, until } = await load(t, [open], [[{ state: "refused" }, { ...open, text: "Try again", key: "bmV3" }]])
  const { id } = await until(() => true)
  const wrong = await rpc.answer({ id, value: "sealed" })
  assert.equal(wrong.status, "failed")
  assert.match(wrong.message, /didn’t accept/)
  const again = await until(({ key }) => key === "bmV3")
  assert.deepEqual([again.id, again.reason, again.closed], [id, "Try again", undefined])
  assert.deepEqual(await rpc.answer({ id, value: "sealed" }), { status: "filled" })
  await call
})
test("a window that closes while the owner types says so and can be tried again", async (t) => {
  const { rpc, call, until } = await load(t, [open, { state: "closed" }, "exit"])
  const { id } = await until(({ closed }) => closed)
  const late = await rpc.answer({ id, value: "sealed" })
  assert.deepEqual([late.status, /closed or changed/.test(late.message)], ["failed", true])
  assert.deepEqual(await rpc.again({ id }), { status: "again" })
  assert.match((await call).content, /want to try again/)
})
test("a window that changes at the last moment gets nothing, and a lost connection claims nothing", async (t) => {
  for (const [answer, message] of [[[{ state: "closed" }, "exit"], /Nothing was filled in/], [["exit"], /connection to the Mac was lost/]]) {
    const { rpc, until, stop, call } = await load(t, [open], [answer])
    const { id } = await until(() => true)
    const reply = await rpc.answer({ id, value: "sealed" })
    assert.equal(reply.status, "failed")
    assert.match(reply.message, message)
    assert.equal((await until(() => true)).closed, true)
    stop.abort()
    await assert.rejects(call, /stopped/)
  }
})
test("three wrong passwords within a day are the limit, whichever call they came through", async (t) => {
  const wrong = [{ state: "refused" }, { ...open, key: "bmV3" }]
  const first = await load(t, [open], [wrong, wrong])
  const { id } = await first.until(() => true)
  for (let tries = 0; tries < 2; tries++) assert.match((await first.rpc.answer({ id, value: "sealed" })).message, /didn’t accept/)
  await first.rpc.decline({ id })
  await first.call
  const second = await load(t, [open], [wrong])
  const card = await second.until(() => true)
  assert.match((await second.rpc.answer({ id: card.id, value: "sealed" })).message, /refused three passwords/)
  assert.deepEqual((({ closed, stopped }) => ({ closed, stopped }))(await second.until(() => true)), { closed: true, stopped: true })
  assert.deepEqual(await second.rpc.again({ id: card.id }), { status: "gone" })
  assert.deepEqual(await second.rpc.decline({ id: card.id }), { status: "declined" })
  assert.match((await second.call).content, /Don't try again today/)
  const third = await load(t, [open])
  await assert.rejects(third.call, /refused three passwords within a day/)
  assert.equal(third.alerts.length, 0)
  shared.macRefused[0] -= 25 * 60 * 60_000
  const nextDay = await load(t, [open])
  await nextDay.until(() => true)
})
test("an open window can't be asked for again, and only one card is open at a time", async (t) => {
  const { rpc, tools, until, call } = await load(t, [open])
  const { id } = await until(() => true)
  assert.deepEqual(await rpc.again({ id }), { status: "gone" })
  await assert.rejects(tools.fill_mac_password.execute({}, { sessionID: "main", signal: new AbortController().signal }), /already has a card/)
  assert.deepEqual(await rpc.decline({ id }), { status: "declined" })
  assert.match((await call).content, /not to do this now/)
})
test("another conversation cannot start a Mac helper before the first card opens", async (t) => {
  const opening = await load(t, [])
  const second = await load(t, [open])
  const deadline = setTimeout(() => second.stop.abort(), 500)
  t.after(() => clearTimeout(deadline))
  assert.deepEqual((await opening.rpc.pending()).items, [])
  await assert.rejects(second.call, /already has a card/)
  assert.equal(second.alerts.length, 0)
  opening.stop.abort()
  await assert.rejects(opening.call)
  const next = await load(t, [open])
  const { id } = await next.until(() => true)
  await next.rpc.decline({ id })
  await next.call
})
test("without one clear window there is no card", async (t) => {
  for (const [line, message] of [[{ state: "none" }, /no macOS password window/], [{ state: "several" }, /More than one/], [{ state: "locked" }, /locked/],
    [{ state: "permission" }, /^permission_missing: accessibility on Test Mac$/], ["exit", /didn't answer/]]) {
    const { call, alerts } = await load(t, [line])
    await assert.rejects(call, ({ message: text }) => message.test(text))
    assert.equal(alerts.length, 0)
  }
})
test("another project's conversations can't use it", async (t) => {
  const { call, alerts } = await load(t, [open], [], { folder: "/projects/mine-too" })
  await assert.rejects(call, /can't be used from this project/)
  assert.equal(alerts.length, 0)
  const inside = await load(t, [open], [], { folder: "/projects/mine/one" })
  await inside.until(() => true)
})

// The card for apps that don't know `mac_password` yet.
const key = generateKeyPairSync("x25519").publicKey.export({ type: "spki", format: "der" }).subarray(-32).toString("base64")
const real = { ...open, key }
const plain = { sealed: false }
// OpenCode's runtime has this cipher, but Node only since 24.7.
const cipher = await crypto.subtle.generateKey("ChaCha20-Poly1305", false, ["encrypt"]).catch(() => undefined)
const seals = { skip: !cipher && "needs Node 24.7 or later" }
/** Past the moment in which the owner can't have read yet that the window closed. */
const later = (t) => {
  const now = Date.now()
  t.mock.method(Date, "now", () => now + 60_000)
}

test("without sealing in the app, the usual password card says what window it is for", seals, async (t) => {
  const { rpc, call, until, alerts } = await load(t, [real], [[{ state: "entered" }, "exit"]], plain)
  const { id, askedAt, ...card } = await until(() => true)
  assert.deepEqual(card, { sessionID: "worker", rootID: "main", kind: "password", service: "your Test Mac", site: "macOS window in Safari",
    reason: `${open.text}\n\nThis is a macOS window, not a web page. No agent can read what you type into it.` })
  assert.equal(alerts[0].body, "Safari needs your Mac password.")
  assert.match((await rpc.answer({ id, value: "x".repeat(1025) })).message, /too long/)
  assert.deepEqual(await rpc.answer({ id, value: "made-up password" }), { status: "filled" })
  assert.match((await call).content, /went into the password window of Safari/)
  assert.equal(isHiding(), false)
})
test("the password is sealed before it leaves for the Mac", seals, async () => {
  const once = await seal("made-up password", real)
  assert.equal(Buffer.from(once, "base64").length, 32 + 1024 + 16)
  assert.notEqual(once, await seal("made-up password", real))
  for (const value of ["", "a\0b", "é".repeat(513)]) assert.equal(await seal(value, real), undefined)
})
test("the usual card says at once that the window closed, and Fill in asks for a new one", seals, async (t) => {
  const { rpc, call, until } = await load(t, [real, { state: "closed" }, "exit"], [], plain)
  const { id, reason } = await until(({ closed }) => closed)
  assert.match(reason, /^The window on the Mac closed before you answered\. Nothing was filled in\. To have it opened again/)
  // Typed while it closed: the owner is told, and nothing is reopened behind their back.
  assert.match((await rpc.answer({ id, value: "made-up password" })).message, /closed or changed/)
  later(t)
  assert.deepEqual(await rpc.answer({ id, value: "x" }), { status: "filled" })
  assert.match((await call).content, /open the same window again, then call this right away/)
})
test("a wrong password on the usual card can be tried again, until the third", seals, async (t) => {
  const wrong = [{ state: "refused" }, { ...real, text: "Try again" }]
  const { rpc, call, until } = await load(t, [real], [wrong, wrong, wrong], plain)
  const { id } = await until(() => true)
  for (let tries = 0; tries < 2; tries++) assert.match((await rpc.answer({ id, value: "wrong" })).message, /didn’t accept/)
  assert.match((await until(() => true)).reason, /^Try again/)
  assert.match((await rpc.answer({ id, value: "wrong" })).message, /refused three passwords/)
  assert.match((await until(() => true)).reason, /refused three passwords.*Tap Not now to close this card\.$/)
  later(t)
  assert.deepEqual(await rpc.answer({ id, value: "x" }), { status: "filled" })
  assert.match((await call).content, /Don't try again today/)
})
test("fill_password points to this for the Mac's own window", async (t) => {
  const { tools } = await load(t, [open], [], { serverChrome: "http://127.0.0.1:1" })
  assert.match(tools.fill_password.description, /^[^\n]+\n\nFor a macOS window .* use fill_mac_password instead\./)
})

test("a second wrong password keeps its own refusal window after the first one opens", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] })
  const folder = mkdtempSync(join(tmpdir(), "mac-window-"))
  const ready = join(folder, "ready"), go = join(folder, "go")
  const script = join(folder, "helper.mjs")
  writeFileSync(script, [
    "import { existsSync, writeFileSync } from \"node:fs\"",
    "const say = (value) => console.log(JSON.stringify(value))",
    "say({ state: \"open\", app: \"Safari\", text: \"one\", key: \"a2V5\" })",
    "let attempts = 0",
    "process.stdin.on(\"data\", () => {",
    "  attempts++",
    "  if (attempts === 1) {",
    "    say({ state: \"refused\" })",
    "    say({ state: \"open\", app: \"Safari\", text: \"two\", key: \"bmV3\" })",
    "  } else {",
    "    say({ state: \"refused\" })",
    `    writeFileSync(${JSON.stringify(ready)}, "x")`,
    "    const wait = setInterval(() => {",
    `      if (existsSync(${JSON.stringify(go)})) {`,
    "        clearInterval(wait)",
    "        say({ state: \"open\", app: \"Safari\", text: \"three\", key: \"bmV3\" })",
    "      }",
    "    }, 5)",
    "  }",
    "})",
  ].join("\n"))
  const window = macWindow({ command: [process.execPath, script] }, { opened() {}, closed() {} })
  t.after(() => window.stop())
  assert.equal((await window.first).state, "open")
  assert.equal(await window.fill("sealed"), "refused")
  t.mock.timers.tick(4700)
  const second = window.fill("sealed")
  for (let tries = 0; !existsSync(ready) && tries < 100000; tries++) await new Promise(setImmediate)
  assert.equal(existsSync(ready), true)
  for (let turns = 0; turns < 20; turns++) await new Promise(setImmediate)
  t.mock.timers.tick(400)
  writeFileSync(go, "x")
  assert.equal(await second, "refused")
})
