import assert from "node:assert/strict"
import { createHmac, randomUUID } from "node:crypto"
import { EventEmitter, once } from "node:events"
import { chmod, mkdir, mkdtemp, readFile, rm, symlink } from "node:fs/promises"
import { createConnection, createServer } from "node:net"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { test } from "node:test"
import { callReservations, channelAsk, realtimeMint, startGateway, validatePhoneConfig } from "./gateway.mjs"
import { createVoiceBudget } from "./budget.mjs"
import { voiceSession } from "./voice.mjs"

const streamType = { "content-type": "application/x-ndjson" }
const encode = text => new TextEncoder().encode(text)

async function socketFixture(t) {
  const dir = await mkdtemp(join(tmpdir(), "phone-bridge-test-"))
  const bridgeSocket = join(dir, "bridge.sock")
  const local = createServer()
  local.listen(bridgeSocket)
  await once(local, "listening")
  await chmod(bridgeSocket, 0o660)
  t.after(async () => {
    await new Promise(resolve => local.close(resolve))
    await rm(dir, { recursive: true })
  })
  return { dir, bridgeSocket, openCodeUid: process.getuid() }
}

test("only the scoped bridge credential is sent to OpenCode for a phone question", async (t) => {
  const local = await socketFixture(t)
  const bridgeSecret = randomUUID(), providerKey = randomUUID()
  const ask = channelAsk({ ...local, bridgeSecret, openaiKey: providerKey }, async (url, request) => {
    assert.equal(url, "http://localhost/ask")
    assert.equal(request.unix, local.bridgeSocket)
    assert.equal(request.redirect, "error")
    assert.equal(request.headers.authorization, `Bearer ${bridgeSecret}`)
    assert.deepEqual(JSON.parse(request.body), { text: "Fixture question" })
    assert.ok(!JSON.stringify(request).includes(providerKey))
    return new Response('{"type":"accepted"}\n{"type":"answer","text":"Native answer"}\n', { headers: streamType })
  })
  assert.equal(await ask("Fixture question"), "Native answer")
})

test("a native receipt is delivered before the delayed answer, even across stream chunks", async (t) => {
  const config = await socketFixture(t)
  let stream
  const events = new EventEmitter()
  const received = once(events, "accepted", { signal: AbortSignal.timeout(150) })
  const body = new ReadableStream({ start(controller) { stream = controller } })
  const ask = channelAsk(config, async () => new Response(body, { headers: streamType }))
  const answer = ask("fixture", { onAccepted: () => events.emit("accepted") })
  stream.enqueue(encode('{"type":"accep'))
  stream.enqueue(encode('ted"}\n'))
  const keepAlive = setTimeout(() => {}, 200)
  try { await received } finally {
    clearTimeout(keepAlive)
    stream.enqueue(encode('{"type":"answer","text":"Un café"}\n'))
    stream.close()
    void answer.catch(() => {})
  }
  assert.equal(await answer, "Un café")
})

test("missing, duplicate and oversized bridge frames fail without inventing admission", async (t) => {
  const config = await socketFixture(t)
  for (const [body, count] of [
    ['{"type":"answer","text":"Not admitted"}\n', 0],
    ['{"type":"unavailable"}\n', 0],
    ['{"type":"accepted"}\n{"type":"accepted"}\n', 1],
    ['{"type":"accepted"}\n', 1],
    ["x".repeat(65_537), 0],
  ]) {
    let actuallyAccepted = 0
    const ask = channelAsk(config, async () => new Response(body, { headers: streamType }))
    await assert.rejects(ask("fixture", { onAccepted: () => { actuallyAccepted++ } }), /^Error: Conversation unavailable/)
    assert.equal(actuallyAccepted, count)
  }
})

test("a missing, symlinked or writable peer is never sent a question or bearer", async (t) => {
  const config = await socketFixture(t)
  const replaced = join(config.dir, "alias.sock")
  await symlink(config.bridgeSocket, replaced)
  const unavailable = () => assert.fail("request must not leave through an unsafe peer")
  for (const socket of [join(config.dir, "missing.sock"), replaced]) {
    await assert.rejects(channelAsk({ ...config, bridgeSocket: socket }, unavailable)("fixture"), /Conversation unavailable/)
  }
  await chmod(config.bridgeSocket, 0o666)
  await assert.rejects(channelAsk(config, unavailable)("fixture"), /Conversation unavailable/)
})

test("a writable ancestor invalidates an otherwise private socket", async (t) => {
  const config = await socketFixture(t)
  const child = join(config.dir, "private")
  await mkdir(child, { mode: 0o700 })
  const path = join(child, "bridge.sock")
  const local = createServer()
  local.listen(path)
  await once(local, "listening")
  try {
    await chmod(path, 0o660)
    await chmod(config.dir, 0o777)
    const ask = channelAsk({ ...config, bridgeSocket: path }, () => assert.fail("unsafe ancestor"))
    await assert.rejects(ask("fixture"), /Conversation unavailable/)
  } finally {
    await chmod(config.dir, 0o700)
    await new Promise(resolve => local.close(resolve))
  }
})

