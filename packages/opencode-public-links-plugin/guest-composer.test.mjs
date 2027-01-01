import assert from "node:assert/strict"
import { createRequire } from "node:module"
import test from "node:test"
import { shellPage } from "./public-shell.mjs"
import { namedShell } from "./named/visitor-shell.mjs"
import { guestPlacementHTML } from "./guest-placement.mjs"

const dependency = process.env.GUEST_BROWSER_PLAYWRIGHT
test("a hidden pin restores only to the same still-present element", { skip: !dependency }, async () => {
  const { webkit } = createRequire(import.meta.url)(dependency)
  const browser = await webkit.launch()
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
    page.setDefaultTimeout(2500)
    const shell = "https://guest.example", content = "https://content.example"
    const attempt = "11111111-1111-4111-8111-111111111111"
    await page.route(shell + "/", route => route.fulfill({ contentType: "text/html", body:
      `<!doctype html><body><iframe id="artifact" sandbox="allow-scripts" src="${content}/page"
        style="border:0;width:100%;height:700px"></iframe><script>
      window.markerAction = action => document.querySelector("#artifact").contentWindow.postMessage(
        {channel:"unbound-guest-placement",action,attempt:${JSON.stringify(attempt)}}, "*");
      </script>` }))
    await page.route(content + "/page", route => route.fulfill({ contentType: "text/html", body:
      `<!doctype html><head>${guestPlacementHTML}</head><body>
      <button style="margin:120px 80px">Point on the page</button></body>` }))
    await page.goto(shell + "/")
    const child = page.frameLocator("#artifact")
    const target = child.getByRole("button", { name: "Point on the page" })
    const marker = child.locator("[data-unbound-guest-pin]")
    const action = value => page.evaluate(value => markerAction(value), value)
    await target.waitFor()
    await action("arm")
    await target.tap()
    await marker.waitFor({ state: "visible" })
    const original = await marker.boundingBox()
    await action("hide")
    await marker.waitFor({ state: "hidden" })
    assert.equal(await marker.count(), 1, "hiding a live target must not forget it")
    await action("restore")
    await marker.waitFor({ state: "visible" })
    assert.deepEqual(await marker.boundingBox(), original)
    await action("hide")
    await marker.waitFor({ state: "hidden" })
    await target.evaluate(button => button.replaceWith(button.cloneNode(true)))
    await marker.waitFor({ state: "detached" })
    await action("restore")
    assert.equal(await marker.count(), 0, "Undo cannot attach a pin to a replacement target")
  } finally { await browser.close() }
})

test("a pin in empty space near text keeps the nearest nearby label", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    for (const spot of ["section-padding", "eyebrow-line"]) {
      const page = await browser.newPage({ viewport: { width: 951, height: 432 }, hasTouch: true })
      page.setDefaultTimeout(3000)
      const base = "https://guest.example/spot-" + spot, doc = base + "/page", release = "one"
      const saved = []
      await page.route("https://guest.example/**", route => {
        const url = route.request().url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: shellPage("test", doc, release) })
        if (url.endsWith("/status")) return route.fulfill({ json: { allowComments: true, release, csrf: "csrf" } })
        if (url.endsWith("/comment")) {
          saved.push(route.request().postDataJSON())
          return route.fulfill({ json: {} })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          "<!doctype html><html><head><meta name='viewport' content='width=device-width'>" + guestPlacementHTML + "</head>" +
          "<body style='margin:0'><main style='max-width:42rem;margin:auto;padding:38px 24px'>" +
          "<section style='padding:24px 0;min-height:110px'>" +
          "<p class='eyebrow' style='margin:0 0 12px;display:block'>STOP 01</p>" +
          "<h2>Harbor steps</h2><p>Three tide marks sit just above the bottom.</p>" +
          "</section></main></body></html>" })
        return route.fulfill({ status: 404 })
      })
      try {
        await page.goto(base + "/")
        await page.getByRole("button", { name: "Add comment" }).tap()
        const frame = page.frameLocator("#artifact")
        if (spot === "section-padding") {
          const section = frame.locator("section")
          await section.waitFor()
          await section.tap({ position: { x: 200, y: 8 } })
        } else {
          const line = frame.locator("p.eyebrow")
          await line.waitFor()
          const box = await line.boundingBox()
          await line.tap({ position: { x: box.width - 14, y: box.height / 2 } })
        }
        await page.getByRole("textbox", { name: "Add comment" }).fill("Near the first stop")
        await page.getByRole("button", { name: "Post comment" }).tap()
        await page.getByText("Sent to the sharer", { exact: true }).waitFor()
        assert.equal(saved.length, 1)
        assert.equal(saved[0].anchor.label, "STOP 01")
        assert.ok(saved[0].anchor.x > 0 && saved[0].anchor.x < 1 && saved[0].anchor.y > 0 && saved[0].anchor.y < 1)
      } finally {
        await page.close()
      }
    }
  } finally { await browser.close() }
})

test("a tap on a large page reads text only for nearby labels", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await browser.newPage({ viewport: { width: 951, height: 432 }, hasTouch: true })
    page.setDefaultTimeout(4000)
    const base = "https://guest.example/large", doc = base + "/page", release = "one"
    const saved = []
    const far = Array.from({ length: 4000 }, (_, index) => "<p>Stop " + index + " far down the page</p>").join("")
    await page.route("https://guest.example/**", route => {
      const url = route.request().url()
      if (url === base + "/") return route.fulfill({ contentType: "text/html", body: shellPage("test", doc, release) })
      if (url.endsWith("/status")) return route.fulfill({ json: { allowComments: true, release, csrf: "csrf" } })
      if (url.endsWith("/comment")) {
        saved.push(route.request().postDataJSON())
        return route.fulfill({ json: {} })
      }
      if (url === doc) return route.fulfill({ contentType: "text/html", body:
        "<!doctype html><html><head><meta name='viewport' content='width=device-width'>" + guestPlacementHTML + "</head>" +
        "<body style='margin:0'><main style='max-width:42rem;margin:auto;padding:38px 24px'>" +
        "<section id='many' style='padding:24px 0'>" +
        "<p class='eyebrow' style='margin:0 0 12px'>STOP 01</p>" +
        "<h2>Harbor steps</h2><p>Three tide marks sit just above the bottom.</p>" +
        far + "</section></main></body></html>" })
      return route.fulfill({ status: 404 })
    })
    try {
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      const frame = page.frameLocator("#artifact")
      const section = frame.locator("#many")
      await section.waitFor()
      await section.evaluate(() => {
        const descriptor = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "innerText")
        window.__innerTextReads = 0
        Object.defineProperty(HTMLElement.prototype, "innerText", {
          configurable: true,
          get() { window.__innerTextReads++; return descriptor.get.call(this) },
          set(value) { descriptor.set.call(this, value) },
        })
      })
      await section.tap({ position: { x: 200, y: 8 } })
      const reads = await section.evaluate(() => window.__innerTextReads)
      assert.ok(reads <= 25, "a large page read text for " + reads + " labels")
      await page.getByRole("textbox", { name: "Add comment" }).fill("Large page nearby")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      assert.equal(saved.length, 1)
      assert.equal(saved[0].anchor.label, "STOP 01")
    } finally {
      await page.close()
    }
  } finally { await browser.close() }
})

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} phone composer leaves sandbox interactive`, { skip: !dependency }, async () => {
    const { chromium } = createRequire(import.meta.url)(dependency)
    const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true })
      const base = "https://guest.example/s/notes", doc = base + "/page", release = "one"
      const html = named ? namedShell("test", doc, release, { person: "guest", scope: "grant", share: "notes", shareBase: base })
        : shellPage("test", doc, release)
      const saved = []
      await page.route("https://guest.example/**", route => {
        const url = route.request().url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url.endsWith("/status")) return route.fulfill({ json: { allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant" } })
        if (url.endsWith("/comment")) {
          saved.push(route.request().postDataJSON())
          return route.fulfill(named ? { status: 204 } : { status: 200, json: {} })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><html><head><meta name="viewport" content="width=device-width">${guestPlacementHTML}</head>
          <body><div style="height:280px">Walk the headland</div>
          <div id="list" style="height:280px;overflow:auto"><div style="height:230px">Sighting list</div>
          <button id="target" onclick="this.dataset.used='yes'">  Lower   target  </button>
          <p style="height:420px">Lower list</p></div><p style="height:900px">End of the headland</p>
          <button id="other" onclick="this.textContent='Clicked'">Use the page</button></body></html>` })
        return route.fulfill({ status: 404 })
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      assert.equal(await page.locator("#artifact").evaluate(el => el.inert), false, "the page remains interactive while choosing a spot")
      assert.equal(await page.locator("#capture, #pin").count(), 0, "arming cannot render a full-page overlay or a default pin")
      const frame = page.frameLocator("#artifact")
      const target = frame.getByRole("button", { name: "Lower target" })
      const marker = frame.locator("[data-unbound-guest-pin]")
      assert.equal(await marker.count(), 0, "there is no pin before a point is selected")
      const beforeScroll = await frame.locator("body").evaluate(() => scrollY)
      await page.keyboard.press("PageDown")
      await frame.locator("body").evaluate(() => new Promise(resolve => setTimeout(resolve, 200)))
      assert.ok(await frame.locator("body").evaluate(() => scrollY) > beforeScroll, "keyboard scrolling reaches the page while choosing")
      await target.scrollIntoViewIfNeeded()
      await target.tap()
      await marker.waitFor({ state: "visible" })
      assert.equal(await target.getAttribute("data-used"), null, "a placement tap must not also activate the target")
      const draft = page.getByLabel("Add comment")
      assert.equal(await page.locator("#artifact").evaluate(el => el.inert), false, "composing must not make the page inert")
      await draft.fill("Keep these words")
      assert.ok((await draft.boundingBox()).height <= 52, "one line stays slim")
      await target.tap()
      assert.equal(await target.getAttribute("data-used"), "yes", "a normal tap outside the marker activates the target")
      const [pinBefore, targetBefore] = await Promise.all([marker.boundingBox(), target.boundingBox()])
      const scrolled = await frame.locator("#list").evaluate(el => {
        const final = el.scrollTop + 40
        el.scrollTop = final
        return final
      })
      assert.ok(scrolled > 0)
      await page.waitForTimeout(100)
      const [pinAfter, targetAfter] = await Promise.all([marker.boundingBox(), target.boundingBox()])
      assert.ok(pinAfter && Math.abs((pinAfter.y - pinBefore.y) - (targetAfter.y - targetBefore.y)) < 2,
        "the pin follows its element in an inner scroll area")
      assert.equal(await draft.inputValue(), "Keep these words")
      const bar = page.locator("#comment")
      const grip = page.getByRole("button", { name: /Move comment bar/ })
      const initial = await bar.boundingBox()
      await grip.focus()
      await page.keyboard.press("ArrowUp")
      const moved = await bar.boundingBox()
      assert.ok(Math.abs(initial.y - moved.y - 12) < 2)
      const surfaced = await page.evaluate(async () => {
        const measurements = { height: 330, offsetTop: 12 }
        // The production listener is on the real object, so drive it with an
        // overridden measurement (only in this synthetic keyboard fixture).
        const real = window.visualViewport
        const restore = []
        for (const name of ["height", "offsetTop"]) {
          const descriptor = Object.getOwnPropertyDescriptor(real, name)
          Object.defineProperty(real, name, { configurable: true, value: measurements[name] })
          restore.push(() => descriptor ? Object.defineProperty(real, name, descriptor) : delete real[name])
        }
        real.dispatchEvent(new Event("resize"))
        const bottom = document.querySelector("#comment").getBoundingClientRect().bottom
        restore.forEach(undo => undo())
        real.dispatchEvent(new Event("resize"))
        return bottom
      })
      assert.ok(surfaced <= 342, "the moved bar respects the shortened viewport")
      assert.equal(Math.round((await bar.boundingBox()).y), Math.round(moved.y), "when the keyboard hides, the bar goes back")
      await page.getByRole("button", { name: "Close comment" }).tap()
      const markerButton = frame.getByRole("button", { name: "Open comment 1" })
      await markerButton.tap()
      await draft.waitFor()
      assert.equal(await draft.inputValue(), "Keep these words")
      assert.equal(Math.round((await bar.boundingBox()).y), Math.round(moved.y), "reopening a draft remembers the position")
      await page.getByRole("button", { name: "Post comment" }).click()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      assert.equal(saved.length, 1)
      assert.equal(saved[0].anchor.label, "Lower target")
      assert.ok(saved[0].anchor.y > 0 && saved[0].anchor.y < 1)
      assert.equal(await marker.isVisible(), true, "posting leaves the local marker")
      await markerButton.tap()
      await page.locator("#sent-comment").waitFor()
      assert.equal(await page.locator("#sent-text").textContent(), "Keep these words")
      assert.equal(await page.getByText("Sent", { exact: true }).isVisible(), true)
      assert.equal(await draft.isVisible(), false)
      await markerButton.tap()
      await page.locator("#sent-comment").waitFor({ state: "hidden" })
      await target.evaluate(element => element.replaceWith(element.cloneNode(true)))
      await marker.waitFor({ state: "detached" })
    } finally {
      await browser.close()
    }
  })
}

test("WebKit falls back when SVG, author CSP or a late frame cannot acknowledge placement", { skip: !dependency }, async () => {
  const { webkit } = createRequire(import.meta.url)(dependency)
  const browser = await webkit.launch()
  try {
    const host = "https://guest.example", frameURL = "https://content.example/page", release = "same"
    const denied = `<meta http-equiv="Content-Security-Policy" content="script-src 'none'">`
    const late = `<script>addEventListener("message", event => {
      if (event.data?.action !== "arm") return;
      window.answerLate = () => {
        const common = { channel: "unbound-guest-placement", attempt: event.data.attempt };
        parent.postMessage({ ...common, ready: true }, event.origin);
        parent.postMessage({ ...common, point: { x: .5, y: .5, width: 390, height: 600 } }, event.origin);
        document.body.dataset.answered = "yes";
      };
    })</script>`
    for (const [contentType, body] of [
      ["image/svg+xml", `<svg xmlns="http://www.w3.org/2000/svg"><text x="9" y="32">Vector</text></svg>`],
      ["text/html", `<!doctype html>${denied}${guestPlacementHTML}<p>Page policy forbids scripts.</p>`],
      ["text/html", `<!doctype html>${late}<p>Slow helper</p>`],
    ]) {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true })
      page.setDefaultTimeout(2500)
      const outgoing = []
      page.on("request", request => { if (request.method() !== "GET") outgoing.push(request.method()) })
      await page.route("**/*", route => {
        switch (route.request().url()) {
          case host + "/": return route.fulfill({ contentType: "text/html", body: shellPage("test", frameURL, release) })
          case host + "/__unbound/status": return route.fulfill({ json: { allowComments: true, release, csrf: "csrf" } })
          case frameURL: return route.fulfill({ contentType, body })
          default: return route.abort()
        }
      })
      try {
        await page.goto(host + "/")
        await page.getByRole("button", { name: "Add comment" }).tap()
        assert.equal(await page.getByText("Tap a spot to place your comment").isVisible(), false)
        await page.getByText("This page doesn’t support choosing a spot.", { exact: true }).waitFor()
        const draft = page.getByRole("textbox", { name: "Comment on the whole page" })
        await draft.fill("My whole-page note")
        if (body.includes("Slow helper")) {
          const child = await page.locator("#artifact").elementHandle().then(handle => handle.contentFrame())
          await child.evaluate(() => window.answerLate())
          await page.frameLocator("#artifact").locator('body[data-answered="yes"]').waitFor()
        }
        assert.equal(await draft.inputValue(), "My whole-page note", "late readiness and points cannot change the draft")
        assert.deepEqual(outgoing, [])
      } finally { await page.close() }
    }
  } finally { await browser.close() }
})

test("WebKit taps reopen private draft and sent cards, even for overlapping spots", { skip: !dependency }, async () => {
  const { webkit } = createRequire(import.meta.url)(dependency)
  const browser = await webkit.launch()
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true })
    page.setDefaultTimeout(3500)
    const host = "https://guest.example", frameHost = "https://content.example", release = "same"
    const calls = []
    const line = "A private sent note. ".repeat(65)
    await page.route("**/*", route => {
      const url = route.request().url()
      if (url === host + "/") return route.fulfill({ contentType: "text/html", body: shellPage("test", frameHost + "/page", release) })
      if (url === host + "/__unbound/status") return route.fulfill({ json: { allowComments: true, release, csrf: "csrf" } })
      if (url === host + "/__unbound/comment" && route.request().method() === "POST") {
        calls.push(route.request().postDataJSON())
        return route.fulfill({ json: {} })
      }
      if (url === frameHost + "/page") return route.fulfill({ contentType: "text/html", body:
        `<!doctype html><head><meta name="viewport" content="width=device-width">${guestPlacementHTML}</head>
        <body><button style="position:absolute;left:120px;top:300px">The viewpoint</button></body>` })
      return route.abort()
    })
    await page.goto(host + "/")
    const frame = page.frameLocator("#artifact")
    const target = frame.getByRole("button", { name: "The viewpoint" })
    const place = async () => {
      await page.getByRole("button", { name: "Add comment" }).tap()
      await target.tap()
      await page.getByRole("textbox", { name: "Add comment" }).waitFor()
    }
    const name = n => frame.getByRole("button", { name: `Open comment ${n}` })
    const draft = page.getByRole("textbox", { name: "Add comment" }), card = page.locator("#sent-comment")
    await place()
    await draft.fill(line)
    await page.getByRole("button", { name: "Close comment" }).tap()
    await name(1).tap()
    assert.equal(await draft.inputValue(), line)
    await page.getByRole("button", { name: "Post comment" }).tap()
    await page.getByText("Sent to the sharer", { exact: true }).waitFor()
    await place()
    assert.equal(await draft.inputValue(), "", "a new marker cannot borrow an earlier comment")
    await draft.fill("A second note at the same point")
    await page.getByRole("button", { name: "Post comment" }).tap()
    await page.getByText("Sent to the sharer", { exact: true }).waitFor()
    const [first, second] = await Promise.all([name(1).boundingBox(), name(2).boundingBox()])
    assert.ok(first.width >= 44 && first.height >= 44 && second.width >= 44 && second.height >= 44)
    assert.ok(Math.abs(first.x - second.x) >= 44 || Math.abs(first.y - second.y) >= 44, "both touch targets are reachable")
    await name(1).tap()
    assert.equal(await page.getByRole("region", { name: "Your sent comment" }).textContent(), line)
    const scrolling = page.getByRole("region", { name: "Your sent comment" })
    assert.equal(await scrolling.evaluate(el => el.scrollHeight > el.clientHeight), true)
    await name(1).tap()
    assert.equal(await card.isVisible(), false)
    await name(2).tap()
    assert.equal(await scrolling.textContent(), "A second note at the same point")
    await page.keyboard.press("Escape")
    assert.equal(await card.isVisible(), false)
    await name(2).focus()
    await page.keyboard.press("Enter")
    assert.equal(await scrolling.textContent(), "A second note at the same point")
    await page.getByRole("button", { name: "Close sent comment" }).tap()
    assert.equal(await card.isVisible(), false)
    assert.deepEqual(calls.map(call => call.text), [line, "A second note at the same point"])
    const child = await page.locator("#artifact").elementHandle().then(handle => handle.contentFrame())
    assert.equal(await child.evaluate(() => document.body.textContent.includes("A second note")), false)
    assert.equal(await child.evaluate(() => window.origin), "null")
    await place()
    await draft.fill("Keep this draft after the page re-renders")
    await page.getByRole("button", { name: "Close comment" }).tap()
    await target.evaluate(element => element.replaceWith(element.cloneNode(true)))
    await name(3).waitFor({ state: "detached" })
    await page.getByRole("button", { name: "Resume draft" }).tap()
    assert.equal(await draft.inputValue(), "Keep this draft after the page re-renders")
    await page.reload()
    assert.equal(await frame.locator("[data-unbound-guest-pin]").count(), 0, "only this visit has these markers")
  } finally { await browser.close() }
})

