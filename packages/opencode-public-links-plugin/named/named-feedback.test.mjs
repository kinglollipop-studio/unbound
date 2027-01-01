import assert from "node:assert/strict"
import { createHash } from "node:crypto"
import { test } from "node:test"

import { installNamedFeedback, namedFeedbackTransport } from "./named-feedback.mjs"
const directory = "/fixtures/project"
const projectID = "fixture-main-project"
const generation = "319409e7-a1e0-400f-8012-5069793fabea"
const receipt = { artifactID: "art_reviewed", release: "42260b6b-6a09-400b-8a24-b077e1e64d01",
  entry: "index.html", sourceSessionID: "ses_reviewed", sourceVersion: 24, sourceUpdatedAt: 10_001 }
const aliasFor = (authorityID) => createHash("sha256").update(JSON.stringify([authorityID, receipt.artifactID])).digest("hex")
let nextAuthority = 0

function fixture() {
  const authorityID = `9f550ad3-0af4-43be-b87a-${String(++nextAuthority).padStart(12, "0")}`
  const reviewed = { ...receipt, shareKey: aliasFor(authorityID) }
  const values = new Map(), hints = [], pushes = [], calls = [], claimed = new Set(), watches = []
  const source = { location: { directory }, data: { info: { id: receipt.artifactID, title: "Fall Budget", provider: "local",
    visibility: "local", entry: receipt.entry, sessionID: receipt.sourceSessionID, time: { updated: receipt.sourceUpdatedAt } } } }
  const session = { id: receipt.sourceSessionID, projectID, location: { directory }, time: {} }
  let cursor = "0", time = 0, loseAck = false, loseClaim = false
  const events = [], timers = new Map()
  const clock = { now: () => time, clear: (id) => timers.delete(id), set(fn, delay) {
    const id = Symbol(); timers.set(id, { fn, at: time + delay }); return id
  } }
  const storage = {
    get: async (key) => structuredClone(values.get(key)),
    set: async (key, value) => { values.set(key, structuredClone(value)) },
    remove: async (key) => { values.delete(key) },
    scan: async ({ prefix, after = "", limit }) => {
      const keys = [...values.keys()].filter(k => k.startsWith(prefix) && k > after).sort()
      return { entries: keys.slice(0, limit).map(key => ({ key, value: structuredClone(values.get(key)) })),
        next: keys.length > limit ? keys[limit - 1] : undefined }
    },
  }
  const ctx = { storage, location: { directory },
    session: { get: async ({ sessionID }) => sessionID === session.id ? structuredClone(session) : undefined },
    experimental: { push: { send: async (value) => { pushes.push(value) } } } }
  const comment = (id, fields = {}) => ({ id, generation, release: reviewed.release, entry: reviewed.entry,
    publishVersion: reviewed.sourceVersion, ...fields })
  const comments = new Map()
  const event = (id, fields = {}) => ({ id, shareID: reviewed.shareKey, release: reviewed.release, generation,
    kind: "created", commentID: id, ...fields })
  const native = async (id) => id === receipt.artifactID ? structuredClone(source) : undefined
  native.project = async (scope) => scope === directory ? projectID : undefined
  native.projectDetails = async (scope) => {
    const id = await native.project(scope)
    if (id) return { id, name: "Alderwick" }
  }
  native.revision = async (scope, id, version) => scope === directory && id === receipt.artifactID && version === receipt.sourceVersion
    ? { found: true, artifactID: id, revision: version, meta: { serverUpdatedTime: receipt.sourceUpdatedAt, entry: receipt.entry } }
    : undefined
  const settings = { authorityID, native,
    emit: async (payload) => { hints.push(payload) }, clock, transport: {
      watch() {
        const watch = new EventTarget()
        watch.close = () => watch.dispatchEvent(new Event("close"))
        watches.push(watch)
        return watch
      },
      async feed() {
        calls.push("feed")
        return { after: cursor, events: events.filter(event => +event.id > +cursor) }
      },
      async ack(id) {
        calls.push(["ack", id])
        if (loseAck) { loseAck = false; throw new Error("connection dropped before acknowledgement") }
        cursor = id
      },
      async read(shareID, commentID) {
        return shareID === reviewed.shareKey ? comments.get(commentID) ?? comment(commentID) : undefined
      },
      async claim(input) {
        calls.push(["claim", input])
        if (claimed.has(input.id)) return false
        claimed.add(input.id)
        if (loseClaim) { loseClaim = false; throw new Error("connection dropped after claiming") }
        return true
      },
    } }
  return { authorityID, reviewed, ctx, settings, events, event, comments, comment, source, session, hints, pushes, calls, claimed, watches,
    loseAck: () => { loseAck = true }, loseClaim: () => { loseClaim = true }, async tick(ms) {
      const until = time + ms
      while (true) {
        const entry = [...timers].sort((a, b) => a[1].at - b[1].at)[0]
        if (!entry || entry[1].at > until) break
        const [id, { fn, at }] = entry
        timers.delete(id); time = at; await fn()
      }
      time = until
    } }
}

