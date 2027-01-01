import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { mkdtemp, readFile, rm, stat } from "node:fs/promises"
import { join } from "node:path"
import { fileURLToPath, pathToFileURL } from "node:url"
import { test } from "node:test"
import { setTimeout as delay } from "node:timers/promises"
import { disposeStableAssetsFixture } from "./stable-assets-fixture.mjs"

const here = fileURLToPath(new URL(".", import.meta.url))
const token = "stable-fixture-bearer-only-not-a-real-secret"
const domain = "share.example.invalid"
const chunkBytes = 512 * 1024
const mint = (id = "one", prior) => {
  const generation = prior?.generation ?? crypto.randomUUID(), release = crypto.randomUUID()
  return {
    artifactID: `art_source_${id}`, publicationID: `art_copy_${id}`, generation, release, entry: "index.html",
    shell: `https://page-${generation.replaceAll("-", "")}-unbound-share.${domain}`,
    content: `https://content-${release.replaceAll("-", "")}-unbound-share.${domain}`,
    ...(prior && { previousRelease: prior.release }),
  }
}
const html = Buffer.from("<!doctype html><h1>Reviewed café</h1>\r\n")
const entryFile = { path: "index.html", type: "text/html; charset=utf-8", size: html.length }

async function fixture(t, stable = true) {
  const deps = process.env.PUBLIC_LINK_TEST_DEPS
  assert.ok(deps, "Set PUBLIC_LINK_TEST_DEPS to the local Miniflare package directory")
  const { Miniflare, convertV4MiniflareOptions } = await import(pathToFileURL(join(deps, "miniflare/dist/src/index.js")))
  const root = await mkdtemp("/tmp/opencode/stable-assets.")
  const create = () => new Miniflare(convertV4MiniflareOptions({
    host: "127.0.0.1", port: 0, cf: false, telemetry: { enabled: false },
    resourcePersistencePath: root,
    compatibilityDate: "2026-11-01", modulesRoot: here, modules: [
      { type: "ESModule", path: join(here, "stable-fixture.mjs"), contents: `
        import control, { guardedComment, PublicLinks } from "./public-control.mjs"
        export class FixtureLinks extends PublicLinks {
          owner(op, body) { return super.owner(op, body, body.fixtureNow ?? Date.now()) }
          async dropNextCleanupAlarm() {
            this.ctx.storage.transactionSync(() => this.stable.cleanBatch())
            await this.ctx.storage.deleteAlarm()
          }
          async inspect(release) {
            const count = (table) => this.first("SELECT count(*) AS n FROM stable_" + table + " WHERE release=?", release).n
            return { manifests: count("manifests"), files: count("files"), chunks: count("chunks"), alarm: await this.ctx.storage.getAlarm() }
          }
        }
        export default { async fetch(request, env) {
          const { pathname, searchParams: params } = new URL(request.url)
          if (pathname.startsWith("/owner/")) return control.fetch(request, env)
          if (pathname === "/oversized-chunk") {
            // Call the real handler without ending a live HTTP upload. A
            // socket may close before Undici finishes sending the rejected body.
            const body = JSON.stringify({ base64: "A".repeat(800 * 1024) })
            const token = params.has("authorized") ? env.OWNER_TOKEN : "wrong-key"
            return control.fetch(new Request("https://fixture/owner/stageFileChunk", {
              method: "POST", headers: { Authorization: "Bearer " + token, "Content-Type": "application/json",
                "Content-Length": String(body.length) }, body,
            }), env)
          }
          if (pathname === "/oversized-manifest") {
            // Exercise the streaming cap without a declared length, independent of early HTTP upload termination.
            const body = new ReadableStream({ start(controller) {
              for (let i = 0; i < 6; i++) controller.enqueue(new Uint8Array(512 * 1024))
              controller.close()
            } })
            return control.fetch(new Request("https://fixture/owner/stageFiles", {
              method: "POST", headers: { Authorization: "Bearer " + env.OWNER_TOKEN }, body,
            }), env)
          }
          const stub = env.LINKS.getByName("public-links")
          if (pathname === "/drop-next-cleanup-alarm") {
            await stub.dropNextCleanupAlarm()
            return new Response(null, { status: 204 })
          }
          if (pathname === "/resolve") return Response.json(await stub.stableResolve(params.get("role"), params.get("id")))
          if (pathname === "/inspect") return Response.json(await stub.inspect(params.get("release")))
          if (pathname === "/comment") {
            const result = await guardedComment(env, await request.json(), { text: "Still here", idempotencyKey: crypto.randomUUID() }, "192.0.2.1")
            return Response.json(result.value, { status: result.status })
          }
          if (pathname === "/asset") {
            const response = await stub.stableAsset(params.get("release"), params.get("path"), params.has("head"))
            if (response) {
              response.headers.set("X-Fixture-RPC-Length", response.headers.get("Content-Length"))
              response.headers.set("X-Fixture-RPC-Has-Body", String(response.body !== null))
              response.headers.set("Cache-Control", "no-transform")
              return response
            }
          }
          return new Response(null, { status: 404 })
        } }
      ` },
      ...["public-control.mjs", "guest-comment-write.mjs", "stable-assets.mjs", "stable-hosts.mjs"]
        .map((file) => ({ type: "ESModule", path: join(here, file) })),
    ],
    durableObjects: { LINKS: { className: "FixtureLinks", useSQLite: true } },
    bindings: { OWNER_TOKEN: token, ...(stable ? { SHARE_DOMAIN: domain } : {}) },
  }))
  let worker
  disposeStableAssetsFixture(t, root, () => worker?.dispose())
  worker = create()
  const call = (op, body, auth = token) => worker.dispatchFetch(`https://owner-unbound-share.${domain}/owner/${op}`, {
    method: "POST", headers: { Authorization: `Bearer ${auth}`, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  })
  return {
    call,
    oversizedChunk: (authorized) => worker.dispatchFetch("https://fixture/oversized-chunk" + (authorized ? "?authorized" : "")),
    oversizedManifest: () => worker.dispatchFetch("https://fixture/oversized-manifest"),
    stage: (link, files = [entryFile]) => call("stageFiles", { ...link, files }),
    chunk: (link, path = entryFile.path, index = 0, data = html) =>
      call("stageFileChunk", { ...link, path, index, base64: data.toString("base64") }),
    purge: ({ publicationID, generation, release }) => call("purgeFiles", { publicationID, generation, release }),
    resolve: async (role, id) => (await worker.dispatchFetch(`https://fixture/resolve?${new URLSearchParams({ role, id })}`)).json(),
    asset: (release, path = entryFile.path, head = false) =>
      worker.dispatchFetch(`https://fixture/asset?${new URLSearchParams({ release, path, ...(head ? { head: "" } : {}) })}`,
        { method: head ? "HEAD" : "GET", headers: { "Accept-Encoding": "identity" } }),
    inspect: async (release) => (await worker.dispatchFetch(`https://fixture/inspect?release=${release}`)).json(),
    comment: (link) => worker.dispatchFetch("https://fixture/comment", { method: "POST", body: JSON.stringify(link) }),
    dropNextCleanupAlarm: () => worker.dispatchFetch("https://fixture/drop-next-cleanup-alarm"),
    restart: async () => { await worker.dispose(); worker = create(); await worker.ready },
  }
}

test("stable assets fixture cleanup removes only a passing test's home", async (t) => {
  const root = await mkdtemp("/tmp/opencode/stable-assets-cleanup.")
  t.after(() => rm(root, { recursive: true, force: true }))

  // Run real node:test hooks without making the deliberately failing cases fail this suite.
  const env = { ...process.env }
  delete env.NODE_TEST_CONTEXT
  const cases = ["pass", "setup", "assertion", "dispose", "abort"]
  const child = spawnSync(process.execPath, ["--test-reporter=tap", "--input-type=module", "-e", `
    import assert from "node:assert/strict"
    import { mkdir, writeFile } from "node:fs/promises"
    import { join } from "node:path"
    import { test } from "node:test"
    import { disposeStableAssetsFixture } from ${JSON.stringify(new URL("./stable-assets-fixture.mjs", import.meta.url).href)}

    const [root, ...cases] = process.argv.slice(1)
    for (const name of cases) {
      const controller = new AbortController()
      test(name, { signal: controller.signal }, async (t) => {
        const home = join(root, name)
        await mkdir(home)
        await writeFile(join(home, "evidence"), name)
        disposeStableAssetsFixture(t, home, async () => {
          await writeFile(join(home, "disposed"), name)
          if (name === "dispose") throw new Error("deliberate disposal failure")
        })
        if (name === "setup") throw new Error("deliberate setup failure")
        if (name === "assertion") assert.fail("deliberate assertion failure")
        if (name === "abort") controller.abort()
      })
    }
  `, root, ...cases], { env, encoding: "utf8", timeout: 10_000 })
  assert.ifError(child.error)
  assert.equal(child.status, 1, child.stdout + child.stderr)
  assert.match(child.stdout, /^ok \d+ - pass$/m)
  await assert.rejects(stat(join(root, "pass")), { code: "ENOENT" })
  for (const name of cases.slice(1)) {
    assert.match(child.stdout, new RegExp(`^not ok \\d+ - ${name}$`, "m"))
    assert.equal(await readFile(join(root, name, "evidence"), "utf8"), name)
    assert.equal(await readFile(join(root, name, "disposed"), "utf8"), name)
  }
})

test("only a complete, sealed, exact stable release becomes readable and survives a restart", async (t) => {
  const { call, stage, chunk, resolve, asset, restart } = await fixture(t)
  const link = mint()
  const binaryPath = "media/a? #é.bin"
  const media = Buffer.alloc(chunkBytes + 3, 0x4a)
  media.set([9, 0, 255], chunkBytes)
  const files = [entryFile, { path: binaryPath, type: "application/octet-stream", size: media.length },
    { path: "empty.txt", type: "text/plain", size: 0 }]
  assert.equal((await stage(link, files)).status, 404, "a reservation is required")
  assert.equal((await call("reserve", link, "wrong-key")).status, 401)
  assert.equal((await call("reserve", { ...link, shell: "https://not-the-shell.invalid" })).status, 400)
  assert.equal((await call("reserve", link)).status, 200)
  assert.equal((await call("seal", link)).status, 409, "a manifest is required")
  assert.equal((await stage(link, files)).status, 200)
  assert.equal((await stage(link, [...files].reverse())).status, 200, "an exact manifest can retry")
  assert.equal((await stage(link, files.slice(0, 2))).status, 409, "a manifest is immutable")
  assert.equal((await chunk(link)).status, 200)
  assert.equal((await chunk(link)).status, 200, "an identical chunk can retry")
  assert.equal((await chunk(link, entryFile.path, 0, Buffer.alloc(html.length))).status, 409, "conflicting bytes cannot overwrite")
  assert.equal((await chunk(link, binaryPath, 1, media.subarray(chunkBytes))).status, 200, "out-of-order chunks are allowed")
  assert.equal((await call("seal", link)).status, 409, "every chunk must be present")
  assert.equal((await chunk(link, binaryPath, 0, media.subarray(0, chunkBytes))).status, 200)
  assert.equal((await asset(link.release, binaryPath)).status, 404)
  assert.equal(await resolve("shell", link.generation), null)
  assert.equal((await call("seal", link)).status, 200)
  assert.equal((await call("seal", link)).status, 200)
  assert.equal((await chunk(link)).status, 409, "sealed bytes cannot be staged again")
  assert.equal((await asset(link.release)).status, 404, "a sealed candidate is not yet active")
  assert.equal((await call("activate", { ...link, entry: binaryPath })).status, 409)
  assert.equal((await call("activate", { ...link, content: "https://not-the-content.invalid" })).status, 400)
  assert.equal((await call("activate", link)).status, 200)
  await restart()
  const { artifactID, publicationID, generation, release, entry, content, shell } = link
  const metadata = { artifactID, publicationID, generation, release, entry, allowComments: false, content, shell }
  assert.deepEqual(await resolve("shell", generation), { ...metadata, commentWrites: 2 })
  assert.deepEqual(await resolve("content", release), metadata)
  assert.equal(await resolve("content", generation), null)
  assert.equal(await resolve("owner", generation), null)
  assert.equal(await resolve("shell", generation.replaceAll("-", "")), null)
  const page = await asset(release)
  assert.equal(page.headers.get("content-type"), entryFile.type)
  assert.equal(page.headers.get("x-fixture-rpc-length"), String(html.length))
  assert.equal(page.headers.get("content-length"), String(html.length))
  assert.deepEqual(Buffer.from(await page.arrayBuffer()), html)
  const file = await asset(release, binaryPath)
  assert.equal(file.headers.get("content-type"), "application/octet-stream")
  assert.deepEqual(Buffer.from(await file.arrayBuffer()), media)
  const head = await asset(release, binaryPath, true)
  assert.equal(head.headers.get("content-length"), String(media.length))
  assert.equal(head.body, null)
  assert.equal(head.headers.get("x-fixture-rpc-has-body"), "false")
  const empty = await asset(release, "empty.txt")
  assert.equal(empty.headers.get("x-fixture-rpc-length"), "0")
  assert.equal(empty.headers.get("content-length"), "0")
  assert.equal(await empty.text(), "")
  for (const path of [binaryPath.toUpperCase(), encodeURIComponent(binaryPath), "../index.html", "", "missing"]) {
    assert.equal((await asset(release, path)).status, 404, path)
  }
})

test("staging validates identity, exact paths, MIME, chunk lengths and per-release budgets", async (t) => {
  const { call, stage, chunk } = await fixture(t)
  const link = mint()
  assert.equal((await call("reserve", { ...link, generation: "-".repeat(36) })).status, 400)
  assert.equal((await call("reserve", link)).status, 200)
  assert.equal((await stage({ ...link, release: crypto.randomUUID() })).status, 409)
  assert.equal((await stage({ ...link, artifactID: "art_other" })).status, 404)
  for (const file of [
    { path: "../index.html" }, { path: "a//part" }, { path: "a\\part" }, { path: "\0" },
    { type: "not mime" }, { type: "text/html\r\nX-Test: injected" }, { size: -1 }, { size: 0.5 },
  ]) assert.equal((await stage(link, [{ ...entryFile, ...file }])).status, 400, JSON.stringify(file))
  assert.equal((await stage(link, [{ ...entryFile, path: "other.html" }])).status, 400, "entry must be present")
  assert.equal((await stage(link, [entryFile, entryFile])).status, 400, "duplicate file paths are invalid")
  assert.equal((await stage(link, [{ ...entryFile, size: 25 * 1024 * 1024 + 1 }])).status, 413)
  assert.equal((await stage(link, [entryFile, ...Array.from({ length: 3 }, (_, i) =>
    ({ path: `${i}.bin`, type: "application/octet-stream", size: 25 * 1024 * 1024 }))])).status, 413)
  assert.equal((await stage(link, [entryFile, ...Array.from({ length: 1000 }, (_, i) =>
    ({ path: `${i}.bin`, type: "application/octet-stream", size: 0 }))])).status, 413)
  assert.equal((await stage(link)).status, 200)
  for (const [path, index, data] of [["unlisted.html", 0, html], [entryFile.path, 1, html], [entryFile.path, -1, html],
    [entryFile.path, 0, html.subarray(1)]]) {
    assert.equal((await chunk(link, path, index, data)).status, 400)
  }
  assert.equal((await call("stageFileChunk", { ...link, path: entryFile.path, index: 0, base64: "no!base64" })).status, 400)
  assert.equal((await chunk(link)).status, 200)
})

test("a new activation closes the older release; stop and discard fence cleanup independently", async (t) => {
  const { call, stage, chunk, purge, resolve, asset } = await fixture(t)
  const first = mint()
  const next = mint("one", first)
  const abandoned = mint("one", first)
  const other = mint("other")
  assert.equal((await call("reserve", first)).status, 200)
  assert.equal((await call("reserve", { ...other, generation: first.generation, shell: first.shell })).status, 409)
  assert.equal((await call("reserve", { ...other, release: first.release, content: first.content })).status, 409)
  await stage(first)
  await chunk(first)
  await call("seal", first)
  assert.equal((await purge(first)).status, 409, "a staged candidate must first be closed")
  assert.equal((await call("activate", first)).status, 200)
  assert.equal((await call("set", { ...first, allowComments: true })).status, 200)
  assert.equal((await call("claimUpdate", { ...abandoned, fixtureNow: 1 })).status, 200)
  assert.equal((await call("stageFiles", { ...abandoned, files: [entryFile], fixtureNow: 120_001 })).status, 409)
  assert.equal((await call("claimUpdate", { ...next, fixtureNow: 120_001 })).status, 200)
  assert.equal((await chunk(abandoned)).status, 409, "expired claim may not be restaged")
  assert.equal((await purge(abandoned)).status, 200)
  const n = { ...next, fixtureNow: 120_010 }
  assert.equal((await stage(n)).status, 200)
  assert.equal((await chunk(n)).status, 200)
  assert.equal((await call("seal", n)).status, 200)
  assert.equal((await asset(first.release)).status, 200)
  assert.equal((await asset(n.release)).status, 404)
  assert.equal((await purge(n)).status, 409, "cannot delete an open update")
  assert.equal((await call("activate", n)).status, 200)
  assert.equal((await purge(n)).status, 409, "cannot delete live bytes")
  assert.equal((await asset(first.release)).status, 404, "superseded bytes are closed before purge")
  assert.equal(await resolve("content", first.release), null)
  assert.equal((await resolve("shell", first.generation)).release, n.release)
  assert.equal((await resolve("shell", first.generation)).allowComments, true)
  assert.equal((await purge(first)).status, 200)
  assert.equal((await purge(first)).status, 200)
  const rejected = mint("one", n)
  assert.equal((await call("claimUpdate", rejected)).status, 200)
  assert.equal((await stage(rejected)).status, 200)
  assert.equal((await call("discard", rejected)).status, 200)
  assert.equal((await purge(rejected)).status, 200)
  assert.equal((await stage(rejected)).status, 409)
  assert.equal((await call("stop", first)).status, 200)
  assert.equal((await asset(n.release)).status, 404, "stopped bytes are closed before purge")
  assert.equal(await resolve("shell", first.generation), null)
  assert.equal((await purge(n)).status, 200)
  assert.equal((await call("activate", n)).status, 409)
})

test("an unconfigured Worker keeps legacy reserve, seal and activate behavior", async (t) => {
  const { call, stage } = await fixture(t, false)
  const link = { ...mint(), content: "https://old-worker.invalid", shell: "https://old-shell.invalid" }
  assert.equal((await call("reserve", link)).status, 200)
  assert.equal((await stage(link)).status, 400)
  assert.equal((await call("seal", link)).status, 200)
  assert.equal((await call("activate", link)).status, 200)
})
test("the shared storage budget counts pending manifests until the owner closes and purges them", async (t) => {
  const { call, stage, purge } = await fixture(t)
  const files = [entryFile, ...[25, 25, 13].map((size, index) => ({
    path: `${index}.bin`, type: "application/octet-stream", size: size * 1024 * 1024,
  }))]
  const links = Array.from({ length: 5 }, (_, index) => mint(`budget_${index}`))
  for (const link of links) assert.equal((await call("reserve", link)).status, 200)
  for (const link of links.slice(0, 4)) assert.equal((await stage(link, files)).status, 200)
  assert.equal((await stage(links[4], files)).status, 507)
  assert.equal((await call("discard", links[0])).status, 200)
  assert.equal((await stage(links[4], files)).status, 507)
  assert.equal((await purge(links[0])).status, 200)
  assert.equal((await stage(links[4], files)).status, 200)
})
test("Stop schedules its own durable cleanup and a replacement generation keeps its assets and prior comments", async (t) => {
  const { call, stage, chunk, resolve, asset, restart, inspect, comment } = await fixture(t)
  const first = mint("stop")
  assert.equal((await call("reserve", first)).status, 200)
  assert.equal((await stage(first)).status, 200)
  assert.equal((await chunk(first)).status, 200)
  assert.equal((await call("seal", first)).status, 200)
  assert.equal((await call("activate", first)).status, 200)
  assert.equal((await call("set", { ...first, allowComments: true })).status, 200)
  assert.equal((await comment(first)).status, 200)
  const before = await inspect(first.release)
  assert.equal(before.chunks, 1)
  assert.ok(before.alarm)
  assert.equal((await call("stop", first)).status, 200)
  assert.equal((await asset(first.release)).status, 404)
  const stopped = await inspect(first.release)
  assert.equal(stopped.chunks, 1, "Stop closes the gate before separately removing payload")
  assert.ok(stopped.alarm < before.alarm, "the existing comment alarm must be moved up promptly")
  await restart()
  const replacement = { ...mint("replacement"), artifactID: first.artifactID }
  assert.equal((await call("reserve", replacement)).status, 200)
  assert.equal((await stage(replacement)).status, 200)
  assert.equal((await chunk(replacement)).status, 200)
  assert.equal((await call("seal", replacement)).status, 200)
  assert.equal((await call("activate", replacement)).status, 200)
  const deadline = Date.now() + 10_000
  let rows
  do {
    rows = await inspect(first.release)
    if (!rows.manifests) break
    await delay(100)
  } while (Date.now() < deadline)
  assert.deepEqual({ manifests: rows.manifests, files: rows.files, chunks: rows.chunks }, { manifests: 0, files: 0, chunks: 0 })
  assert.equal(await resolve("shell", first.generation), null)
  assert.equal((await resolve("shell", replacement.generation)).release, replacement.release)
  assert.equal((await asset(replacement.release)).status, 200)
  const feed = await (await call("list", { artifactID: first.artifactID })).json()
  assert.deepEqual(feed.comments.map(({ release, text }) => ({ release, text })), [{ release: first.release, text: "Still here" }])
})
test("release-checked Stop rejects a newer release of the same generation", async (t) => {
  for (const stable of [true, false]) {
    const { call, stage, chunk, asset } = await fixture(t, stable)
    const first = mint("reviewed"), latest = mint("reviewed", first)
    for (const [op, link] of [["reserve", first], ["claimUpdate", latest]]) {
      assert.equal((await call(op, link)).status, 200)
      if (stable) {
        assert.equal((await stage(link)).status, 200)
        assert.equal((await chunk(link)).status, 200)
      }
      assert.equal((await call("seal", link)).status, 200)
      assert.equal((await call("activate", link)).status, 200)
    }
    const qualified = { ...latest, expectedRelease: first.release }
    assert.equal((await call("stopExpectedRelease", qualified)).status, 409)
    assert.equal((await call("stopExpectedRelease", { ...latest, expectedRelease: latest.release, generation: crypto.randomUUID() })).status, 409)
    assert.equal((await call("stopExpectedRelease", latest)).status, 400)
    assert.equal((await (await call("record", latest)).json()).release, latest.release)
    assert.equal((await (await call("settings", latest)).json()).state, "active")
    if (stable) assert.equal((await asset(latest.release)).status, 200)
    assert.equal((await call("stopExpectedRelease", { ...latest, expectedRelease: latest.release })).status, 200)
    assert.equal((await (await call("settings", latest)).json()).state, "closed")
    assert.equal((await call("stop", first)).status, 200, "ordinary Stop does not compare a release")
  }
})

test("authenticated upload JSON is bounded while a full chunk and a near-limit manifest remain valid", async (t) => {
  const { call, stage, chunk, oversizedManifest, oversizedChunk } = await fixture(t)
  const link = mint("size")
  assert.equal((await call("reserve", link)).status, 200)
  assert.equal((await oversizedChunk(false)).status, 401)
  assert.equal((await oversizedChunk(true)).status, 413)
  assert.equal((await oversizedManifest()).status, 413)
  // Each filename uses 1 KiB of UTF-8 and JSON must escape every quote.
  const files = [entryFile, { path: "blob.bin", type: "application/octet-stream", size: chunkBytes },
    ...Array.from({ length: 998 }, (_, i) => ({ path: `${String(i).padStart(3, "0")}${'"'.repeat(1021)}`, type: "text/plain", size: 0 }))]
  assert.equal((await stage(link, files)).status, 200)
  assert.equal((await chunk(link, "blob.bin", 0, Buffer.alloc(chunkBytes, 0x81))).status, 200)
  assert.equal((await chunk(link)).status, 200)
  assert.equal((await call("seal", link)).status, 200)
})
test("a later reservation re-arms stopped cleanup after a lost next alarm", async (t) => {
  const { call, stage, chunk, asset, inspect, dropNextCleanupAlarm } = await fixture(t)
  const stopped = mint("stopped_batched")
  const bytes = Buffer.alloc(chunkBytes, 0x61)
  const path = "payload.bin"
  assert.equal((await call("reserve", stopped)).status, 200)
  assert.equal((await stage(stopped, [entryFile, { path, type: "application/octet-stream", size: 17 * chunkBytes }])).status, 200)
  assert.equal((await chunk(stopped)).status, 200)
  for (let i = 0; i < 17; i++) assert.equal((await chunk(stopped, path, i, bytes)).status, 200)
  assert.equal((await call("seal", stopped)).status, 200)
  assert.equal((await call("activate", stopped)).status, 200)
  assert.equal((await call("stop", stopped)).status, 200)
  assert.equal((await asset(stopped.release, path)).status, 404)
  assert.equal((await dropNextCleanupAlarm()).status, 204)
  const interrupted = await inspect(stopped.release)
  assert.equal(interrupted.manifests, 1)
  assert.equal(interrupted.chunks, 2)
  assert.equal(interrupted.alarm, null)
  assert.equal((await call("reserve", mint("new_reservation"))).status, 200)
  assert.ok((await inspect(stopped.release)).alarm, "the owner’s next reservation must re-arm queued cleanup")
  const deadline = Date.now() + 10_000
  while ((await inspect(stopped.release)).manifests && Date.now() < deadline) await delay(100)
  const after = await inspect(stopped.release)
  assert.equal(after.manifests, 0)
  assert.equal(after.chunks, 0)
})
