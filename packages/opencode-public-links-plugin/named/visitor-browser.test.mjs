import assert from "node:assert/strict"
import { createServer } from "node:http"
import { createRequire } from "node:module"
import test from "node:test"
import { packNamed } from "./pack.mjs"
import { namedShell } from "./visitor-shell.mjs"
import { guestPlacementHTML } from "../guest-placement.mjs"
import { injectWorkspace, namedSandbox } from "./workspace.mjs"

const require = createRequire(import.meta.url)
const modulePath = process.env.NAMED_BROWSER_PLAYWRIGHT
const shareBase = "/s/test-notes"
const person = "verified-person"
const scope = "verified-invitation"
const csrf = "checked-token"
const nonce = "test-only-nonce"
const entry = "index.html"

async function fixture() {
  const packed = injectWorkspace(await packNamed(entry, Object.fromEntries(Object.entries({
    [entry]: `<!doctype html><html><head><meta charset="utf-8"><link rel="stylesheet" href="page.css">
<script>dispatchEvent(new Event("artifact-fixture-start"))</script></head>
<body><h1>Field notes</h1><p id="status">Loading</p><p id="module"></p><p id="fields"></p>
<label>Workspace note <input id="note" disabled></label><button id="save">Save</button><button id="load">Read saved</button>
<script type="module" src="page.mjs"></script><script src="workspace.js"></script></body></html>`,
    "page.css": "h1 { color: rgb(10, 120, 90) }",
    "page.mjs": 'import { title } from "./title.mjs"; document.querySelector("#module").textContent = title',
    "title.mjs": 'export const title = "Module ready"',
    "fields.json": '{"title":"JSON ready"}',
    "workspace.js": `const h = window.webkit.messageHandlers.unboundAnswers;
const note = document.querySelector("#note"), status = document.querySelector("#status");
async function load() {
  try {
    const state = JSON.parse(await h.postMessage({stateAction:"load"}));
    note.value = state?.note ?? ""; note.disabled = false;
    status.textContent = "Loaded: " + note.value;
  } catch { status.textContent = "Read unavailable"; }
}
document.querySelector("#load").onclick = load;
note.oninput = () => { status.textContent = "Edited"; };
document.querySelector("#save").onclick = async () => {
  try { await h.postMessage({stateAction:"save",json:JSON.stringify({note:note.value})}); status.textContent="Saved"; }
  catch (error) { status.textContent=error.message; }
}
fetch("./fields.json").then(r => r.json()).then(x => document.querySelector("#fields").textContent = x.title);
void load();`,
  }).map(([path, text]) => [path, Buffer.from(text)]))))
  const state = { release: "one", viewer: person, scope, allowComments: true, status: 200, comments: [] }
  let origin
  const server = createServer(async (req, res) => {
    const send = (code, type, data, headers = {}) =>
      res.writeHead(code, { "Content-Type": type, "Cache-Control": "no-store", ...headers }).end(data)
    const doc = origin + shareBase + "/document/one"
    if (req.url === shareBase + "/" || req.url === shareBase + "/?old") {
      return send(200, "text/html; charset=utf-8", namedShell(nonce, doc, "one", { person, scope, share: "test-notes", shareBase }), {
        "Content-Security-Policy": `default-src 'none'; script-src 'nonce-${nonce}'; style-src 'nonce-${nonce}'; frame-src ${doc}; connect-src 'self'; base-uri 'none'; form-action 'none'`,
      })
    }
    if (req.url === shareBase + "/document/one") {
      if (state.status === 401 || state.viewer !== person || state.scope !== scope) return send(404, "text/plain", "")
      return send(200, "text/html; charset=utf-8", packed.replace("</head>", guestPlacementHTML + "</head>"), { "Content-Security-Policy": `sandbox ${namedSandbox}` })
    }
    if (req.url === shareBase + "/__unbound/status") {
      if (state.heldStatus) {
        const onClose = state.heldStatus
        res.once("close", onClose)
        return
      }
      if (state.status === 302) return send(302, "text/plain", "", { Location: "/sign-in" })
      if (state.status !== 200) return send(state.status, "text/plain", "")
      return send(200, "application/json", JSON.stringify({
        release: state.release, viewer: state.viewer, scope: state.scope, allowComments: state.allowComments,
        ...(state.allowComments ? { csrf } : {}),
      }))
    }
    if (req.url === shareBase + "/__unbound/comment" && req.method === "POST") {
      let raw = ""
      for await (const chunk of req) raw += chunk
      const body = JSON.parse(raw)
      if (state.status !== 200 || state.viewer !== person || body.scope !== state.scope ||
          state.release !== body.release || !state.allowComments || req.headers["x-unbound-csrf"] !== csrf)
        return send(403, "text/plain", "")
      state.comments.push(body)
      return send(204, "text/plain", "")
    }
    return send(404, "text/plain", "")
  })
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve))
  origin = `http://127.0.0.1:${server.address().port}`
  return {
    url: origin + shareBase + "/", state,
    close: () => { server.closeAllConnections(); return new Promise(resolve => server.close(resolve)) },
  }
}

