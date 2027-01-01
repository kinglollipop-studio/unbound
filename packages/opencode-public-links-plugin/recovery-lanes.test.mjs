import assert from "node:assert/strict"
import { test } from "node:test"
import { installPublicOwner } from "./public-runtime.mjs"
import { bundleDigest, releaseEntry } from "./publish-intent.mjs"
import { guardedPublisher, linkKey, pendingKey, reconcilePublicLink, releaseReceiptKey } from "./guarded-publisher.mjs"
import { readNativeArtifact } from "./public-owner.mjs"

const scope = "/project"
const original = "art_owner", copy = "art_copy", entry = "index.html"
const generation = "603665f0-4ddf-4b92-862b-2e379d644937"
const first = "033168db-fccc-4ec2-b454-ad0deabc9d58"
const second = "a4ebf182-2838-43cf-b5ae-de918eaa524b"
const proof = "197fb835-f53f-4e67-a768-75014fef16bd"
const site = "https://page.invalid/"
const guard = { artifactID: original, publicationID: copy, generation, release: second, previousRelease: first,
  proof, entry, version: 2, bundleDigest: bundleDigest(entry, { [entry]: Buffer.from("next") }) }

const deferred = () => {
  let resolve
  const pending = new Promise((done) => { resolve = done })
  return { pending, resolve }
}
const flush = async () => { for (let i = 0; i < 80; i++) await Promise.resolve() }
function time() {
  let now = 0
  const jobs = new Map()
  return {
    now: () => now,
    set: (fn, delay) => { const id = Symbol(); jobs.set(id, { at: now + delay, fn }); return id },
    clear: (id) => jobs.delete(id),
    async advance(ms) {
      const end = now + ms
      for (;;) {
        const job = [...jobs].sort((a,b) => a[1].at - b[1].at)[0]
        if (!job || job[1].at > end) { now = end; await flush(); return }
        now = job[1].at
        jobs.delete(job[0])
        job[1].fn()
        await flush()
      }
    },
  }
}

function store(seed = []) {
  const values = new Map(seed)
  return {
    get: async (key) => values.get(key), set: async (key, value) => values.set(key, value), remove: async (key) => values.delete(key),
    scan: async ({ prefix }) => ({ entries: [...values].filter(([key]) => key.startsWith(prefix)).map(([key, value]) => ({ key, value })) }),
  }
}
const artifact = (id, type, payload = {}) => ({ location: { directory: scope }, data: {
  info: { id, provider: type, visibility: type === "local" ? "local" : "public", ...payload }, files: {}, omitted: {},
} })

test("settings disclose only a valid local source witness for the still-active exact release", async () => {
  const clock = time(), identity = "source-witness", ns = `public:${identity}:`
  const sourceDigest = "a".repeat(64)
  const witness = { scope, sourceUpdatedAt: 123, sourceDigest, sourceVersion: 2 }
  const key = releaseReceiptKey(ns, second)
  const storage = store([[key, { guard, sourceWitness: witness }]])
  const pair = { artifactID: original, publicationID: copy }
  const active = { state: "active", allowComments: true, release: second }
  let current = { artifactID: original, generation, state: "active", release: second }, race
  const authority = async (op) => {
    if (op === "settings") { if (race) current = race; return active }
    assert.equal(op, "record")
    return current
  }
  authority.watch = () => Object.assign(new EventTarget(), { close() {} })
  const native = async (id) => id === original ? artifact(id, "local", { time: { updated: 456 } })
    : artifact(id, "cloudflare", { entry: releaseEntry(proof, entry) })
  let methods
  const runtime = await installPublicOwner({
    storage, location: { directory: scope },
    rpc: { register: async (_, value) => { methods = value; return {} } },
    experimental: { push: { hook: async () => {}, send: async () => {} } },
  }, { authority, native, clock, identity })
  try {
    assert.deepEqual(await methods.shareSettings(pair), { ...active, sourceUpdatedAt: 123, sourceDigest, sourceVersion: 2 })
    for (const receipt of [
      { guard },
      { guard, sourceWitness: { ...witness, scope: "/other" } },
      { guard, sourceWitness: { ...witness, sourceUpdatedAt: -1 } },
      { guard, sourceWitness: { ...witness, sourceDigest: "unverified" } },
      { guard: { ...guard, release: first }, sourceWitness: witness },
      { guard: { ...guard, generation: crypto.randomUUID() }, sourceWitness: witness },
    ]) {
      await storage.set(key, receipt)
      assert.deepEqual(await methods.shareSettings(pair), active)
    }
    await storage.set(key, { guard, sourceWitness: { ...witness, sourceVersion: 3 } })
    assert.deepEqual(await methods.shareSettings(pair), { ...active, sourceUpdatedAt: 123, sourceDigest })
    await storage.set(key, { guard, sourceWitness: witness })
    const intact = current
    for (const change of [{ release: first }, { state: "stopped" }]) {
      current = intact
      race = { ...intact, ...change }
      const answer = await methods.shareSettings(pair)
      assert.equal(answer.sourceUpdatedAt, undefined)
      assert.equal(answer.sourceDigest, undefined)
      assert.equal(answer.sourceVersion, undefined)
    }
    assert.deepEqual(await methods.shareSettings(pair), { state: "closed", allowComments: false })
  } finally { runtime.dispose() }
})