async function start(t, f) {
  const runtime = await installNamedFeedback(f.ctx, f.settings)
  t.after(runtime.dispose)
  return runtime
}

test("publish-time receipt refuses a wrong native identity, alias, source release metadata, or chat", async (t) => {
  const f = fixture()
  const runtime = await start(t, f)
  for (const fields of [
    { artifactID: "art_different" }, { shareKey: "0".repeat(64) }, { release: "not-a-release" },
    { sourceSessionID: "ses_different" }, { entry: "other.html" }, { sourceVersion: 25 },
  ]) await assert.rejects(runtime.recordRelease({ ...f.reviewed, ...fields }), /verify/i)
  f.session.location.workspaceID = "wsp_other"
  await assert.rejects(runtime.recordRelease(f.reviewed), /verify/i)
  f.session.location.workspaceID = undefined
  await runtime.recordRelease(f.reviewed)
})

test("source witness stays tied to the confirmed release and is not inferred from legacy receipts", async (t) => {
  const f = fixture()
  const runtime = await start(t, f)
  const sourceDigest = "a".repeat(64)
  const input = { ...f.reviewed, generation, publishVersion: f.reviewed.sourceVersion }
  await runtime.recordRelease({ ...f.reviewed, sourceDigest })
  assert.equal(await runtime.sourceForRelease(input), undefined)
  assert.equal(await runtime.confirmRelease(input), true)
  f.source.data.info.time.updated = 20_000
  assert.deepEqual(await runtime.sourceForRelease(input), {
    sourceUpdatedAt: f.reviewed.sourceUpdatedAt, sourceDigest, sourceVersion: f.reviewed.sourceVersion,
  })
  assert.equal(await runtime.sourceForRelease({ ...input, publishVersion: 25 }), undefined)
  assert.equal(await runtime.sourceForRelease({ ...input, generation: crypto.randomUUID() }), undefined)
  assert.equal(await runtime.sourceForRelease({ ...input, entry: "other.html" }), undefined)
  const legacy = fixture()
  const old = await start(t, legacy)
  await old.recordRelease(legacy.reviewed)
  const oldInput = { ...legacy.reviewed, generation, publishVersion: legacy.reviewed.sourceVersion }
  assert.equal(await old.confirmRelease(oldInput), true)
  assert.equal(await old.sourceForRelease(oldInput), undefined)
})

