// Runs the real screen, Chrome, picture and tool parts beside stock OpenCode 2.6.6, with an
// offline model and an iPhone-shaped browser as the owner.
//   node test_server_chrome_2_6_6.cjs /path/to/opencode-2.6.6
const assert = require("node:assert/strict")
const { execFileSync, spawn } = require("node:child_process")
const fs = require("node:fs")
const http = require("node:http")
const net = require("node:net")
const os = require("node:os")
const path = require("node:path")
const { chromium } = require("playwright")

// noVNC is linked at runtime so the package holds no committed symlink.
const novnc = path.join(__dirname, "server/view/novnc")
try { fs.lstatSync(novnc) } catch { fs.symlinkSync("../node_modules/@novnc/novnc", novnc) }

const opencode = path.resolve(process.argv[2])
const root = fs.mkdtempSync(path.join(os.tmpdir(), "server-chrome-"))
const state = path.join(root, "state")
const work = path.join(root, "work")
const second = path.join(root, "second")
fs.mkdirSync(path.join(root, "home"))
fs.mkdirSync(work)
fs.mkdirSync(second)
const ports = { view: 16081, tool: 18931, debug: 19229, page: 16082, model: 16083, opencode: 16084 }
const children = []
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))
const until = async (check, what, ms = 20000) => {
  const end = Date.now() + ms
  let last
  while (Date.now() < end) {
    try {
      const value = await check()
      if (value) return value
    } catch (error) {
      last = error
    }
    await sleep(100)
  }
  throw new Error(`Timed out waiting for ${what}${last ? `: ${last.message}` : ""}`)
}
const start = (name, command, args, options) => {
  const log = fs.openSync(path.join(root, `${name}.log`), "w")
  children.push(spawn(command, args, { stdio: ["ignore", log, log], detached: true, ...options }))
}
const part = (name) =>
  start(name, path.join(__dirname, "server/server-chrome.sh"), [name], {
    env: {
      ...process.env, SERVER_CHROME_STATE: state, SERVER_CHROME_DISPLAY: ":61", SERVER_CHROME_VIEW_PORT: ports.view,
      SERVER_CHROME_TOOL_PORT: ports.tool, SERVER_CHROME_DEBUG_PORT: ports.debug,
      SERVER_DESKTOP_DISPLAY: ":62", SERVER_DESKTOP_XAUTHORITY: "/dev/null",
      SERVER_CHROME_FLAGS: `${process.env.SERVER_CHROME_FLAGS ?? ""} http://127.0.0.1:${ports.page}/`,
    },
  })

let submitted = ""
const page = http.createServer((request, response) => {
  response.setHeader("content-type", "text/html")
  if (request.url === "/frame") return response.end("<input id=inner style='position:fixed;inset:0'>")
  response.end(`<meta name=viewport content="width=device-width"><title>Sign in</title>
<input id=code aria-label=Code style="width:90%;height:60vh;font-size:30px"><p id=size></p>
<iframe src="http://localhost:${ports.page}/frame" width=200 height=40></iframe><div style="height:5000px">Text to read</div>
<script>setInterval(()=>size.textContent=innerWidth+" wide",100)</script>`)
})

