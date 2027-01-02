import assert from "node:assert/strict"
import { readFile } from "node:fs/promises"
import { createRequire } from "node:module"
import test from "node:test"
import { guestPlacement, guestPlacementHTML } from "./guest-placement.mjs"

const dependency = process.env.GUEST_BROWSER_PLAYWRIGHT
const marksSwift = await readFile(new URL("../../apple/OpenCodeKit/Sources/OpenCodeKit/OCArtifactMarks.swift", import.meta.url), "utf8")
const marksScript = marksSwift.split('static let script = #"""')[1].split('"""#')[0]
const pixel = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Y9Z5ZkAAAAASUVORK5CYII="

async function openPage(browser, viewport, content, route) {
  const page = await browser.newPage({ viewport, hasTouch: true })
  page.setDefaultTimeout(4000)
  if (route) await route(page)
  await page.setContent(content)
  return page
}

async function loadMarks(page) {
  await page.evaluate((script) => {
    window.messages = []
    window.webkit = { messageHandlers: { unboundMarks: { postMessage(message) { window.messages.push(message) } } } }
    const attach = Element.prototype.attachShadow
    Element.prototype.attachShadow = function (options) { return attach.call(this, { ...options, mode: "open" }) }
    eval(script)
  }, marksScript)
}

function anchorFor(selector, dx = 0.5, dy = 0.5) {
  const script = (args) => {
    const element = document.querySelector(args.selector)
    const way = []
    for (let at = element; at && at !== document.documentElement; at = at.parentElement)
      way.unshift([...at.parentElement.children].indexOf(at))
    const tag = element.localName.toLowerCase()
    const clean = (value) => (value || "").replace(/\s+/g, " ").trim()
    const media = /^(img|picture|svg|video|canvas)$/.test(tag)
    const label = clean(element.getAttribute("aria-label")) || clean(element.getAttribute("alt")) ||
      (media ? clean(element.querySelector && element.querySelector("img") && element.querySelector("img").getAttribute("alt")) : "")
    const shape = media ? [
      clean(element.getAttribute("width")), clean(element.getAttribute("height")),
      clean(element.getAttribute("viewBox")), clean(element.getAttribute("title") || (element.querySelector && element.querySelector("title") && element.querySelector("title").textContent))
    ].join("|") : ""
    const text = media ? "" : clean(element.textContent)
    const input = JSON.stringify([tag, label, shape, text])
    let a = 2166136261, b = 0x9e3779b9
    for (let i = 0; i < input.length; i++) {
      a = Math.imul(a ^ input.charCodeAt(i), 16777619) >>> 0
      b = Math.imul(b ^ input.charCodeAt(i), 16777619) >>> 0
    }
    return { path: way.join("/") + ":" + tag, dx: args.dx, dy: args.dy,
      signature: a.toString(16).padStart(8, "0") + b.toString(16).padStart(8, "0") }
  }
  return { script, args: { selector, dx, dy } }
}

async function markVisitor(page, visitor) {
  const anchor = await page.evaluate(({ selector, dx, dy }) => {
    const element = document.querySelector(selector)
    const way = []
    for (let at = element; at && at !== document.documentElement; at = at.parentElement)
      way.unshift([...at.parentElement.children].indexOf(at))
    const tag = element.localName.toLowerCase()
    const clean = (value) => (value || "").replace(/\s+/g, " ").trim()
    const media = /^(img|picture|svg|video|canvas)$/.test(tag)
    const label = clean(element.getAttribute("aria-label")) || clean(element.getAttribute("alt")) ||
      (media ? clean(element.querySelector && element.querySelector("img") && element.querySelector("img").getAttribute("alt")) : "")
    const shape = media ? [
      clean(element.getAttribute("width")), clean(element.getAttribute("height")),
      clean(element.getAttribute("viewBox")), clean(element.getAttribute("title") || (element.querySelector && element.querySelector("title") && element.querySelector("title").textContent))
    ].join("|") : ""
    const text = media ? "" : clean(element.textContent)
    const input = JSON.stringify([tag, label, shape, text])
    let a = 2166136261, b = 0x9e3779b9
    for (let i = 0; i < input.length; i++) {
      a = Math.imul(a ^ input.charCodeAt(i), 16777619) >>> 0
      b = Math.imul(b ^ input.charCodeAt(i), 16777619) >>> 0
    }
    return { selector, dx, dy, path: way.join("/") + ":" + tag, signature: a.toString(16).padStart(8, "0") + b.toString(16).padStart(8, "0") }
  }, { selector: visitor.selector, dx: visitor.dx == null ? 0.5 : visitor.dx, dy: visitor.dy == null ? 0.5 : visitor.dy })
  await page.evaluate(({ script, anchor, visitor }) => {
    unboundMark({ picking: false, marks: [], line: "#b4552f", ink: "#fff", visitors: [{
      key: "fixture", path: "index.html", number: 2, name: "Mira", label: "Guest comment 2 from Mira",
      nearby: visitor.nearby || "", chosen: visitor.chosen === true, anchor
    }] })
  }, { script: marksScript, anchor: { ...anchor, dx: anchor.dx, dy: anchor.dy }, visitor })
  await page.waitForTimeout(80)
  return anchor
}

