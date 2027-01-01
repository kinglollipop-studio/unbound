import assert from "node:assert/strict"
import { execFile, spawn } from "node:child_process"
import fs from "node:fs"
import fsp from "node:fs/promises"
import http from "node:http"
import os from "node:os"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"
import plugin, { DeviceRouter, INTEGRATION_ID, METHOD_ID, dateLabel } from "./index.mjs"

const HERE = path.dirname(fileURLToPath(import.meta.url))
const REAL_CLI = process.env.AGENT_DEVICE_CLI || ""
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

const FAKE_CLI = `import fs from "node:fs"; import path from "node:path"
const stateDir = path.dirname(process.env.AGENT_DEVICE_STATE_DIR)
const controlFile = path.join(stateDir, "fake-control.json")
const logFile = path.join(stateDir, "fake-cli.log")
const args = process.argv.slice(2)
fs.appendFileSync(logFile, JSON.stringify(args) + "\\n")
let control = {}
try { control = JSON.parse(fs.readFileSync(controlFile, "utf8")) } catch {}
const session = args.includes("--session") ? args[args.indexOf("--session") + 1] : null
const out = (value, code = 0) => { process.stdout.write(JSON.stringify(value)); process.exit(code) }
if (args[0] === "connect" && args[1] === "cloud" && args[2] === "list") {
  if (control.listError) out({ success: false, error: control.listError }, 1)
  out(control.list ?? { success: true, data: [{ platform: "ios", device: "iphone-duo", deviceName: "iPhone Duo", os: "iOS 27", vendor: "revyl", usdPerMinute: 0.06, needs: ["app-install"], available: true }] })
}
if (args[0] === "connect" && args[1] === "cloud") {
  if (control.connectDelayMs) await new Promise((resolve) => setTimeout(resolve, control.connectDelayMs))
  if (control.connect?.[session]) out(control.connect[session].body, control.connect[session].code ?? 0)
  out({ success: true, data: { connected: true, session, cloudSessionId: "cs-" + session, vendor: args[args.indexOf("--vendor") + 1] ?? "revyl", ready: true, readyElapsedMs: 12000, deadlineAt: new Date(Date.now() + 5 * 60000).toISOString(), timings: [{ stage: "create", ms: 10 }] } })
}
if (args[0] === "disconnect" && args.includes("--all")) {
  if (control.disconnectAll) out(control.disconnectAll.body, control.disconnectAll.code ?? 0)
  out({ success: true, data: { released: true } })
}
if (args[0] === "disconnect") {
  if (control.disconnectGate) { const gate = path.join(stateDir, control.disconnectGate); const until = Date.now() + 8000; while (!fs.existsSync(gate) && Date.now() < until) await new Promise((resolve) => setTimeout(resolve, 25)) }
  if (control.disconnect?.[session]) out(control.disconnect[session].body, control.disconnect[session].code ?? 0)
  out({ success: true, data: { connected: false, session, cloudSessionId: "cs-" + session, released: true, charge: { status: "final", usd: 0.031, usdMicros: "31000", billedSeconds: 31 } } })
}
if (args[0] === "connection" && args[1] === "cost") {
  const id = args[2]
  out(control.cost?.[id] ?? { success: true, data: { cloudSessionId: id, charge: { status: "final", usd: 0.031, usdMicros: "31000", billedSeconds: 31 } } })
}
if (args[0] === "auth" && args[1] === "logout") {
  if (control.logout) out(control.logout.body, control.logout.code ?? 0)
  out({ success: true, data: { removed: true, cloudSessionEnded: true } })
}
if (args[0] === "install") {
  if (control.installError) out({ success: false, error: control.installError }, 1)
  out({ success: true, data: { message: "Installed: com.example.app", bundleId: "com.example.app" } })
}
const result = control.command?.[args[0]] ?? { code: 0, stdout: "Snapshot: 1 node\\n@e1 [button] \\"Continue\\"", stderr: "" }
if (args[0] === "screenshot") { const target = args[1]; fs.mkdirSync(path.dirname(target), { recursive: true }); fs.writeFileSync(target, "png") }
process.stdout.write(result.stdout ?? "")
process.stderr.write(result.stderr ?? "")
process.exit(result.code ?? 0)
`

async function setup(t, options = {}) {
  delete globalThis[Symbol.for("unbound.device-router")]
  const root = await fsp.mkdtemp(path.join(os.tmpdir(), "dr-test-"))
  t.after(() => fsp.rm(root, { recursive: true, force: true }))
  const stateDir = path.join(root, "state"), project = path.join(root, "Project")
  await fsp.mkdir(project, { recursive: true })
  const cli = path.join(root, "fake-cli.mjs")
  await fsp.writeFile(cli, FAKE_CLI)
  const cloud = { pending: 1, approval: { accessToken: "access", cliSession: { id: "sess-1", workspaceId: "ws-1", accountId: "acc-1", name: "Tester", refreshCredential: "refresh-secret", expiresAt: new Date(Date.now() + 80 * 86400000).toISOString() } }, starts: 0, polls: 0 }
  const server = http.createServer((request, response) => {
    let body = ""
    request.on("data", (chunk) => { body += chunk })
    request.on("end", () => {
      const send = (value, code = 200) => { response.writeHead(code, { "content-type": "application/json" }); response.end(JSON.stringify(value)) }
      if (request.url === "/api/control-plane/device-auth/start") {
        cloud.starts++
        return send({ deviceCode: "dev-1", userCode: "ABCD-EFGH", verificationUri: "https://router.agent-device.dev/cli", verificationUriComplete: "https://router.agent-device.dev/cli?user_code=ABCD-EFGH", expiresIn: 600, interval: 0.01 })
      }
      if (request.url === "/api/control-plane/device-auth/poll") {
        cloud.polls++
        if (cloud.polls <= cloud.pending) return send({ status: "authorization_pending" })
        return send({ status: "approved", ...cloud.approval })
      }
      send({ error: "not found" }, 404)
    })
  })
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve))
  t.after(() => { server.closeAllConnections(); server.close() })
  const base = `http://127.0.0.1:${server.address().port}`

  const methods = new Map()
  const tools = {}
  const subscriptions = []
  const eventQueue = (types) => {
    const queue = [], waiters = []
    const entry = { push(event) { if (types.includes(event.type)) { if (waiters.length) waiters.shift()(event); else queue.push(event) } }, next() { return queue.length ? Promise.resolve(queue.shift()) : new Promise((resolve) => waiters.push(resolve)) }, ended: false }
    subscriptions.push(entry)
    return { [Symbol.asyncIterator]() { return { next: async () => { if (entry.ended) return { done: true }; const value = await entry.next(); return { done: false, value } }, return: async () => { entry.ended = true; return { done: true } } } } }
  }
  let liveCredential = null
  const ctx = {
    options: { stateDir, cloudBaseUrl: base, cli, watchdog: false, ...options },
    location: { directory: project },
    integration: {
      transform: async (edit) => { edit({ update() {}, remove() {}, method: { list: (id) => [...methods.values()].filter((m) => m.integrationID === id), update: (row) => methods.set(row.integrationID + ":" + row.method.id, row), remove() {} } }) },
      connection: { active: async () => liveCredential, resolve: async () => liveCredential },
    },
    tool: { transform: async (edit) => { edit({ add: (tool) => { tools[tool.name] = tool }, list: () => [], get: () => undefined, update() {}, remove() {} }) }, hook: async () => {} },
    event: { subscribe: ({ types }) => eventQueue(types) },
    storage: { get: async () => undefined, set: async () => {}, remove: async () => {}, scan: async () => [] },
  }
  const { default: fresh } = await import(`./index.mjs?${Math.random()}`)
  await fresh.setup(ctx)
  await sleep(20)
  const runtime = globalThis[Symbol.for("unbound.device-router")].runtime
  const call = (name, input, extra = {}) => tools[name].execute(input, { id: "call-1", sessionID: "ses_main", signal: new AbortController().signal, ...extra })
  const control = async (value) => fsp.writeFile(path.join(stateDir, "fake-control.json"), JSON.stringify(value))
  const invocations = async () => { try { return (await fsp.readFile(path.join(stateDir, "fake-cli.log"), "utf8")).trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)) } catch { return [] } }
  const signIn = async () => {
    const method = methods.get(INTEGRATION_ID + ":" + METHOD_ID)
    const started = await method.authorize({})
    const credential = await started.callback
    liveCredential = { id: "cred-1", type: "credential", method: "oauth", status: { status: "ok" } }
    return { method, started, credential }
  }
  const pushEvent = async (event) => { await sleep(30); for (const row of subscriptions) row.push(event) }
  return { root, stateDir, project, cli, cloud, ctx, runtime, methods, tools, call, control, invocations, signIn, pushEvent }
}