test("browser dictation is opt-in, appends words, and preserves a refused draft", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await browser.newPage({ viewport: { width: 320, height: 844 }, isMobile: true, hasTouch: true })
    page.setDefaultTimeout(3000)
    await page.addInitScript(() => {
      window.SpeechRecognition = window.webkitSpeechRecognition = class {
        constructor() { window.recognition = this }
        start() { this.started = true; this.onstart() }
        stop() { this.onend() }
        abort() { this.onend() }
      }
    })
    await page.route("https://guest.example/**", route => {
      const url = route.request().url()
      if (url.endsWith("/status")) return route.fulfill({ json: { allowComments: true, csrf: "csrf", release: "one" } })
      if (url.endsWith("/page")) return route.fulfill({ contentType: "text/html", body: "<p>Fixture</p>" })
      if (url === "https://guest.example/") return route.fulfill({
        contentType: "text/html", body: shellPage("test", "/page", "one"),
      })
      throw new Error("The composer made an unexpected request")
    })
    await page.goto("https://guest.example/")
    await page.getByRole("button", { name: "Add comment" }).click()
    await page.getByRole("button", { name: "Comment on the whole page" }).click()
    assert.equal(await page.evaluate(() => !!window.recognition), false, "opening does not request the mic")
    const draft = page.getByRole("textbox", { name: "Comment on the whole page" })
    await draft.fill("My note")
    const mic = page.getByRole("button", { name: "Start dictation" })
    assert.equal(await page.getByRole("button", { name: "Comment details" }).isVisible(), false)
    await mic.click()
    await page.getByText("Listening…", { exact: true }).waitFor()
    await page.evaluate(() => window.recognition.onresult({ results: [[{ transcript: "first words" }]] }))
    assert.equal(await draft.inputValue(), "My note first words")
    await page.getByRole("button", { name: "Stop dictation" }).click()
    assert.equal(await draft.inputValue(), "My note first words")
    await draft.fill("Edited transcript")
    await mic.click()
    await page.evaluate(() => window.recognition.onerror({ error: "not-allowed" }))
    await page.getByText("Microphone access was not allowed.", { exact: true }).waitFor()
    assert.equal(await draft.inputValue(), "Edited transcript")
  } finally {
    await browser.close()
  }
})

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} WebKit keeps an unconfirmed comment and safely retries`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true })
      page.setDefaultTimeout(2000)
      await page.addInitScript(() => {
        const timeout = AbortSignal.timeout.bind(AbortSignal)
        AbortSignal.timeout = ms => timeout(ms === 10_000 ? 350 : ms)
      })
      const base = "https://guest.example/s/retry", doc = base + "/page", release = "one"
      const html = named ? namedShell("test", doc, release, { person: "guest", scope: "grant", share: "notes", shareBase: base })
        : shellPage("test", doc, release)
      let mode = "refused", releaseHeld
      const held = new Promise(resolve => { releaseHeld = resolve })
      const requests = [], stored = new Set()
      await page.route("https://guest.example/**", async route => {
        const url = route.request().url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url.endsWith("/status")) {
          if (mode === "offline") return route.abort("internetdisconnected")
          return route.fulfill({ json: { allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant" } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body: "<p>Older page whose placement helper didn't load</p>" })
        if (!url.endsWith("/comment")) return route.abort()
        const { idempotencyKey, anchor } = route.request().postDataJSON()
        assert.equal(anchor, undefined, "a whole-page fallback must not send an anchor")
        requests.push(idempotencyKey)
        if (mode === "refused") return route.fulfill({ status: 429 })
        if (mode === "proxy") return route.fulfill({ status: 200, contentType: "text/html", body: "<p>Not a comment response</p>" })
        if (mode === "wrong") return route.fulfill({ status: 200, json: { error: "unavailable" } })
        stored.add(idempotencyKey)
        if (mode === "lost") return route.abort("internetdisconnected")
        if (mode === "timeout") await held
        await route.fulfill(named ? { status: 204 } : { status: 200, json: {} }).catch(() => {})
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByText("This page doesn’t support choosing a spot.", { exact: true }).waitFor()
      const draft = page.getByRole("textbox", { name: "Comment on the whole page" })
      const post = page.getByRole("button", { name: "Post comment" })
      const text = "Keep my words until the server confirms."
      await draft.fill(text)
      const sent = page.getByText("Sent to the sharer", { exact: true })
      async function unsent(message) {
        await page.getByText(message, { exact: true }).waitFor()
        assert.equal(await post.isEnabled(), true)
        assert.equal(await draft.inputValue(), text)
        assert.equal(await sent.isVisible(), false)
      }
      await post.tap()
      await unsent(/Too many comments right now/)
      mode = "timeout"
      await post.tap()
      assert.equal(await sent.isVisible(), false, "a pending request isn't a sent comment")
      await unsent(/Could not confirm delivery/)
      releaseHeld()
      mode = "offline"
      await post.tap()
      await unsent(/Comments are unavailable/)
      assert.equal(requests.length, 2, "offline status cannot send another request")
      mode = "proxy"
      await post.tap()
      await unsent(/Comment not sent/)
      mode = "wrong"
      await post.tap()
      await unsent(/Comment not sent/)
      mode = "lost"
      await post.tap()
      await unsent(/Could not confirm delivery/)
      mode = "confirmed"
      await post.tap()
      await sent.waitFor()
      assert.equal(requests.length, 6)
      assert.equal(new Set(requests).size, 1, "ambiguous retries keep the same write key")
      assert.equal(stored.size, 1)
      assert.equal(await draft.isVisible(), false)
    } finally {
      await browser.close()
    }
  })
}

for (const named of [false, true]) {
  test(`WebKit ${named ? "invited" : "public"} placement waits for load and lets an empty draft move`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    const host = "https://guest.example", doc = "https://content.example/page", release = "one"
    const base = named ? host + "/s/notes" : host
    try {
      for (const [width, height] of [[951, 537], [537, 951]]) {
        const page = await browser.newPage({ viewport: { width, height }, isMobile: true, hasTouch: true })
        page.setDefaultTimeout(4000)
        let openFrame
        const frameResponse = new Promise(resolve => { openFrame = resolve })
        const writes = []
        await page.route("**/*", async route => {
          const url = route.request().url()
          if (route.request().method() !== "GET") {
            writes.push(url)
            return route.abort()
          }
          if (url === base + "/") return route.fulfill({ contentType: "text/html", body: named
            ? namedShell("test", doc, release, { person: "guest", scope: "grant", share: "notes", shareBase: base })
            : shellPage("test", doc, release) })
          if (url.endsWith("/status")) return route.fulfill({ json: { allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant" } })
          if (url !== doc) return route.abort()
          await frameResponse
          return route.fulfill({ contentType: "text/html", body:
            `<!doctype html><head><meta name="viewport" content="width=device-width">${guestPlacementHTML}</head>
            <body><button style="position:absolute;left:60px;top:80px">First spot</button>
            <button style="position:absolute;left:160px;top:170px" onclick="this.dataset.used='yes'">Next spot</button>
            <a style="position:absolute;left:110px;top:250px" href="#detail">Read more</a>
            <div style="height:1600px"></div><p id="detail">Detail</p></body>` })
        })
        try {
          await page.goto(base + "/", { waitUntil: "commit" })
          await page.locator("#artifact").waitFor({ state: "attached" })
          // A foreground status refresh can answer before the initial iframe.
          if (!named) await page.evaluate(() => document.dispatchEvent(new Event("visibilitychange")))
          const add = page.getByRole("button", { name: "Add comment" })
          await add.tap()
          await page.waitForTimeout(700)
          assert.equal(await page.getByRole("textbox", { name: "Comment on the whole page" }).isVisible(), false)
          // If the frame never arrives, both exits still work without waiting for it.
          await page.getByRole("button", { name: "Comment on the whole page" }).tap()
          await page.getByRole("textbox", { name: "Comment on the whole page" }).waitFor()
          await page.getByRole("button", { name: "Close comment" }).tap()
          await add.tap()
          await page.getByRole("button", { name: "Cancel", exact: true }).tap()
          await add.waitFor()
          await add.tap()
          openFrame()
          await page.getByText("Tap a spot to place your comment").waitFor()
          const frame = page.frameLocator("#artifact")
          const marker = frame.getByRole("button", { name: "Open comment 1" })
          const anyPin = frame.locator("[data-unbound-guest-pin]")
          const draft = page.getByRole("textbox", { name: "Add comment" })
          await frame.getByRole("button", { name: "First spot" }).tap()
          await draft.waitFor()
          const original = await marker.elementHandle()
          const first = await marker.boundingBox()
          await marker.tap()
          assert.equal(await draft.isVisible(), true, "tapping an empty pin keeps the bar open")
          assert.equal(await draft.evaluate(field => document.activeElement === field), true)
          const second = frame.getByRole("button", { name: "Next spot" })
          await second.tap()
          const child = await page.locator("#artifact").elementHandle().then(handle => handle.contentFrame())
          await child.waitForFunction(element => !element.isConnected, original)
          const moved = await marker.boundingBox()
          assert.ok(moved.x - first.x > 50 && moved.y - first.y > 50)
          assert.equal(await anyPin.count(), 1)
          assert.equal(await second.getAttribute("data-used"), null, "a move must not also click the page")
          await draft.fill("Erase this retained draft")
          await page.getByRole("button", { name: "Close comment" }).tap()
          await page.getByRole("button", { name: "Resume draft" }).tap()
          await draft.fill("")
          const previous = await marker.elementHandle()
          await frame.getByRole("button", { name: "First spot" }).tap()
          await child.waitForFunction(element => !element.isConnected, previous)
          await page.getByRole("button", { name: "Close comment" }).tap()
          await anyPin.waitFor({ state: "detached" })
          assert.equal(await page.getByRole("button", { name: "Resume draft" }).count(), 0)
          await add.tap()
          await second.tap()
          await draft.fill("Keep this spot")
          await frame.getByRole("link", { name: "Read more" }).tap()
          assert.equal(await frame.locator("body").evaluate(() => location.hash), "#detail")
          assert.equal(await anyPin.count(), 1)
          assert.equal(await draft.inputValue(), "Keep this spot")
          assert.deepEqual(writes, [])
        } finally { openFrame(); await page.close() }
      }
    } finally { await browser.close() }
  })
}

test("WebKit accepts a genuine late helper only while its automatic whole-page draft is empty", { skip: !dependency }, async () => {
  const { webkit } = createRequire(import.meta.url)(dependency)
  const browser = await webkit.launch()
  const host = "https://guest.example", doc = "https://content.example/page"
  const lateHelper = `<script>
    const add = window.addEventListener, pending = [];
    let released = false;
    window.addEventListener = function(type, callback, ...options) {
      if (type === "message") add.call(window, type, event => {
        if (released) callback(event);
        else pending.push(() => callback(event));
      }, ...options);
      else add.call(window, type, callback, ...options);
    };
    window.releaseHelper = () => {
      released = true;
      for (const deliver of pending.splice(0)) deliver();
    };
    </script>`
  try {
    for (const words of ["", "Mine already"]) {
      const page = await browser.newPage({ hasTouch: true, isMobile: true, viewport: { width: 537, height: 951 } })
      page.setDefaultTimeout(4000)
      await page.route("**/*", route => {
        const url = route.request().url()
        if (url === host + "/") return route.fulfill({ contentType: "text/html", body: shellPage("test", doc, "one") })
        if (url === host + "/__unbound/status") return route.fulfill({ json: { allowComments: true, release: "one", csrf: "csrf" } })
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head><meta name="viewport" content="width=device-width">
          ${lateHelper}${guestPlacementHTML}</head><body><button>Late spot</button></body>` })
        return route.abort()
      })
      try {
        await page.goto(host + "/")
        await page.getByRole("button", { name: "Add comment" }).tap()
        const fallback = page.getByRole("textbox", { name: "Comment on the whole page" })
        await fallback.waitFor()
        if (words) await fallback.fill(words)
        const child = await page.locator("#artifact").elementHandle().then(handle => handle.contentFrame())
        await child.evaluate(() => window.releaseHelper())
        if (words) {
          await page.frameLocator("#artifact").getByRole("button", { name: "Late spot" }).tap()
          assert.equal(await fallback.inputValue(), words)
          assert.equal(await page.frameLocator("#artifact").locator("[data-unbound-guest-pin]").count(), 0)
        } else {
          await page.getByText("Tap a spot to place your comment").waitFor()
          await page.frameLocator("#artifact").getByRole("button", { name: "Late spot" }).tap()
          await page.getByRole("textbox", { name: "Add comment" }).waitFor()
        }
      } finally { await page.close() }
    }
  } finally { await browser.close() }
})

test("dictation keeps an empty pin fixed while the page remains interactive", { skip: !dependency }, async () => {
  const { webkit } = createRequire(import.meta.url)(dependency)
  const browser = await webkit.launch()
  const host = "https://guest.example", doc = "https://content.example/page"
  try {
    const page = await browser.newPage({ hasTouch: true, isMobile: true, viewport: { width: 537, height: 951 } })
    page.setDefaultTimeout(4000)
    await page.addInitScript(() => {
      window.SpeechRecognition = window.webkitSpeechRecognition = class {
        start() { window.testSpeech = this; this.onstart() }
        stop() { this.onend() }
        abort() { this.aborted = true; this.onend() }
      }
    })
    await page.route("**/*", route => {
      const url = route.request().url()
      if (url === host + "/") return route.fulfill({ contentType: "text/html", body: shellPage("test", doc, "one") })
      if (url === host + "/__unbound/status") return route.fulfill({ json: { allowComments: true, release: "one", csrf: "csrf" } })
      if (url === doc) return route.fulfill({ contentType: "text/html", body:
        `<!doctype html><head><meta name="viewport" content="width=device-width">${guestPlacementHTML}</head>
        <body><h1 style="margin:120px 0">Original spot</h1>
        <button onclick="this.dataset.used='yes'">Use the page</button></body>` })
      return route.abort()
    })
    await page.goto(host + "/")
    const frame = page.frameLocator("#artifact")
    await page.getByRole("button", { name: "Add comment" }).tap()
    await frame.getByRole("heading", { name: "Original spot" }).tap()
    const marker = frame.getByRole("button", { name: "Open comment 1" })
    const original = await marker.elementHandle()
    const before = await marker.boundingBox()
    const draft = page.getByRole("textbox", { name: "Add comment" })
    assert.equal(await draft.inputValue(), "")
    await page.getByRole("button", { name: "Start dictation" }).tap()
    const listening = page.getByRole("button", { name: "Stop dictation" })
    await listening.waitFor()
    const ordinary = frame.getByRole("button", { name: "Use the page" })
    await ordinary.tap()
    assert.equal(await ordinary.getAttribute("data-used"), "yes")
    assert.equal(await original.evaluate(element => element.isConnected), true)
    assert.deepEqual(await marker.boundingBox(), before)
    assert.equal(await listening.isVisible(), true)
    assert.equal(await page.evaluate(() => Boolean(window.testSpeech.aborted)), false)
    await page.evaluate(() => window.testSpeech.onresult({ results: [[{ transcript: "Keep my dictated words" }]] }))
    await listening.tap()
    assert.equal(await draft.inputValue(), "Keep my dictated words")
    assert.equal(await frame.locator("[data-unbound-guest-pin]").count(), 1)
  } finally { await browser.close() }
})

test("WebKit arms a public frame that finishes before the composer script", { skip: !dependency }, async () => {
  const { webkit } = createRequire(import.meta.url)(dependency)
  const browser = await webkit.launch()
  const host = "https://guest.example", doc = "https://content.example/page"
  const shell = shellPage("test", doc, "one").replace(
    '<script nonce="test">const guestComposer', '<script type="text/plain" id="late-composer">const guestComposer')
  try {
    const page = await browser.newPage({ hasTouch: true, isMobile: true, viewport: { width: 537, height: 951 } })
    page.setDefaultTimeout(4000)
    await page.route("**/*", route => {
      const url = route.request().url()
      if (url === host + "/") return route.fulfill({ contentType: "text/html", body: shell })
      if (url === host + "/__unbound/status") return route.fulfill({ json: { allowComments: true, release: "one", csrf: "csrf" } })
      if (url === doc) return route.fulfill({ contentType: "text/html", body:
        `<!doctype html><head><meta name="viewport" content="width=device-width">${guestPlacementHTML}</head>
        <body><h1>A quick page</h1></body>` })
      return route.abort()
    })
    await page.goto(host + "/")
    await page.frameLocator("#artifact").getByRole("heading", { name: "A quick page" }).waitFor()
    await page.evaluate(() => {
      const script = document.createElement("script")
      script.textContent = document.querySelector("#late-composer").textContent
      document.body.append(script)
      document.dispatchEvent(new Event("visibilitychange"))
    })
    await page.getByRole("button", { name: "Add comment" }).tap()
    await page.getByText("Tap a spot to place your comment").waitFor()
    await page.frameLocator("#artifact").getByRole("heading", { name: "A quick page" }).tap()
    await page.getByRole("textbox", { name: "Add comment" }).waitFor()
  } finally { await browser.close() }
})

const guestRelease = "11111111-1111-4111-8111-111111111111"
const shellBase = (named, base = "https://guest.example") => named ? base + "/s/notes" : base
const shellDocument = named => named ? { person: "guest", scope: "grant", share: "notes" } : undefined
const ownRow = (prefix, key) => "unbound:guest-comments:" + JSON.stringify(prefix) + ":" + key
const ownPrefix = (named, base) => named ? "unbound:own-comments:named:" + JSON.stringify([base, "guest", "grant"]) + ":" : "unbound:own-comments:public:"