async function state(page) {
  return page.evaluate(() => {
    const shadow = document.querySelector("unbound-marks") && document.querySelector("unbound-marks").shadowRoot
    const pins = shadow ? [...shadow.querySelectorAll(".visitor")].map((pin) => {
      const box = pin.getBoundingClientRect()
      return { left: box.left, top: box.top, right: box.right, bottom: box.bottom }
    }) : []
    return { pins, messages: window.messages || [] }
  })
}

test("a guest pin hides with its target and ancestor visibility", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 700 }, hasTouch: true })
    page.setDefaultTimeout(3000)
    await page.setContent("<!doctype html><body style='margin:0'><div id='wrapper'><button id='target' " +
      "style='display:block;margin:80px;width:160px;height:44px'>Point on the page</button></div></body>")
    await page.evaluate((install) => {
      const use = (0, eval)("(" + install + ")")
      window.control = use(document.documentElement, (id, anchor) => { window.saved = anchor }, () => {})
      window.control("arm", "11111111-1111-4111-8111-111111111111")
    }, guestPlacement.toString())
    await page.locator("#target").tap({ position: { x: 80, y: 22 } })
    await page.waitForSelector("[data-unbound-guest-pin]")
    await page.evaluate(() => { document.getElementById("wrapper").style.visibility = "hidden" })
    await page.waitForFunction(() => document.querySelector("[data-unbound-guest-pin]")?.style.display === "none")
    const hidden = await page.evaluate(() => document.querySelector("[data-unbound-guest-pin]").style.display)
    assert.equal(hidden, "none", "a guest pin must not float over a hidden target")
  } finally { await browser.close() }
})

test("a media anchor matches the owner source after the share embeds the media", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const guest = await browser.newPage({ viewport: { width: 390, height: 700 }, hasTouch: true })
    try {
      await guest.route("https://guest.example/**", (route) => {
        const url = route.request().url()
        if (url === "https://guest.example/") return route.fulfill({ contentType: "text/html", body:
          '<!doctype html><iframe id="artifact" style="border:0;width:390px;height:700px" src="https://guest.example/page"></iframe>' })
        if (url === "https://guest.example/page") return route.fulfill({ contentType: "text/html", body:
          "<!doctype html><html><head><meta name='viewport' content='width=device-width'>" + guestPlacementHTML +
          "</head><body style='margin:0'><img id='photo' alt='Harbor at dawn' width='320' height='200' " +
          "style='display:block;margin:40px' src='" + pixel + "'></body></html>" })
        return route.fulfill({ status: 404 })
      })
      await guest.goto("https://guest.example/")
      await guest.evaluate(() => {
        window.points = []
        addEventListener("message", (event) => { if (event.data && event.data.channel === "unbound-guest-placement" && event.data.point) window.points.push(event.data.point) })
      })
      const frameHandle = await guest.locator("#artifact").elementHandle()
      const frame = await frameHandle.contentFrame()
      await frame.waitForSelector("#photo")
      const image = await frame.locator("#photo").boundingBox()
      await guest.evaluate(() => {
        document.getElementById("artifact").contentWindow.postMessage({ channel: "unbound-guest-placement", action: "arm",
          attempt: "11111111-1111-4111-8111-111111111111" }, "*")
      })
      await guest.waitForTimeout(60)
      await guest.touchscreen.tap(image.x + 80, image.y + 50)
      await guest.waitForFunction(() => window.points.length === 1)
      const point = await guest.evaluate(() => window.points[0])
      assert.equal(point.path, "1/0:img")
      const owner = await browser.newPage({ viewport: { width: 390, height: 700 } })
      try {
        await owner.route("https://owner.example/**", (route) => {
          if (route.request().url().endsWith("/harbor.png")) return route.fulfill({ contentType: "image/png", body: Buffer.from(pixel.split(",")[1], "base64") })
          return route.fulfill({ contentType: "text/html", body:
            "<!doctype html><html><head><meta name='viewport' content='width=device-width'></head><body style='margin:0'>" +
            "<img id='photo' alt='Harbor at dawn' width='320' height='200' style='display:block;margin:40px' src='media/harbor.png'></body></html>" })
        })
        await owner.goto("https://owner.example/page")
        await loadMarks(owner)
        await owner.evaluate((anchor) => {
          unboundMark({ picking: false, marks: [], line: "#b4552f", ink: "#fff", visitors: [{
            key: "fixture", path: "index.html", number: 2, name: "Mira", label: "Guest comment 2 from Mira",
            nearby: "", chosen: false, anchor
          }] })
        }, point)
        await owner.waitForTimeout(100)
        const observed = await state(owner)
        const placed = observed.messages.flatMap((m) => m.visitorPlacements ? [m.visitorPlacements.fixture] : [])
        assert.equal(placed.at(-1), true, "the owner reader must resolve the guest media anchor: " + JSON.stringify(observed))
        assert.equal(observed.pins.length, 1)
      } finally { await owner.close() }
    } finally { await guest.close() }
  } finally { await browser.close() }
})

