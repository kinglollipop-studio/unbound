// The plugin against a stand-in for the passwords service, for moments that are hard to hit on a real server.
import assert from "node:assert/strict"
import { mkdtempSync } from "node:fs"
import { createServer } from "node:http"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test from "node:test"
import { hide } from "./hide.mjs"
import { shared } from "./shared.mjs"

const value = "Made-Up-Pw-7731!"
const page = "https://site.invalid/x"

/** A fresh copy of the plugin, as after OpenCode starts. `actions` answer for the service; without them it isn't running. */
let copies = 0
async function load(t, actions, rows = []) {
  const socket = join(mkdtempSync(join(tmpdir(), "hiding-")), "socket")
  const calls = []
  if (actions) {
    const server = createServer(async (request, response) => {
      let body = ""
      for await (const part of request) body += part
      const name = request.url.slice(1)
      const input = JSON.parse(body)
      calls.push([name, input])
      const reply = await actions[name]?.(input)
      response.writeHead(reply ? 200 : 500, { "content-type": "application/json" }).end(JSON.stringify(reply ?? { status: "failed" }))
    })
    await new Promise((resolve) => server.listen(socket, resolve))
    t.after(() => (server.closeAllConnections(), server.close()))
  }
  const hooks = {}
  const tools = {}
  let historyReads = 0
  const hook = async (name, run) => void (hooks[name] = run)
  Object.assign(shared, { vaultUsed: undefined, filling: 0, clean: new Set() })
  const { default: plugin } = await import(`./index.mjs?copy=${copies++}`)
  await plugin.setup({
    options: { serverChrome: "http://127.0.0.1:1", passwordsSocket: socket },
    session: { hook, get: async () => undefined, context: async () => { historyReads++; return rows } },
    tool: { hook, transform: async (change) => change({ add: (tool) => (tools[tool.name] = tool) }) },
    rpc: Object.assign(() => ({ status: async () => ({ heldUntil: null }) }), { register: async () => ({ events: { emit: async () => {} }, dispose: async () => {} }) }),
  })
  const after = async (event) => (await hooks["execute.after"](event), event)
  const request = async (messages, name = "context") => {
    const event = { sessionID: "ses_fixture", system: [{ type: "text", text: "rules" }], messages }
    await hooks[name](event)
    return event.messages
  }
  return { calls, tools, after, request, admit: (event) => hooks.prompt?.(event), reads: () => historyReads }
}
const redact = ({ texts }) => ({ texts: texts.map((text) => text.replaceAll(value, "[hidden]")) })
// OpenCode's own errors take an object.
class ToolError extends Error { constructor({ message }) { super(message) } }
const result = (content) => ({ status: "completed", result: { content } })
const user = (text) => ({ role: "user", content: [{ type: "text", text }] })
const notice = user(`<background-result kind="shell">\n${value}\n</background-result>`)
const read = (message) => message.content[0].text
const owner = (text, metadata = {}) => ({
  ...user(text), id: "msg_owner", metadata: { "unbound.owner": true, ...metadata },
})
const stored = (message, text) => ({ type: "user", id: message.id, metadata: message.metadata, text })