test("a feedback handler held through the lease boundary cannot hold the actual staging lane", async () => {
  const clock = time(), identity = "promotion-is-independent", ns = `public:${identity}:`
  const storage = store([[linkKey(ns, first), { artifactID: original, publicationID: copy, scope, owner: "ses_owner" }]])
  const delivery = deferred(), claims = [], promotions = []
  let entered = false
  const priorEntry = "index.html"
  let observedEntry = priorEntry, current = first
  const event = { id: "1", artifactID: original, publicationID: copy, release: first }
  const authority = async (op, payload) => {
    if (op === "feed") return { after: "0", events: [event] }
    if (op === "ackFeed") return { after: payload.id }
    if (op === "claimAlert") { claims.push(payload.id); return { claimed: true } }
    if (op === "record") return { artifactID: original, generation, state: "active", release: current }
    if (op === "activate") { current = payload.release; promotions.push({ at: clock.now(), version: payload.version }); return {} }
    if (op === "settings") return { release: current, state: "active", allowComments: true }
    throw new Error(op)
  }
  authority.watch = () => {
    const socket = Object.assign(new EventTarget(), { close() {} })
    clock.set(() => socket.dispatchEvent(new Event("open")), 0)
    return socket
  }
  const native = async (id) => {
    if (id === original) return artifact(id, "local", { sessionID: "ses_owner" })
    const found = artifact(id, "cloudflare", { entry: observedEntry, url: site })
    if (observedEntry !== priorEntry) found.data.files[observedEntry] = "next"
    return found
  }
  native.project = async (directory) => directory === scope ? "project-fixture" : undefined
  let methods
  const ctx = { storage, location: { directory: scope },
    rpc: { register: async (_, value) => { methods = value; return { events: { emit: async () => { entered = true; await delivery.pending } } } } },
    session: { get: async ({ sessionID }) => ({ id: sessionID, projectID: "project-fixture", location: { directory: scope } }) },
    experimental: { push: { hook: async () => {}, send: async () => {} } },
  }
  const runtime = await installPublicOwner(ctx, { authority, native, identity, clock, feedbackWait: (work) => work() })
  try {
    runtime.setCleanup(async () => {})
    await clock.advance(1_000)
    assert.equal(entered, true, "fixture must be holding an actual delivery open")
    const journalPrefix = ns + pendingKey + copy + ":" + second
    await storage.set(journalPrefix + ":1", { guard, scope, journalPrefix, sequence: 1, url: site, phase: "ready", created: clock.now() })
    await storage.set(ns + "receipt:" + second, { guard })
    runtime.wake()
    await clock.advance(50_000)
    assert.equal(current, first, "snapshot without the committed native entry must not promote")
    observedEntry = releaseEntry(proof, entry)
    await clock.advance(71_000)
    assert.equal(current, second)
    assert.deepEqual(promotions.map((item) => item.version), [2])
    assert.ok(promotions[0].at < 120_000)
    assert.deepEqual(await methods.shareSettings({ artifactID: original, publicationID: copy }),
      { state: "active", allowComments: true, release: second })
    assert.deepEqual(claims, [], "delivery is still suspended")
  } finally { runtime.dispose(); delivery.resolve() }
})