test("an authenticated wake replays just the verified alias and release, never the socket contents", async (t) => {
  const f = fixture()
  const runtime = await start(t, f)
  await runtime.recordRelease(f.reviewed)
  f.comments.set("3", f.comment("3", { entry: "untested.html" }))
  f.comments.set("4", f.comment("4", { email: "long-address".repeat(5) + "@example.org",
    message: "<b>Keep this text</b>\n" + "x".repeat(140) }))
  f.events.push(f.event("1", { shareID: "0".repeat(64) }),
    f.event("2", { release: "6ab19a88-247e-4916-8926-8f7c702d60d5" }),
    f.event("3"), f.event("4"), f.event("5", { generation: "d37f6bd4-13b2-47cb-819a-cf5a9a7fcb27" }))
  await f.tick(5_000)
  assert.deepEqual(f.calls, [])
  f.watches[0].dispatchEvent(new MessageEvent("message", { data: JSON.stringify({ id: "5" }) }))
  await f.tick(5_000)
  assert.deepEqual(f.hints, [])
  f.watches[0].dispatchEvent(new Event("open"))
  await f.tick(5_000)
  assert.deepEqual(f.hints, [{ artifactID: receipt.artifactID }])
  assert.deepEqual(f.pushes, [{ id: `unbound.named-links:${f.authorityID}:4`, sessionID: receipt.sourceSessionID,
    title: "Comment on Fall Budget · Alderwick",
    body: "long-addresslong-addresslong-ad…: <b>Keep this text</b> " + "x".repeat(97) + "…" }])
  const [ack, claim] = f.calls.filter(Array.isArray)
  assert.deepEqual(ack, ["ack", "5"])
  assert.deepEqual(claim, ["claim", { id: "4", release: f.reviewed.release, bucket: claim[1].bucket }])
  assert.match(claim[1].bucket, /^[a-f0-9]{64}$/)
  f.watches[0].dispatchEvent(new MessageEvent("message", { data: JSON.stringify({ id: "100" }) }))
  await f.tick(300_000)
  assert.equal(f.calls.filter(call => call === "feed").length, 1)
})

test("an old release can alert its original chat after a new edit, but not after the session or artifact moves", async (t) => {
  const f = fixture()
  const runtime = await start(t, f)
  await runtime.recordRelease(f.reviewed)
  f.source.data.info.entry = "edited.html"
  f.source.data.info.time.updated = 100
  f.events.push(f.event("1"))
  f.watches[0].dispatchEvent(new Event("open"))
  await f.tick(1_000)
  assert.equal(f.pushes.length, 1)
  f.session.location.directory = "/other"
  f.events.push(f.event("2"))
  f.watches[0].dispatchEvent(new MessageEvent("message", { data: "changed" }))
  await f.tick(1_000)
  f.session.location.directory = directory
  f.source.location.workspaceID = "wsp_other"
  f.events.push(f.event("3"))
  f.watches[0].dispatchEvent(new MessageEvent("message", { data: "changed" }))
  await f.tick(1_000)
  assert.equal(f.hints.length, 1)
  assert.deepEqual([...f.claimed], ["1"])
})

test("a verified sender stays visible if a comment has no printable preview", async (t) => {
  const f = fixture()
  const runtime = await start(t, f)
  await runtime.recordRelease(f.reviewed)
  f.comments.set("1", f.comment("1", { email: "guest@example.org", message: "\u0001" }))
  f.events.push(f.event("1"))
  f.watches[0].dispatchEvent(new Event("open"))
  await f.tick(1_000)
  assert.equal(f.pushes[0]?.body, "guest@example.org left a private comment on this artifact.")
})

test("a lost feed acknowledgement does not produce a second hint or push after restart", async (t) => {
  const f = fixture()
  const runtime = await start(t, f)
  await runtime.recordRelease(f.reviewed)
  f.loseAck()
  f.events.push(f.event("1"))
  f.watches[0].dispatchEvent(new Event("open"))
  await f.tick(1_000)
  assert.equal(f.pushes.length, 1)
  runtime.dispose()
  await start(t, f)
  f.watches[1].dispatchEvent(new Event("open"))
  await f.tick(1_000)
  assert.deepEqual(f.calls.filter(call => call[0] === "ack"), [["ack", "1"], ["ack", "1"]])
  assert.equal(f.hints.length, 1)
  assert.equal(f.pushes.length, 1)
})

test("a lost durable claim response is not retried as a push", async (t) => {
  const f = fixture()
  const runtime = await start(t, f)
  await runtime.recordRelease(f.reviewed)
  f.loseClaim()
  f.events.push(f.event("1"))
  f.watches[0].dispatchEvent(new Event("open"))
  await f.tick(30_000)
  assert.equal(f.calls.filter(call => call[0] === "claim").length, 2)
  assert.equal(f.pushes.length, 0)
})