test("browser sign-in uses a device code, needs no localhost callback, and writes the CLI session privately", async (t) => {
  const { stateDir, cloud, signIn, runtime, invocations } = await setup(t)
  assert.equal(runtime.session().signedIn, false)
  const { method, started, credential } = await signIn()
  assert.match(started.url, /^https:\/\/router\.agent-device\.dev\/cli\?user_code=ABCD-EFGH$/)
  assert.match(started.instructions, /ABCD-EFGH/)
  assert.equal(started.mode, "auto")
  assert.equal(credential.type, "oauth")
  assert.equal(credential.methodID, "browser")
  assert.equal(credential.access, "agent-device-cli-session")
  assert.equal(typeof credential.refresh, "string")
  assert.ok(credential.expires > Date.now() + 70 * 86400000)
  assert.equal(method.label(credential).startsWith("Signed in until "), true)
  assert.equal(method.label({ expires: Date.now() - 1 }), "Sign-in expired")
  assert.equal(cloud.starts, 1)
  assert.ok(cloud.polls >= 2)
  const file = path.join(stateDir, "agent-state", "auth", "cli-session.json")
  const stat = await fsp.stat(file)
  assert.equal(stat.mode & 0o777, 0o600)
  assert.equal((await fsp.stat(path.dirname(file))).mode & 0o777, 0o700)
  const saved = JSON.parse(await fsp.readFile(file, "utf8"))
  assert.equal(saved.version, 2)
  assert.equal(saved.cloudBaseUrl, `http://127.0.0.1:${new URL(runtime.cloudBase).port}`)
  assert.equal(saved.refreshCredential, "refresh-secret")
  assert.equal(saved.id, "sess-1")
  assert.equal(runtime.session().signedIn, true)
  assert.deepEqual(await invocations(), [])
  // The real agent-device CLI accepts the session file our sign-in wrote (offline status).
  if (REAL_CLI && fs.existsSync(REAL_CLI)) {
    const status = await new Promise((resolve) => execFile(process.execPath, [REAL_CLI, "auth", "status", "--json"], { env: { ...process.env, HOME: path.dirname(stateDir), AGENT_DEVICE_STATE_DIR: path.join(stateDir, "agent-state") } }, (error, stdout) => resolve({ code: error?.code ?? 0, stdout })))
    assert.equal(status.code, 0)
    const row = JSON.parse(status.stdout)
    assert.equal(row.success, true)
    assert.equal(row.data.authenticated, true)
    assert.equal(row.data.accountId, "acc-1")
  }
})

test("a second sign-in replaces an unfinished attempt", async (t) => {
  const { methods, cloud } = await setup(t)
  const method = methods.get(INTEGRATION_ID + ":" + METHOD_ID)
  cloud.pending = 999
  const first = await method.authorize({})
  const second = await method.authorize({})
  cloud.pending = 0
  await assert.rejects(first.callback, /replaced/)
  const credential = await second.callback
  assert.equal(credential.type, "oauth")
  assert.equal(credential.methodID, "browser")
})

test("nothing is rented when signed out, and missing limits are refused before calling the cloud", async (t) => {
  const { call, invocations, control, signIn, stateDir } = await setup(t)
  const status = await call("device_router", { action: "status" })
  assert.equal(status.output.ok, true)
  assert.equal(status.output.signedIn, false)
  assert.match(status.output.message, /isn't signed in/)
  const list = await call("device_router", { action: "list" })
  assert.equal(list.output.ok, false)
  assert.equal(list.output.status, "signed_out")
  const rent = await call("device_router", { action: "rent", name: "job1", max_usd: "0.30", minutes: 5 })
  assert.equal(rent.output.status, "signed_out")
  assert.deepEqual(await invocations(), [])

  await signIn()
  const noCap = await call("device_router", { action: "rent", name: "job1", minutes: 5 })
  assert.equal(noCap.output.ok, false)
  assert.match(noCap.output.message, /max_usd/)
  const short = await call("device_router", { action: "rent", name: "job1", max_usd: "0.30", minutes: 4 })
  assert.equal(short.output.ok, false)
  assert.match(short.output.message, /5 to 1440/)
  const badName = await call("device_router", { action: "rent", name: "../bad", max_usd: "0.30", minutes: 5 })
  assert.equal(badName.output.ok, false)
  assert.equal((await invocations()).filter((args) => args[0] === "connect" && args[1] === "cloud" && args.includes("--session")).length, 0)
  const readyDir = path.join(stateDir, "rentals")
  assert.deepEqual(fs.existsSync(readyDir) ? fs.readdirSync(readyDir) : [], [])
})

test("list returns offers without spending", async (t) => {
  const { call, signIn, invocations } = await setup(t)
  await signIn()
  const listed = await call("device_router", { action: "list", platform: "ios" })
  assert.equal(listed.output.ok, true)
  assert.equal(listed.output.devices[0].device, "iphone-duo")
  assert.equal(listed.output.devices[0].usdPerMinute, 0.06)
  assert.deepEqual((await invocations()).map((a) => a.slice(0, 3)), [["connect", "cloud", "list"]])
})

test("rent passes both limits and a job name, then release returns the charge", async (t) => {
  const { call, signIn, invocations, stateDir } = await setup(t)
  await signIn()
  const rented = await call("device_router", { action: "rent", name: "checkout-duo", platform: "ios", vendor: "revyl", device: "iphone-duo", os: "iOS 27", needs: ["app-install"], max_usd: "0.30", minutes: 5 })
  assert.equal(rented.output.ok, true)
  assert.equal(rented.output.name, "checkout-duo")
  assert.equal(rented.output.cloudSessionId, "cs-checkout-duo")
  const connectCall = (await invocations()).find((a) => a[0] === "connect")
  assert.ok(connectCall.includes("--max-minutes") && connectCall.includes("--max-usd") && connectCall.includes("--session"))
  assert.equal(connectCall[connectCall.indexOf("--max-usd") + 1], "0.30")
  assert.equal(connectCall[connectCall.indexOf("--max-minutes") + 1], "5")
  assert.equal(connectCall[connectCall.indexOf("--session") + 1], "checkout-duo")
  const journal = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "checkout-duo.json"), "utf8"))
  assert.equal(journal.released, false)
  assert.equal(journal.ownerSessionID, "ses_main")
  assert.equal(journal.maxUsd, 0.30)
  const again = await call("device_router", { action: "rent", name: "checkout-duo", max_usd: "0.30", minutes: 5 })
  assert.equal(again.output.status, "already_rented")
  const released = await call("device_router", { action: "release", name: "checkout-duo" })
  assert.equal(released.output.ok, true)
  assert.equal(released.output.charge.usd, 0.031)
  const done = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "checkout-duo.json"), "utf8"))
  assert.equal(done.released, true)
  assert.equal(done.charge.status, "final")
  const twice = await call("device_router", { action: "release", name: "checkout-duo" })
  assert.equal(twice.output.ok, true)
  assert.equal(twice.output.alreadyReleased, true)
  const cost = await call("device_router", { action: "cost", name: "checkout-duo" })
  assert.equal(cost.output.ok, true)
  assert.equal(cost.output.charge.usd, 0.031)
  const listed = await call("device_router", { action: "cost" })
  assert.equal(listed.output.rentals[0].name, "checkout-duo")
})

test("not signed in during rent, no access and no balance keep the cloud's exact reason", async (t) => {
  const { call, signIn, control, stateDir } = await setup(t)
  await signIn()
  await control({ connect: { job1: { code: 1, body: { success: false, error: { code: "ACCOUNT_ACTION_REQUIRED", message: "The cloud balance is too low to start a session. $0.12 is missing.", details: { blockers: [{ reason: "insufficient_balance", link: "https://router.agent-device.dev/billing" }] } } } } } })
  const noBalance = await call("device_router", { action: "rent", name: "job1", max_usd: "0.30", minutes: 5 })
  assert.equal(noBalance.output.ok, false)
  assert.equal(noBalance.output.status, "no_balance")
  assert.match(noBalance.output.message, /balance is too low/)
  assert.equal(noBalance.output.details.blockers[0].reason, "insufficient_balance")
  assert.equal(fs.existsSync(path.join(stateDir, "rentals", "job1.json")), false)
  await control({ connect: { job2: { code: 1, body: { success: false, error: { code: "UNAUTHORIZED", message: "Stored cloud CLI session was revoked.", hint: "Run agent-device auth login again." } } } } })
  const revoked = await call("device_router", { action: "rent", name: "job2", max_usd: "0.30", minutes: 5 })
  assert.equal(revoked.output.status, "signed_out")
  assert.match(revoked.output.message, /revoked/)
  await control({ connect: { job3: { code: 1, body: { success: false, error: { code: "FORBIDDEN", message: "This account has no access to the iPhone Duo." } } } } })
  const noAccess = await call("device_router", { action: "rent", name: "job3", max_usd: "0.30", minutes: 5 })
  assert.equal(noAccess.output.status, "no_access")
  assert.match(noAccess.output.message, /no access/)
})

