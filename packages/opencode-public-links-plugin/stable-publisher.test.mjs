import assert from "node:assert/strict"
import { test } from "node:test"
import { guardedPublisher, pendingKey, reconcilePublicLink } from "./guarded-publisher.mjs"
import { bundleDigest, copyMarker, releaseEntry, reviewedPublish } from "./publish-intent.mjs"
import { publicAuthority } from "./public-owner.mjs"

const scope = "/stable-fixture", artifactID = "art_original", publicationID = "art_public"
const entry = "index.html", domain = "example.invalid", namespace = "fixture:"
const context = { signal: new AbortController().signal }
const key = "Z".repeat(32)
const file = (bytes, contentType) => ({ bytes: Buffer.from(bytes), contentType })
const html = `<meta http-equiv="Content-Security-Policy" content="connect-src 'self'"><h1>Approved</h1>`
const input = { id: publicationID, visibility: "public", manifest: { bindings: [], crons: [] } }

function fixture(stable = true, send) {
  const calls = [], values = new Map(), payloads = new Set()
  let record, nativeCopy, refuse
  const storage = {
    get: async (key) => values.get(key),
    set: async (key, value) => values.set(key, value),
    remove: async (key) => values.delete(key),
    scan: async ({ prefix }) => ({ entries: [...values].filter(([key]) => key.startsWith(prefix)).map(([key, value]) => ({ key, value })) }),
  }
  const nativeSource = { location: { directory: scope }, data: { info: {
    id: artifactID, entry, provider: "local", visibility: "local", time: { updated: 1 }, sessionID: "ses_owner",
  } } }
  const native = async (id) => id === artifactID ? nativeSource : nativeCopy
  native.files = async () => ({ [entry]: Buffer.from(html) })
  const authority = publicAuthority("https://owner-unbound-share.example.invalid", key, async (url, request) => {
    assert.equal(url.origin, "https://owner-unbound-share.example.invalid")
    assert.equal(request.headers.Authorization, `Bearer ${key}`)
    assert.equal(request.redirect, "error")
    const op = url.pathname.slice(7)
    const body = JSON.parse(request.body)
    calls.push([op, body])
    if (send) return send(url, request)
    if (refuse?.(op, body)) return Response.json({}, { status: 503 })
    switch (op) {
      case "reserve":
        record = { artifactID, state: "reserved", generation: body.generation, release: body.release }
        break
      case "stageFiles": payloads.add(body.release); break
      case "record": return record ? Response.json(record) : Response.json({}, { status: 404 })
      case "activate": record = { ...record, state: "active", release: body.release }; break
      case "stop": record = { ...record, state: "stopped" }; return Response.json({ stopped: true })
      case "discard": return Response.json({ discarded: true })
      case "purgeFiles": payloads.delete(body.release); break
      case "claimUpdate":
      case "stageFileChunk":
      case "seal": break
      default: assert.fail(`Unexpected owner operation ${op}`)
    }
    return Response.json({})
  })
  const review = reviewedPublish({ native, storage, scope, authority, namespace, channel: async (id) => id && ({ sessionID: id }),
    publishedReceipt: (release) => storage.get(`${namespace}receipt:${release}`),
  })
  const base = {
    create: async (data) => {
      calls.push(["worker-create", data])
      return { url: data.guard.shell + "/", receipt: { script: "old-transport" } }
    },
    update: async (id) => { calls.push(["worker-update", id]); return { url: "https://legacy.example.invalid/" } },
    delete: async (id, receipt) => { calls.push(["worker-delete", { id, receipt }]) },
  }
  const publisher = guardedPublisher(base, { scope, domain, storage, authority, native, review, namespace, stable })
  async function approved(assets, previous) {
    const files = Object.fromEntries(Object.entries(assets).map(([name, file]) => [name, file.bytes]))
    const { intent } = await review.prepare({ artifactID, sourceUpdatedAt: 1, entry,
      sourceDigest: bundleDigest(entry, await native.files()),
      bundleDigest: bundleDigest(entry, files),
      ...(previous ? { publicationID, expectedPublicationEntry: nativeCopy.data.info.entry } : {}),
    })
    return { ...input, entry: releaseEntry(intent, entry), assets: {
      [copyMarker]: file(JSON.stringify({ intent, of: artifactID }), "application/json"),
      ...Object.fromEntries(Object.entries(assets).map(([name, value]) => [releaseEntry(intent, name), value])),
    } }
  }
  const commit = (made, request) => {
    const files = {}, omitted = {}
    for (const [name, file] of Object.entries(request.assets)) {
      const text = file.bytes.toString()
      if (Buffer.from(text).equals(file.bytes)) files[name] = text
      else omitted[name] = file.bytes.byteLength
    }
    nativeCopy = { location: { directory: scope }, data: {
      info: { id: publicationID, provider: "cloudflare", visibility: "public", entry: request.entry, url: made.url },
      files, omitted,
    } }
  }
  const journals = async () => (await storage.scan({ prefix: namespace + pendingKey })).entries
  const recover = async () => {
    const pending = (await journals()).at(-1)?.value
    if (pending) await reconcilePublicLink({ storage, authority, native, cleanup: publisher.cleanup }, pending,
      () => pending.created + 120_000)
  }
  return { publisher, approved, calls, payloads, journals, recover, commit, block: (fn) => { refuse = fn } }
}

