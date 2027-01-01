import assert from "node:assert/strict"
import { mkdtemp } from "node:fs/promises"
import { join } from "node:path"
import { pathToFileURL } from "node:url"
import { test } from "node:test"
import { setTimeout as delay } from "node:timers/promises"
import { installPublicOwner } from "./public-runtime.mjs"
import { publicAuthority } from "./public-owner.mjs"
import { linkKey } from "./guarded-publisher.mjs"

const here = new URL(".", import.meta.url).pathname
const domain = "sharing.fixture.test"
const suffix = "unbound-share." + domain
const owner = "https://owner-" + suffix
const token = "synthetic-test-bearer-local-only-for-worker"
const closed = "This page is no longer shared."
const link = {
  artifactID: "art_example", publicationID: "art_copy",
  generation: "11111111-1111-4111-8111-111111111111",
  release: "22222222-2222-4222-8222-222222222222", entry: "index.html",
  shell: "https://page-11111111111141118111111111111111-" + suffix,
  content: "https://content-22222222222242228222222222222222-" + suffix,
}

async function worker(root, legacy = false) {
  const deps = process.env.PUBLIC_LINK_TEST_DEPS
  assert.ok(deps, "Set PUBLIC_LINK_TEST_DEPS to the local Miniflare package directory")
  const { Miniflare, convertV4MiniflareOptions } = await import(pathToFileURL(join(deps, "miniflare/dist/src/index.js")))
  root ??= await mkdtemp("/tmp/opencode/stable-worker.")
  const names = ["stable-router", "stable-hosts", "public-viewer", "public-shell", "guest-composer", "guest-comment-store", "guest-placement", "public-control", "guest-comment-write", "stable-assets"]
  const modules = names.map((name) => ({ type: "ESModule", path: join(here, name + ".mjs") }))
  if (legacy) modules.unshift({ type: "ESModule", path: join(here, "fixture-legacy-comments.mjs"), contents: `
    import { PublicLinks as Current } from "./public-control.mjs"
    export { default } from "./stable-router.mjs"
    export class PublicLinks extends Current {
      constructor(ctx, env) {
        super(ctx, env)
        if (this.rows("PRAGMA table_info(comments)").some(({ name }) => name === "state"))
          this.sql.exec("ALTER TABLE comments DROP COLUMN state")
      }
      owner(op, body) {
        if (op === "capabilities") return { status: 400, value: {} }
        return super.owner(op, body)
      }
    }
  ` })
  return new Miniflare(convertV4MiniflareOptions({
    host: "127.0.0.1", cf: false, telemetry: { enabled: false }, resourcePersistencePath: root,
    workers: [{
      name: "stable", compatibilityDate: "2026-11-01", modulesRoot: here,
      modules,
      durableObjects: { LINKS: { className: "PublicLinks", useSQLite: true } },
      bindings: { SHARE_DOMAIN: domain, OWNER_TOKEN: token },
    }],
  }))
}

test("unknown stable links return a friendly uncached 404; unrelated and owner host paths are isolated", async () => {
  const cf = await worker()
  try {
    const stable = await cf.getWorker("stable")
    const page = await stable.fetch(link.shell + "/")
    assert.equal(page.status, 404)
    assert.equal(await page.text(), closed)
    assert.equal(page.headers.get("Cache-Control"), "private, no-store")
    const head = await stable.fetch(link.shell + "/", { method: "HEAD" })
    assert.equal(head.status, 404)
    assert.equal(await head.text(), "")
    const body = JSON.stringify(link)
    for (const host of [link.shell, link.content, "https://unrelated." + domain, "https://prefix.owner-" + suffix]) {
      const off = await stable.fetch(host + "/owner/reserve", { method: "POST", headers: { Authorization: "Bearer " + token }, body })
      assert.equal(off.status, 404)
    }
    assert.equal((await stable.fetch(owner + "/owner/reserve", { method: "POST", body })).status, 401)
  } finally { await cf.dispose() }
})