test("device commands reach only a rented device and return text, pictures and errors", async (t) => {
  const { call, signIn, invocations, control, project } = await setup(t)
  await signIn()
  const notYet = await call("device_router_device", { name: "missing", action: "snapshot" })
  assert.equal(notYet.output.status, "unknown_rental")
  await call("device_router", { action: "rent", name: "ui-job", max_usd: "0.30", minutes: 5 })
  const install = await call("device_router_device", { name: "ui-job", action: "install", app: "com.example.app", path: "./Build/App.app" })
  // Paths are checked before the CLI is called.
  assert.equal(install.output.ok, false)
  await fsp.mkdir(path.join(project, "Build", "App.app"), { recursive: true })
  const installed = await call("device_router_device", { name: "ui-job", action: "install", app: "com.example.app", path: "./Build/App.app" })
  assert.equal(installed.output.ok, true)
  assert.equal(installed.output.bundleId, "com.example.app")
  const opened = await call("device_router_device", { name: "ui-job", action: "open", app: "com.example.app" })
  assert.equal(opened.output.ok, true)
  assert.match(opened.output.text, /@e1/)
  const pressed = await call("device_router_device", { name: "ui-job", action: "press", target: "@e1" })
  assert.equal(pressed.output.ok, true)
  const filled = await call("device_router_device", { name: "ui-job", action: "fill", target: "@e7", text: "https://example.invalid/join#invented" })
  assert.equal(filled.output.ok, true)
  const type = await call("device_router_device", { name: "ui-job", action: "type", text: " more" })
  assert.equal(type.output.ok, true)
  const scrolled = await call("device_router_device", { name: "ui-job", action: "scroll", direction: "down", amount: 0.4 })
  assert.equal(scrolled.output.ok, true)
  const shot = await call("device_router_device", { name: "ui-job", action: "screenshot" })
  assert.equal(shot.output.ok, true)
  assert.equal(fs.existsSync(shot.output.path), true)
  assert.match(shot.output.path, /screenshots\/ui-job-.*\.png$/)
  const calls = await invocations()
  const fillCall = calls.find((a) => a[0] === "fill")
  assert.deepEqual(fillCall.slice(0, 3), ["fill", "@e7", "https://example.invalid/join#invented"])
  assert.ok(fillCall.includes("--session") && fillCall[fillCall.indexOf("--session") + 1] === "ui-job")
  assert.ok(fillCall.includes("--settle"))
  await control({ command: { open: { code: 1, stderr: "Error: app not installed", stdout: "" } } })
  const failed = await call("device_router_device", { name: "ui-job", action: "open", app: "com.example.app" })
  assert.equal(failed.output.ok, false)
  assert.match(failed.output.message, /app not installed/)
  await call("device_router", { action: "release", name: "ui-job" })
  const after = await call("device_router_device", { name: "ui-job", action: "snapshot" })
  assert.equal(after.output.status, "released")
})

test("a worker ending returns only its own device", async (t) => {
  const { call, signIn, invocations, pushEvent, stateDir } = await setup(t)
  await signIn()
  await call("device_router", { action: "rent", name: "worker-a", max_usd: "0.30", minutes: 5 }, { sessionID: "ses_worker_a" })
  await call("device_router", { action: "rent", name: "worker-b", max_usd: "0.30", minutes: 5 }, { sessionID: "ses_worker_b" })
  await pushEvent({ type: "session.execution.succeeded", data: { sessionID: "ses_worker_a" } })
  for (let i = 0; i < 40; i++) {
    const entry = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "worker-a.json"), "utf8"))
    if (entry.released) break
    await sleep(100)
  }
  const a = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "worker-a.json"), "utf8"))
  const b = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "worker-b.json"), "utf8"))
  assert.equal(a.released, true)
  assert.equal(a.releaseReason, "session_ended")
  assert.equal(b.released, false)
  assert.ok((await invocations()).some((args) => args[0] === "disconnect" && args[args.indexOf("--session") + 1] === "worker-a"))
  // A failed or interrupted run returns its device with the matching reason.
  await pushEvent({ type: "session.execution.interrupted", data: { sessionID: "ses_worker_b" } })
  for (let i = 0; i < 40; i++) {
    const entry = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "worker-b.json"), "utf8"))
    if (entry.released) break
    await sleep(100)
  }
  const stopped = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "worker-b.json"), "utf8"))
  assert.equal(stopped.released, true)
  assert.equal(stopped.releaseReason, "worker_stopped")
})

test("sign-out on credential removal runs logout and removes the local session", async (t) => {
  const env = await setup(t)
  const { call, signIn, invocations, pushEvent, stateDir } = env
  await signIn()
  await call("device_router", { action: "rent", name: "job-out", max_usd: "0.30", minutes: 5 })
  // Clear the active credential the way OpenCode does when the owner removes the connection.
  let active = { id: "cred-1" }
  env.ctx.integration.connection.active = async () => active
  active = undefined
  await pushEvent({ type: "credential.switched", data: { integrationID: INTEGRATION_ID, credentialID: null } })
  for (let i = 0; i < 50; i++) {
    if (!fs.existsSync(path.join(stateDir, "agent-state", "auth", "cli-session.json"))) break
    await sleep(100)
  }
  assert.equal(fs.existsSync(path.join(stateDir, "agent-state", "auth", "cli-session.json")), false)
  const calls = await invocations()
  assert.ok(calls.some((args) => args[0] === "auth" && args[1] === "logout"))
  assert.ok(calls.some((args) => args[0] === "disconnect" && args.includes("--all")))
  const entry = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-out.json"), "utf8"))
  assert.equal(entry.released, true)
  assert.equal(entry.releaseReason, "signed_out")
})

test("startup sweep returns devices left by an earlier server", async (t) => {
  const root = await fsp.mkdtemp(path.join(os.tmpdir(), "dr-sweep-"))
  t.after(() => fsp.rm(root, { recursive: true, force: true }))
  const stateDir = path.join(root, "state"), journalDir = path.join(stateDir, "rentals")
  await fsp.mkdir(journalDir, { recursive: true })
  await fsp.writeFile(path.join(journalDir, "old-job.json"), JSON.stringify({ name: "old-job", cloudSessionId: "cs-old-job", createdAt: new Date(Date.now() - 60000).toISOString(), deadlineAt: new Date(Date.now() + 60000).toISOString(), minutes: 5, maxUsd: 0.3, ownerSessionID: "ses_old", bootId: "old-boot", released: false }))
  const options = { stateDir, cli: path.join(root, "fake-cli.mjs"), watchdog: false }
  await fsp.writeFile(options.cli, FAKE_CLI)
  const runtime = new DeviceRouter({ ...options, cloudBaseUrl: "http://127.0.0.1:9" })
  runtime.bootId = "new-boot"
  await runtime.sweepOnStartup()
  const entry = JSON.parse(await fsp.readFile(path.join(journalDir, "old-job.json"), "utf8"))
  assert.equal(entry.released, true)
  assert.equal(entry.releaseReason, "server_restarted")
  assert.equal(entry.charge.usd, 0.031)
  const log = (await fsp.readFile(path.join(stateDir, "fake-cli.log"), "utf8")).trim().split("\n").map((line) => JSON.parse(line))
  assert.ok(log.some((args) => args[0] === "disconnect" && args[args.indexOf("--session") + 1] === "old-job"))
  assert.ok(log.some((args) => args[0] === "disconnect" && args.includes("--all")))
})

test("the watchdog returns a device at its deadline and when its server dies", async (t) => {
  const root = await fsp.mkdtemp(path.join(os.tmpdir(), "dr-watch-"))
  t.after(() => fsp.rm(root, { recursive: true, force: true }))
  const stateDir = path.join(root, "state"), journalDir = path.join(stateDir, "rentals"), cli = path.join(root, "fake-cli.mjs")
  await fsp.mkdir(journalDir, { recursive: true })
  await fsp.writeFile(cli, FAKE_CLI)
  await fsp.writeFile(path.join(stateDir, "fake-control.json"), "{}")
  const watchdog = path.join(HERE, "watchdog.mjs")
  await fsp.writeFile(path.join(journalDir, "due-job.json"), JSON.stringify({ name: "due-job", cloudSessionId: "cs-due", createdAt: new Date(Date.now() - 600000).toISOString(), deadlineAt: new Date(Date.now() - 10000).toISOString(), minutes: 5, maxUsd: 0.3, bootId: "x", released: false }))
  const child = spawn(process.execPath, [watchdog, stateDir, String(process.pid), cli, JSON.stringify({ cloudBaseUrl: "http://127.0.0.1:9" })], { env: { ...process.env, AGENT_DEVICE_STATE_DIR: path.join(stateDir, "agent-state"), AGENT_DEVICE_HOME: path.join(stateDir, "agent-home") }, stdio: "ignore" })
  t.after(() => { try { child.kill("SIGTERM") } catch {} })
  for (let i = 0; i < 60; i++) {
    const entry = JSON.parse(await fsp.readFile(path.join(journalDir, "due-job.json"), "utf8"))
    if (entry.released) break
    await sleep(100)
  }
  const due = JSON.parse(await fsp.readFile(path.join(journalDir, "due-job.json"), "utf8"))
  assert.equal(due.released, true)
  assert.equal(due.releaseReason, "deadline")
  assert.equal(due.charge.usd, 0.031)
  await sleep(300)

  // A server that is gone makes the watchdog return the next rental too.
  const root2 = await fsp.mkdtemp(path.join(os.tmpdir(), "dr-watch2-"))
  t.after(() => fsp.rm(root2, { recursive: true, force: true }))
  const state2 = path.join(root2, "state"), journal2 = path.join(state2, "rentals"), cli2 = path.join(root2, "fake-cli.mjs")
  await fsp.mkdir(journal2, { recursive: true })
  await fsp.writeFile(cli2, FAKE_CLI)
  await fsp.writeFile(path.join(state2, "fake-control.json"), "{}")
  await fsp.writeFile(path.join(journal2, "orphan-job.json"), JSON.stringify({ name: "orphan-job", cloudSessionId: "cs-orphan", createdAt: new Date().toISOString(), deadlineAt: new Date(Date.now() + 600000).toISOString(), minutes: 5, maxUsd: 0.3, bootId: "x", released: false }))
  const second = spawn(process.execPath, [watchdog, state2, "0", cli2, JSON.stringify({ cloudBaseUrl: "http://127.0.0.1:9" })], { env: { ...process.env, AGENT_DEVICE_STATE_DIR: path.join(state2, "agent-state"), AGENT_DEVICE_HOME: path.join(state2, "agent-home") }, stdio: "ignore" })
  t.after(() => { try { second.kill("SIGTERM") } catch {} })
  for (let i = 0; i < 60; i++) {
    const entry = JSON.parse(await fsp.readFile(path.join(journal2, "orphan-job.json"), "utf8"))
    if (entry.released) break
    await sleep(100)
  }
  const orphan = JSON.parse(await fsp.readFile(path.join(journal2, "orphan-job.json"), "utf8"))
  assert.equal(orphan.released, true)
  assert.equal(orphan.releaseReason, "server_stopped")
})

