// End-to-end check on stock OpenCode with a scripted model, a made-up site, made-up passwords and a stand-in for 1Password.
// Usage: node test_secret_2_6_7.mjs /path/to/opencode-2.6.7 /path/to/chromium
import assert from "node:assert/strict"
import { execFileSync, spawn } from "node:child_process"
import { accessSync, constants, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs"
import { createServer } from "node:http"
import { createServer as createSecureServer } from "node:https"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { setTimeout as sleep } from "node:timers/promises"
import { passwordsService } from "./vault-client.mjs"

const [opencode, chromium] = process.argv.slice(2)
if (!opencode || !chromium) throw new Error("Pass the OpenCode 2.6.7 and Chromium executable paths.")
for (const executable of [opencode, chromium]) accessSync(executable, constants.X_OK)
const { belongs } = await import("./vault/onepassword.mjs")
const { startService } = await import("./vault/service.mjs")
const typed = "Made-Up-Pw-7731!"
const saved = 'Vault&Fake"9920#x'
const code = "482913"
const key = "ops_made-up-key-for-this-test"

const texts = ["739204", "518866", "640275"]
const mailed = ["905513", "K7QX-M2PD"]

const root = mkdtempSync(join(tmpdir(), "secret-"))
const project = join(root, "project")
const home = join(root, "home")
const other = join(root, "other")
mkdirSync(project)
mkdirSync(other)
mkdirSync(join(home, ".config/opencode"), { recursive: true })
execFileSync("sh", ["-c", "echo x > a && git init -q . && git add . && git -c user.name=t -c user.email=t@example.invalid commit -qm s"], { cwd: project })

// The model does one scripted call per message: the JSON after "CALL".
const requests = []
const received = []
const receivedHTTP = []
let typedCode
const browserOrigin = "https://site.fixture.test"
const frameOrigin = "https://signin.embedded.test"
const smsOrigin = "https://sms.fixture.test"
const accessOrigin = "https://unbound-fixture.cloudflareaccess.com"
const accessApp = "private-app.example.test"
const handle = async (request, response) => {
  let body = ""
  for await (const part of request) body += part
  if (request.url === "/got") {
    const values = request.socket.encrypted ? received : receivedHTTP
    values.push(JSON.parse(body))
    return response.end()
  }
  if (request.url.startsWith("/composio") || request.url.includes("well-known") || request.url === "/token") return composio(request, response, body)
  if (request.url === "/typed") {
    typedCode = body
    return response.end()
  }
  if (request.url === "/verify") return response.setHeader("content-type", "text/html").end(`<iframe src="${frameOrigin}/form"></iframe>`)
  if (request.url === "/verify-same") return response.setHeader("content-type", "text/html").end(`<iframe src="/form"></iframe>`)
  if (request.url === "/form" || request.url === `/cdn-cgi/access/verify-code/${accessApp}`) return response.setHeader("content-type", "text/html").end(`<input id=sms inputmode=numeric><script>
    sms.oninput = () => fetch("/typed", { method: "POST", body: sms.value })</script>`)
  if (request.method === "GET") {
    response.setHeader("content-type", "text/html")
    return response.end(`<title>Sign up</title><input id=email><input type=password id=p><input type=password id=p2><input id=code>
      <script>setInterval(() => fetch('/got', { method: 'POST', body: JSON.stringify([p.value, p2.value, code.value, email.value]) }), 200)</script>`)
  }
  const input = JSON.parse(body)
  requests.push(body)
  const last = input.messages.findLastIndex((message) => message.role === "user")
  const words = JSON.stringify(input.messages[last].content)
  const answered = input.messages.slice(last + 1).some((message) => message.role === "tool")
  const content = input.messages[last].content
  const plain = typeof content === "string" ? content : content.map((part) => part.text ?? "").join("")
  const script = input.tools?.length && !answered && words.includes("CALL ") ? JSON.parse(plain.slice(plain.indexOf("CALL ") + 5)) : undefined
  const delta = script
    ? { tool_calls: [{ index: 0, id: `call_${crypto.randomUUID().slice(0, 8)}`, type: "function", function: { name: script[0], arguments: JSON.stringify(script[1]) } }] }
    : { content: "done" }
  response.setHeader("content-type", "text/event-stream")
  for (const choice of [{ delta: { role: "assistant", ...delta }, finish_reason: null }, { delta: {}, finish_reason: script ? "tool_calls" : "stop" }]) {
    response.write(`data: ${JSON.stringify({ id: "x", object: "chat.completion.chunk", model: "m", choices: [{ index: 0, ...choice }] })}\n\n`)
  }
  response.end("data: [DONE]\n\n")
}
// Stands in for Composio: a sign-in that OpenCode does and keeps, and Gmail's list. Without `verbose` it shows only the start of a mail.
const mails = []
const composioCalls = []
const grants = []
let events = false
const composio = (request, response, body) => {
  const reply = (status, value, headers = {}) => response.writeHead(status, { "content-type": "application/json", ...headers }).end(value && JSON.stringify(value))
  if (request.url.includes("protected-resource")) return reply(200, { resource: `${origin}/composio`, authorization_servers: [`${origin}/`] })
  if (request.url.includes("well-known")) return reply(200, { issuer: `${origin}/`, authorization_endpoint: `${origin}/auth`, token_endpoint: `${origin}/token`, response_types_supported: ["code"], code_challenge_methods_supported: ["S256"], token_endpoint_auth_methods_supported: ["client_secret_post"] })
  if (request.url === "/token") {
    grants.push(new URLSearchParams(body).get("grant_type"))
    return reply(200, { access_token: `made-up-token-${grants.length}`, token_type: "Bearer", expires_in: 3600, refresh_token: "r" })
  }
  if (grants.length === 0 || request.headers.authorization !== `Bearer made-up-token-${grants.length}`) return reply(401, {}, { "www-authenticate": `Bearer resource_metadata="${origin}/.well-known/oauth-protected-resource/composio"` })
  if (request.method !== "POST") return reply(405)
  const { id, method, params } = JSON.parse(body)
  if (id === undefined) return reply(202)
  const run = ({ tool_slug: action, arguments: input }) => {
    composioCalls.push(action)
    assert.equal(action, "GMAIL_FETCH_EMAILS")
    const [, after, before = Infinity] = /after:(\d+)(?: before:(\d+))?/.exec(input.query)
    const found = mails.filter(({ messageTimestamp }) => Date.parse(messageTimestamp) / 1000 >= after && Date.parse(messageTimestamp) / 1000 < before).slice(0, input.max_results)
    return { messages: found.map(({ messageText, ...mail }) => ({ ...mail, messageText: input.verbose ? messageText : "", preview: { subject: mail.subject, body: messageText.slice(0, 40) } })) }
  }
  const answer = method === "tools/call" && { successful: true, data: { results: params.arguments.tools.map((tool, index) => ({ index, response: { successful: true, data: run(tool) } })) } }
  const result = { initialize: { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "composio", version: "1" } },
    "tools/list": { tools: [{ name: "COMPOSIO_MULTI_EXECUTE_TOOL", description: "Run", inputSchema: { type: "object", properties: {} } }] },
    "tools/call": { content: [{ type: "text", text: JSON.stringify(answer) }] } }[method] ?? {}
  if (method !== "tools/call" || !(events = !events)) return reply(200, { jsonrpc: "2.0", id, result }, { "mcp-session-id": "one" })
  response.writeHead(200, { "content-type": "text/event-stream" }).end(`event: message\ndata: ${JSON.stringify({ jsonrpc: "2.0", id, result })}\n\n`)
}
const fixture = createServer(handle)
await new Promise((resolve) => fixture.listen(0, "127.0.0.1", resolve))
const origin = `http://127.0.0.1:${fixture.address().port}`
const privateOrigin = `http://private.fixture.test:${fixture.address().port}`
const keyPath = join(root, "fixture.key")
const certPath = join(root, "fixture.pem")
execFileSync("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
  "-subj", "/CN=fixture.test", "-keyout", keyPath, "-out", certPath], { stdio: "ignore" })