test("no upload can start when writing the cleanup journal fails", async () => {
  const seen = []
  const storage = store()
  const persist = storage.set
  storage.set = async (key, value) => {
    if (key.includes(pendingKey)) throw new Error("journal unavailable")
    return persist(key, value)
  }
  const publisher = guardedPublisher({ create: async () => { seen.push("upload"); return { url: site, receipt: { script: "staged" } } } }, {
    scope, domain: "example.invalid", storage, review: { use: async () => ({ ...guard, intent: proof, assets: {} }) },
    authority: async (op) => { seen.push(op); return { discarded: true } },
  })
  await assert.rejects(publisher.create({ id: copy }, { signal: AbortSignal.timeout(1000) }), /journal unavailable/)
  assert.deepEqual(seen, ["reserve", "discard"])
})

test("a failed provider reply loses neither the deterministic script nor its recorded routes", async () => {
  const storage = store(), clean = []
  let release
  const publisher = guardedPublisher({
    create: async (input) => {
      release = input.guard.release
      await input.journal({ script: "staged-fixture", route: "one-route" })
      throw new Error("route reply lost")
    },
    delete: async (id, resource) => { clean.push([id, resource]); throw new Error("temporary cleanup outage") },
  }, {
    scope, domain: "example.invalid", storage, review: { use: async () => ({ ...guard, intent: proof, assets: {} }) },
    authority: async (op) => op === "discard" ? { discarded: true } : {},
  })
  await assert.rejects(publisher.create({ id: copy }, { signal: AbortSignal.timeout(1000) }), /route reply lost/)
  assert.deepEqual(clean, [[copy, { script: "staged-fixture", route: "one-route" }]])
  const journalPrefix = pendingKey + copy + ":" + release, key = journalPrefix + ":2", pending = await storage.get(key)
  assert.equal(pending.phase, "uploading")
  await reconcilePublicLink({ storage, native: async () => { throw new Error("unsealed candidates must not read native proof") },
    authority: async (op) => op === "record" ? { generation: pending.guard.generation, state: "stopped" } : { discarded: true },
    cleanup: async (id, resource) => { clean.push([id, resource]) },
  }, pending, () => pending.created + 120_000)
  assert.deepEqual(clean, Array(2).fill([copy, pending.resource]))
  assert.equal(await storage.get(key), undefined)
})

test("restart reconciliation still requires exact scoped native proof after the upload window", async () => {
  const storage = store(), key = "ready:1", calls = []
  const committed = artifact(copy, "cloudflare", { entry: releaseEntry(proof, entry), url: site })
  committed.data.files[committed.data.info.entry] = "next"
  const journal = { guard, scope, journalPrefix: "ready", sequence: 1,
    url: site, created: 0, readyAt: 30, phase: "ready", resource: { script: "candidate" } }
  await storage.set(key, journal)
  const dependencies = {
    storage, native: async (artifactID, project) => {
      assert.equal(artifactID, copy)
      assert.equal(project, scope)
      return committed
    }, cleanup: async () => { throw new Error("successful recovery cannot retire the new Worker") },
    authority: async (op, wanted) => {
      calls.push(op)
      if (op === "record") return { state: "active", generation, release: first }
      assert.equal(wanted.version, 2)
      assert.equal(wanted.release, second)
      return {}
    },
  }
  await assert.rejects(reconcilePublicLink({ ...dependencies, native: async () => ({
    ...committed, location: { directory: "/other" },
  }) }, journal, () => 500_000), /publication location/)
  assert.deepEqual(calls.splice(0), ["record"], "a wrong placement is not verified absence")
  await reconcilePublicLink(dependencies, journal, () => 500_000)
  assert.deepEqual(calls, ["record", "activate"])
  assert.equal(await storage.get(key), undefined)
})

