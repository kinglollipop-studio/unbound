// Real Chrome on made-up pages. CHROMIUM names the program; Playwright, if it is installed, stands in for OpenCode Browse.
import assert from "node:assert/strict"
import { spawn } from "node:child_process"
import { existsSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs"
import { createServer } from "node:http"
import { createRequire } from "node:module"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test, { after, before } from "node:test"
import { ownerChrome, serverChrome } from "./browsers.mjs"

const chromium = process.env.CHROMIUM
const browserTest = (name, run) => test(name, { skip: !chromium && "Set CHROMIUM to run Chrome integration tests" }, run)
const value = `Made-Up"Pw' 7731!`
const boxes = "<input id=email value=sam@example.invalid autofocus>"
const pages = {
  // Keeps its own copy from input events, like React does.
  plain: `${boxes}<input id=p type=password value=old><script>p.oninput = (event) => (p.title = event.isTrusted + p.value)</script>`,
  gone: `${boxes}<input id=p type=password style="display:none">`,
  invisible: `${boxes}<div style="visibility:hidden"><input id=p type=password></div>`,
  inert: `${boxes}<div inert><input id=p type=password></div>`,
  // Puts the owner's place back in the email box, as some sign-in pages do.
  jumpy: `${boxes}<input id=p type=password><script>p.onfocus = () => email.focus()</script>`,
  // The box is in a form from the same site, from another site, or two levels down.
  near: `${boxes}<iframe src="/form"></iframe>`,
  far: `${boxes}<iframe src="FAR/form"></iframe>`,
  deep: `${boxes}<iframe src="FAR/middle"></iframe>`,
  middle: `<iframe src="NEAR/form"></iframe>`,
  form: `<input id=p type=password name=pw><input id=code inputmode=numeric><script>
    const tell = () => top.postMessage([p.value, code.value, p.title], "*")
    p.oninput = (event) => (p.title = event.isTrusted, tell()), code.oninput = tell</script>`,
  unseen: `${boxes}<iframe src="FAR/form" style="display:none"></iframe>`,
  covered: `${boxes}<div style="visibility:hidden"><iframe src="FAR/middle"></iframe></div>`,
  both: `${boxes}<iframe src="FAR/form"></iframe><iframe src="NEAR/form"></iframe>`,
  sandboxed: `${boxes}<iframe sandbox="allow-scripts" src="FAR/form"></iframe>`,
  // One box for each character, moving on by itself.
  split: `${boxes}<input id=p type=password><script>for (let i = 1; i <= 6; i++) {
    const box = Object.assign(document.createElement("input"), { id: "d" + i, maxLength: 1 })
    box.oninput = () => (document.getElementById("d" + (i + 1))?.focus(), p.title = [...document.querySelectorAll("input[maxlength]")].map((each) => each.value).join(""))
    document.body.append(box)
  }</script>`,
  late: `${boxes}<input id=p type=password><script>p.onfocus = () => setTimeout(() => email.focus())</script>`,
}
let site, chrome, debugging, origin, owner
before(async () => {
  if (!chromium) return
  const root = mkdtempSync(join(tmpdir(), "typing-"))
  site = createServer((request, response) => response.setHeader("content-type", "text/html").end((pages[request.url.slice(1).split("?")[0]] ?? "")
    .replaceAll("FAR", `http://localhost:${site.address().port}`).replaceAll("NEAR", `http://127.0.0.1:${site.address().port}`)))
  await new Promise((resolve) => site.listen(0, "127.0.0.1", resolve))
  origin = `http://127.0.0.1:${site.address().port}`
  chrome = spawn(chromium, ["--headless", "--no-sandbox", "--remote-debugging-port=0", `--user-data-dir=${root}`, "about:blank"], { stdio: "ignore" })
  let startupError
  chrome.once("error", (error) => { startupError = error })
  const activePort = join(root, "DevToolsActivePort")
  const deadline = Date.now() + 10_000
  while (true) {
    if (startupError) throw startupError
    if (chrome.exitCode !== null || Date.now() >= deadline) throw new Error("CHROMIUM did not open its debugging port")
    if (existsSync(activePort)) {
      const port = Number(readFileSync(activePort, "utf8").split("\n")[0])
      if (Number.isInteger(port) && port > 0 && port <= 65535) {
        debugging = `http://127.0.0.1:${port}`
        break
      }
    }
    await new Promise((resolve) => setTimeout(resolve, 100))
  }
  let playwright
  try { playwright = createRequire(import.meta.url).resolve("playwright") } catch { return }
  const command = join(root, "browse.cjs")
  writeFileSync(command, `#!/usr/bin/env node
    let code = ""
    process.stdin.on("data", (part) => (code += part)).on("end", async () => {
      const browser = await require(${JSON.stringify(playwright)}).chromium.connectOverCDP(${JSON.stringify(debugging)})
      const page = browser.contexts()[0].pages().find((page) => page.url() === process.argv.at(-1))
      page.setDefaultTimeout(3000)
      try { process.stdout.write(await new Function("page", "return (async () => {" + code + "})()")(page)), process.exit(0) } catch { process.exit(1) }
    })`, { mode: 0o755 })
  owner = ownerChrome({ command })
})
after(() => {
  chrome?.kill()
  site?.close()
})

let opened = 0
const open = async (name) => {
  const tab = `${origin}/${name}?${++opened}`
  const { webSocketDebuggerUrl } = await (await fetch(`${debugging}/json/new?${tab}`, { method: "PUT" })).json()
  const read = async (expression) => {
    const socket = new WebSocket(webSocketDebuggerUrl)
    await new Promise((resolve) => (socket.onopen = resolve))
    const reply = new Promise((resolve) => (socket.onmessage = ({ data }) => resolve(JSON.parse(data).result.result.value)))
    socket.send(JSON.stringify({ id: 1, method: "Runtime.evaluate", params: { expression, returnByValue: true } }))
    return reply.finally(() => socket.close())
  }
  while (!(await read("document.readyState === 'complete' && Boolean(window.p)"))) await new Promise((resolve) => setTimeout(resolve, 50))
  return { target: { tab, selectors: ["#p"], kind: "password" }, contents: async () => JSON.parse(await read("JSON.stringify([email.value, p.value, p.title].filter((text, index) => index < 2 || text))")) }
}
const chromes = { "the server's Chrome": () => serverChrome(debugging), "the owner's Chrome": () => owner }

for (const [name, use] of Object.entries(chromes)) {
  browserTest(`${name}: replaces what is in the password box`, async (t) => {
    if (!use()) return t.skip("Playwright isn't installed")
    const { target, contents } = await open("plain")
    assert.equal(await use().inspect(target), origin)
    await use().fill({ ...target, origin, value })
    assert.deepEqual(await contents(), ["sam@example.invalid", value, `true${value}`])
  })
  browserTest(`${name}: types into a tab behind another one`, async (t) => {
    if (!use()) return t.skip("Playwright isn't installed")
    const { target, contents } = await open("plain")
    await open("late")
    await use().fill({ ...target, origin, value })
    assert.equal((await contents())[1], value)
  })
  for (const page of ["gone", "invisible", "inert", "jumpy"]) {
    browserTest(`${name}: never types into another box (${page})`, async (t) => {
      if (!use()) return t.skip("Playwright isn't installed")
      const { target, contents } = await open(page)
      await assert.rejects(use().fill({ ...target, origin, value }))
      assert.deepEqual(await contents(), ["sam@example.invalid", ""])
    })
  }
  browserTest(`${name}: types into the right box when the page moves on right after`, async (t) => {
    if (!use()) return t.skip("Playwright isn't installed")
    const { target, contents } = await open("late")
    await use().fill({ ...target, origin, value })
    assert.deepEqual(await contents(), ["sam@example.invalid", value])
  })
}
// Which of the two ways Chrome runs an embedded form depends on its site, so both are here.
const embedded = async (name) => {
  const tab = `${origin}/${name}?${++opened}`
  const { webSocketDebuggerUrl } = await (await fetch(`${debugging}/json/new?${tab}`, { method: "PUT" })).json()
  const read = async (expression) => {
    const socket = new WebSocket(webSocketDebuggerUrl)
    await new Promise((resolve) => (socket.onopen = resolve))
    const reply = new Promise((resolve) => (socket.onmessage = ({ data }) => resolve(JSON.parse(data).result.result.value)))
    socket.send(JSON.stringify({ id: 1, method: "Runtime.evaluate", params: { expression, returnByValue: true } }))
    return reply.finally(() => socket.close())
  }
  while (!(await read("document.readyState === 'complete' && Boolean(window.email)"))) await new Promise((resolve) => setTimeout(resolve, 50))
  await read("window.told = [], addEventListener('message', ({ data }) => told.push(data)), 1")
  return { target: { tab, selectors: ["#p"], kind: "password" }, contents: async () => JSON.parse(await read("JSON.stringify([email.value, ...told.at(-1) ?? []])")) }
}
for (const [name, use] of Object.entries(chromes)) {
  for (const page of ["near", "far", "deep"]) {
    browserTest(`${name}: fills in an embedded form (${page})`, async (t) => {
      if (!use()) return t.skip("Playwright isn't installed")
      const { target, contents } = await embedded(page)
      const at = page === "far" ? origin.replace("127.0.0.1", "localhost") : origin
      assert.equal(await use().inspect(target), at)
      await assert.rejects(use().fill({ ...target, origin: "https://elsewhere.invalid", value }), /another site/)
      await use().fill({ ...target, origin: at, value })
      await use().fill({ ...target, selectors: ["#code"], kind: "code", origin: at, value: "482913" })
      assert.deepEqual(await contents(), ["sam@example.invalid", value, "482913", "true"])
    })
  }
  for (const [page, problem] of [["unseen", /isn't showing/], ["covered", /isn't showing/], ["both", /More than one embedded form/], ["sandboxed", /Only web pages/]]) {
    browserTest(`${name}: refuses an embedded form (${page})`, async (t) => {
      if (!use()) return t.skip("Playwright isn't installed")
      const { target, contents } = await embedded(page)
      await assert.rejects(use().inspect(target), problem)
      await assert.rejects(use().fill({ ...target, origin, value }))
      assert.deepEqual(await contents(), ["sam@example.invalid"])
    })
  }
  browserTest(`${name}: says which boxes there are`, async (t) => {
    if (!use()) return t.skip("Playwright isn't installed")
    const { target } = await embedded("far")
    await assert.rejects(use().inspect({ ...target, selectors: ["#nothing"] }), /input\[id="p"\] \(http:\/\/localhost:/)
    await assert.rejects(use().inspect({ ...target, selectors: ["#nothing"], kind: "code" }), /input\[id="email"\] \(http:\/\/127.*input\[id="code"\] \(http:\/\/localhost:/)
  })
}
for (const [name, use] of Object.entries(chromes)) {
  browserTest(`${name}: a code goes into one box for each character`, async (t) => {
    if (!use()) return t.skip("Playwright isn't installed")
    const { target, contents } = await open("split")
    const each = { ...target, kind: "code", selectors: [1, 2, 3, 4, 5, 6].map((number) => `#d${number}`) }
    await assert.rejects(async () => use().fill({ ...each, origin, value: "4829" }), /one character for each/)
    await assert.rejects(use().fill({ ...each, selectors: ["#d1"], origin, value: "482913" }), /longer than that box/)
    await use().fill({ ...each, origin, value: "482 913" })
    assert.deepEqual(await contents(), ["sam@example.invalid", "", "482913"])
  })
}
browserTest("a hidden box is refused before anyone is asked", async () => {
  for (const page of ["gone", "invisible"]) {
    const { target } = await open(page)
    await assert.rejects(serverChrome(debugging).inspect(target), /isn't showing/)
  }
})