async function ownStorage(page, named, base) {
  const prefix = ownPrefix(named, base)
  return page.evaluate(prefix => {
    const start = "unbound:guest-comments:" + JSON.stringify(prefix) + ":"
    return Object.entries(localStorage).filter(([key]) => key.startsWith(start))
      .map(([key, value]) => ({ key: key.slice(start.length), row: JSON.parse(value) }))
      .filter(({ key }) => /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(key))
  }, prefix)
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} own comments use the saved receipt and reopen after reload`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(3000)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const calls = [], headers = [], posted = "Only my own comment", edited = "Edited words stay with my own comment"
      let confirmEdit, holdEdit = new Promise(resolve => { confirmEdit = resolve })
      let commentID = 14
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          assert.equal(request.method(), "POST")
          headers.push(request.headers())
          calls.push(request.postDataJSON())
          if (calls.at(-1).operation === "edit") await holdEdit
          return route.fulfill({ json: { status: "current", commentID: String(commentID),
            revision: calls.at(-1).operation === "create" ? 1 : 2, createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Place here</button></body>` })
        return route.fulfill({ status: 404 })
      })
      await page.goto(base + "/")
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      assert.equal(await own.isVisible(), false)
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      await page.getByRole("textbox", { name: "Comment on the whole page" }).fill(posted)
      await page.getByRole("button", { name: "Post comment" }).tap()
      await own.waitFor()
      assert.equal(calls.length, 1)
      assert.match(calls[0].receipt, /^[0-9a-f]{64}$/)
      assert.match(calls[0].operationID, /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/)
      assert.equal(calls[0].operation, "create")
      assert.equal(calls[0].anchor, undefined)
      assert.equal(calls[0].release, release)
      assert.equal(calls[0].scope, named ? "grant" : undefined)
      assert.equal(calls[0].commentID, undefined)
      assert.equal(headers[0]["x-unbound-csrf"], "csrf")
      const rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      assert.equal(rows[0].row.receipt, calls[0].receipt)
      assert.equal(rows[0].row.text, posted)
      const stored = await page.evaluate(secret => Object.values(localStorage).some(value => value.includes(secret)), calls[0].receipt)
      assert.equal(stored, true, "the author receipt is retained in the same browser")
      await own.tap()
      const rowButton = page.getByRole("button", { name: new RegExp(posted) })
      assert.match(await rowButton.textContent(), /Sent/)
      assert.match(await rowButton.textContent(), /Whole page/)
      await rowButton.tap()
      assert.equal(await page.getByText("Sent", { exact: true }).isVisible(), true)
      assert.match(await page.locator("#comment-receipt-details").textContent(), /Whole page/)
      assert.equal(await page.getByText(posted, { exact: true }).isVisible(), true)
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      assert.equal(await page.locator("#comment-heading").textContent(), "Edit comment")
      assert.equal(await page.getByRole("textbox", { name: "Edit comment" }).inputValue(), posted)
      await page.getByRole("textbox", { name: "Edit comment" }).fill(edited)
      const saving = page.waitForRequest(request => request.url() === base + "/__unbound/comment-write" && request.postDataJSON()?.operation === "edit")
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await saving
      assert.equal(await page.getByText("Saved", { exact: true }).isVisible(), false)
      confirmEdit()
      await page.getByText("Saved", { exact: true }).waitFor()
      assert.deepEqual([calls[1].operation, calls[1].commentID, calls[1].expectedRevision, calls[1].receipt, calls[1].text, calls[1].scope],
        ["edit", "14", 1, calls[0].receipt, edited, named ? "grant" : undefined])
      assert.match(calls[1].operationID, /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/)
      assert.notEqual(calls[1].operationID, calls[0].operationID)
      assert.equal(calls[1].anchor, undefined)
      assert.equal(headers[1]["x-unbound-csrf"], "csrf")
      assert.equal((await ownStorage(page, named, base))[0].row.text, edited)
      await page.reload()
      assert.equal(await page.frameLocator("#artifact").locator("[data-unbound-guest-pin]").count(), 0)
      await own.tap()
      await page.getByRole("button", { name: new RegExp(edited) }).tap()
      assert.equal(await page.getByRole("region", { name: "Your sent comment" }).textContent(), edited)
      const child = await page.locator("#artifact").elementHandle().then(handle => handle.contentFrame())
      assert.equal(await child.evaluate(() => document.body.textContent.includes("Only my own comment")), false)
      assert.equal(await child.evaluate(() => document.body.textContent.includes("Edited words stay")), false)
      assert.equal(await child.evaluate(() => { try { void localStorage.length; return true } catch { return false } }), false)
      assert.equal(calls.filter(call => call.operation === "create").length, 1, "reload does not repost")
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} Your comments is browser-local for own, pending and whole-page rows only`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(3000)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      await page.addInitScript(() => {
        window.__receivedByFrame = []
        addEventListener("message", event => {
          try { window.__receivedByFrame.push(JSON.parse(JSON.stringify(event.data))) } catch {}
        })
      })
      const calls = [], urls = []
      let id = 20
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        urls.push(request.method() + " " + url)
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          calls.push(write)
          return route.fulfill({ json: { status: "current", commentID: String(id++), revision: 1,
            createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body>
            <p>Other guest comment not mine</p><button style="margin:120px 60px">Anchor spot</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.evaluate(() => {
        localStorage.setItem("unbound:guest-comments:another:key", JSON.stringify({ text: "Stranger words" }))
        localStorage.setItem("unbound:own-comments:other:key", "Stranger words")
      })
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      await page.getByRole("textbox", { name: "Comment on the whole page" }).fill("Whole page own words")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await own.waitFor()
      await page.getByRole("button", { name: "Add comment" }).tap()
      const frame = page.frameLocator("#artifact")
      await frame.getByRole("button", { name: "Anchor spot" }).tap()
      await page.getByRole("textbox", { name: "Add comment" }).fill("Anchored own words")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await own.tap()
      const rows = page.locator("#own-comments button")
      await rows.nth(1).waitFor()
      assert.equal(await rows.count(), 2)
      const listText = await page.locator("#own-comments").textContent()
      assert.match(listText, /Whole page own words/)
      assert.match(listText, /Anchored own words/)
      assert.match(listText, /Whole page/)
      assert.match(listText, /Sent/)
      assert.doesNotMatch(listText, /Stranger words/)
      assert.doesNotMatch(listText, /Other guest comment not mine/)
      assert.equal(urls.some(url => /\/comments\b/.test(url)), false, "Your comments never reads server comments")
      assert.equal(calls.length, 2)
      assert.ok(calls.every(call => call.receipt && !/"/.test(call.receipt)))
      const child = await page.locator("#artifact").elementHandle().then(handle => handle.contentFrame())
      const received = await child.evaluate(() => window.__receivedByFrame)
      const serialized = JSON.stringify(received)
      assert.ok(received.length > 0)
      assert.ok(received.every(message => message.channel === "unbound-guest-placement"))
      assert.doesNotMatch(serialized, /Whole page own words|Anchored own words/)
      assert.ok(calls.every(call => !serialized.includes(call.receipt)), "no receipt reaches the opaque frame")
      assert.equal(await child.evaluate(() => document.body.textContent.includes("Anchored own words")), false)
      assert.equal(await child.evaluate(() => { try { void localStorage.length; return true } catch { return false } }), false)
      const searched = await page.evaluate(texts => {
        const found = []
        for (let i = 0; i < localStorage.length; i++) {
          const key = localStorage.key(i), value = localStorage.getItem(key)
          for (const text of texts) if (value.includes(text)) found.push([key, text])
        }
        return found
      }, ["Whole page own words", "Anchored own words", calls[0].receipt])
      assert.ok(searched.some(([key, text]) => key.includes("guest-comments") && text === calls[0].receipt))
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} lost create reply keeps the same key and receipt after reload`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4000)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const calls = []
      let attempt = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          calls.push(write)
          if (++attempt === 1) return route.abort("failed")
          return route.fulfill({ json: { status: "current", commentID: "31", revision: 1,
            createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Anchor spot</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.frameLocator("#artifact").getByRole("button", { name: "Anchor spot" }).tap()
      const draft = page.getByRole("textbox", { name: "Add comment" })
      await draft.fill("Lost reply note")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Could not confirm delivery. Your draft is still here. Try Post again.", { exact: true }).waitFor()
      assert.equal(await draft.inputValue(), "Lost reply note")
      assert.equal(calls.length, 1)
      assert.equal(calls[0].operation, "create")
      assert.ok(calls[0].anchor)
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      await own.tap()
      const pendingRow = page.getByRole("button", { name: /Lost reply note/ })
      assert.match(await pendingRow.textContent(), /Not saved yet/)
      await page.reload()
      assert.equal(await page.frameLocator("#artifact").locator("[data-unbound-guest-pin]").count(), 0, "reload invents no pin")
      await own.waitFor()
      await own.tap()
      assert.match(await page.getByRole("button", { name: /Lost reply note/ }).textContent(), /Not saved yet/)
      await page.getByRole("button", { name: "Close sent comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), true)
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).count(), 0)
      await own.tap()
      await page.getByRole("button", { name: /Lost reply note/ }).tap()
      await page.getByRole("button", { name: "Retry saved comment" }).tap()
      await draft.waitFor()
      assert.equal(await draft.inputValue(), "Lost reply note")
      assert.equal(calls.length, 1, "restoring the envelope does not send until Post")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      assert.equal(calls.length, 2)
      assert.deepEqual([calls[1].operation, calls[1].operationID, calls[1].receipt, calls[1].text, calls[1].anchor],
        [calls[0].operation, calls[0].operationID, calls[0].receipt, calls[0].text, calls[0].anchor])
      await own.tap()
      assert.equal(await page.locator("#own-comments button").count(), 1)
      assert.match(await page.locator("#own-comments button").textContent(), /Sent/)
      const rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      assert.equal(rows[0].row.commentID, "31")
      assert.equal(rows[0].row.pending, undefined)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} lost edit reply survives reload and retries the same operation`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4000)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const calls = []
      let editAttempts = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          calls.push(write)
          if (write.operation === "edit" && ++editAttempts === 1) return route.abort("failed")
          return route.fulfill({ json: { status: "current", commentID: "42",
            revision: write.operation === "create" ? 1 : 2, createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Anchor spot</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      await page.getByRole("textbox", { name: "Comment on the whole page" }).fill("Original words")
      await page.getByRole("button", { name: "Post comment" }).tap()
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      await own.tap()
      await page.getByRole("button", { name: /Original words/ }).tap()
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      await page.getByRole("textbox", { name: "Edit comment" }).fill("Edited once")
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await page.getByText("Could not save changes. Your draft is still here.", { exact: true }).waitFor()
      assert.equal(calls.length, 2)
      assert.equal(calls[1].operation, "edit")
      await page.reload()
      await own.waitFor()
      await own.tap()
      const pending = page.getByRole("button", { name: /Edited once/ })
      assert.match(await pending.textContent(), /Not saved yet/)
      await pending.tap()
      assert.equal(await page.getByText("Not saved yet", { exact: true }).isVisible(), true)
      assert.equal(await page.getByText("Edited once", { exact: true }).isVisible(), true)
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await page.getByText("Saved", { exact: true }).waitFor()
      assert.equal(calls.length, 3)
      assert.deepEqual([calls[2].operation, calls[2].operationID, calls[2].receipt, calls[2].commentID, calls[2].expectedRevision, calls[2].text],
        [calls[1].operation, calls[1].operationID, calls[1].receipt, calls[1].commentID, calls[1].expectedRevision, calls[1].text])
      const rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      assert.equal(rows[0].row.text, "Edited once")
      assert.equal(rows[0].row.revision, 2)
      assert.equal(rows[0].row.pending, undefined)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} older server without commentWrites keeps saved rows read-only and posts legacy`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4000)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const key = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
      const receipt = "b".repeat(64)
      const storageKey = ownRow(ownPrefix(named, base), key)
      const oldRow = { key, receipt, text: "Old saved comment", commentID: "7", revision: 1, createdAt: "2026-12-30T13:00:00.000Z" }
      await page.addInitScript(({ storageKey, value }) => {
        try { localStorage.setItem(storageKey, value) } catch {}
      }, { storageKey, value: JSON.stringify(oldRow) })
      const writes = [], legacy = []
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant",
        } })
        if (url === base + "/__unbound/comment-write") { writes.push(request.postDataJSON()); return route.abort() }
        if (url === base + "/__unbound/comment") {
          legacy.push(request.postDataJSON())
          return route.fulfill(named ? { status: 204 } : { status: 200, json: {} })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Spot</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      await own.tap()
      const row = page.getByRole("button", { name: /Old saved comment/ })
      await row.waitFor()
      assert.match(await row.textContent(), /Sent/)
      assert.match(await row.textContent(), /Whole page/)
      await row.tap()
      assert.equal(await page.getByRole("button", { name: "Edit", exact: true }).isDisabled(), true)
      assert.equal(await page.getByRole("button", { name: "Delete", exact: true }).isDisabled(), true)
      await page.getByRole("button", { name: "Close sent comment" }).tap()
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      await page.getByRole("textbox", { name: "Comment on the whole page" }).fill("Legacy post")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      assert.equal(writes.length, 0, "missing capability does not use the new write endpoint")
      assert.equal(legacy.length, 1)
      assert.equal(legacy[0].text, "Legacy post")
      assert.match(legacy[0].idempotencyKey, /^[0-9a-f-]{36}$/)
      assert.equal(legacy[0].receipt, undefined)
      assert.equal(legacy[0].release, release)
      assert.equal(legacy[0].scope, named ? "grant" : undefined)
      const rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1, "a legacy post has no browser receipt and is not added to Your comments")
      assert.equal(rows[0].row.text, "Old saved comment")
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} refused create and edit keep the draft, row and exact operation`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4000)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let createAttempt = 0, editAttempt = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation === "create") {
            createAttempt++
            if (createAttempt === 1) return route.fulfill({ status: 429 })
            if (createAttempt === 2) return route.fulfill({ status: 403 })
            if (createAttempt === 3) return route.fulfill({ json: { status: "current", commentID: "9", revision: 2,
              createdAt: "2026-12-30T13:00:00.000Z" } })
            return route.fulfill({ json: { status: "current", commentID: "9", revision: 1,
              createdAt: "2026-12-30T13:00:00.000Z" } })
          }
          editAttempt++
          if (editAttempt === 1) return route.fulfill({ status: 500 })
          return route.fulfill({ json: { status: "current", commentID: "9", revision: 2,
            createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Spot</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      const draft = page.getByRole("textbox", { name: "Comment on the whole page" })
      await draft.fill("Keep my words until confirmed")
      const post = page.getByRole("button", { name: "Post comment" })
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      const unsent = page.getByText("Could not confirm delivery. Your draft is still here. Try Post again.", { exact: true })
      await post.tap()
      await unsent.waitFor()
      assert.equal(await draft.inputValue(), "Keep my words until confirmed")
      await own.waitFor()
      await own.tap()
      assert.match(await page.getByRole("button", { name: /Keep my words/ }).textContent(), /Not saved yet/)
      await page.getByRole("button", { name: "Close sent comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), true)
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).count(), 0)
      await own.tap()
      await page.getByRole("button", { name: /Keep my words/ }).tap()
      await page.getByRole("button", { name: "Retry saved comment" }).tap()
      await draft.waitFor()
      assert.equal(await draft.inputValue(), "Keep my words until confirmed")
      await post.tap()
      await unsent.waitFor()
      await post.tap()
      await unsent.waitFor()
      assert.equal(writes.filter(call => call.operation === "create").length, 3)
      assert.equal(new Set(writes.filter(call => call.operation === "create").map(call => call.operationID)).size, 1)
      assert.equal(new Set(writes.filter(call => call.operation === "create").map(call => call.receipt)).size, 1)
      assert.match(writes[0].receipt, /^[0-9a-f]{64}$/)
      await post.tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      assert.equal(writes.filter(call => call.operation === "create").length, 4)
      assert.equal(new Set(writes.filter(call => call.operation === "create").map(call => call.operationID)).size, 1)
      assert.equal(new Set(writes.filter(call => call.operation === "create").map(call => call.receipt)).size, 1)
      await own.tap()
      await page.getByRole("button", { name: /Keep my words/ }).tap()
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      assert.equal(await page.getByRole("textbox", { name: "Edit comment" }).isVisible(), true)
      await page.getByRole("textbox", { name: "Edit comment" }).fill("Edited despite refusals")
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await page.getByText("Could not save changes. Your draft is still here.", { exact: true }).waitFor()
      assert.equal(await page.getByRole("textbox", { name: "Edit comment" }).inputValue(), "Edited despite refusals")
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await page.getByText("Saved", { exact: true }).waitFor()
      const edits = writes.filter(call => call.operation === "edit")
      assert.equal(edits.length, 2)
      assert.deepEqual([edits[1].operationID, edits[1].receipt, edits[1].commentID, edits[1].expectedRevision, edits[1].text],
        [edits[0].operationID, edits[0].receipt, edits[0].commentID, edits[0].expectedRevision, edits[0].text])
      const rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      assert.equal(rows[0].row.text, "Edited despite refusals")
      assert.equal(rows[0].row.pending, undefined)
      assert.equal(rows[0].row.revision, 2)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} delete 404 clears only after a fresh same-grant v2 status`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4000)
      await page.addInitScript(() => {
        const timeout = window.setTimeout.bind(window)
        window.setTimeout = (fn, delay, ...args) => timeout(fn, delay >= 6400 && delay <= 6600 ? 40 : delay, ...args)
      })
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let statusMode = "v2", afterDelete = "v2", deleteAttempts = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant",
          commentWrites: statusMode === "v2" ? 2 : 1,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation === "create") return route.fulfill({ json: { status: "current", commentID: "55",
            revision: 1, createdAt: "2026-12-30T13:00:00.000Z" } })
          deleteAttempts++
          statusMode = afterDelete
          if (deleteAttempts === 1) return route.fulfill({ status: 404, headers: { "X-Unbound-Comment-Write": "2" } })
          return route.fulfill({ json: { status: "deleted", commentID: "55", revision: 2 } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Beacon</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      const frame = page.frameLocator("#artifact")
      await frame.getByRole("button", { name: "Beacon" }).tap()
      await page.getByRole("textbox", { name: "Add comment" }).fill("Confirmed delete")
      await page.getByRole("button", { name: "Post comment" }).tap()
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      const pin = frame.locator("[data-unbound-guest-pin]")
      await pin.tap()
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await page.getByText("Comment deleted.", { exact: true }).waitFor()
      assert.equal(deleteAttempts, 1, "confirmAbsent clears without a second delete request")
      assert.equal((await ownStorage(page, named, base)).length, 0)
      assert.equal(await own.isVisible(), false)
      assert.equal(await pin.count(), 0)

      // A second row where the 404 is followed only by v1 status is preserved and retried later.
      writes.length = 0
      statusMode = "v2"; afterDelete = "v1"; deleteAttempts = 0
      await page.getByRole("button", { name: "Add comment" }).tap()
      await frame.getByRole("button", { name: "Beacon" }).tap()
      await page.getByRole("textbox", { name: "Add comment" }).fill("Second delete")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await own.waitFor()
      await pin.tap()
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await page.getByText("Could not delete the comment. It is still here.", { exact: true }).waitFor()
      assert.equal(deleteAttempts, 1)
      let rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      assert.equal(rows[0].row.pending.operation, "delete")
      assert.equal(rows[0].row.pending.failed, true)
      assert.equal(rows[0].row.pending.retryable, true)
      await pin.waitFor({ state: "visible" })
      assert.equal(await pin.isVisible(), true, "failure restores the pin")
      const preservedDelete = writes.filter(call => call.operation === "delete")[0]
      statusMode = "v2"; afterDelete = "v2"; deleteAttempts = 0
      await page.reload()
      await page.getByText("Comment deleted.", { exact: true }).waitFor()
      const deletes = writes.filter(call => call.operation === "delete")
      assert.equal(deletes.length, 2)
      assert.deepEqual([deletes[1].operationID, deletes[1].receipt, deletes[1].commentID, deletes[1].expectedRevision],
        [preservedDelete.operationID, preservedDelete.receipt, preservedDelete.commentID, preservedDelete.expectedRevision])
      rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 0)
      assert.equal(await page.frameLocator("#artifact").locator("[data-unbound-guest-pin]").count(), 0)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} Undo restores its pin, keeps focus and leaving retries only the same delete`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4000)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const calls = []
      let visits = 0, deleteCalls = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") {
          visits++
          return route.fulfill({ contentType: "text/html", body: html })
        }
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          calls.push(write)
          if (write.operation === "create") return route.fulfill({ json: { status: "current", commentID: "61",
            revision: 1, createdAt: "2026-12-30T13:00:00.000Z" } })
          if (++deleteCalls === 1) return route.abort("failed")
          return route.fulfill({ json: { status: "deleted", commentID: "61", revision: 2 } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Beacon</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      const frame = page.frameLocator("#artifact")
      await frame.getByRole("button", { name: "Beacon" }).tap()
      await page.getByRole("textbox", { name: "Add comment" }).fill("The beacon next to the pool")
      await page.getByRole("button", { name: "Post comment" }).tap()
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      const pin = frame.locator("[data-unbound-guest-pin]")
      await pin.tap()
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await pin.waitFor({ state: "hidden" })
      const undo = page.getByRole("button", { name: "Undo", exact: true })
      await undo.waitFor()
      assert.equal(await undo.evaluate(el => el === document.activeElement), true, "Delete moves focus to Undo")
      await undo.tap()
      await pin.waitFor({ state: "visible" })
      assert.equal(calls.filter(call => call.operation === "delete").length, 0, "Undo never sends a delete")
      assert.equal(await page.evaluate(() => document.activeElement?.id), "add", "undo restores focus to Add comment")
      await pin.tap()
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await pin.waitFor({ state: "hidden" })
      await undo.waitFor()
      await page.reload()
      await page.getByText("Comment deleted.", { exact: true }).waitFor()
      assert.equal(visits, 2)
      const deletes = calls.filter(call => call.operation === "delete")
      assert.equal(deletes.length, 2, "one keepalive leave and one next-visit retry")
      for (const d of deletes) {
        assert.deepEqual([d.operationID, d.commentID, d.receipt, d.expectedRevision, d.scope],
          [deletes[0].operationID, "61", calls[0].receipt, 1, named ? "grant" : undefined])
        assert.equal(d.text, undefined)
        assert.equal(d.anchor, undefined)
      }
      assert.match(deletes[0].operationID, /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/)
      assert.equal(await own.isVisible(), false)
      assert.equal(await page.frameLocator("#artifact").locator("[data-unbound-guest-pin]").count(), 0, "reload invents no pin")
      assert.equal((await ownStorage(page, named, base)).length, 0)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} delete retries once and keeps the row until manual retry succeeds`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4000)
      await page.addInitScript(() => {
        const timeout = window.setTimeout.bind(window)
        window.setTimeout = (fn, delay, ...args) => {
          let fast = false
          try { fast = Boolean(localStorage.getItem("fixture-fast-delete")) } catch {}
          return timeout(fn, fast && delay >= 6400 && delay <= 6600 ? 40 : delay, ...args)
        }
      })
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let deleteCalls = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation === "create") return route.fulfill({ json: { status: "current", commentID: "70",
            revision: 1, createdAt: "2026-12-30T13:00:00.000Z" } })
          if (++deleteCalls <= 2) return route.abort("failed")
          return route.fulfill({ json: { status: "deleted", commentID: "70", revision: 2 } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Beacon</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      const frame = page.frameLocator("#artifact")
      await frame.getByRole("button", { name: "Beacon" }).tap()
      await page.getByRole("textbox", { name: "Add comment" }).fill("Bounded retry")
      await page.getByRole("button", { name: "Post comment" }).tap()
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      const pin = frame.locator("[data-unbound-guest-pin]")
      await pin.tap()
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await page.getByRole("button", { name: "Undo", exact: true }).waitFor()
      await page.reload()
      await page.getByText("Could not delete the comment. It is still here.", { exact: true }).waitFor()
      assert.equal(deleteCalls, 2)
      let rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      assert.equal(rows[0].row.pending.operation, "delete")
      assert.equal(rows[0].row.pending.retryTaken, true)
      assert.equal(rows[0].row.pending.failed, true)
      await page.reload()
      await page.waitForTimeout(350)
      assert.equal(deleteCalls, 2, "a failed automatic retry is not repeated on the next visit")
      rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      await own.waitFor()
      await own.tap()
      const row = page.getByRole("button", { name: /Bounded retry/ })
      assert.match(await row.textContent(), /Not deleted yet/)
      await row.tap()
      assert.equal(await page.getByText("Not deleted yet", { exact: true }).isVisible(), true)
      const manualDelete = page.getByRole("button", { name: "Delete", exact: true })
      assert.equal(await manualDelete.isEnabled(), true)
      await page.evaluate(() => localStorage.setItem("fixture-fast-delete", "1"))
      await manualDelete.tap()
      await page.getByText("Comment deleted.", { exact: true }).waitFor()
      assert.equal(deleteCalls, 3)
      const deletes = writes.filter(call => call.operation === "delete")
      for (const d of deletes) {
        assert.deepEqual([d.operationID, d.commentID, d.receipt, d.expectedRevision],
          [deletes[0].operationID, "70", writes[0].receipt, 1])
      }
      rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 0)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} comments off disables own actions and preserves a held delete`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4000)
      await page.addInitScript(() => {
        const timeout = window.setTimeout.bind(window)
        window.setTimeout = (fn, delay, ...args) => timeout(fn, delay >= 6400 && delay <= 6600 ? 250 : delay, ...args)
      })
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let allowComments = true
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          return route.fulfill({ json: { status: "current", commentID: "80", revision: 1,
            createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Beacon</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      const frame = page.frameLocator("#artifact")
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await page.getByRole("button", { name: "Add comment" }).tap()
      await frame.getByRole("button", { name: "Beacon" }).tap()
      await page.getByRole("textbox", { name: "Add comment" }).fill("Keep me when off")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await own.waitFor()
      allowComments = false
      const paused = page.waitForResponse(response => response.url() === base + "/__unbound/status")
      await page.evaluate(() => document.dispatchEvent(new Event("visibilitychange")))
      await paused
      await page.waitForTimeout(50)
      await own.tap()
      await page.getByRole("button", { name: /Keep me when off/ }).tap()
      assert.equal(await page.getByRole("button", { name: "Edit", exact: true }).isDisabled(), true)
      assert.equal(await page.getByRole("button", { name: "Delete", exact: true }).isDisabled(), true)
      await page.getByRole("button", { name: "Close sent comment" }).tap()
      allowComments = true
      const resumed = page.waitForResponse(response => response.url() === base + "/__unbound/status")
      await page.evaluate(() => document.dispatchEvent(new Event("visibilitychange")))
      await resumed
      await page.waitForTimeout(50)
      const pin = frame.locator("[data-unbound-guest-pin]")
      await pin.tap()
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      allowComments = false
      await page.evaluate(() => document.dispatchEvent(new Event("visibilitychange")))
      await page.getByText("Could not delete the comment. It is still here.", { exact: true }).waitFor()
      assert.equal(writes.filter(call => call.operation === "delete").length, 0, "disabled comments send no delete")
      assert.equal(await pin.isVisible(), true, "the held delete restores its pin")
      const rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      assert.equal(rows[0].row.pending.operation, "delete")
      assert.equal(rows[0].row.pending.failed, true)
      assert.equal(rows[0].row.text, "Keep me when off")
      assert.equal(writes.length, 1, "only the original create was sent")
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} stopped link or removed guest preserves browser rows`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4000)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let gone = false
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") {
          if (gone) {
            if (named) return route.fulfill({ json: { allowComments: true, release, csrf: "csrf",
              viewer: "another-guest", scope: "grant", commentWrites: 2 } })
            return route.fulfill({ status: 404 })
          }
          return route.fulfill({ json: {
            allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
          } })
        }
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          return route.fulfill({ json: { status: "current", commentID: "90", revision: 1,
            createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Beacon</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.frameLocator("#artifact").getByRole("button", { name: "Beacon" }).tap()
      await page.getByRole("textbox", { name: "Add comment" }).fill("Preserved across removal")
      await page.getByRole("button", { name: "Post comment" }).tap()
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      gone = true
      await page.evaluate(() => document.dispatchEvent(new Event("visibilitychange")))
      await page.getByText("This link is no longer available.", { exact: true }).waitFor()
      assert.equal(await page.locator("#artifact").count(), 0)
      assert.equal(await own.isVisible(), false)
      const rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      assert.equal(rows[0].row.text, "Preserved across removal")
      assert.equal(writes.length, 1, "removal sends no edit or delete")
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} dark tweaks brighten the pin and quiet the disabled send without changing light or layout`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4000)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      await page.emulateMedia({ colorScheme: "light" })
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Anchor spot</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      const frame = page.frameLocator("#artifact")
      const post = page.getByRole("button", { name: "Post comment" })
      const cancel = page.getByRole("button", { name: "Close comment" })
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      await post.waitFor()
      const styleOf = locator => locator.evaluate(el => {
        const { backgroundColor, color, opacity } = getComputedStyle(el)
        return { backgroundColor, color, opacity }
      })
      const lightSend = await styleOf(post)
      const lightBoxes = [await post.boundingBox(), await cancel.boundingBox(), await page.locator("#comment").boundingBox()]
      assert.deepEqual(lightSend, { backgroundColor: "rgb(26, 25, 24)", color: "rgb(255, 255, 255)", opacity: "0.55" })
      await page.getByRole("button", { name: "Close comment" }).tap()
      await page.getByRole("button", { name: "Add comment" }).tap()
      await frame.getByRole("button", { name: "Anchor spot" }).tap()
      const marker = frame.locator("[data-unbound-guest-pin]")
      const dot = marker.locator("path"), stem = marker.locator("span")
      await dot.waitFor({ state: "attached" })
      assert.equal(await dot.getAttribute("fill"), "#a73f1a")
      assert.equal(await dot.getAttribute("stroke"), "white")
      assert.equal(await stem.evaluate(el => getComputedStyle(el).backgroundColor), "rgb(167, 63, 26)")
      await page.emulateMedia({ colorScheme: "dark" })
      await page.waitForTimeout(150)
      assert.equal(await dot.getAttribute("fill"), "#ed906a")
      assert.equal(await dot.getAttribute("stroke"), "#212121")
      assert.equal(await stem.evaluate(el => getComputedStyle(el).backgroundColor), "rgb(237, 144, 106)")
      await page.getByRole("button", { name: "Close comment" }).tap()
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      await post.waitFor()
      const darkSend = await styleOf(post)
      const darkBoxes = [await post.boundingBox(), await cancel.boundingBox(), await page.locator("#comment").boundingBox()]
      assert.deepEqual(darkSend, { backgroundColor: "rgb(40, 40, 40)", color: "rgb(244, 243, 241)", opacity: "0.45" })
      assert.deepEqual(darkBoxes, lightBoxes, "dark styling does not change layout")
      const contrast = (a, b) => {
        const lum = value => {
          const [r, g, b] = value.match(/\w\w/g).map(hex => parseInt(hex, 16) / 255)
            .map(v => v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4)
          return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        const [hi, lo] = [lum(a), lum(b)].sort((x, y) => y - x)
        return (hi + 0.05) / (lo + 0.05)
      }
      assert.ok(contrast("#ed906a", "#0c0c0c") > 4.5)
      assert.ok(contrast("#ed906a", "#0c0c0c") > contrast("#a73f1a", "#0c0c0c") * 2)
      assert.ok(contrast("#212121", "#ffffff") > 10)
    } finally { await browser.close() }
  })
}


test("without Web Locks a reloaded visit does not automatically retry a pending delete", { skip: !dependency }, async () => {
  const { webkit } = createRequire(import.meta.url)(dependency)
  const browser = await webkit.launch()
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
    page.setDefaultTimeout(4000)
    await page.addInitScript(() => {
      try { Object.defineProperty(navigator, "locks", { value: undefined, configurable: true }) } catch {}
    })
    const host = "https://guest.example", doc = "https://content.example/page", release = guestRelease
    const writes = []
    let deleteCalls = 0
    await page.route("**/*", async route => {
      const request = route.request(), url = request.url()
      if (url === host + "/") return route.fulfill({ contentType: "text/html", body: shellPage("test", doc, release) })
      if (url === host + "/__unbound/status") return route.fulfill({ json: {
        allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
      } })
      if (url === host + "/__unbound/comment-write") {
        const write = request.postDataJSON()
        writes.push(write)
        if (write.operation === "create") return route.fulfill({ json: { status: "current", commentID: "71",
          revision: 1, createdAt: "2026-12-30T13:00:00.000Z" } })
        deleteCalls++
        return route.abort("failed")
      }
      if (url === doc) return route.fulfill({ contentType: "text/html", body:
        `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Beacon</button></body>` })
      return route.abort()
    })
    await page.goto(host + "/")
    assert.equal(await page.evaluate(() => navigator.locks), undefined)
    await page.getByRole("button", { name: "Add comment" }).tap()
    const frame = page.frameLocator("#artifact")
    await frame.getByRole("button", { name: "Beacon" }).tap()
    await page.getByRole("textbox", { name: "Add comment" }).fill("No lock retry")
    await page.getByRole("button", { name: "Post comment" }).tap()
    const own = page.getByRole("button", { name: "Your comments", exact: true })
    await own.waitFor()
    const pin = frame.locator("[data-unbound-guest-pin]")
    await pin.tap()
    await page.getByRole("button", { name: "Delete", exact: true }).tap()
    await page.getByRole("button", { name: "Undo", exact: true }).waitFor()
    await page.reload()
    await page.waitForTimeout(350)
    assert.equal(deleteCalls, 1, "the next visit does not send a retry without locks")
    const rows = await ownStorage(page, false, host)
    assert.equal(rows.length, 1)
    assert.equal(rows[0].row.pending.operation, "delete")
    await own.waitFor()
    await own.tap()
    assert.match(await page.getByRole("button", { name: /No lock retry/ }).textContent(), /Not deleted yet/)
    assert.equal(await page.frameLocator("#artifact").locator("[data-unbound-guest-pin]").count(), 0)
  } finally { await browser.close() }
})

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} erasing an Edit or lost create draft cannot move or add a pin`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4000)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let creates = 0, lostAttempts = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation === "edit") return route.fulfill({ json: { status: "current", commentID: write.commentID,
            revision: write.expectedRevision + 1, createdAt: "2026-12-30T13:00:00.000Z" } })
          creates++
          if (creates === 1) return route.fulfill({ json: { status: "current", commentID: "14", revision: 1,
            createdAt: "2026-12-30T13:00:00.000Z" } })
          if (creates === 2 && ++lostAttempts === 1) return route.abort("failed")
          return route.fulfill({ json: { status: "current", commentID: "15", revision: 1,
            createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body>
            <button style="position:absolute;left:40px;top:40px">First spot</button>
            <button style="position:absolute;left:140px;top:40px">Second spot</button>
            <button style="position:absolute;left:240px;top:40px">Third spot</button>
            <button style="position:absolute;left:40px;top:240px">Other spot</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      const frame = page.frameLocator("#artifact")
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await page.getByRole("button", { name: "Add comment" }).tap()
      await frame.getByRole("button", { name: "First spot" }).tap()
      await page.getByRole("textbox", { name: "Add comment" }).fill("Original own comment")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await own.waitFor()
      const pins = frame.locator("[data-unbound-guest-pin]")
      assert.equal(await pins.count(), 1)
      await own.tap()
      await page.getByRole("button", { name: /Original own comment/ }).tap()
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      const editField = page.getByRole("textbox", { name: "Edit comment" })
      await editField.fill("")
      const originalPin = await pins.first().elementHandle()
      const beforeEditTap = await pins.first().boundingBox()
      await frame.getByRole("button", { name: "Other spot" }).tap()
      assert.equal(await pins.count(), 1)
      assert.equal(await originalPin.evaluate(el => el.isConnected), true)
      const afterEditTap = await pins.first().boundingBox()
      assert.ok(Math.abs(afterEditTap.x - beforeEditTap.x) < 1 && Math.abs(afterEditTap.y - beforeEditTap.y) < 1)
      let rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      assert.equal(rows[0].row.text, "Original own comment")
      assert.equal(rows[0].row.pending, undefined)
      assert.equal(rows[0].row.receipt, writes[0].receipt)
      await editField.fill("Edited own comment")
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await page.getByText("Saved", { exact: true }).waitFor()
      assert.equal(writes.filter(call => call.operation === "create").length, 1)
      assert.equal(writes.filter(call => call.operation === "edit").length, 1)
      assert.deepEqual([writes[1].operationID !== undefined, writes[1].receipt, writes[1].commentID, writes[1].expectedRevision],
        [true, writes[0].receipt, "14", 1])
      await page.getByRole("button", { name: "Close sent comment" }).tap()
      await page.getByRole("button", { name: "Add comment" }).tap()
      await frame.getByRole("button", { name: "Third spot" }).tap()
      const draft = page.getByRole("textbox", { name: "Add comment" })
      await draft.fill("Lost create draft")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Could not confirm delivery. Your draft is still here. Try Post again.", { exact: true }).waitFor()
      assert.equal(await pins.count(), 2)
      const lostPin = frame.getByRole("button", { name: "Open comment 2" })
      const lostElement = await lostPin.elementHandle()
      const beforeLostTap = await lostPin.boundingBox()
      const failedCreate = writes.filter(call => call.operation === "create").at(-1)
      rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 2)
      const pending = rows.find(entry => entry.row.text === "Lost create draft")
      assert.equal(pending.row.pending.operation, "create")
      assert.equal(pending.row.receipt, failedCreate.receipt)
      assert.equal(pending.row.release, release)
      await draft.fill("")
      await frame.getByRole("button", { name: "Other spot" }).tap()
      assert.equal(await pins.count(), 2)
      assert.equal(await lostElement.evaluate(el => el.isConnected), true)
      const afterLostTap = await lostPin.boundingBox()
      assert.ok(Math.abs(afterLostTap.x - beforeLostTap.x) < 1 && Math.abs(afterLostTap.y - beforeLostTap.y) < 1)
      rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 2)
      assert.equal(rows.find(entry => entry.row.text === "Lost create draft").row.receipt, failedCreate.receipt)
      assert.equal(writes.filter(call => call.operation === "create").length, 2, "tapping the page sends no extra create")
      await draft.fill("Lost create draft")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      const createsNow = writes.filter(call => call.operation === "create")
      assert.equal(createsNow.length, 3)
      assert.deepEqual([createsNow[2].operationID, createsNow[2].receipt, createsNow[2].text, createsNow[2].anchor],
        [createsNow[1].operationID, createsNow[1].receipt, createsNow[1].text, createsNow[1].anchor])
      rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 2)
      assert.equal(rows.find(entry => entry.row.commentID === "15").row.pending, undefined)
      assert.equal(rows.find(entry => entry.row.commentID === "15").row.release, release)
      assert.equal(await pins.count(), 2)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} mixed release keeps unproven rows read-only while an earlier pending delete dispatches on the same active link`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4000)
      await page.addInitScript(() => {
        const add = window.addEventListener.bind(window)
        window.addEventListener = function(type, listener, ...options) {
          if (type === "pagehide") return
          return add(type, listener, ...options)
        }
      })
      const base = shellBase(named), doc = "https://content.example/fixture"
      const firstRelease = guestRelease, secondRelease = "22222222-2222-4222-8222-222222222222"
      let release = firstRelease
      const html = () => named
        ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let nextID = 40
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html() })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation === "create") return route.fulfill({ json: { status: "current", commentID: String(nextID++),
            revision: 1, createdAt: "2026-12-30T13:00:00.000Z" } })
          if (write.operation === "delete") return route.fulfill({ status: 404, headers: { "X-Unbound-Comment-Write": "2" } })
          return route.fulfill({ json: { status: "current", commentID: write.commentID,
            revision: write.expectedRevision + 1, createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><p>Fixture</p></body>` })
        return route.abort()
      })
      const prefix = ownPrefix(named, base)
      await page.goto(base + "/")
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      for (const text of ["Older saved row", "Older held delete"]) {
        await page.getByRole("button", { name: "Add comment" }).tap()
        await page.getByRole("button", { name: "Comment on the whole page" }).tap()
        await page.getByRole("textbox", { name: "Comment on the whole page" }).fill(text)
        await page.getByRole("button", { name: "Post comment" }).tap()
        await own.waitFor()
      }
      await own.tap()
      await page.getByRole("button", { name: /Older held delete/ }).tap()
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await page.getByRole("button", { name: "Undo", exact: true }).waitFor()
      let rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 2)
      assert.ok(rows.every(entry => entry.row.release === firstRelease))
      const held = rows.find(entry => entry.row.text === "Older held delete")
      assert.equal(held.row.pending.operation, "delete")
      assert.equal(held.row.pending.release, firstRelease)
      const heldStorageKey = ownRow(prefix, held.key)
      held.row.pending.dueAt = Date.now() - 100
      const legacyKey = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
      const legacy = { key: legacyKey, receipt: "d".repeat(64), text: "Unproven older row",
        commentID: "9", revision: 1, createdAt: "2026-12-30T12:00:00.000Z" }
      await page.evaluate(({ heldStorageKey, heldRow, legacyKey, legacy, legacyStorageKey }) => {
        localStorage.setItem(heldStorageKey, JSON.stringify(heldRow))
        localStorage.setItem(legacyStorageKey, JSON.stringify(legacy))
      }, { heldStorageKey, heldRow: held.row, legacyKey, legacy, legacyStorageKey: ownRow(prefix, legacyKey) })
      const savedBefore = rows.find(entry => entry.row.text === "Older saved row").row
      release = secondRelease
      writes.length = 0
      await page.reload()
      await page.getByText("Comment deleted.", { exact: true }).waitFor()
      const deleteWrites = writes.filter(call => call.operation === "delete")
      assert.equal(deleteWrites.length, 1, "the earlier pending delete dispatches on the same active link")
      assert.deepEqual([deleteWrites[0].commentID, deleteWrites[0].release, deleteWrites[0].expectedRevision],
        ["41", firstRelease, 1])
      await own.waitFor()
      await own.tap()
      const listText = await page.locator("#own-comments").textContent()
      assert.match(listText, /Older saved row/)
      assert.match(listText, /Unproven older row/)
      assert.doesNotMatch(listText, /Older held delete/)
      rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 2)
      assert.equal(rows.find(entry => entry.key === savedBefore.key).row.text, "Older saved row")
      assert.equal(rows.find(entry => entry.key === savedBefore.key).row.release, firstRelease)
      const note = "Saved before release tracking. Edit and delete are unavailable."
      await page.getByRole("button", { name: /Older saved row/ }).tap()
      assert.equal(await page.getByRole("region", { name: "Your sent comment" }).textContent(), "Older saved row")
      assert.equal(await page.getByRole("button", { name: "Edit", exact: true }).isEnabled(), true)
      assert.equal(await page.getByRole("button", { name: "Delete", exact: true }).isEnabled(), true)
      await page.getByRole("button", { name: "Close sent comment" }).tap()
      await own.tap()
      await page.getByRole("button", { name: /Unproven older row/ }).tap()
      assert.equal(await page.getByRole("region", { name: "Your sent comment" }).textContent(), "Unproven older row")
      assert.equal(await page.getByText(note, { exact: true }).isVisible(), true)
      assert.equal(await page.getByRole("button", { name: "Edit", exact: true }).isDisabled(), true)
      assert.equal(await page.getByRole("button", { name: "Delete", exact: true }).isDisabled(), true)
      assert.equal(writes.filter(call => call.operation === "delete").length, 1)
      rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 2)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} fresh reload without pagehide schedules one retry at the remaining Undo deadline`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(5000)
      await page.addInitScript(() => {
        const add = window.addEventListener.bind(window)
        window.addEventListener = function(type, listener, ...options) {
          if (type === "pagehide") return
          return add(type, listener, ...options)
        }
      })
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const deletes = [], deleteTimes = []
      let createCalls = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          if (write.operation === "create") {
            createCalls++
            return route.fulfill({ json: { status: "current", commentID: "91", revision: 1,
              createdAt: "2026-12-30T13:00:00.000Z" } })
          }
          deletes.push(write)
          deleteTimes.push(Date.now())
          return route.fulfill({ json: { status: "deleted", commentID: "91", revision: 2 } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Beacon</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      const frame = page.frameLocator("#artifact")
      await frame.getByRole("button", { name: "Beacon" }).tap()
      await page.getByRole("textbox", { name: "Add comment" }).fill("Deadline retry")
      await page.getByRole("button", { name: "Post comment" }).tap()
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      await frame.locator("[data-unbound-guest-pin]").tap()
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await page.getByRole("button", { name: "Undo", exact: true }).waitFor()
      const rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      const staged = rows[0]
      assert.equal(staged.row.pending.operation, "delete")
      assert.equal(staged.row.release, release)
      assert.equal(staged.row.pending.release, release)
      const dueAt = Date.now() + 1200
      staged.row.pending.dueAt = dueAt
      await page.evaluate(({ key, value }) => localStorage.setItem(key, JSON.stringify(value)),
        { key: ownRow(ownPrefix(named, base), staged.key), value: staged.row })
      await page.reload()
      await own.waitFor()
      await page.waitForTimeout(350)
      assert.equal(deletes.length, 0, "no mutation before the persisted deadline")
      assert.ok(Date.now() < dueAt)
      await page.getByText("Comment deleted.", { exact: true }).waitFor()
      assert.equal(deletes.length, 1)
      assert.ok(deleteTimes[0] >= dueAt - 50, "retry happens at or after dueAt")
      const retry = deletes[0]
      assert.deepEqual([retry.operation, retry.operationID, retry.commentID, retry.receipt, retry.expectedRevision, retry.release, retry.scope],
        ["delete", staged.row.pending.operationID, "91", staged.row.receipt, 1, release, named ? "grant" : undefined])
      assert.equal(createCalls, 1, "the scheduled retry does not rearm a new window or create")
      assert.equal((await ownStorage(page, named, base)).length, 0)
      assert.equal(await own.isVisible(), false)
      assert.equal(await frame.locator("[data-unbound-guest-pin]").count(), 0)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} fresh reload retry failure restores the held delete row and its actions`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(5000)
      await page.addInitScript(() => {
        const add = window.addEventListener.bind(window)
        window.addEventListener = function(type, listener, ...options) {
          if (type === "pagehide") return
          return add(type, listener, ...options)
        }
      })
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      let deleteCalls = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          if (write.operation === "create") return route.fulfill({ json: { status: "current", commentID: "92", revision: 1,
            createdAt: "2026-12-30T13:00:00.000Z" } })
          deleteCalls++
          return route.abort("failed")
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Beacon</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      const frame = page.frameLocator("#artifact")
      await frame.getByRole("button", { name: "Beacon" }).tap()
      await page.getByRole("textbox", { name: "Add comment" }).fill("Failing scheduled retry")
      await page.getByRole("button", { name: "Post comment" }).tap()
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      await frame.locator("[data-unbound-guest-pin]").tap()
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await page.getByRole("button", { name: "Undo", exact: true }).waitFor()
      const rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      const staged = rows[0]
      const dueAt = Date.now() + 600
      staged.row.pending.dueAt = dueAt
      await page.evaluate(({ key, value }) => localStorage.setItem(key, JSON.stringify(value)),
        { key: ownRow(ownPrefix(named, base), staged.key), value: staged.row })
      await page.reload()
      await own.waitFor()
      await page.getByText("Could not delete the comment. It is still here.", { exact: true }).waitFor()
      assert.equal(deleteCalls, 1)
      const remaining = await ownStorage(page, named, base)
      assert.equal(remaining.length, 1)
      assert.equal(remaining[0].row.pending.operation, "delete")
      assert.equal(remaining[0].row.pending.failed, true)
      await own.tap()
      const row = page.getByRole("button", { name: /Failing scheduled retry/ })
      assert.match(await row.textContent(), /Not deleted yet/)
      await row.tap()
      assert.equal(await page.getByRole("region", { name: "Your sent comment" }).textContent(), "Failing scheduled retry")
      assert.equal(await page.getByRole("button", { name: "Delete", exact: true }).isEnabled(), true)
      assert.equal(await frame.locator("[data-unbound-guest-pin]").count(), 0, "reload still invents no pin")
    } finally { await browser.close() }
  })
}