test("renting starts the watchdog, which returns the device at its deadline", async (t) => {
  const { call, signIn, control, stateDir, invocations } = await setup(t, { watchdog: true })
  await signIn()
  await control({ connect: { "wg-job": { code: 0, body: { success: true, data: { connected: true, session: "wg-job", cloudSessionId: "cs-wg-job", vendor: "revyl", ready: true, deadlineAt: new Date(Date.now() + 1200).toISOString() } } } } })
  const rented = await call("device_router", { action: "rent", name: "wg-job", max_usd: "0.30", minutes: 5 })
  assert.equal(rented.output.ok, true)
  let entry = null
  for (let i = 0; i < 80; i++) {
    entry = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "wg-job.json"), "utf8"))
    if (entry.released) break
    await sleep(100)
  }
  assert.equal(entry.released, true)
  assert.equal(entry.releaseReason, "deadline")
  assert.equal(entry.charge.usd, 0.031)
  assert.ok((await invocations()).some((args) => args[0] === "disconnect" && args[args.indexOf("--session") + 1] === "wg-job"))
})

test("release keeps an entry open when the CLI answer isn't about this connection, and closes at the deadline", async (t) => {
  const { call, signIn, control, stateDir, invocations } = await setup(t)
  await signIn()
  await call("device_router", { action: "rent", name: "job-open", max_usd: "0.30", minutes: 5 })
  const before = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-open.json"), "utf8"))
  await control({ disconnect: { "job-open": { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "No active connection found." } } } } })
  const generic = await call("device_router", { action: "release", name: "job-open" })
  assert.equal(generic.output.ok, false)
  assert.equal(generic.output.status, "release_unconfirmed")
  assert.equal(generic.output.deadlineAt, before.deadlineAt)
  assert.match(generic.output.message, /still open until/)
  const stillOpen = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-open.json"), "utf8"))
  assert.equal(stillOpen.released, false)
  assert.equal(stillOpen.deadlineAt, before.deadlineAt)
  assert.equal((await invocations()).filter((a) => a[0] === "disconnect" && a.includes("job-open")).length, 1)

  await control({ disconnect: { "job-open": { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "No active connection for session job-open-2." } } } } })
  const other = await call("device_router", { action: "release", name: "job-open" })
  assert.equal(other.output.ok, false)
  assert.equal(other.output.status, "release_unconfirmed")
  assert.equal(JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-open.json"), "utf8")).released, false)

  await control({ disconnect: { "job-open": { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "No active connection for session job-open." } } } } })
  const named = await call("device_router", { action: "release", name: "job-open" })
  assert.equal(named.output.ok, true)
  assert.equal(named.output.closedBy, "cli_gone")
  assert.equal(named.output.releaseConfirmed, false)
  const gone = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-open.json"), "utf8"))
  assert.equal(gone.released, true)
  assert.equal(gone.closedBy, "cli_gone")
  assert.equal(gone.releaseReason, "requested")

  await control({
    connect: { "job-due": { code: 0, body: { success: true, data: { connected: true, session: "job-due", cloudSessionId: "cs-job-due", vendor: "revyl", ready: true, deadlineAt: new Date(Date.now() - 1000).toISOString() } } } },
    disconnect: { "job-due": { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "Provider unreachable." } } } },
  })
  await call("device_router", { action: "rent", name: "job-due", max_usd: "0.30", minutes: 5 })
  const expired = await call("device_router", { action: "release", name: "job-due" })
  assert.equal(expired.output.ok, true)
  assert.equal(expired.output.closedBy, "deadline")
  assert.equal(expired.output.releaseConfirmed, false)
  assert.match(expired.output.message, /Deadline .* has passed/)
  const due = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-due.json"), "utf8"))
  assert.equal(due.released, true)
  assert.equal(due.closedBy, "deadline")
  assert.equal(due.releaseConfirmed, false)
})

test("signOut keeps unconfirmed rentals open with their deadlines and closes entries past them", async (t) => {
  const { runtime, call, signIn, control, stateDir } = await setup(t)
  await signIn()
  await control({
    connect: { "job-old": { code: 0, body: { success: true, data: { connected: true, session: "job-old", cloudSessionId: "cs-job-old", vendor: "revyl", ready: true, deadlineAt: new Date(Date.now() - 1000).toISOString() } } } },
    disconnect: {
      "job-stuck": { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "Provider unreachable." } } },
      "job-old": { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "Provider unreachable." } } },
    },
    disconnectAll: { code: 0, body: { success: true, data: { sessions: [] } } },
  })
  await call("device_router", { action: "rent", name: "job-stuck", max_usd: "0.30", minutes: 5 })
  await call("device_router", { action: "rent", name: "job-old", max_usd: "0.30", minutes: 5 })
  const stuckBefore = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-stuck.json"), "utf8"))
  const result = await runtime.signOut()
  assert.deepEqual(result.open.map((row) => ({ name: row.name, deadlineAt: row.deadlineAt })), [{ name: "job-stuck", deadlineAt: stuckBefore.deadlineAt }])
  assert.deepEqual(result.closedByDeadline.map((row) => row.name), ["job-old"])
  assert.match(result.message, /still open until/)
  assert.match(result.message, /job-stuck/)
  const stuck = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-stuck.json"), "utf8"))
  const old = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-old.json"), "utf8"))
  assert.equal(stuck.released, false)
  assert.equal(stuck.deadlineAt, stuckBefore.deadlineAt)
  assert.equal(old.released, true)
  assert.equal(old.closedBy, "deadline")
  assert.equal(old.releaseConfirmed, false)
  const status = await call("device_router", { action: "status" })
  assert.ok(status.output.active.some((row) => row.name === "job-stuck" && row.deadlineAt === stuckBefore.deadlineAt))
})

test("signOut closes a rental when disconnect --all confirms it for that session", async (t) => {
  const { runtime, call, signIn, control, stateDir } = await setup(t)
  await signIn()
  await call("device_router", { action: "rent", name: "job-all", max_usd: "0.30", minutes: 5 })
  await control({
    disconnect: { "job-all": { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "Provider unreachable." } } } },
    disconnectAll: { code: 0, body: { success: true, data: { sessions: [{ session: "job-all", connected: false, cloudSessionId: "cs-job-all", released: true, charge: { status: "final", usd: 0.02, usdMicros: "20000", billedSeconds: 20 } }] } } },
  })
  const result = await runtime.signOut()
  assert.deepEqual(result.open, [])
  assert.deepEqual(result.closedByDeadline, [])
  const entry = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-all.json"), "utf8"))
  assert.equal(entry.released, true)
  assert.equal(entry.closedBy, "disconnect_all")
  assert.equal(entry.releaseConfirmed, true)
  assert.equal(entry.charge.usd, 0.02)
})

test("the watchdog closes an unconfirmed device by its deadline, not before", async (t) => {
  const root = await fsp.mkdtemp(path.join(os.tmpdir(), "dr-watch-fail-"))
  t.after(() => fsp.rm(root, { recursive: true, force: true }))
  const stateDir = path.join(root, "state"), journalDir = path.join(stateDir, "rentals"), cli = path.join(root, "fake-cli.mjs")
  await fsp.mkdir(journalDir, { recursive: true })
  await fsp.writeFile(cli, FAKE_CLI)
  await fsp.writeFile(path.join(stateDir, "fake-control.json"), JSON.stringify({ disconnect: { "stuck-job": { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "Provider unreachable." } } } } }))
  const file = path.join(journalDir, "stuck-job.json")
  await fsp.writeFile(file, JSON.stringify({ name: "stuck-job", cloudSessionId: "cs-stuck", createdAt: new Date().toISOString(), deadlineAt: new Date(Date.now() + 400).toISOString(), minutes: 5, maxUsd: 0.3, bootId: "x", released: false }))
  const watchdog = path.join(HERE, "watchdog.mjs")
  const child = spawn(process.execPath, [watchdog, stateDir, String(process.pid), cli, JSON.stringify({ cloudBaseUrl: "http://127.0.0.1:9" })], { env: { ...process.env, AGENT_DEVICE_STATE_DIR: path.join(stateDir, "agent-state"), AGENT_DEVICE_HOME: path.join(stateDir, "agent-home") }, stdio: "ignore" })
  t.after(() => { try { child.kill("SIGTERM") } catch {} })
  let entry = null
  for (let i = 0; i < 80; i++) {
    entry = JSON.parse(await fsp.readFile(file, "utf8"))
    if (entry.released) break
    await sleep(100)
  }
  assert.equal(entry.released, true)
  assert.equal(entry.closedBy, "deadline")
  assert.equal(entry.releaseConfirmed, false)
  await sleep(200)
})