test("a container anchor ignores script and style text rewritten by a named share", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const guest = await browser.newPage({ viewport: { width: 390, height: 700 }, hasTouch: true })
    try {
      await guest.route("https://guest.example/**", (route) => {
        const url = route.request().url()
        if (url === "https://guest.example/") return route.fulfill({ contentType: "text/html", body:
          '<!doctype html><iframe id="artifact" style="border:0;width:390px;height:700px" src="https://guest.example/page"></iframe>' })
        if (url === "https://guest.example/page") return route.fulfill({ contentType: "text/html", body:
          "<!doctype html><html><head><meta name='viewport' content='width=device-width'>" + guestPlacementHTML +
          "</head><body style='margin:0'><main id='target' style='display:block;padding:60px;min-height:240px'>" +
          "Hello<script>const packed = 'inline module code'</script></main></body></html>" })
        return route.fulfill({ status: 404 })
      })
      await guest.goto("https://guest.example/")
      await guest.evaluate(() => {
        window.points = []
        addEventListener("message", (event) => { if (event.data && event.data.channel === "unbound-guest-placement" && event.data.point) window.points.push(event.data.point) })
      })
      const frame = await (await guest.locator("#artifact").elementHandle()).contentFrame()
      await frame.waitForSelector("#target")
      const image = await frame.locator("#target").boundingBox()
      await guest.evaluate(() => {
        document.getElementById("artifact").contentWindow.postMessage({ channel: "unbound-guest-placement", action: "arm",
          attempt: "11111111-1111-4111-8111-111111111111" }, "*")
      })
      await guest.waitForTimeout(60)
      await guest.touchscreen.tap(image.x + 10, image.y + 10)
      await guest.waitForFunction(() => window.points.length === 1)
      const point = await guest.evaluate(() => window.points[0])
      assert.equal(point.path, "1/0:main")
      const owner = await browser.newPage({ viewport: { width: 390, height: 700 } })
      try {
        await owner.route("https://owner.example/**", (route) => {
          if (route.request().url().endsWith("/app.js")) return route.fulfill({ contentType: "text/javascript", body: "const original = 'external code'" })
          return route.fulfill({ contentType: "text/html", body:
            "<!doctype html><html><head><meta name='viewport' content='width=device-width'></head><body style='margin:0'>" +
            "<main id='target' style='display:block;padding:60px;min-height:240px'>Hello<script src='app.js'></script></main></body></html>" })
        })
        await owner.goto("https://owner.example/page")
        await loadMarks(owner)
        await owner.evaluate((anchor) => {
          unboundMark({ picking: false, marks: [], line: "#b4552f", ink: "#fff", visitors: [{
            key: "fixture", path: "index.html", number: 2, name: "Mira", label: "Guest comment 2 from Mira",
            nearby: "", chosen: false, anchor
          }] })
        }, point)
        await owner.waitForTimeout(100)
        const observed = await state(owner)
        const placed = observed.messages.flatMap((m) => m.visitorPlacements ? [m.visitorPlacements.fixture] : [])
        assert.equal(placed.at(-1), true, "script rewriting must not change a container signature: " + JSON.stringify(observed))
        assert.equal(observed.pins.length, 1)
      } finally { await owner.close() }
    } finally { await guest.close() }
  } finally { await browser.close() }
})

test("a painting tap uses the shared svg rather than renderer-specific shapes", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  const style = "<style>svg{width:240px;height:180px;display:block;margin:20px}</style>"
  try {
    const guest = await browser.newPage({ viewport: { width: 390, height: 400 }, hasTouch: true })
    guest.setDefaultTimeout(3000)
    try {
      await guest.setContent("<!doctype html><html><head>" + style + "</head><body>" +
        "<svg class='painting' viewBox='0 0 100 100'><rect id='shape' x='10' y='10' width='80' height='80' fill='#a33'></rect></svg></body></html>")
      await guest.evaluate((install) => {
        const use = (0, eval)("(" + install + ")")
        window.control = use(document.documentElement, (id, saved) => { window.saved = saved }, () => {})
        window.control("arm", "11111111-1111-4111-8111-111111111111")
      }, guestPlacement.toString())
      await guest.locator("#shape").tap()
      await guest.waitForFunction(() => !!window.saved)
      const anchor = await guest.evaluate(() => window.saved)
      assert.ok(anchor.path.endsWith(":svg"), "painting taps must anchor to the shared svg: " + JSON.stringify(anchor))
      const owner = await browser.newPage({ viewport: { width: 390, height: 400 } })
      owner.setDefaultTimeout(3000)
      try {
        await owner.setContent("<!doctype html><html><head>" + style + "</head><body>" +
          "<svg class='painting' viewBox='-20 0 140 100'><defs></defs>" +
          "<rect id='shape' x='10' y='10' width='80' height='80' fill='#a33' style='visibility:hidden'></rect>" +
          "<g aria-hidden='true'><path d='M0 0'></path></g></svg></body></html>")
        await loadMarks(owner)
        await owner.evaluate((point) => {
          unboundMark({ picking: false, marks: [], line: "#b4552f", ink: "#fff", visitors: [{
            key: "fixture", path: "index.html", number: 2, name: "Mira", label: "Guest comment 2 from Mira",
            nearby: "", chosen: false, anchor: point
          }] })
        }, anchor)
        await owner.waitForTimeout(100)
        const observed = await state(owner)
        const placed = observed.messages.flatMap((m) => m.visitorPlacements ? [m.visitorPlacements.fixture] : [])
        assert.equal(placed.at(-1), true, "the owner brush must not hide the painting anchor: " + JSON.stringify(observed))
        assert.equal(observed.pins.length, 1)
      } finally { await owner.close() }
    } finally { await guest.close() }
  } finally { await browser.close() }
})