test("named fresh reload retry verifies the same grant before dispatching", { skip: !dependency }, async () => {
  const { webkit } = createRequire(import.meta.url)(dependency)
  const browser = await webkit.launch()
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
    page.setDefaultTimeout(5000)
    await page.addInitScript(() => {
      const add = window.addEventListener.bind(window)
      window.addEventListener = function(type, listener, ...options) {
        if (type === "pagehide") return
        return add(type, listener, ...options)
      }
    })
    const base = shellBase(true), doc = "https://content.example/fixture", release = guestRelease
    const html = namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
    let viewer = "guest", deleteCalls = 0
    await page.route("**/*", async route => {
      const request = route.request(), url = request.url()
      if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
      if (url === base + "/__unbound/status") return route.fulfill({ json: {
        allowComments: true, release, csrf: "csrf", viewer, scope: "grant", commentWrites: 2,
      } })
      if (url === base + "/__unbound/comment-write") {
        const write = request.postDataJSON()
        if (write.operation === "create") return route.fulfill({ json: { status: "current", commentID: "93", revision: 1,
          createdAt: "2026-12-30T13:00:00.000Z" } })
        deleteCalls++
        return route.fulfill({ json: { status: "deleted", commentID: "93", revision: 2 } })
      }
      if (url === doc) return route.fulfill({ contentType: "text/html", body:
        `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Beacon</button></body>` })
      return route.abort()
    })
    await page.goto(base + "/")
    await page.getByRole("button", { name: "Add comment" }).tap()
    const frame = page.frameLocator("#artifact")
    await frame.getByRole("button", { name: "Beacon" }).tap()
    await page.getByRole("textbox", { name: "Add comment" }).fill("Grant changed before due")
    await page.getByRole("button", { name: "Post comment" }).tap()
    const own = page.getByRole("button", { name: "Your comments", exact: true })
    await own.waitFor()
    await frame.locator("[data-unbound-guest-pin]").tap()
    await page.getByRole("button", { name: "Delete", exact: true }).tap()
    await page.getByRole("button", { name: "Undo", exact: true }).waitFor()
    const rows = await ownStorage(page, true, base)
    assert.equal(rows.length, 1)
    const staged = rows[0]
    staged.row.pending.dueAt = Date.now() + 600
    await page.evaluate(({ key, value }) => localStorage.setItem(key, JSON.stringify(value)),
      { key: ownRow(ownPrefix(true, base), staged.key), value: staged.row })
    await page.reload()
    await own.waitFor()
    await page.waitForTimeout(120)
    viewer = "another-guest"
    await page.getByText("This link is no longer available.", { exact: true }).waitFor()
    assert.equal(deleteCalls, 0, "a changed grant never dispatches the pending delete")
    const remaining = await ownStorage(page, true, base)
    assert.equal(remaining.length, 1)
    assert.equal(remaining[0].row.pending.operation, "delete")
    assert.equal(remaining[0].row.pending.release, release)
    assert.equal(remaining[0].row.release, release)
    assert.equal(await frame.locator("[data-unbound-guest-pin]").count(), 0)
  } finally { await browser.close() }
})