test("a slow cost lookup cannot undo a release or overwrite a reused rental name", async (t) => {
  const { runtime, call, signIn, stateDir } = await setup(t)
  await signIn()
  await call("device_router", { action: "rent", name: "job-keep", max_usd: "0.30", minutes: 5 })
  await call("device_router", { action: "rent", name: "job-reuse", max_usd: "0.30", minutes: 5 })
  let releaseGate
  const gate = new Promise((resolve) => { releaseGate = resolve })
  runtime.readCost = async () => { await gate; return { status: "final", usd: 0.02, usdMicros: "20000", billedSeconds: 20 } }
  const keepCost = call("device_router", { action: "cost", name: "job-keep" })
  const reuseCost = call("device_router", { action: "cost", name: "job-reuse" })
  await sleep(30)
  assert.equal((await call("device_router", { action: "release", name: "job-keep" })).output.ok, true)
  assert.equal((await call("device_router", { action: "release", name: "job-reuse" })).output.ok, true)
  await call("device_router", { action: "rent", name: "job-reuse", max_usd: "0.30", minutes: 5 })
  const freshBefore = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-reuse.json"), "utf8"))
  releaseGate()
  await Promise.all([keepCost, reuseCost])
  const kept = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-keep.json"), "utf8"))
  assert.equal(kept.released, true)
  assert.equal(kept.releaseReason, "requested")
  assert.equal(kept.charge.usd, 0.02)
  const fresh = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-reuse.json"), "utf8"))
  assert.equal(fresh.released, false)
  assert.equal(fresh.createdAt, freshBefore.createdAt)
  assert.equal(fresh.cloudSessionId, freshBefore.cloudSessionId)
  assert.equal(fresh.charge, undefined)
})

test("a delayed release result cannot close a replacement rental whose creation was unconfirmed", async (t) => {
  const { call, signIn, control, stateDir } = await setup(t)
  await signIn()
  await control({
    connectDelayMs: 1500,
    disconnect: { "job-reuse": { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "Provider unreachable." } } } },
  })
  const slow = await call("device_router", { action: "rent", name: "job-reuse", max_usd: "0.30", minutes: 5 }, { signal: AbortSignal.timeout(150) })
  assert.equal(slow.output.ok, false)
  assert.equal(slow.output.rental.creationUnconfirmed, true)
  const file = path.join(stateDir, "rentals", "job-reuse.json")
  const original = JSON.parse(await fsp.readFile(file, "utf8"))
  assert.equal(original.cloudSessionId, null)
  await control({ disconnectGate: "gate" })
  const pending = call("device_router", { action: "release", name: "job-reuse" })
  await sleep(80)
  // The watchdog closes the unconfirmed rental and another conversation rents the same name.
  const closed = { ...original, released: true, releasedAt: new Date().toISOString(), releaseReason: "deadline", closedBy: "deadline" }
  const replacement = {
    name: "job-reuse", cloudSessionId: "cs-new", platform: "ios", vendor: null, device: null, os: null,
    minutes: 5, maxUsd: 0.3, createdAt: new Date(Date.parse(original.createdAt) + 1000).toISOString(),
    deadlineAt: new Date(Date.now() + 5 * 60000).toISOString(), ownerSessionID: "ses_other", bootId: original.bootId, released: false,
  }
  await fsp.writeFile(file, JSON.stringify(closed))
  await fsp.writeFile(file, JSON.stringify(replacement))
  await fsp.writeFile(path.join(stateDir, "gate"), "go")
  const result = await pending
  assert.equal(result.output.ok, true)
  const latest = JSON.parse(await fsp.readFile(file, "utf8"))
  assert.equal(latest.released, false)
  assert.equal(latest.cloudSessionId, "cs-new")
  assert.equal(latest.charge, undefined)
  assert.equal(latest.ownerSessionID, "ses_other")
})

test("releasing a reused rental name disconnects the new device after the old release finishes", async (t) => {
  const { call, signIn, control, stateDir, invocations } = await setup(t)
  await signIn()
  await call("device_router", { action: "rent", name: "job-reuse", max_usd: "0.30", minutes: 5 })
  const file = path.join(stateDir, "rentals", "job-reuse.json")
  const original = JSON.parse(await fsp.readFile(file, "utf8"))
  await control({ disconnectGate: "gate", disconnect: { "job-reuse": { body: { success: true, data: { connected: false, session: "job-reuse", cloudSessionId: "cs-old", released: true, charge: { status: "final", usd: 0.01 } } } } } })
  const first = call("device_router", { action: "release", name: "job-reuse" })
  for (let i = 0; i < 80; i++) { if ((await invocations()).some((args) => args[0] === "disconnect" && args.includes("job-reuse"))) break; await sleep(25) }
  const replacement = { ...original, cloudSessionId: "cs-new", createdAt: new Date(Date.parse(original.createdAt) + 1000).toISOString(), ownerSessionID: "ses_other", released: false }
  await fsp.writeFile(file, JSON.stringify({ ...original, released: true, releasedAt: new Date().toISOString(), releaseReason: "deadline", closedBy: "deadline" }))
  await fsp.writeFile(file, JSON.stringify(replacement))
  const second = call("device_router", { action: "release", name: "job-reuse" })
  await sleep(80)
  await control({ disconnect: { "job-reuse": { body: { success: true, data: { connected: false, session: "job-reuse", cloudSessionId: "cs-new", released: true, charge: { status: "final", usd: 0.02 } } } } } })
  await fsp.writeFile(path.join(stateDir, "gate"), "go")
  const [one, two] = await Promise.all([first, second])
  assert.equal(one.output.ok, true)
  assert.equal(two.output.ok, true)
  const latest = JSON.parse(await fsp.readFile(file, "utf8"))
  assert.equal(latest.released, true)
  assert.equal(latest.cloudSessionId, "cs-new")
  assert.equal(latest.charge.usd, 0.02)
  const calls = (await invocations()).filter((args) => args[0] === "disconnect" && args.includes("job-reuse"))
  assert.equal(calls.length, 2)
})

test("ending a conversation returns a replacement rental after the older release finishes", async (t) => {
  const { runtime, call, signIn, control, stateDir, invocations } = await setup(t)
  await signIn()
  await call("device_router", { action: "rent", name: "job-end", max_usd: "0.30", minutes: 5 })
  const file = path.join(stateDir, "rentals", "job-end.json")
  const original = JSON.parse(await fsp.readFile(file, "utf8"))
  await control({ disconnectGate: "gate", disconnect: { "job-end": { body: { success: true, data: { connected: false, session: "job-end", cloudSessionId: "cs-old", released: true, charge: { status: "final", usd: 0.01 } } } } } })
  const first = runtime.release("job-end", "requested")
  for (let i = 0; i < 80; i++) { if ((await invocations()).some((args) => args[0] === "disconnect" && args.includes("job-end"))) break; await sleep(25) }
  await fsp.writeFile(file, JSON.stringify({ ...original, released: true, releasedAt: new Date().toISOString(), releaseReason: "deadline", closedBy: "deadline" }))
  await fsp.writeFile(file, JSON.stringify({ ...original, cloudSessionId: "cs-new", createdAt: new Date(Date.parse(original.createdAt) + 1000).toISOString(), ownerSessionID: "ses_other", released: false }))
  const ending = runtime.releaseSession("ses_other", "session_ended")
  await sleep(80)
  await control({ disconnect: { "job-end": { body: { success: true, data: { connected: false, session: "job-end", cloudSessionId: "cs-new", released: true, charge: { status: "final", usd: 0.03 } } } } } })
  await fsp.writeFile(path.join(stateDir, "gate"), "go")
  await Promise.all([first, ending])
  const latest = JSON.parse(await fsp.readFile(file, "utf8"))
  assert.equal(latest.released, true)
  assert.equal(latest.cloudSessionId, "cs-new")
  assert.equal(latest.charge.usd, 0.03)
  assert.equal(latest.releaseReason, "session_ended")
  const calls = (await invocations()).filter((args) => args[0] === "disconnect" && args.includes("job-end"))
  assert.equal(calls.length, 2)
})