test("visibility follows CSS animation changes when a draw runs", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  const cases = [
    { name: "fades in", animation: "show", from: 0, to: 1, expected: true },
    { name: "fades out", animation: "hide", from: 1, to: 0, expected: false }
  ]
  try {
    for (const item of cases) {
      const page = await openPage(browser, { width: 390, height: 400 },
        "<!doctype html><style>@keyframes show{from{opacity:0}to{opacity:1}}" +
        "@keyframes hide{from{opacity:1}to{opacity:0}}" +
        "#target{animation:" + item.animation + " 200ms linear forwards}</style><p id='target'>Fading target</p>")
      try {
        await loadMarks(page)
        await markVisitor(page, { selector: "#target" })
        await page.waitForFunction((expected) => {
          const seen = window.messages.filter((m) => m.visitorPlacements).at(-1)?.visitorPlacements?.fixture
          const pin = document.querySelector("unbound-marks")?.shadowRoot?.querySelector(".visitor")
          return seen === expected && (expected ? !!pin : !pin)
        }, item.expected)
      } finally { await page.close() }
    }
  } finally { await browser.close() }
})

test("a found spot stays placed when covered or wrapped, and below a propagated body overflow", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  const cases = [
    { name: "fixed header", viewport: { width: 390, height: 500 }, html:
      "<style>body{margin:0}header{position:fixed;inset:0 0 auto;height:56px;background:#fff9eb;z-index:2}main{padding-top:10px}p{margin:0}</style>" +
      "<header>Header</header><main><p id='target'>Words behind the header</p></main>" },
    { name: "wrapped inline link", viewport: { width: 240, height: 400 }, html:
      "<style>body{margin:20px}p{width:180px;font:18px/1.5 Georgia}</style>" +
      "<p>Read <a id='target' href='#'>this linked phrase wraps across two lines</a> after.</p>" },
    { name: "body overflow x hidden", viewport: { width: 390, height: 300 }, scroll: 850, html:
      "<style>html,body{height:100%;margin:0}body{overflow-x:hidden}p{margin:0}</style>" +
      "<div style='height:900px'></div><p id='target'>Below the first viewport</p>" }
  ]
  const failures = []
  try {
    for (const item of cases) {
      const page = await openPage(browser, item.viewport, item.html)
      try {
        await loadMarks(page)
        await markVisitor(page, { selector: "#target" })
        if (item.scroll != null) {
          await page.evaluate((top) => window.scrollTo(0, top), item.scroll)
          await page.waitForFunction(() => {
            const root = document.querySelector("unbound-marks") && document.querySelector("unbound-marks").shadowRoot
            return !!root && !!root.querySelector(".visitor")
          })
        }
        const observed = await state(page)
        const placed = observed.messages.flatMap((m) => m.visitorPlacements ? [m.visitorPlacements.fixture] : [])
        if (placed.at(-1) !== true) failures.push(item.name + " must stay found: " + JSON.stringify(observed))
        if (observed.pins.length !== 1) failures.push(item.name + " must draw its pin: " + JSON.stringify(observed))
      } finally { await page.close() }
    }
    assert.deepEqual(failures, [])
  } finally { await browser.close() }
})