test("a non-default workspace does not connect to the authority", async (t) => {
  const f = fixture()
  f.ctx.location.workspaceID = "wsp_alternate"
  await assert.rejects(async () => installNamedFeedback(f.ctx, f.settings), /location/i)
  assert.deepEqual(f.watches, [])
})
test("an owner status update refreshes the artifact but does not claim or push", async (t) => {
  const f = fixture()
  const runtime = await start(t, f)
  await runtime.recordRelease(f.reviewed)
  f.events.push(f.event("1", { kind: "status" }))
  f.watches[0].dispatchEvent(new Event("open"))
  await f.tick(1_000)
  assert.deepEqual(f.hints, [{ artifactID: receipt.artifactID }])
  assert.equal(f.pushes.length, 0)
  assert.equal(f.claimed.size, 0)
})

test("the private transport pins all routes to the owner origin, keeps auth in headers, and redacts failures", async () => {
  assert.equal(typeof namedFeedbackTransport, "function")
  const f = fixture(), calls = []
  const config = { ownerOrigin: "https://owner.example.invalid", visitorOrigin: "https://visitor.example.invalid",
    authorityID: f.authorityID, ownerToken: "K".repeat(48) }
  const endpoint = (path) => config.ownerOrigin + path
  const connect = (url, options) => { calls.push(["socket", String(url), options.headers]); return {} }
  const send = async (url, { method, redirect, headers, body }) => {
    calls.push([method, String(url), headers, body])
    assert.equal(redirect, "error")
    switch (String(url)) {
      case endpoint("/feedback/feed"): return Response.json({ after: "0", events: [f.event("1")] })
      case endpoint("/feedback/ack"): return Response.json({ after: "1" })
      case endpoint("/feedback/claim"): return Response.json({ claimed: true })
      case endpoint("/shares/" + f.reviewed.shareKey + "/comments/1"):
        return Response.json({ comment: { ...f.comment("1"), email: "visitor@example.invalid", message: "private text" } })
      default: throw new Error(config.ownerToken)
    }
  }
  const transport = namedFeedbackTransport(config, { send, connect })
  transport.watch()
  assert.deepEqual(await transport.feed(), { after: "0", events: [f.event("1")] })
  const item = await transport.read(f.reviewed.shareKey, "1")
  assert.deepEqual(item, f.comment("1"))
  await transport.ack("1")
  assert.equal(await transport.claim({ id: "1", release: receipt.release, bucket: "a".repeat(64) }), true)
  assert.deepEqual(calls.map(([method, url]) => [method, url]), [
    ["socket", "wss://owner.example.invalid/feedback/watch"], ["GET", endpoint("/feedback/feed")],
    ["GET", endpoint("/shares/" + f.reviewed.shareKey + "/comments/1")],
    ["POST", endpoint("/feedback/ack")], ["POST", endpoint("/feedback/claim")],
  ])
  assert.ok(calls.every(([, url, headers]) => !url.includes(config.ownerToken) && headers.Authorization === "Bearer " + config.ownerToken))
  assert.deepEqual(JSON.parse(calls[3][3]), { id: "1" })
  assert.deepEqual(JSON.parse(calls[4][3]), { id: "1", release: receipt.release, bucket: "a".repeat(64) })
  await assert.rejects(transport.read("../x", "1"), /verify/i)
  assert.equal(calls.length, 5)
  const broken = namedFeedbackTransport(config, { send: () => { throw new Error(config.ownerToken) } })
  await assert.rejects(broken.feed(), error => !String(error).includes(config.ownerToken) && !error.cause)
})

test("a lost publish response can be confirmed only by exact authority readback, and the app gets the original chat", async (t) => {
  const f = fixture()
  const runtime = await start(t, f)
  await runtime.recordRelease(f.reviewed)
  assert.equal(await runtime.receiptFor(f.reviewed), undefined)
  const confirmation = { ...f.reviewed, generation, publishVersion: receipt.sourceVersion }
  for (const fields of [
    { shareKey: "a".repeat(64) }, { entry: "replacement.html" }, { publishVersion: 25 },
    { release: "6ab19a88-247e-4916-8926-8f7c702d60d5" },
  ]) assert.equal(await runtime.confirmRelease({ ...confirmation, ...fields }), false)
  assert.equal(await runtime.confirmRelease(confirmation), true)
  assert.equal(await runtime.confirmRelease({ ...confirmation, generation: receipt.release }), false)
  f.source.data.info.sessionID = "ses_later_edit"
  assert.deepEqual(await runtime.receiptFor(f.reviewed), {
    sessionID: receipt.sourceSessionID, sourceSessionID: receipt.sourceSessionID, generation, sourceVersion: receipt.sourceVersion,
  })
  f.session.time.archived = 100
  assert.equal(await runtime.receiptFor(f.reviewed), undefined)
})