test("private feedback state has an exact CAS, survives restart and replays hints without new alerts", async () => {
  const root = await mkdtemp("/tmp/opencode/stable-feedback.")
  let cf = await worker(root, true)
  const pair = { artifactID: link.artifactID, publicationID: link.publicationID }
  const scope = "/original", identity = "live-state-fixture"
  const binding = linkKey(`public:${identity}:`, link.release), receipt = { ...pair, scope, owner: "ses_original" }
  const values = new Map([[binding, receipt]])
  const hints = [], pushes = []
  let runtime
  let lostAck = false
  const send = async (url, init) => (await cf.getWorker("stable")).fetch(url, init)
  const control = publicAuthority(owner, token, send)
  const sendAsGuest = async (url, init) => cf.dispatchFetch(url, init)
  const waitFor = async (condition) => {
    for (let i = 0; i < 120 && !condition(); i++) await delay(50)
    assert.ok(condition(), "timed out waiting for feedback delivery")
  }
  const start = async () => {
    const native = async (id) => ({ location: { directory: id === "art_foreign" ? "/foreign" : scope },
      data: { info: { id, sessionID: "ses_original", provider: "local", visibility: "local" } } })
    const authority = async (op, input) => {
      const result = await control(op, input)
      if (op === "ackCommentStateFeed" && lostAck) throw new Error("Ack response was lost after commit")
      return result
    }
    let watching
    authority.watch = () => {
      const events = new EventTarget()
      let socket, closed = false
      events.close = () => { closed = true; socket?.close() }
      const opened = send(owner + "/owner/watch", { headers: { Authorization: "Bearer " + token, Upgrade: "websocket" } })
        .then((response) => {
          socket = response.webSocket
          if (closed) return socket.close()
          socket.addEventListener("message", () => events.dispatchEvent(new Event("message")))
          socket.addEventListener("close", () => events.dispatchEvent(new Event("close")))
          socket.accept()
          events.dispatchEvent(new Event("open"))
        })
      watching = opened
      return events
    }
    const storage = {
      get: async (key) => values.get(key), set: async (key, value) => values.set(key, value), remove: async (key) => values.delete(key),
      scan: async ({ prefix }) => ({ entries: [...values].filter(([key]) => key.startsWith(prefix)).map(([key, value]) => ({ key, value })) }),
    }
    let methods
    native.project = async () => "fixture-project"
    const installed = await installPublicOwner({
      storage, location: { directory: scope },
      session: { get: async ({ sessionID }) => ({ id: sessionID, projectID: "fixture-project", location: { directory: scope } }) },
      experimental: { push: { hook: async () => {}, send: async (alert) => pushes.push(alert) } },
      rpc: { register: async (_, value) => { methods = value; return { events: { emit: async (...args) => hints.push(args) } } } },
    }, { native, authority, identity })
    await watching
    return { ...installed, methods }
  }
  const guestSnapshot = async (response) => {
    const normalized = (value) => value.replaceAll(/(?:nonce-)?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/g,
      (match) => match.startsWith("nonce-") ? "nonce-<nonce>" : match === link.release ? match : "<nonce>")
    return { status: response.status,
      headers: [...response.headers].filter(([name]) => name !== "date").map(([name, value]) => [name, normalized(value)]),
      body: normalized(await response.text()) }
  }
  try {
    const html = "<h1>Original shared bytes</h1>"
    await control("reserve", link)
    await control("stageFiles", { ...link, files: [{ path: "index.html", type: "text/html", size: html.length }] })
    await control("stageFileChunk", { ...link, path: "index.html", index: 0, base64: Buffer.from(html).toString("base64") })
    await control("seal", link); await control("activate", link)
    await control("set", { ...link, allowComments: true })
    const session = await send(link.shell + "/__unbound/status", { headers: { "Sec-Fetch-Site": "same-origin" } })
    const cookie = session.headers.get("Set-Cookie").split(";")[0], { csrf } = await session.json()
    const post = () => sendAsGuest(link.shell + "/__unbound/comment", {
      method: "POST", headers: { Origin: link.shell, Cookie: cookie, "X-Unbound-CSRF": csrf, "Content-Type": "application/json" },
      body: JSON.stringify({ release: link.release, idempotencyKey: "00000000-0000-4000-8000-000000000001", text: "Private fixture" }),
    })
    const postBefore = await guestSnapshot(await post())
    assert.equal(postBefore.status, 200)
    assert.equal(postBefore.body, "{}")
    const guestPages = async () => Promise.all([link.shell + "/", link.content + "/index.html"].map(async (url) => guestSnapshot(await send(url))))
    const pagesBefore = await guestPages()
    assert.ok(pagesBefore.every(({ status }) => status === 200))
    const legacy = await control("list", pair)
    assert.equal(legacy.comments[0].state, undefined, "old readers must keep the old shape")
    await cf.dispose()
    cf = await worker(root)
    runtime = await start()
    const { methods } = runtime
    assert.equal((await methods.publicLinkCapabilities()).managesCommentState, true)
    assert.deepEqual(await methods.listVisitorComments(pair), { comments: [{ ...legacy.comments[0], state: "open" }] })
    await waitFor(() => hints.length === 1 && pushes.length === 1)
    const expectedHint = ["visitorCommentsChanged", { artifactID: link.artifactID }]
    assert.deepEqual(hints, [expectedHint])
    const input = { ...pair, release: link.release, commentID: "1", expectedState: "open", state: "done" }
    const exact = { ...pair, release: link.release, commentID: "1" }
    assert.deepEqual(await methods.readVisitorComment(exact), { status: "current", comment: { ...legacy.comments[0], state: "open" } })
    assert.deepEqual(await methods.resolveVisitorCommentDestination(exact), { sessionID: "ses_original", sourceSessionID: "ses_original" })
    for (const wrong of [
      { artifactID: "art_foreign" }, { artifactID: "art_other" }, { publicationID: "art_other" },
      { release: crypto.randomUUID() }, { commentID: "2" },
    ]) assert.match((await methods.setVisitorCommentState({ ...input, ...wrong })).problem, /unavailable/i)
    values.set(binding, { ...receipt, scope: "/wrong-original-project" })
    assert.match((await methods.setVisitorCommentState(input)).problem, /unavailable/i)
    values.set(binding, receipt)
    const denied = await send(owner + "/owner/setVisitorCommentState", {
      method: "POST", body: JSON.stringify(input),
    })
    assert.equal(denied.status, 401)
    for (const wrong of [{ artifactID: "art_other" }, { release: crypto.randomUUID() }])
      await assert.rejects(control("setVisitorCommentState", { ...input, ...wrong }), { status: 404 })
    const collision = await Promise.all([methods.setVisitorCommentState(input), methods.setVisitorCommentState(input)])
    assert.equal(collision.filter(({ comment }) => comment?.state === "done").length, 1)
    assert.match(collision.find(({ problem }) => problem).problem, /changed/i)
    await waitFor(() => hints.length === 2)
    assert.equal((await methods.setVisitorCommentState({ ...input, expectedState: "done" })).comment.state, "done")
    assert.deepEqual(await guestPages(), pagesBefore)
    assert.deepEqual(await guestSnapshot(await post()), postBefore)
    assert.deepEqual(await control("list", pair), legacy)
    await control("stop", link)
    runtime.dispose()
    runtime = undefined
    // Simulate losing the Worker wake while the paired plugin is offline.
    const reopen = { ...input, expectedState: "done", state: "open" }
    assert.equal((await control("setVisitorCommentState", reopen)).comment.state, "open")
    await cf.dispose()
    cf = await worker(root)
    runtime = await start()
    await waitFor(() => hints.length === 3)
    assert.deepEqual(hints, [expectedHint, expectedHint, expectedHint])
    assert.equal(pushes.length, 1, "marking cannot claim a new alert")
    assert.deepEqual(await runtime.methods.listVisitorComments(pair), { comments: [{ ...legacy.comments[0], state: "open" }] })
    lostAck = true
    assert.equal((await runtime.methods.setVisitorCommentState(input)).comment.state, "done", "closed feedback remains actionable")
    await waitFor(() => hints.length === 4)
    assert.equal(pushes.length, 1)
    assert.deepEqual(await control("feed", {}), { after: "1", events: [] }, "state changes are not new guest comments")
  } finally {
    runtime?.dispose()
    await cf.dispose()
  }
})