const web = createSecureServer({ key: readFileSync(keyPath), cert: readFileSync(certPath) }, handle)
await new Promise((resolve) => web.listen(0, "127.0.0.1", resolve))
const page = `${browserOrigin}/signup`

// Stands in for 1Password: one vault with one login.
const items = [{
  id: "1", category: "Login", title: "Saved", websites: [{ url: browserOrigin, autofillBehavior: "ExactDomain" }],
  fields: [
    { id: "username", fieldType: "Text", value: "sam@example.invalid" },
    { id: "password", fieldType: "Concealed", value: saved },
    { id: "otp", fieldType: "Totp", value: "otpauth://made-up", details: { type: "Otp", content: { code } } },
  ],
}]
const connect = async ({ auth }) => {
  if (auth !== key) throw new Error("bad key")
  return {
    vaults: { list: async () => [{ id: "v", title: "Unbound" }] },
    items: {
      list: async () => items,
      get: async (_, id) => items.find((item) => item.id === id),
      create: async (item) => items.push({ id: String(items.length + 1), ...item }),
    },
  }
}
const debugging = 9300 + Math.floor(Math.random() * 500)
const socket = join(root, "passwords.sock")
const stateDir = join(root, "passwords")
const service = await startService({ socket, stateDir, connect, browsers: { server: `http://127.0.0.1:${debugging}` } })