test("Realtime mint uses the pinned official host and sends no PIN, numbers, or bridge secret", async () => {
  const openaiKey = randomUUID(), ephemeral = randomUUID(), bridgeSecret = randomUUID()
  let count = 0
  const mint = realtimeMint({ openaiKey, bridgeSecret, voiceSettings: { voice: "cedar" } }, async (url, request) => {
    count++
    assert.equal(url, "https://api.openai.com/v1/realtime/client_secrets")
    assert.equal(request.redirect, "error")
    assert.equal(request.headers.authorization, `Bearer ${openaiKey}`)
    assert.ok(!JSON.stringify(request).includes(bridgeSecret))
    const data = JSON.parse(request.body)
    assert.equal(data.session.model, "gpt-realtime-2.1")
    assert.equal(data.session.audio.input.format.type, "audio/pcmu")
    assert.equal(data.session.audio.output.voice, "cedar")
    return Response.json({ value: ephemeral })
  })
  assert.deepEqual(await mint(), { url: "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1", token: ephemeral })
  assert.equal(count, 1)
})

test("voice and channel outages do not retry or expose service response bodies", async (t) => {
  const local = await socketFixture(t)
  let count = 0
  const unavailable = () => { count++; return Promise.resolve(new Response("sensitive upstream data", { status: 503 })) }
  await assert.rejects(realtimeMint({ openaiKey: randomUUID() }, unavailable)(), /^Error: Voice unavailable/)
  await assert.rejects(channelAsk({ ...local, bridgeSecret: randomUUID() }, unavailable)("question"), /^Error: Conversation unavailable/)
  assert.equal(count, 2)
})

test("operator config rejects misplaced owner or provider fields and does not echo their values", () => {
  const config = { bridgeSocket: "/run/fixture/ask.sock", openCodeUid: 15_287, publicOrigin: "https://phone.example.test",
    accountSid: "AC" + "0".repeat(32), to: "+12025550120", callMinutes: 20, dailyMinutes: 60,
    voiceSettings: { voice: "cedar" } }
  assert.doesNotThrow(() => validatePhoneConfig(config, 15_288))
  for (const fields of [
    { from: "dummy-mobile" }, { pin: "dummy-pin" }, { openaiKey: "dummy-key" }, { bridgeSecret: "dummy-secret" },
    { voiceSettings: { apiKey: "dummy-key" } },
  ]) {
    assert.throws(() => validatePhoneConfig({ ...config, ...fields }, 15_288),
      { message: "Incomplete isolated transport configuration." })
  }
})

test("each admitted call is settled once, when its stream ends or its unused grant lapses", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: 1_000_000 })
  const settled = [], grants = [1200, 1200, 14, 0]
  const calls = callReservations({ tryReserve: async () => grants.shift(), settle: async (...args) => settled.push(args) })
  assert.equal(await calls.admit("started"), 1200)
  calls.begin("started")
  t.mock.timers.tick(60_000)
  assert.deepEqual(settled, [], "a running call keeps its reservation")
  assert.equal(await calls.admit("unanswered"), 1200)
  t.mock.timers.tick(30_000)
  assert.deepEqual(settled, [], "the grant could still be used")
  t.mock.timers.tick(1_000)
  assert.deepEqual(settled, [[1200, 1_060_000]])
  calls.end("started")
  for (const id of ["started", "unanswered", undefined]) calls.end(id)
  assert.deepEqual(settled, [[1200, 1_060_000], [1200, 1_000_000]])
  assert.equal(await calls.admit("too-short"), 0)
  assert.equal(await calls.admit("exhausted"), 0)
  t.mock.timers.tick(60_000)
  assert.equal(settled.length, 2)
})


test("reservations pass the server's PIN decision to the durable budget", async () => {
  const decisions = []
  const calls = callReservations({ tryReserve: async (options) => { decisions.push(options); return 120 },
    settle: async () => {} })
  assert.equal(await calls.admit("unverified"), 120)
  assert.equal(await calls.admit("verified", true), 120)
  await calls.end("unverified")
  await calls.end("verified")
  assert.deepEqual(decisions, [{ skipPin: false }, { skipPin: true }])
})

test("a native timeout is relayed as a content-free timeout rather than a generic error", async (t) => {
  const config = await socketFixture(t)
  const ask = channelAsk(config, async () => { throw new DOMException("private upstream text", "TimeoutError") })
  await assert.rejects(ask("fixture"), { name: "TimeoutError", message: "Conversation timed out." })
})