test("two tabs scheduling the same persisted Undo deadline claim only one retry", { skip: !dependency }, async () => {
  const { webkit } = createRequire(import.meta.url)(dependency)
  const browser = await webkit.launch()
  try {
    const context = await browser.newContext({ viewport: { width: 390, height: 844 }, hasTouch: true })
    const host = "https://guest.example", doc = "https://content.example/fixture", release = guestRelease
    const html = shellPage("test", doc, release)
    let deleteCalls = 0
    const deleteTimes = []
    const rowKey = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
    const deleteID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
    const storageKey = ownRow(ownPrefix(false, host), rowKey)
    const baseRow = {
      key: rowKey, receipt: "a".repeat(64), release, text: "Two tab deadline",
      commentID: "94", revision: 1, createdAt: "2026-12-30T13:00:00.000Z",
      pending: { operation: "delete", operationID: deleteID, release, expectedRevision: 1, dueAt: 0 },
    }
    await context.addInitScript(({ storageKey, row }) => {
      const add = window.addEventListener.bind(window)
      window.addEventListener = function(type, listener, ...options) {
        if (type === "pagehide") return
        return add(type, listener, ...options)
      }
      localStorage.setItem(storageKey, JSON.stringify(row))
    }, { storageKey, row: baseRow })
    let statusCount = 0, dueAt
    let bothReadyResolve
    const bothReady = new Promise(resolve => { bothReadyResolve = resolve })
    let preparedResolve
    const prepared = new Promise(resolve => { preparedResolve = resolve })
    await context.route("**/*", async route => {
      const request = route.request(), url = request.url()
      if (url === host + "/") return route.fulfill({ contentType: "text/html", body: html })
      if (url === host + "/__unbound/status") {
        statusCount++
        if (statusCount === 2) bothReadyResolve()
        await prepared
        return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
      }
      if (url === host + "/__unbound/comment-write") {
        const write = request.postDataJSON()
        if (write.operation === "delete") {
          deleteCalls++
          deleteTimes.push(Date.now())
          return route.fulfill({ json: { status: "deleted", commentID: "94", revision: 2 } })
        }
        return route.fulfill({ status: 500 })
      }
      if (url === doc) return route.fulfill({ contentType: "text/html", body:
        `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Beacon</button></body>` })
      return route.abort()
    })
    const page1 = await context.newPage()
    page1.setDefaultTimeout(5000)
    const page2 = await context.newPage()
    page2.setDefaultTimeout(5000)
    const navigation = Promise.all([page1.goto(host + "/"), page2.goto(host + "/")])
    await bothReady
    // Both tabs have loaded and asked for status before the deadline starts.
    dueAt = Date.now() + 2000
    await page1.evaluate(({ storageKey, baseRow, dueAt }) => {
      localStorage.setItem(storageKey, JSON.stringify({ ...baseRow, pending: { ...baseRow.pending, dueAt } }))
    }, { storageKey, baseRow, dueAt })
    preparedResolve()
    await navigation
    for (const page of [page1, page2]) await page.getByRole("button", { name: "Your comments", exact: true }).waitFor()
    assert.equal(deleteCalls, 0, "neither tab mutates before dueAt")
    assert.ok(Date.now() < dueAt, "both tabs were ready before the deadline started")
    await Promise.race([
      page1.getByText("Comment deleted.", { exact: true }).waitFor(),
      page2.getByText("Comment deleted.", { exact: true }).waitFor(),
    ])
    assert.equal(deleteCalls, 1, "Web Locks lets only one tab claim the retry")
    assert.ok(deleteTimes[0] >= dueAt - 50)
    assert.equal((await ownStorage(page1, false, host)).length, 0)
    await context.close()
  } finally { await browser.close() }
})

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} scheduled delete retry whose status check fails before POST holds the exact row for manual retry`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(6000)
      await page.addInitScript(() => {
        const add = window.addEventListener.bind(window)
        window.addEventListener = function(type, listener, ...options) {
          if (type === "pagehide") return
          return add(type, listener, ...options)
        }
        const timeout = window.setTimeout.bind(window)
        window.setTimeout = (fn, delay, ...args) => {
          let fast = false
          try { fast = Boolean(localStorage.getItem("fixture-fast-delete")) } catch {}
          return timeout(fn, fast && delay >= 6400 && delay <= 6600 ? 30 : delay, ...args)
        }
      })
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let deleteCalls = 0, statusCalls = 0, failStatus = false
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") {
          statusCalls++
          if (failStatus) return route.abort("failed")
          return route.fulfill({ json: {
            allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
          } })
        }
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation === "create") return route.fulfill({ json: { status: "current", commentID: "95",
            revision: 1, createdAt: "2026-12-30T13:00:00.000Z" } })
          deleteCalls++
          return route.fulfill({ json: { status: "deleted", commentID: "95", revision: 2 } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Beacon</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      const frame = page.frameLocator("#artifact")
      await frame.getByRole("button", { name: "Beacon" }).tap()
      await page.getByRole("textbox", { name: "Add comment" }).fill("Verify before delete")
      await page.getByRole("button", { name: "Post comment" }).tap()
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      await frame.locator("[data-unbound-guest-pin]").tap()
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await page.getByRole("button", { name: "Undo", exact: true }).waitFor()
      const rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      const staged = rows[0], snapshot = structuredClone(staged.row.pending)
      staged.row.pending.dueAt = Date.now() + 2000
      await page.evaluate(({ key, value }) => localStorage.setItem(key, JSON.stringify(value)),
        { key: ownRow(ownPrefix(named, base), staged.key), value: staged.row })
      await page.reload()
      await own.waitFor()
      const callsAfterLoad = statusCalls
      failStatus = true
      await page.getByText("Could not delete the comment. It is still here.", { exact: true }).waitFor()
      assert.equal(deleteCalls, 0, "a failed pre-dispatch verification sends no delete")
      assert.ok(statusCalls > callsAfterLoad)
      await page.waitForTimeout(300)
      assert.equal(deleteCalls, 0, "the visit's single automatic attempt is not repeated")
      const heldRows = await ownStorage(page, named, base)
      assert.equal(heldRows.length, 1)
      const heldPending = heldRows[0].row.pending
      assert.equal(heldPending.operation, "delete")
      assert.equal(heldPending.operationID, snapshot.operationID, "the operation nonce is unchanged")
      assert.equal(heldPending.receipt === undefined, true)
      assert.equal(heldRows[0].row.receipt, staged.row.receipt)
      assert.equal(heldPending.expectedRevision, snapshot.expectedRevision)
      assert.equal(heldPending.failed, true)
      assert.equal(heldPending.retryable, true)
      assert.equal(heldPending.sending, undefined)
      assert.equal(heldPending.retryTaken, undefined, "pre-POST verification failure does not spend the retry claim")
      await own.tap()
      await page.getByRole("button", { name: /Verify before delete/ }).tap()
      assert.equal(await page.getByText("Not deleted yet", { exact: true }).isVisible(), true)
      const manualDelete = page.getByRole("button", { name: "Delete", exact: true })
      assert.equal(await manualDelete.isEnabled(), true, "the held row remains manually retryable")
      failStatus = false
      await page.evaluate(() => localStorage.setItem("fixture-fast-delete", "1"))
      await manualDelete.tap()
      await page.getByText("Comment deleted.", { exact: true }).waitFor()
      assert.equal(deleteCalls, 1)
      const deletes = writes.filter(call => call.operation === "delete")
      assert.equal(deletes.length, 1)
      assert.deepEqual([deletes[0].operationID, deletes[0].commentID, deletes[0].receipt, deletes[0].expectedRevision, deletes[0].release],
        [snapshot.operationID, "95", staged.row.receipt, 1, release])
      assert.equal((await ownStorage(page, named, base)).length, 0)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} without Web Locks an expired pending delete is held locally and stays manually retryable`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(6000)
      await page.addInitScript(() => {
        try { Object.defineProperty(navigator, "locks", { value: undefined, configurable: true }) } catch {}
        const add = window.addEventListener.bind(window)
        window.addEventListener = function(type, listener, ...options) {
          if (type === "pagehide") return
          return add(type, listener, ...options)
        }
        const timeout = window.setTimeout.bind(window)
        window.setTimeout = (fn, delay, ...args) => {
          let fast = false
          try { fast = Boolean(localStorage.getItem("fixture-fast-delete")) } catch {}
          return timeout(fn, fast && delay >= 6400 && delay <= 6600 ? 30 : delay, ...args)
        }
      })
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let deleteCalls = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation === "create") return route.fulfill({ json: { status: "current", commentID: "96",
            revision: 1, createdAt: "2026-12-30T13:00:00.000Z" } })
          deleteCalls++
          return route.fulfill({ json: { status: "deleted", commentID: "96", revision: 2 } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Beacon</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      assert.equal(await page.evaluate(() => navigator.locks), undefined)
      await page.getByRole("button", { name: "Add comment" }).tap()
      const frame = page.frameLocator("#artifact")
      await frame.getByRole("button", { name: "Beacon" }).tap()
      await page.getByRole("textbox", { name: "Add comment" }).fill("No lock held delete")
      await page.getByRole("button", { name: "Post comment" }).tap()
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      await frame.locator("[data-unbound-guest-pin]").tap()
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await page.getByRole("button", { name: "Undo", exact: true }).waitFor()
      const rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      const staged = rows[0], snapshot = structuredClone(staged.row.pending)
      staged.row.pending.dueAt = Date.now() + 700
      await page.evaluate(({ key, value }) => localStorage.setItem(key, JSON.stringify(value)),
        { key: ownRow(ownPrefix(named, base), staged.key), value: staged.row })
      await page.reload()
      await own.waitFor()
      await page.getByText("Could not delete the comment. It is still here.", { exact: true }).waitFor()
      assert.equal(deleteCalls, 0, "no automatic dispatch occurs without Web Locks")
      const heldRows = await ownStorage(page, named, base)
      assert.equal(heldRows.length, 1)
      const heldPending = heldRows[0].row.pending
      assert.equal(heldPending.operation, "delete")
      assert.equal(heldPending.operationID, snapshot.operationID, "the held operation keeps its nonce")
      assert.equal(heldPending.expectedRevision, snapshot.expectedRevision)
      assert.equal(heldPending.failed, true)
      assert.equal(heldPending.retryable, true)
      assert.equal(heldPending.retryTaken, undefined, "no automatic retry claim was advanced without locks")
      assert.equal(heldRows[0].row.receipt, staged.row.receipt)
      await page.waitForTimeout(300)
      assert.equal(deleteCalls, 0)
      await own.tap()
      await page.getByRole("button", { name: /No lock held delete/ }).tap()
      assert.equal(await page.getByText("Not deleted yet", { exact: true }).isVisible(), true)
      const manualDelete = page.getByRole("button", { name: "Delete", exact: true })
      assert.equal(await manualDelete.isEnabled(), true)
      await page.evaluate(() => localStorage.setItem("fixture-fast-delete", "1"))
      await manualDelete.tap()
      await page.getByText("Comment deleted.", { exact: true }).waitFor()
      assert.equal(deleteCalls, 1)
      const deletes = writes.filter(call => call.operation === "delete")
      assert.equal(deletes.length, 1)
      assert.deepEqual([deletes[0].operationID, deletes[0].commentID, deletes[0].receipt, deletes[0].expectedRevision, deletes[0].release],
        [snapshot.operationID, "96", staged.row.receipt, 1, release])
      assert.equal((await ownStorage(page, named, base)).length, 0)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} no-lock expired pending delete stays untouched when the link is stale, removed or comments are off`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const secondRelease = "22222222-2222-4222-8222-222222222222"
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      for (const mode of ["stale", "removed", "off"]) {
        const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
        page.setDefaultTimeout(4000)
        await page.addInitScript(() => {
          try { Object.defineProperty(navigator, "locks", { value: undefined, configurable: true }) } catch {}
          const add = window.addEventListener.bind(window)
          window.addEventListener = function(type, listener, ...options) {
            if (type === "pagehide") return
            return add(type, listener, ...options)
          }
        })
        const writes = []
        let serverMode = "ok"
        await page.route("**/*", async route => {
          const request = route.request(), url = request.url()
          if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
          if (url === base + "/__unbound/status") {
            if (serverMode === "removed") {
              if (named) return route.fulfill({ json: { allowComments: true, release, csrf: "csrf",
                viewer: "another-guest", scope: "grant", commentWrites: 2 } })
              return route.fulfill({ status: 404 })
            }
            if (serverMode === "stale") return route.fulfill({ json: {
              allowComments: true, release: secondRelease, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
            } })
            if (serverMode === "off") return route.fulfill({ json: {
              allowComments: false, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
            } })
            return route.fulfill({ json: {
              allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
            } })
          }
          if (url === base + "/__unbound/comment-write") {
            writes.push(request.postDataJSON())
            return route.fulfill({ json: { status: "deleted", commentID: "97", revision: 2 } })
          }
          if (url === doc) return route.fulfill({ contentType: "text/html", body:
            `<!doctype html><head>${guestPlacementHTML}</head><body><p>Fixture</p></body>` })
          return route.abort()
        })
        const initialStatus = page.waitForResponse(response => response.url() === base + "/__unbound/status")
        await page.goto(base + "/")
        await initialStatus
        await page.waitForTimeout(50)
        const prefix = ownPrefix(named, base)
        const key = crypto.randomUUID(), operationID = crypto.randomUUID()
        const stored = { key, receipt: "a".repeat(64), text: "Held across " + mode, release,
          commentID: "97", revision: 1, createdAt: "2026-12-30T13:00:00.000Z",
          pending: { operation: "delete", operationID, release, expectedRevision: 1, dueAt: Date.now() - 100 } }
        await page.evaluate(({ storageKey, stored }) => localStorage.setItem(storageKey, JSON.stringify(stored)),
          { storageKey: ownRow(prefix, key), stored })
        serverMode = mode
        await page.reload()
        await page.waitForTimeout(350)
        assert.equal(writes.length, 0, mode + " must not dispatch a pending delete")
        const rows = await ownStorage(page, named, base)
        assert.equal(rows.length, 1, mode + " keeps the local row")
        assert.equal(rows[0].row.pending.operation, "delete")
        assert.equal(rows[0].row.pending.operationID, operationID)
        assert.equal(rows[0].row.pending.expectedRevision, 1)
        assert.equal(rows[0].row.pending.dueAt, stored.pending.dueAt)
        if (mode === "stale") {
          assert.equal(rows[0].row.pending.failed, true, "stale but active same-grant pending delete is held")
          assert.equal(rows[0].row.pending.retryable, true)
        } else {
          assert.equal(rows[0].row.pending.failed, undefined, mode + " does not convert the pending row to a failure")
          assert.notEqual(await page.locator("#notice").textContent(), "Could not delete the comment. It is still here.")
        }
        assert.equal(rows[0].row.pending.retryTaken, undefined)
        assert.equal(rows[0].row.receipt, stored.receipt)
        await page.close()
      }
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} earlier comments stay mutable across a new release on same active link or grant`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4500)
      const base = shellBase(named), doc = "https://content.example/fixture"
      const firstRelease = guestRelease, secondRelease = "22222222-2222-4222-8222-222222222222"
      let release = firstRelease, statusRelease = firstRelease
      const html = () => named
        ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html() })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release: statusRelease, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation === "create") return route.fulfill({ json: { status: "current", commentID: "101",
            revision: 1, createdAt: "2026-12-30T13:00:00.000Z" } })
          if (write.operation === "edit") return route.fulfill({ json: { status: "current", commentID: "101",
            revision: write.expectedRevision + 1, createdAt: "2026-12-30T13:00:00.000Z" } })
          return route.fulfill({ json: { status: "deleted", commentID: "101", revision: write.expectedRevision + 1 } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Anchor spot</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      const frame = page.frameLocator("#artifact")
      await frame.getByRole("button", { name: "Anchor spot" }).tap()
      await page.getByRole("textbox", { name: "Add comment" }).fill("Earlier comment")
      await page.getByRole("button", { name: "Post comment" }).tap()
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      const original = (await ownStorage(page, named, base))[0].row
      assert.equal(original.release, firstRelease)
      const originalAnchor = original.anchor
      // Owner publishes a new release while this tab is still open.
      statusRelease = secondRelease
      const refreshed = page.waitForResponse(response => response.url() === base + "/__unbound/status")
      await page.evaluate(() => document.dispatchEvent(new Event("visibilitychange")))
      await refreshed
      await page.waitForTimeout(50)
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), false, "new creates wait for the current version")
      await own.tap()
      await page.getByRole("button", { name: /Earlier comment/ }).tap()
      assert.equal(await page.getByText("Saved on an earlier release. Edit and delete are unavailable.", { exact: true }).isVisible(), false)
      assert.equal(await page.getByRole("button", { name: "Edit", exact: true }).isEnabled(), true)
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      await page.getByRole("textbox", { name: "Edit comment" }).fill("Edited across release")
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await page.getByText("Saved", { exact: true }).waitFor()
      assert.deepEqual([writes[1].operation, writes[1].release, writes[1].commentID, writes[1].expectedRevision, writes[1].text],
        ["edit", firstRelease, "101", 1, "Edited across release"])
      let rows = await ownStorage(page, named, base)
      assert.equal(rows[0].row.release, firstRelease)
      assert.equal(rows[0].row.anchor.label, originalAnchor.label)
      assert.deepEqual(rows[0].row.anchor, originalAnchor)
      assert.equal(rows[0].row.revision, 2)
      // A reloaded current-version shell can still delete the earlier row with its original release.
      release = secondRelease
      await page.reload()
      await own.waitFor()
      await own.tap()
      await page.getByRole("button", { name: /Edited across release/ }).tap()
      assert.equal(await page.getByRole("button", { name: "Delete", exact: true }).isEnabled(), true)
      await page.evaluate(() => {
        const original = window.setTimeout.bind(window)
        window.setTimeout = (fn, delay, ...args) => original(fn, delay >= 6400 && delay <= 6600 ? 30 : delay, ...args)
      })
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await page.getByText("Comment deleted.", { exact: true }).waitFor({ timeout: 4500 })
      assert.deepEqual([writes[2].operation, writes[2].release, writes[2].commentID, writes[2].expectedRevision],
        ["delete", firstRelease, "101", 2])
      rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 0)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} old uncertain create stays a held draft and Add starts a fresh current-release draft`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4500)
      const base = shellBase(named), doc = "https://content.example/fixture"
      const firstRelease = guestRelease, secondRelease = "22222222-2222-4222-8222-222222222222"
      let release = firstRelease, legacyCalls = 0
      const html = () => named
        ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let creates = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html() })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation === "create" && ++creates === 1) return route.abort("failed")
          return route.fulfill({ json: { status: "current", commentID: "202", revision: 1,
            createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === base + "/__unbound/comment") { legacyCalls++; return route.abort() }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><p>Fixture</p></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      await page.getByRole("textbox", { name: "Comment on the whole page" }).fill("Held old draft")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Could not confirm delivery. Your draft is still here. Try Post again.", { exact: true }).waitFor()
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      const oldRow = (await ownStorage(page, named, base))[0].row
      assert.equal(oldRow.release, firstRelease)
      assert.equal(oldRow.pending.operation, "create")
      release = secondRelease
      await page.reload()
      await own.waitFor()
      await page.waitForTimeout(150)
      assert.equal(writes.filter(call => call.operation === "create").length, 1, "reload does not resend the held draft")
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), true)
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).count(), 0)
      await own.tap()
      const held = page.getByRole("button", { name: /Held old draft/ })
      assert.match(await held.textContent(), /Held draft/)
      await held.tap()
      assert.equal(await page.getByRole("region", { name: "Your sent comment" }).textContent(), "Held old draft")
      assert.equal(await page.getByText("Held draft from an earlier release. Start a new comment to post it.", { exact: true }).isVisible(), true)
      assert.equal(await page.getByRole("button", { name: "Retry saved comment" }).count(), 0)
      await page.getByRole("button", { name: "Close sent comment" }).tap()
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      const draft = page.getByRole("textbox", { name: "Comment on the whole page" })
      assert.equal(await draft.inputValue(), "")
      await draft.fill("Fresh second release")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      const createsNow = writes.filter(call => call.operation === "create")
      assert.equal(createsNow.length, 2)
      assert.equal(createsNow[1].text, "Fresh second release")
      assert.equal(createsNow[1].release, secondRelease)
      assert.notEqual(createsNow[1].operationID, oldRow.pending.operationID)
      assert.notEqual(createsNow[1].receipt, oldRow.receipt)
      assert.equal(legacyCalls, 0)
      const rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 2)
      assert.equal(rows.find(entry => entry.key === oldRow.key).row.pending.operation, "create")
      assert.equal(rows.find(entry => entry.key === oldRow.key).row.release, firstRelease)
      assert.equal(rows.find(entry => entry.row.commentID === "202").row.release, secondRelease)
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), true)
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).count(), 0)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} failed edit keeps its envelope, alternate draft and free Add, with a path back`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4500)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let nextID = 300, edits = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation === "create") return route.fulfill({ json: { status: "current", commentID: String(nextID++),
            revision: 1, createdAt: "2026-12-30T13:00:00.000Z" } })
          if (++edits === 1) return route.fulfill({ status: 429 })
          return route.fulfill({ json: { status: "current", commentID: write.commentID,
            revision: write.expectedRevision + 1, createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><p>Fixture</p></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      for (const text of ["Saved words", "Alternate base"]) {
        await page.getByRole("button", { name: "Add comment" }).tap()
        await page.getByRole("button", { name: "Comment on the whole page" }).tap()
        await page.getByRole("textbox", { name: "Comment on the whole page" }).fill(text)
        await page.getByRole("button", { name: "Post comment" }).tap()
        await own.waitFor()
      }
      await own.tap()
      await page.getByRole("button", { name: /Saved words/ }).tap()
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      await page.getByRole("textbox", { name: "Edit comment" }).fill("First attempt")
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await page.getByText("Could not save changes. Your draft is still here.", { exact: true }).waitFor()
      let row = (await ownStorage(page, named, base)).find(entry => entry.row.commentID === "300").row
      const failedEdit = writes.at(-1)
      assert.equal(row.pending.operation, "edit")
      assert.equal(row.pending.operationID, failedEdit.operationID)
      assert.equal(row.pending.text, "First attempt")
      await page.getByRole("button", { name: "Close comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), true, "failed edit does not monopolize Add")
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).count(), 0)
      // Different words are kept as an alternate draft without replacing the uncertain edit envelope.
      await own.tap()
      await page.getByRole("button", { name: /First attempt/ }).tap()
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      await page.getByRole("textbox", { name: "Edit comment" }).fill("Alternate words")
      const beforeAlternate = writes.length
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await page.getByText("Kept as a draft. Retry the earlier edit before saving different words.", { exact: true }).waitFor()
      assert.equal(writes.length, beforeAlternate, "different words do not replace or resend the uncertain envelope")
      row = (await ownStorage(page, named, base)).find(entry => entry.row.commentID === "300").row
      assert.equal(row.pending.text, "First attempt")
      assert.equal(row.pending.operationID, failedEdit.operationID)
      assert.equal(row.draft, "Alternate words")
      await page.getByRole("button", { name: "Close comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), true)
      await own.tap()
      const alternateRow = page.getByRole("button", { name: /First attempt/ })
      assert.match(await alternateRow.textContent(), /Alternate words/)
      await alternateRow.tap()
      await page.getByRole("button", { name: "Retry saved edit" }).tap()
      assert.equal(await page.getByRole("textbox", { name: "Edit comment" }).inputValue(), "First attempt")
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await page.getByText("Saved", { exact: true }).waitFor()
      const retryEdit = writes.at(-1)
      assert.deepEqual([retryEdit.operation, retryEdit.operationID, retryEdit.receipt, retryEdit.text, retryEdit.expectedRevision],
        ["edit", failedEdit.operationID, failedEdit.receipt, "First attempt", 1])
      row = (await ownStorage(page, named, base)).find(entry => entry.row.commentID === "300").row
      assert.equal(row.text, "First attempt")
      assert.equal(row.pending, undefined)
      assert.equal(row.draft, "Alternate words")
      // Add still starts a fresh comment while that alternate draft remains on its own row.
      await page.getByRole("button", { name: "Close sent comment" }).tap()
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      await page.getByRole("textbox", { name: "Comment on the whole page" }).fill("Another fresh row")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      assert.equal((await ownStorage(page, named, base)).length, 3)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} clean closed Edit leaves Add alone while clearing keeps a real edit draft without moving the pin`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4500)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          return route.fulfill({ json: { status: "current", commentID: "310",
            revision: write.operation === "create" ? 1 : 2, createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Anchor spot</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      const frame = page.frameLocator("#artifact")
      await frame.getByRole("button", { name: "Anchor spot" }).tap()
      await page.getByRole("textbox", { name: "Add comment" }).fill("Keep my pin")
      await page.getByRole("button", { name: "Post comment" }).tap()
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      const pin = frame.locator("[data-unbound-guest-pin]")
      await pin.tap()
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      await page.getByRole("button", { name: "Close comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), true)
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).count(), 0, "a clean closed Edit is not a draft")
      await pin.tap()
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      const field = page.getByRole("textbox", { name: "Edit comment" })
      await field.fill("")
      await page.getByRole("button", { name: "Close comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).isVisible(), true, "clearing text keeps the edit draft")
      assert.equal(await pin.count(), 1)
      const pinHandle = await pin.elementHandle()
      const target = frame.getByRole("button", { name: "Anchor spot" })
      const beforePin = await pin.boundingBox(), beforeTarget = await target.boundingBox()
      const relative = { dx: beforePin.x - beforeTarget.x, dy: beforePin.y - beforeTarget.y }
      await page.getByRole("button", { name: "Resume draft" }).tap()
      assert.equal(await field.inputValue(), "")
      await target.tap()
      assert.equal(await pin.count(), 1)
      assert.equal(await pinHandle.evaluate(el => el.isConnected), true, "clearing text keeps the same pin")
      const afterPin = await pin.boundingBox(), afterTarget = await target.boundingBox()
      assert.ok(Math.abs(afterPin.x - afterTarget.x - relative.dx) < 1 && Math.abs(afterPin.y - afterTarget.y - relative.dy) < 1,
        "clearing text never moves the old pin")
      assert.equal(writes.length, 1)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} Delete with a pending edit preserves it through Undo and refusal, and 409 revision waits for a deliberate second Delete`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(5500)
      await page.addInitScript(() => {
        const timeout = window.setTimeout.bind(window)
        window.setTimeout = (fn, delay, ...args) => {
          let fast = false
          try { fast = Boolean(localStorage.getItem("fixture-fast-delete")) } catch {}
          return timeout(fn, fast && delay >= 6400 && delay <= 6600 ? 30 : delay, ...args)
        }
      })
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let deleteMode = "undo", editAttempts = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation === "create") return route.fulfill({ json: { status: "current", commentID: "401",
            revision: 1, createdAt: "2026-12-30T13:00:00.000Z" } })
          if (write.operation === "edit") {
            if (++editAttempts === 1) return route.fulfill({ status: 429 })
            return route.fulfill({ json: { status: "current", commentID: "401",
              revision: write.expectedRevision + 1, createdAt: "2026-12-30T13:00:00.000Z" } })
          }
          if (deleteMode === "refuse") return route.fulfill({ status: 429 })
          if (deleteMode === "conflict") return route.fulfill({ status: 409, json: { revision: 2 } })
          return route.fulfill({ json: { status: "deleted", commentID: "401", revision: write.expectedRevision + 1 } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Anchor spot</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      const frame = page.frameLocator("#artifact")
      await frame.getByRole("button", { name: "Anchor spot" }).tap()
      await page.getByRole("textbox", { name: "Add comment" }).fill("Delete edit base")
      await page.getByRole("button", { name: "Post comment" }).tap()
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      await own.tap()
      await page.getByRole("button", { name: /Delete edit base/ }).tap()
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      await page.getByRole("textbox", { name: "Edit comment" }).fill("Pending edit words")
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await page.getByText("Could not save changes. Your draft is still here.", { exact: true }).waitFor()
      const failedEdit = writes.at(-1)
      await page.getByRole("button", { name: "Close comment" }).tap()
      // Undo restores the suspended pending edit unchanged.
      await own.tap()
      await page.getByRole("button", { name: /Pending edit words/ }).tap()
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await page.getByRole("button", { name: "Undo", exact: true }).tap()
      assert.equal(await page.getByText("Comment restored.", { exact: true }).isVisible(), true)
      let row = (await ownStorage(page, named, base))[0].row
      assert.equal(row.pending.operation, "edit")
      assert.equal(row.pending.operationID, failedEdit.operationID)
      assert.equal(row.pending.text, "Pending edit words")
      assert.equal(writes.filter(call => call.operation === "delete").length, 0)
      // Refusal restores the pending edit rather than leaving Delete in the way.
      await own.tap()
      await page.getByRole("button", { name: /Pending edit words/ }).tap()
      deleteMode = "refuse"
      await page.evaluate(() => localStorage.setItem("fixture-fast-delete", "1"))
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await page.getByText("Could not delete the comment. It is still here.", { exact: true }).waitFor()
      assert.equal(writes.filter(call => call.operation === "delete").length, 1)
      assert.deepEqual([writes.at(-1).expectedRevision, writes.at(-1).release, writes.at(-1).commentID], [1, release, "401"])
      row = (await ownStorage(page, named, base))[0].row
      assert.equal(row.pending.operation, "edit")
      assert.equal(row.pending.operationID, failedEdit.operationID)
      // Stale DELETE 409 {revision} requires a second deliberate Delete.
      await own.tap()
      await page.getByRole("button", { name: /Pending edit words/ }).tap()
      assert.equal(await page.getByRole("button", { name: "Edit", exact: true }).isEnabled(), true)
      await page.getByRole("button", { name: "Close sent comment" }).tap()
      await own.tap()
      await page.getByRole("button", { name: /Pending edit words/ }).tap()
      deleteMode = "conflict"
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await page.getByText("This comment changed. Delete again to remove it.", { exact: true }).waitFor()
      const deletesAfterConflict = writes.filter(call => call.operation === "delete")
      assert.equal(deletesAfterConflict.length, 2)
      assert.equal(deletesAfterConflict[1].expectedRevision, 1)
      await page.waitForTimeout(300)
      assert.equal(writes.filter(call => call.operation === "delete").length, 2, "no automatic rebase or dispatch on conflict")
      row = (await ownStorage(page, named, base))[0].row
      assert.equal(row.pending.operation, "edit")
      assert.equal(row.pending.operationID, failedEdit.operationID, "the pending edit is preserved through conflict")
      assert.equal(row.conflictRevision, 2)
      deleteMode = "ok"
      await own.tap()
      await page.getByRole("button", { name: /Pending edit words/ }).tap()
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await page.getByText("Comment deleted.", { exact: true }).waitFor()
      const deletes = writes.filter(call => call.operation === "delete")
      assert.equal(deletes.length, 3)
      assert.deepEqual([deletes[2].expectedRevision, deletes[2].release, deletes[2].commentID], [2, release, "401"])
      assert.equal((await ownStorage(page, named, base)).length, 0)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} fresh create falls back to legacy only before v2 sends and reuses the staged UUID`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      // 1) Storage getter throws: a fresh create uses the legacy endpoint.
      {
        const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
        page.setDefaultTimeout(4500)
        await page.addInitScript(() => {
          Object.defineProperty(window, "localStorage", { configurable: true,
            get() { throw new DOMException("denied", "SecurityError") } })
        })
        const writes = [], legacy = []
        await page.route("**/*", async route => {
          const request = route.request(), url = request.url()
          if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
          if (url === base + "/__unbound/status") return route.fulfill({ json: {
            allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
          } })
          if (url === base + "/__unbound/comment-write") { writes.push(request.postDataJSON()); return route.abort() }
          if (url === base + "/__unbound/comment") {
            legacy.push(request.postDataJSON())
            return route.fulfill(named ? { status: 204 } : { status: 200, json: {} })
          }
          if (url === doc) return route.fulfill({ contentType: "text/html", body:
            `<!doctype html><head>${guestPlacementHTML}</head><body><p>Fixture</p></body>` })
          return route.abort()
        })
        await page.goto(base + "/")
        await page.getByRole("button", { name: "Add comment" }).tap()
        await page.getByRole("button", { name: "Comment on the whole page" }).tap()
        await page.getByRole("textbox", { name: "Comment on the whole page" }).fill("No storage write")
        await page.getByRole("button", { name: "Post comment" }).tap()
        await page.getByText("Sent to the sharer", { exact: true }).waitFor()
        assert.equal(writes.length, 0)
        assert.equal(legacy.length, 1)
        assert.equal(legacy[0].text, "No storage write")
        assert.equal(legacy[0].release, release)
        assert.match(legacy[0].idempotencyKey, /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/)
        await page.close()
      }
      // 2) Put succeeded but readback fails: fallback legacy uses that exact staged UUID and cleans the partial row.
      {
        const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
        page.setDefaultTimeout(4500)
        await page.addInitScript(({ prefix }) => {
          const originalSet = Storage.prototype.setItem, originalGet = Storage.prototype.getItem
          let failReads = 0
          Storage.prototype.setItem = function(key, value) {
            originalSet.call(this, key, value)
            if (String(key).startsWith("unbound:guest-comments:")) {
              window.__stagedKey = String(key).split(":").at(-1)
              failReads = 2
              throw new DOMException("put uncertain", "QuotaExceededError")
            }
          }
          Storage.prototype.getItem = function(key) {
            if (failReads > 0 && String(key).includes(String(window.__stagedKey))) {
              failReads--
              throw new DOMException("readback failed", "SecurityError")
            }
            return originalGet.call(this, key)
          }
        }, { prefix: ownPrefix(named, base) })
        const writes = [], legacy = []
        let calls = 0
        await page.route("**/*", async route => {
          const request = route.request(), url = request.url()
          if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
          if (url === base + "/__unbound/status") {
            calls++
            return route.fulfill({ json: {
              allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
            } })
          }
          if (url === base + "/__unbound/comment-write") { writes.push(request.postDataJSON()); return route.abort() }
          if (url === base + "/__unbound/comment") {
            legacy.push(request.postDataJSON())
            return route.fulfill(named ? { status: 204 } : { status: 200, json: {} })
          }
          if (url === doc) return route.fulfill({ contentType: "text/html", body:
            `<!doctype html><head>${guestPlacementHTML}</head><body><p>Fixture</p></body>` })
          return route.abort()
        })
        await page.goto(base + "/")
        await page.evaluate(() => localStorage.setItem("unrelated-nearby", "keep me"))
        await page.getByRole("button", { name: "Add comment" }).tap()
        await page.getByRole("button", { name: "Comment on the whole page" }).tap()
        await page.getByRole("textbox", { name: "Comment on the whole page" }).fill("Partial storage")
        await page.getByRole("button", { name: "Post comment" }).tap()
        await page.getByText("Sent to the sharer", { exact: true }).waitFor()
        const stagedKey = await page.evaluate(() => window.__stagedKey)
        assert.equal(writes.length, 0)
        assert.equal(legacy.length, 1)
        assert.equal(legacy[0].idempotencyKey, stagedKey)
        assert.equal(calls >= 2, true)
        assert.equal(await page.evaluate(() => localStorage.getItem("unrelated-nearby")), "keep me")
        assert.equal((await ownStorage(page, named, base)).length, 0, "the partial staged row is cleaned after legacy success")
        await page.close()
      }
      // 3) After any v2 fetch attempt, capability loss never falls back to legacy.
      {
        const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
        page.setDefaultTimeout(4500)
        let writer = true
        const writes = [], legacy = []
        let creates = 0
        await page.route("**/*", async route => {
          const request = route.request(), url = request.url()
          if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
          if (url === base + "/__unbound/status") return route.fulfill({ json: {
            allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", ...(writer ? { commentWrites: 2 } : {}),
          } })
          if (url === base + "/__unbound/comment-write") {
            const write = request.postDataJSON()
            writes.push(write)
            if (write.operation === "create" && ++creates === 1) return route.abort("failed")
            if (write.operation === "create") return route.fulfill({ json: { status: "current", commentID: "501",
              revision: 1, createdAt: "2026-12-30T13:00:00.000Z" } })
            return route.fulfill({ json: { status: "current", commentID: "501",
              revision: write.expectedRevision + 1, createdAt: "2026-12-30T13:00:00.000Z" } })
          }
          if (url === base + "/__unbound/comment") {
            legacy.push(request.postDataJSON())
            return route.fulfill(named ? { status: 204 } : { status: 200, json: {} })
          }
          if (url === doc) return route.fulfill({ contentType: "text/html", body:
            `<!doctype html><head>${guestPlacementHTML}</head><body><p>Fixture</p></body>` })
          return route.abort()
        })
        await page.goto(base + "/")
        await page.getByRole("button", { name: "Add comment" }).tap()
        await page.getByRole("button", { name: "Comment on the whole page" }).tap()
        await page.getByRole("textbox", { name: "Comment on the whole page" }).fill("Uncertain v2 create")
        await page.getByRole("button", { name: "Post comment" }).tap()
        await page.getByText("Could not confirm delivery. Your draft is still here. Try Post again.", { exact: true }).waitFor()
        writer = false
        await page.getByRole("button", { name: "Post comment" }).tap()
        await page.getByText(/Could not confirm delivery|Could not post/).waitFor()
        assert.equal(legacy.length, 0, "an uncertain v2 fetch is never retried through legacy")
        let rows = await ownStorage(page, named, base)
        assert.equal(rows.length, 1)
        assert.equal(rows[0].row.pending.operation, "create")
        writer = true
        await page.evaluate(() => window.dispatchEvent(new Event("pageshow")))
        await page.waitForFunction(() => !document.querySelector("#post").disabled)
        await page.getByRole("button", { name: "Post comment" }).tap()
        await page.getByText("Sent to the sharer", { exact: true }).waitFor()
        const createsNow = writes.filter(call => call.operation === "create")
        assert.equal(createsNow.length, 2)
        assert.deepEqual([createsNow[1].operationID, createsNow[1].receipt, createsNow[1].text],
          [createsNow[0].operationID, createsNow[0].receipt, createsNow[0].text])
        assert.equal(legacy.length, 0)
        // Editing never falls back to legacy either.
        writer = false
        await page.evaluate(() => document.dispatchEvent(new Event("visibilitychange")))
        await page.waitForTimeout(80)
        await page.getByRole("button", { name: "Your comments", exact: true }).tap()
        await page.getByRole("button", { name: /Uncertain v2 create/ }).tap()
        assert.equal(await page.getByRole("button", { name: "Edit", exact: true }).isDisabled(), true)
        assert.equal(legacy.length, 0)
        await page.close()
      }
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} same-release uncertain create closes aside and explicit retry sends the exact v2 envelope`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4500)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let creates = 0, legacyCalls = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation !== "create") return route.fulfill({ status: 500 })
          creates++
          if (creates === 1) return route.fulfill({ status: 429 })
          if (creates === 2) return route.fulfill({ json: { status: "current", commentID: "100", revision: 1,
            createdAt: "2026-12-30T13:00:00.000Z" } })
          if (creates === 3) return route.abort("failed")
          return route.fulfill({ json: { status: "current", commentID: "101", revision: 1,
            createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === base + "/__unbound/comment") { legacyCalls++; return route.abort() }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><p>Fixture</p></body>` })
        return route.abort()
      })
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      const unsent = page.getByText("Could not confirm delivery. Your draft is still here. Try Post again.", { exact: true })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      await page.getByRole("textbox", { name: "Comment on the whole page" }).fill("First uncertain create")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await unsent.waitFor()
      const first = writes[0]
      let rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      assert.equal(rows[0].row.pending.operation, "create")
      assert.equal(rows[0].row.release, release)
      await page.getByRole("button", { name: "Close comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), true)
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).count(), 0, "closing sets the uncertain create aside")
      // A fresh comment can be started and confirmed without touching the held envelope.
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      await page.getByRole("textbox", { name: "Comment on the whole page" }).fill("Fresh distinct comment")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      assert.equal(writes.length, 2)
      assert.notEqual(writes[1].operationID, first.operationID)
      assert.notEqual(writes[1].receipt, first.receipt)
      // Reload keeps it in the list, never restores it into Add and never resends it.
      await page.reload()
      await own.waitFor()
      await page.waitForTimeout(150)
      assert.equal(writes.length, 2, "reload does not resend the pending create")
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), true)
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).count(), 0)
      await own.tap()
      assert.match(await page.getByRole("button", { name: /First uncertain create/ }).textContent(), /Not saved yet/)
      await page.getByRole("button", { name: /First uncertain create/ }).tap()
      assert.equal(await page.getByRole("region", { name: "Your sent comment" }).textContent(), "First uncertain create")
      await page.getByRole("button", { name: "Retry saved comment" }).tap()
      const field = page.getByRole("textbox", { name: "Comment on the whole page" })
      assert.equal(await field.inputValue(), "First uncertain create")
      assert.equal(writes.length, 2, "restoring the envelope never sends until Post")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await unsent.waitFor()
      assert.equal(writes.length, 3)
      assert.deepEqual([writes[2].operation, writes[2].operationID, writes[2].receipt, writes[2].text, writes[2].release, writes[2].anchor],
        [first.operation, first.operationID, first.receipt, first.text, first.release, first.anchor])
      await page.getByRole("button", { name: "Close comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), true)
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).count(), 0)
      await page.reload()
      await own.waitFor()
      await page.waitForTimeout(150)
      assert.equal(writes.length, 3, "the lost reply is not resent on reload")
      await own.tap()
      await page.getByRole("button", { name: /First uncertain create/ }).tap()
      await page.getByRole("button", { name: "Retry saved comment" }).tap()
      assert.equal(await field.inputValue(), "First uncertain create")
      assert.equal(writes.length, 3)
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      assert.equal(writes.length, 4)
      assert.deepEqual([writes[3].operation, writes[3].operationID, writes[3].receipt, writes[3].text, writes[3].release, writes[3].anchor],
        [first.operation, first.operationID, first.receipt, first.text, first.release, first.anchor])
      assert.match(writes[3].receipt, /^[0-9a-f]{64}$/)
      rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 2)
      assert.equal(rows.find(entry => entry.row.commentID === "101").row.text, "First uncertain create")
      assert.equal(rows.find(entry => entry.row.commentID === "101").row.release, release)
      assert.equal(rows.find(entry => entry.row.commentID === "100").row.text, "Fresh distinct comment")
      assert.equal(legacyCalls, 0)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} alternate text after uncertain create stays distinct and never alters or resends the envelope`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4500)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let creates = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation === "create" && ++creates === 1) return route.abort("failed")
          return route.fulfill({ json: { status: "current", commentID: "120", revision: 1,
            createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><p>Fixture</p></body>` })
        return route.abort()
      })
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      const field = page.getByRole("textbox", { name: "Comment on the whole page" })
      await field.fill("Original uncertain")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Could not confirm delivery. Your draft is still here. Try Post again.", { exact: true }).waitFor()
      const first = writes[0]
      await field.fill("Alternate words to keep")
      await page.getByRole("button", { name: "Close comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), true)
      let rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      assert.equal(rows[0].row.pending.text, "Original uncertain")
      assert.equal(rows[0].row.pending.operationID, first.operationID)
      assert.equal(rows[0].row.receipt, first.receipt)
      assert.equal(rows[0].row.draft, "Alternate words to keep")
      assert.equal(writes.length, 1, "closing alternate words sends nothing")
      await page.reload()
      await own.waitFor()
      await page.waitForTimeout(150)
      assert.equal(writes.length, 1, "reload never resends either version automatically")
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).count(), 0)
      await own.tap()
      const rowButton = page.getByRole("button", { name: /Original uncertain/ })
      const rowText = await rowButton.textContent()
      assert.match(rowText, /Not saved yet/)
      assert.match(rowText, /Draft: Alternate words to keep/)
      await rowButton.tap()
      assert.equal(await page.getByText("Draft: Alternate words to keep.", { exact: true }).isVisible(), true)
      await page.getByRole("button", { name: "Retry saved comment" }).tap()
      assert.equal(await field.inputValue(), "Original uncertain")
      assert.equal(writes.length, 1)
      // The alternate words can be used manually in a fresh comment without touching the old row.
      await page.getByRole("button", { name: "Close comment" }).tap()
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      await field.fill("Alternate words to keep")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      assert.equal(writes.length, 2)
      assert.equal(writes[1].text, "Alternate words to keep")
      assert.notEqual(writes[1].operationID, first.operationID)
      rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 2)
      const held = rows.find(entry => entry.row.text === "Original uncertain").row
      assert.equal(held.pending.operation, "create")
      assert.equal(held.pending.text, "Original uncertain")
      assert.equal(held.pending.operationID, first.operationID)
      assert.equal(held.receipt, first.receipt)
      assert.equal(held.draft, "Alternate words to keep")
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} refresh keeps plain and dirty drafts and original words survive an uncertain edit`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4500)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let edits = 0, statusCalls = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") {
          statusCalls++
          return route.fulfill({ json: {
            allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
          } })
        }
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation === "create") return route.fulfill({ json: { status: "current", commentID: "300",
            revision: 1, createdAt: "2026-12-30T13:00:00.000Z" } })
          if (++edits === 1) return route.fulfill({ status: 429 })
          return route.fulfill({ json: { status: "current", commentID: "300",
            revision: write.expectedRevision + 1, createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><p>Fixture</p></body>` })
        return route.abort()
      })
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      const refresh = async () => {
        const before = statusCalls
        await page.evaluate(() => window.dispatchEvent(new Event("pageshow")))
        for (let i = 0; i < 40 && statusCalls === before; i++) await page.waitForTimeout(25)
        assert.ok(statusCalls > before, "the status refresh completed")
        await page.waitForTimeout(50)
      }
      await page.goto(base + "/")
      // A plain unfinished draft survives a real refresh.
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      const field = page.getByRole("textbox", { name: "Comment on the whole page" })
      await field.fill("Plain unfinished comment")
      await page.getByRole("button", { name: "Close comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).isVisible(), true)
      await refresh()
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).isVisible(), true, "plain draft survives refresh")
      await page.getByRole("button", { name: "Resume draft" }).tap()
      assert.equal(await field.inputValue(), "Plain unfinished comment")
      await field.fill("")
      await page.getByRole("button", { name: "Close comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), true)
      // Create the saved row.
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      await field.fill("Saved words")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      // A dirty Edit survives a real refresh attached to its row.
      await own.tap()
      await page.getByRole("button", { name: /Saved words/ }).tap()
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      await page.getByRole("textbox", { name: "Edit comment" }).fill("Dirty edit words")
      await page.getByRole("button", { name: "Close comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).isVisible(), true)
      await refresh()
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).isVisible(), true, "dirty edit survives refresh")
      await page.getByRole("button", { name: "Resume draft" }).tap()
      assert.equal(await page.getByRole("textbox", { name: "Edit comment" }).inputValue(), "Dirty edit words")
      assert.equal(writes.filter(call => call.operation === "edit").length, 0)
      await page.getByRole("textbox", { name: "Edit comment" }).fill("Saved words")
      await page.getByRole("button", { name: "Close comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), true)
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).count(), 0)
      // An uncertain edit keeps its envelope, and changing back to the original words keeps that distinct draft.
      await own.tap()
      await page.getByRole("button", { name: /Saved words/ }).tap()
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      await page.getByRole("textbox", { name: "Edit comment" }).fill("First attempt")
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await page.getByText("Could not save changes. Your draft is still here.", { exact: true }).waitFor()
      const failed = writes.at(-1)
      await page.getByRole("button", { name: "Close comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Add comment" }).isVisible(), true)
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).count(), 0)
      await own.tap()
      await page.getByRole("button", { name: /First attempt/ }).tap()
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      await page.getByRole("textbox", { name: "Edit comment" }).fill("Saved words")
      const beforeSave = writes.length
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await page.getByText("Kept as a draft. Retry the earlier edit before saving different words.", { exact: true }).waitFor()
      assert.equal(writes.length, beforeSave, "original words do not replace or resend the uncertain edit")
      let row = (await ownStorage(page, named, base)).find(entry => entry.row.commentID === "300").row
      assert.equal(row.pending.text, "First attempt")
      assert.equal(row.pending.operationID, failed.operationID)
      assert.equal(row.draft, "Saved words")
      await page.getByRole("button", { name: "Close comment" }).tap()
      await own.tap()
      const listed = page.getByRole("button", { name: /First attempt/ })
      assert.match(await listed.textContent(), /Draft: Saved words/)
      await listed.tap()
      assert.equal(await page.getByText("Draft: Saved words. Retry the earlier edit before saving different words.", { exact: true }).isVisible(), true)
      await page.getByRole("button", { name: "Retry saved edit" }).tap()
      assert.equal(await page.getByRole("textbox", { name: "Edit comment" }).inputValue(), "First attempt")
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await page.getByText("Saved", { exact: true }).waitFor()
      const retryEdit = writes.at(-1)
      assert.deepEqual([retryEdit.operation, retryEdit.operationID, retryEdit.receipt, retryEdit.text, retryEdit.expectedRevision],
        ["edit", failed.operationID, failed.receipt, "First attempt", 1])
      row = (await ownStorage(page, named, base)).find(entry => entry.row.commentID === "300").row
      assert.equal(row.text, "First attempt")
      assert.equal(row.pending, undefined)
      assert.equal(row.draft, "Saved words")
      await page.getByRole("button", { name: "Close sent comment" }).tap()
      await own.tap()
      assert.match(await page.getByRole("button", { name: /First attempt/ }).textContent(), /Draft: Saved words/)
      await page.getByRole("button", { name: /First attempt/ }).tap()
      assert.equal(await page.getByText("Draft: Saved words.", { exact: true }).isVisible(), true)
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      assert.equal(await page.getByRole("textbox", { name: "Edit comment" }).inputValue(), "Saved words")
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await page.getByText("Saved", { exact: true }).waitFor()
      row = (await ownStorage(page, named, base)).find(entry => entry.row.commentID === "300").row
      assert.equal(row.text, "Saved words")
      assert.equal(row.draft, undefined)
      assert.match(row.receipt, /^[0-9a-f]{64}$/)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} refresh preserves an older-server legacy draft across visibility`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4500)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      let statusCalls = 0, legacyCalls = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") {
          statusCalls++
          return route.fulfill({ json: {
            allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant",
          } })
        }
        if (url === base + "/__unbound/comment") { legacyCalls++; return route.abort() }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><p>Fixture</p></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      const field = page.getByRole("textbox", { name: "Comment on the whole page" })
      await field.fill("Legacy unfinished comment")
      await page.getByRole("button", { name: "Close comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).isVisible(), true)
      const before = statusCalls
      await page.evaluate(() => document.dispatchEvent(new Event("visibilitychange")))
      for (let i = 0; i < 40 && statusCalls === before; i++) await page.waitForTimeout(25)
      assert.ok(statusCalls > before)
      await page.waitForTimeout(50)
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).isVisible(), true, "legacy draft survives refresh")
      await page.getByRole("button", { name: "Resume draft" }).tap()
      assert.equal(await field.inputValue(), "Legacy unfinished comment")
      assert.equal(legacyCalls, 0)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} pending v2 create retry needs the current release and writer v2`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4500)
      const base = shellBase(named), doc = "https://content.example/fixture"
      const firstRelease = guestRelease, otherRelease = "22222222-2222-4222-8222-222222222222"
      let release = firstRelease, writer = true, comments = true, statusCalls = 0, legacyCalls = 0
      const html = () => named
        ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      let creates = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html() })
        if (url === base + "/__unbound/status") {
          statusCalls++
          return route.fulfill({ json: {
            allowComments: comments, release, csrf: "csrf", viewer: "guest", scope: "grant", ...(writer ? { commentWrites: 2 } : {}),
          } })
        }
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation === "create" && ++creates === 1) return route.fulfill({ status: 429 })
          return route.fulfill({ json: { status: "current", commentID: "400", revision: 1,
            createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === base + "/__unbound/comment") { legacyCalls++; return route.abort() }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><p>Fixture</p></body>` })
        return route.abort()
      })
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      const refresh = async () => {
        const before = statusCalls
        await page.evaluate(() => window.dispatchEvent(new Event("pageshow")))
        for (let i = 0; i < 40 && statusCalls === before; i++) await page.waitForTimeout(25)
        assert.ok(statusCalls > before)
        await page.waitForTimeout(50)
      }
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      await page.getByRole("textbox", { name: "Comment on the whole page" }).fill("Retry gated")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Could not confirm delivery. Your draft is still here. Try Post again.", { exact: true }).waitFor()
      const first = writes[0]
      await page.getByRole("button", { name: "Close comment" }).tap()
      await own.tap()
      await page.getByRole("button", { name: /Retry gated/ }).tap()
      await page.getByRole("button", { name: "Retry saved comment" }).tap()
      const post = page.getByRole("button", { name: "Post comment" })
      assert.equal(await post.isEnabled(), true)
      writer = false
      await refresh()
      assert.equal(await post.isDisabled(), true, "legacy capability cannot post a pending v2 create")
      assert.equal(writes.length, 1)
      assert.equal(legacyCalls, 0)
      writer = true
      comments = false
      await refresh()
      assert.equal(await post.isDisabled(), true, "comments off cannot post a pending v2 create")
      comments = true
      release = otherRelease
      await refresh()
      assert.equal(await post.isDisabled(), true, "another release in the same tab cannot post an earlier create")
      assert.equal(writes.length, 1)
      await page.getByRole("button", { name: "Close comment" }).tap()
      await own.tap()
      const heldRow = page.getByRole("button", { name: /Retry gated/ })
      assert.match(await heldRow.textContent(), /Held draft/)
      await heldRow.tap()
      assert.equal(await page.getByText("Held draft from an earlier release. Start a new comment to post it.", { exact: true }).isVisible(), true)
      assert.equal(await page.getByRole("button", { name: "Retry saved comment" }).count(), 0, "held old rows are read-only")
      await page.getByRole("button", { name: "Close sent comment" }).tap()
      assert.equal(writes.length, 1, "the old release never sends")
      release = firstRelease
      await refresh()
      await own.tap()
      await page.getByRole("button", { name: /Retry gated/ }).tap()
      await page.getByRole("button", { name: "Retry saved comment" }).tap()
      assert.equal(await post.isEnabled(), true)
      assert.equal(writes.length, 1, "still no send until Post")
      await post.tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      assert.equal(writes.length, 2)
      assert.deepEqual([writes[1].operation, writes[1].operationID, writes[1].receipt, writes[1].text, writes[1].release, writes[1].anchor],
        [first.operation, first.operationID, first.receipt, first.text, first.release, first.anchor])
      assert.equal(legacyCalls, 0)
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} staged pre-send legacy fallback keeps its UUID across refused retries`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4500)
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      await page.addInitScript(({ prefix }) => {
        const originalSet = Storage.prototype.setItem, originalGet = Storage.prototype.getItem
        let failReads = 0
        Storage.prototype.setItem = function(key, value) {
          originalSet.call(this, key, value)
          if (String(key).startsWith("unbound:guest-comments:")) {
            window.__stagedKey = String(key).split(":").at(-1)
            failReads = 2
            throw new DOMException("put uncertain", "QuotaExceededError")
          }
        }
        Storage.prototype.getItem = function(key) {
          if (failReads > 0 && String(key).includes(String(window.__stagedKey))) {
            failReads--
            throw new DOMException("readback failed", "SecurityError")
          }
          return originalGet.call(this, key)
        }
      }, { prefix: ownPrefix(named, base) })
      const writes = [], legacy = []
      let legacyAttempts = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") { writes.push(request.postDataJSON()); return route.abort() }
        if (url === base + "/__unbound/comment") {
          const body = request.postDataJSON()
          legacy.push(body)
          if (++legacyAttempts === 1) return route.fulfill({ status: 429 })
          return route.fulfill(named ? { status: 204 } : { status: 200, json: {} })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><p>Fixture</p></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      await page.evaluate(() => localStorage.setItem("unrelated-nearby", "keep me"))
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      await page.getByRole("textbox", { name: "Comment on the whole page" }).fill("Fallback retry")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Too many comments right now. Your draft is still here. Try Post again later.", { exact: true }).waitFor()
      const stagedKey = await page.evaluate(() => window.__stagedKey)
      assert.equal(writes.length, 0)
      assert.equal(legacy.length, 1)
      assert.equal(legacy[0].idempotencyKey, stagedKey)
      await page.getByRole("button", { name: "Close comment" }).tap()
      assert.equal(await page.getByRole("button", { name: "Resume draft" }).isVisible(), true)
      await page.getByRole("button", { name: "Resume draft" }).tap()
      assert.equal(await page.getByRole("textbox", { name: "Comment on the whole page" }).inputValue(), "Fallback retry")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      assert.equal(legacy.length, 2)
      assert.equal(legacy[1].idempotencyKey, legacy[0].idempotencyKey, "the staged fallback UUID stays immutable")
      assert.equal(writes.length, 0)
      assert.equal((await ownStorage(page, named, base)).length, 0, "the partial staged row is cleaned after legacy success")
      assert.equal(await page.evaluate(() => localStorage.getItem("unrelated-nearby")), "keep me")
    } finally { await browser.close() }
  })
}
for (const named of [false, true]) {
  test(`${named ? "named" : "public"} missing String.isWellFormed still validates and saves comments`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(4500)
      await page.addInitScript(() => {
        Object.defineProperty(String.prototype, "isWellFormed", { value: undefined, configurable: true, writable: true })
      })
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = []
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") return route.fulfill({ json: {
          allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
        } })
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          return route.fulfill({ json: { status: "current", commentID: "510",
            revision: write.operation === "create" ? 1 : 2, createdAt: "2026-12-30T13:00:00.000Z" } })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><p>Fixture</p></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      assert.equal(await page.evaluate(() => typeof String.prototype.isWellFormed), "undefined")
      await page.getByRole("button", { name: "Add comment" }).tap()
      await page.getByRole("button", { name: "Comment on the whole page" }).tap()
      await page.getByRole("textbox", { name: "Comment on the whole page" }).fill("Works 😀 without it")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      await own.waitFor()
      await own.tap()
      await page.getByRole("button", { name: /Works 😀 without it/ }).tap()
      await page.getByRole("button", { name: "Edit", exact: true }).tap()
      await page.getByRole("textbox", { name: "Edit comment" }).fill("Edited 😀 safely")
      await page.getByRole("button", { name: "Save comment", exact: true }).tap()
      await page.getByText("Saved", { exact: true }).waitFor()
      assert.equal(writes.length, 2)
      assert.equal((await ownStorage(page, named, base))[0].row.text, "Edited 😀 safely")
    } finally { await browser.close() }
  })
}

for (const named of [false, true]) {
  test(`${named ? "named" : "public"} only a marked authoritative 404 with fresh grant and capability confirms absence`, { skip: !dependency }, async () => {
    const { webkit } = createRequire(import.meta.url)(dependency)
    const browser = await webkit.launch()
    try {
      const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
      page.setDefaultTimeout(5500)
      await page.addInitScript(() => {
        const timeout = window.setTimeout.bind(window)
        window.setTimeout = (fn, delay, ...args) => timeout(fn, delay >= 6400 && delay <= 6600 ? 30 : delay, ...args)
      })
      const base = shellBase(named), doc = "https://content.example/fixture", release = guestRelease
      const html = named ? namedShell("test", doc, release, { ...shellDocument(true), shareBase: base })
        : shellPage("test", doc, release)
      const writes = [], deleteModes = []
      let nextID = 600, statusAfterDelete = "active", statusCalls = 0, deleteCount = 0
      await page.route("**/*", async route => {
        const request = route.request(), url = request.url()
        if (url === base + "/") return route.fulfill({ contentType: "text/html", body: html })
        if (url === base + "/__unbound/status") {
          statusCalls++
          if (statusAfterDelete === "off") return route.fulfill({ json: {
            allowComments: false, release, csrf: "csrf", viewer: "guest", scope: "grant",
          } })
          if (statusAfterDelete === "changing") return route.fulfill({ status: 503 })
          return route.fulfill({ json: {
            allowComments: true, release, csrf: "csrf", viewer: "guest", scope: "grant", commentWrites: 2,
          } })
        }
        if (url === base + "/__unbound/comment-write") {
          const write = request.postDataJSON()
          writes.push(write)
          if (write.operation === "create") return route.fulfill({ json: { status: "current", commentID: String(nextID++),
            revision: 1, createdAt: "2026-12-30T13:00:00.000Z" } })
          deleteCount++
          const mode = deleteModes.at(-1)
          if (mode === "marked") {
            statusAfterDelete = "off"
            return route.fulfill({ status: 404, headers: { "X-Unbound-Comment-Write": "2" } })
          }
          if (mode === "marked-empty-json") return route.fulfill({ status: 404, contentType: "application/json", body: "{}",
            headers: { "X-Unbound-Comment-Write": "2" } })
          return route.fulfill({ status: 404 })
        }
        if (url === doc) return route.fulfill({ contentType: "text/html", body:
          `<!doctype html><head>${guestPlacementHTML}</head><body><button style="margin:140px 75px">Beacon</button></body>` })
        return route.abort()
      })
      await page.goto(base + "/")
      const frame = page.frameLocator("#artifact")
      const own = page.getByRole("button", { name: "Your comments", exact: true })
      async function createRow(text) {
        await page.getByRole("button", { name: "Add comment" }).tap()
        await frame.getByRole("button", { name: "Beacon" }).tap()
        await page.getByRole("textbox", { name: "Add comment" }).fill(text)
        await page.getByRole("button", { name: "Post comment" }).tap()
        await own.waitFor()
      }
      // Unmarked 404 preserves the row and pin.
      await createRow("Generic 404 row")
      const pin = frame.locator("[data-unbound-guest-pin]")
      await pin.tap()
      deleteModes.push("generic")
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await page.getByText("Could not delete the comment. It is still here.", { exact: true }).waitFor()
      assert.equal(deleteCount, 1)
      let rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      assert.equal(rows[0].row.pending.operation, "delete")
      assert.equal(await pin.isVisible(), true)
      assert.equal(await page.getByText("Comment deleted.", { exact: true }).isVisible(), false)
      // Marked 404 but fresh capability/comments changed preserves the row too.
      const row = rows[0]
      row.row.pending.dueAt = Date.now() - 100
      await page.evaluate(({ key, value }) => localStorage.setItem(key, JSON.stringify(value)),
        { key: ownRow(ownPrefix(named, base), row.key), value: row.row })
      deleteModes.push("marked")
      await page.reload()
      await page.getByText("Could not delete the comment. It is still here.", { exact: true }).waitFor()
      assert.equal(deleteCount, 2, "the one automatic reread retry gets the marked 404 but fresh comments are off")
      rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 1)
      assert.equal(rows[0].row.pending.operation, "delete")
      assert.equal(await page.getByText("Comment deleted.", { exact: true }).isVisible(), false)
      // Marked authoritative 404 with fresh active grant, comments and writer v2 clears the exact row.
      statusAfterDelete = "active"
      const activeRefresh = page.waitForResponse(response => response.url() === base + "/__unbound/status")
      await page.evaluate(() => document.dispatchEvent(new Event("visibilitychange")))
      await activeRefresh
      await page.waitForTimeout(50)
      deleteModes.push("marked-empty-json")
      await page.getByRole("button", { name: "Your comments", exact: true }).tap()
      await page.getByRole("button", { name: /Generic 404 row/ }).tap()
      await page.getByRole("button", { name: "Delete", exact: true }).tap()
      await page.getByText("Comment deleted.", { exact: true }).waitFor()
      rows = await ownStorage(page, named, base)
      assert.equal(rows.length, 0)
      const statusAfter = statusCalls
      assert.ok(statusAfter > 0)
    } finally { await browser.close() }
  })
}

test("a pinned comment reports its element path, inner offset and signature", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await browser.newPage({ viewport: { width: 951, height: 432 }, hasTouch: true })
    page.setDefaultTimeout(3000)
    const base = "https://guest.example/precise", doc = base + "/page", release = "one"
    const saved = []
    await page.route("https://guest.example/**", route => {
      const url = route.request().url()
      if (url === base + "/") return route.fulfill({ contentType: "text/html", body: shellPage("test", doc, release) })
      if (url.endsWith("/status")) return route.fulfill({ json: { allowComments: true, release, csrf: "csrf" } })
      if (url.endsWith("/comment")) {
        saved.push(route.request().postDataJSON())
        return route.fulfill({ json: {} })
      }
      if (url === doc) return route.fulfill({ contentType: "text/html", body:
        "<!doctype html><html><head><meta name='viewport' content='width=device-width'>" + guestPlacementHTML + "</head>" +
        "<body style='margin:0'><main><button id='spot' style='display:block;margin:140px 75px;width:120px;height:40px;" +
        "padding:0;border:0;box-sizing:border-box'>Precise spot</button></main></body></html>" })
      return route.fulfill({ status: 404 })
    })
    try {
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      const spot = page.frameLocator("#artifact").locator("#spot")
      await spot.waitFor()
      await spot.tap({ position: { x: 30, y: 20 } })
      await page.getByRole("textbox", { name: "Add comment" }).fill("Precise")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      assert.equal(saved.length, 1)
      const { anchor } = saved[0]
      assert.equal(anchor.path, "1/0/0:button")
      assert.ok(Math.abs(anchor.dx - 0.25) < 0.01, "dx was " + anchor.dx)
      assert.ok(Math.abs(anchor.dy - 0.5) < 0.01, "dy was " + anchor.dy)
      assert.equal(anchor.signature, "f6eefd0e0d91bd72")
      assert.equal(anchor.label, "Precise spot")
    } finally {
      await page.close()
    }
  } finally { await browser.close() }
})

test("a precise pin on the page root matches the source signature without the helper", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
    page.setDefaultTimeout(3000)
    const base = "https://guest.example/root", doc = base + "/page", release = "one"
    const saved = [], original = "<!doctype html><html><head><meta name='viewport' content='width=device-width'></head>" +
      "<body style='margin:8px'><main><p>Hello</p></main></body></html>"
    await page.route("https://guest.example/**", route => {
      const url = route.request().url()
      if (url === base + "/") return route.fulfill({ contentType: "text/html", body: shellPage("test", doc, release) })
      if (url.endsWith("/status")) return route.fulfill({ json: { allowComments: true, release, csrf: "csrf" } })
      if (url.endsWith("/comment")) {
        saved.push(route.request().postDataJSON())
        return route.fulfill({ json: {} })
      }
      if (url === doc) return route.fulfill({ contentType: "text/html", body:
        "<!doctype html><html><head><meta name='viewport' content='width=device-width'>" + guestPlacementHTML +
        "</head><body style='margin:8px'><main><p>Hello</p></main></body></html>" })
      return route.fulfill({ status: 404 })
    })
    try {
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      const frame = page.frameLocator("#artifact")
      await frame.locator("p").waitFor()
      const box = await page.locator("#artifact").boundingBox()
      await page.touchscreen.tap(box.x + 2, box.y + 2)
      await page.getByRole("textbox", { name: "Add comment" }).fill("Blank margin")
      await page.getByRole("button", { name: "Post comment" }).tap()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      assert.equal(saved.length, 1)
      const { anchor } = saved[0]
      assert.equal(anchor.path, ":html")
      const signature = await page.evaluate(html => {
        const root = new DOMParser().parseFromString(html, "text/html").documentElement
        const text = (root.textContent ?? "").replace(/\s+/g, " ").trim()
        const input = JSON.stringify(["html", "", "", text])
        let a = 2166136261, b = 0x9e3779b9
        for (let i = 0; i < input.length; i++) {
          a = Math.imul(a ^ input.charCodeAt(i), 16777619) >>> 0
          b = Math.imul(b ^ input.charCodeAt(i), 16777619) >>> 0
        }
        return a.toString(16).padStart(8, "0") + b.toString(16).padStart(8, "0")
      }, original)
      assert.equal(anchor.signature, signature, "the removed placement helper must not change the root signature")
    } finally {
      await page.close()
    }
  } finally { await browser.close() }
})

test("an unsupported target offers only a whole-page draft, never a new legacy pin", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true })
    const base = "https://guest.example/unsupported", doc = base + "/page", release = "one"
    const saved = []
    await page.route("https://guest.example/**", route => {
      const url = route.request().url()
      if (url === base + "/") return route.fulfill({ contentType: "text/html", body: shellPage("test", doc, release) })
      if (url.endsWith("/status")) return route.fulfill({ json: { allowComments: true, release, csrf: "csrf" } })
      if (url.endsWith("/comment")) {
        saved.push(route.request().postDataJSON())
        return route.fulfill({ json: {} })
      }
      if (url === doc) return route.fulfill({ contentType: "text/html", body:
        `<!doctype html><head>${guestPlacementHTML}</head><body>
          <span.dot id="unsupported" style="display:block;margin:120px 30px">Not a supported path</span.dot></body>` })
      return route.fulfill({ status: 404 })
    })
    await page.goto(base + "/")
    await page.getByRole("button", { name: "Add comment" }).tap()
    const frame = page.frameLocator("#artifact")
    await frame.locator("#unsupported").tap()
    await page.getByRole("textbox", { name: "Comment on the whole page" }).waitFor()
    assert.equal(await page.locator("#instruction").isHidden(), true, "a refused tap ends the placement attempt")
    await page.getByRole("textbox", { name: "Comment on the whole page" }).fill("This is about the guide")
    assert.equal(await frame.locator("[data-unbound-guest-pin]").count(), 0)
    await page.getByRole("button", { name: "Post comment" }).tap()
    await page.getByText("Sent to the sharer", { exact: true }).waitFor()
    assert.equal(saved.length, 1)
    assert.equal(saved[0].anchor, undefined)
  } finally { await browser.close() }
})

test("a partial precise anchor is refused while an old anchor still places", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await browser.newPage({ viewport: { width: 951, height: 432 }, hasTouch: true })
    page.setDefaultTimeout(3000)
    const base = "https://guest.example/partial", doc = base + "/page", release = "one"
    await page.route("https://guest.example/**", route => {
      const url = route.request().url()
      if (url === base + "/") return route.fulfill({ contentType: "text/html", body: shellPage("test", doc, release) })
      if (url.endsWith("/status")) return route.fulfill({ json: { allowComments: true, release, csrf: "csrf" } })
      if (url === doc) return route.fulfill({ contentType: "text/html", body:
        "<!doctype html><html><head><script>addEventListener('message', event => {" +
        "if (event.data?.channel === 'unbound-guest-placement' && event.data.action === 'arm') window.__attempt = event.data.attempt" +
        "})</script>" + guestPlacementHTML + "</head><body><button>Spot</button></body></html>" })
      return route.fulfill({ status: 404 })
    })
    try {
      await page.goto(base + "/")
      await page.getByRole("button", { name: "Add comment" }).tap()
      const child = await page.locator("#artifact").elementHandle().then(handle => handle.contentFrame())
      await child.waitForFunction(() => Boolean(window.__attempt))
      const post = point => child.evaluate(payload => parent.postMessage(
        { channel: "unbound-guest-placement", attempt: window.__attempt, point: payload }, "*"), point)
      await page.waitForTimeout(100)
      await post({ x: 0.5, y: 0.5, width: 951, height: 432, path: "1/0:button" })
      await page.waitForTimeout(200)
      assert.equal(await page.getByRole("textbox", { name: "Add comment" }).count(), 0)
      assert.equal(await page.getByText("Tap a spot to place your comment").isVisible(), true)
      await post({ x: 0.5, y: 0.5, width: 951, height: 432, label: "Old spot" })
      await page.getByRole("textbox", { name: "Add comment" }).waitFor()
      assert.equal(await page.locator("#label").inputValue(), "Old spot")
    } finally {
      await page.close()
    }
  } finally { await browser.close() }
})
