import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { randomBytes } from "node:crypto"
import { writeFileSync } from "node:fs"
import { chmod, lstat, mkdir, mkdtemp, readFile, realpath, rm, symlink, unlink, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { test } from "node:test"
import plugin, { channelSetup, createChannelHandler } from "./channel.mjs"

const secret = randomBytes(32).toString("base64url")
const directory = "/fixture/channel"
const sessionID = "ses_channel"

function request(body = '{"text":"Please check."}', { path = "/ask", method = "POST",
  authorization = `Bearer ${secret}`, contentType = "application/json", signal, headers = {} } = {}) {
  return new Request("http://localhost" + path, {
    method, body: method === "GET" ? undefined : body,
    headers: { authorization, "content-type": contentType, ...headers },
    signal, duplex: "half",
  })
}

const frames = async response => (await response.text()).trim().split("\n").map(line => JSON.parse(line))

test("streams a verified receipt before the answer without altering the request text", async () => {
  const reached = Promise.withResolvers()
  const receipt = Promise.withResolvers()
  const answer = Promise.withResolvers()
  const handle = createChannelHandler(secret, async (text, { onAccepted }) => {
    assert.equal(text, "  check café  ")
    reached.resolve()
    await receipt.promise
    onAccepted()
    onAccepted()
    return answer.promise
  })
  const response = await Promise.race([
    handle(request('{"text":"  check café  "}')),
    reached.promise.then(() => new Promise(resolve => setImmediate(() => resolve("still waiting for headers")))),
  ])
  assert.equal(response.status, 200)
  assert.equal(response.headers.get("cache-control"), "no-store")
  assert.equal(response.headers.get("content-type"), "application/x-ndjson")
  const reader = response.body.getReader()
  const first = reader.read()
  const early = await Promise.race([first, new Promise(resolve => setImmediate(() => resolve("no frame")))])
  assert.equal(early, "no frame")
  receipt.resolve()
  assert.equal(new TextDecoder().decode((await first).value), '{"type":"accepted"}\n')
  answer.resolve("The answer.\nNo leaked frames.")
  assert.deepEqual(JSON.parse(new TextDecoder().decode((await reader.read()).value)),
    { type: "answer", text: "The answer.\nNo leaked frames." })
  assert.equal((await reader.read()).done, true)
})

test("does not dispatch unauthenticated requests or other routes and methods", async () => {
  const seen = []
  const handle = createChannelHandler(secret, async text => { seen.push(text) })
  for (const [options, status] of [
    [{ authorization: "" }, 401],
    [{ authorization: `Bearer ${secret.slice(0, -1)}` }, 401],
    [{ authorization: `Bearer ${secret[0] === "x" ? "y" : "x"}${secret.slice(1)}` }, 401],
    [{ authorization: `Bearer ${secret}, Bearer ${secret}` }, 401],
    [{ path: "/ask?sessionID=ses_other" }, 404], [{ path: "/ask?" }, 404],
    [{ path: "/ask/" }, 404], [{ path: "/%61sk" }, 404], [{ path: "/permission" }, 404],
    [{ method: "GET" }, 405], [{ method: "PUT" }, 405],
    [{ contentType: "text/plain" }, 415],
    [{ headers: { "content-encoding": "gzip" } }, 415],
  ]) {
    const response = await handle(request(undefined, options))
    assert.equal(response.status, status)
    assert.equal(await response.text(), "")
  }
  assert.deepEqual(seen, [])
})

test("rejects extra fields, duplicate keys and invalid text", async () => {
  const seen = []
  const handle = createChannelHandler(secret, async text => { seen.push(text) })
  for (const body of [
    "", "{", '{"text":27}', '{"text":"   "}', '["text"]',
    '{"text":"one","text":"two"}', '{"text":"one","te\\u0078t":"two"}',
    '{"text":"one","sessionID":"ses_other"}', '{"text":"one","operation":"interrupt"}',
    new Uint8Array([0x7b, 0xff, 0x7d]),
  ]) {
    assert.equal((await handle(request(body))).status, 400)
  }
  assert.deepEqual(seen, [])
})

test("caps the complete body at 8192 bytes, including streamed UTF-8 and JSON overhead", async () => {
  const handle = createChannelHandler(secret, async (_, { onAccepted }) => { onAccepted(); return "Accepted." })
  const limit = JSON.stringify({ text: "é".repeat(4090) + "x" })
  assert.equal(Buffer.byteLength(limit), 8192)
  const response = await handle(request(limit))
  assert.equal(response.status, 200)
  await response.text()
  const large = new TextEncoder().encode(limit + " ")
  const stream = new ReadableStream({
    start(controller) {
      controller.enqueue(large.subarray(0, 4096))
      controller.enqueue(large.subarray(4096))
      controller.close()
    },
  })
  assert.equal((await handle(request(stream))).status, 413)
  assert.equal((await handle(request("{}", { headers: { "content-length": "8193" } }))).status, 413)
})

test("four concurrent requests have independent frames and excess requests never enqueue", async () => {
  const held = new Map(Array.from({ length: 4 }, (_, index) => [`turn ${index}`, Promise.withResolvers()]))
  const seen = []
  const handle = createChannelHandler(secret, async (text, { onAccepted }) => {
    seen.push(text)
    onAccepted()
    await held.get(text)?.promise
    return `Answer for ${text}`
  })
  const ask = text => handle(request(JSON.stringify({ text })))
  const pending = []
  for (const text of held.keys()) {
    const response = await Promise.race([ask(text), new Promise(resolve => setImmediate(resolve))])
    assert.equal(response?.status, 200)
    pending.push(frames(response))
  }
  assert.equal((await ask("over capacity")).status, 429)
  assert.deepEqual(seen, [...held.keys()])
  for (const gate of [...held.values()].reverse()) gate.resolve()
  assert.deepEqual(await Promise.all(pending), [...held.keys()].map(text =>
    [{ type: "accepted" }, { type: "answer", text: `Answer for ${text}` }]))
  assert.equal((await ask("next turn")).status, 200)
})

test("disconnecting stops voice delivery without dropping admitted work", async () => {
  const caller = new AbortController(), nativeTurn = Promise.withResolvers()
  const completed = []
  const handle = createChannelHandler(secret, (text, { signal, onAccepted }) => {
    const result = nativeTurn.promise.then(() => completed.push(text))
    onAccepted()
    return Promise.race([result, new Promise(resolve => signal.addEventListener("abort", resolve, { once: true }))])
  })
  const response = await Promise.race([
    handle(request('{"text":"hold"}', { signal: caller.signal })),
    new Promise(resolve => setImmediate(resolve)),
  ])
  assert.equal(response?.status, 200)
  const reader = response.body.getReader()
  assert.equal(new TextDecoder().decode((await reader.read()).value), '{"type":"accepted"}\n')
  caller.abort()
  assert.equal((await reader.read()).done, true)
  nativeTurn.resolve()
  await nativeTurn.promise
  assert.deepEqual(completed, ["hold"])
})

test("does not return native exception details or accept a call aborted before admission", async () => {
  let calls = 0
  const handle = createChannelHandler(secret, () => { calls++; throw new Error("Fixture private detail") })
  const cancelled = await handle(request(undefined, { signal: AbortSignal.abort() }))
  assert.equal(cancelled.status, 499)
  assert.equal(calls, 0)
  const failed = await handle(request())
  assert.equal(failed.status, 200)
  assert.deepEqual(await frames(failed), [{ type: "unavailable" }])
  assert.equal(calls, 1)
})

test("does not pass off an unverified answer as native delivery", async () => {
  const handle = createChannelHandler(secret, async () => "Unverified text.")
  assert.deepEqual(await frames(await handle(request())), [{ type: "unavailable" }])
})

test("a failure after admission preserves the receipt and redirects the caller to the app", async () => {
  const handle = createChannelHandler(secret, async (_, { onAccepted }) => {
    onAccepted()
    throw new Error("Private native exception")
  })
  assert.deepEqual(await frames(await handle(request())), [
    { type: "accepted" }, { type: "answer", text: "Open Unbound to continue or see the answer." },
  ])
})

test("bounds answer frames to the text the voice agent can speak", async () => {
  const answer = "\u0000".repeat(50_000)
  const handle = createChannelHandler(secret, async (_, { onAccepted }) => {
    onAccepted()
    return answer
  })
  const response = await handle(request())
  const [receipt, reply] = await frames(response)
  assert.deepEqual(receipt, { type: "accepted" })
  assert.equal(reply.type, "answer")
  assert.equal(reply.text.length, 4_000)
  assert.equal(reply.text, answer.slice(0, 4_000))
})

test("a streaming request has a one-hour deadline", async t => {
  const deadline = new AbortController()
  const durations = []
  t.mock.method(AbortSignal, "timeout", ms => {
    durations.push(ms)
    return durations.length === 1 ? new AbortController().signal : deadline.signal
  })
  const handle = createChannelHandler(secret, async (_, { onAccepted, signal }) => {
    onAccepted()
    await new Promise(resolve => signal.addEventListener("abort", resolve, { once: true }))
  })
  const response = await handle(request())
  try {
    assert.deepEqual(durations, [5_000, 3_600_000])
  } finally {
    deadline.abort()
  }
  assert.deepEqual(await frames(response), [
    { type: "accepted" }, { type: "answer", text: "Open Unbound to continue or see the answer." },
  ])
})

function leaveSocket(path) {
  const result = spawnSync(process.execPath, ["-e",
    "require('node:net').createServer().listen(process.argv[1], () => process.exit(0))", path],
  { encoding: "utf8" })
  assert.equal(result.status, 0, result.stderr)
}

async function setupFixture(t) {
  const root = await mkdtemp(join(await realpath(tmpdir()), "phone-channel."))
  const cleanups = []
  t.after(async () => {
    for (const cleanup of cleanups.reverse()) await cleanup()
    await rm(root, { recursive: true, force: true })
  })
  const socketDir = join(root, "run")
  await mkdir(socketDir, { mode: 0o700 })
  await chmod(socketDir, 0o2750)
  const socketPath = join(socketDir, "bridge.sock")
  const settings = { socketPath, bridgeSecret: secret }
  const configFile = join(root, "channel.json")
  await writeFile(configFile, JSON.stringify(settings), { mode: 0o600 })
  const ctx = {
    options: { directory, sessionID, configFile },
    location: { directory },
    event: { async *subscribe() {} },
  }
  const servers = []
  const bun = { serve(options) {
    // A real socket inode lets the fixture exercise file identity and permissions.
    leaveSocket(options.unix)
    const server = { options, stops: 0, async stop() {
      this.stops++
      await unlink(options.unix)
    } }
    servers.push(server)
    return server
  } }
  async function start(context = ctx) {
    const cleanup = await channelSetup(context, bun)
    cleanups.push(cleanup)
    return cleanup
  }
  return { ctx, configFile, root, socketDir, socketPath, settings, servers, bun, start }
}

test("requires the exact native location before reading config or listening", async t => {
  const { ctx, configFile, servers, bun } = await setupFixture(t)
  assert.equal(plugin.setup, channelSetup)
  const configured = { options: { directory, sessionID, configFile: configFile + ".missing" } }
  for (const location of [undefined, { directory: directory + "/" }, { directory, workspaceID: "workspace" }]) {
    assert.equal(await channelSetup({ ...configured, location }, bun), undefined)
  }
  assert.equal(await channelSetup({ ...ctx, options: { configFile } }, bun), undefined)
  await assert.rejects(channelSetup({ ...ctx, options: { directory, configFile, sessionID: "../ses_other" } }, bun),
    /Select a native phone conversation/)
  assert.deepEqual(servers, [])
})

test("rejects malformed config, symlinks, and provider or obsolete TCP fields", async t => {
  const { ctx, configFile, root, socketPath, settings, servers, bun } = await setupFixture(t)
  const link = join(root, "linked")
  await symlink(configFile, link)
  const refused = /Phone channel configuration could not be loaded/
  await assert.rejects(channelSetup({ ...ctx, options: { ...ctx.options, configFile: link } }, bun), refused)
  for (const mode of [0o400, 0o644]) {
    await chmod(configFile, mode)
    await assert.rejects(channelSetup(ctx, bun), refused)
  }
  await chmod(configFile, 0o600)
  for (const invalid of [
    { ...settings, socketPath: "relative.sock" },
    { ...settings, socketPath: `${socketPath}\u0000` },
    { ...settings, socketPath: `${socketPath}/` },
    { ...settings, bridgeSecret: "not enough entropy" }, { ...settings, port: 30201 },
    { ...settings, openCodeOrigin: "http://127.0.0.1:30200" },
    { ...settings, twilioKeySecret: "fixture-never-loaded" },
    { ...settings, voiceSettingsFile: "/fixture/provider-settings" },
    { ...settings, openCodePassword: "fixture-never-loaded" },
  ]) {
    await writeFile(configFile, JSON.stringify(invalid))
    await assert.rejects(channelSetup(ctx, bun), refused)
  }
  assert.deepEqual(servers, [])
})

test("requires the socket directory to be owner-controlled, setgid and free of symlink components", async t => {
  const { ctx, configFile, settings, root, socketDir, servers, bun } = await setupFixture(t)
  for (const mode of [0o2755, 0o2770, 0o0750, 0o2700]) {
    await chmod(socketDir, mode)
    await assert.rejects(channelSetup(ctx, bun), /socket directory/)
  }
  await chmod(socketDir, 0o2750)
  const alias = join(root, "alias")
  await symlink(socketDir, alias)
  await writeFile(configFile, JSON.stringify({ ...settings, socketPath: join(alias, "bridge.sock") }))
  await assert.rejects(channelSetup(ctx, bun), /socket directory/)
  await writeFile(configFile, JSON.stringify(settings))
  await chmod(root, 0o0770)
  await assert.rejects(channelSetup(ctx, bun), /socket directory/)
  assert.deepEqual(servers, [])
})

test("never starts over an existing file, symlink, or unowned stale socket path", async t => {
  const { ctx, socketPath, servers, bun } = await setupFixture(t)
  await writeFile(socketPath, "do not touch")
  await assert.rejects(channelSetup(ctx, bun), /socket path already exists/)
  assert.equal(await readFile(socketPath, "utf8"), "do not touch")
  await unlink(socketPath)
  await symlink(`${socketPath}.missing`, socketPath)
  await assert.rejects(channelSetup(ctx, bun), /socket path already exists/)
  assert.ok((await lstat(socketPath)).isSymbolicLink())
  await unlink(socketPath)
  leaveSocket(socketPath)
  const stale = await lstat(socketPath)
  await assert.rejects(channelSetup(ctx, bun), /socket path already exists/)
  assert.equal((await lstat(socketPath)).ino, stale.ino)
  assert.deepEqual(servers, [])
})

test("publishes a group-accessible socket without enabling TCP and cleans its own inode on reload", async t => {
  const { ctx, socketPath, servers, bun, start } = await setupFixture(t)
  const first = await start()
  const options = servers[0].options
  const published = await lstat(socketPath)
  assert.ok(published.isSocket())
  assert.equal(published.mode & 0o777, 0o660)
  assert.equal(published.uid, process.getuid())
  assert.equal((await lstat(options.unix)).ino, published.ino)
  assert.equal(options.hostname, undefined)
  assert.equal(options.port, undefined)
  assert.equal(options.maxRequestBodySize, 8192)
  assert.equal(options.websocket, undefined)
  assert.deepEqual(Object.keys(options.routes), ["/ask"])
  assert.equal(options.fetch().status, 404)
  assert.equal((await options.routes["/ask"](request(undefined, { method: "GET" }))).status, 405)

  const different = { ...ctx, options: { ...ctx.options, sessionID: "ses_other" } }
  await assert.rejects(channelSetup(different, bun), /socket path is already assigned/)
  let closing, finish
  const stopped = new Promise(resolve => { closing = resolve })
  const stop = servers[0].stop.bind(servers[0])
  servers[0].stop = async () => {
    await new Promise(resolve => { finish = resolve; closing() })
    await stop()
  }
  const next = start()
  await stopped
  assert.equal(servers.length, 1)
  finish()
  const second = await next
  assert.equal(servers.length, 2)
  assert.equal((await options.routes["/ask"](request(), { timeout() {} })).status, 503)
  await first()
  assert.equal(servers[1].stops, 0)
  await Promise.all([second(), second()])
  assert.equal(servers[1].stops, 1)
  await assert.rejects(lstat(socketPath), { code: "ENOENT" })
})

test("does not delete a different inode that replaced the listening path", async t => {
  const { socketPath, servers, start } = await setupFixture(t)
  const finish = await start()
  await unlink(socketPath)
  await writeFile(socketPath, "replacement")
  await finish()
  assert.equal(await readFile(socketPath, "utf8"), "replacement")
  assert.equal(servers[0].stops, 1)
})

test("does not overwrite a path occupied during startup", async t => {
  const { ctx, socketPath, servers, bun } = await setupFixture(t)
  const racingBun = { serve(options) {
    writeFileSync(socketPath, "racing replacement", { flag: "wx" })
    return bun.serve(options)
  } }
  await assert.rejects(channelSetup(ctx, racingBun), /could not open its authenticated Unix socket/)
  assert.equal(await readFile(socketPath, "utf8"), "racing replacement")
  assert.equal(servers[0].stops, 1)
})

test("moving the configured socket closes its old path as well", async t => {
  const { configFile, settings, socketPath, servers, start } = await setupFixture(t)
  const original = await start()
  const replacement = `${socketPath}.new`
  await writeFile(configFile, JSON.stringify({ ...settings, socketPath: replacement }))
  await start()
  await assert.rejects(lstat(socketPath), { code: "ENOENT" })
  assert.ok((await lstat(replacement)).isSocket())
  assert.deepEqual(servers.map(server => server.stops), [1, 0])
  await original()
  assert.equal(servers[1].stops, 0)
})

test("valid asks check only the configured native target without loopback HTTP", async t => {
  const { ctx, servers, start } = await setupFixture(t)
  const checked = []
  ctx.session = {
    async get({ sessionID: id }) {
      checked.push(id)
      return { id, location: { directory: "/other/location" } }
    },
    async prompt() { assert.fail("a prompt must not be sent to an unavailable target") },
  }
  const fetch = t.mock.method(globalThis, "fetch", () => assert.fail("provider or loopback HTTP is not available"))
  await start()
  const handler = servers[0].options.routes["/ask"]
  const timeouts = []
  const fakeSocket = { timeout(_, seconds) { timeouts.push(seconds) } }
  assert.equal((await handler(request('{"text":"try","sessionID":"ses_other"}'), fakeSocket)).status, 400)
  assert.deepEqual(timeouts, [])
  assert.deepEqual(await frames(await handler(request(), fakeSocket)), [{ type: "unavailable" }])
  assert.deepEqual(timeouts, [0], "only validated streaming requests override Bun's short idle timeout")
  assert.equal(servers[0].options.idleTimeout, 5, "body and unauthenticated requests retain the short timeout")
  assert.deepEqual(checked, [sessionID])
  assert.equal(fetch.mock.callCount(), 0)
})