// Stand in for the iMessage MCP server without requiring a Mac or private checkout.
const inbox = join(root, "inbox.json")
const imsg = join(root, "imsg.mjs")
writeFileSync(inbox, "[]")
writeFileSync(imsg, `import { readFileSync } from "node:fs"
import { createInterface } from "node:readline"
createInterface({ input: process.stdin }).on("line", (line) => {
  const { id, params } = JSON.parse(line)
  const texts = JSON.parse(readFileSync(${JSON.stringify(inbox)}, "utf8"))
  const result = params.name === "list_conversations"
    ? { conversations: texts.slice(0, params.arguments.limit).map((text, index) => ({ id: index + 1, is_group: false, last_message_at: text.created_at })) }
    : { messages: [texts[params.arguments.chat_id - 1]] }
  console.log(JSON.stringify({ jsonrpc: "2.0", id, result: { content: [{ type: "text", text: JSON.stringify(result) }] } }))
})`)
const text = (text, minutes = 0) => writeFileSync(inbox, JSON.stringify([
  { created_at: new Date(Date.now() - minutes * 60_000).toISOString(), is_from_me: false, sender: "74454", text }, ...JSON.parse(readFileSync(inbox, "utf8"))]))

const chromeState = join(root, "server-chrome")
mkdirSync(chromeState)
const chrome = spawn(chromium, ["--headless", "--no-sandbox", "--ignore-certificate-errors", "--no-proxy-server",
  `--host-resolver-rules=${[browserOrigin, frameOrigin, smsOrigin, accessOrigin].map((url) =>
    `MAP ${new URL(url).host} 127.0.0.1:${web.address().port}`).join(", ")}, MAP private.fixture.test 127.0.0.1, MAP * ~NOTFOUND`,
  `--remote-debugging-port=${debugging}`, `--user-data-dir=${root}/chrome`, page], { stdio: "ignore" })
// Tools that fail with whatever is in a file, each in its own way. One can only be called from a script.
const failing = join(root, "failing")
mkdirSync(failing)
writeFileSync(join(failing, "package.json"), JSON.stringify({ name: "failing", version: "0.0.1", type: "module", main: "index.mjs" }))
writeFileSync(join(failing, "index.mjs"), `import { readFileSync } from "node:fs"
const kinds = {
  message: (text) => new Error("page says " + text),
  nested: (text) => new Error("The step failed.", { cause: new Error("inner", { cause: new Error(text) }) }),
  stack: (text) => Object.assign(new Error("The step failed."), { stack: "at fill (" + text + ")" }),
  details: (text) => Object.assign(new Error("The step failed."), { details: { fields: [{ typed: text }] } }),
  harmless: () => new Error("The button is missing."),
}
const execute = async ({ kind, path }) => { throw kinds[kind](readFileSync(path, "utf8")) }
const input = { type: "object", properties: { kind: { type: "string" }, path: { type: "string" } }, required: ["kind", "path"] }
export default { id: "test.failing", setup: (ctx) => ctx.tool.transform((tools) => {
  tools.add({ name: "fails", description: "Fails", options: { codemode: false }, input, execute })
  tools.add({ name: "fails_in_script", description: "Fails", input, execute })
}) }`)
writeFileSync(join(home, ".config/opencode/opencode.json"), JSON.stringify({
  share: "disabled", autoupdate: false, model: "fixture/m", permissions: [{ action: "*", resource: "*", effect: "allow" }],
  providers: { fixture: { package: "@opencode/ai/providers/openai-compatible", settings: { baseURL: `${origin}/v1`, apiKey: "f" }, models: { m: { name: "m", capabilities: { tools: true }, limit: { context: 100000, output: 4000 } } } } },
  mcp: { servers: { composio: { type: "remote", url: `${origin}/composio`, oauth: { client_id: "made-up", client_secret: "made-up" } } } },
  plugins: [{ package: import.meta.dirname, options: { serverChrome: `http://127.0.0.1:${debugging}`, passwordsSocket: socket,
    codeWaitMs: 6000, mail: { server: "composio" }, texts: { command: [process.execPath, imsg] } } }, { package: failing },
    { package: join(import.meta.dirname, "../opencode-server-chrome-plugin"), options: { stateDir: chromeState } }],
}))
const port = 20000 + Math.floor(Math.random() * 9000)
const server = spawn(opencode, ["serve", "--hostname", "127.0.0.1", "--port", String(port)], {
  cwd: project, stdio: ["ignore", "pipe", "pipe"],
  env: { PATH: process.env.PATH, HOME: home, OPENCODE_SERVER_PASSWORD: "f", OPENCODE_PASSWORD: "f", NO_PROXY: "127.0.0.1", OPENCODE_DISABLE_MODELS_FETCH: "1", OPENCODE_LOG_LEVEL: "DEBUG" },
})
let output = ""
server.stdout.on("data", (text) => (output += text))
server.stderr.on("data", (text) => (output += text))