test("a release retry stops when the name has been reused", async (t) => {
  const { call, signIn, control, stateDir, invocations } = await setup(t)
  await signIn()
  await call("device_router", { action: "rent", name: "job-retry-reuse", max_usd: "0.30", minutes: 5 })
  const file = path.join(stateDir, "rentals", "job-retry-reuse.json")
  const original = JSON.parse(await fsp.readFile(file, "utf8"))
  await control({ disconnectGate: "gate", disconnect: { "job-retry-reuse": { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "Provider unreachable.", retryable: true } } } } })
  const pending = call("device_router", { action: "release", name: "job-retry-reuse" })
  for (let i = 0; i < 80; i++) { if ((await invocations()).some((args) => args[0] === "disconnect" && args.includes("job-retry-reuse"))) break; await sleep(25) }
  await fsp.writeFile(file, JSON.stringify({ ...original, released: true, releasedAt: new Date().toISOString(), releaseReason: "deadline", closedBy: "deadline" }))
  await fsp.writeFile(file, JSON.stringify({ ...original, cloudSessionId: "cs-new", createdAt: new Date(Date.parse(original.createdAt) + 1000).toISOString(), ownerSessionID: "ses_other", released: false }))
  await fsp.writeFile(path.join(stateDir, "gate"), "go")
  const result = await pending
  assert.equal(result.output.ok, false)
  const latest = JSON.parse(await fsp.readFile(file, "utf8"))
  assert.equal(latest.released, false)
  assert.equal(latest.cloudSessionId, "cs-new")
  assert.equal(latest.ownerSessionID, "ses_other")
  const calls = (await invocations()).filter((args) => args[0] === "disconnect" && args.includes("job-retry-reuse"))
  assert.equal(calls.length, 1)
})

test("a rental name cannot be reused while its release is still running", async (t) => {
  const { call, signIn, control, stateDir, invocations } = await setup(t)
  await signIn()
  await call("device_router", { action: "rent", name: "job-wait", max_usd: "0.30", minutes: 5 })
  await control({ disconnectGate: "gate" })
  const pending = call("device_router", { action: "release", name: "job-wait" })
  for (let i = 0; i < 80; i++) { if ((await invocations()).some((args) => args[0] === "disconnect" && args.includes("job-wait"))) break; await sleep(25) }
  const blocked = await call("device_router", { action: "rent", name: "job-wait", max_usd: "0.30", minutes: 5 })
  assert.equal(blocked.output.ok, false)
  assert.equal(blocked.output.status, "already_renting")
  assert.match(blocked.output.message, /still being returned/)
  let connects = (await invocations()).filter((args) => args[0] === "connect" && args[1] === "cloud")
  assert.equal(connects.length, 1)
  await fsp.writeFile(path.join(stateDir, "gate"), "go")
  assert.equal((await pending).output.ok, true)
  const released = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-wait.json"), "utf8"))
  assert.equal(released.released, true)
  await control({})
  const again = await call("device_router", { action: "rent", name: "job-wait", max_usd: "0.30", minutes: 5 })
  assert.equal(again.output.ok, true)
  connects = (await invocations()).filter((args) => args[0] === "connect" && args[1] === "cloud")
  assert.equal(connects.length, 2)
})

test("a release result from another boot cannot close a rental with the same name and creation time", async (t) => {
  const { runtime, stateDir } = await setup(t)
  const entry = { name: "job-boot", cloudSessionId: null, platform: "ios", minutes: 5, maxUsd: 0.3, createdAt: new Date().toISOString(), deadlineAt: new Date(Date.now() + 5 * 60000).toISOString(), bootId: "boot-old", released: false }
  await fsp.mkdir(path.join(stateDir, "rentals"), { recursive: true })
  const file = path.join(stateDir, "rentals", "job-boot.json")
  await fsp.writeFile(file, JSON.stringify({ ...entry, cloudSessionId: "cs-new", bootId: "boot-new" }))
  await runtime.finishEntry(entry, "requested", { charge: { status: "final", usd: 0.05 }, cloudSessionId: "cs-old" })
  const latest = JSON.parse(await fsp.readFile(file, "utf8"))
  assert.equal(latest.released, false)
  assert.equal(latest.cloudSessionId, "cs-new")
  assert.equal(latest.charge, undefined)
  assert.equal(latest.bootId, "boot-new")
})

test("an abandoned runtime installation lock is cleared so installation can be retried", async (t) => {
  const root = await fsp.mkdtemp(path.join(os.tmpdir(), "dr-lock-"))
  t.after(() => fsp.rm(root, { recursive: true, force: true }))
  const bin = path.join(root, "bin"), stateDir = path.join(root, "state")
  await fsp.mkdir(bin, { recursive: true })
  await fsp.writeFile(path.join(bin, "npm"), '#!/bin/sh\nprefix=""\nwhile [ $# -gt 0 ]; do if [ "$1" = "--prefix" ]; then prefix="$2"; shift 2; else shift; fi; done\nmkdir -p "$prefix/node_modules/agent-device/bin"\nprintf "process.exit(0)\\n" > "$prefix/node_modules/agent-device/bin/agent-device.mjs"\n', { mode: 0o755 })
  const runtime = new DeviceRouter({ stateDir, env: { PATH: bin + ":" + process.env.PATH } })
  const runtimeDir = path.join(stateDir, "runtime")
  const lock = path.join(runtimeDir, ".install-lock")
  await fsp.mkdir(lock, { recursive: true })
  await fsp.writeFile(path.join(lock, "owner.json"), JSON.stringify({ pid: 2147483646, startedAt: Date.now() }))
  const cli = await runtime.ensureRuntime()
  assert.equal(cli, path.join(runtimeDir, "node_modules", "agent-device", "bin", "agent-device.mjs"))
  assert.equal(fs.existsSync(lock), false)
  assert.equal(fs.existsSync(path.join(runtimeDir, "ready.json")), true)
})

test("a watchdog for an old boot leaves the new server's rentals alone", async (t) => {
  const root = await fsp.mkdtemp(path.join(os.tmpdir(), "dr-watch-boot-"))
  t.after(() => fsp.rm(root, { recursive: true, force: true }))
  const stateDir = path.join(root, "state"), journalDir = path.join(stateDir, "rentals"), cli = path.join(root, "fake-cli.mjs")
  await fsp.mkdir(journalDir, { recursive: true })
  await fsp.writeFile(cli, FAKE_CLI)
  const dead = spawn(process.execPath, ["-e", ""])
  await new Promise((resolve) => dead.on("close", resolve))
  const deadlineAt = new Date(Date.now() + 5 * 60000).toISOString()
  const oldFile = path.join(journalDir, "old-boot-job.json"), newFile = path.join(journalDir, "new-boot-job.json")
  await fsp.writeFile(oldFile, JSON.stringify({ name: "old-boot-job", cloudSessionId: "cs-old", createdAt: new Date().toISOString(), deadlineAt, minutes: 5, maxUsd: 0.3, bootId: "boot-old", released: false }))
  await fsp.writeFile(newFile, JSON.stringify({ name: "new-boot-job", cloudSessionId: "cs-new", createdAt: new Date().toISOString(), deadlineAt, minutes: 5, maxUsd: 0.3, bootId: "boot-new", released: false }))
  const watchdog = path.join(HERE, "watchdog.mjs")
  const child = spawn(process.execPath, [watchdog, stateDir, String(dead.pid), cli, JSON.stringify({ cloudBaseUrl: "http://127.0.0.1:9" }), "boot-old"], { env: { ...process.env, AGENT_DEVICE_STATE_DIR: path.join(stateDir, "agent-state"), AGENT_DEVICE_HOME: path.join(stateDir, "agent-home") }, stdio: "ignore" })
  t.after(() => { try { child.kill("SIGTERM") } catch {} })
  let oldEntry = null
  for (let i = 0; i < 80; i++) {
    oldEntry = JSON.parse(await fsp.readFile(oldFile, "utf8"))
    if (oldEntry.released) break
    await sleep(100)
  }
  await sleep(300)
  assert.equal(oldEntry.released, true)
  assert.equal(oldEntry.releaseReason, "server_stopped")
  const newEntry = JSON.parse(await fsp.readFile(newFile, "utf8"))
  assert.equal(newEntry.released, false)
})

test("a new boot's watchdog runs alongside an old boot's watchdog lock", async (t) => {
  const root = await fsp.mkdtemp(path.join(os.tmpdir(), "dr-watch-lock-"))
  t.after(() => fsp.rm(root, { recursive: true, force: true }))
  const stateDir = path.join(root, "state"), journalDir = path.join(stateDir, "rentals"), cli = path.join(root, "fake-cli.mjs")
  await fsp.mkdir(journalDir, { recursive: true })
  await fsp.writeFile(cli, FAKE_CLI)
  await fsp.mkdir(path.join(stateDir, "watchdog-boot-old.lock"), { recursive: true })
  await fsp.writeFile(path.join(stateDir, "watchdog-boot-old.lock", "pid"), String(process.pid))
  const file = path.join(journalDir, "new-lock-job.json")
  await fsp.writeFile(file, JSON.stringify({ name: "new-lock-job", cloudSessionId: "cs-new-lock", createdAt: new Date().toISOString(), deadlineAt: new Date(Date.now() + 300).toISOString(), minutes: 5, maxUsd: 0.3, bootId: "boot-new", released: false }))
  const watchdog = path.join(HERE, "watchdog.mjs")
  const child = spawn(process.execPath, [watchdog, stateDir, String(process.pid), cli, JSON.stringify({ cloudBaseUrl: "http://127.0.0.1:9" }), "boot-new"], { env: { ...process.env, AGENT_DEVICE_STATE_DIR: path.join(stateDir, "agent-state"), AGENT_DEVICE_HOME: path.join(stateDir, "agent-home") }, stdio: "ignore" })
  t.after(() => { try { child.kill("SIGTERM") } catch {} })
  let entry = null
  for (let i = 0; i < 80; i++) {
    entry = JSON.parse(await fsp.readFile(file, "utf8"))
    if (entry.released) break
    await sleep(100)
  }
  assert.equal(entry.released, true)
  assert.equal(entry.closedBy, "confirmed")
})

