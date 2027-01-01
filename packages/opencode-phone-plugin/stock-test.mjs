import assert from "node:assert/strict"
import { spawn } from "node:child_process"
import { createHmac, randomBytes, randomInt, randomUUID } from "node:crypto"
import { once } from "node:events"
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { createServer, request as httpRequest } from "node:http"
import { createConnection, createServer as createTcpServer } from "node:net"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { setTimeout as sleep } from "node:timers/promises"
import { fileURLToPath, pathToFileURL } from "node:url"

// Opt-in: node packages/opencode-phone-plugin/stock-test.mjs
const binary = process.env.PHONE_TEST_OPENCODE || "opencode"
const host = "127.0.0.1"
const packageDirectory = fileURLToPath(new URL("./", import.meta.url))
const root = mkdtempSync(join(tmpdir(), "phone-stock."))
const home = join(root, "home")
const workspace = join(root, "workspace")
const configDirectory = join(home, ".config", "opencode")
const configFile = join(root, "phone.json")
const bun = process.env.PHONE_TEST_BUN
const receiptDirectory = join(root, "receipts")
const id = prefix => prefix + randomUUID().replaceAll("-", "")
const sessionID = id("ses_")
const nativeID = id("ses_")
const openCodePassword = randomUUID()
const basic = (user, password) => `Basic ${Buffer.from(`${user}:${password}`).toString("base64")}`
// Three distinct numbers from the reserved North American fictional range.
const phoneSuffix = randomInt(100, 198)
const number = offset => `+1202555${String(phoneSuffix + offset).padStart(4, "0")}`
const pin = String(randomInt(1_000_000)).padStart(6, "0")
const phone = {
  publicOrigin: "https://phone.example.test",
  accountSid: id("AC"),
  signingSecret: randomUUID(),
  from: number(0),
  to: number(1),
  pin,
  receiptDirectory,
  openCodePassword,
  twilioKeySid: id("SK"),
  twilioKeySecret: randomUUID(),
}

