import assert from "node:assert/strict"
import { test } from "node:test"
import { bundleDigest, releaseEntry, proveNativeRelease, reviewedPublish } from "./publish-intent.mjs"
import { deliverQueuedFeedback } from "./public-feedback.mjs"

const enc = new TextEncoder()
const files = { "index.html": enc.encode("A"), "a.txt": enc.encode("B") }

test("the protected provider stages each release at a different script and never uses schedules after uploading", async () => {
  const { provider } = await import("./cloudflare.ts")
  const calls = []
  const api = provider({ accountId: "fixture", apiToken: "fixture", fetch: async (url, { method, body }) => {
    const path = new URL(url).pathname
    const meta = body instanceof FormData ? JSON.parse(await body.get("metadata").text()) : undefined
    calls.push({ path, method, meta, body: typeof body === "string" ? JSON.parse(body) : undefined })
    return Response.json({ success: true, result: path.endsWith("assets-upload-session") ? { jwt: "fixture" } : { subdomain: "fixture" } })
  } })
  const make = (release) => api.create({
    id: "art_same", entry: "index.html", manifest: { bindings: [], crons: [] }, serverFiles: {},
    assets: { "index.html": { bytes: files["index.html"], contentType: "text/html" } },
    guard: { release, shell: "https://page.invalid" }, controlWorker: "control",
  }, { signal: AbortSignal.timeout(5_000) })
  await make("bebbdd22-7dda-4e50-bc7a-2c87de911f9f")
  await make("db1f60bc-ea24-49f2-a7f6-76d658dfc63d")
  const deploys = calls.filter(({ meta }) => meta)
  assert.equal(new Set(deploys.map(({ path }) => path)).size, 2)
  assert.ok(deploys.every(({ meta }) => meta.assets.config.run_worker_first === true))
  assert.ok(calls.filter(({ path }) => path.endsWith("/subdomain") && path.includes("ub-link-"))
    .every(({ body }) => body.enabled === false && body.previews_enabled === false))
  assert.equal(calls.some(({ path }) => path.endsWith("/schedules")), false)
})

test("an intent rejects a marker-only publication, different asset bytes, a forged version and replay", async () => {
  const map = new Map()
  let sourceSession = "ses_original"
  const native = async (id) => ({ location: { directory: "/project" }, data: { info: {
    id, provider: "local", visibility: "local", time: { updated: 42 }, entry: "index.html", sessionID: sourceSession,
  } } })
  native.files = async () => files
  const approval = reviewedPublish({ native, scope: "/project", namespace: "fixture:", authority: async () => undefined,
    storage: { get: (k) => map.get(k), set: (k, v) => map.set(k, v), remove: (k) => map.delete(k),
      scan: () => ({ entries: [...map].map(([key, value]) => ({ key, value })) }) },
    channel: async () => ({ sessionID: "ses_root" }), revision: async () => undefined,
  })
  const digest = bundleDigest("index.html", files)
  const request = { artifactID: "art_source", sourceUpdatedAt: 42, sourceDigest: digest, bundleDigest: digest, entry: "index.html" }
  await assert.rejects(approval.prepare({ ...request, version: 3 }), /verified current/)
  await assert.rejects(approval.prepare({ ...request, sourceDigest: "0".repeat(64) }), /source bytes/)
  const { intent } = await approval.prepare(request)
  const made = (marker, values = files) => ({ id: "art_copy", visibility: "public", entry: releaseEntry(intent, "index.html"),
    assets: { ...Object.fromEntries(Object.entries(values).map(([path, bytes]) => [releaseEntry(intent, path), { bytes }])),
      "0-unbound-copy.json": { bytes: enc.encode(JSON.stringify(marker)) } } })
  await assert.rejects(approval.use(made({ of: "art_source" })), /one-use/)
  await assert.rejects(approval.use(made({ of: "art_other", intent })), /does not match/)
  await assert.rejects(approval.use(made({ of: "art_source", intent }, { ...files, "a.txt": enc.encode("C") })), /bytes changed/)
  assert.equal(map.get("fixture:intent:" + intent).sourceSessionID, "ses_original")
  sourceSession = "ses_sibling"
  await assert.rejects(approval.use(made({ of: "art_source", intent })), /owning session changed/)
  sourceSession = "ses_original"
  // An in-flight review from the previous package has a root but no author pin.
  delete map.get("fixture:intent:" + intent).sourceSessionID
  assert.equal((await approval.use(made({ of: "art_source", intent }))).owner, "ses_root")
  await assert.rejects(approval.use(made({ of: "art_source", intent })), /does not match/)
})