test("a sticky visitor target follows scrolling while it stays on screen", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await openPage(browser, { width: 390, height: 300 },
      "<!doctype html><style>body{margin:0}p{margin:0;font:18px/40px Georgia}</style>" +
      "<p id='target' style='position:sticky;top:0;background:#fff9eb;z-index:2'>Sticky target</p><div style='height:1200px'></div>")
    await loadMarks(page)
    await markVisitor(page, { selector: "#target" })
    await page.evaluate(() => window.scrollTo(0, 320))
    await page.waitForTimeout(120)
    const follow = await page.evaluate(() => {
      const shadow = document.querySelector("unbound-marks").shadowRoot
      const pin = shadow.querySelector(".visitor")
      const target = document.getElementById("target").getBoundingClientRect()
      const box = pin && pin.getBoundingClientRect()
      return { targetTop: target.top, pinTop: box ? box.top : null, pinBottom: box ? box.bottom : null, scrollY }
    })
    assert.ok(follow.scrollY > 200)
    assert.ok(follow.pinTop != null && follow.pinBottom > 0 && follow.pinTop < 300,
      "a sticky pin must stay beside its on-screen target: " + JSON.stringify(follow))
  } finally { await browser.close() }
})

test("scrolling a page with many precise pins draws and measures only what is on screen", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await browser.newPage({ viewport: { width: 406, height: 500 } })
    await page.setContent("<!doctype html><style>body{margin:0}p{height:40px;margin:0;font:14px/40px Georgia}</style><body>" +
      Array.from({ length: 400 }, (_, i) => "<p>Walking stop " + i + "</p>").join("") + "</body>")
    await loadMarks(page)
    const anchors = await page.evaluate(() => {
      const clean = (value) => (value || "").replace(/\s+/g, " ").trim()
      return [...document.querySelectorAll("p")].map((element) => {
        const way = []
        for (let at = element; at && at !== document.documentElement; at = at.parentElement)
          way.unshift([...at.parentElement.children].indexOf(at))
        const input = JSON.stringify(["p", "", "", clean(element.textContent)])
        let a = 2166136261, b = 0x9e3779b9
        for (let i = 0; i < input.length; i++) {
          a = Math.imul(a ^ input.charCodeAt(i), 16777619) >>> 0
          b = Math.imul(b ^ input.charCodeAt(i), 16777619) >>> 0
        }
        return { path: way.join("/") + ":p", dx: 0.08, dy: 0.5,
          signature: a.toString(16).padStart(8, "0") + b.toString(16).padStart(8, "0") }
      })
    })
    const initial = await page.evaluate((anchors) => {
      const start = performance.now()
      unboundMark({ picking: false, marks: [], line: "#b4552f", ink: "#fff", visitors: anchors.map((anchor, i) => ({
        key: String(i), path: "index.html", number: i + 1, name: "Guest", label: "Comment " + i, nearby: "", chosen: false, anchor
      })) })
      const duration = performance.now() - start
      const root = document.querySelector("unbound-marks").shadowRoot
      return { duration, pins: root.querySelectorAll(".visitor").length }
    }, anchors)
    assert.ok(initial.duration < 250, "initial draw should not measure every offscreen pin: " + JSON.stringify(initial))
    assert.ok(initial.pins > 0 && initial.pins < 40, "only on-screen pins should be drawn initially: " + JSON.stringify(initial))
    await page.waitForTimeout(100)
    await page.evaluate(() => {
      window.drawCount = 0; window.styleCount = 0; window.hitCount = 0; window.maxDraw = 0
      const raf = window.requestAnimationFrame
      window.requestAnimationFrame = (callback) => raf((time) => {
        const start = performance.now()
        if (callback && callback.name === "draw") window.drawCount++
        callback(time)
        if (callback && callback.name === "draw") window.maxDraw = Math.max(window.maxDraw, performance.now() - start)
      })
      const styles = window.getComputedStyle
      window.getComputedStyle = function (...args) { window.styleCount++; return styles.apply(this, args) }
      const hits = document.elementsFromPoint
      document.elementsFromPoint = function (...args) { window.hitCount++; return hits.apply(this, args) }
    })
    let maxStylesPerStep = 0
    for (let i = 1; i <= 8; i++) {
      const before = await page.evaluate(() => window.styleCount)
      await page.evaluate((y) => window.scrollTo(0, y), i * 600)
      await page.evaluate(() => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))))
      const after = await page.evaluate(() => window.styleCount)
      maxStylesPerStep = Math.max(maxStylesPerStep, after - before)
    }
    const counts = await page.evaluate(() => {
      const root = document.querySelector("unbound-marks").shadowRoot
      return { draws: window.drawCount, styles: window.styleCount, hits: window.hitCount,
        maxDraw: window.maxDraw, pins: root.querySelectorAll(".visitor").length, y: scrollY }
    })
    assert.equal(counts.hits, 0, "visible pins must not hit-test: " + JSON.stringify(counts))
    assert.ok(counts.styles < 800, "scroll steps must not measure all 400 pins: " + JSON.stringify({ ...counts, maxStylesPerStep }))
    assert.ok(maxStylesPerStep < 80, "one scroll step measured too many styles: " + JSON.stringify({ ...counts, maxStylesPerStep }))
    assert.ok(counts.maxDraw < 50, "one scroll draw took too long: " + JSON.stringify(counts))
    assert.ok(counts.pins > 0 && counts.pins < 40, "only on-screen pins should stay drawn: " + JSON.stringify(counts))
  } finally { await browser.close() }
})

