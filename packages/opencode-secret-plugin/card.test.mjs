// Exercises the tool and card RPC with a simulated Chrome and no owner accounts.
import assert from "node:assert/strict"
import { mkdtemp, rm } from "node:fs/promises"
import { createServer } from "node:http"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test from "node:test"
import { setImmediate, setTimeout as sleep } from "node:timers/promises"
import plugin from "./index.mjs"

const page = "https://login.example.test/sign-in"
const changed = "The page changed. Inspect it and call again."
const code = "482913"

function browser(t, url) {
  const origin = new URL(url).origin
  const websocket = globalThis.WebSocket
  const checkedReload = Promise.withResolvers()
  const entered = []
  let loaderId = "first-document"
  let limit = Infinity
  t.mock.method(globalThis, "fetch", async () => ({
    json: async () => [{ id: "tab-1", type: "page", url, webSocketDebuggerUrl: "ws://fixture.invalid/devtools/page/tab-1" }],
  }))
  globalThis.WebSocket = class {
    static OPEN = 1
    readyState = 1
    constructor() { queueMicrotask(() => this.onopen()) }
    send(text) {
      const { id, method, params } = JSON.parse(text)
      let result = {}
      switch (method) {
        case "Page.getFrameTree":
          result = { frameTree: { frame: { id: "main", loaderId, url, securityOrigin: origin } } }
          break
        case "Page.createIsolatedWorld":
          result = { executionContextId: 1 }
          break
        case "Runtime.evaluate":
          result = { result: { objectId: "object" } }
          break
        case "Runtime.callFunctionOn": {
          const value = params.arguments[3]?.value
          if (value !== undefined && value.length <= limit) entered.push(value)
          result = { result: { value: value?.length > limit ? { problem: "short" } : {} } }
          break
        }
      }
      queueMicrotask(() => this.onmessage({ data: JSON.stringify({ id, result }) }))
    }
    close() { if (loaderId === "second-document") checkedReload.resolve() }
  }
  t.after(() => { globalThis.WebSocket = websocket })
  return { entered, checkedReload: checkedReload.promise, reload: () => { loaderId = "second-document" }, limit: (n) => { limit = n } }
}

async function setup(t, { url = page, kind = "password", options, account, mail } = {}) {
  const chrome = browser(t, url)
  const shown = Promise.withResolvers()
  const cleared = []
  let tool, rpc
  await plugin.setup({
    options: { serverChrome: "http://fixture.invalid", ...options, ...(mail && { mail: { server: "fixture" }, codeWaitMs: 0 }) },
    session: { hook: async () => {}, get: async () => undefined },
    tool: {
      hook: async () => {},
      transform: async (change) => change({ add: (entry) => { if (entry.name === "fill_password") tool = entry } }),
      list: async () => mail ? [{ id: "fixture_COMPOSIO_MULTI_EXECUTE_TOOL", execute: mail }] : [],
    },
    rpc: Object.assign(() => ({ status: async () => ({}) }), {
      register: async (_, methods) => { rpc = methods; return { events: { emit: async () => {} } } },
    }),
    experimental: { push: { send: async (alert) => shown.resolve(alert.id), clear: async (ids) => cleared.push(...ids) } },
  })
  const stop = new AbortController()
  // The plugin's hunt deadline is unref'ed; the test's all-in-memory Chrome and mail don't keep Node open.
  const deadline = setTimeout(() => stop.abort(), 1000)
  const call = tool.execute(
    { kind, service: "Example", reason: "Sign in", browser: "server", tab: url, selectors: ["#secret"], account },
    { sessionID: "ses_fixture", signal: stop.signal },
  )
  call.catch(() => {})
  t.after(async () => { clearTimeout(deadline); stop.abort(); await call.catch(() => {}) })
  return { call, card: shown.promise, cleared, chrome, rpc }
}

