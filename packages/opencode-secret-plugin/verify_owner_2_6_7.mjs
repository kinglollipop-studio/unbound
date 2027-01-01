// Local-only integration fixture: Secret with Role and Message Delete in that order.
// node verify_owner_2_6_7.mjs /path/to/stock-opencode-2.6.7 /path/to/role-1.5.80 /path/to/delete-0.1.0 [path-to-secret-package]
import assert from "node:assert/strict"
import { spawn } from "node:child_process"
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs"
import { createServer } from "node:http"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { setTimeout as sleep } from "node:timers/promises"

const [engine, role, deletion, secrets = import.meta.dirname] = process.argv.slice(2)
if (!deletion) throw new Error("Pass the OpenCode executable, Role package and Message Delete package.")
const root = mkdtempSync(join(tmpdir(), "owner-stock-"))
const home = join(root, "home")
const project = join(root, "project")
const fixture = join(root, "fixture")
const config = join(home, ".config", "opencode")
for (const path of [config, project, fixture]) mkdirSync(path, { recursive: true })
const secret = "fixture-protected-contact-51682"
const owner = { "unbound.owner": true }
const shellFile = join(root, "shell.txt")
writeFileSync(shellFile, `fixture shell ${secret}`)
const listen = (server, path) => new Promise((ready) => path ? server.listen(path, ready) : server.listen(0, "127.0.0.1", ready))
const close = (server) => new Promise((done) => { server.closeAllConnections(); server.close(done) })
const socket = join(root, "vault.sock")
const vault = createServer(async (request, response) => {
  let body = ""
  for await (const chunk of request) body += chunk
  const result = request.url === "/hiding" ? { hiding: true }
    : { texts: JSON.parse(body).texts.map((text) => text.replaceAll(secret, "[hidden]")) }
  response.end(JSON.stringify(result))
})
await listen(vault, socket)

const sent = []
const called = new Set()
let release, holding
const hold = new Promise((started) => { holding = started })
const model = createServer(async (request, response) => {
  let raw = ""
  for await (const chunk of request) raw += chunk
  const input = JSON.parse(raw)
  const session = request.headers["x-opencode-session-id"]
  const last = input.messages.findLast((message) => message.role === "user")
  const words = typeof last?.content === "string" ? last.content : (last?.content ?? []).map((part) => part.text ?? "").join("\n")
  const text = JSON.stringify(input.messages)
  const compaction = text.includes("## Objective") && text.includes("## Requirements")
  sent.push({ session, text, compaction })
  if (words === "Wait for my queued prompt" && !release) await new Promise((done) => { release = done; holding() })
  const answer = compaction ? "## Objective\nA fixture summary." : words.includes("Write the fixture worker report") ? `fixture worker ${secret}` : "A fixture reply."
  const peer = /^Send to (ses_[A-Za-z0-9_-]+)$/.exec(words)?.[1]
  const requested = peer ? ["fixture_peer", { sessionID: peer }] : {
    "Read the fixture tool": ["fixture_tool", {}],
    "Start a background shell": ["shell", { command: `cat ${JSON.stringify(shellFile)}`, description: "Print fixture text", background: true }],
    "Start a fixture worker": ["subagent", { agent: "explore", description: "Write fixture worker report", prompt: "Write the fixture worker report" }],
  }[words]
  const tool = !compaction && requested && !called.has(words) && input.tools?.some(({ function: fn }) => fn.name === requested[0])
  if (tool) called.add(words)
  if (!input.stream) {
    return response.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify({
      id: "fixture", object: "chat.completion", choices: [{ index: 0, message: { role: "assistant", content: answer }, finish_reason: "stop" }],
    }))
  }
  const delta = tool ? {
    tool_calls: [{ index: 0, id: `call_${called.size}`, type: "function",
      function: { name: requested[0], arguments: JSON.stringify(requested[1]) } }],
  } : { content: answer }
  response.setHeader("content-type", "text/event-stream")
  for (const choice of [{ delta: { role: "assistant", ...delta }, finish_reason: null }, { delta: {}, finish_reason: tool ? "tool_calls" : "stop" }])
    response.write(`data: ${JSON.stringify({ id: "fixture", object: "chat.completion.chunk", model: "m", choices: [{ index: 0, ...choice }] })}\n\n`)
  response.end("data: [DONE]\n\n")
})
await listen(model)
const reserved = createServer()
await listen(reserved)
const port = reserved.address().port
await close(reserved)