const page = (text = html) => ({ [entry]: file(text, "text/html") })
const names = (calls) => calls.map(([op]) => op)

test("stable publishing sends reviewed reachable files in binary chunks but excludes private unlinked files", async () => {
  const { publisher, approved, calls } = fixture()
  const binary = Buffer.alloc(524_289, 0x93)
  binary[524_288] = 0xff
  const linked = html + `<link rel="stylesheet" href="style.css"><a href="empty.txt">Empty</a>`
  const css = `div{background-image:url("data/blob.bin")}`
  const request = await approved({ ...page(linked), "style.css": file(css, "text/css"),
    "data/blob.bin": file(binary, "application/octet-stream"), "empty.txt": file("", "text/plain"),
    "draft/internal-notes.md": file("Approved bundle but not linked", "text/markdown"),
  })
  const made = await publisher.create(request, context)
  const { generation, release } = made.receipt.guard
  const shell = `https://page-${generation.replaceAll("-", "")}-unbound-share.example.invalid`
  const content = `https://content-${release.replaceAll("-", "")}-unbound-share.example.invalid`
  const id = { artifactID, publicationID, generation, release }
  const preparedHtml = linked.replace("'self'", `'self' ${content}`)
  assert.equal(made.url, shell + "/")
  assert.equal(made.receipt.guard.content, content)
  assert.equal(made.receipt.guard.stable, true)
  assert.equal(Object.hasOwn(made.receipt, "script"), false)
  assert.deepEqual(names(calls), ["reserve", "stageFiles", "stageFileChunk", "stageFileChunk", "stageFileChunk", "stageFileChunk", "seal"])
  assert.deepEqual(calls[1][1], { ...id, entry, files: [
    { path: entry, type: "text/html", size: Buffer.byteLength(preparedHtml) },
    { path: "style.css", type: "text/css", size: Buffer.byteLength(css) },
    { path: "data/blob.bin", type: "application/octet-stream", size: 524_289 },
    { path: "empty.txt", type: "text/plain", size: 0 },
  ] })
  assert.deepEqual(calls[2][1], { ...id, path: entry, index: 0, base64: Buffer.from(preparedHtml).toString("base64") })
  assert.deepEqual(calls[3][1], { ...id, path: "style.css", index: 0, base64: Buffer.from(css).toString("base64") })
  assert.deepEqual(calls[4][1], { ...id, path: "data/blob.bin", index: 0, base64: binary.subarray(0, 524_288).toString("base64") })
  assert.deepEqual(calls[5][1], { ...id, path: "data/blob.bin", index: 1, base64: "/w==" })
})