test("a service that didn't answer at first is asked again, and nothing passes unchecked", async (t) => {
  let ready = false
  const { after } = await load(t, { hiding: () => (ready ? { hiding: true } : undefined), redact })
  assert.match((await after(result(value))).result.content, /held back/)
  assert.match((await after({ status: "error", error: new ToolError({ message: value }) })).error.message, /held back/)
  ready = true
  assert.equal((await after(result(`a ${value}`))).result.content, "a [hidden]")
})
test("tools keep working when the service isn't running and never filled anything in", async (t) => {
  const { after } = await load(t)
  assert.equal((await after(result("fine"))).result.content, "fine")
})
test("a service with no values isn't asked about every result", async (t) => {
  const { after, calls } = await load(t, { hiding: () => ({ hiding: false }), redact })
  await after(result("one"))
  await after(result("two"))
  assert.deepEqual(calls.map(([name]) => name), ["hiding"])
})
test("results are checked while a saved password is being typed", async (t) => {
  const typing = Promise.withResolvers()
  const finished = Promise.withResolvers()
  const { after, tools } = await load(t, {
    hiding: () => ({ hiding: false }),
    redact,
    fillBound: async () => (typing.resolve(), await finished.promise, { status: "choose", accounts: ["sam"] }),
  })
  // The page itself isn't needed: only the call to the service matters.
  const real = globalThis.fetch
  globalThis.fetch = async () => ({ json: async () => [{ type: "page", url: page, webSocketDebuggerUrl: "ws://made-up" }] })
  const WebSocketBefore = globalThis.WebSocket
  globalThis.WebSocket = class {
    static OPEN = 1
    readyState = 1
    constructor() { queueMicrotask(() => this.onopen()) }
    send(text) { queueMicrotask(() => this.onmessage({ data: JSON.stringify({ id: JSON.parse(text).id, result: { frameTree: { frame: { id: "main", loaderId: "one", url: page, securityOrigin: new URL(page).origin } }, result: { objectId: "fake", value: {} } } }) })) }
    close() {}
  }
  t.after(() => ((globalThis.fetch = real), (globalThis.WebSocket = WebSocketBefore)))
  await after(result("before"))
  const call = tools.fill_password.execute(
    { kind: "password", service: "s", reason: "r", browser: "server", tab: page, selectors: ["#p"] },
    { sessionID: "s", signal: new AbortController().signal },
  )
  await typing.promise
  assert.equal((await after(result(value))).result.content, "[hidden]")
  finished.resolve()
  assert.match((await call).content, /These accounts are saved/)
  assert.equal((await after(result(value))).result.content, "[hidden]")
})
test("a background command's output is hidden in every kind of request, and known texts are asked about once", async (t) => {
  const { request, calls } = await load(t, { hiding: () => ({ hiding: true }), redact })
  const plain = user("hello")
  for (const name of ["context", "compaction", "generate", "title"]) {
    const [first, second] = await request([plain, notice], name)
    assert.equal(first, plain)
    assert.match(read(second), /\[hidden\]/)
    assert.ok(!read(second).includes(value))
  }
  assert.equal(calls.filter(([name, { texts }]) => name === "redact" && texts.includes("hello")).length, 1)
})
test("while the service is away a chat goes on, without the background output", async (t) => {
  const { request } = await load(t, { hiding: () => ({ hiding: true }) })
  const plain = user("hello")
  const [first, second] = await request([plain, notice])
  assert.equal(first, plain)
  assert.match(read(second), /held back/)
})
test("only a stored marked owner message keeps the owner's words; a title remains scrubbed", async (t) => {
  const typed = `I wrote ${value}`
  const saved = owner(typed)
  const { request, calls, reads } = await load(t, { hiding: () => ({ hiding: true }), redact }, [stored(saved, typed)])
  await request([saved])
  assert.ok(!calls.some(([name, { texts }]) => name === "redact" && texts.includes(typed)))

  const messages = [
    saved, user(typed), { ...saved, id: undefined },
    owner(typed, { sessionOrigin: { sessionID: "ses_peer" } }),
    owner(typed, { "unbound.from": { kind: "agent", sessionID: "ses_worker" } }),
    owner(typed, { "unbound.from": { kind: "session", sessionID: "ses_worker" } }),
    owner(typed, { source: "subagent" }), owner(typed, { source: "shell" }),
    owner(typed, { source: "codemode" }), owner(typed, { source: "automation" }),
    owner(typed, { automation: { id: "auto_test" } }),
    owner(typed, { source: "unbound-ledger" }),
    { ...saved, role: "tool" }, notice,
  ]
  for (const kind of ["context", "compaction", "generate"]) {
    const checked = await request(messages, kind)
    assert.equal(read(checked[0]), typed)
    for (const other of checked.slice(1)) assert.match(read(other), /\[hidden\]/)
  }
  assert.equal(read((await request([saved], "title"))[0]), "I wrote [hidden]")
  assert.equal(reads(), 1)
  assert.equal(read((await request([{ ...saved, id: "msg_no_stored_row" }]))[0]), "I wrote [hidden]")
})
test("known typed text passes but separate attached and injected text stays hidden", async (t) => {
  const { request, admit, reads } = await load(t, { hiding: () => ({ hiding: true }), redact })
  const typed = `I wrote ${value}`
  const saved = owner(typed)
  const event = { metadata: saved.metadata, prompt: { text: typed }, messageID: saved.id }
  await admit(event)
  const input = [
    { type: "text", text: `Activated skill ${value}` },
    saved.content[0],
    { type: "text", text: `Attached page ${value}` },
  ]
  const [checked] = await request([{ ...saved, metadata: event.metadata, content: input }])
  assert.deepEqual(checked.content.map(({ text }) => text), ["Activated skill [hidden]", typed, "Attached page [hidden]"])
  assert.equal(reads(), 0)
})
test("an owner can type a background-result tag even while the password service is away", async (t) => {
  const { request } = await load(t, { hiding: () => ({ hiding: true }) }, [stored(owner(read(notice)), read(notice))])
  const [authored, command] = await request([owner(read(notice)), notice])
  assert.equal(read(authored), read(notice))
  assert.match(read(command), /held back/)
})
test("a privately registered value is still masked locally outside the owner's words", async (t) => {
  const { request } = await load(t, undefined, [stored(owner(value), value)])
  hide(value)
  t.after(() => shared.forms.delete(value))
  const [authored, result] = await request([owner(value), notice], "compaction")
  assert.equal(read(authored), value)
  assert.match(read(result), /\[hidden\]/)
})
test("unstamped imported messages check attachments and skill text, including prompts with no typed text", async (t) => {
  const typed = `I wrote ${value}`
  const saved = owner(typed)
  const filesOnly = { ...owner(`Attached ${value}`), id: "msg_attachments" }
  const { request } = await load(t, { hiding: () => ({ hiding: true }), redact }, [stored(saved, typed), stored(filesOnly, "")])
  const [old, empty] = await request([{
    ...saved, content: [...user(`Skill ${value}`).content, ...saved.content, ...filesOnly.content],
  }, filesOnly])
  assert.deepEqual(old.content.map(({ text }) => text), ["Skill [hidden]", typed, "Attached [hidden]"])
  assert.equal(read(empty), "Attached [hidden]")
})
test("the typed part wins when a stored skill contains exactly the same text", async (t) => {
  const typed = `Prompt ${value}`
  const saved = owner(typed)
  const row = { ...stored(saved, typed), skills: [{ text: typed }] }
  const { request, admit } = await load(t, { hiding: () => ({ hiding: true }), redact }, [row])
  const event = { metadata: saved.metadata, prompt: { text: typed }, messageID: saved.id }
  await admit(event)
  for (const metadata of [event.metadata, saved.metadata]) {
    const [output] = await request([{ ...saved, metadata, content: [user(typed).content[0], saved.content[0]] }])
    assert.deepEqual(output.content.map(({ text }) => text), ["Prompt [hidden]", typed])
  }
})
test("attached text files are checked, and pictures stay as they are", async (t) => {
  const { after } = await load(t, { hiding: () => ({ hiding: true }), redact })
  const file = (mime, text) => ({ type: "file", mime, name: "f", uri: `data:${mime};base64,${Buffer.from(text).toString("base64")}` })
  const picture = file("image/png", value)
  const { content } = (await after(result([file("text/plain", `see ${value}`), picture]))).result
  assert.equal(Buffer.from(content[0].uri.split(",")[1], "base64").toString(), "see [hidden]")
  assert.equal(content[1], picture)
})
test("long conversations are sent in parts", async (t) => {
  const { request, calls } = await load(t, { hiding: () => ({ hiding: true }), redact })
  const texts = Array.from({ length: 6 }, (_, index) => user(`${index}`.repeat(400_000)))
  texts.push(user("x".repeat(3_000_000)), user(value))
  const checked = await request(texts)
  assert.equal(read(checked.at(-1)), "[hidden]")
  assert.ok(calls.filter(([name]) => name === "redact").length >= 4)
})