test("feedback follows pinned native ancestry across projects, not an unrelated chat", async (t) => {
  const f = fixture()
  const root = { id: "ses_main", projectID: "plain-project", location: { directory: "/fixtures/main" }, time: {} }
  const control = { id: "ses_control", projectID, location: { directory }, time: {} }
  const locations = new Map([[directory, projectID], ["/fixtures/main", root.projectID], ["/fixtures/moved", projectID],
    ["/another/project", "another-project"]])
  f.settings.native.project = async (folder) => locations.get(folder)
  f.session.parentID = root.id
  const get = f.ctx.session.get
  f.ctx.session.get = async (input) => input.sessionID === root.id ? structuredClone(root)
    : input.sessionID === control.id ? structuredClone(control) : get(input)
  const runtime = await start(t, f)
  await runtime.recordRelease(f.reviewed)
  assert.equal(await runtime.confirmRelease({ ...f.reviewed, generation, publishVersion: receipt.sourceVersion }), true)
  assert.equal((await runtime.receiptFor(f.reviewed)).sessionID, root.id)
  f.source.data.info.sessionID = control.id
  root.location.directory = "/fixtures/moved"
  root.projectID = projectID
  f.events.push(f.event("1"))
  f.watches[0].dispatchEvent(new Event("open"))
  await f.tick(1_000)
  assert.equal(f.pushes[0].sessionID, root.id)
  root.location.directory = "/another/project"
  assert.equal(await runtime.receiptFor(f.reviewed), undefined, "a stale session project is insufficient")
  root.projectID = "another-project"
  assert.equal((await runtime.receiptFor(f.reviewed)).sessionID, root.id)
  f.session.parentID = control.id
  assert.equal(await runtime.receiptFor(f.reviewed), undefined, "reparenting cannot replace the reviewed main")
  f.session.parentID = root.id
  root.parentID = f.session.id
  assert.equal(await runtime.receiptFor(f.reviewed), undefined, "a new cycle cannot yield a destination")
})

test("an uncertain native push response is never sent again", async (t) => {
  const f = fixture()
  const runtime = await start(t, f)
  await runtime.recordRelease(f.reviewed)
  f.ctx.experimental.push.send = async (notice) => { f.pushes.push(notice); throw new Error("lost send response") }
  f.events.push(f.event("1"))
  f.watches[0].dispatchEvent(new Event("open"))
  await f.tick(30_000)
  assert.equal(f.calls.filter(call => call[0] === "claim").length, 2)
  assert.equal(f.hints.length, 1)
  assert.equal(f.pushes.length, 1)
})

test("replay rejects a malformed page before it stages or acknowledges any event", async (t) => {
  const f = fixture()
  const runtime = await start(t, f)
  await runtime.recordRelease(f.reviewed)
  f.events.push(f.event("2"), f.event("1"))
  f.watches[0].dispatchEvent(new Event("open"))
  await f.tick(1_000)
  assert.deepEqual(f.calls, ["feed"])
  assert.deepEqual(f.hints, [])
  f.events.reverse()
  await f.tick(15_000)
  assert.ok(f.calls.some(call => Array.isArray(call) && call[0] === "ack" && call[1] === "2"))
  assert.equal(f.hints.length, 2)
})

test("the authority claim cannot redirect an alert after the artifact moves", async (t) => {
  const f = fixture()
  const runtime = await start(t, f)
  await runtime.recordRelease(f.reviewed)
  const claim = f.settings.transport.claim
  f.settings.transport.claim = async (event) => {
    const result = await claim(event)
    f.source.location.directory = "/fixtures/other"
    return result
  }
  f.events.push(f.event("1"))
  f.watches[0].dispatchEvent(new Event("open"))
  await f.tick(1_000)
  assert.equal(f.hints.length, 1)
  assert.equal(f.pushes.length, 0)
  assert.equal(f.claimed.size, 1)
})