test("stable payload retirement waits for exact native promotion and Stop purges a live release even from a stale receipt", async () => {
  const { publisher, approved, calls, payloads, recover, commit } = fixture()
  const original = await approved(page())
  const first = await publisher.create(original, context)
  commit(first, original)
  await recover()
  assert.deepEqual(names(calls).slice(-2), ["record", "activate"])
  const edit = await approved(page("new release"), first)
  const second = await publisher.update(publicationID, { ...edit, receipt: first.receipt }, context)
  assert.equal(second.url, first.url)
  assert.notEqual(second.receipt.guard.content, first.receipt.guard.content)
  const prev = first.receipt.guard.release, next = second.receipt.guard.release
  assert.deepEqual([...payloads], [prev, next])
  assert.equal(names(calls).includes("purgeFiles"), false)
  commit(second, edit)
  await recover()
  assert.deepEqual(names(calls).slice(-3), ["record", "activate", "purgeFiles"])
  const releaseBody = { publicationID, generation: first.receipt.guard.generation, release: prev }
  assert.deepEqual(calls.at(-1)[1], releaseBody)
  assert.deepEqual([...payloads], [next])
  await publisher.delete(publicationID, first.receipt, context)
  assert.deepEqual(names(calls).slice(-4), ["stop", "record", "purgeFiles", "purgeFiles"])
  assert.deepEqual(calls.at(-2)[1], { ...releaseBody, release: next })
  assert.deepEqual(calls.at(-1)[1], releaseBody)
  assert.deepEqual([...payloads], [])
})

test("an interrupted stable upload leaves its data-only journal queued until purge succeeds", async () => {
  const { publisher, approved, block, calls, journals, payloads, recover } = fixture()
  block((op) => ["stageFileChunk", "purgeFiles"].includes(op))
  await assert.rejects(publisher.create(await approved(page()), context), /refused stageFileChunk/)
  assert.deepEqual(names(calls), ["reserve", "stageFiles", "stageFileChunk", "discard", "purgeFiles"])
  assert.equal((await journals()).length, 1)
  assert.equal(payloads.size, 1)
  block(undefined)
  await recover()
  assert.deepEqual(names(calls).slice(-3), ["record", "discard", "purgeFiles"])
  assert.deepEqual(await journals(), [])
  assert.equal(payloads.size, 0)
})

test("guarded receipts cannot be reinterpreted by the other transport; unguarded copies still use legacy methods", async () => {
  const ordinary = fixture(false), stable = fixture()
  const old = await ordinary.publisher.create(await ordinary.approved(page()), context)
  const next = await stable.publisher.create(await stable.approved(page()), context)
  ordinary.calls.length = stable.calls.length = 0
  for (const [fixture, foreign] of [[ordinary, next], [stable, old]]) {
    await assert.rejects(fixture.publisher.update(publicationID, { ...input, receipt: foreign.receipt }, context), /transport/)
    await assert.rejects(fixture.publisher.delete(publicationID, foreign.receipt, context), /transport/)
    assert.deepEqual(fixture.calls, [])
    await fixture.publisher.update(publicationID, { ...input, receipt: { script: "legacy" } }, context)
    await fixture.publisher.delete(publicationID, { script: "legacy" }, context)
    assert.deepEqual(names(fixture.calls), ["worker-update", "worker-delete"])
  }
})

test("a data-only cleanup receipt cannot be used as an unguarded artifact receipt", async () => {
  const { publisher, approved, calls } = fixture()
  const made = await publisher.create(await approved(page()), context)
  const { guard, ...resource } = made.receipt
  calls.length = 0
  await assert.rejects(publisher.update(publicationID, { ...input, receipt: resource }, context), /transport/)
  await assert.rejects(publisher.delete(publicationID, resource, context), /transport/)
  const wrongCopy = "art_other"
  await assert.rejects(publisher.delete(wrongCopy, {
    guard, stableFiles: { ...resource.stableFiles, publicationID: wrongCopy },
  }, context), /transport/)
  assert.deepEqual(calls, [])
})