test("the watchdog does not close a replacement rental that reused the name", async (t) => {
  const root = await fsp.mkdtemp(path.join(os.tmpdir(), "dr-watch-reuse-"))
  t.after(() => fsp.rm(root, { recursive: true, force: true }))
  const stateDir = path.join(root, "state"), journalDir = path.join(stateDir, "rentals"), cli = path.join(root, "gated-cli.mjs")
  await fsp.mkdir(journalDir, { recursive: true })
  await fsp.writeFile(cli, 'import fs from "node:fs"; import path from "node:path"; const gate = path.join(path.dirname(process.env.AGENT_DEVICE_STATE_DIR), "gate"); const until = Date.now() + 8000; while (!fs.existsSync(gate) && Date.now() < until) await new Promise(r => setTimeout(r, 25)); process.stdout.write(JSON.stringify({ success: true, data: { connected: false, session: "reuse-job", cloudSessionId: "cs-old", released: true, charge: { status: "final", usd: 0.03 } } }));')
  const dead = spawn(process.execPath, ["-e", ""])
  await new Promise((resolve) => dead.on("close", resolve))
  const file = path.join(journalDir, "reuse-job.json")
  const oldEntry = { name: "reuse-job", cloudSessionId: "cs-old", createdAt: new Date(Date.now() - 60000).toISOString(), deadlineAt: new Date(Date.now() + 5 * 60000).toISOString(), minutes: 5, maxUsd: 0.3, bootId: "boot-old", released: false }
  const newEntry = { name: "reuse-job", cloudSessionId: "cs-new", createdAt: new Date().toISOString(), deadlineAt: new Date(Date.now() + 5 * 60000).toISOString(), minutes: 5, maxUsd: 0.3, bootId: "boot-new", released: false }
  await fsp.writeFile(file, JSON.stringify(oldEntry))
  const watchdog = path.join(HERE, "watchdog.mjs")
  const child = spawn(process.execPath, [watchdog, stateDir, String(dead.pid), cli, JSON.stringify({ cloudBaseUrl: "http://127.0.0.1:9" }), "boot-old"], { env: { ...process.env, AGENT_DEVICE_STATE_DIR: path.join(stateDir, "agent-state"), AGENT_DEVICE_HOME: path.join(stateDir, "agent-home") }, stdio: "ignore" })
  t.after(() => { try { child.kill("SIGTERM") } catch {} })
  await sleep(300)
  await fsp.writeFile(file, JSON.stringify(newEntry))
  await fsp.writeFile(path.join(stateDir, "gate"), "go")
  await sleep(700)
  const latest = JSON.parse(await fsp.readFile(file, "utf8"))
  assert.equal(latest.released, false)
  assert.equal(latest.cloudSessionId, "cs-new")
  assert.equal(latest.bootId, "boot-new")
})

test("signing out cancels a pending browser sign-in and keeps it signed out", async (t) => {
  const { runtime, methods, cloud } = await setup(t)
  cloud.pending = 0
  let openWrite
  const gate = new Promise((resolve) => { openWrite = resolve })
  const originalWrite = runtime.writeSession.bind(runtime)
  runtime.writeSession = async (...args) => { await gate; return originalWrite(...args) }
  const method = methods.get(INTEGRATION_ID + ":" + METHOD_ID)
  const started = await method.authorize({})
  await sleep(30)
  await runtime.signOut()
  openWrite()
  const settled = await started.callback.then(() => "ok", () => "error")
  await sleep(50)
  assert.equal(settled, "error")
  assert.equal(fs.existsSync(runtime.sessionFile), false)
  assert.equal(runtime.session().signedIn, false)
})

test("a timed-out rent keeps a recovery journal when cleanup isn't confirmed", async (t) => {
  const { call, signIn, control, stateDir } = await setup(t)
  await signIn()
  await control({
    connectDelayMs: 1500,
    disconnect: { "job-slow": { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "Provider unreachable." } } } },
  })
  const slow = await call("device_router", { action: "rent", name: "job-slow", max_usd: "0.30", minutes: 5 }, { signal: AbortSignal.timeout(150) })
  assert.equal(slow.output.ok, false)
  assert.equal(slow.output.rental.name, "job-slow")
  assert.equal(slow.output.rental.creationUnconfirmed, true)
  assert.match(slow.output.message, /may still be creating job-slow/)
  const entry = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-slow.json"), "utf8"))
  assert.equal(entry.released, false)
  assert.equal(entry.creationUnconfirmed, true)
  assert.equal(entry.releasePending.reason, "creation_unconfirmed")
  assert.equal(entry.deadlineAt, slow.output.rental.deadlineAt)
  const status = await call("device_router", { action: "status" })
  assert.ok(status.output.active.some((row) => row.name === "job-slow"))
  await control({ disconnect: { "job-slow": { code: 0, body: { success: true, data: { connected: false, session: "job-slow", cloudSessionId: "cs-job-slow", released: true, charge: { status: "final", usd: 0.02 } } } } } })
  const released = await call("device_router", { action: "release", name: "job-slow" })
  assert.equal(released.output.ok, true)
  assert.equal(released.output.charge.usd, 0.02)
})

test("signing out waits for an in-flight rent and returns the device it created", async (t) => {
  const { runtime, call, signIn, stateDir } = await setup(t)
  await signIn()
  let openConnect
  const gate = new Promise((resolve) => { openConnect = resolve })
  const originalCli = runtime.cli.bind(runtime)
  runtime.cli = async (args, options) => {
    if (args[0] === "connect" && args[1] === "cloud" && !args.includes("list")) {
      await gate
      return { code: 0, stdout: JSON.stringify({ success: true, data: { connected: true, session: "job-late", cloudSessionId: "cs-job-late", vendor: "revyl", ready: true, deadlineAt: new Date(Date.now() + 5 * 60000).toISOString() } }), stderr: "", elapsedMs: 10 }
    }
    return originalCli(args, options)
  }
  const renting = call("device_router", { action: "rent", name: "job-late", max_usd: "0.30", minutes: 5 })
  await sleep(30)
  const signingOut = runtime.signOut()
  await sleep(30)
  openConnect()
  const [rentResult, out] = await Promise.all([renting, signingOut])
  assert.equal(rentResult.output.ok, true)
  assert.deepEqual(out.open, [])
  const entry = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-late.json"), "utf8"))
  assert.equal(entry.released, true)
  assert.equal(entry.releaseReason, "signed_out")
  assert.equal(entry.releaseConfirmed, true)
  assert.equal(runtime.session().signedIn, false)
  const after = await runtime.rent({ name: "job-after", minutes: 5, max_usd: "0.30" })
  assert.equal(after.status, "signed_out")
})

test("startup sweep starts a recovery watchdog when stale rentals stay unreleased", async (t) => {
  const { runtime, signIn, control, stateDir } = await setup(t)
  await signIn()
  runtime.bootId = "boot-new"
  await fsp.mkdir(path.join(stateDir, "rentals"), { recursive: true })
  await fsp.writeFile(path.join(stateDir, "rentals", "stale-open.json"), JSON.stringify({ name: "stale-open", cloudSessionId: "cs-stale-open", createdAt: new Date().toISOString(), deadlineAt: new Date(Date.now() + 5 * 60000).toISOString(), minutes: 5, maxUsd: 0.3, bootId: "boot-old", released: false }))
  await control({
    disconnect: { "stale-open": { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "Provider unreachable." } } } },
    disconnectAll: { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "Provider unreachable." } } },
  })
  const calls = []
  runtime.startWatchdog = async (options) => { calls.push(options ?? {}) }
  await runtime.sweepOnStartup()
  assert.deepEqual(calls, [{ recovery: true, boots: ["boot-old"] }])
  const row = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "stale-open.json"), "utf8"))
  assert.equal(row.released, false)
})