test("a visible aria-hidden target keeps its guest pin and owner location", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const html = "<!doctype html><body style='margin:0'>" +
      "<div id='icon' aria-hidden='true' style='display:block;margin:80px;width:160px;height:80px;background:#a33'>" +
      "Decorative mark</div></body>"
    const guest = await browser.newPage({ viewport: { width: 390, height: 700 }, hasTouch: true })
    guest.setDefaultTimeout(3000)
    try {
      await guest.setContent(html)
      await guest.evaluate((install) => {
        window.points = []
        const use = (0, eval)("(" + install + ")")
        window.control = use(document.documentElement, (id, anchor) => { window.points.push(anchor) }, () => {})
        window.control("arm", "11111111-1111-4111-8111-111111111111")
      }, guestPlacement.toString())
      await guest.locator("#icon").tap({ position: { x: 80, y: 40 } })
      await guest.waitForFunction(() => window.points.length === 1)
      const point = await guest.evaluate(() => window.points[0])
      const shown = await guest.evaluate(() => document.querySelector("[data-unbound-guest-pin]")?.style.display)
      assert.notEqual(shown, "none", "the visitor's pin must stay visible on a visible aria-hidden icon")
      const owner = await browser.newPage({ viewport: { width: 390, height: 700 } })
      try {
        await owner.setContent(html)
        await loadMarks(owner)
        await owner.evaluate((anchor) => {
          unboundMark({ picking: false, marks: [], line: "#b4552f", ink: "#fff", visitors: [{
            key: "fixture", path: "index.html", number: 2, name: "Mira", label: "Guest comment 2 from Mira",
            nearby: "", chosen: false, anchor
          }] })
        }, point)
        await owner.waitForTimeout(100)
        const observed = await state(owner)
        const placed = observed.messages.flatMap((m) => m.visitorPlacements ? [m.visitorPlacements.fixture] : [])
        assert.equal(placed.at(-1), true, "the owner reader must place a pin on a visible aria-hidden icon: " + JSON.stringify(observed))
        assert.equal(observed.pins.length, 1)
      } finally { await owner.close() }
    } finally { await guest.close() }
  } finally { await browser.close() }
})

test("a guest tap on the empty page margin matches the owner reader with its own styles", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const html = "<!doctype html><html><head><style>body{margin:0}</style></head>" +
      "<body style='margin:0;height:160px'><p style='margin:40px'>Short page</p></body></html>"
    const guest = await browser.newPage({ viewport: { width: 390, height: 700 }, hasTouch: true })
    guest.setDefaultTimeout(3000)
    try {
      await guest.setContent(html)
      await guest.evaluate((install) => {
        window.points = []
        const use = (0, eval)("(" + install + ")")
        window.control = use(document.documentElement, (id, anchor) => { window.points.push(anchor) }, () => {})
        window.control("arm", "11111111-1111-4111-8111-111111111111")
      }, guestPlacement.toString())
      await guest.touchscreen.tap(380, 680)
      await guest.waitForFunction(() => window.points.length === 1)
      const point = await guest.evaluate(() => window.points[0])
      assert.equal(point.path, ":html")
      const owner = await browser.newPage({ viewport: { width: 390, height: 700 } })
      try {
        const readerStyle = "<style>@layer app{:where(:root){color-scheme:light}" +
          ":where(body){font:17px/1.55 -apple-system,system-ui,sans-serif;margin:0 auto;padding:24px 20px;overflow-wrap:break-word}}</style>"
        await owner.setContent("<!doctype html><meta charset='utf-8'>" + readerStyle + html)
        await loadMarks(owner)
        await owner.evaluate((anchor) => {
          unboundMark({ picking: false, marks: [], line: "#b4552f", ink: "#fff", visitors: [{
            key: "fixture", path: "index.html", number: 2, name: "Mira", label: "Guest comment 2 from Mira",
            nearby: "", chosen: false, anchor
          }] })
        }, point)
        await owner.waitForTimeout(100)
        const observed = await state(owner)
        const placed = observed.messages.flatMap((m) => m.visitorPlacements ? [m.visitorPlacements.fixture] : [])
        assert.equal(placed.at(-1), true, "the owner reader must match a tap on the page margin: " + JSON.stringify(observed))
        assert.equal(observed.pins.length, 1)
      } finally { await owner.close() }
    } finally { await guest.close() }
  } finally { await browser.close() }
})