test("configuration rejects a non-boolean stable flag and a different control origin before registering a publisher", async () => {
  const { mkdtemp, writeFile } = await import("node:fs/promises")
  const plugin = (await import("./index.ts")).default
  const directory = await mkdtemp("/tmp/opencode/stable-key.")
  const keyFile = directory + "/fixture-key.json"
  const setup = (settings) => writeFile(keyFile, JSON.stringify({
    accountId: "fixture", apiToken: "fixture", zoneId: "fixture", domain,
    guarded: { controlWorker: "fixture", authorityID: crypto.randomUUID(), ...settings },
  }), { mode: 0o600 }).then(() => plugin.setup({ options: { keyFile }, location: { directory: scope } }))
  await assert.rejects(setup({ stable: "true" }), /stable.*boolean/i)
  await assert.rejects(setup({ stable: true, controlOrigin: "https://fixture.workers.dev" }), /stable.*owner/i)
  await assert.rejects(setup({ stable: true, controlOrigin: "https://owner-unbound-share.example.invalid/not-an-origin" }), /stable.*owner/i)
})

test("stable size and file-count limits reject before reserving or sending files", async () => {
  const cases = [
    [{ "big.bin": { bytes: Buffer.alloc(25 * 1024 * 1024 + 1), contentType: "application/octet-stream" } }, /25 MiB/],
    [{ ...Object.fromEntries(Array.from({ length: 3 }, (_, i) => [`${i}.bin`,
      { bytes: Buffer.alloc(22 * 1024 * 1024), contentType: "application/octet-stream" }])) }, /64 MiB/],
    [Object.fromEntries(Array.from({ length: 1000 }, (_, i) => [`${i}.txt`, file("", "text/plain")])), /1000 files/],
  ]
  for (const [assets, error] of cases) {
    const { publisher, approved, calls } = fixture()
    const links = Object.keys(assets).map((name) => `<a href="${name}">${name}</a>`).join("\n")
    await assert.rejects(publisher.create(await approved({ ...page(links), ...assets }), context), error)
    assert.deepEqual(calls, [])
  }
})

test("unlinked files do not count against the public release budget", async () => {
  const { publisher, approved, calls } = fixture()
  await publisher.create(await approved({ ...page(),
    "draft.bin": { bytes: Buffer.alloc(25 * 1024 * 1024 + 1), contentType: "application/octet-stream" },
  }), context)
  assert.deepEqual(calls.find(([op]) => op === "stageFiles")[1].files.map(({ path }) => path), [entry])
})