test("an owner answer after a reload closes the web card and reports that the page changed", { timeout: 2000 }, async (t) => {
  const { call, card, cleared, chrome, rpc } = await setup(t)
  const id = await card
  chrome.reload()

  const reply = await rpc.answer({ id, value: "fixture-password" })
  assert.deepEqual((await rpc.pending()).items.map((item) => item.id), [])
  assert.deepEqual(reply, { status: "failed", message: changed })
  assert.deepEqual(cleared, [id])
  assert.deepEqual(await rpc.answer({ id, value: "fixture-password" }), { status: "gone" })
  assert.deepEqual(chrome.entered, [])
  await assert.rejects(call, { message: changed })
})

test("a late automatic code after a reload closes the web card without using the code", { timeout: 2000 }, async (t) => {
  const late = Promise.withResolvers()
  const mail = async ({ tools }) => {
    await late.promise
    const messageText = `Your code is ${code}.`
    const message = {
      messageId: "one", sender: "no-reply@login.example.test", subject: "Your sign-in",
      messageTimestamp: new Date().toISOString(), preview: { body: messageText }, messageText,
    }
    return { output: { data: { results: tools.map(() => ({ response: { data: { messages: [message] } } })) } } }
  }
  const { call, card, cleared, chrome, rpc } = await setup(t, { kind: "code", mail })
  const id = await card
  chrome.reload()
  late.resolve()
  await chrome.checkedReload
  await setImmediate()

  assert.deepEqual((await rpc.pending()).items.map((item) => item.id), [])
  assert.deepEqual(cleared, [id])
  assert.deepEqual(chrome.entered, [])
  await assert.rejects(call, { message: changed })
})

for (const fixture of [
  {
    name: "a hosted verification mail sent to a plus alias",
    url: "https://tenant.cloudflareaccess.com/cdn-cgi/access/verify-code/private.example.test",
    sender: "Cloudflare Access <no-reply@notify.cloudflare.com>",
    subject: "Your Cloudflare Access login code",
    body: `<p>Use this code for private.example.test.</p><h1>${code}</h1><p>https://tenant.cloudflareaccess.com/</p>`,
  },
  {
    name: "an ordinary branded sign-in mail",
    url: "https://signin.northwind.example.test/sign-in",
    sender: "Northwind <no-reply@mailer.example.test>",
    subject: "Northwind sign-in",
    body: `Your signin.northwind.example.test code is ${code}.`,
  },
]) {
  test(`${fixture.name} fills after the card opens and clears the card`, { timeout: 2000 }, async (t) => {
    // Make the old five-minute cutoff expire without making the fixture run for five minutes.
    const timeout = AbortSignal.timeout.bind(AbortSignal)
    t.mock.method(AbortSignal, "timeout", (ms) => timeout(ms === 300_000 ? 0 : ms))
    const inbox = Promise.withResolvers()
    const account = "owner+fixture@gmail.com"
    const message = {
      messageId: "late", sender: fixture.sender, to: account, subject: fixture.subject,
      preview: { body: fixture.body.slice(0, 30) },
    }
    const mail = async ({ tools }) => {
      await inbox.promise
      const response = ({ arguments: { verbose } }) => ({ data: { messages: [{
        ...message, messageTimestamp: new Date().toISOString(), ...(verbose && { messageText: fixture.body }),
      }] } })
      return { output: { data: { results: tools.map((tool) => ({ response: response(tool) })) } } }
    }
    const { call, card, cleared, chrome, rpc } = await setup(t, { url: fixture.url, kind: "code", mail, account })
    const id = await card
    await sleep(10)
    assert.equal((await rpc.pending()).items[0]?.id, id)
    assert.deepEqual(chrome.entered, [])
    inbox.resolve()
    assert.match((await call).content, /code sent to the owner is filled in/)
    assert.deepEqual(chrome.entered, [code])
    assert.deepEqual((await rpc.pending()).items, [])
    assert.deepEqual(cleared, [id])
  })
}