test("Bun: a trusted call bypasses PIN lock on the Unix gateway and settles on disconnect", {
  skip: typeof globalThis.Bun === "undefined", timeout: 5_000,
}, async () => {
  const root = await mkdtemp(join(tmpdir(), "phone-bun-"))
  const config = {
    gatewaySocket: join(root, "voice.sock"), publicOrigin: "https://phone.example.test",
    accountSid: "AC" + randomUUID().replaceAll("-", ""), from: "+12025550115", to: "+12025550116",
    pin: "739482", signingSecret: randomUUID(),
  }
  const durable = createVoiceBudget({ directory: root, callMinutes: 2, dailyMinutes: 2 })
  const ending = new EventEmitter(), logs = [], sockets = new Set()
  const portRelay = createServer(inbound => {
    const outbound = createConnection(config.gatewaySocket)
    for (const [socket, peer] of [[inbound, outbound], [outbound, inbound]]) {
      sockets.add(socket)
      socket.on("error", () => peer.destroy())
      socket.on("close", () => { sockets.delete(socket); peer.destroy() })
    }
    inbound.pipe(outbound).pipe(inbound)
  })
  let server, phone, mintCount = 0, pinChecks = 0, settlements = 0
  const signature = (url, params = {}) => createHmac("sha1", config.signingSecret)
    .update(url + Object.keys(params).sort().map(key => key + params[key]).join("")).digest("base64")
  const streamUrl = "wss://phone.example.test/media"
  const streamSid = "MZfixture"
  async function webhook(fields = {}) {
    const params = {
      AccountSid: config.accountSid, CallSid: "CA" + randomUUID().replaceAll("-", ""),
      From: config.from, To: config.to, ...fields,
    }
    const reply = await fetch("http://localhost/call", {
      unix: config.gatewaySocket, method: "POST", body: new URLSearchParams(params),
      headers: { "x-twilio-signature": signature(config.publicOrigin + "/call", params) },
    })
    assert.equal(reply.status, 200)
    return { xml: await reply.text(), callSid: params.CallSid }
  }
  try {
    for (let n = 0; n < 3; n++) await durable.checkPin(false)
    server = startGateway(config, {
      budget: {
        tryReserve: durable.tryReserve,
        checkPin(...args) { pinChecks++; return durable.checkPin(...args) },
        async settle(...args) {
          settlements++
          ending.emit("settled", await durable.settle(...args))
        },
      },
      logger: record => logs.push(record),
      ask: () => assert.fail("gateway unexpectedly requested chat work"),
      mint: async () => { mintCount++; return { url: "wss://model.example.test", token: "fixture-token" } },
      openSocket() {
        const model = new EventTarget()
        Object.assign(model, {
          readyState: 1, close() {},
          send(raw) {
            const frame = JSON.parse(raw)
            if (frame.type === "response.create") ending.emit("greeting", frame.response.instructions)
          },
        })
        setImmediate(() => model.dispatchEvent(new MessageEvent("message", { data: JSON.stringify({
          type: "session.created", session: voiceSession(),
        }) })))
        return model
      },
    })
    assert.match((await webhook({ StirVerstat: "TN-Validation-Passed-B" })).xml, /<Reject/)
    const { xml, callSid } = await webhook({ StirVerstat: "TN-Validation-Passed-A" })
    const grant = xml.match(/name="grant" value="([^"]+)"/)?.[1]
    assert.ok(grant)
    assert.doesNotMatch(xml, /<Say>/)
    assert.match((await webhook({ StirVerstat: "TN-Validation-Passed-A" })).xml, /<Reject/)

    const listening = once(portRelay, "listening")
    portRelay.listen(0, "127.0.0.1")
    await listening
    phone = new WebSocket("ws://127.0.0.1:" + portRelay.address().port + "/media", {
      headers: { "x-twilio-signature": signature(streamUrl) },
    })
    const signal = AbortSignal.timeout(3_000)
    await once(phone, "open", { signal })
    const greeting = once(ending, "greeting", { signal })
    phone.send(JSON.stringify({ event: "start", streamSid, start: {
      streamSid, accountSid: config.accountSid, callSid, customParameters: { grant },
      mediaFormat: { encoding: "audio/x-mulaw", sampleRate: 8000, channels: 1 },
    } }))
    assert.match((await greeting)[0], /talking to Everything/)
    phone.send(JSON.stringify({ event: "dtmf", streamSid, dtmf: { track: "inbound_track", digit: "0" } }))
    const settled = once(ending, "settled", { signal })
    phone.close()
    assert.deepEqual(await settled, [true])
    const state = JSON.parse(await readFile(join(root, ".voice-budget", "state.json"), "utf8"))
    assert.equal(state.usedSeconds, 60)
    assert.ok(state.lockedUntil > Date.now())
    assert.deepEqual([mintCount, pinChecks, settlements], [1, 0, 1])

    const accepted = logs.find(({ event }) => event === "call-accepted")
    const correlated = logs.filter(({ callId }) => callId === accepted.callId)
    assert.deepEqual(correlated.map(({ event }) => event), ["call-accepted", "stream-started", "pin", "realtime-ready", "close"])
    assert.equal(correlated[2].outcome, "skipped")
    assert.equal(correlated.at(-1).reason, "stream-closed")
    for (const value of [callSid, grant, config.from, config.to, config.pin, config.signingSecret, "fixture-token"]) {
      assert.ok(!JSON.stringify(logs).includes(value))
    }
  } finally {
    phone?.close()
    for (const socket of sockets) socket.destroy()
    if (portRelay.listening) await new Promise(resolve => portRelay.close(resolve))
    await server?.stop(true)
    await rm(root, { recursive: true })
  }
})