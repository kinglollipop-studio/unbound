// Real Chrome on made-up pages. CHROMIUM names the program; Playwright, if it is installed, stands in for OpenCode Browse.
import assert from "node:assert/strict"
import { spawn } from "node:child_process"
import { existsSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs"
import { createServer } from "node:http"
import { createRequire } from "node:module"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test, { after, afterEach, before } from "node:test"
import { ownerChrome, PageError, serverChrome } from "./browsers.mjs"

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
  routeOnFocus: `${boxes}<input id=p type=password value=old><script>p.onfocus = () => history.pushState({}, "", "/another-app")</script>`,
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
  inline: `${boxes}<iframe src="FAR/form" srcdoc="FORM"></iframe>`,
  blank: `${boxes}<iframe></iframe><script>
    const doc = document.querySelector("iframe").contentDocument
    doc.body.innerHTML = FORM_SCRIPT
    const original = doc.querySelector("script")
    const script = doc.createElement("script")
    script.textContent = original.textContent
    original.replaceWith(script)
  </script>`,
  sandboxedInline: `${boxes}<iframe sandbox="allow-scripts" srcdoc="FORM"></iframe>`,
  deepInline: `${boxes}<iframe src="FAR/inline"></iframe>`,
  inlineSiblings: `${boxes}<iframe name="first" srcdoc="FORM"></iframe><iframe name="second" srcdoc="FORM_OTHER"></iframe>`,
  changing: `${boxes}<input id=p type=password><script>
    if (sessionStorage.swapped) p.remove()
  </script>`,
  // One box for each character, moving on by itself.
  split: `${boxes}<input id=p type=password><script>for (let i = 1; i <= 6; i++) {
    const box = Object.assign(document.createElement("input"), { id: "d" + i, maxLength: 1 })
    box.oninput = () => (document.getElementById("d" + (i + 1))?.focus(), p.title = [...document.querySelectorAll("input[maxlength]")].map((each) => each.value).join(""))
    document.body.append(box)
  }</script>`,
  late: `${boxes}<input id=p type=password><script>p.onfocus = () => setTimeout(() => email.focus())</script>`,
}
let site, chrome, debugging, origin, owner, reloadBeforeEntry
const tabs = new Set()
before(async () => {
  if (!chromium) return
  const root = mkdtempSync(join(tmpdir(), "typing-"))
  site = createServer((request, response) => response.setHeader("content-type", "text/html").end((pages[request.url.slice(1).split("?")[0]] ?? "")
    .replaceAll("FAR", `http://localhost:${site.address().port}`).replaceAll("NEAR", `http://127.0.0.1:${site.address().port}`)
    .replaceAll("FORM_SCRIPT", JSON.stringify(pages.form).replaceAll("<", "\\u003c"))
    .replaceAll("FORM_OTHER", pages.form.replace('id=p ', 'id=other ').replaceAll('"', "&quot;"))
    .replaceAll("FORM", pages.form.replaceAll('"', "&quot;"))))
  await new Promise((resolve) => site.listen(0, "127.0.0.1", resolve))
  origin = `http://127.0.0.1:${site.address().port}`
  chrome = spawn(chromium, ["--headless", "--no-sandbox", "--disable-popup-blocking", "--remote-debugging-port=0", `--user-data-dir=${root}`, "about:blank"], { stdio: "ignore" })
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
      const browse = { eval: async ({ frame, expression, arg, world }) => {
        if (world !== "isolated") throw new Error("Expected an isolated world")
        if (arg.expectedDocument && process.env.UNBOUND_SECRET_TEST_RELOAD) await page.reload()
        let target = page.mainFrame()
        for (const selector of frame?.split(" >> internal:control=enter-frame >> ") ?? []) {
          target = await (await target.locator(selector).elementHandle()).contentFrame()
        }
        // Playwright can only open an independent CDP session for a cross-process frame. For an
        // in-process frame, look in the nearest ancestor session's tree instead.
        let context = target, session
        while (!session) {
          try { session = await page.context().newCDPSession(context) }
          catch { context = context.parentFrame(); if (!context) throw new Error("No CDP session") }
        }
        try {
          const { frameTree } = await session.send("Page.getFrameTree")
          const byFrame = (tree) => tree.frame.url === target.url() && (!target.name() || tree.frame.name === target.name())
            ? tree.frame : tree.childFrames?.map(byFrame).find(Boolean)
          const { executionContextId } = await session.send("Page.createIsolatedWorld", {
            frameId: (context === target ? frameTree.frame : byFrame(frameTree)).id, worldName: "browse-fixture",
          })
          const { result, exceptionDetails } = await session.send("Runtime.evaluate", {
            expression: "(" + expression + ")(undefined," + JSON.stringify(arg) + ")", contextId: executionContextId, returnByValue: true,
          })
          if (exceptionDetails) throw new Error("Evaluation failed")
          // The relay's browse.execute environment unwraps the eval response before returning it to the script.
          return result.value
        } finally { await session.detach() }
      } }
      try { process.stdout.write(await new Function("page", "browse", "return (async () => {" + code + "})()")(page, browse)), process.exit(0) } catch { process.exit(1) }
    })`, { mode: 0o755 })
  owner = ownerChrome({ command })
  reloadBeforeEntry = ownerChrome({ command, environment: { UNBOUND_SECRET_TEST_RELOAD: "1" } })
})
after(() => {
  chrome?.kill()
  site?.close()
})
afterEach(async () => {
  if (!debugging) return
  const opened = [...tabs]
  tabs.clear()
  await Promise.all(opened.map((id) => fetch(`${debugging}/json/close/${id}`)))
})

const openTab = async (tab) => {
  const { id, webSocketDebuggerUrl } = await (await fetch(`${debugging}/json/new?${tab}`, { method: "PUT" })).json()
  tabs.add(id)
  return webSocketDebuggerUrl
}

let opened = 0
const open = async (name) => {
  const tab = `${origin}/${name}?${++opened}`
  const webSocketDebuggerUrl = await openTab(tab)
  const read = async (expression) => {
    const socket = new WebSocket(webSocketDebuggerUrl)
    await new Promise((resolve) => (socket.onopen = resolve))
    const reply = new Promise((resolve) => (socket.onmessage = ({ data }) => resolve(JSON.parse(data).result.result.value)))
    socket.send(JSON.stringify({ id: 1, method: "Runtime.evaluate", params: { expression, returnByValue: true } }))
    return reply.finally(() => socket.close())
  }
  while (!(await read("document.readyState === 'complete' && Boolean(window.p)"))) await new Promise((resolve) => setTimeout(resolve, 50))
  return { target: { tab, selectors: ["#p"], kind: "password" }, read, contents: async () => JSON.parse(await read("JSON.stringify([email.value, p.value, p.title].filter((text, index) => index < 2 || text))")) }
}
const chromes = { "the server's Chrome": () => serverChrome(debugging), "the owner's Chrome": () => owner }
const pageChanged = (error) => error instanceof PageError && error.name === "PageChangedError" &&
  error.message === "The page changed. Inspect it and call again."
const until = async (check) => {
  const deadline = Date.now() + 3000
  do {
    if (await check()) return
    await new Promise((resolve) => setTimeout(resolve, 50))
  } while (Date.now() < deadline)
  assert.fail("Chrome didn't reach the expected page state")
}
const reload = async (read) => {
  const before = await read("performance.timeOrigin")
  await read("setTimeout(() => location.reload(), 0), true")
  await until(() => read(`document.readyState === "complete" && performance.timeOrigin !== ${before}`))
}

browserTest("the server's Chrome: reports when the checked tab navigated to a different address", async () => {
  const browser = serverChrome(debugging)
  const { target, read } = await open("plain")
  const destination = await browser.inspect(target)
  await read("history.pushState({}, '', '/another-address'), true")
  await assert.rejects(browser.fill({ ...target, destination, value }), pageChanged)
})

browserTest("the owner's Chrome: a reload between inspection and atomic entry reports a stale document", async (t) => {
  if (!reloadBeforeEntry) return t.skip("Playwright isn't installed")
  const { target, contents } = await open("plain")
  const destination = await owner.inspect(target)
  await assert.rejects(reloadBeforeEntry.fill({ ...target, destination, value }), pageChanged)
  assert.equal((await contents())[1], "old")
})

for (const [name, use] of Object.entries(chromes)) {
  browserTest(`${name}: code stays out when a checked verifier switches apps on focus`, async (t) => {
    const browser = use()
    if (!browser) return t.skip("Playwright isn't installed")
    const { target, contents } = await open("routeOnFocus")
    const input = { ...target, kind: "code" }
    const destination = await browser.inspect(input)
    assert.equal(destination.pathname, "/routeOnFocus")
    await assert.rejects(browser.fill({ ...input, destination, pathname: destination.pathname, value }), pageChanged)
    assert.equal((await contents())[1], "old")
  })

  browserTest(`${name}: refuses top-level about:blank even when it inherits its opener's web origin`, async (t) => {
    const browser = use()
    if (!browser) return t.skip("Playwright isn't installed")
    const { read } = await open("plain")
    const tab = `about:blank#fixture-${opened}`
    const popupOrigin = await read(`(() => {
      const popup = window.open(${JSON.stringify(tab)})
      popup.document.body.innerHTML = '<input id="p" type="password">'
      return popup.origin
    })()`)
    assert.equal(popupOrigin, origin)
    const popup = (await (await fetch(`${debugging}/json`)).json()).find((page) => page.url === tab)
    assert.ok(popup)
    tabs.add(popup.id)
    await assert.rejects(browser.inspect({ tab, selectors: ["#p"], kind: "password" }), /Only web pages/)
  })

  browserTest(`${name}: refuses a new document at the same URL`, async (t) => {
    const browser = use()
    if (!browser) return t.skip("Playwright isn't installed")
    const { target, contents, read } = await open("plain")
    const destination = await browser.inspect(target)
    await reload(read)
    await assert.rejects(browser.fill({ ...target, destination, value }), pageChanged)
    assert.equal((await contents())[1], "old")
  })

  browserTest(`${name}: reports a stale document even if the selector is gone after reload`, async (t) => {
    const browser = use()
    if (!browser) return t.skip("Playwright isn't installed")
    const { target, read } = await open("changing")
    const destination = await browser.inspect(target)
    await read("sessionStorage.swapped = true")
    await reload(read)
    await assert.rejects(browser.inspect({ ...target, destination }), pageChanged)
    await assert.rejects(browser.fill({ ...target, destination, value }), pageChanged)
  })

  browserTest(`${name}: leaves a missing or hidden box in the same document retryable`, async (t) => {
    const browser = use()
    if (!browser) return t.skip("Playwright isn't installed")
    const { target, read, contents } = await open("plain")
    const destination = await browser.inspect(target)
    await read("p.style.display = 'none'")
    await assert.rejects(browser.fill({ ...target, destination, value }), { name: "PageError", message: /isn't showing/ })
    await read("p.style.display = ''; p.id = 'other'")
    await assert.rejects(browser.fill({ ...target, destination, value }), { name: "PageError", message: /wasn't found/ })
    await read("other.id = 'p'")
    await browser.fill({ ...target, destination, value })
    assert.equal((await contents())[1], value)
  })
}

for (const [name, use] of Object.entries(chromes)) {
  browserTest(`${name}: replaces what is in the password box`, async (t) => {
    if (!use()) return t.skip("Playwright isn't installed")
    const { target, contents } = await open("plain")
    const destination = await use().inspect(target)
    assert.equal(destination.origin, origin)
    await use().fill({ ...target, destination, value })
    assert.deepEqual(await contents(), ["sam@example.invalid", value, `true${value}`])
  })
  browserTest(`${name}: types into a tab behind another one`, async (t) => {
    if (!use()) return t.skip("Playwright isn't installed")
    const { target, contents } = await open("plain")
    await open("late")
    await use().fill({ ...target, destination: await use().inspect(target), value })
    assert.equal((await contents())[1], value)
  })
  for (const page of ["gone", "invisible", "inert", "jumpy"]) {
    browserTest(`${name}: never types into another box (${page})`, async (t) => {
      if (!use()) return t.skip("Playwright isn't installed")
      const { target, contents } = await open(page)
      await assert.rejects(async () => use().fill({ ...target, destination: await use().inspect(target), value }))
      assert.deepEqual(await contents(), ["sam@example.invalid", ""])
    })
  }
  browserTest(`${name}: types into the right box when the page moves on right after`, async (t) => {
    if (!use()) return t.skip("Playwright isn't installed")
    const { target, contents } = await open("late")
    await use().fill({ ...target, destination: await use().inspect(target), value })
    assert.deepEqual(await contents(), ["sam@example.invalid", value])
  })
}
// Which of the two ways Chrome runs an embedded form depends on its site, so both are here.
const embedded = async (name) => {
  const tab = `${origin}/${name}?${++opened}`
  const webSocketDebuggerUrl = await openTab(tab)
  const read = async (expression) => {
    const socket = new WebSocket(webSocketDebuggerUrl)
    await new Promise((resolve) => (socket.onopen = resolve))
    const reply = new Promise((resolve) => (socket.onmessage = ({ data }) => resolve(JSON.parse(data).result.result.value)))
    socket.send(JSON.stringify({ id: 1, method: "Runtime.evaluate", params: { expression, returnByValue: true } }))
    return reply.finally(() => socket.close())
  }
  while (!(await read("document.readyState === 'complete' && Boolean(window.email)"))) await new Promise((resolve) => setTimeout(resolve, 50))
  await read("window.told = [], addEventListener('message', ({ data }) => told.push(data)), 1")
  return { target: { tab, selectors: ["#p"], kind: "password" }, read, contents: async () => JSON.parse(await read("JSON.stringify([email.value, ...told.at(-1) ?? []])")) }
}
for (const [name, use] of Object.entries(chromes)) {
  browserTest(`${name}: refuses an iframe replaced at the same origin and position`, async (t) => {
    const browser = use()
    if (!browser) return t.skip("Playwright isn't installed")
    const { target, read, contents } = await embedded("near")
    const destination = await browser.inspect(target)
    await read(`(() => {
      const before = document.querySelector("iframe")
      const after = before.cloneNode()
      after.onload = () => { after.id = "ready" }
      before.replaceWith(after)
      return true
    })()`)
    await until(() => read('Boolean(document.querySelector("iframe#ready"))'))
    await assert.rejects(browser.fill({ ...target, destination, value }), pageChanged)
    assert.deepEqual(await contents(), ["sam@example.invalid"])
  })

  browserTest(`${name}: reports a stale embedded destination even if the selector is gone`, async (t) => {
    const browser = use()
    if (!browser) return t.skip("Playwright isn't installed")
    const { target, read, contents } = await embedded("near")
    const destination = await browser.inspect(target)
    await read('document.querySelector("iframe").remove(), true')
    await assert.rejects(browser.fill({ ...target, destination, value }), pageChanged)
    assert.deepEqual(await contents(), ["sam@example.invalid"])
  })

  browserTest(`${name}: never transfers an inline selection to a same-origin sibling`, async (t) => {
    const browser = use()
    if (!browser) return t.skip("Playwright isn't installed")
    const { target, read } = await embedded("inlineSiblings")
    // The forms share URL and origin; even the position will match after removal.
    const destination = await browser.inspect(target)
    await read(`(() => {
      document.querySelector("[name=first]").remove()
      document.querySelector("[name=second]").contentDocument.getElementById("other").id = "p"
      return true
    })()`)
    await assert.rejects(browser.fill({ ...target, destination, value }), pageChanged)
    assert.equal(await read('document.querySelector("iframe").contentDocument.getElementById("p").value'), "")
  })

  browserTest(`${name}: leaves a missing box in the same embedded document retryable`, async (t) => {
    const browser = use()
    if (!browser) return t.skip("Playwright isn't installed")
    const { target, read } = await embedded("near")
    const destination = await browser.inspect(target)
    await read('document.querySelector("iframe").contentDocument.getElementById("p").remove(), true')
    await assert.rejects(browser.fill({ ...target, destination, value }), { name: "PageError", message: /wasn't found/ })
  })

  for (const page of ["near", "far", "deep", "inline", "blank", "deepInline"]) {
    browserTest(`${name}: fills in an embedded form (${page})`, async (t) => {
      if (!use()) return t.skip("Playwright isn't installed")
      const { target, contents, read } = await embedded(page)
      const at = ["far", "deepInline"].includes(page) ? origin.replace("127.0.0.1", "localhost") : origin
      const destination = await use().inspect(target)
      assert.equal(destination.origin, at)
      assert.equal(destination.topOrigin, origin)
      await assert.rejects(use().fill({ ...target, destination: { ...destination, origin: "https://elsewhere.invalid" }, value }), pageChanged)
      await use().fill({ ...target, destination, value })
      await use().fill({ ...target, selectors: ["#code"], kind: "code", destination, value: "482913" })
      await until(() => read('told.at(-1)?.[1] === "482913"'))
      assert.deepEqual(await contents(), ["sam@example.invalid", value, "482913", "true"])
    })
  }
  for (const [page, problem] of [["unseen", /isn't showing/], ["covered", /isn't showing/], ["both", /More than one embedded form/], ["sandboxed", /Only web pages/], ["sandboxedInline", /Only web pages/]]) {
    browserTest(`${name}: refuses an embedded form (${page})`, async (t) => {
      if (!use()) return t.skip("Playwright isn't installed")
      const { target, contents } = await embedded(page)
      await assert.rejects(use().inspect(target), problem)
      await assert.rejects(async () => use().fill({ ...target, destination: await use().inspect(target), value }))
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
    const destination = await use().inspect(each)
    await assert.rejects(async () => use().fill({ ...each, destination, value: "4829" }), /one character for each/)
    await assert.rejects(use().fill({ ...each, selectors: ["#d1"], destination, value: "482913" }), /longer than that box/)
    await use().fill({ ...each, destination, value: "482 913" })
    assert.deepEqual(await contents(), ["sam@example.invalid", "", "482913"])
  })
}
browserTest("a hidden box is refused before anyone is asked", async () => {
  for (const page of ["gone", "invisible"]) {
    const { target } = await open(page)
    await assert.rejects(serverChrome(debugging).inspect(target), /isn't showing/)
  }
})