writeFileSync(join(fixture, "package.json"), JSON.stringify({ name: "owner-fixture", version: "0.0.1", type: "module", main: "index.mjs" }))
writeFileSync(join(fixture, "index.mjs"), `
const input = (properties = {}) => ({ type: "object", properties, required: Object.keys(properties) })
export default { id: "fixture.owner", async setup(ctx) {
  await ctx.tool.transform(tools => {
    tools.add({ name: "fixture_tool", description: "Read a made-up page", input: input(), options: { codemode: false },
      execute: async () => ({ content: ${JSON.stringify(`fixture page ${secret}`)} }) })
    tools.add({ name: "fixture_peer", description: "Call stock cross-session prompt", input: input({ sessionID: { type: "string" } }), options: { codemode: false },
      execute: async ({ sessionID }, call) => {
        const tool = (await ctx.tool.list()).find(({ id }) => id === "opencode_session_prompt")
        if (!tool) throw new Error("Stock cross-session prompt tool not present")
        return tool.execute({ sessionID, text: ${JSON.stringify(`fixture peer ${secret}`)} }, call)
      } })
  })
}}`)
writeFileSync(join(config, "opencode.json"), JSON.stringify({
  share: "disabled", autoupdate: false, model: "fixture/m", permissions: [{ action: "*", resource: "*", effect: "allow" }],
  providers: { fixture: { package: "@opencode/ai/providers/openai-compatible",
    settings: { baseURL: `http://127.0.0.1:${model.address().port}/v1`, apiKey: "fixture" },
    models: { m: { name: "m", capabilities: { tools: true }, limit: { context: 100000, output: 4000 } } } } },
  plugins: [
    { package: resolve(role), options: { base: false, updates: { enabled: false }, overview: false, ledger: false,
      alerts: false, places: false, projects: false, repositories: false, pictures: false, memory: false, approvals: false, finish: false } },
    { package: resolve(secrets), options: { serverChrome: "http://127.0.0.1:1", passwordsSocket: socket } },
    { package: resolve(deletion), options: { origin: `http://127.0.0.1:${port}` } },
    { package: fixture },
  ],
}))
const password = crypto.randomUUID()
const server = spawn(resolve(engine), ["serve", "--hostname", "127.0.0.1", "--port", String(port)], {
  cwd: project,
  env: { PATH: process.env.PATH, HOME: home, OPENCODE_PASSWORD: password, OPENCODE_SERVER_PASSWORD: password,
    OPENCODE_DISABLE_MODELS_FETCH: "1", NO_PROXY: "127.0.0.1", TMPDIR: root },
  stdio: ["ignore", "pipe", "pipe"],
})
let log = ""
for (const stream of [server.stdout, server.stderr]) stream.on("data", (text) => { log += text })
const api = async (method, path, body) => {
  const response = await fetch(`http://127.0.0.1:${port}${path}`, {
    method, headers: { authorization: `Basic ${Buffer.from(`opencode:${password}`).toString("base64")}`, "content-type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body), signal: AbortSignal.timeout(12000),
  })
  const text = await response.text()
  assert.ok(response.ok, `${method} ${path}: ${response.status} ${text.slice(0, 300)}`)
  return text ? JSON.parse(text) : {}
}
async function until(find) {
  for (let n = 0; n < 80; n++) {
    const value = await find()
    if (value) return value
    await sleep(100)
  }
  throw new Error("Fixture timed out.")
}
const path = (id) => `/api/session/${id}`
const msg = () => `msg_${crypto.randomUUID().replaceAll("-", "")}`
const wait = (id) => api("POST", `/api/experimental/session/${id}/wait`)
const rows = async (id) => (await api("GET", `${path(id)}/message?limit=200&order=asc`)).data
const session = async (title) => (await api("POST", "/api/session", { title, location: { directory: project } })).data.id
const say = async (id, text, { metadata = owner, ...input } = {}) => {
  const message = msg()
  await api("POST", `${path(id)}/prompt`, { id: message, text, metadata, ...input })
  await wait(id)
  return message
}
const got = (from, id) => sent.slice(from).filter((entry) => entry.session === id).map(({ text }) => text).join("\n")
const location = new URLSearchParams({ "location[directory]": project })
const rpc = (method, id, input = {}) => api("POST", `/api/rpc/unbound.message-delete/${method}?${location}`, {
  input: { sessionID: id, ...input },
}).then((reply) => reply.data?.output ?? reply.output)

try {
  const info = await until(() => api("GET", "/api/info").catch(() => undefined))
  assert.equal(info.version, "2.6.7")
  assert.equal(info.pid, server.pid)
  const id = await session("Synthetic test")
  const sender = await session("Another synthetic chat")
  const first = await say(id, `Owner first ${secret}`)
  assert.ok(got(0, id).includes(`Owner first ${secret}`))
  const plugins = (await api("GET", `/api/plugin?${location}`)).data
  for (const name of ["unbound-role-selector", "unbound.secret", "unbound.message-delete"]) assert.ok(plugins.some((plugin) => plugin.id === name), name)
  assert.equal((await rpc("list", id)).available, true)

  let from = sent.length
  const withAttachment = await say(id, `Owner with attachment ${secret}`, {
    files: [{ uri: `data:text/plain;base64,${Buffer.from(`fixture attachment ${secret}`).toString("base64")}`, name: "data.txt" }],
  })
  for (const value of [`Owner first ${secret}`, `Owner with attachment ${secret}`, "fixture attachment [hidden]"]) assert.ok(got(from, id).includes(value))
  assert.ok(!got(from, id).includes(`fixture attachment ${secret}`))

  from = sent.length
  await say(id, "Read the fixture tool")
  assert.ok(got(from, id).includes("fixture page [hidden]"))
  assert.ok(!got(from, id).includes(`fixture page ${secret}`))
  await say(sender, `Send to ${id}`)
  await wait(id)
  const peer = (await rows(id)).find((row) => row.metadata?.sessionOrigin?.sessionID === sender)
  assert.equal(peer?.metadata?.["unbound.owner"], undefined)
  assert.ok(got(from, id).includes("fixture peer [hidden]"))

  for (const [command, source] of [["Start a background shell", "shell"], ["Start a fixture worker", "subagent"]]) {
    from = sent.length
    await say(id, command)
    const row = await until(async () => (await rows(id)).find((message) => message.metadata?.source === source))
    assert.equal(row.type, "synthetic")
    assert.equal(row.metadata["unbound.owner"], undefined)
    const name = source === "shell" ? "shell" : "worker"
    await until(() => got(from, id).includes(`fixture ${name} [hidden]`))
    assert.ok(!got(from, id).includes(`fixture ${name} ${secret}`))
  }
  from = sent.length
  await api("POST", `${path(id)}/synthetic`, { text: `fixture automation ${secret}`, metadata: { source: "automation" } })
  await wait(id)
  assert.ok(got(from, id).includes("fixture automation [hidden]"))

  from = sent.length
  await api("POST", `${path(id)}/prompt`, { id: msg(), text: "Wait for my queued prompt", metadata: owner })
  await Promise.race([hold, sleep(10000, undefined, { ref: false }).then(() => { throw new Error("The model didn't hold the turn.") })])
  const queuedID = msg()
  try {
    const pending = await api("POST", `${path(id)}/prompt`, { id: queuedID, text: `Owner queued ${secret}`, delivery: "queue", metadata: owner })
    assert.equal(pending.data.delivery, "queue")
    assert.ok(!(await rows(id)).some((row) => row.id === queuedID))
  } finally { release() }
  await wait(id)
  await until(() => got(from, id).includes(`Owner queued ${secret}`))

  from = sent.length
  await api("POST", `${path(id)}/generate`, { prompt: `fixture generate ${secret}` })
  assert.ok(got(from, id).includes(`Owner queued ${secret}`))
  assert.ok(got(from, id).includes("fixture generate [hidden]"))
  assert.equal((await rpc("delete", id, { messageID: first, revision: 0 })).status, "ok")
  from = sent.length
  await api("POST", `${path(id)}/compact`, {})
  await wait(id)
  const summary = sent.slice(from).find((entry) => entry.compaction)?.text
  assert.ok(summary?.includes(`Owner queued ${secret}`))
  assert.ok(!summary.includes(`Owner first ${secret}`))
  assert.ok(!summary.includes(`fixture peer ${secret}`))
  assert.ok((await rows(id)).some((row) => row.type === "compaction" && row.status === "completed"))
  from = sent.length
  await say(id, `Owner after compaction ${secret}`)
  const checkpoint = got(from, id)
  assert.ok(checkpoint.includes("<conversation-checkpoint>"))
  assert.ok(checkpoint.includes("fixture peer [hidden]"))
  assert.ok(!checkpoint.includes(`fixture peer ${secret}`))
  assert.ok(checkpoint.includes(`Owner after compaction ${secret}`))

  // Check an older marked row imported without part-level metadata, then reload with that row already stored.
  const snapshot = (await api("GET", `/api/experimental/session/${id}/export`)).data
  const old = snapshot.messages.find((row) => row.id === withAttachment)
  const imported = (await api("POST", "/api/experimental/session/import", {
    info: { ...snapshot.info, id: `ses_${crypto.randomUUID().replaceAll("-", "")}` },
    messages: [
      { ...old, id: msg(), text: `Owner imported ${secret}`, metadata: owner },
      { ...old, id: msg(), text: "", metadata: owner, files: old.files.map((file) => ({ ...file, name: "only-a-file.txt" })) },
    ],
  })).data.id
  await api("POST", "/api/location/reload", {})
  from = sent.length
  await say(imported, `Owner after reload ${secret}`)
  assert.ok(got(from, imported).includes(`Owner imported ${secret}`))
  assert.ok(got(from, imported).includes(`Owner after reload ${secret}`))
  assert.ok(got(from, imported).includes("only-a-file.txt"))
  assert.ok(got(from, imported).includes("fixture attachment [hidden]"))
  assert.ok(!got(from, imported).includes(`fixture attachment ${secret}`))
  const fresh = await session()
  await say(fresh, `Owner first title ${secret}`)
  const title = await until(() => sent.find(({ session, text }) => session === fresh && text.includes("Reply with only the title.")))
  assert.ok(title.text.includes("Owner first title [hidden]"))
  console.log("Stock 2.6.7: owner, history, attachments, tool, peer, worker, background, automation, queue, generate, Delete, compaction, reload, title passed.")
} catch (error) {
  writeFileSync(join(root, "server.log"), log)
  writeFileSync(join(root, "fixture.json"), JSON.stringify(sent, null, 2))
  console.error(`Synthetic fixture state: ${root}`)
  throw error
} finally {
  release?.()
  if (server.exitCode === null && server.signalCode === null) {
    const done = new Promise((stop) => server.once("exit", stop))
    server.kill()
    await done
  }
  await Promise.all([close(model), close(vault)])
}