test("a 404 that does not prove this artifact is missing leaves its sealed release queued", async () => {
  const storage = store(), journalPrefix = "unverified", key = journalPrefix + ":1"
  const journal = { guard, scope, journalPrefix, sequence: 1,
    url: site, created: 0, phase: "ready", resource: { script: "candidate" } }
  const missing = { _tag: "ArtifactNotFoundError", artifactID: copy, message: `Artifact not found: ${copy}` }
  await storage.set(key, journal)
  const invalidReplies = [
    ["generic", () => new Response("Not Found", { status: 404 })],
    ["malformed JSON", () => new Response("{", { status: 404, headers: { "Content-Type": "application/json" } })],
    ["generic JSON", () => Response.json({ message: "Not found" }, { status: 404 })],
    ["wrong artifact", () => Response.json({ ...missing, artifactID: original }, { status: 404 })],
    ["missing required message", () => Response.json({ ...missing, message: null }, { status: 404 })],
    ["location", () => Response.json({ _tag: "LocationNotFoundError", location: { directory: scope }, message: "Location missing" }, { status: 404 })],
    ["provider", () => Response.json({ _tag: "ProviderNotFoundError", providerID: "cloudflare", message: "Provider missing" }, { status: 404 })],
  ]
  const after = () => 500_000
  const calls = []
  const recovery = (response) => ({
    storage,
    native: readNativeArtifact("http://127.0.0.1:4444", "Basic fixture-only", async (request) => {
      assert.equal(request.searchParams.get("location[directory]"), scope)
      return response()
    }),
    authority: async (op) => {
      calls.push(op)
      if (op === "record") return { state: "active", generation, release: first, sealedRelease: second }
      assert.equal(op, "discard")
      return { discarded: true }
    },
    cleanup: async () => { calls.push("cleanup") },
  })
  for (const [label, response] of invalidReplies) {
    await assert.rejects(reconcilePublicLink(recovery(response), journal, after), /did not verify/, label)
    assert.deepEqual(calls.splice(0), ["record"], label)
    assert.deepEqual(await storage.get(key), journal, label)
  }
  await reconcilePublicLink(recovery(() => Response.json(missing, { status: 404 })), journal, after)
  assert.deepEqual(calls, ["record", "discard", "cleanup"])
  assert.equal(await storage.get(key), undefined)
})

test("cleanup reads intervening route receipts and leaves late records queued", async () => {
  const storage = store()
  const journalPrefix = pendingKey + copy + ":" + second
  const keys = ["initial", "shell", "content"].map((label) => journalPrefix + ":" + label)
  const uploading = { guard, scope, journalPrefix, created: 0, phase: "uploading", resource: { script: "candidate" } }
  const record = (sequence, resource) => ({ ...uploading, sequence, resource: { ...uploading.resource, ...resource } })
  const stale = record(1, {})
  const late = record(3, { route: "shell-route", contentRoute: "content-route" })
  await storage.set(keys[0], stale)
  const clean = []
  const recovery = {
    storage, native: async () => { throw new Error("an uploading candidate must not read native proof") },
    authority: async (op) => {
      if (op === "record") return { generation, state: "stopped" }
      if (clean.length === 0) await storage.set(keys[1], record(2, { route: "shell-route" }))
      return { discarded: true }
    },
    cleanup: async (_, resource) => {
      clean.push(resource)
      if (clean.length === 1) await storage.set(keys[2], late)
    },
  }
  await reconcilePublicLink(recovery, stale, () => 120_000)
  assert.deepEqual(clean, [{ script: "candidate", route: "shell-route" }])
  assert.equal(await storage.get(keys[0]), undefined)
  assert.equal(await storage.get(keys[1]), undefined)
  assert.deepEqual(await storage.get(keys[2]), late)
  await reconcilePublicLink(recovery, late, () => 120_000)
  assert.deepEqual(clean[1], late.resource)
  assert.equal(await storage.get(keys[2]), undefined)
})