// The offline model calls the tool named in the last message, then stops.
const model = http.createServer(async (request, response) => {
  let raw = ""
  for await (const chunk of request) raw += chunk
  const body = JSON.parse(raw)
  const names = (body.tools ?? []).map((tool) => tool.function.name)
  const last = body.messages.at(-1)
  const asking = JSON.stringify(last.content).includes("Ask the owner")
  const filling = JSON.stringify(last.content).match(/Fill the password in (\w+)/)?.[1]
  const wanted = asking ? "ask_takeover" : filling ? "fill_password" : "server-chrome_browser_snapshot"
  const call = names.length && last.role === "user" && names.find((name) => name === wanted)
  const input = filling ? { browser: filling } : asking ? { screen: "desktop", title: "Sign in to Google", reason: "The notebook needs your account." } : {}
  if (names.length && last.role === "user") submitted = names.join(" ")
  const delta = call
    ? { role: "assistant", tool_calls: [{ index: 0, id: `c${Date.now()}`, type: "function", function: { name: call, arguments: JSON.stringify(input) } }] }
    : { role: "assistant", content: "Done" }
  const line = (choice) => `data: ${JSON.stringify({ id: "x", object: "chat.completion.chunk", created: 1, model: "m", choices: [{ index: 0, ...choice }] })}\n\n`
  response.setHeader("content-type", "text/event-stream")
  response.end(line({ delta, finish_reason: null }) + line({ delta: {}, finish_reason: call ? "tool_calls" : "stop" }) + "data: [DONE]\n\n")
})

