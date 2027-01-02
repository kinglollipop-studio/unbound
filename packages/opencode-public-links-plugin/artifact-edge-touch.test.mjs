import assert from "node:assert/strict"
import { readFile } from "node:fs/promises"
import { createRequire } from "node:module"
import test from "node:test"

const dependency = process.env.GUEST_BROWSER_PLAYWRIGHT
const pageSwift = await readFile(new URL("../../apple/OpenCodeKit/Sources/OpenCodeKit/OCArtifactPage.swift", import.meta.url), "utf8")
const match = pageSwift.match(/private static let edgeTouchScript = """\r?\n([\s\S]*?)\r?\n\s*"""/)
const dedent = (text) => {
  const lines = text.replace(/\r\n/g, "\n").split("\n")
  const indent = Math.min(...lines.filter((line) => line.trim()).map((line) => line.match(/^[ \t]*/)[0].length))
  return lines.map((line) => line.slice(indent)).join("\n")
}
// The Swift literal interpolates the handler name; at runtime it is the fixed bridge name.
const edgeTouchScript = match && dedent(match[1]).replace(/\\\(edgeTouchName\)/g, "unboundEdgeTouch")

function script() {
  assert.ok(edgeTouchScript && edgeTouchScript.includes("unboundEdgeTouch"),
    "OCArtifactPage.swift must define static edgeTouchScript using edgeTouchName")
  return edgeTouchScript
}

async function openPage(browser, html) {
  const page = await browser.newPage({ viewport: { width: 390, height: 600 }, hasTouch: true })
  page.setDefaultTimeout(4000)
  await page.setContent(html)
  await page.evaluate((source) => {
    window.edgeMessages = []
    window.touchStarts = []
    window.webkit = { messageHandlers: { unboundEdgeTouch: { postMessage(message) { window.edgeMessages.push(message) } } } }
    addEventListener("touchstart", (event) => {
      window.touchStarts.push({ trusted: event.isTrusted, touches: event.touches.length })
    }, { capture: true, passive: true })
    ;(0, eval)(source)
  }, script())
  return page
}

async function tap(page, selector, position) {
  const before = await page.evaluate(() => window.edgeMessages.length)
  await page.locator(selector).tap(position ? { position } : {})
  await page.waitForFunction((count) => window.edgeMessages.length > count, before)
  const observed = await page.evaluate(() => ({
    messages: window.edgeMessages.slice(),
    touchStarts: window.touchStarts.slice()
  }))
  assert.equal(observed.messages.length, before + 1,
    "one touchstart must send exactly one answer: " + selector + " " + JSON.stringify(observed))
  const touched = observed.touchStarts.at(-1)
  assert.deepEqual(touched, { trusted: true, touches: 1 },
    "the browser touch must be trusted and single: " + selector + " " + JSON.stringify(touched))
  return observed.messages.at(-1)
}

async function withBrowser(run) {
  const { chromium } = createRequire(import.meta.url)(dependency)
  const browser = await chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : {})
  try { await run(browser) } finally { await browser.close() }
}

test("edge touch bridge stays false on a plain page and normal controls", { skip: !dependency }, async () => {
  await withBrowser(async (browser) => {
    const page = await openPage(browser,
      "<!doctype html><style>body{margin:0;font:16px sans-serif}p{margin:0;padding:20px}" +
      "button{display:block;width:120px;height:40px}a{display:block;padding:20px}</style>" +
      "<p id='plain'>Plain words</p>" +
      "<button id='button'>Normal button</button>" +
      "<a id='link' href='#' aria-label='Read more about this page'>Read more</a>")
    try {
      assert.equal(await tap(page, "#plain"), false)
      assert.equal(await tap(page, "#button"), false)
      assert.equal(await tap(page, "#link"), false)
    } finally { await page.close() }
  })
})

test("edge touch bridge stays false in vertical scroll regions and pages", { skip: !dependency }, async () => {
  await withBrowser(async (browser) => {
    const page = await openPage(browser,
      "<!doctype html><style>body{margin:0;font:16px sans-serif}#v{width:200px;height:100px;" +
      "overflow-y:auto;overflow-x:hidden;background:#eee}#tall{height:800px;padding-top:10px}" +
      "p{margin:0;padding:10px}#bottom{height:1400px}</style>" +
      "<p id='top'>Top of a long page</p>" +
      "<div id='v'><div id='tall'><p id='vtext'>Vertical content</p></div></div>" +
      "<div id='bottom'></div>")
    try {
      const metrics = await page.evaluate(() => {
        const v = document.getElementById("v")
        const root = document.scrollingElement
        return { vOverflowY: v.scrollHeight > v.clientHeight, vOverflowX: v.scrollWidth > v.clientWidth + 1,
          pageOverflowY: root.scrollHeight > innerHeight, pageOverflowX: root.scrollWidth > root.clientWidth + 1 }
      })
      assert.equal(metrics.vOverflowY, true, "fixture must really scroll vertically: " + JSON.stringify(metrics))
      assert.equal(metrics.vOverflowX, false, "fixture must not scroll horizontally: " + JSON.stringify(metrics))
      assert.equal(metrics.pageOverflowY, true, "page fixture must really scroll vertically: " + JSON.stringify(metrics))
      assert.equal(await tap(page, "#vtext"), false, "a vertical-only scroll region must not block the edge swipe")
      assert.equal(await tap(page, "#top"), false, "a vertically scrolling page must not block the edge swipe")
    } finally { await page.close() }
  })
})