test("every stable asset is denied before activation, belongs to its exact hostname and is uncached after Stop", async () => {
  const cf = await worker()
  try {
    const stable = await cf.getWorker("stable")
    const send = (op, extras) => stable.fetch(owner + "/owner/" + op, {
      method: "POST", headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
      body: JSON.stringify({ ...link, ...extras }),
    })
    const entry = "<h1>Stable synthetic fixture</h1>"
    const variants = {
      "index.html": entry,
      "head.html": "<!doctype html><html><head><title>Explicit head</title></head><body><p>Page</p></body></html>",
      "doctype.html": "<!doctype html><p>Only doctype and content</p>",
      "comments.html": "<!--before doctype--><!doctype html><!--before html--><html lang='en'><p>Commented</p></html>",
      "meta.html": "<!doctype html><html><meta http-equiv='Content-Security-Policy' content=\"script-src 'none'\"><p>Implicit head policy</p>",
      "raw.html": "<!doctype html><title>Page title</title><template><p>Inert metadata</p></template>Text first",
      "vector.svg": "<svg xmlns='http://www.w3.org/2000/svg'><title>Vector</title></svg>",
    }
    const asset = (path, init) => stable.fetch(link.content + path, init)
    assert.equal((await send("reserve")).status, 200)
    assert.equal((await send("stageFiles", { files: Object.entries(variants).map(([path, text]) => ({
      path, type: path.endsWith(".svg") ? "image/svg+xml" : "text/html; charset=utf-8", size: Buffer.byteLength(text),
    })) })).status, 200)
    for (const [path, text] of Object.entries(variants))
      assert.equal((await send("stageFileChunk", { path, index: 0, base64: Buffer.from(text).toString("base64") })).status, 200)
    assert.equal((await asset("/index.html")).status, 404)
    assert.equal((await send("seal")).status, 200)
    assert.equal((await send("activate")).status, 200)
    const frame = await stable.fetch(link.shell + "/")
    assert.equal(frame.status, 200)
    assert.ok((await frame.text()).includes(link.content + "/index.html"))
    const html = await asset("/index.html")
    assert.equal(html.status, 200)
    assert.equal(await html.text(), entry)
    for (const [name, raw] of Object.entries(variants)) {
      const framed = await asset("/" + name, { headers: { "Sec-Fetch-Dest": "iframe" } })
      assert.equal(framed.status, 200)
      const framedHTML = await framed.text()
      const helpers = [...framedHTML.matchAll(/<script[^>]*>.*?<\/script>/gs)]
      assert.equal(helpers.length, name.endsWith(".svg") ? 0 : 1, name + " helper count")
      if (helpers.length) {
        assert.match(helpers[0][0], /unbound-guest-placement/)
        assert.equal(framedHTML.replace(helpers[0][0], ""), raw, "no published bytes were replaced for " + name)
        for (const prefix of [/<!doctype html>/i, /<meta [^>]*content-security-policy[^>]*>/i, /<\/template>/i]) {
          const matched = prefix.exec(raw)
          if (matched) assert.ok(framedHTML.indexOf(matched[0]) < helpers[0].index, "helper follows " + matched[0])
        }
      } else assert.equal(framedHTML, raw)
      assert.equal(framed.headers.get("Content-Security-Policy"), html.headers.get("Content-Security-Policy"))
      assert.equal(framed.headers.get("Permissions-Policy"), html.headers.get("Permissions-Policy"))
    }
    assert.equal((await asset("/index.html")).headers.get("Content-Length"), String(entry.length))
    assert.equal((await asset("/index.html", { method: "HEAD" })).headers.get("Content-Length"), String(entry.length))
    assert.equal(html.headers.get("Cache-Control"), "private, no-store, no-transform")
    assert.equal(html.headers.get("Cloudflare-CDN-Cache-Control"), "no-store")
    assert.equal(frame.headers.get("Cache-Control"), "private, no-store, no-transform")
    assert.equal(html.headers.get("Access-Control-Allow-Origin"), "*")
    assert.match(frame.headers.get("Permissions-Policy"), /microphone=\(self\)/)
    assert.equal(html.headers.get("Permissions-Policy"), "microphone=()")
    assert.equal((await asset("/", { method: "HEAD" })).headers.get("Permissions-Policy"), "microphone=()")
    assert.ok(html.headers.get("Content-Security-Policy").includes("connect-src " + link.content + " data: blob:"))
    assert.ok(html.headers.get("Content-Security-Policy").includes("worker-src blob:"))
    assert.ok(!html.headers.get("Content-Security-Policy").includes("allow-same-origin"))
    assert.equal(html.headers.get("ETag"), null)
    assert.equal((await asset("/index.html", { headers: { Via: "1.1 image-resizing" } })).status, 404, "do not seed an independently cached image derivative")
    assert.equal(await (await asset("/", { method: "HEAD" })).text(), "")
    assert.equal((await stable.fetch(link.shell + "/index.html")).status, 404)
    assert.equal((await asset("/0-unbound-copy.json")).status, 404)
    assert.equal((await send("stop")).status, 200)
    assert.equal(await (await stable.fetch(link.shell + "/")).text(), closed)
    for (const path of ["/", "/index.html"]) {
      const file = await asset(path, { headers: { "If-None-Match": "*", Range: "bytes=0-40" } })
      assert.equal(file.status, 404)
      assert.equal(file.headers.get("Cache-Control"), "private, no-store")
      assert.equal(await file.text(), closed)
    }
  } finally { await cf.dispose() }
})
test("retrying feedback on one stable link does not exhaust the allowance for another", async () => {
  const cf = await worker()
  try {
    const stable = await cf.getWorker("stable")
    const generation = crypto.randomUUID(), release = crypto.randomUUID()
    const other = { ...link, artifactID: "art_other", publicationID: "art_other_copy", generation, release,
      shell: "https://page-" + generation.replaceAll("-", "") + "-" + suffix,
      content: "https://content-" + release.replaceAll("-", "") + "-" + suffix }
    const comment = async (target) => {
      const send = (op, extra) => stable.fetch(owner + "/owner/" + op, {
        method: "POST", headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
        body: JSON.stringify({ ...target, ...extra }),
      })
      for (const [op, extra] of [
        ["reserve"], ["stageFiles", { files: [{ path: "index.html", type: "text/html", size: 0 }] }],
        ["seal"], ["activate"], ["set", { allowComments: true }],
      ]) assert.equal((await send(op, extra)).status, 200)
      const status = await stable.fetch(target.shell + "/__unbound/status", { headers: { "Sec-Fetch-Site": "same-origin" } })
      const { csrf } = await status.json()
      const cookie = status.headers.get("Set-Cookie").split(";")[0]
      const body = JSON.stringify({ release: target.release, idempotencyKey: crypto.randomUUID(), text: "Synthetic" })
      return () => cf.dispatchFetch(target.shell + "/__unbound/comment", {
        method: "POST", body, headers: { Origin: target.shell, Cookie: cookie, "Content-Type": "application/json", "X-Unbound-CSRF": csrf },
      })
    }
    const postA = await comment(link), postB = await comment(other)
    assert.equal((await postA()).status, 200, "initial feedback should be allowed")
    for (let i = 0; i < 60; i += 10) await Promise.all(Array.from({ length: 10 }, postA))
    assert.equal((await postB()).status, 200)
  } finally { await cf.dispose() }
})