test("the native provider stages and closes real routed content through the stable authority", {
  skip: !process.env.PUBLIC_LINK_TEST_DEPS && "set PUBLIC_LINK_TEST_DEPS to test the local Worker",
}, async (t) => {
  const { mkdtemp } = await import("node:fs/promises")
  const { join } = await import("node:path")
  const { fileURLToPath, pathToFileURL } = await import("node:url")
  const { Miniflare, convertV4MiniflareOptions } = await import(pathToFileURL(
    join(process.env.PUBLIC_LINK_TEST_DEPS, "miniflare/dist/src/index.js"),
  ))
  const here = fileURLToPath(new URL(".", import.meta.url))
  const worker = new Miniflare(convertV4MiniflareOptions({
    host: "127.0.0.1", port: 0, cf: false, telemetry: { enabled: false },
    resourcePersistencePath: await mkdtemp("/tmp/opencode/stable-publisher."),
    workers: [{
      name: "stable", compatibilityDate: "2026-11-01", modulesRoot: here,
      modules: ["stable-router", "stable-hosts", "public-viewer", "public-shell", "guest-composer", "guest-comment-store", "guest-placement", "public-control", "guest-comment-write", "stable-assets"]
        .map((name) => ({ type: "ESModule", path: join(here, name + ".mjs") })),
      durableObjects: { LINKS: { className: "PublicLinks", useSQLite: true } },
      bindings: { SHARE_DOMAIN: domain, OWNER_TOKEN: key },
    }],
  }))
  t.after(() => worker.dispose())
  const router = await worker.getWorker("stable")
  // Workerd is local; preserve the production HTTPS URLs instead of adding a
  // loopback exception to the authenticated owner transport.
  const { publisher, approved, recover, commit, calls, journals } = fixture(true, (url, init) => router.fetch(String(url), init))
  const bytes = Buffer.alloc(524_289, 0xdc)
  bytes[524_288] = 0x0a
  const filePath = "/media/item.bin"
  const original = await approved({ ...page(html + `<a href="${filePath}">Download</a>`),
    [filePath.slice(1)]: file(bytes, "application/octet-stream"), "private-notes.txt": file("Keep private", "text/plain"),
  })
  const first = await publisher.create(original, context)
  const firstFile = first.receipt.guard.content + filePath
  assert.equal((await router.fetch(first.url)).status, 404)
  assert.equal((await router.fetch(firstFile)).status, 404)
  commit(first, original)
  await recover()
  const served = await router.fetch(firstFile)
  assert.equal(served.status, 200)
  assert.deepEqual(Buffer.from(await served.arrayBuffer()), bytes)
  assert.equal((await router.fetch(first.receipt.guard.content + "/private-notes.txt")).status, 404)
  assert.match(await (await router.fetch(first.url)).text(), /content-[a-f0-9]{32}-unbound-share\.example\.invalid\/index\.html/)

  const edit = await approved(page("<h1>Second release</h1>"), first)
  const second = await publisher.update(publicationID, { ...edit, receipt: first.receipt }, context)
  const secondFile = second.receipt.guard.content + "/index.html"
  assert.equal((await router.fetch(firstFile, { method: "HEAD" })).status, 200)
  assert.equal((await router.fetch(secondFile)).status, 404)
  commit(second, edit)
  await recover()
  assert.equal((await router.fetch(firstFile, { method: "HEAD" })).status, 404)
  assert.equal(await (await router.fetch(secondFile)).text(), "<h1>Second release</h1>")
  assert.equal(second.url, first.url)

  await publisher.delete(publicationID, first.receipt, context)
  assert.equal((await router.fetch(first.url)).status, 404)
  assert.equal((await router.fetch(secondFile, { method: "HEAD" })).status, 404)
  assert.deepEqual(await journals(), [])
  assert.deepEqual(calls.filter(([op]) => op === "purgeFiles").map(([, body]) => body.release), [
    first.receipt.guard.release, second.receipt.guard.release, first.receipt.guard.release,
  ])
  assert.equal(names(calls).some((op) => op.startsWith("worker-")), false)
})

test("only the named data file reaches the stable authority", async () => {
  const { publisher, approved, calls } = fixture()
  const request = await approved({ ...page(html + `<script>fetch("public/data.json")</script>`),
    "public/data.json": file('{"sample":"public"}', "application/json"),
    "draft/data.json": file('{"sample":"draft"}', "application/json"),
  })
  await publisher.create(request, context)
  assert.deepEqual(calls.find(([op]) => op === "stageFiles")[1].files.map(({ path }) => path), [entry, "public/data.json"])
  const { base64 } = calls.find(([op, body]) => op === "stageFileChunk" && body.path === "public/data.json")[1]
  assert.equal(Buffer.from(base64, "base64").toString(), '{"sample":"public"}')
})

test("a bare collision cannot reserve a stable release", async () => {
  const { publisher, approved, calls } = fixture()
  const request = await approved({ ...page(html + `<script>fetch("data.json")</script>`),
    "public/data.json": file("{}", "application/json"), "draft/data.json": file("{}", "application/json"),
  })
  await assert.rejects(publisher.create(request, context), { status: 422, message: /full bundle-root path/ })
  assert.deepEqual(calls, [])
})