test("the recovery watchdog retries stale rentals before their deadline and closes them when it passes", async (t) => {
  const root = await fsp.mkdtemp(path.join(os.tmpdir(), "dr-watch-recover-"))
  t.after(() => fsp.rm(root, { recursive: true, force: true }))
  const stateDir = path.join(root, "state"), journalDir = path.join(stateDir, "rentals"), cli = path.join(root, "fake-cli.mjs")
  await fsp.mkdir(journalDir, { recursive: true })
  await fsp.writeFile(cli, FAKE_CLI)
  const future = new Date(Date.now() + 5 * 60000).toISOString()
  const oldRetry = path.join(journalDir, "old-retry.json"), oldDue = path.join(journalDir, "old-due.json"), newJob = path.join(journalDir, "new-job.json")
  await fsp.writeFile(oldRetry, JSON.stringify({ name: "old-retry", cloudSessionId: "cs-old-retry", createdAt: new Date().toISOString(), deadlineAt: future, minutes: 5, maxUsd: 0.3, bootId: "boot-old", released: false }))
  await fsp.writeFile(oldDue, JSON.stringify({ name: "old-due", cloudSessionId: "cs-old-due", createdAt: new Date().toISOString(), deadlineAt: new Date(Date.now() - 1000).toISOString(), minutes: 5, maxUsd: 0.3, bootId: "boot-old", released: false }))
  await fsp.writeFile(newJob, JSON.stringify({ name: "new-job", cloudSessionId: "cs-new-job", createdAt: new Date().toISOString(), deadlineAt: future, minutes: 5, maxUsd: 0.3, bootId: "boot-c", released: false }))
  const failing = { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "Provider unreachable." } } }
  await fsp.writeFile(path.join(stateDir, "fake-control.json"), JSON.stringify({ disconnect: { "old-retry": failing, "old-due": failing } }))
  const watchdog = path.join(HERE, "watchdog.mjs")
  const child = spawn(process.execPath, [watchdog, stateDir, String(process.pid), cli, JSON.stringify({ cloudBaseUrl: "http://127.0.0.1:9" }), "recovery:" + JSON.stringify({ current: "boot-new", boots: ["boot-old"] })], { env: { ...process.env, AGENT_DEVICE_STATE_DIR: path.join(stateDir, "agent-state"), AGENT_DEVICE_HOME: path.join(stateDir, "agent-home") }, stdio: "ignore" })
  t.after(() => { try { child.kill("SIGTERM") } catch {} })
  let due = null
  for (let i = 0; i < 60; i++) {
    due = JSON.parse(await fsp.readFile(oldDue, "utf8"))
    if (due.released) break
    await sleep(100)
  }
  assert.equal(due.released, true)
  assert.equal(due.closedBy, "deadline")
  assert.equal(JSON.parse(await fsp.readFile(oldRetry, "utf8")).released, false)
  await fsp.writeFile(path.join(stateDir, "fake-control.json"), JSON.stringify({}))
  let retried = null
  for (let i = 0; i < 100; i++) {
    retried = JSON.parse(await fsp.readFile(oldRetry, "utf8"))
    if (retried.released) break
    await sleep(100)
  }
  assert.equal(retried.released, true)
  assert.equal(retried.closedBy, "confirmed")
  assert.equal(retried.releaseReason, "server_restarted")
  assert.equal(JSON.parse(await fsp.readFile(newJob, "utf8")).released, false)
})

test("ending a conversation waits for its in-flight rent and returns the device", async (t) => {
  const { runtime, call, signIn, stateDir } = await setup(t)
  await signIn()
  let openConnect
  const gate = new Promise((resolve) => { openConnect = resolve })
  const originalCli = runtime.cli.bind(runtime)
  runtime.cli = async (args, options) => {
    if (args[0] === "connect" && args[1] === "cloud" && !args.includes("list")) {
      await gate
      return { code: 0, stdout: JSON.stringify({ success: true, data: { connected: true, session: "job-chat", cloudSessionId: "cs-job-chat", vendor: "revyl", ready: true, deadlineAt: new Date(Date.now() + 5 * 60000).toISOString() } }), stderr: "", elapsedMs: 10 }
    }
    return originalCli(args, options)
  }
  const renting = call("device_router", { action: "rent", name: "job-chat", max_usd: "0.30", minutes: 5 })
  await sleep(30)
  const ending = runtime.releaseSession("ses_main", "session_ended")
  await sleep(30)
  openConnect()
  const [rentResult] = await Promise.all([renting, ending])
  assert.equal(rentResult.output.ok, true)
  const entry = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-chat.json"), "utf8"))
  assert.equal(entry.released, true)
  assert.equal(entry.releaseReason, "session_ended")
  assert.equal(entry.releaseConfirmed, true)
})

test("a second rent for a name that is still connecting is refused before reaching the CLI", async (t) => {
  const { runtime, call, signIn, stateDir, invocations } = await setup(t)
  await signIn()
  let openConnect
  const gate = new Promise((resolve) => { openConnect = resolve })
  const originalCli = runtime.cli.bind(runtime)
  let connects = 0
  runtime.cli = async (args, options) => {
    if (args[0] === "connect" && args[1] === "cloud" && !args.includes("list")) {
      connects++
      await gate
      return { code: 0, stdout: JSON.stringify({ success: true, data: { connected: true, session: "job-same", cloudSessionId: "cs-job-same", vendor: "revyl", ready: true, deadlineAt: new Date(Date.now() + 5 * 60000).toISOString() } }), stderr: "", elapsedMs: 10 }
    }
    return originalCli(args, options)
  }
  const first = call("device_router", { action: "rent", name: "job-same", max_usd: "0.30", minutes: 5 })
  await sleep(30)
  const second = await call("device_router", { action: "rent", name: "job-same", max_usd: "0.30", minutes: 5 })
  assert.equal(second.output.ok, false)
  assert.equal(second.output.status, "already_renting")
  assert.equal(connects, 1)
  openConnect()
  const firstResult = await first
  assert.equal(firstResult.output.ok, true)
  const entry = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-same.json"), "utf8"))
  assert.equal(entry.ownerSessionID, "ses_main")
  const after = await call("device_router", { action: "rent", name: "job-same", max_usd: "0.30", minutes: 5 })
  assert.equal(after.output.status, "already_rented")
})

test("an unconfirmed release marks the rental for watchdog retry and clears it when confirmed", async (t) => {
  const { call, signIn, control, stateDir } = await setup(t)
  await signIn()
  await call("device_router", { action: "rent", name: "job-retry", max_usd: "0.30", minutes: 5 })
  await control({ disconnect: { "job-retry": { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "Provider unreachable." } } } } })
  const failed = await call("device_router", { action: "release", name: "job-retry" })
  assert.equal(failed.output.ok, false)
  let entry = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-retry.json"), "utf8"))
  assert.equal(entry.released, false)
  assert.equal(entry.releasePending.reason, "requested")
  await control({})
  const confirmed = await call("device_router", { action: "release", name: "job-retry" })
  assert.equal(confirmed.output.ok, true)
  entry = JSON.parse(await fsp.readFile(path.join(stateDir, "rentals", "job-retry.json"), "utf8"))
  assert.equal(entry.released, true)
  assert.equal(entry.releasePending, undefined)
})

test("the watchdog retries a failed session cleanup before its deadline without touching active rentals", async (t) => {
  const root = await fsp.mkdtemp(path.join(os.tmpdir(), "dr-watch-pending-"))
  t.after(() => fsp.rm(root, { recursive: true, force: true }))
  const stateDir = path.join(root, "state"), journalDir = path.join(stateDir, "rentals"), cli = path.join(root, "fake-cli.mjs")
  await fsp.mkdir(journalDir, { recursive: true })
  await fsp.writeFile(cli, FAKE_CLI)
  const future = new Date(Date.now() + 5 * 60000).toISOString()
  const pendingFile = path.join(journalDir, "pending-job.json"), activeFile = path.join(journalDir, "active-job.json")
  await fsp.writeFile(pendingFile, JSON.stringify({ name: "pending-job", cloudSessionId: "cs-pending", createdAt: new Date().toISOString(), deadlineAt: future, minutes: 5, maxUsd: 0.3, bootId: "boot-1", released: false, releasePending: { reason: "session_ended", at: new Date().toISOString() } }))
  await fsp.writeFile(activeFile, JSON.stringify({ name: "active-job", cloudSessionId: "cs-active", createdAt: new Date().toISOString(), deadlineAt: future, minutes: 5, maxUsd: 0.3, bootId: "boot-1", released: false }))
  const failing = { code: 1, body: { success: false, error: { code: "COMMAND_FAILED", message: "Provider unreachable." } } }
  await fsp.writeFile(path.join(stateDir, "fake-control.json"), JSON.stringify({ disconnect: { "pending-job": failing, "active-job": failing } }))
  const watchdog = path.join(HERE, "watchdog.mjs")
  const child = spawn(process.execPath, [watchdog, stateDir, String(process.pid), cli, JSON.stringify({ cloudBaseUrl: "http://127.0.0.1:9" }), "boot-1"], { env: { ...process.env, AGENT_DEVICE_STATE_DIR: path.join(stateDir, "agent-state"), AGENT_DEVICE_HOME: path.join(stateDir, "agent-home") }, stdio: "ignore" })
  t.after(() => { try { child.kill("SIGTERM") } catch {} })
  await sleep(500)
  assert.equal(JSON.parse(await fsp.readFile(pendingFile, "utf8")).released, false)
  assert.equal(JSON.parse(await fsp.readFile(activeFile, "utf8")).released, false)
  await fsp.writeFile(path.join(stateDir, "fake-control.json"), JSON.stringify({}))
  let entry = null
  for (let i = 0; i < 90; i++) {
    entry = JSON.parse(await fsp.readFile(pendingFile, "utf8"))
    if (entry.released) break
    await sleep(100)
  }
  assert.equal(entry.released, true)
  assert.equal(entry.closedBy, "confirmed")
  assert.equal(entry.releaseReason, "session_ended")
  assert.equal(JSON.parse(await fsp.readFile(activeFile, "utf8")).released, false)
})

test("date label shows when the sign-in ends", () => {
  assert.equal(dateLabel(Date.parse("2027-03-31T00:12:51.032Z")), "Signed in until 31 Mar 2027")
})