test("after a durable alert claim, reparenting the pinned native author suppresses the push", async () => {
  const clock = time(), identity = "claim-rechecks-ancestry", ns = `public:${identity}:`
  const event = { id: "1", artifactID: original, publicationID: copy, release: first }
  const key = ns + "inbox:" + event.id.padStart(15, "0")
  const storage = store([[key, event], [linkKey(ns, first), {
    artifactID: original, publicationID: copy, scope, owner: "ses_root", sourceSessionID: "ses_author",
  }]])
  const author = { id: "ses_author", parentID: "ses_root", location: { directory: scope }, projectID: "git" }
  const sessions = {
    ses_author: author,
    ses_root: { id: "ses_root", location: { directory: "/plain" }, projectID: "global" },
    ses_other: { id: "ses_other", location: { directory: scope }, projectID: "git" },
  }
  const seen = []
  const authority = async (op) => {
    assert.equal(op, "claimAlert")
    seen.push("claim")
    author.parentID = "ses_other"
    return { claimed: true }
  }
  authority.watch = () => Object.assign(new EventTarget(), { close() {} })
  const native = Object.assign(async (id, directory) => {
    assert.equal(directory, scope)
    // A subsequent artifact reassociation must not replace the pinned author.
    return artifact(id, "local", { sessionID: "ses_other" })
  }, { project: async (directory) => ({ [scope]: "git", "/plain": "global" })[directory] })
  const ctx = {
    storage, location: { directory: scope }, session: { get: async ({ sessionID }) => sessions[sessionID] },
    rpc: { register: async () => ({ events: { emit: async () => seen.push("hint") } }) },
    experimental: { push: { hook: async () => {}, send: async () => seen.push("push") } },
  }
  const runtime = await installPublicOwner(ctx, { authority, native, identity, clock, feedbackWait: (work) => work() })
  try {
    await clock.advance(1000)
    assert.deepEqual(seen, ["hint", "claim"])
    assert.equal(await storage.get(key), undefined)
  } finally { runtime.dispose() }
})

test("a slow or mismatched public preview cannot replace or prevent the claimed alert", async (t) => {
  for (const reason of ["deadline", "different release"]) await t.test(reason, async () => {
    const clock = time(), identity = "preview-" + reason, ns = `public:${identity}:`
    const event = { id: "2", artifactID: original, publicationID: copy, release: first }
    const storage = store([
      [ns + "inbox:" + event.id.padStart(15, "0"), { ...event, queuedAt: clock.now() }],
      [linkKey(ns, first), { artifactID: original, publicationID: copy, scope, owner: "ses_owner", sourceSessionID: "ses_owner" }],
    ])
    const reads = [], pushes = []
    const authority = async (op, body, signal) => {
      if (op === "claimAlert") return { claimed: true }
      if (op === "readVisitorComment") throw Object.assign(new Error("Legacy authority"), { status: 400 })
      if (op === "list") {
        reads.push({ body, bounded: signal instanceof AbortSignal })
        if (reason === "deadline") throw new DOMException("Fixture timed out", "TimeoutError")
        return { comments: [{ id: "2", publicationID: copy, release: second, text: "A different release's text" }] }
      }
      throw new Error(op)
    }
    const native = Object.assign(async (id) => artifact(id, "local", { title: "Fall Budget" }),
      { projectDetails: async () => ({ id: "fixture-project", name: "Alderwick" }), project: async () => "fixture-project" })
    const installed = await installPublicOwner({ storage, location: { directory: scope },
      rpc: { register: async () => ({ events: { emit: async () => {} } }) },
      session: { get: async ({ sessionID }) => ({ id: sessionID, projectID: "fixture-project", location: { directory: scope } }) },
      experimental: { push: { hook: async () => {}, send: async (push) => { pushes.push(push) } } },
    }, { identity, authority, native, clock, feedbackWait: (work) => work() })
    try {
      await clock.advance(1_000)
      assert.deepEqual(reads, [{ body: { artifactID: original, after: "1" }, bounded: true }])
      assert.deepEqual(pushes, [{ id: `unbound.public-links:${identity}:2`, sessionID: "ses_owner",
        title: "Comment on Fall Budget · Alderwick", body: "Guest left a private comment on this artifact." }])
    } finally { installed.dispose() }
  })
})