const api = async (route, body, raw) => {
  const response = await fetch(`http://127.0.0.1:${ports.opencode}${route}`, {
    method: body === undefined ? "GET" : "POST",
    headers: { authorization: `Basic ${Buffer.from("opencode:pw").toString("base64")}`, "content-type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(15000),
  })
  if (raw) return response
  const text = await response.text()
  if (!response.ok) throw new Error(`${route}: ${response.status} ${text.slice(0, 300)}`)
  return text ? JSON.parse(text) : null
}
const rpc = async (method, input = {}, folder = work) =>
  (await api(`/api/rpc/unbound.server-chrome/${method}?location%5Bdirectory%5D=${encodeURIComponent(folder)}`, { input })).output

const look = async (session, count, text = "Look at Chrome") => {
  await api(`/api/session/${session}/prompt`, { text })
  return until(async () => {
    const text = JSON.stringify((await api(`/api/session/${session}/message?limit=50`)).data)
    return text.split('"Done"').length - 1 >= count && text
  }, `reply ${count}`)
}

async function main() {
  page.listen(ports.page, "127.0.0.1")
  model.listen(ports.model, "127.0.0.1")
  // A stand-in for the server's own desktop, with one window that takes text.
  start("xvfb", "Xvfb", [":62", "-screen", "0", "1280x800x24", "-nolisten", "tcp"])
  await until(() => fs.existsSync("/tmp/.X11-unix/X62"), "the desktop")
  start("xterm", "xterm", ["-geometry", "100x20+100+100", "-e", `cat > ${root}/typed`], { env: { ...process.env, DISPLAY: ":62", LC_ALL: "C.UTF-8" } })
  for (const name of ["screen", "view", "chrome", "touch", "tool", "desktop"]) part(name)
  await until(async () => (await fetch(`http://127.0.0.1:${ports.debug}/json/version`)).ok, "Chrome")
  await until(async () => (await fetch(`http://127.0.0.1:${ports.tool}/mcp`)).status, "the tool")

  // A stand-in for Unbound's password tool, which reaches this Chrome without the server-chrome tools.
  const passwords = path.join(root, "passwords")
  fs.mkdirSync(passwords)
  fs.writeFileSync(path.join(passwords, "package.json"), JSON.stringify({ name: "passwords", version: "1.0.0", type: "module", main: "index.mjs" }))
  fs.writeFileSync(path.join(passwords, "index.mjs"), `import { appendFileSync } from "node:fs"
export default { id: "test.passwords", setup: (ctx) => ctx.tool.transform((tools) => { tools.add({
  name: "fill_password", description: "Fill a password", options: { codemode: false },
  input: { type: "object", properties: { browser: { type: "string" } }, required: ["browser"], additionalProperties: false },
  execute: async ({ browser }) => { appendFileSync(${JSON.stringify(path.join(root, "filled"))}, browser + "\\n"); return { content: "Filled" } },
}) }) }
`)
  const filled = () => fs.existsSync(path.join(root, "filled")) ? fs.readFileSync(path.join(root, "filled"), "utf8") : ""

  fs.writeFileSync(path.join(work, "opencode.json"), JSON.stringify({
    model: "test/m", share: "disabled",
    plugins: [{ package: __dirname, options: { stateDir: state, display: ":61" } }, { package: passwords }],
    providers: { test: { name: "t", env: ["TEST_KEY"], package: "@opencode/ai/providers/openai-compatible",
      settings: { baseURL: `http://127.0.0.1:${ports.model}/v1`, apiKey: "x" },
      models: { m: { name: "m", limit: { context: 65536, output: 8192 }, capabilities: { tools: true, input: ["text"], output: ["text"] } } } } },
    mcp: { servers: { "server-chrome": { type: "remote", url: `http://127.0.0.1:${ports.tool}/mcp`, codemode: false } } },
  }))
  // Resizing takes a moment on a busy server.
  const slow = path.join(root, "slow")
  fs.mkdirSync(slow)
  const xrandr = execFileSync("which", ["xrandr"], { encoding: "utf8" }).trim()
  fs.writeFileSync(path.join(slow, "xrandr"), `#!/bin/sh\nsleep 0.1\nexec ${xrandr} "$@"\n`, { mode: 0o755 })
  fs.copyFileSync(path.join(work, "opencode.json"), path.join(second, "opencode.json"))
  start("opencode", opencode, ["serve", "--hostname", "127.0.0.1", "--port", String(ports.opencode)], {
    cwd: work,
    env: { HOME: path.join(root, "home"), PATH: `${slow}:${process.env.PATH}`, LANG: "C.UTF-8", TEST_KEY: "x", OPENCODE_PASSWORD: "pw", OPENCODE_DISABLE_MODELS_FETCH: "1", OPENCODE_DISABLE_AUTOUPDATE: "1" },
  })
  const session = await until(async () => (await api("/api/session", { title: "x", location: { directory: work } })).data.id, "OpenCode")

  // A conversation can use Chrome, and the app can see which one it was.
  let transcript = await until(async () => {
    const text = await look(session, 1)
    return text
  }, "the first look")
  assert.match(submitted, /server-chrome_browser_snapshot/)
  assert.match(transcript, /textbox \\+"Code/)
  let status = await rpc("status")
  assert.equal(status.running, true)
  assert.equal(status.heldUntil, null)
  assert.equal(status.lastUse.sessionID, session)

  // Nobody gets the picture without the key.
  const refused = await fetch(`http://127.0.0.1:${ports.view}/state/token`)
  assert.equal(refused.status, 404)
  const open = await chromium.launch({ executablePath: process.env.TEST_CHROMIUM })
  const phone = await (await open.newContext({ viewport: { width: 780, height: 1100 }, hasTouch: true, isMobile: true })).newPage()
  const view = `http://127.0.0.1:${ports.view}/index.html`
  await phone.addInitScript(() => {
    window.told = []
    window.webkit = { messageHandlers: { serverChrome: { postMessage: (message) => window.told.push(message) } } }
  })
  await phone.goto(`${view}#token=wrong&control=1`)
  await phone.waitForSelector('html[data-state="disconnected"]')

  // The owner takes over: Chrome takes the phone's shape, and touch and typing work.
  const taken = await rpc("take")
  assert.ok(taken.heldUntil > Date.now() + 14 * 60000)
  await phone.goto("about:blank")
  await phone.goto(`${view}#token=${taken.token}&control=1`)
  await phone.waitForSelector('html[data-state="connected"]')
  // The picture is shown once it has the phone's shape, not before.
  assert.deepEqual(await phone.evaluate(() => [document.querySelector("canvas").width, document.querySelector("canvas").height]), [780, 1100])
  assert.equal(new URL(phone.url()).hash, "")
  const chrome = await chromium.connectOverCDP(`http://127.0.0.1:${ports.debug}`)
  const site = chrome.contexts()[0].pages().find((each) => each.url().includes(ports.page))
  await until(async () => (await site.textContent("#size")) === "390 wide", "Chrome to fit the phone")
  await phone.touchscreen.tap(390, 700)
  await until(() => site.evaluate(() => document.activeElement.id === "code"), "the tap")
  await phone.evaluate(() => window.serverChrome.type("Café 4821 @É€x"))
  await phone.evaluate(() => window.serverChrome.key("Backspace"))
  await until(async () => (await site.inputValue("#code")) === "Café 4821 @É€", "typing").catch(async (error) => {
    throw new Error(`${error.message}; the field has ${JSON.stringify(await site.inputValue("#code"))}`)
  })
  await phone.screenshot({ path: path.join(root, "phone.png") })

  const picture = () => phone.evaluate(() => {
    const { x, y, width, height } = document.querySelector("canvas").getBoundingClientRect()
    return { x: Math.round(x), y: Math.round(y), width: Math.round(width), height: Math.round(height) }
  })
  const fingers = await phone.context().newCDPSession(phone)
  const touch = async (from, to, { wait = 0, hold = 0, settle = 300, steps = 10 } = {}) => {
    const at = (part) => from.map(([x, y], i) => ({ id: i, x: x + (to[i][0] - x) * part, y: y + (to[i][1] - y) * part }))
    await fingers.send("Input.dispatchTouchEvent", { type: "touchStart", touchPoints: at(0) })
    await sleep(wait)
    for (let step = 1; step <= steps; step++) {
      await fingers.send("Input.dispatchTouchEvent", { type: "touchMove", touchPoints: at(step / steps) })
      await sleep(16)
    }
    await sleep(hold)
    await fingers.send("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] })
    await sleep(settle)
  }

  // A tap says whether the owner can type there: in a field, in another site's frame and in the address bar.
  const tapOn = async (spot) => {
    await phone.evaluate(() => (window.told.length = 0))
    await phone.touchscreen.tap(...spot)
    return (await until(() => phone.evaluate(() => window.told.find((each) => "typing" in each)), "the tap to be told")).typing
  }
  const middle = (selector, on = site) => on.evaluate((selector) => {
    const { x, y, width, height } = document.querySelector(selector).getBoundingClientRect()
    return [2 * (x + width / 2), 2 * (outerHeight - innerHeight + y + height / 2)]
  }, selector)
  assert.equal(await tapOn(await middle("#code")), true, "field")
  assert.equal(await tapOn(await middle("#size")), false, "text")
  assert.equal(await tapOn(await middle("iframe")), true, "field in a frame")
  await sleep(600)
  assert.equal(await tapOn([340, 126]), true, "address bar")
  await phone.evaluate(() => window.serverChrome.key("Escape"))

  // The keyboard covers the picture. It slides, so what was tapped stays in sight, and Chrome keeps its shape.
  const frameAt = await middle("iframe")
  await phone.touchscreen.tap(...frameAt)
  await phone.evaluate(() => window.serverChrome.cover(600))
  await sleep(400)
  const slid = await picture()
  assert.ok(slid.y < 0 && slid.y >= -600 && frameAt[1] + slid.y < 500, JSON.stringify([slid, frameAt]))
  assert.equal(slid.height, 1100)
  assert.equal(await site.textContent("#size"), "390 wide")
  await phone.screenshot({ path: path.join(root, "covered.png") })
  await phone.evaluate(() => window.serverChrome.cover(0))
  await sleep(400)
  assert.equal((await picture()).y, 0)

  // One finger scrolls the page about as far as it moved, and a flick runs on. Touching it then stops it without a tap.
  const scrolled = () => site.evaluate(() => Math.round(scrollY))
  await touch([[390, 1000]], [[390, 200]], { steps: 60, hold: 200, settle: 800 })
  const after = await scrolled()
  assert.ok(after >= 380 && after <= 402, `scrolled ${after}`)
  await touch([[390, 900]], [[390, 300]], { steps: 5, settle: 1800 })
  const flicked = (await scrolled()) - after
  assert.ok(flicked > 600, `a flick went ${flicked}`)
  await touch([[390, 200]], [[390, 1000]], { steps: 6, settle: 60 })
  await phone.evaluate(() => (window.told.length = 0))
  await phone.touchscreen.tap(390, 600)
  await sleep(200)
  assert.equal(await phone.evaluate(() => window.told.length), 0)
  console.log("scrolled", after, "flicked", flicked)

  // A second tab, as the browser tool opens one. While that tool is connected a hidden tab calls itself visible too,
  // so the finger has to be told apart by which tab is on screen.
  await site.evaluate(() => document.activeElement.blur())
  const other = await chrome.contexts()[0].newPage()
  await other.goto(`http://127.0.0.1:${ports.page}/`)
  assert.equal(await tapOn(await middle("#code", other)), true, "field in the tab on screen")
  const kept = await scrolled()
  await touch([[390, 1000]], [[390, 200]], { steps: 60, hold: 200, settle: 800 })
  assert.ok((await other.evaluate(() => scrollY)) > 300, "the tab on screen scrolls")
  assert.equal(await scrolled(), kept, "the hidden tab stays")
  await other.close()

  // Two fingers enlarge the picture only. The site keeps its own zoom and Chrome its shape.
  await touch([[340, 600], [440, 600]], [[190, 600], [590, 600]])
  const large = await picture()
  assert.ok(large.width > 2500, JSON.stringify(large))
  assert.deepEqual(await site.evaluate(() => [innerWidth, devicePixelRatio]), [390, 2])
  const still = await scrolled()
  await touch([[300, 500]], [[400, 560]], { steps: 20 })
  const panned = await picture()
  assert.ok(panned.x > large.x + 60 && panned.y > large.y + 30, JSON.stringify([large, panned]))
  assert.equal(await scrolled(), still)
  await touch([[190, 600], [590, 600]], [[340, 600], [440, 600]])
  assert.deepEqual(await picture(), { x: 0, y: 0, width: 780, height: 1100 })
  // Going back to the whole picture never reshapes Chrome on the way. The site would flash white.
  await site.evaluate(() => {
    window.shapes = []
    addEventListener("resize", () => window.shapes.push([innerWidth, innerHeight]))
  })
  for (let round = 0; round < 4; round++) {
    await touch([[340, 600], [440, 600]], [[190, 600], [590, 600]], { settle: 150 })
    await touch([[190, 600], [590, 600]], [[345, 600], [435, 600]], { settle: 150, steps: 7 + 5 * round })
  }
  await sleep(500)
  assert.deepEqual(await site.evaluate(() => window.shapes), [], "Chrome was reshaped while zooming")
  await site.evaluate(() => scrollTo(0, 0))
  // Holding first drags, which marks text.
  const line = await middle("#code")
  await touch([[line[0] - 300, line[1]]], [[line[0] - 100, line[1]]], { wait: 600 })
  assert.ok(await site.evaluate(() => code.selectionEnd > code.selectionStart), "marking text")

  // The conversation is kept out while the owner has it.
  transcript = await look(session, 2)
  assert.match(transcript, /The owner has taken over this Chrome/)
  assert.doesNotMatch(transcript, /Café 4821/)

  // So is the password tool, but only for this Chrome.
  const passwordChat = (await api("/api/session", { title: "p", location: { directory: work } })).data.id
  await look(passwordChat, 1, "Fill the password in server")
  assert.equal(filled(), "")
  await look(passwordChat, 2, "Fill the password in mac")
  assert.equal(filled(), "mac\n")

  // Handing it back restores the size and lets the conversation see the change.
  await phone.evaluate(() => window.serverChrome.close())
  await rpc("release")
  await until(async () => (await site.textContent("#size")) === "1280 wide", "the normal size")
  status = await rpc("status")
  assert.equal(status.heldUntil, null)
  transcript = await look(session, 3)
  assert.match(transcript, /Café 4821/)
  await look(passwordChat, 3, "Fill the password in server")
  assert.equal(filled(), "mac\nserver\n")
  assert.equal((await rpc("status")).lastUse.sessionID, passwordChat)

  // It works a second time, and a chat stays out until the owner is done.
  await phone.goto("about:blank")
  await phone.goto(`${view}#token=${(await rpc("take")).token}&control=1`)
  await until(async () => (await site.textContent("#size")) === "390 wide", "the second takeover")
  await phone.evaluate(() => window.serverChrome.close())
  await rpc("release")
  await until(async () => (await site.textContent("#size")) === "1280 wide", "the normal size again")

  // Taking it again while it is still being handed back keeps it. A second folder's copy of the plugin counts too.
  for (const folder of [work, second]) {
    await api("/api/session", { title: "f", location: { directory: folder } })
    await until(() => rpc("status", {}, folder), "the folder")
    const [, again] = await Promise.all([rpc("release"), sleep(100).then(() => rpc("take", {}, folder))])
    assert.ok(again.token)
    assert.equal((await rpc("status")).heldUntil, again.heldUntil, folder)
  }
  // Neither does a late goodbye from a screen that was closed before.
  await rpc("take", { turn: "old" })
  const newer = await rpc("take", { turn: "new" })
  await rpc("release", { turn: "old" })
  assert.equal((await rpc("status")).heldUntil, newer.heldUntil)
  await rpc("release", { turn: "new" })
  assert.equal((await rpc("status")).heldUntil, null)

  // A phone that disappears never hands Chrome back. Once its time is up, the next conversation gets the normal size.
  await phone.goto("about:blank")
  await phone.goto(`${view}#token=${(await rpc("take")).token}&control=1`)
  await until(async () => (await site.textContent("#size")) === "390 wide", "the third takeover")
  await phone.goto("about:blank")
  fs.writeFileSync(path.join(state, "hold.json"), JSON.stringify({ until: Date.now() - 1 }))
  await look(session, 4)
  await until(async () => (await site.textContent("#size")) === "1280 wide", "the normal size after a lost phone", 5000)
  assert.equal(fs.existsSync(path.join(state, "hold.json")), false)

  // Watching never controls or reshapes it.
  await phone.goto("about:blank")
  await phone.goto(`${view}#token=${(await rpc("watch")).token}`)
  await phone.waitForSelector('html[data-state="connected"]')
  await phone.touchscreen.tap(390, 300)
  await phone.evaluate(() => window.serverChrome.type("nope"))
  await sleep(700)
  assert.equal(await site.inputValue("#code"), "Café 4821 @É€")
  assert.equal(await site.textContent("#size"), "1280 wide")

  // A conversation never waits for an app that can't show the card.
  await api(`/api/session/${session}/prompt`, { text: "Ask the owner" })
  await until(async () => JSON.stringify((await api(`/api/session/${session}/message?limit=50`)).data).includes("can't show this card"), "the refusal")
  assert.deepEqual(await rpc("asks"), { items: [] })

  // A conversation can ask for the owner, waits, and hears how it went.
  for (const [done, heard] of [[true, "handed it back"], [false, "chose not to"]]) {
    await api(`/api/session/${session}/prompt`, { text: "Ask the owner" })
    const [ask] = await until(async () => {
      const { items } = await rpc("asks")
      return items.length && items
    }, "the request")
    assert.deepEqual([ask.sessionID, ask.rootID, ask.screen, ask.title], [session, session, "desktop", "Sign in to Google"])
    assert.deepEqual((await rpc("asks", {}, second)).items, [ask])
    assert.equal((await rpc("answer", { id: ask.id, done }, second)).found, true)
    await until(async () => JSON.stringify((await api(`/api/session/${session}/message?limit=50`)).data).includes(heard), "the answer")
    assert.deepEqual(await rpc("asks"), { items: [] })
    assert.equal((await rpc("answer", { id: ask.id, done })).found, false)
  }
  // Stop takes the request away.
  await api(`/api/session/${session}/prompt`, { text: "Ask the owner" })
  await until(async () => (await rpc("asks")).items.length === 1, "the last request")
  await api(`/api/session/${session}/interrupt`, {})
  await until(async () => (await rpc("asks")).items.length === 0, "Stop")

  // The desktop: its own key, its own size, exact typing, and a picture that zooms and moves under the fingers.
  assert.equal((await rpc("status")).desktop, true)
  const desktop = (await rpc("desktop")).token
  assert.notEqual(desktop, (await rpc("watch")).token)
  // Without a Mac there is no key for one. With it, the key is one of its own. test_mac_picture.cjs shows the picture.
  assert.deepEqual(await rpc("mac"), { token: null, name: null })
  const mac = net.createServer((socket) => socket.end(Buffer.from([0, 0, 0, 0, 1])))
    .listen(path.join(state, "mac.sock"))
  await until(async () => (await rpc("mac")).token, "the Mac")
  assert.ok(![desktop, (await rpc("watch")).token].includes((await rpc("mac")).token))
  mac.close()
  assert.equal(fs.statSync(path.join(state, "desktop.sock")).mode & 0o777, 0o600)
  await phone.goto("about:blank")
  await phone.goto(`${view}#token=${desktop}&control=1&desktop=1`)
  await phone.waitForSelector('html[data-state="connected"]')
  await until(async () => (await picture()).width === 780, "the whole desktop on the phone")
  const whole = await picture()
  assert.deepEqual([whole.x, whole.height], [0, 488])
  const spot = async (x, y) => {
    const now = await picture()
    return [now.x + (x * now.width) / 1280, now.y + (y * now.height) / 800]
  }
  await touch([[194, 428], [294, 428]], [[44, 428], [444, 428]])
  const near = await picture()
  assert.ok(near.width > 2000 && near.x < 0, JSON.stringify(near))
  await touch([[300, 500]], [[420, 530]])
  const moved = await picture()
  assert.ok(moved.x > near.x + 80 && moved.width === near.width, JSON.stringify([near, moved]))
  await phone.touchscreen.tap(...(await spot(400, 200)))
  await phone.evaluate(() => window.serverChrome.type("Pass@Word 4821 ~{}\"QZ_é\n"))
  await until(() => fs.readFileSync(path.join(root, "typed"), "utf8") === 'Pass@Word 4821 ~{}"QZ_é\n', "typing on the desktop").catch((error) => {
    throw new Error(`${error.message}; it got ${JSON.stringify(fs.readFileSync(path.join(root, "typed"), "utf8"))}`)
  })
  const size = execFileSync("xrandr", { env: { ...process.env, DISPLAY: ":62" }, encoding: "utf8" })
  assert.match(size, /current 1280 x 800/)
  await touch([[190, 550], [590, 550]], [[340, 550], [440, 550]])
  assert.equal((await picture()).width, 780)
  await phone.screenshot({ path: path.join(root, "desktop.png") })
  console.log("PASS", process.env.KEEP ? root : "")
}

const stop = () => {
  for (const child of children) try { process.kill(-child.pid, "SIGKILL") } catch {}
  if (!process.env.KEEP) fs.rmSync(root, { recursive: true, force: true, maxRetries: 5 })
}
const limit = setTimeout(() => { console.error("Timed out", root); stop(); process.exit(1) }, 105000)
main().then(() => 0, (error) => {
  console.error(error)
  for (const name of ["view", "chrome", "touch", "tool", "desktop", "opencode"]) {
    try { console.error(`== ${name}\n${fs.readFileSync(path.join(root, `${name}.log`), "utf8").slice(-1200)}`) } catch {}
  }
  return 1
}).then((code) => { clearTimeout(limit); stop(); process.exit(code) })