for (const engine of ["chromium", "webkit"]) {
  test(`named visitor on local ${engine}`, { skip: !modulePath, timeout: 60_000 }, async () => {
    const { [engine]: browserType } = require(modulePath)
    const { url, state, close } = await fixture()
    let browser
    try {
      browser = await browserType.launch(engine === "chromium" && process.env.NAMED_CHROMIUM
        ? { executablePath: process.env.NAMED_CHROMIUM } : {})
      const context = await browser.newContext(engine === "webkit"
        ? { viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true }
        : { viewport: { width: 1440, height: 900 } })
      await context.addInitScript(() => {
        addEventListener("artifact-fixture-start", () => {
          document.documentElement.dataset.peerConstructors =
            [typeof globalThis.RTCPeerConnection, typeof globalThis.webkitRTCPeerConnection].join(",")
        }, { once: true })
      })
      const open = async (page, tail = "") => {
        await page.goto(url + tail)
        const frame = page.frameLocator("#artifact")
        await frame.getByText("Module ready", { exact: true }).waitFor()
        await frame.getByText("JSON ready", { exact: true }).waitFor()
        return frame
      }
      const page = await context.newPage()
      const frame = await open(page)
      assert.equal(await frame.locator("html").getAttribute("data-peer-constructors"), "undefined,undefined",
        "neither peer constructor is available when the first authored script runs")
      assert.equal(await frame.getByRole("heading").evaluate(el => getComputedStyle(el).color), "rgb(10, 120, 90)")
      assert.equal(await frame.getByRole("heading").evaluate(() => self.origin), "null")
      await page.getByText("Saved in this browser only. Your browser may delete saved work.").waitFor()
      assert.equal(await page.locator("#artifact").getAttribute("sandbox"), namedSandbox)
      const second = await context.newPage()
      const secondFrame = await open(second)
      await frame.getByText("Loaded:", { exact: true }).waitFor()
      await secondFrame.getByText("Loaded:", { exact: true }).waitFor()
      await frame.getByRole("textbox").fill("first note")
      await frame.getByRole("button", { name: "Save", exact: true }).click()
      await frame.getByText("Saved", { exact: true }).waitFor()
      await secondFrame.getByRole("textbox").fill("second tab edits")
      await secondFrame.getByRole("button", { name: "Save", exact: true }).click()
      await secondFrame.getByText("Saved work changed in another tab. This edit is still in this tab.").waitFor()
      assert.equal(await secondFrame.getByRole("textbox").inputValue(), "second tab edits")
      await second.close()

      await page.getByRole("button", { name: "Add comment" }).click()
      await frame.getByRole("heading", { name: "Field notes" }).click({ position: { x: 35, y: 15 } })
      await page.getByRole("textbox", { name: "Add comment" }).fill("Exact comment words.")
      await page.getByRole("button", { name: "Post comment" }).click()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      assert.equal(state.comments.length, 1)
      assert.equal(state.comments[0].text, "Exact comment words.")
      assert.equal(state.comments[0].scope, scope)
      assert.equal(state.comments[0].release, "one")
      assert.equal(state.comments[0].anchor.label, "Field notes")

      await page.getByRole("button", { name: "Add comment" }).click()
      await page.getByRole("button", { name: "Comment on the whole page" }).click()
      await page.getByRole("textbox", { name: "Comment on the whole page" }).fill("Unsent comment")
      state.allowComments = false
      await page.evaluate(() => window.dispatchEvent(new Event("pageshow")))
      await page.getByText("Comments are now off.", { exact: false }).waitFor()
      assert.equal(await page.getByRole("button", { name: "Post comment" }).isDisabled(), true)
      assert.equal(state.comments.length, 1)
      await page.locator("#cancel-draft").click()

      await frame.getByRole("textbox").fill("not saved yet")
      state.status = 302
      await page.evaluate(() => window.dispatchEvent(new Event("pageshow")))
      await page.getByRole("heading", { name: "Sign in again to continue" }).waitFor()
      assert.equal(await page.locator("#artifact").isHidden(), true)
      state.status = 200
      state.release = "two"
      await page.getByRole("button", { name: "Check sign-in" }).click()
      await page.getByText("A newer version is available.", { exact: false }).waitFor()
      assert.equal(await frame.getByRole("textbox").inputValue(), "not saved yet")
      assert.equal(await page.locator("#comment").isHidden(), true, "sign-in should not reopen a closed comment sheet")
      await frame.getByText("Edited", { exact: true }).waitFor()
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), false)
      state.status = 503
      await frame.getByRole("button", { name: "Save", exact: true }).click()
      await frame.getByText("Saved", { exact: true }).waitFor()
      state.status = 200
      const reopened = await open(page, "?old")
      await reopened.getByText("Loaded: not saved yet", { exact: true }).waitFor()
      let abortStatus
      const statusAborted = new Promise(resolve => { abortStatus = resolve })
      state.heldStatus = abortStatus
      const started = Date.now()
      await page.evaluate(() => window.dispatchEvent(new Event("pageshow")))
      const timer = setTimeout(() => abortStatus("timed out"), 13_000)
      try {
        assert.equal(await statusAborted, undefined, "the browser aborted the held request")
        assert.ok(Date.now() - started >= 9_000, "a slow status request is given about ten seconds")
        assert.equal(await page.locator("#artifact").isVisible(), true)
      } finally {
        clearTimeout(timer)
        delete state.heldStatus
      }

      state.scope = "replacement-grant"
      await page.evaluate(() => window.dispatchEvent(new Event("pageshow")))
      await page.getByText("This link is no longer available.", { exact: true }).waitFor()
      assert.equal(await page.locator("#artifact").count(), 0)
    } finally {
      try { await browser?.close() } finally { await close() }
    }
  })
}