test("owner tap reopens only the claimed public comment after restart, even without its artifact", async () => {
  const clock = time(), identity = "tap", ns = `public:${identity}:`
  const event = { id: "2", artifactID: original, publicationID: copy, release: first }
  const storage = store([
    [ns + "inbox:" + event.id.padStart(15, "0"), { ...event, queuedAt: clock.now() }],
    [linkKey(ns, first), { artifactID: original, publicationID: copy, scope, owner: "ses_root", sourceSessionID: "ses_child" }],
  ])
  const comment = { id: "2", publicationID: copy, release: first, author: "Guest", entry,
    createdAt: "2026-12-28T20:30:00Z", text: "Keep <b>plain</b>\n" + "x".repeat(200) }
  let row = comment, parentID = "ses_root", deleted = false, status = "legacy", methods, spec
  const authority = async (op, input) => {
    if (op === "claimAlert") return { claimed: true }
    if (op === "readVisitorComment") {
      if (status === "legacy") throw Object.assign(new Error("Legacy authority"), { status: 409 })
      if (status === "offline") throw new Error("Unavailable authority")
      if (status === "current") return { status, comment: { ...row, state: "done" } }
      return { status }
    }
    if (op === "list" && input.artifactID === original && input.after === "1") return { comments: [row] }
    throw new Error(op)
  }
  const native = Object.assign(async id => deleted ? undefined : artifact(id, "local", { sessionID: "ses_child" }),
    { project: async directory => directory === scope ? "worker" : "main" })
  const pushes = [], hints = []
  let runtime, sendHook
  const ctx = { storage, location: { directory: scope },
    session: { get: async ({ sessionID: id }) => id === "ses_child"
      ? { id, parentID, projectID: "worker", location: { directory: scope } }
      : { id, projectID: "main", location: { directory: "/moved" } } },
    rpc: { register: async (schema, handlers) => {
      methods = handlers; spec = schema
      return { events: { emit: async (_, value) => { hints.push(value) } } }
    } },
    experimental: { push: {
      hook: async (name, callback) => { assert.equal(name, "send"); sendHook = callback },
      send: async value => {
        const event = { ...value, type: "plugin", data: {} }
        await sendHook?.(event)
        pushes.push(event)
      },
    } },
  }
  const setup = () => installPublicOwner(ctx, { identity, authority, native, clock, feedbackWait: run => run() })
  runtime = await setup()
  try {
    await clock.advance(1000)
    assert.equal(pushes.length, 1)
    assert.deepEqual(pushes[0].data, { kind: "unbound.public-links.visitor.v1" })
    assert.deepEqual(hints, [{ artifactID: original }])
    const other = { ...pushes[0], id: "another-plugin:2", data: {} }
    await sendHook(other)
    assert.deepEqual(other.data, {})
    assert.ok(spec.methods.resolveVisitorAlert)
    assert.ok(!JSON.stringify(await storage.scan({ prefix: "" })).includes("Keep <b>"))
    runtime.dispose()
    deleted = true
    ctx.location = { directory: "/moved" }
    runtime = await setup()
    const input = { pushID: pushes[0].id, sessionID: "ses_root" }
    const resolve = methods.resolveVisitorAlert
    assert.deepEqual(await resolve(input), { ...input, artifactID: original, directory: scope, sourceSessionID: "ses_child", comment })
    assert.deepEqual(await resolve({ ...input, pushID: input.pushID + "0" }), {})
    assert.deepEqual(await resolve({ ...input, sessionID: "ses_other" }), {})
    // The main chat still opens when the exact comment can't be read, but another release's text never does.
    row = { ...comment, release: second }
    assert.deepEqual(await resolve(input), { ...input, artifactID: original, directory: scope, sourceSessionID: "ses_child" })
    row = comment
    status = "current"
    assert.deepEqual(await resolve(input), { ...input, artifactID: original, directory: scope, sourceSessionID: "ses_child", comment })
    status = "deleted"
    assert.deepEqual(await resolve(input), { ...input, artifactID: original, directory: scope, sourceSessionID: "ses_child",
      commentDeleted: true, comment: null, problem: null })
    for (const failure of ["offline", "missing"]) {
      status = failure
      assert.deepEqual(await resolve(input), { ...input, artifactID: original, directory: scope, sourceSessionID: "ses_child" })
    }
    status = "deleted"
    parentID = "ses_other"
    assert.deepEqual(await resolve(input), {})
    parentID = "ses_root"
    await clock.advance(7 * 86_400_000)
    assert.deepEqual(await resolve(input), {})
    assert.equal(pushes.length, 1)
  } finally { runtime.dispose() }
})