test("a page error from the passwords service is reported instead of asking the owner again", async (t) => {
  const { tools, calls } = await load(t, {
    fillBound: async () => ({ status: "page_error", message: "The page changed to another site." }),
  })
  const real = globalThis.fetch
  globalThis.fetch = async () => ({ json: async () => [{ type: "page", url: page, webSocketDebuggerUrl: "ws://made-up" }] })
  const WebSocketBefore = globalThis.WebSocket
  globalThis.WebSocket = class {
    static OPEN = 1
    readyState = 1
    constructor() { queueMicrotask(() => this.onopen()) }
    send(text) { queueMicrotask(() => this.onmessage({ data: JSON.stringify({ id: JSON.parse(text).id, result: { frameTree: { frame: { id: "main", loaderId: "one", url: page, securityOrigin: new URL(page).origin } }, result: { objectId: "fake", value: {} } } }) })) }
    close() {}
  }
  t.after(() => ((globalThis.fetch = real), (globalThis.WebSocket = WebSocketBefore)))
  const controller = new AbortController()
  t.after(() => controller.abort())
  const call = tools.fill_password.execute(
    { kind: "new_password", service: "s", reason: "r", account: "a@example.org", browser: "server", tab: page, selectors: ["#p"] },
    { sessionID: "s", signal: controller.signal },
  )
  call.catch(() => {})
  const outcome = await Promise.race([
    call.then(() => ({ resolved: true }), (error) => ({ error })),
    new Promise((resolve) => setTimeout(() => resolve({ card: shared.pending.size }), 300)),
  ])
  assert.match(outcome.error?.message ?? "", /The page changed to another site\./)
  assert.equal(shared.pending.size, 0)
  assert.deepEqual(calls.map(([name]) => name), ["fillBound"])
})