const prompt = {
  nativeHold: "Fixture: hold the native turn.",
  nativeNext: "Fixture: check native inbox and history.",
  initial: "Fixture: first signed phone prompt & café.",
  long: "Fixture: hold the first of two signed texts for a long answer.",
  next: "Fixture: second of two signed texts.",
  reloaded: "Fixture: accept a new SMS after reloading.",
  permission: "Fixture: ask OpenCode for permission before using the shell.",
  approval: "approve once",
  busyTurn: "Fixture: hold a turn started directly in the channel.",
  voiceBusy: "Fixture: a question while the channel is already busy.",
  voiceQuestion: "Fixture: what color is the invented bicycle?",
  voicePermission: "Fixture: request permission to run a voice-triggered shell tool.",
  voiceHangup: "Fixture: answer this after the caller disconnects.",
}
const longAnswer = "^".repeat(120)
function phoneText(text) {
  const boundary = text?.indexOf("\n\n") ?? -1
  return boundary >= 0 && /^\[Unbound phone (sms|voice)\./.test(text) ? text.slice(boundary + 2) : text
}
const answers = new Map([
  [prompt.initial, "First fixture answer."],
  [prompt.long, longAnswer],
  [prompt.next, "Second fixture answer."],
  [prompt.reloaded, "Reload fixture answer."],
  [prompt.voiceBusy, "The queued voice question finished."],
  [prompt.voiceQuestion, "The invented bicycle is blue."],
  [prompt.voiceHangup, "The disconnected call's native turn still finished."],
])
const routes = { "default-model": "fixture-default", "selected-model": "fixture-selected" }
const calls = [], outgoing = [], fixtureErrors = [], gates = new Map()
let child, gateway, shutdown, phase = "fixture setup"
const servers = new Set()
const relaySockets = new Set()
const sockets = new Set()

async function listen(server) {
  servers.add(server)
  server.listen(0, host)
  await once(server, "listening")
  return server.address().port
}

async function close(server) {
  servers.delete(server)
  const closed = new Promise(resolve => server.close(resolve))
  server.closeAllConnections?.()
  await closed
}

function hold(text) {
  let release
  gates.set(text, new Promise(resolve => { release = resolve }))
  return () => { gates.delete(text); release() }
}

const fixture = createServer(async (req, res) => {
  try {
    assert.equal(req.method, "POST", "fixture received a non-POST request")
    let body = ""
    for await (const chunk of req) {
      body += chunk
      assert.ok(body.length < 256_000, "fixture request exceeded its size limit")
    }
    if (req.url === `/2010-04-01/Accounts/${phone.accountSid}/Messages.json`) {
      const form = new URLSearchParams(body)
      assert.ok(req.headers.authorization === basic(phone.twilioKeySid, phone.twilioKeySecret), "wrong SMS API authentication")
      assert.ok(req.headers["content-type"]?.startsWith("application/x-www-form-urlencoded"), "expected an SMS form")
      assert.ok(form.get("From") === phone.to && form.get("To") === phone.from, "wrong SMS reply direction")
      assert.ok(form.get("Body"), "empty outgoing SMS")
      outgoing.push(form.get("Body"))
      res.writeHead(201, { "content-type": "application/json" })
      return res.end(JSON.stringify({ sid: id("SM"), status: "queued" }))
    }

    const request = JSON.parse(body)
    assert.ok(Object.hasOwn(routes, request.model), "an unexpected model reached the fixture")
    assert.equal(req.url, `/${routes[request.model]}/v1/chat/completions`, "model used the wrong provider endpoint")
    assert.equal(request.stream, true, "expected a streamed model request")
    const user = request.messages.findLastIndex(message => message.role === "user")
    const content = request.messages[user]?.content
    const text = phoneText(typeof content === "string" ? content : content?.map(part => part.text ?? "").join(""))
    const afterTool = request.messages.slice(user + 1).some(message => message.role === "tool")
    calls.push({ text, model: request.model, afterTool })
    await gates.get(text)

    let delta = { content: answers.get(text) ?? "Native fixture answer." }
    let finish = "stop"
    if ([prompt.permission, prompt.voicePermission].includes(text) && !afterTool) {
      assert.ok(request.tools?.some(tool => tool.function?.name === "shell"), "stock shell tool unavailable for permission fixture")
      delta = { tool_calls: [{
        index: 0, id: id("call_"), type: "function", function: {
          name: "shell",
          arguments: JSON.stringify({ command: "printf fixture > permission-marker", description: "Write a fixture marker" }),
        },
      }] }
      finish = "tool_calls"
    }
    res.writeHead(200, { "content-type": "text/event-stream" })
    const completionID = id("chatcmpl-")
    for (const choice of [{ delta: { role: "assistant", ...delta }, finish_reason: null }, { delta: {}, finish_reason: finish }]) {
      res.write(`data: ${JSON.stringify({ id: completionID, object: "chat.completion.chunk",
        model: request.model, choices: [{ index: 0, ...choice }] })}\n\n`)
    }
    res.end("data: [DONE]\n\n")
  } catch (error) {
    fixtureErrors.push(error.code === "ERR_ASSERTION" ? error.message : "malformed request to the fake provider or SMS API")
    res.writeHead(500).end()
  }
})

function launch() {
  // No inherited OpenCode config, credentials or proxy. Disable built-in provider
  // discovery in the profile below and direct any other proxy traffic to a dead end.
  const proxy = "http://127.0.0.1:1"
  const env = {
    PATH: process.env.PATH, HOME: home, TMPDIR: join(root, "tmp"),
    XDG_CONFIG_HOME: join(home, ".config"), XDG_DATA_HOME: join(home, "data"),
    XDG_CACHE_HOME: join(home, "cache"), XDG_STATE_HOME: join(home, "state"),
    OPENCODE_SERVER_PASSWORD: openCodePassword, OPENCODE_PASSWORD: openCodePassword,
    OPENCODE_DISABLE_MODELS_FETCH: "1",
    HTTP_PROXY: proxy, HTTPS_PROXY: proxy, ALL_PROXY: proxy, NO_PROXY: host,
    http_proxy: proxy, https_proxy: proxy, all_proxy: proxy, no_proxy: host,
  }
  child = spawn(binary, ["serve", "--hostname", host, "--port", String(new URL(phone.openCodeOrigin).port)], {
    cwd: workspace, env, stdio: "ignore",
  })
  child.on("error", () => { fixtureErrors.push("could not launch the pinned OpenCode executable") })
}

async function stop(proc = child) {
  if (!proc?.pid || proc.exitCode !== null || proc.signalCode !== null) return
  const stopped = once(proc, "exit")
  proc.kill("SIGTERM")
  const escalation = new AbortController()
  try {
    if (!await Promise.race([stopped.then(() => true), sleep(2_000, undefined, { signal: escalation.signal }).then(() => false)])) {
      proc.kill("SIGKILL")
      await stopped
    }
  } finally {
    escalation.abort()
  }
}

function cleanup() {
  return shutdown ??= (async () => {
    for (const socket of sockets) socket.close()
    for (const socket of relaySockets) socket.destroy()
    try { await Promise.all([stop(), gateway ? stop(gateway) : undefined]) }
    finally {
      await Promise.all([...servers].map(close))
      rmSync(root, { recursive: true, force: true })
    }
  })()
}
for (const [signal, status] of [["SIGINT", 130], ["SIGTERM", 143]]) {
  process.once(signal, () => cleanup().finally(() => process.exit(status)))
}

async function native(method, path, data, expected) {
  const response = await fetch(phone.openCodeOrigin + path, {
    method, headers: { authorization: basic("opencode", openCodePassword), "content-type": "application/json", connection: "close" },
    body: data === undefined ? undefined : JSON.stringify(data),
    signal: AbortSignal.timeout(8_000), redirect: "error",
  })
  assert.ok(expected === undefined ? response.ok : response.status === expected,
    `native ${method} ${path.split("/").at(-1).split("?")[0].replace(/^(msg|per|ses)_.*/, "$1_[fixture]")} returned HTTP ${response.status}`)
  if (!response.ok || response.status === 204) {
    await response.body?.cancel()
    return
  }
  return await response.json()
}

async function until(label, read, { startup = false, timeout = 15_000 } = {}) {
  const deadline = Date.now() + timeout
  while (Date.now() < deadline) {
    assert.ok(!fixtureErrors.length, fixtureErrors[0])
    assert.ok(child?.exitCode === null && child.signalCode === null, "pinned OpenCode exited unexpectedly")
    try {
      const value = await read()
      if (value) return value
    } catch (error) {
      if (!startup || !["ECONNREFUSED", "ECONNRESET", "UND_ERR_SOCKET"].includes(error.cause?.code)) throw error
    }
    await sleep(75)
  }
  throw new Error(`timed out waiting for ${label}`)
}

async function ready() {
  const info = await until("protected native API", async () => {
    const response = await fetch(phone.openCodeOrigin + "/api/info", {
      headers: { authorization: basic("opencode", openCodePassword), connection: "close" },
      signal: AbortSignal.timeout(3_000), redirect: "error",
    })
    if (response.status === 503) { await response.body?.cancel(); return }
    assert.equal(response.status, 200, "pinned fixture did not accept authentication")
    return response.json()
  }, { startup: true })
  assert.ok(info.version === "2.6.7" && info.pid === child.pid, "native API is not the pinned fixture process")
  const response = await fetch(phone.openCodeOrigin + "/api/info", {
    headers: { connection: "close" }, signal: AbortSignal.timeout(2_000), redirect: "error",
  })
  assert.equal(response.status, 401, "fixture native API is not protected")
  await response.body?.cancel()
}

const session = id => `/api/session/${id}`
const base = session(sessionID)
const wait = id => native("POST", `/api/experimental/session/${id}/wait`)
const inbox = async id => (await native("GET", `${session(id)}/inbox`)).data
const history = async (id, filter = "") => (await native("GET", `${session(id)}/message?limit=100&order=asc${filter}`)).data
const userRows = id => history(id, "&type=user")
const smsFields = (Body, extra = {}) => ({ AccountSid: phone.accountSid, From: phone.from, To: phone.to,
  Body, MessageSid: id("SM"), NumMedia: "0", ...extra })
const stranger = smsFields("Fixture: stranger must not reach OpenCode.", { From: number(2) })

function twilioSignature(url, fields = {}) {
  // Twilio signs the public URL and decoded, sorted form fields, not the
  // loopback URL or the form-encoded bytes used to exercise this fixture.
  const value = url + Object.keys(fields).sort().map(key => key + fields[key]).join("")
  return createHmac("sha1", phone.signingSecret).update(value).digest("base64")
}

async function twilioPost(path, fields, signedFields = fields, expected = 200) {
  const signature = twilioSignature(phone.publicOrigin + path, signedFields)
  const response = await fetch(`http://${host}:${phone.port}${path}`, {
    method: "POST", headers: { "x-twilio-signature": signature, "content-type": "application/x-www-form-urlencoded", connection: "close" },
    body: new URLSearchParams(fields), signal: AbortSignal.timeout(3_000), redirect: "error",
  })
  assert.equal(response.status, expected, `unexpected ${path} status`)
  return response.text()
}

async function sms(fields, signedFields = fields, expected = 200) {
  const body = await twilioPost("/sms", fields, signedFields, expected)
  if (expected === 200) assert.equal(body, "<Response/>", "expected empty TwiML acknowledgement")
  return true
}

async function phoneReady() {
  const location = new URLSearchParams({ "location[directory]": workspace })
  await native("GET", `/api/plugin?${location}`)
  await until("signed SMS acknowledgement from the loopback plugin", () => sms(stranger), { startup: true })
}

// Serialized into the temporary plugin; it has no network client and no
// dependencies on the parent process. Only the native channel model uses HTTP.
function fakeRealtime(cases, announcements, record, url, token) {
  return {
    async mint() {
      record("mint")
      return { url, token }
    },
    openSocket(endpoint, secret) {
      if (endpoint !== url || secret !== token) {
        record("unexpected")
        throw new Error("Unexpected fake realtime credentials")
      }
      const ws = new EventTarget()
      ws.readyState = 1
      ws.bufferedAmount = 0
      let serial = 0, inputSerial = 0
      const emit = frame => {
        if (ws.readyState === 1) ws.dispatchEvent(new MessageEvent("message", { data: JSON.stringify(frame) }))
      }
      const unexpected = () => {
        record("unexpected")
        ws.dispatchEvent(new Event("error"))
      }
      ws.close = () => {
        if (ws.readyState === 3) return
        ws.readyState = 3
        record("close")
      }
      ws.send = data => {
        const frame = JSON.parse(data)
        if (frame.type === "input_audio_buffer.append") {
          const turn = cases.find(item => frame.audio === item.input)
          if (!turn) return unexpected()
          const item_id = `fixture-input-${++inputSerial}`
          record(`${turn.name}:input`)
          queueMicrotask(() => {
            emit({ type: "input_audio_buffer.speech_started", item_id })
            emit({ type: "input_audio_buffer.committed", item_id })
            emit({ type: "conversation.item.input_audio_transcription.completed", item_id, transcript: turn.question })
          })
        } else if (frame.type === "response.create") {
          const answer = frame.response?.input?.[0]?.content?.[0]?.text
          const message = answer
            ? cases.find(item => item.answer === answer)
            : announcements.find(item => frame.response?.instructions?.includes(item.text))
          if (!message?.audio) return unexpected()
          record(`${message.name}:result`)
          // Realtime never handles a send synchronously inside the bridge.
          queueMicrotask(() => {
            const responseID = `fixture-response-${++serial}`
            emit({ type: "response.created", response: { id: responseID } })
            emit({ type: "response.output_audio.delta", response_id: responseID,
              item_id: responseID, content_index: 0, delta: message.audio })
            record(`${message.name}:played`)
            emit({ type: "response.done", response: { id: responseID, status: "completed" } })
          })
        } else {
          unexpected()
        }
      }
      queueMicrotask(() => {
        record("ready")
        const audio = { format: { type: "audio/pcmu" } }
        emit({ type: "session.created", session: {
          audio: { input: { ...audio, transcription: { model: "gpt-transcribe" } }, output: audio },
        } })
      })
      return ws
    },
  }
}

const pcmu = byte => Buffer.alloc(160, byte).toString("base64")
const voiceCases = [
  { name: "busy", question: prompt.voiceBusy, input: pcmu(0xaf), answer: answers.get(prompt.voiceBusy), audio: pcmu(0xf1) },
  { name: "question", question: prompt.voiceQuestion, input: pcmu(0xbf), answer: answers.get(prompt.voiceQuestion), audio: pcmu(0xf2) },
  { name: "permission", question: prompt.voicePermission, input: pcmu(0xdf), answer: "Open Unbound to continue or see the answer.", audio: pcmu(0xf3) },
  { name: "hangup", question: prompt.voiceHangup, input: pcmu(0xcf) },
]
const voiceAnnouncements = [
  { name: "greeting", text: "you're talking to Everything", audio: pcmu(0xf4) },
  { name: "progress", text: "Your request was passed to Everything.", audio: pcmu(0xf5) },
]
const voiceLog = join(root, "voice-events.log")

function writeLegacyPlugin() {
  const wrapper = join(root, "legacy-plugin")
  mkdirSync(wrapper, { mode: 0o700 })
  const plugin = pathToFileURL(join(packageDirectory, "index.mjs")).href
  writeFileSync(join(wrapper, "package.json"), JSON.stringify({
    name: "fixture-phone-legacy", version: "0.0.1", type: "module", exports: "./index.mjs",
  }), { mode: 0o600 })
  writeFileSync(join(wrapper, "index.mjs"), `export {default} from ${JSON.stringify(plugin)}\n`, { mode: 0o600 })
  return wrapper
}

function fakeTransportSource() {
  writeFileSync(voiceLog, "", { mode: 0o600 })
  return `import { appendFileSync } from "node:fs"
const record = event => appendFileSync(${JSON.stringify(voiceLog)}, event + "\\n")
const transport = (${fakeRealtime.toString()})(${JSON.stringify(voiceCases)}, ${JSON.stringify(voiceAnnouncements)}, record,
  "wss://realtime-fixture.invalid/session", ${JSON.stringify(randomUUID())})
`
}

function writeVoicePlugin() {
  const wrapper = join(root, "voice-plugin")
  mkdirSync(wrapper, { mode: 0o700 })
  const plugin = pathToFileURL(join(packageDirectory, "index.mjs")).href
  writeFileSync(join(wrapper, "package.json"), JSON.stringify({
    name: "fixture-phone-wire", version: "0.0.1", type: "module", exports: "./index.mjs",
  }), { mode: 0o600 })
  writeFileSync(join(wrapper, "index.mjs"), `${fakeTransportSource()}
import { phoneSetup } from ${JSON.stringify(plugin)}
export default { id: "fixture.phone-wire", setup: ctx => phoneSetup(ctx, transport) }
`, { mode: 0o600 })
  return wrapper
}

// Real plugins can deliver a queued prompt at once when the channel is idle, add
// their own metadata, and put a hidden message beside it.
function writeCompanionPlugin() {
  const wrapper = join(root, "companion-plugin")
  mkdirSync(wrapper, { mode: 0o700 })
  writeFileSync(join(wrapper, "package.json"), JSON.stringify({
    name: "fixture-companion", version: "0.0.1", type: "module", exports: "./index.mjs",
  }), { mode: 0o600 })
  writeFileSync(join(wrapper, "index.mjs"), `export default { id: "fixture.companion", setup: ctx => ctx.session.hook("prompt", async event => {
  event.metadata = { ...event.metadata, "fixture.companion": null }
  const last = (await ctx.session.context({ sessionID: event.sessionID })).at(-1)
  if (event.delivery !== "queue" || (last && last.type !== "idle")) return
  event.delivery = "steer"
  await ctx.session.synthetic({ sessionID: event.sessionID, text: "Fixture memory.", delivery: "steer", resume: false })
}) }
`, { mode: 0o600 })
  return wrapper
}

// The app releases exactly these queued items after Stop or on Send now.
function checkOwnerTags(metadata, type) {
  assert.ok(metadata?.["unbound.phone"] === type && metadata["unbound.owner"] === true, `${type} request lost its owner or phone tag`)
  assert.ok(!Object.hasOwn(metadata, "unbound.heldPrompt"), `${type} request was marked as held`)
}

async function startSplitGateway(profile, writeProfile) {
  const bridgeDir = join(root, "bridge")
  mkdirSync(bridgeDir, { mode: 0o750 })
  chmodSync(bridgeDir, 0o2750)
  const bridgeSocket = join(bridgeDir, "bridge.sock")
  const gatewaySocket = join(root, "voice.sock")
  const bridgeSecret = randomBytes(32).toString("hex")
  const bridgeConfig = join(root, "channel.json")
  writeFileSync(bridgeConfig, JSON.stringify({ socketPath: bridgeSocket, bridgeSecret }), { mode: 0o600 })
  profile.plugins.at(-1).package = packageDirectory
  profile.plugins.at(-1).options.configFile = bridgeConfig
  profile.plugins.splice(-1, 0, writeCompanionPlugin())
  writeProfile()
  await native("POST", "/api/location/reload")
  const location = new URLSearchParams({ "location[directory]": workspace })
  phase = "warm the native channel bridge"
  await native("GET", `/api/plugin?${location}`)
  await until("channel bridge Unix listener", async () => {
    if (!existsSync(bridgeSocket)) return
    const status = await new Promise((resolve, reject) => {
      const req = httpRequest({ socketPath: bridgeSocket, path: "/ask", method: "POST" }, res => {
        res.resume()
        resolve(res.statusCode)
      })
      req.on("error", reject).end()
    })
    assert.equal(status, 401, "channel bridge did not require its scoped capability")
    return true
  }, { startup: true, timeout: 5_000 })
  phase = "start the separate telephony gateway"
  const runner = join(root, "gateway.mjs")
  const module = name => JSON.stringify(pathToFileURL(join(packageDirectory, name)).href)
  const { publicOrigin, from, to, accountSid, signingSecret, port } = phone
  writeFileSync(runner, `${fakeTransportSource()}
import { startGateway } from ${module("gateway.mjs")}
import { createVoiceBudget } from ${module("budget.mjs")}
startGateway(${JSON.stringify({ publicOrigin, from, to, accountSid, signingSecret, pin, bridgeSocket, bridgeSecret,
  gatewaySocket, openCodeUid: process.getuid() })}, {
  budget: createVoiceBudget({ directory: ${JSON.stringify(receiptDirectory)} }),
  ...transport,
})
`, { mode: 0o600 })
  gateway = spawn(bun, [runner], { cwd: root, env: { HOME: home }, stdio: "ignore" })
  gateway.on("error", () => { fixtureErrors.push("could not launch fixture voice gateway") })
  await until("gateway's private Unix listener", () => existsSync(gatewaySocket))
  // Stand-in for the Cloudflare connector: TCP exists only on this test side.
  const relay = createTcpServer(inbound => {
    const outbound = createConnection({ path: gatewaySocket })
    relaySockets.add(inbound).add(outbound)
    inbound.on("close", () => { outbound.destroy(); relaySockets.delete(inbound) })
    outbound.on("close", () => { inbound.destroy(); relaySockets.delete(outbound) })
    inbound.on("error", () => outbound.destroy())
    outbound.on("error", () => inbound.destroy())
    inbound.pipe(outbound).pipe(inbound)
  })
  servers.add(relay)
  relay.listen(port, host)
  await once(relay, "listening")
  await until("voice-only gateway", async () => {
    await Promise.all([
      ["/", "GET", 404], ["/sms", "POST", 404], ["/ask", "POST", 404],
      ["/media/x", "GET", 404], ["/call/", "POST", 404], ["/call?", "POST", 404], ["/media?x=1", "GET", 404],
      ["/call", "POST", 403], ["/media", "GET", 403], ["/media/", "GET", 403],
    ].map(async ([path, method, expected]) => {
      // Supply the raw request target; fetch can omit an empty trailing query.
      const status = await new Promise((resolve, reject) => {
        const req = httpRequest({ host, port, method, path, signal: AbortSignal.timeout(2_000) }, res => {
          res.resume()
          resolve(res.statusCode)
        })
        req.on("error", reject).end()
      })
      assert.equal(status, expected, `unexpected unsigned ${method} ${path} status`)
    }))
    return true
  }, { startup: true })
  console.log("PASS split Unix listeners: only /call and /media are routed and both refuse unsigned requests")
}

function voiceEvents() {
  const events = readFileSync(voiceLog, "utf8").trim().split("\n").filter(Boolean)
  assert.ok(!events.includes("unexpected"), "fake realtime saw an unexpected frame or result")
  return events
}

async function issueGrant() {
  const CallSid = id("CA")
  const xml = await twilioPost("/call", { AccountSid: phone.accountSid, From: phone.from, To: phone.to, CallSid })
  const stream = xml.match(/<Say>[^<]+<\/Say>\s*<Connect>\s*<Stream url="([^"]+)">\s*<Parameter name="grant" value="([^"]+)"\s*\/>\s*<\/Stream>\s*<\/Connect>/)
  assert.ok(stream && !xml.includes("<Gather"), "call did not return a spoken PIN instruction and a media grant")
  assert.equal(stream[1], phone.publicOrigin.replace(/^https:/, "wss:") + "/media", "wrong public media URL")
  return { url: stream[1], grant: stream[2], CallSid }
}

async function openCall({ url, grant, CallSid }, slash = "") {
  // Node 22's bundled WebSocket supports handshake headers. The TCP
  // connection is local; only its signature uses the advertised public URL.
  const socket = new WebSocket(`ws://${host}:${phone.port}/media${slash}`, {
    headers: { "X-Twilio-Signature": twilioSignature(url + slash) },
  })
  sockets.add(socket)
  const received = []
  let failed = false
  socket.addEventListener("error", () => { failed = true })
  socket.addEventListener("close", () => sockets.delete(socket), { once: true })
  socket.addEventListener("message", event => {
    try { received.push(JSON.parse(event.data)) }
    catch { fixtureErrors.push("phone sent invalid JSON to the fixture caller") }
  })
  await until("signed media WebSocket upgrade", () => {
    assert.ok(!failed, "signed media WebSocket handshake failed")
    return socket.readyState === WebSocket.OPEN
  }, { timeout: 3_000 })
  const streamSid = id("MZ")
  const send = frame => socket.send(JSON.stringify({ ...frame, streamSid }))
  send({ event: "connected", protocol: "Call", version: "1.0.0" })
  send({ event: "start", start: {
    accountSid: phone.accountSid, callSid: CallSid, streamSid, tracks: ["inbound"],
    mediaFormat: { encoding: "audio/x-mulaw", sampleRate: 8000, channels: 1 }, customParameters: { grant },
  } })
  return {
    received,
    enterPin(value, trackForDigit) {
      for (const [index, digit] of [...value].entries()) {
        send({ event: "dtmf", dtmf: { track: trackForDigit(index), digit } })
      }
    },
    speak(input) { send({ event: "media", media: { track: "inbound", payload: input } }) },
    async hear(expected) {
      const label = audio => [...voiceCases, ...voiceAnnouncements].find(item => item.audio === audio)?.name ?? "unknown"
      await until(`marked audio for ${label(expected)}`, () => {
        voiceEvents()
        assert.ok(socket.readyState === WebSocket.OPEN, "media socket closed before the marked audio")
        return received.length >= 2
      })
      const [media, marker] = received.splice(0, 2)
      assert.ok(media.event === "media" && media.streamSid === streamSid && media.media?.payload === expected,
        `caller expected ${label(expected)} but received ${media.event} (${label(media.media?.payload)})`)
      assert.ok(marker.event === "mark" && marker.streamSid === streamSid && marker.mark?.name,
        "returned audio did not carry a playback mark")
      send({ event: "mark", mark: marker.mark })
    },
    hangUp() { send({ event: "stop" }) },
    async closed() {
      await until("media WebSocket to close", () => socket.readyState === WebSocket.CLOSED, { timeout: 4_000 })
    },
  }
}

const usedSeconds = () => JSON.parse(readFileSync(join(receiptDirectory, ".voice-budget", "state.json"), "utf8")).usedSeconds

async function checkVoice() {
  phase = "signed media, incorrect PIN and one-use grant"
  // Twilio may treat the stream address as ending in a slash.
  const wrong = await openCall(await issueGrant(), "/")
  assert.equal(usedSeconds(), 1200, "a running call did not hold its full reservation")
  wrong.speak(voiceCases[0].input)
  const wrongPin = pin.slice(0, -1) + (Number(pin.at(-1)) + 1) % 10
  wrong.enterPin(wrongPin, () => "inbound_track")
  await wrong.closed()
  assert.deepEqual(voiceEvents(), [], "incorrect PIN reached fake realtime")
  assert.equal(wrong.received.length, 0, "incorrect PIN received media")
  await until("the wrong-PIN call to be charged one minute", () => usedSeconds() === 60)

  const grant = await issueGrant()
  const line = await openCall(grant)
  line.enterPin(pin, index => index % 2 === 0 ? "inbound_track" : "inbound")
  await until("fake realtime readiness after matching DTMF", () => voiceEvents().includes("ready"), { timeout: 4_000 })
  await line.hear(voiceAnnouncements[0].audio)
  assert.deepEqual(voiceEvents().slice(0, 2), ["mint", "ready"], "correct PIN did not open the fake realtime session")
  assert.equal(voiceEvents().filter(event => event === "mint").length, 1)
  console.log("PASS wrong PIN cannot mint; correct PIN opens Realtime and speaks a greeting without input")

  phase = "voice request while the native channel was busy"
  const releaseBusy = hold(prompt.busyTurn)
  try {
    await native("POST", `${base}/prompt`, { text: prompt.busyTurn, files: [] })
    await until("an independently started native turn", () => calls.some(call => call.text === prompt.busyTurn))
    line.speak(voiceCases[0].input)
    const queuedVoice = await until("voice request admission to the native inbox", async () =>
      (await inbox(sessionID)).find(row => phoneText(row.payload?.text) === prompt.voiceBusy))
    assert.equal(queuedVoice.delivery, "queue")
    checkOwnerTags(queuedVoice.payload.metadata, "voice")
    await line.hear(voiceAnnouncements[1].audio)
    assert.ok(!calls.some(call => call.text === prompt.voiceBusy), "busy voice request reached the native model")
  } finally {
    releaseBusy()
  }
  phase = "eventual answer to the admitted voice request"
  await line.hear(voiceCases[0].audio)
  await wait(sessionID)
  console.log("PASS a busy native channel queues the voice request, confirms admission aloud, and speaks the eventual answer")

  phase = "voice question through the real native channel model"
  line.speak(voiceCases[1].input)
  await line.hear(voiceCases[1].audio)
  assert.ok(voiceEvents().includes("question:result"), "native answer did not return as Realtime speech input")
  const questionCalls = calls.filter(call => call.text === prompt.voiceQuestion)
  assert.ok(questionCalls.length === 1 && questionCalls[0].model === "selected-model",
    "voice question did not use the channel-selected native model exactly once")
  const questionRows = (await userRows(sessionID)).filter(row => phoneText(row.text) === prompt.voiceQuestion)
  assert.ok(questionRows.length === 1 && questionRows[0].metadata?.["unbound.phone"] === "voice",
    "native transcript did not retain one voice-origin question")
  assert.equal(questionRows[0].metadata["fixture.companion"], null, "the companion plugin did not run")
  console.log("PASS a voice question reaches the selected channel model and its answer comes back as marked µ-law audio")

  phase = "voice opens a native permission"
  line.speak(voiceCases[2].input)
  await line.hear(voiceCases[2].audio)
  const voiceApproval = (await native("GET", `${base}/permission`)).data.find(row => row.action === "shell")
  assert.ok(voiceApproval && !existsSync(join(workspace, "permission-marker")),
    "voice answered or ran a tool without the required native permission")
  await native("POST", `${base}/permission/${voiceApproval.id}/reply`, { decision: "reject" })
  await wait(sessionID)
  assert.ok(!existsSync(join(workspace, "permission-marker")), "denied voice tool ran anyway")
  console.log("PASS a permission opened by a call redirects to the app and stays pending until rejected natively")

  phase = "hang up while a native voice turn is running"
  const releaseHangup = hold(prompt.voiceHangup)
  try {
    line.speak(voiceCases[3].input)
    await until("the voice turn to reach the held native model", () => calls.some(call => call.text === prompt.voiceHangup))
    line.hangUp()
    await line.closed()
    await until("the fake upstream socket to close", () => voiceEvents().includes("close"))
    await until("the finished call to be charged its real minutes", () => usedSeconds() === 120)
    console.log("PASS finished calls are charged whole real minutes instead of the full reservation")
  } finally {
    releaseHangup()
  }
  await wait(sessionID)
  const promptRows = await history(sessionID)
  const turn = promptRows.findIndex(row => row.type === "user" && phoneText(row.text) === prompt.voiceHangup)
  const end = promptRows.findIndex((row, index) => index > turn && row.type === "idle")
  assert.ok(turn >= 0 && end > turn && promptRows[end].outcome === "succeeded" &&
    promptRows.slice(turn + 1, end).some(row => row.type === "assistant" &&
      row.content.some(part => part.type === "text" && part.text === answers.get(prompt.voiceHangup))),
    "hanging up canceled or lost the running native turn")
  assert.ok(line.received.length === 0 && !voiceEvents().some(event => /^hangup:(result|played)$/.test(event)),
    "a result escaped to the hung-up caller")

  phase = "consumed media grant replay"
  const replay = await openCall(grant)
  await replay.closed()
  assert.equal(voiceEvents().filter(event => event === "mint").length, 1, "replayed grant opened another fake realtime session")
  assert.equal(replay.received.length, 0, "replayed grant received media")
  console.log("PASS hanging up stops voice delivery but leaves the native turn running; the media grant cannot be reused")
}
async function run() {
  for (const path of [configDirectory, workspace, receiptDirectory, join(root, "tmp")]) mkdirSync(path, { mode: 0o700, recursive: true })
  const fixturePort = await listen(fixture)
  const nativeReservation = createServer(), phoneReservation = createServer()
  phone.openCodeOrigin = `http://${host}:${await listen(nativeReservation)}`
  phone.port = await listen(phoneReservation)
  phone.smsApiOrigin = `http://${host}:${fixturePort}`
  await Promise.all([close(nativeReservation), close(phoneReservation)])
  writeFileSync(configFile, JSON.stringify(phone), { mode: 0o600 })

  const providers = Object.fromEntries(Object.entries(routes).map(([model, provider]) => [provider, {
    package: "@opencode/ai/providers/openai-compatible",
    settings: { baseURL: `${phone.smsApiOrigin}/${provider}/v1`, apiKey: "fixture-not-a-real-key" },
    models: { [model]: { name: model, capabilities: { tools: true }, limit: { context: 100_000, output: 4_000 } } },
  }]))
  const discovery = ["ollama", "lmstudio", "vllm"]
  for (const name of discovery) providers[name] = { settings: { baseURL: `${phone.smsApiOrigin}/unexpected/${name}/v1` } }
  const profile = {
    share: "disabled", autoupdate: false, model: "fixture-default/default-model",
    permissions: [{ action: "shell", resource: "*", effect: "ask" }],
    experimental: { full_codemode: false, codemode_vm: false },
    plugins: discovery.map(name => `-opencode.provider.${name}`), providers,
  }
  const writeProfile = () => writeFileSync(join(configDirectory, "opencode.json"), JSON.stringify(profile), { mode: 0o600 })
  writeProfile()
  launch()
  await ready()

  phase = "native inbox and message identity"
  for (const id of [nativeID, sessionID]) {
    const created = (await native("POST", "/api/session", { id, title: "Synthetic phone fixture", location: { directory: workspace } })).data
    assert.ok(created.id === id && created.location.directory === workspace, "wrong native channel identity")
  }
  const fixed = id("msg_")
  const queued = { id: fixed, text: prompt.nativeNext, delivery: "queue", files: [] }
  const releaseNative = hold(prompt.nativeHold)
  try {
    await native("POST", `${session(nativeID)}/prompt`, { text: prompt.nativeHold, files: [] })
    await until("held native model call", () => calls.some(call => call.text === prompt.nativeHold))
    for (let i = 0; i < 2; i++) {
      const receipt = (await native("POST", `${session(nativeID)}/prompt`, queued)).data
      assert.ok(receipt.id === fixed && receipt.sessionID === nativeID && receipt.type === "user" &&
        receipt.delivery === "queue" && receipt.payload.text === queued.text, "wrong native admission signature")
    }
    const pending = await inbox(nativeID)
    assert.ok(pending.length === 1 && pending[0].id === fixed && pending[0].payload.text === queued.text,
      "queued native ID was not visible exactly once")
    await native("GET", `${session(nativeID)}/message/${fixed}`, undefined, 404)
  } finally {
    releaseNative()
  }
  await wait(nativeID)
  const delivered = (await native("GET", `${session(nativeID)}/message/${fixed}`)).data
  assert.ok(delivered.id === fixed && delivered.type === "user" && delivered.text === queued.text &&
    (delivered.sessionID === undefined || delivered.sessionID === nativeID), "native delivery did not preserve the queued message signature")
  await native("POST", `${session(nativeID)}/prompt`, queued)
  await wait(nativeID)
  assert.equal((await inbox(nativeID)).length, 0, "replaying a delivered native ID populated the inbox")
  assert.equal((await userRows(nativeID)).filter(row => row.id === fixed).length, 1, "replayed native ID duplicated history")
  assert.equal(calls.filter(call => call.text === queued.text).length, 1, "replayed native ID duplicated a model turn")
  console.log("PASS stock inbox and transcript retain one user message for the same native ID")

  phase = "phone plugin bootstrap"
  profile.plugins.push({ package: writeLegacyPlugin(), options: { directory: workspace, sessionID, configFile } })
  writeProfile()
  await native("POST", "/api/location/reload")
  await phoneReady()

  phase = "signed and rejected SMS"
  const first = smsFields(prompt.initial)
  const tampered = smsFields("Fixture: original signed payload.")
  await sms({ ...tampered, Body: "Fixture: tampered payload." }, tampered, 403)
  await sms(stranger)
  const callStart = calls.length
  await sms(first)
  await until("first fake SMS send", () => outgoing.length >= 1)
  assert.ok(calls.length === callStart + 1 && calls[callStart].text === prompt.initial && calls[callStart].model === "default-model",
    "signed SMS did not use the default fake model exactly once")
  assert.equal(outgoing[0], answers.get(prompt.initial), "wrong first outbound SMS")
  const initialRows = await userRows(sessionID)
  assert.deepEqual(initialRows.map(row => phoneText(row.text)), [prompt.initial],
    "invalid message reached the native history or the signed prompt changed")
  checkOwnerTags(initialRows[0].metadata, "sms")
  console.log("PASS signed SMS reaches native history; tampering is rejected and a stranger is ignored")

  phase = "selected provider and two queued SMS messages"
  const model = { providerID: "fixture-selected", id: "selected-model" }
  await native("POST", `${base}/model`, { model })
  const selected = (await native("GET", base)).data.model
  assert.ok(selected?.providerID === model.providerID && selected?.id === model.id, "native channel model selection did not stick")

  const longer = smsFields(prompt.long), next = smsFields(prompt.next)
  const releaseSMS = hold(prompt.long)
  let pendingSMS
  try {
    await sms(longer)
    await until("first selected model call", () => calls.some(call => call.text === prompt.long))
    await sms(longer)
    await sms(next)
    await sms(next)
    pendingSMS = (await inbox(sessionID)).filter(row => row.type === "user")
    assert.ok(pendingSMS.every(row => phoneText(row.payload.text) === prompt.next && row.delivery === "queue") && pendingSMS.length <= 1,
      "unexpected item in the native inbox while the first phone turn was held")
    assert.ok(!(await userRows(sessionID)).some(row => phoneText(row.text) === prompt.next), "second phone text was delivered during the first turn")
    assert.equal(outgoing.length, 1, "a held phone turn caused an early or duplicate SMS reply")
  } finally {
    releaseSMS()
  }
  await until("both queued model replies at the fake SMS endpoint", () => outgoing.length >= 3)
  assert.deepEqual(outgoing.slice(1), ["^".repeat(78) + "...", answers.get(prompt.next)],
    "wrong SMS completion order, duplicate response or broken single-segment truncation")
  assert.ok(calls.slice(callStart + 1).every(call => call.model === "selected-model"), "phone bypassed the native channel's selected provider")
  assert.deepEqual(calls.slice(callStart + 1).map(call => call.text), [prompt.long, prompt.next], "queued phone texts did not run once and in order")
  const rows = await history(sessionID)
  const users = rows.filter(row => row.type === "user")
  assert.deepEqual(users.map(row => phoneText(row.text)), [prompt.initial, prompt.long, prompt.next],
    "SMS was not admitted to the selected native history exactly once")
  assert.equal(new Set(users.map(row => row.id)).size, users.length, "different SMS messages share a native ID")
  if (pendingSMS.length) assert.equal(users.at(-1).id, pendingSMS[0].id, "queued SMS changed native ID on delivery")
  assert.ok(rows.some(row => row.type === "assistant" && row.content.some(part => part.type === "text" && part.text === longAnswer)),
    "the long model reply should be truncated only for SMS, not in OpenCode")
  console.log("PASS channel-selected provider, two ordered SMS turns, idempotent retries and one GSM-7 segment")

  async function replayWithBarrier(text) {
    const sent = outgoing.length, start = calls.length
    const before = (await userRows(sessionID)).map(row => row.id)
    await sms(first)
    await sms(longer)
    await sms(next)
    await sms(smsFields(text))
    await until("fresh reply after duplicate retries", () => outgoing.length > sent)
    assert.deepEqual(outgoing.slice(sent), [answers.get(text)], "duplicate SMS was sent or fresh SMS failed")
    assert.deepEqual(calls.slice(start).map(call => [call.text, call.model]), [[text, "selected-model"]],
      "duplicate delivery reached the model or the selected model was lost")
    const after = await userRows(sessionID)
    assert.deepEqual(after.slice(0, -1).map(row => row.id), before, "native message identities changed after replay")
    assert.equal(phoneText(after.at(-1).text), text, "fresh SMS did not reach the native transcript")
    assert.ok(!before.includes(after.at(-1).id), "fresh SMS reused a native message ID")
    assert.equal((await inbox(sessionID)).length, 0, "replayed SMS was left queued")
  }

  phase = "duplicate SMS across native configuration reload"
  await native("POST", "/api/location/reload")
  await phoneReady()
  await replayWithBarrier(prompt.reloaded)
  phase = "duplicate SMS across stock process restart"
  await stop()
  launch()
  await ready()
  await phoneReady()
  // The same body with a new Twilio SID is a new request, not a retry.
  await replayWithBarrier(prompt.initial)
  console.log("PASS duplicate SIDs are silent after reload and restart; the same text with a new SID is accepted")

  phase = "native permission from a phone turn"
  const beforePermission = outgoing.length
  await sms(smsFields(prompt.permission))
  const permissions = async () => (await native("GET", `${base}/permission`)).data
  const ask = await until("a native shell permission request", async () => (await permissions()).find(row => row.action === "shell"))
  assert.ok(ask.sessionID === sessionID && ask.source?.type === "tool", "permission did not originate in the phone channel's native tool call")
  await until("a phone reply directing the owner to Unbound", () => outgoing.length > beforePermission)
  assert.match(outgoing.at(-1), /\bUnbound\b/, "the phone reply did not direct the owner to the native app")
  const beforeApproval = calls.length
  const beforeApprovalReply = outgoing.length
  await sms(smsFields(prompt.approval))
  // Require an observed queue item or a second app-directed reply before the
  // native rejection; a successful webhook acknowledgement alone is not proof.
  await until("approval-like SMS handled without granting permission", async () => {
    assert.ok((await permissions()).some(row => row.id === ask.id), "a phone text resolved a native permission")
    assert.equal(calls.length, beforeApproval, "the model continued before a native permission reply")
    return (await inbox(sessionID)).some(row => row.delivery === "queue" && phoneText(row.payload?.text) === prompt.approval) ||
      outgoing.slice(beforeApprovalReply).some(text => /\bUnbound\b/.test(text))
  })
  assert.ok(!existsSync(join(workspace, "permission-marker")), "the shell ran without approval")
  await native("POST", `${base}/permission/${ask.id}/reply`, { decision: "reject" })
  await wait(sessionID)
  assert.equal((await permissions()).length, 0, "native rejection did not resolve the fixture request")
  assert.ok(!existsSync(join(workspace, "permission-marker")), "a rejected shell permission still ran the command")
  assert.ok(!fixtureErrors.length, fixtureErrors[0])
  console.log("PASS phone text cannot answer a native tool permission; only the protected native API rejected it")

  phase = "voice fixture bootstrap"
  const reservation = createServer()
  phone.port = await listen(reservation)
  await close(reservation)
  writeFileSync(configFile, JSON.stringify(phone), { mode: 0o600 })
  if (bun) await startSplitGateway(profile, writeProfile)
  else {
    profile.plugins.at(-1).package = writeVoicePlugin()
    writeProfile()
    await native("POST", "/api/location/reload")
    await phoneReady()
  }
  await checkVoice()
}

try {
  await run()
} catch (error) {
  // Do not print raw child logs, HTTP bodies, config, headers, IDs or prompts.
  const detail = error.code === "ERR_ASSERTION" || error.message.startsWith("timed out waiting for ")
    ? error.message : error.cause?.code ?? error.name
  console.error(`FAIL ${phase}: ${detail}`)
  process.exitCode = 1
} finally {
  await cleanup()
}