test("a comment on another slide waits for its slide instead of showing unavailable", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await openPage(browser, { width: 390, height: 400 },
      "<!doctype html><style>body{margin:0}section.slide{position:fixed;left:0;top:0;width:390px;height:300px;" +
      "overflow:hidden;visibility:hidden}section.slide[data-unbound-current]{visibility:visible}</style>" +
      "<section class='slide' data-unbound-current><p>First slide</p></section>" +
      "<section class='slide'><p id='target'>Second slide</p></section>")
    try {
      await loadMarks(page)
      const anchor = await markVisitor(page, { selector: "#target" })
      const before = await state(page)
      const seenBefore = before.messages.flatMap((m) => m.visitorPlacements ? [m.visitorPlacements.fixture] : [])
      assert.equal(seenBefore.includes(false), false,
        "a pin on another slide is not unavailable: " + JSON.stringify(before))
      assert.equal(before.pins.length, 0, "a pin on another slide is not drawn on the current slide")
      await page.evaluate((point) => {
        unboundMark({ picking: false, marks: [], line: "#b4552f", ink: "#fff", visitors: [{
          key: "fixture", path: "index.html", number: 2, name: "Mira", label: "Guest comment 2 from Mira",
          nearby: "", chosen: true, anchor: point
        }] })
      }, anchor)
      await page.waitForFunction(() => window.messages.some((m) => m.showSlide === 1))
      await page.evaluate(() => {
        const slides = [...document.querySelectorAll("section.slide")]
        slides[0].removeAttribute("data-unbound-current")
        slides[1].setAttribute("data-unbound-current", "")
      })
      await page.waitForFunction(() => {
        const seen = window.messages.filter((m) => m.visitorPlacements).at(-1)?.visitorPlacements?.fixture
        const pin = document.querySelector("unbound-marks")?.shadowRoot?.querySelector(".visitor")
        return seen === true && !!pin
      })
    } finally { await page.close() }
  } finally { await browser.close() }
})

test("a pin on a section that fades in while scrolling is revealed instead of rejected", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await openPage(browser, { width: 390, height: 400 },
      "<!doctype html><style>body{margin:0}.fade{opacity:0;transition:opacity 60ms linear}" +
      ".fade.in{opacity:1}#target{height:60px}</style>" +
      "<div style='height:1200px'></div><div class='fade' id='wrap'><p id='target'>Scroll fade target</p></div>" +
      "<script>new IntersectionObserver((entries) => entries.forEach((entry) => " +
      "entry.target.classList.toggle('in', entry.isIntersecting))).observe(document.getElementById('wrap'));</script>")
    try {
      await loadMarks(page)
      await markVisitor(page, { selector: "#target", chosen: true })
      await page.waitForFunction(() => {
        const seen = window.messages.filter((m) => m.visitorPlacements).at(-1)?.visitorPlacements?.fixture
        const pin = document.querySelector("unbound-marks")?.shadowRoot?.querySelector(".visitor")
        return scrollY > 500 && seen === true && !!pin
      })
    } finally { await page.close() }
  } finally { await browser.close() }
})

test("badges stay on the right and bottom of an enlarged deck", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await openPage(browser, { width: 1600, height: 1000 },
      "<!doctype html><style>body{margin:0}section.slide{position:fixed;left:0;top:0;width:1280px;height:720px;" +
      "overflow:hidden;transform-origin:0 0;transform:scale(1.25)}" +
      "#target{position:absolute;left:1180px;top:640px;width:80px;height:60px;font:16px sans-serif}</style>" +
      "<section class='slide'><p id='target'>Far corner</p></section>")
    try {
      await loadMarks(page)
      await markVisitor(page, { selector: "#target" })
      const observed = await state(page)
      const placed = observed.messages.flatMap((m) => m.visitorPlacements ? [m.visitorPlacements.fixture] : [])
      assert.equal(placed.at(-1), true, "the target stays located: " + JSON.stringify(observed))
      assert.equal(observed.pins.length, 1, "the badge must not be clipped by the unscaled slide size: " + JSON.stringify(observed))
    } finally { await page.close() }
  } finally { await browser.close() }
})

test("a visible pin inside a nested clipped area of a scaled deck stays placed", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await openPage(browser, { width: 900, height: 700 },
      "<!doctype html><style>body{margin:0}section.slide{position:fixed;left:0;top:0;width:400px;height:300px;" +
      "overflow:hidden;transform-origin:0 0;transform:scale(1.5)}" +
      ".card{position:absolute;left:20px;top:20px;width:220px;height:160px;overflow:hidden}" +
      "#target{position:absolute;left:150px;top:100px;width:60px;height:40px;font:14px sans-serif}</style>" +
      "<section class='slide'><div class='card'><p id='target'>Inside card</p></div></section>")
    try {
      await loadMarks(page)
      await markVisitor(page, { selector: "#target" })
      const observed = await state(page)
      const placed = observed.messages.flatMap((m) => m.visitorPlacements ? [m.visitorPlacements.fixture] : [])
      assert.equal(placed.at(-1), true, "the target stays located: " + JSON.stringify(observed))
      assert.equal(observed.pins.length, 1, "the nested card clip scales with its deck: " + JSON.stringify(observed))
    } finally { await page.close() }
  } finally { await browser.close() }
})