test("an alert whose receipt cannot be saved is still sent, without the tap marker", async (t) => {
  for (const step of ["scan", "set"]) await t.test(step, async () => {
    const clock = time(), identity = "unsaved-" + step, ns = `public:${identity}:`
    const event = { id: "2", artifactID: original, publicationID: copy, release: first }
    const key = ns + "inbox:" + event.id.padStart(15, "0")
    const storage = store([[key, { ...event, queuedAt: clock.now() }],
      [linkKey(ns, first), { artifactID: original, publicationID: copy, scope, owner: "ses_owner", sourceSessionID: "ses_owner" }]])
    const working = storage[step]
    storage[step] = async (...input) => {
      if ((input[0].prefix ?? input[0]).startsWith(ns + "alert:")) throw new Error("storage unavailable")
      return working(...input)
    }
    const authority = async (op) => op === "claimAlert" ? { claimed: true } : { comments: [] }
    const native = Object.assign(async (id) => artifact(id, "local", { title: "Fall Budget" }),
      { project: async () => "fixture-project" })
    const pushes = []
    let sendHook
    const installed = await installPublicOwner({ storage, location: { directory: scope },
      rpc: { register: async () => ({ events: { emit: async () => {} } }) },
      session: { get: async ({ sessionID }) => ({ id: sessionID, projectID: "fixture-project", location: { directory: scope } }) },
      experimental: { push: {
        hook: async (_, callback) => { sendHook = callback },
        send: async (value) => {
          const push = { ...value, type: "plugin", data: {} }
          await sendHook?.(push)
          pushes.push(push)
        },
      } },
    }, { identity, authority, native, clock, feedbackWait: (work) => work() })
    try {
      await clock.advance(1_000)
      assert.deepEqual(pushes.map(({ id, sessionID, data }) => ({ id, sessionID, data })),
        [{ id: `unbound.public-links:${identity}:2`, sessionID: "ses_owner", data: {} }])
      assert.equal(await storage.get(key), undefined)
    } finally { installed.dispose() }
  })
})
test("public exact read requires the scoped source and verified release receipt", async (t) => {
  const identity = "public-exact", ns = `public:${identity}:`
  const input = { artifactID: original, publicationID: copy, release: first, commentID: "2" }
  const stored = { artifactID: original, publicationID: copy, scope }
  const key = linkKey(ns, first), storage = store([[key, stored]])
  const row = { id: "2", publicationID: copy, release: first, author: "Guest", text: "Current words",
    createdAt: "2026-12-28T20:30:00Z", entry, state: "open" }
  let methods, spec, scoped = true, calls = 0
  let answer = { status: "current", comment: row }
  const runtime = await installPublicOwner({ storage, location: { directory: scope },
    rpc: { register: async (schema, handlers) => { spec = schema; methods = handlers } },
    experimental: { push: { hook: async () => {} } },
  }, { identity, clock: time(), native: async id => scoped && artifact(id, "local"),
    authority: async (op, body, signal) => {
      assert.equal(op, "readVisitorComment")
      assert.deepEqual(body, input)
      assert.ok(signal instanceof AbortSignal)
      calls++
      if (answer instanceof Error) throw answer
      return answer
    },
  })
  t.after(() => runtime.dispose())
  assert.deepEqual(spec.methods.readVisitorComment?.input.required, Object.keys(input))
  const read = () => methods.readVisitorComment(input)
  assert.deepEqual(await read(), { status: "current", comment: row })

  answer = { status: "deleted" }
  assert.deepEqual(await read(), { status: "deleted", comment: null })
  const notDeleted = async () => {
    const response = await read()
    assert.ok(response.problem)
    assert.equal(response.status, undefined)
    assert.equal(response.comment, undefined)
  }
  for (const bad of [{ status: "deleted", comment: row }, { status: "missing" },
    { status: "current", comment: { ...row, release: second } }, new Error("Timeout"),
    Object.assign(new Error("Legacy authority"), { status: 409 })]) {
    answer = bad
    await notDeleted()
  }
  answer = { status: "deleted" }
  const checked = calls
  await storage.set(key, { ...stored, scope: "/other" })
  await notDeleted()
  await storage.set(key, stored)
  scoped = false
  await notDeleted()
  assert.equal(calls, checked, "neither a foreign source nor an unverified release reads the authority")
})