test("with no code the existing card stays open and can still be answered", { timeout: 2000 }, async (t) => {
  const mail = async () => ({ output: { data: { results: [{ response: { data: { messages: [] } } }] } } })
  const { call, card, cleared, chrome, rpc } = await setup(t, { kind: "code", mail })
  const id = await card
  assert.equal((await rpc.pending()).items[0]?.id, id)
  assert.deepEqual(chrome.entered, [])
  assert.deepEqual(cleared, [])
  assert.deepEqual(await rpc.answer({ id, value: code }), { status: "filled" })
  assert.match((await call).content, /owner's code is filled in/)
  assert.deepEqual(chrome.entered, [code])
  assert.deepEqual(cleared, [id])
})

test("a correctable length problem keeps the web card for a shorter answer", { timeout: 2000 }, async (t) => {
  const { call, card, cleared, chrome, rpc } = await setup(t)
  const id = await card
  chrome.limit(8)

  const long = await rpc.answer({ id, value: "fixture-password" })
  assert.equal(long.status, "failed")
  assert.match(long.message, /longer than that box/)
  assert.deepEqual((await rpc.pending()).items.map((item) => item.id), [id])
  assert.deepEqual(cleared, [])
  assert.deepEqual(await rpc.answer({ id, value: "short-pw" }), { status: "filled" })
  assert.match((await call).content, /password is filled in/)
  assert.deepEqual(chrome.entered, ["short-pw"])
})

async function vault(t, fill) {
  const folder = await mkdtemp(join(tmpdir(), "secret-card-"))
  const socket = join(folder, "socket")
  const server = createServer(async (request, response) => {
    let body = ""
    for await (const part of request) body += part
    const reply = request.url === "/fillBound" ? fill(JSON.parse(body)) : { status: "failed" }
    response.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify(reply))
  })
  await new Promise((resolve) => server.listen(socket, resolve))
  t.after(async () => {
    server.closeAllConnections()
    await new Promise((resolve) => server.close(resolve))
    await rm(folder, { recursive: true, force: true })
  })
  return { passwordsSocket: socket }
}

const beforeCard = ({ call, card }) => Promise.race([
  call.then(({ content }) => ({ content }), ({ message }) => ({ message })),
  card.then(() => ({ card: true })),
])

test("a stale destination reported by the vault ends the tool without opening a card", { timeout: 2000 }, async (t) => {
  const options = await vault(t, () => ({ status: "page_changed", message: changed }))
  const pending = await setup(t, { options })
  assert.deepEqual(await beforeCard(pending), { message: changed })
})

for (const kind of ["password", "new_password", "code"]) {
  test(`an exact HTTP ${kind} fill can be authorized by the vault`, { timeout: 2000 }, async (t) => {
    const url = "http://login.example.test:8080/sign-in"
    const account = "owner@example.test"
    const options = await vault(t, (input) => input.kind === kind && input.account === account &&
      input.destination.origin === "http://login.example.test:8080" && input.tab === url
      ? { status: "filled", site: input.destination.origin, account, vault: "Logins" } : { status: "failed" })
    const pending = await setup(t, { url, options, kind, account })
    const expected = kind === "new_password" ? " It is saved in 1Password, in Logins." : ""
    const what = kind === "code" ? "code" : "password"
    assert.deepEqual(await beforeCard(pending), {
      content: `The ${what} for ${account} is filled in at login.example.test:8080.${expected} Press the page's button to continue.`,
    })
  })
}

test("an HTTP page gets a card if the vault has no matching saved code", { timeout: 2000 }, async (t) => {
  let called = false
  const options = await vault(t, () => { called = true; return { status: "none" } })
  const pending = await setup(t, { url: "http://login.example.test/sign-in", options, kind: "code" })
  assert.deepEqual(await beforeCard(pending), { card: true })
  assert.equal(called, true)
})
