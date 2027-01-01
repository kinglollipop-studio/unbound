import assert from "node:assert/strict"
import { mkdir, mkdtemp, writeFile } from "node:fs/promises"
import { createServer } from "node:net"
import { join } from "node:path"
import { pathToFileURL } from "node:url"
import { test } from "node:test"
import { installPublicOwner } from "./public-runtime.mjs"
import { linkKey } from "./guarded-publisher.mjs"

const deps = process.env.PUBLIC_LINK_TEST_DEPS
const port = async () => {
  const server = createServer()
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve))
  const { port } = server.address()
  await new Promise((resolve) => server.close(resolve))
  return port
}

test("worker-first gates even direct files, and stop preserves private comments without reopening on retry", async (t) => {
  assert.ok(deps, "Set PUBLIC_LINK_TEST_DEPS to the local Miniflare package directory")
  const { Miniflare, convertV4MiniflareOptions } = await import(pathToFileURL(join(deps, "miniflare/dist/src/index.js")))
  const here = new URL(".", import.meta.url).pathname
  const root = await mkdtemp("/tmp/opencode/public-worker.")
  const listener = await port()
  const shell = `http://localhost:${listener}`, content = `http://127.0.0.1:${listener}`
  const link = {
    artifactID: "art_source", publicationID: "art_copy", generation: "f0b17a0b-8cdf-40de-8f38-243b91fb9a8b",
    release: "05b1e214-b646-4eb6-a30f-60411ccd2558", version: 2, entry: "index.html", shell, content,
  }
  const key = "local-fixture-bearer-only-not-a-real-secret"
  const candidate = { ...link, version: 3, previousRelease: link.release, release: crypto.randomUUID(),
    content: "http://staged.invalid", shellWorker: false }
  const assets = join(root, "assets")
  const stagedAssets = join(root, "staged-assets")
  await mkdir(assets)
  await mkdir(stagedAssets)
  await writeFile(join(assets, "index.html"), `<!doctype html><link rel="stylesheet" href="page.css">
<h1>Page</h1><button id="increment">Increment</button><output id="total">0</output><p id="data"></p>
<a target="_blank" rel="noopener" href="popup.html">Read details</a><button id="download">Download fixture</button>
<button id="lower-spot">Lower target</button><script src="page.js"></script>`)
  await writeFile(join(assets, "popup.html"), "<h1>Popup details</h1>")
  await writeFile(join(assets, "page.css"), `h1 { color: rgb(50, 100, 150) }
#lower-spot { position: fixed; left: 50%; top: 96vh; transform: translate(-50%, -50%) }`)
  await writeFile(join(assets, "page.js"), `
increment.onclick = () => { total.textContent = Number(total.textContent) + 1 };
download.onclick = () => {
  const anchor = document.createElement("a");
  anchor.href = URL.createObjectURL(new Blob(["fixture"], { type: "text/plain" }));
  anchor.download = "fixture.txt";
  anchor.click();
};
fetch("data.json").then((r) => r.json()).then((d) => { data.textContent = String(d.privateWhenStopped) });`)
  await writeFile(join(assets, "data.json"), '{"privateWhenStopped":true}')
  await writeFile(join(stagedAssets, "data.json"), '{"differentRelease":true}')
  const viewer = (name, LINK, directory) => ({
    name, compatibilityDate: "2026-11-01", modulesRoot: here, modules: [
      { type: "ESModule", path: join(here, "public-viewer.mjs") },
      { type: "ESModule", path: join(here, "public-shell.mjs") },
      { type: "ESModule", path: join(here, "guest-composer.mjs") },
      { type: "ESModule", path: join(here, "guest-comment-store.mjs") },
      { type: "ESModule", path: join(here, "guest-placement.mjs") },
    ],
    serviceBindings: { CONTROL: { name: "control", entrypoint: "LinkGate" } }, bindings: { LINK },
    assets: { directory, binding: "ASSETS", routerConfig: { has_user_worker: true }, run_worker_first: true },
  })
  const create = () => new Miniflare(convertV4MiniflareOptions({
    host: "127.0.0.1", port: listener, cf: false, telemetry: { enabled: false },
    resourcePersistencePath: join(root, "db"),
    workers: [
      viewer("viewer", link, assets),
      viewer("staged", candidate, stagedAssets),
      { name: "control", compatibilityDate: "2026-11-01", modulesRoot: here, modules: [
        { type: "ESModule", path: join(here, "fixture-clock.mjs"), contents: `
          import { PublicLinks } from "./public-control.mjs"
          export { default, LinkGate } from "./public-control.mjs"
          export class FixtureLinks extends PublicLinks {
            owner(op, body) { return super.owner(op, body, body.fixtureNow ?? Date.now()) }
          }
        ` },
        { type: "ESModule", path: join(here, "public-control.mjs") },
        { type: "ESModule", path: join(here, "guest-comment-write.mjs") },
        { type: "ESModule", path: join(here, "stable-assets.mjs") },
        { type: "ESModule", path: join(here, "stable-hosts.mjs") },
      ], durableObjects: { LINKS: { className: "FixtureLinks", useSQLite: true } }, bindings: { OWNER_TOKEN: key } },
    ],
  }))
  let worker = create()
  try {
    await worker.ready
    const asset = () => fetch(content + "/data.json")
    const owner = async (op, body = {}, auth = key) => (await worker.getWorker("control")).fetch("http://control/owner/" + op, {
      method: "POST", headers: { Authorization: "Bearer " + auth, "Content-Type": "application/json" },
      body: JSON.stringify({ ...link, ...body }),
    })
    const status = () => fetch(shell + "/__unbound/status", { headers: { "Sec-Fetch-Site": "same-origin" } })
    assert.equal((await asset()).status, 404, "unregistered bytes must be closed")
    assert.equal((await owner("reserve", {}, "wrong")).status, 401)
    assert.equal((await owner("reserve")).status, 200)
    assert.equal((await owner("reserve", { publicationID: "art_race" })).status, 409)
    assert.equal((await asset()).status, 404, "reserved is not open")
    assert.equal((await owner("activate")).status, 409, "only sealed candidates can promote")
    assert.equal((await owner("seal")).status, 200)
    assert.equal((await owner("activate")).status, 200)
    const file = await asset()
    assert.equal(file.status, 200)
    assert.equal(file.headers.get("cache-control"), "private, no-store")
    assert.match(file.headers.get("content-security-policy"), /^sandbox /)
    assert.match(file.headers.get("permissions-policy"), /microphone=\(\)/)
    assert.match((await fetch(shell)).headers.get("permissions-policy"), /microphone=\(self\)/)
    assert.equal((await fetch(shell + "/data.json")).status, 404)
    assert.equal((await fetch(content + "/__unbound/status")).status, 404)
    assert.equal((await status()).headers.get("Set-Cookie"), null, "comments default off")
    assert.equal((await owner("set", { allowComments: true })).status, 200)
    const edit = { ...candidate, release: crypto.randomUUID() }
    const stagedAsset = async () => (await worker.getWorker("staged")).fetch(candidate.content + "/data.json")
    assert.equal((await owner("claimUpdate", edit)).status, 200)
    assert.equal((await stagedAsset()).status, 404)
    assert.equal((await owner("claimUpdate", { ...edit, release: crypto.randomUUID() })).status, 409)
    assert.equal((await owner("activate", { ...edit, release: crypto.randomUUID() })).status, 409)
    assert.equal((await asset()).status, 200, "the unchanged release stays accessible while a new one is staged")
    assert.equal((await (await owner("discard", edit)).json()).discarded, true)
    assert.equal((await owner("activate", edit)).status, 409, "an aborted stage cannot become public")
    assert.equal((await owner("claimUpdate", edit)).status, 409, "a discarded release cannot be reserved again")
    assert.equal((await stagedAsset()).status, 404)
    const control = await worker.getWorker("control")
    const watch = (authorization) => control.fetch("http://control/owner/watch", {
      headers: { Upgrade: "websocket", Authorization: "Bearer " + authorization },
    })
    assert.equal((await watch("wrong")).status, 401)
    const socket = (await watch(key)).webSocket
    assert.ok(socket)
    const wakes = []
    socket.addEventListener("message", (event) => wakes.push(event.data))
    socket.accept()
    const session = await status()
    const cookie = session.headers.get("Set-Cookie").split(";")[0]
    const { csrf } = await session.json()
    const idempotencyKey = "00000000-0000-4000-8000-000000000001"
    const post = (origin, token = csrf, request = {}) => fetch(shell + "/__unbound/comment", {
      method: "POST", headers: { Origin: origin, Cookie: cookie, "X-Unbound-CSRF": token, "Content-Type": "application/json" },
      body: JSON.stringify({ idempotencyKey, text: "<em>plain untrusted text</em>", release: link.release, ...request }),
    })
    const opaque = await post("null")
    assert.equal(opaque.status, 403)
    assert.equal(opaque.headers.get("Access-Control-Allow-Origin"), null)
    assert.equal((await post(shell, "wrong")).status, 403)
    assert.equal((await post(shell, csrf, { release: "b0dfa59b-0a56-479f-a491-20889f25a627" })).status, 409)
    assert.equal((await post(shell, csrf, { anchor: { x: 2, y: 0, width: 50, height: 50 } })).status, 400)
    assert.equal((await post(shell)).status, 200)
    assert.equal((await post(shell)).status, 200)
    assert.equal((await post(shell, csrf, { text: "changed on retry" })).status, 409)
    const list = async () => (await owner("list")).json()
    assert.deepEqual((await list()).comments.map(({ author, version, text }) => ({ author, version, text })),
      [{ author: "Guest", version: 2, text: "<em>plain untrusted text</em>" }])
    const feed = await (await owner("feed")).json()
    assert.deepEqual(feed.events.map(({ artifactID, publicationID }) => ({ artifactID, publicationID })), [{ artifactID: "art_source", publicationID: "art_copy" }])
    assert.equal(JSON.stringify(feed).includes("untrusted text"), false)
    assert.deepEqual((await (await owner("feed", { after: feed.events[0].id })).json()).events, [])
    assert.deepEqual(wakes, ["changed", "changed"], "one reconnect hint and one insertion hint, without comment data")
    socket.close()
    const event = feed.events[0]
    const attempts = []
    let resume, waiting
    const blocked = new Promise((done) => { resume = done })
    const entered = new Promise((done) => { waiting = done })
    const bucket = "a".repeat(64)
    const identity = "same-authority-overlap", ns = `public:${identity}:`, project = "/project"
    const keyFor = ns + "inbox:" + event.id.padStart(15, "0")
    const values = new Map([
      [keyFor, event],
      [linkKey(ns, event.release), { artifactID: link.artifactID, publicationID: link.publicationID, scope: project, owner: "ses_fixture" }],
    ])
    const storage = {
      get: async (name) => values.get(name), set: async (name, value) => values.set(name, value), remove: async (name) => values.delete(name),
      scan: async ({ prefix }) => ({ entries: [...values].filter(([name]) => name.startsWith(prefix)).map(([key, value]) => ({ key, value })) }),
    }
    let markOldClaim, markPush
    const oldClaim = new Promise((done) => { markOldClaim = done }), newPush = new Promise((done) => { markPush = done })
    const runtime = async (label, hint) => {
      const call = async (op, body) => {
        const answer = await (await owner(op, body)).json()
        if (label === "old" && op === "claimAlert") markOldClaim(answer)
        return answer
      }
      call.watch = () => Object.assign(new EventTarget(), { close() {} }) // No socket wake in this already-queued replay.
      const native = Object.assign(async (id) => ({ location: { directory: project },
        data: { info: { id, provider: "local", visibility: "local", sessionID: "ses_fixture" } } }), {
        project: async (directory) => directory === project ? "project-fixture" : undefined,
      })
      return installPublicOwner({
        storage, location: { directory: project },
        session: { get: async ({ sessionID }) => ({ id: sessionID, projectID: "project-fixture", location: { directory: project } }) },
        rpc: { register: async () => ({ events: { emit: hint } }) },
        experimental: { push: { hook: async () => {}, send: async () => { attempts.push(label); if (label === "replacement") markPush() } } },
      }, { identity, authority: call, native })
    }
    const stale = await runtime("old", async () => { waiting(); await blocked })
    await entered
    stale.dispose()
    const replacement = await runtime("replacement", async () => {})
    try {
      await newPush
      resume()
      assert.deepEqual(await oldClaim, { claimed: false })
    } finally { resume(); replacement.dispose() }
    assert.deepEqual(attempts, ["replacement"], "an overlapping stale delivery must lose the same authority claim")

    const playwright = await import(pathToFileURL(join(deps, "playwright-core/index.mjs")))
    const browser = await playwright.chromium.launch({ executablePath: process.env.CHROME ?? "/usr/bin/google-chrome", args: ["--no-sandbox"] })
    try {
      const page = await browser.newPage({ viewport: { width: 1230, height: 880 } })
      await page.goto(shell)
      const frame = page.frameLocator("iframe")
      await frame.locator("#data").getByText("true").waitFor()
      assert.equal(await frame.locator("h1").evaluate((el) => getComputedStyle(el).color), "rgb(50, 100, 150)")
      const isolated = await frame.locator("h1").evaluate(() => {
        try { void parent.document; return false } catch { return window.origin === "null" }
      })
      assert.equal(isolated, true)
      await frame.getByRole("button", { name: "Increment" }).focus()
      await page.keyboard.press("Enter")
      assert.equal(await frame.locator("#total").textContent(), "1")
      const popupWait = page.waitForEvent("popup")
      await frame.getByRole("link", { name: "Read details" }).click()
      const popup = await popupWait
      await popup.getByRole("heading", { name: "Popup details" }).waitFor()
      assert.equal(await popup.evaluate(() => window.opener === null && window.origin === "null"), true)
      await popup.close()
      const downloadWait = page.waitForEvent("download")
      await frame.getByRole("button", { name: "Download fixture" }).click()
      assert.equal((await downloadWait).suggestedFilename(), "fixture.txt")
      const addComment = page.getByRole("button", { name: "Add comment" })
      const wholePage = page.getByRole("button", { name: "Comment on the whole page" })
      const postComment = page.getByRole("button", { name: "Post comment" })
      const focused = (locator) => locator.evaluate((el) => el === document.activeElement)
      const marker = frame.locator("[data-unbound-guest-pin]")
      const iframe = page.locator("iframe")
      const draft = page.getByPlaceholder("Comment…")
      for (const width of [320, 360, 390, 1230]) {
        for (const colorScheme of ["light", "dark"]) {
          await page.setViewportSize({ width, height: 750 })
          await page.emulateMedia({ colorScheme })
          await addComment.focus()
          await page.keyboard.press("Enter")
          assert.equal(await wholePage.count(), 1, "there is one whole-page action while picking")
          const cancelPicking = page.getByRole("button", { name: "Cancel", exact: true })
          assert.equal(await focused(cancelPicking), true, "keyboard-armed placement starts with an accessible Cancel")
          await page.keyboard.press("Escape")
          assert.equal(await focused(addComment), true)
          await page.keyboard.press("Enter")
          await page.keyboard.press("Tab")
          assert.equal(await focused(wholePage), true, "whole-page placement is reachable without an opaque-frame focus trap")
          assert.equal(await marker.count(), 0, "choosing a spot does not create a pin")
          await page.keyboard.press("Enter")
          const cancel = page.getByRole("button", { name: "Close comment" })
          const [postBox, cancelBox] = await Promise.all([postComment.boundingBox(), cancel.boundingBox()])
          assert.equal(postBox.y, cancelBox.y, `actions share a row at ${width}px in ${colorScheme}`)
          assert.ok(postBox.x > cancelBox.x + cancelBox.width && postBox.x + postBox.width <= width && cancelBox.x >= 0)
          assert.ok(postBox.height >= 44 && cancelBox.height >= 44)
          const colors = (button) => button.evaluate((el) => {
            const { color, backgroundColor } = getComputedStyle(el)
            return [color, backgroundColor]
          })
          const [postColors, cancelColors] = await Promise.all([colors(postComment), colors(cancel)])
          assert.notEqual(postColors[0], cancelColors[0], "primary uses inverse ink")
          assert.notEqual(postColors[1], cancelColors[1], "primary has a different solid fill")
          assert.equal(await wholePage.count(), 0, "the compose heading is not another whole-page action")
          assert.equal(await focused(page.getByRole("textbox", { name: "Comment on the whole page" })), true)
          assert.equal(await postComment.isEnabled(), false, "empty comment cannot be posted")
          await page.keyboard.press("Escape")
          assert.equal(await focused(addComment), true)
        }
      }
      await page.setViewportSize({ width: 390, height: 750 })
      await t.test("the artifact is still in the keyboard order while writing", async () => {
        await addComment.click()
        await wholePage.click()
        await page.locator("#cancel-draft").focus()
        await page.keyboard.press("Shift+Tab")
        assert.equal(await focused(iframe), true, "there is no composer focus trap")
        await draft.focus()
        await page.keyboard.press("Escape")
        assert.equal(await focused(addComment), true)
      })
      const increment = frame.getByRole("button", { name: "Increment" })
      await addComment.click()
      await page.getByRole("button", { name: "Cancel", exact: true }).click()
      await increment.click()
      assert.equal(await frame.locator("#total").textContent(), "2")
      await addComment.click()
      assert.equal(await marker.count(), 0)
      await increment.click()
      await marker.waitFor({ state: "visible" })
      assert.equal(await frame.locator("#total").textContent(), "2", "placing a comment does not also activate the button")
      await page.keyboard.press("Escape")
      await marker.waitFor({ state: "detached" })
      const lowerTarget = frame.getByRole("button", { name: "Lower target" })
      await addComment.click()
      const [initialFrame, target] = await Promise.all([iframe.boundingBox(), lowerTarget.boundingBox()])
      await lowerTarget.click()
      await marker.waitFor({ state: "visible" })
      const [beforePin, beforeBar] = await Promise.all([marker.boundingBox(), page.locator("#comment").boundingBox()])
      assert.ok(beforeBar.y + beforeBar.height < beforePin.y, "a bottom-edge pin initially opens the bar clear of the pin")
      await page.setViewportSize({ width: 320, height: 680 })
      const reflowedFrame = await iframe.boundingBox()
      assert.notEqual(reflowedFrame.width, initialFrame.width, "the composing iframe still reflows")
      const pinPosition = async () => {
        const [reflowedTarget, pinTip] = await Promise.all([lowerTarget.boundingBox(), marker.evaluate(button => {
          const stem = button.querySelector("span"), style = getComputedStyle(stem)
          return button.getBoundingClientRect().left + parseFloat(style.left) + parseFloat(style.width) * new DOMMatrix(style.transform).a
        })])
        return { reflowedTarget, pinTip }
      }
      // The placement observer repaints on the animation frame after a resize.
      let { reflowedTarget, pinTip } = await pinPosition()
      for (let attempt = 0; attempt < 250 && Math.abs(reflowedFrame.x + pinTip - (reflowedTarget.x + reflowedTarget.width / 2)) >= 3; attempt++) {
        await new Promise((resolve) => setTimeout(resolve, 20))
        ;({ reflowedTarget, pinTip } = await pinPosition())
      }
      assert.ok(Math.abs(reflowedFrame.x + pinTip - (reflowedTarget.x + reflowedTarget.width / 2)) < 3,
        "the pin tip follows the target after the iframe reflows")
      await draft.fill("An explicit lower pin")
      await postComment.click()
      await page.getByText("Sent to the sharer", { exact: true }).waitFor()
      const anchor = (await list()).comments[1].anchor
      assert.equal(anchor.label, "Lower target")
      assert.equal(anchor.width, Math.round(initialFrame.width))
      assert.equal(anchor.height, Math.round(initialFrame.height))
      assert.ok(Math.abs(anchor.x - (target.x + target.width / 2 - initialFrame.x) / initialFrame.width) < 0.004)
      assert.ok(Math.abs(anchor.y - (target.y + target.height / 2 - initialFrame.y) / initialFrame.height) < 0.004)
      assert.equal(await marker.isVisible(), true, "the posted marker remains visible")
      await page.getByRole("button", { name: "Add comment" }).click()
      await page.getByRole("button", { name: "Comment on the whole page" }).click()
      await page.getByPlaceholder("Comment…").fill("Unsent words")
      const expired = { ...edit, release: crypto.randomUUID() }
      assert.equal((await owner("claimUpdate", { ...expired, fixtureNow: 20_000 })).status, 200)
      assert.equal((await owner("seal", { ...expired, fixtureNow: 140_000 })).status, 409)
      assert.equal((await owner("activate", { ...expired, fixtureNow: 140_001 })).status, 409)
      assert.equal((await asset()).status, 200)
      assert.equal((await owner("claimUpdate", { ...candidate, fixtureNow: 140_000 })).status, 200)
      assert.equal((await owner("seal", { ...expired, fixtureNow: 140_001 })).status, 409)
      assert.equal((await owner("seal", { ...candidate, fixtureNow: 140_001 })).status, 200)
      assert.equal((await owner("claimUpdate", { ...expired, fixtureNow: 500_000 })).status, 409, "a sealed candidate cannot be superseded by an expired one")
      assert.equal((await owner("activate", { ...candidate, fixtureNow: 500_000 })).status, 200, "a sealed latest candidate can recover after the upload deadline")
      assert.deepEqual(await (await owner("discard", candidate)).json(), { discarded: false }, "a late rollback cannot delete the active candidate")
      assert.deepEqual(await (await stagedAsset()).json(), { differentRelease: true })
      assert.equal((await asset()).status, 404)
      assert.match(await (await fetch(shell)).text(), /staged\.invalid/)
      assert.equal((await post(shell, csrf, { release: candidate.release, idempotencyKey: crypto.randomUUID() })).status, 200)
      assert.deepEqual((await list()).comments.map(({ version, release }) => [version, release]),
        [[2, link.release], [2, link.release], [3, candidate.release]])
      assert.equal((await owner("stop")).status, 200)
      assert.equal((await stagedAsset()).status, 404)
      assert.equal((await owner("activate", candidate)).status, 409)
      await page.getByRole("button", { name: "Post comment" }).click()
      await page.getByText(/This link is no longer available/).waitFor()
      assert.equal(await page.locator("iframe").count(), 0)
      assert.equal(await page.getByPlaceholder("Comment…").inputValue(), "Unsent words")
    } finally {
      await browser.close()
    }
    assert.equal((await owner("stop")).status, 200)
    assert.equal((await asset()).status, 404)
    assert.equal((await fetch(content + "/data.json", { headers: { "If-None-Match": "*" } })).status, 404)
    assert.equal((await worker.dispatchFetch("http://preview.invalid/data.json")).status, 404)
    assert.equal((await status()).status, 404)
    assert.equal((await post(shell)).status, 404)
    assert.equal((await owner("activate")).status, 409)
    const ids = (await (await owner("feed", { after: "0" })).json()).events.map((item) => item.id)
    await Promise.all(ids.map((id) => owner("ackFeed", { id })))
    assert.deepEqual(await (await owner("ackFeed", { id: ids[0] })).json(), { after: ids.at(-1) }, "a stale replay ACK cannot regress the cursor")
    await worker.dispose()
    worker = create()
    await worker.ready
    assert.equal((await asset()).status, 404, "stop survives restart")
    assert.equal((await list()).comments.length, 3)
    assert.deepEqual(await (await owner("claimAlert", { id: event.id, release: event.release, bucket })).json(), { claimed: false })
    assert.deepEqual(await (await owner("feed")).json(), { after: ids.at(-1), events: [] })
    const next = { publicationID: "art_next", generation: "ee11d24c-b3ae-435a-abe8-4abcd690bddf" }
    assert.equal((await owner("reserve", next)).status, 200)
    assert.equal((await owner("seal", next)).status, 200)
    assert.equal((await owner("activate", next)).status, 200)
    assert.equal((await owner("stop")).status, 200, "stop retry only closes the old generation")
    assert.deepEqual(await (await owner("settings", next)).json(), { allowComments: false, state: "active", release: link.release })
  } finally {
    await worker.dispose()
  }
})