test("a pending deleted creation emits an inbox hint but never sends a push", async (t) => {
  for (const phase of ["first-read", "storing the alert receipt"]) await t.test(phase, async (t) => {
    const clock = time(), identity = `public-deleted-${phase}`, ns = `public:${identity}:`
    const event = { id: "2", artifactID: original, publicationID: copy, release: first }
    const key = ns + "inbox:" + event.id.padStart(15, "0")
    const storage = store([[key, { ...event, queuedAt: clock.now() }],
      [linkKey(ns, first), { artifactID: original, publicationID: copy, scope, owner: "ses_owner", sourceSessionID: "ses_owner" }]])
    let deleted = phase === "first-read", privateReads = 0
    const set = storage.set
    storage.set = async (...args) => {
      await set(...args)
      if (args[0].startsWith(ns + "alert:")) deleted = true
    }
    const hints = [], pushes = []
    const authority = async (op, body) => {
      if (op === "claimAlert") return { claimed: true }
      if (op === "readVisitorComment") {
        assert.deepEqual(body, { artifactID: original, publicationID: copy, release: first, commentID: "2" })
        privateReads++
        if (deleted) return { status: "deleted" }
        return { status: "current", comment: { id: "2", publicationID: copy, release: first, text: "No longer visible" } }
      }
      // Reproduce the old generic-push behavior when the deleted row is absent from the list.
      if (op === "list") return { comments: [] }
      throw new Error(op)
    }
    const runtime = await installPublicOwner({ storage, location: { directory: scope },
      rpc: { register: async () => ({ events: { emit: async (_, hint) => hints.push(hint) } }) },
      session: { get: async ({ sessionID }) => ({ id: sessionID, projectID: "fixture-project", location: { directory: scope } }) },
      experimental: { push: { hook: async () => {}, send: async push => pushes.push(push) } },
    }, { identity, clock, authority, feedbackWait: work => work(),
      native: Object.assign(async id => artifact(id, "local"), { project: async () => "fixture-project" }) })
    t.after(() => runtime.dispose())
    await clock.advance(1_000)
    assert.deepEqual(hints, [{ artifactID: original }])
    assert.deepEqual(pushes, [])
    assert.equal(privateReads, phase === "first-read" ? 1 : 2)
    assert.equal(await storage.get(key), undefined)
  })
})