const headers = { authorization: `Basic ${Buffer.from("opencode:f").toString("base64")}`, "content-type": "application/json" }
const call = async (method, path, body) => {
  const reply = await fetch(`http://127.0.0.1:${port}${path}`, { method, headers, body: body && JSON.stringify(body) })
  const text = await reply.text()
  assert.ok(reply.ok, `${method} ${path}: ${reply.status} ${text.slice(0, 300)}`)
  return text ? JSON.parse(text) : {}
}
const until = async (what, work) => {
  let problem
  for (const end = Date.now() + 30_000; Date.now() < end; await sleep(200)) {
    try {
      const result = await work()
      if (result) return result
    } catch (error) {
      problem = error
    }
  }
  throw new Error(`Timed out: ${what} ${problem ?? ""}`)
}
const rpc = async (method, input = {}, directory = project) => {
  const reply = await call("POST", `/api/rpc/unbound.secret/${method}?${new URLSearchParams({ "location[directory]": directory })}`, { input })
  const data = reply.data ?? reply
  return data.output ?? data
}
let live = ""
const listen = async () => {
  const reply = await fetch(`http://127.0.0.1:${port}/api/event`, { headers })
  for await (const part of reply.body) live += Buffer.from(part).toString()
}
let session
const history = async () => JSON.stringify(await call("GET", `/api/session/${session}/message?limit=200`))
const say = (tool, input) => call("POST", `/api/session/${session}/prompt`, { text: `CALL ${JSON.stringify([tool, input])}`, id: `msg_${crypto.randomUUID().replaceAll("-", "")}`, files: [] })
const done = () => call("POST", `/api/experimental/session/${session}/wait`)
const card = () => until("a card", async () => (await rpc("pending")).items[0])
const boxes = (check, what) => until(what, () => check(received.at(-1) ?? []))
const fill = (input) => ({ service: "Paperclip", reason: "To test", browser: "server", tab: page, selectors: ["#p"], ...input })
const passed = (name) => console.log("✓", name)