test("a guest pin inside a scaled clipped area stays visible", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await browser.newPage({ viewport: { width: 500, height: 400 }, hasTouch: true })
    page.setDefaultTimeout(3000)
    try {
      await page.setContent("<!doctype html><body style='margin:0'>" +
        "<div id='clip' style='margin:20px;width:200px;height:100px;overflow:hidden;transform-origin:0 0;transform:scale(1.5)'>" +
        "<button id='target' style='position:absolute;left:150px;top:60px;width:40px;height:30px'>Spot</button></div></body>")
      await page.evaluate((install) => {
        window.saved = null
        const use = (0, eval)("(" + install + ")")
        window.control = use(document.documentElement, (id, anchor) => { window.saved = anchor }, () => {})
        window.control("arm", "11111111-1111-4111-8111-111111111111")
      }, guestPlacement.toString())
      await page.locator("#target").tap()
      await page.waitForFunction(() => !!window.saved)
      const shown = await page.evaluate(() => document.querySelector("[data-unbound-guest-pin]")?.style.display)
      assert.notEqual(shown, "none", "the guest pin must not be hidden by an unscaled clip box")
    } finally { await page.close() }
  } finally { await browser.close() }
})

test("revealing a pin on a scaled deck does not shift the clipped slide", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await openPage(browser, { width: 1600, height: 1000 },
      "<!doctype html><style>body{margin:0}section.slide{position:fixed;left:0;top:0;width:1280px;height:720px;" +
      "overflow:hidden;transform-origin:0 0;transform:scale(1.25)}" +
      "#target{position:absolute;left:1100px;top:640px;width:80px;height:60px;font:16px sans-serif}</style>" +
      "<section class='slide'><p id='target'>Far corner</p></section>")
    try {
      await loadMarks(page)
      await markVisitor(page, { selector: "#target", chosen: true })
      await page.waitForFunction(() => {
        const pin = document.querySelector("unbound-marks")?.shadowRoot?.querySelector(".visitor")
        return !!pin
      })
      const shift = await page.evaluate(() => {
        const slide = document.querySelector("section.slide")
        return { top: slide.scrollTop, left: slide.scrollLeft }
      })
      assert.deepEqual(shift, { top: 0, left: 0 }, "a clipped slide must not be scrolled: " + JSON.stringify(shift))
    } finally { await page.close() }
  } finally { await browser.close() }
})

test("a display-none target is reported unavailable", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try {
    const page = await openPage(browser, { width: 390, height: 400 },
      "<!doctype html><style>body{margin:0}</style><div style='height:1200px'></div>" +
      "<p id='target' style='display:none'>Hidden target</p>")
    try {
      await loadMarks(page)
      await markVisitor(page, { selector: "#target" })
      const observed = await state(page)
      const placed = observed.messages.flatMap((m) => m.visitorPlacements ? [m.visitorPlacements.fixture] : [])
      assert.equal(placed.at(-1), false, "a display-none target is unavailable: " + JSON.stringify(observed))
    } finally { await page.close() }
  } finally { await browser.close() }
})
test("a legacy label pin stays drawn when its element meets or passes a clip edge", { skip: !dependency }, async () => {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  const cases = [
    { name: "flush with the clipped card", pins: 1,
      html: "<style>body{margin:0}.card{width:200px;margin:20px;overflow:hidden}</style>" +
        "<div class='card'><img id='target' alt='Full width photo' width='200' height='80' style='display:block;width:200px' src='" + pixel + "'></div>" },
    { name: "wider than the clipped card", pins: 1,
      html: "<style>body{margin:0}.card{width:120px;margin:20px;overflow:hidden}</style>" +
        "<div class='card'><img id='target' alt='Full width photo' width='240' height='80' style='display:block;width:240px' src='" + pixel + "'></div>" },
    { name: "entirely outside the clipped card", pins: 0,
      html: "<style>body{margin:0}.card{position:relative;width:120px;height:120px;margin:20px;overflow:hidden}</style>" +
        "<div class='card'><img id='target' alt='Full width photo' width='40' height='40' style='position:absolute;left:160px;top:10px;width:40px' src='" + pixel + "'></div>" }
  ]
  const failures = []
  try {
    for (const item of cases) {
      const page = await openPage(browser, { width: 390, height: 400 }, "<!doctype html>" + item.html)
      try {
        await loadMarks(page)
        await page.evaluate(() => {
          unboundMark({ picking: false, marks: [], line: "#b4552f", ink: "#fff", visitors: [{
            key: "fixture", path: "index.html", number: 1, name: "Mira", label: "Guest comment 1 from Mira",
            nearby: "Full width photo", chosen: false
          }] })
        })
        await page.waitForTimeout(100)
        const observed = await state(page)
        const placed = observed.messages.flatMap((m) => m.visitorPlacements ? [m.visitorPlacements.fixture] : [])
        if (placed.at(-1) !== true) failures.push(item.name + " must stay located: " + JSON.stringify(observed))
        if (observed.pins.length !== item.pins) failures.push(item.name + " expected " + item.pins + " pins: " + JSON.stringify(observed))
      } finally { await page.close() }
    }
    assert.deepEqual(failures, [])
  } finally { await browser.close() }
})