test("feedback for an unloaded project waits rather than falling back to another project's chat", async (t) => {
  const f = fixture()
  await start(t, f)
  const other = "/fixtures/other"
  const otherPushes = [], otherHints = []
  const ctx = { ...f.ctx, location: { directory: other },
    session: { get: async () => ({ ...f.session, projectID: "other-project", location: { directory: other } }) },
    experimental: { push: { send: async notice => { otherPushes.push(notice) } } } }
  const settings = { ...f.settings, emit: async payload => { otherHints.push(payload) },
    native: Object.assign(async () => ({ ...f.source, location: { directory: other } }),
      { project: async (scope) => scope === other ? "other-project" : undefined }) }
  const first = installNamedFeedback(ctx, settings)
  t.after(first.dispose)
  const unnumbered = { ...f.reviewed, sourceVersion: undefined }
  await first.recordRelease(unnumbered)
  first.dispose()

  f.events.push(f.event("1"))
  f.comments.set("1", f.comment("1", { publishVersion: undefined }))
  f.watches[0].dispatchEvent(new Event("open"))
  await f.tick(1_000)
  assert.deepEqual(f.calls, ["feed", ["ack", "1"]])
  assert.deepEqual(f.hints, [])
  assert.deepEqual(f.pushes, [])

  const second = installNamedFeedback(ctx, settings)
  t.after(second.dispose)
  await f.tick(1_000)
  assert.equal(f.watches.length, 1)
  assert.deepEqual(otherHints, [{ artifactID: receipt.artifactID }])
  assert.equal(otherPushes[0].sessionID, receipt.sourceSessionID)
  assert.deepEqual(f.hints, [])
  assert.deepEqual(f.pushes, [])
})

test("a tap finds only the claimed private comment after restart, even without its artifact", async (t) => {
  const f = fixture()
  let sendHook
  f.ctx.experimental.push = {
    hook: async (name, callback) => { assert.equal(name, "send"); sendHook = callback },
    send: async (value) => {
      const event = { ...value, type: "plugin", data: {} }
      await sendHook?.(event)
      f.pushes.push(event)
    },
  }
  const first = await start(t, f)
  await first.recordRelease(f.reviewed)
  f.comments.set("1", f.comment("1", { email: "guest@example.org", message: "Keep <b>plain</b>" }))
  f.events.push(f.event("1"))
  f.watches[0].dispatchEvent(new Event("open"))
  await f.tick(5_000)
  assert.deepEqual(f.pushes[0].data, { kind: "unbound.named-links.visitor.v1" })
  const other = { id: "another-plugin:1", type: "plugin", data: {} }
  await sendHook(other)
  assert.deepEqual(other.data, {})
  assert.ok(!JSON.stringify(await f.ctx.storage.scan({ prefix: "", limit: 100 })).includes("Keep <b>"))

  first.dispose()
  f.source.data.info.id = "art_deleted"
  const runtime = await start(t, f)
  const input = { pushID: f.pushes[0].id, sessionID: receipt.sourceSessionID }
  assert.deepEqual(await runtime.alertDestination(input), {
    directory, artifactID: receipt.artifactID, sourceSessionID: receipt.sourceSessionID,
    release: f.reviewed.release, generation, commentID: "1",
  })
  assert.equal(await runtime.alertDestination({ ...input, pushID: input.pushID + "0" }), undefined)
  assert.equal(await runtime.alertDestination({ ...input, sessionID: "ses_other" }), undefined)
  f.session.time.archived = 1
  assert.equal(await runtime.alertDestination(input), undefined)
  delete f.session.time.archived
  await f.tick(7 * 86_400_000 + 1)
  assert.equal(await runtime.alertDestination(input), undefined)
  assert.equal(f.pushes.length, 1)
})