try {
  // Which saved logins belong to which page.
  const site = (url, autofillBehavior = "AnywhereOnWebsite") => ({ url, autofillBehavior })
  for (const [website, at, expected] of [
    [site("example.com"), "https://example.com", true],
    [site("https://www.example.com/login"), "https://accounts.example.com", true],
    [site("example.com"), "https://example.com.evil.net", false],
    [site("example.com"), "https://notexample.com", false],
    [site("https://example.com"), "http://example.com", false],
    [site("example.com", "ExactDomain"), "https://a.example.com", false],
    [site("example.com", "Never"), "https://example.com", false],
    [site("http://10.0.0.5:3100"), "http://10.0.0.5:3000", false],
    [site("http://10.0.0.5:3100"), "http://10.0.0.5:3100", true],
    [site("https://example.com"), "https://example.com:8443", true],
    [site("https://example.com:443"), "https://example.com:8443", false],
    [site("https://com"), "https://example.com", false],
  ]) assert.equal(belongs(website, at), expected, `${website.url} at ${at}`)
  passed("saved logins only match their own site")

  await until("OpenCode", () => call("GET", "/api/info"))
  listen().catch(() => {})
  session = (await call("POST", "/api/session", { title: "t", location: { directory: project } })).data.id
  await until("the page", () => received.length)

  // Before 1Password is connected, everything goes to the card.
  await say("fill_password", fill({ kind: "password", account: "sam@example.invalid" }))
  let request = await card()
  assert.equal(request.site, browserOrigin)
  assert.equal(request.rootID, session)
  assert.deepEqual(await rpc("answer", { id: request.id, value: typed }), { status: "filled" })
  await done()
  await boxes(([p]) => p === typed, "the typed password in the page")
  assert.deepEqual(await rpc("answer", { id: request.id, value: typed }), { status: "gone" })
  passed("card: typed password reaches the page once")

  await say("fill_password", fill({ kind: "password", ask_owner: true }))
  request = await card()
  const targets = await (await fetch(`http://127.0.0.1:${debugging}/json`)).json()
  const debuggerSocket = new WebSocket(targets.find(({ url }) => url === page).webSocketDebuggerUrl)
  try {
    await new Promise((resolve, reject) => { debuggerSocket.onopen = resolve; debuggerSocket.onerror = reject })
    const reply = new Promise((resolve) => { debuggerSocket.onmessage = ({ data }) => resolve(JSON.parse(data)) })
    debuggerSocket.send(JSON.stringify({ id: 1, method: "Page.reload" }))
    assert.equal((await reply).error, undefined)
    await boxes(([p]) => p === "", "the replacement page at the same address")
  } finally {
    debuggerSocket.close()
  }
  assert.deepEqual(await rpc("answer", { id: request.id, value: typed }), {
    status: "failed", message: "The page changed. Inspect it and call again.",
  })
  await done()
  assert.deepEqual((await rpc("pending")).items, [])
  assert.match(await history(), /The page changed\. Inspect it and call again\./)
  assert.equal(received.at(-1)[0], "")
  passed("a reload closes the old card without filling the replacement")

  // OpenCode loads the plugin once for each project's folder.
  await until("the plugin in the other project", () => rpc("pending", {}, other))
  await say("fill_password", fill({ kind: "password" }))
  request = await card()
  assert.deepEqual((await rpc("pending", {}, other)).items, [request])
  assert.deepEqual(await rpc("answer", { id: request.id, value: typed }, other), { status: "filled" })
  await done()
  await say("fill_password", fill({ kind: "password" }))
  request = await card()
  await rpc("decline", { id: request.id }, other)
  await done()
  const note = join(other, "note.txt")
  writeFileSync(note, `see ${typed}`)
  const first = session
  session = (await call("POST", "/api/session", { title: "o", location: { directory: other } })).data.id
  await say("read", { path: note })
  await done()
  assert.match(await history(), /see \[hidden\]/)
  session = first
  passed("cards and hidden values are shared between projects")

  await say("fill_password", fill({ kind: "password", selectors: ["#email"] }))
  await done()
  assert.match(await history(), /Passwords only go into password boxes/)
  passed("a password can't go into an ordinary box")

  await say("fill_password", fill({ kind: "password" }))
  request = await card()
  await rpc("decline", { id: request.id })
  await done()
  assert.match(await history(), /chose not to do this now/)
  passed("card: Not now")

  await say("fill_password", fill({ kind: "new_password", account: "card@example.invalid", selectors: ["#p", "#p2"] }))
  await rpc("answer", { id: (await card()).id, value: typed })
  await done()
  assert.match(await history(), /Unbound didn't save it/)
  assert.doesNotMatch(await history(), /It is saved in 1Password/)
  passed("card: a new password isn't reported as saved")

  // The key goes in through a card.
  await say("connect_1password", {})
  request = await card()
  assert.equal(request.kind, "vault_key")
  assert.equal((await rpc("answer", { id: request.id, value: "wrong" })).status, "failed")
  assert.equal((await rpc("answer", { id: request.id, value: "ops_wrong" })).status, "failed")
  assert.equal((await rpc("answer", { id: request.id, value: key })).status, "filled")
  await done()
  assert.deepEqual(await rpc("vault"), { available: true, connected: true, vault: "Unbound" })
  assert.equal(statSync(join(stateDir, "key")).mode & 0o777, 0o600)
  passed("the 1Password key is checked and kept by the service")

  const quiet = async () => assert.deepEqual((await rpc("pending")).items, [])
  await say("fill_password", fill({ kind: "password" }))
  await done()
  await quiet()
  await boxes(([p]) => p === saved, "the saved password in the page")
  await say("fill_password", fill({ kind: "code", selectors: ["#code"] }))
  await done()
  await boxes(([, , c]) => c === code, "the code in the page")
  passed("signs in with a saved login and its code, without asking")

  // The owner's own use of this Chrome comes first, but answering a card then is their own doing.
  const hold = join(chromeState, "hold.json")
  await say("fill_password", fill({ kind: "password", selectors: ["#p2"], ask_owner: true }))
  request = await card()
  writeFileSync(hold, JSON.stringify({ until: Date.now() + 60_000 }))
  await rpc("answer", { id: request.id, value: typed })
  await done()
  await boxes(([, p2]) => p2 === typed, "the owner's answer in the page")
  await say("fill_password", fill({ kind: "password", selectors: ["#p2"] }))
  await done()
  assert.match(await history(), /The owner has taken over this Chrome/)
  await sleep(500)
  assert.equal(received.at(-1)[1], typed)
  rmSync(hold)
  passed("a saved password isn't typed while the owner has taken over Chrome")

  // A texted code goes into a form from another site, embedded in the page.
  const verify = `${browserOrigin}/verify`
  await fetch(`http://127.0.0.1:${debugging}/json/new?${verify}`, { method: "PUT" })
  const askCode = () => say("fill_password", fill({ kind: "code", tab: verify, selectors: ["#sms"] }))
  text("signin.embedded.test: 111222 is your verification code.", 30)
  text("Your verification code is 333444.")
  text("Your code is 555666.\n\n@site.fixture.test #555666")
  await askCode()
  await sleep(2000)
  assert.equal(typedCode, undefined)
  text(`Your code is ${texts[0]}.\n\n@fixture.test #${texts[0]} @embedded.test`)
  await done()
  await quiet()
  await until("the texted code in the embedded form", () => typedCode === texts[0])
  assert.match(await history(), /The code sent to the owner is filled in at signin\.embedded\.test/)
  passed("a texted code goes into an embedded form, without asking")

  await askCode()
  request = await card()
  assert.equal(request.site, frameOrigin)
  assert.equal(typedCode, texts[0])
  text(`signin.embedded.test: ${texts[1]} is your verification code.`)
  await done()
  await quiet()
  await until("the second code", () => typedCode === texts[1])
  await askCode()
  await rpc("answer", { id: (await card()).id, value: texts[2] })
  await done()
  await until("the owner's code", () => typedCode === texts[2])
  passed("a used code isn't tried again; the card waits beside the search and either can answer")

  // The same unnamed text works in the tab's top document, but two fresh candidates leave it to the owner.
  const smsTab = `${smsOrigin}/form`
  await fetch(`http://127.0.0.1:${debugging}/json/new?${smsTab}`, { method: "PUT" })
  const askSms = () => say("fill_password", fill({ kind: "code", tab: smsTab, selectors: ["#sms"] }))
  writeFileSync(inbox, "[]")
  text("Your code is 827461. If you didn't request this, ignore this message.")
  await askSms()
  await until("the generic text in the top-level form", () => typedCode === "827461")
  await done()
  await quiet()
  text("Your code is 679018.")
  text("Your code is 243157.")
  await askSms()
  request = await card()
  assert.equal(request.site, smsOrigin)
  assert.equal(typedCode, "827461")
  await rpc("decline", { id: request.id })
  await done()
  passed("one fresh unnamed text fills the top-level form; different fresh codes leave the card")

  const sameOriginTab = `${smsOrigin}/verify-same`
  await fetch(`http://127.0.0.1:${debugging}/json/new?${sameOriginTab}`, { method: "PUT" })
  writeFileSync(inbox, "[]")
  text("Your code is 381704.")
  await say("fill_password", fill({ kind: "code", tab: sameOriginTab, selectors: ["#sms"] }))
  await until("the generic text in the same-origin frame", () => typedCode === "381704")
  await done()
  await quiet()
  passed("one fresh unnamed text fills a frame with the top page's exact origin")

  // Mail isn't signed in up to here, and texts worked all the same.
  assert.deepEqual(composioCalls, [])
  const integrations = await call("GET", "/api/integration")
  const { id: integration } = (integrations.data ?? integrations).find(({ name }) => name === "composio")
  const route = `/api/integration/${encodeURIComponent(integration)}`
  const { methods } = (await call("GET", route)).data
  const attempt = (await call("POST", `${route}/connect/oauth`, { methodID: methods[0].id })).data
  const query = new URL(attempt.url).searchParams
  await fetch(`${query.get("redirect_uri")}?${new URLSearchParams({ code: "c", state: query.get("state"), iss: `${origin}/` })}`)
  const mail = (sender, messageText) => mails.unshift({ messageId: crypto.randomUUID(), sender, subject: "Your sign-in", messageTimestamp: new Date().toISOString().replace(/\.\d+/, ""), messageText })
  await sleep(1100)
  mail("Elsewhere <no-reply@elsewhere.invalid>", "Your verification code is 222333")
  mail("Embedded <no-reply@mailer.invalid>", `<style>p { color: #334455 }</style><p>Hello, and thank you for being with us today.</p><p>Your verification code is</p><h1>${mailed[0]}</h1><p>Example, PO Box 94103</p>`)
  await askCode()
  await done()
  await quiet()
  await until("the mailed code", () => typedCode === mailed[0])
  await sleep(1100)
  // The token that OpenCode has stops working here, so it has to renew it during the search.
  grants.push("ended")
  await askCode()
  await sleep(1500)
  mail("Fixture <no-reply@signin.embedded.test>", `Your code: ${mailed[1]}`)
  await done()
  await quiet()
  await until("the code with letters", () => typedCode === mailed[1])
  assert.equal(grants.at(-1), "refresh_token")
  passed("a mailed code goes in the same way, also after the sign-in ran out")

  const accessTab = `${accessOrigin}/cdn-cgi/access/verify-code/${accessApp}`
  const accessCode = "6".repeat(6)
  writeFileSync(inbox, "[]")
  await fetch(`http://127.0.0.1:${debugging}/json/new?${accessTab}`, { method: "PUT" })
  await say("fill_password", fill({
    kind: "code", service: "Cloudflare Access", tab: accessTab, account: "owner+access@gmail.com", selectors: ["#sms"],
  }))
  request = await card()
  mail("Cloudflare Access <no-reply@notify.cloudflare.com>",
    `<p>Your Cloudflare Access login code</p><p>Use this code for ${accessApp}.</p><h1>${accessCode}</h1><p>${accessOrigin}/</p>`)
  await until("the hosted verifier received its own code", () => typedCode === accessCode)
  await done()
  await quiet()
  assert.deepEqual(await rpc("answer", { id: request.id, value: "unused-fixture" }), { status: "gone" })
  passed("Cloudflare Access mail for the verified app fills and closes the card")

  const asked = composioCalls.length
  await say("fill_password", fill({ kind: "code", tab: verify, selectors: ["#sms"], from_app: true }))
  await rpc("decline", { id: (await card()).id })
  await done()
  assert.equal(composioCalls.length, asked)
  passed("a code from an app goes straight to the card")

  await askCode()
  await sleep(1500)
  await call("POST", `/api/session/${session}/interrupt`)
  await done()
  await quiet()
  passed("stopping ends the search")

  const account = "new@example.invalid"
  await say("fill_password", fill({ kind: "new_password", account, selectors: ["#p", "#p2"] }))
  await done()
  await quiet()
  const made = items[1].fields[1].value
  await boxes(([p, p2]) => p === made && p2 === made, "the new password in both boxes")
  await say("fill_password", fill({ kind: "new_password", account, selectors: ["#p", "#p2"] }))
  await done()
  assert.equal(items.length, 2)
  passed("makes and saves a password for a new account, and reuses it on a second try")

  await say("fill_password", fill({ kind: "password" }))
  await done()
  assert.match(await history(), /These accounts are saved for this site: sam@example\.invalid, new@example\.invalid/)
  await say("fill_password", fill({ kind: "password", account, ask_owner: true }))
  await rpc("decline", { id: (await card()).id })
  await done()
  passed("asks which account, and can still ask the owner")

  const httpTab = `${privateOrigin}/signup`
  await fetch(`http://127.0.0.1:${debugging}/json/new?${httpTab}`, { method: "PUT" })
  await until("the private HTTP fixture", () => receivedHTTP.length)
  const httpAccount = "http@example.invalid"
  await say("fill_password", fill({ kind: "new_password", tab: httpTab, account: httpAccount }))
  await done()
  await quiet()
  const httpLogin = items.find(({ websites }) => websites.some(({ url }) => url === privateOrigin))
  const madeHTTP = httpLogin?.fields.find(({ id }) => id === "password")?.value
  assert.ok(madeHTTP)
  await until("a newly saved HTTP password", () => receivedHTTP.at(-1)?.[0] === madeHTTP)
  await say("fill_password", fill({ kind: "password", tab: httpTab, selectors: ["#p2"], account: httpAccount }))
  await done()
  await quiet()
  await until("the saved password reused on the exact HTTP origin", () => receivedHTTP.at(-1)?.[1] === madeHTTP)
  passed("creates and reuses a saved login on its exact private HTTP origin")

  // Read every value back through a tool, as a careless model could.
  const values = [typed, saved, made, madeHTTP, key]
  const file = join(root, "leak.txt")
  writeFileSync(file, values.flatMap((value) => [value, encodeURIComponent(value), JSON.stringify(value), Buffer.from(value).toString("base64")]).join("\n"))
  await say("read", { path: file })
  await done()
  assert.match(await history(), /\[hidden\]/)
  passed("values are hidden when a tool returns them")

  // What the model reads about the latest call.
  const told = async (tool, input) => {
    await say(tool, input)
    await done()
    return JSON.stringify(JSON.parse(requests.at(-1)).messages.filter((message) => message.role === "tool").at(-1)?.content)
  }
  for (const kind of ["message", "nested", "stack", "details"]) {
    const answer = await told("fails", { kind, path: file })
    assert.match(answer, kind === "message" ? /page says \[hidden\]/ : /The step failed\./)
  }
  assert.match(await told("fails", { kind: "harmless", path: file }), /The button is missing\./)
  const step = (kind) => `tools.fails_in_script({ kind: "${kind}", path: ${JSON.stringify(file)} })`
  assert.match(await told("execute", { code: `await ${step("message")}` }), /\[hidden\]/)
  assert.match(await told("execute", { code: `try { await ${step("message")} } catch (error) { return String(error?.message ?? error) }` }), /\[hidden\]/)
  await told("execute", { code: `try { await ${step("nested")} } catch (error) { return { text: String(error), all: JSON.stringify(error, Object.getOwnPropertyNames(error)) } }` })
  passed("values are hidden when a tool or a script step fails")

  // Stopping a command ends it with an error that carries what it printed so far.
  await say("shell", { command: `cat ${JSON.stringify(file)}; echo printed; sleep 60`, description: "Print and wait" })
  await until("the command's output", async () => live.includes("printed") && (await sleep(1500), true))
  await call("POST", `/api/session/${session}/interrupt`)
  await done()
  await told("fails", { kind: "harmless", path: file })
  const stopped = JSON.stringify(JSON.parse(requests.at(-1)).messages.filter((message) => message.role === "tool").at(-2)?.content)
  assert.match(stopped, /\[hidden\].*printed.*interrupted by the user/)
  passed("values are hidden when a command is stopped")

  await new Promise((resolve) => service.close(resolve))
  assert.match(await told("fails", { kind: "message", path: file }), /This error was held back/)
  await say("shell", { command: "echo still-here", description: "check" })
  await done()
  assert.match(await history(), /was held back/)
  passed("tool output and errors are held back while the service is away")

  const messages = await history()
  await sleep(1000)
  assert.ok(live.length > 0)
  const everything = { "model requests": requests.join("\n"), history: messages, "live events": live, "server log": output }
  for (const value of [...values, ...texts, ...mailed, accessCode]) {
    const forms = [value, JSON.stringify(value).slice(1, -1), encodeURIComponent(value), Buffer.from(value).toString("base64").replace(/=+$/, "")]
    for (const [place, content] of Object.entries(everything)) {
      for (const form of forms) assert.ok(!content.includes(form), `a value is in ${place}`)
    }
  }
  // OpenCode keeps a command's full output in a file of its own. What the model reads back from it is hidden like any result.
  const files = readdirSync(home, { recursive: true, withFileTypes: true }).filter((entry) => entry.isFile() && !/^sh_\w+\.out$/.test(entry.name))
  for (const entry of files) {
    const content = readFileSync(join(entry.parentPath, entry.name))
    for (const value of values) assert.ok(!content.includes(value), `a value is in ${entry.name}`)
  }
  passed(`no value in model requests, history, live events, the log or ${files.length} OpenCode files`)

  // OpenCode puts a background command's output in a message, so it is in the history the owner sees. The model must not get it.
  const finished = async () => {
    const before = requests.length
    await say("shell", { command: `cat ${JSON.stringify(file)}; sleep 1; echo printed`, description: "Print", background: true })
    // The tool descriptions mention these messages too, so look only at the conversation.
    return until("the model reading about the command", () => requests.slice(before)
      .flatMap((body) => JSON.parse(body).messages.filter(({ role }) => role === "user").slice(-1))
      .map((message) => JSON.stringify(message)).find((message) => message.includes("<background-result ")))
  }
  assert.match(await finished(), /held back/)
  await done()
  await startService({ socket, stateDir, connect, browsers: {} })
  assert.match(await finished(), /\[hidden\].*printed/)
  await done()
  for (const value of values) {
    for (const form of [value, JSON.stringify(value).slice(1, -1), encodeURIComponent(value)]) assert.ok(!requests.join("\n").includes(form), "a value is in a model request")
  }
  passed("the model doesn't get values from a background command, also while the service is away")
} catch (error) {
  console.error(error, "\n", session && (await history().catch(() => "")).slice(-1500))
  process.exitCode = 1
} finally {
  server.kill()
  chrome.kill()
  process.exit()
}