test("edge touch bridge reports a nested real horizontal scroll region", { skip: !dependency }, async () => {
  await withBrowser(async (browser) => {
    const page = await openPage(browser,
      "<!doctype html><style>body{margin:0;font:16px sans-serif}#outer{padding:10px;width:250px}" +
      "#rail{width:200px;overflow-x:auto;overflow-y:hidden;background:#eee}" +
      "#wide{width:800px;height:80px;padding-top:10px}p{margin:0;width:140px;height:40px}</style>" +
      "<div id='outer'><div id='rail'><div id='wide'><p id='inner'>Nested content</p></div></div></div>")
    try {
      const metrics = await page.evaluate(() => {
        const rail = document.getElementById("rail")
        const outer = document.getElementById("outer")
        const style = getComputedStyle(rail)
        return { overflowX: style.overflowX, scrollWidth: rail.scrollWidth, clientWidth: rail.clientWidth,
          outerWidth: outer.clientWidth }
      })
      assert.equal(metrics.overflowX, "auto")
      assert.ok(metrics.scrollWidth > metrics.clientWidth + 1, "fixture must overflow horizontally: " + JSON.stringify(metrics))
      assert.equal(await tap(page, "#inner"), true, "a touch inside a nested horizontal scroller is sideways")
    } finally { await page.close() }
  })
})

test("edge touch bridge reports CSS pan-x gestures", { skip: !dependency }, async () => {
  await withBrowser(async (browser) => {
    const page = await openPage(browser,
      "<!doctype html><style>body{margin:0;font:16px sans-serif}#pan{width:200px;height:80px;" +
      "touch-action:pan-x;background:#eee}p{margin:0;padding:20px}</style>" +
      "<div id='pan'><p id='panText'>Pan-x content</p></div>")
    try {
      const touchAction = await page.evaluate(() => getComputedStyle(document.getElementById("pan")).touchAction)
      assert.equal(touchAction, "pan-x")
      assert.equal(await tap(page, "#panText"), true)
    } finally { await page.close() }
  })
})

test("edge touch bridge keeps existing media, range and touch-action none answers", { skip: !dependency }, async () => {
  await withBrowser(async (browser) => {
    const page = await openPage(browser,
      "<!doctype html><style>body{margin:0;font:16px sans-serif}" +
      "input[type=range]{display:block;width:200px;height:30px}" +
      "video{display:block;width:160px;height:90px;padding:20px;box-sizing:content-box;background:#222}" +
      "audio{display:block;width:160px;height:30px;padding:20px;box-sizing:content-box}" +
      "div.none{width:200px;height:60px;touch-action:none;background:#eee}</style>" +
      "<input id='range' type='range'>" +
      "<video id='video' controls></video>" +
      "<audio id='audio' controls></audio>" +
      "<div id='none' class='none'>No touch action</div>")
    try {
      assert.equal(await tap(page, "#range"), true)
      // Tap the element's own padding because headless Chromium's native media controls swallow touches.
      assert.equal(await tap(page, "#video", { x: 5, y: 5 }), true)
      assert.equal(await tap(page, "#audio", { x: 5, y: 5 }), true)
      assert.equal(await tap(page, "#none"), true)
    } finally { await page.close() }
  })
})

test("edge touch bridge isolates each touch and ignores untrusted events", { skip: !dependency }, async () => {
  await withBrowser(async (browser) => {
    const page = await openPage(browser,
      "<!doctype html><style>body{margin:0;font:16px sans-serif}p{margin:0;padding:20px}" +
      "#rail{width:200px;overflow-x:auto;overflow-y:hidden}#wide{width:700px;height:60px;padding-top:10px}" +
      "#pan{width:200px;height:60px;touch-action:pan-x}#v{width:200px;height:80px;overflow-y:auto;overflow-x:hidden}" +
      "#tall{height:500px}</style>" +
      "<p id='plain'>Plain</p>" +
      "<div id='rail'><div id='wide'><p id='inner'>Scroll me</p></div></div>" +
      "<div id='pan'><p id='panText'>Pan me</p></div>" +
      "<div id='v'><div id='tall'><p id='vtext'>Tall me</p></div></div>")
    try {
      // A script-dispatched touch is not trusted, so the bridge must stay quiet.
      await page.evaluate(() => {
        const event = new TouchEvent("touchstart", { bubbles: true, composed: true })
        Object.defineProperty(event, "touches", { value: [{}] })
        document.getElementById("inner").dispatchEvent(event)
      })
      const afterSynthetic = await page.evaluate(() => ({ messages: window.edgeMessages.slice(), touchStarts: window.touchStarts.slice() }))
      assert.deepEqual(afterSynthetic.messages, [], "untrusted touchstart must not post: " + JSON.stringify(afterSynthetic))
      assert.equal(afterSynthetic.touchStarts.at(-1).trusted, false)

      const order = [
        ["#plain", false], ["#inner", true], ["#plain", false],
        ["#panText", true], ["#vtext", false]
      ]
      for (const [selector, expected] of order) {
        assert.equal(await tap(page, selector), expected, selector)
      }
      const messages = await page.evaluate(() => window.edgeMessages.slice())
      assert.deepEqual(messages, order.map(([, expected]) => expected))
    } finally { await page.close() }
  })
})