test("an alert whose receipt cannot be saved is still sent, without the tap marker", async (t) => {
  for (const step of ["scan", "set"]) await t.test(step, async (t) => {
    const f = fixture()
    let sendHook
    f.ctx.experimental.push = {
      hook: async (_, callback) => { sendHook = callback },
      send: async (value) => {
        const event = { ...value, type: "plugin", data: {} }
        await sendHook?.(event)
        f.pushes.push(event)
      },
    }
    const working = f.ctx.storage[step]
    f.ctx.storage[step] = async (...input) => {
      if ((input[0].prefix ?? input[0]).includes(":alert:")) throw new Error("storage unavailable")
      return working(...input)
    }
    const runtime = await start(t, f)
    await runtime.recordRelease(f.reviewed)
    f.events.push(f.event("1"))
    f.watches[0].dispatchEvent(new Event("open"))
    await f.tick(5_000)
    assert.deepEqual(f.pushes.map(({ sessionID, data }) => ({ sessionID, data })),
      [{ sessionID: receipt.sourceSessionID, data: {} }])
  })
})

test("a verified deleted comment drains its status hint without sending or claiming an alert", async (t) => {
  const f = fixture(), runtime = await start(t, f)
  const ownerOrigin = "https://owner.example.invalid"
  const transport = namedFeedbackTransport({ ownerOrigin, visitorOrigin: "https://visitor.example.invalid",
    authorityID: f.authorityID, ownerToken: "K".repeat(48) }, {
    async send(url, request) {
      if (request.method === "GET") return new Response(null, { status: 404 })
      const target = JSON.parse(request.body)
      assert.equal(url.href, `${ownerOrigin}/shares/${f.reviewed.shareKey}/comments/1`)
      assert.deepEqual(target, { publicationID: generation, release: f.reviewed.release })
      return Response.json({ status: "deleted" })
    },
  })
  f.settings.transport.read = transport.read
  await runtime.recordRelease(f.reviewed)
  f.events.push(f.event("1"), f.event("2", { kind: "status", commentID: "1" }))
  f.watches[0].dispatchEvent(new Event("open"))
  await f.tick(30_000)
  assert.ok(f.hints.some(hint => hint.artifactID === receipt.artifactID))
  assert.equal(f.pushes.length, 0)
  assert.equal(f.claimed.size, 0)
  assert.deepEqual((await f.ctx.storage.scan({ prefix: `named:feedback:${f.authorityID}:inbox:`, limit: 10 })).entries, [])
  assert.deepEqual(f.calls.filter(call => call[0] === "ack"), [["ack", "2"]])
})

test("an alert claimed before deletion is suppressed by the final comment read", async (t) => {
  const f = fixture(), read = f.settings.transport.read, set = f.ctx.storage.set
  let deleted = false
  f.ctx.storage.set = async (key, value) => {
    if (key.includes(":alert:")) deleted = true
    return set(key, value)
  }
  f.settings.transport.read = async (...args) => deleted ? { deleted: true } : read(...args)
  const runtime = await start(t, f)
  await runtime.recordRelease(f.reviewed)
  f.comments.set("1", f.comment("1", { email: "guest@example.org", message: "not for a deleted alert" }))
  f.events.push(f.event("1"))
  f.watches[0].dispatchEvent(new Event("open"))
  await f.tick(30_000)
  assert.equal(deleted, true)
  assert.equal(f.claimed.size, 1)
  assert.deepEqual(f.pushes, [])
  assert.deepEqual((await f.ctx.storage.scan({ prefix: `named:feedback:${f.authorityID}:inbox:`, limit: 10 })).entries, [])
})

test("feedback source and delivery lookups include the project directory", async (t) => {
  const f = fixture()
  const scopes = []
  const under = f.settings.native
  const strict = async (id, scope) => {
    scopes.push([id, scope])
    if (scope !== directory) throw new Error("OpenCode did not verify the artifact")
    return under(id)
  }
  strict.project = under.project
  strict.projectDetails = under.projectDetails
  strict.revision = under.revision
  f.settings.native = strict
  const runtime = await start(t, f)
  await runtime.recordRelease(f.reviewed)
  await runtime.confirmRelease({ ...f.reviewed, generation, publishVersion: f.reviewed.sourceVersion })
  assert.ok(await runtime.receiptFor(f.reviewed))
  f.events.push(f.event("1"))
  f.watches[0].dispatchEvent(new Event("open"))
  await f.tick(5_000)
  assert.equal(f.pushes.length, 1)
  assert.ok(scopes.length >= 4)
  assert.ok(scopes.every(([, scope]) => scope === directory))
})
