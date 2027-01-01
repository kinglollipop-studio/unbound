import assert from "node:assert/strict"
import { createRequire } from "node:module"
import test from "node:test"
import { packNamed } from "./pack.mjs"
import { visitorRequest } from "./visitor-router.mjs"
import { namedShell } from "./visitor-shell.mjs"
import { injectWorkspace, namedSandbox, packedPolicy } from "./workspace.mjs"

const modulePath = process.env.NAMED_BROWSER_PLAYWRIGHT

for (const engine of ["chromium", "webkit"]) {
  test(`named ${engine} applies generated DOM without changing the visitor boundary`, { skip: !modulePath, timeout: 60_000 }, async () => {
    const pack = await packNamed("index.html", {
      "index.html": Buffer.from(`<!doctype html><html lang="en"><head><meta charset="utf-8"></head>
<body><h1>Workshop</h1><button id="render">Render cards</button><button id="other">Try unsupported layout</button><button id="missing">Try unpacked image</button>
<div id="cards">Not yet rendered</div><svg viewBox="0 0 20 20"><g id="plot"></g></svg><p id="state"></p>
<script type="module" src="cards.js"></script></body></html>`),
      "cards.js": Buffer.from(`
const cards = document.querySelector("#cards")
const plot = document.querySelector("#plot")
const state = document.querySelector("#state")
document.querySelector("#render").onclick = () => {
  const rows = ["Spruce", "Maple"]
  const rendered = ((cards).innerHTML = (rows.map(row => '<button type="button">' + row + '</button>').join("")))
  cards.style.cssText = \`width:\${rows.length * 30}px; position:absolute; left:10px; color:red; margin:3px; background-position:25% 75%\`
  plot.innerHTML = '<circle cx="10" cy="10" r="4" fill="orange" style="fill:url(#local-shape)"/>';
  state.textContent = rendered.length > rows.length ? "Rendered" : "Unexpected value"
}
document.querySelector("#other").onclick = () => {
  try { cards.innerHTML = '<style>button { color: red }</style>' }
  catch { state.textContent = "Kept the cards" }
}
document.querySelector("#missing").onclick = () => {
  try { cards.innerHTML = '<img alt="Unpacked" src="/unpacked-local-fixture.png">' }
  catch { state.textContent = "Unpacked image refused" }
}
`),
    })
    const document = injectWorkspace(pack)
    const origin = "https://named-runtime-fixture.example", handle = crypto.randomUUID()
    const release = crypto.randomUUID(), scope = crypto.randomUUID(), shareBase = `/s/${handle}`
    const audience = "fixture-audience"
    const ctx = { access: { aud: audience, getIdentity: async () => ({ email: "guest@example.org" }) } }
    const env = {
      NAMED_VISITOR_ORIGIN: origin, NAMED_ACCESS_AUDIENCE: audience,
      NAMED_WORKSPACE_KEY: "test-workspace-key________________________________",
      NAMED_VISITOR_AUTHORITY: {
        async status(id) {
          if (id === handle) return { artifactKey: "named_test_artifact_key", scope, release, allowComments: false }
        },
        async document(id, _identity, version, head) {
          if (id === handle && version === release) return new Response(head ? null : document)
        },
      },
    }

    const { [engine]: type } = createRequire(import.meta.url)(modulePath)
    const browser = await type.launch(engine === "chromium" && process.env.NAMED_CHROMIUM
      ? { executablePath: process.env.NAMED_CHROMIUM } : {})
    try {
      const context = await browser.newContext({ serviceWorkers: "block" })
      const unexpected = []
      await context.route("**/*", async route => {
        const url = new URL(route.request().url())
        if (url.protocol === "blob:") return route.continue()
        if (url.origin !== origin || !(url.pathname === shareBase + "/" ||
            url.pathname === shareBase + "/document/" + release || url.pathname === shareBase + "/__unbound/status")) {
          unexpected.push(url.origin + url.pathname)
          return route.abort()
        }
        const response = await visitorRequest(new Request(url, { method: route.request().method() }), env, ctx,
          { render: namedShell, sandbox: namedSandbox, packedPolicy })
        await route.fulfill({ status: response.status, headers: Object.fromEntries(response.headers), body: await response.text() })
      })
      const page = await context.newPage()
      await page.goto(origin + shareBase + "/")
      const frame = page.frameLocator("#artifact")
      assert.equal(await page.locator("#artifact").getAttribute("sandbox"), namedSandbox)
      const render = frame.getByRole("button", { name: "Render cards" })
      assert.equal(await render.evaluate(() => self.origin), "null")
      await render.click()
      assert.equal(await frame.getByRole("button", { name: "Maple" }).count(), 1)
      assert.deepEqual(await frame.locator("#cards").evaluate(({ style }) =>
        [style.width, style.position, style.left, style.color, style.margin, style.backgroundPosition]),
      ["60px", "absolute", "10px", "red", "3px", "25% 75%"], "ordinary inline CSS is applied")
      assert.equal(await frame.locator("#plot circle").evaluate(el => el.namespaceURI), "http://www.w3.org/2000/svg")
      assert.equal(await frame.locator("#state").textContent(), "Rendered")
      await frame.getByRole("button", { name: "Try unsupported layout" }).click()
      assert.equal(await frame.locator("#state").textContent(), "Kept the cards")
      assert.equal(await frame.getByRole("button", { name: "Maple" }).count(), 1)
      assert.equal(await frame.locator("#cards style").count(), 0)
      await frame.getByRole("button", { name: "Try unpacked image" }).click()
      assert.equal(await frame.locator("#state").textContent(), "Unpacked image refused")
      assert.equal(await frame.getByRole("button", { name: "Maple" }).count(), 1)
      assert.equal(await frame.locator("#cards img").count(), 0)
      assert.deepEqual(unexpected, [])
    } finally {
      await browser.close()
    }
  })
}