test("another client committing just after Prepare invalidates the guarded update intent", async () => {
  const map = new Map(), old = crypto.randomUUID(), newer = crypto.randomUUID()
  let active = old
  const native = async (id) => ({ location: { directory: "/project" }, data: { info: {
    id, provider: id === "art_copy" ? "cloudflare" : "local", visibility: id === "art_copy" ? "public" : "local",
    time: { updated: 42 }, entry: id === "art_copy" ? releaseEntry(active, "index.html") : "index.html",
  } } })
  native.files = async () => files
  const receipt = (release) => ({ guard: { artifactID: "art_source", release, proof: release, entry: "index.html" } })
  const approval = reviewedPublish({ native, scope: "/project", namespace: "stale:", publishedReceipt: async (release) => receipt(release),
    authority: async () => ({ artifactID: "art_source", state: "active", release: active }),
    storage: { get: (k) => map.get(k), set: (k, v) => map.set(k, v), remove: (k) => map.delete(k), scan: () => ({ entries: [] }) },
    channel: async () => undefined,
  })
  const digest = bundleDigest("index.html", files)
  const { intent } = await approval.prepare({ artifactID: "art_source", publicationID: "art_copy", sourceUpdatedAt: 42,
    sourceDigest: digest, bundleDigest: digest, entry: "index.html", expectedPublicationEntry: releaseEntry(old, "index.html") })
  active = newer
  const input = { id: "art_copy", visibility: "public", entry: releaseEntry(intent, "index.html"), assets: {
    ...Object.fromEntries(Object.entries(files).map(([path, bytes]) => [releaseEntry(intent, path), { bytes }])),
    "0-unbound-copy.json": { bytes: enc.encode(JSON.stringify({ of: "art_source", intent })) },
  } }
  await assert.rejects(approval.use(input, receipt(newer).guard), /published release changed/)
  await assert.rejects(approval.use(input), /does not match/)
})

test("native promotion requires the record's exact committed release entry and the reviewed bytes", async () => {
  const release = "55098e66-15ba-403a-a036-fc2a2adb1a13", entry = "index.html"
  const committedEntry = releaseEntry(release, entry)
  const guard = { publicationID: "art_copy", proof: release, entry, bundleDigest: bundleDigest(entry, files) }
  const record = { location: { directory: "/project" }, data: { info: {
    id: "art_copy", provider: "cloudflare", visibility: "public", url: "https://page.test/", entry: committedEntry,
  }, files: {
    [releaseEntry(release, "index.html")]: "A", [releaseEntry(release, "a.txt")]: "B",
    "0-unbound-copy.json": "not consulted for the proof",
  }, omitted: {} } }
  assert.equal(await proveNativeRelease(guard, record, "/project", "https://page.test/"), true)
  assert.equal(await proveNativeRelease(guard, { ...record, data: { ...record.data, info: { ...record.data.info, entry } } },
    "/project", "https://page.test/"), false, "same URL and new snapshot do not prove DB commit")
  record.data.files[committedEntry] = "wrong"
  assert.equal(await proveNativeRelease(guard, record, "/project", "https://page.test/"), false)
})

test("failed local destinations do not block another project; a claimed push is not sent again after restart", async () => {
  const map = new Map()
  const storage = { get: async (key) => map.get(key), set: async (key, data) => map.set(key, data), remove: async (key) => map.delete(key) }
  const calls = []
  const records = [{ key: "broken", value: { id: "1" } }, { key: "healthy", value: { id: "2" } }]
  const claims = new Set()
  let fault = true
  const delivery = {
    claim: async ({ id }) => claims.has(id) ? false : (claims.add(id), true),
    finish: (key) => storage.remove(key),
    resolve: async (event) => {
      if (event.id === "1") throw Error("project unavailable")
      return { sessionID: "ses_owner", hint: async () => {}, send: async () => { calls.push(event.id); if (fault) throw Error("ambiguous push") } }
    },
  }
  for (const item of records) map.set(item.key, item.value)
  await deliverQueuedFeedback(records, delivery)
  assert.deepEqual(calls, ["2"])
  fault = false
  await deliverQueuedFeedback(records, delivery)
  assert.deepEqual(calls, ["2"])
  assert.equal(map.has("healthy"), false)
  assert.equal(map.has("broken"), true)
})

test("reviewed publish native lookups include the project scope", async () => {
  const map = new Map()
  const scopes = []
  const native = async (id, scope) => {
    scopes.push([id, scope])
    assert.equal(scope, "/project")
    return { location: { directory: "/project" }, data: { info: {
      id, provider: "local", visibility: "local", time: { updated: 42 }, entry: "index.html", sessionID: "ses_original",
    } } }
  }
  native.files = async () => files
  const approval = reviewedPublish({ native, scope: "/project", namespace: "scoped:", authority: async () => undefined,
    storage: { get: (k) => map.get(k), set: (k, v) => map.set(k, v), remove: (k) => map.delete(k),
      scan: () => ({ entries: [...map].map(([key, value]) => ({ key, value })) }) },
    channel: async () => ({ sessionID: "ses_root" }), revision: async () => undefined,
  })
  const digest = bundleDigest("index.html", files)
  await approval.prepare({ artifactID: "art_source", sourceUpdatedAt: 42, sourceDigest: digest,
    bundleDigest: digest, entry: "index.html" })
  assert.ok(scopes.length >= 2)
  assert.ok(scopes.every(([, scope]) => scope === "/project"))
})
