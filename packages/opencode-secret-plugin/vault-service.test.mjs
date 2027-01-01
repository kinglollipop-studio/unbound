import assert from "node:assert/strict"
import { mkdtemp, rm, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test from "node:test"
import { passwordsService } from "./vault-client.mjs"
import { startService } from "./vault/service.mjs"

const origin = "http://fixture.test:8080"
const destination = { origin, topOrigin: origin, top: "fixture-document", document: "fixture-document" }

async function fixture(t, browser = "owner") {
  const stateDir = await mkdtemp(join(tmpdir(), "secret-vault-"))
  let server
  t.after(async () => {
    try {
      if (server) await new Promise((resolve, reject) => server.close((error) => error ? reject(error) : resolve()))
    } finally {
      await rm(stateDir, { recursive: true, force: true })
    }
  })
  const command = join(stateDir, "browse-fixture")
  const document = { id: destination.document, origin }
  // A fake Browse executable supplies the attested document without touching a real browser.
  await writeFile(command, `#!${process.execPath}
process.stdin.resume()
process.stdin.on("end", () => console.log(${JSON.stringify("unbound-secret:" + JSON.stringify({
    found: {}, topMatches: true, main: document, target: document,
  }))}))
`, { mode: 0o700 })

  const items = []
  const connect = async () => ({
    vaults: { list: async () => [{ id: "fixture-vault", title: "Fixture" }] },
    items: {
      list: async () => items,
      get: async (_, id) => items.find((item) => item.id === id),
      create: async (item) => items.push({ ...item, id: `item-${items.length + 1}` }),
    },
  })
  const socket = join(stateDir, "passwords.sock")
  server = await startService({ socket, stateDir, browsers: { owner: { command }, server: "http://debugger.test" }, connect })
  const request = passwordsService(socket)
  await request("connect", { key: "ops_fixture-not-a-real-key" })
  const input = {
    browser, tab: `${origin}/signup`, selectors: ["#password"],
    kind: "new_password", account: "fixture-account", service: "Fixture login", destination,
  }
  return { input, items, fill: (options = {}) => request("fillBound", { ...input, ...options }) }
}

test("an attested HTTP destination saves a new password under that exact origin", async (t) => {
  const { fill, items } = await fixture(t)
  const expected = { status: "filled", account: "fixture-account", site: origin, vault: "Fixture" }

  assert.deepEqual(await fill(), expected)
  assert.equal(items[0].websites[0].url, "http://fixture.test:8080")
  assert.deepEqual(await fill({ kind: "password" }), expected)
  assert.deepEqual(await fill(), expected)
  assert.equal(items.length, 1)
})

test("a stale document is reported as page_changed without saving a new password", async (t) => {
  const { fill, items } = await fixture(t)

  const result = await fill({ destination: { ...destination, top: "old-document", document: "old-document" } })

  assert.equal(result.status, "page_changed")
  assert.match(result.message, /page changed/i)
  assert.doesNotMatch(result.message, /fixture/i)
  assert.equal(items.length, 0)
})

test("a stale page without the old form is still reported as page_changed", async (t) => {
  const { fill, input, items } = await fixture(t, "server")
  const originalFetch = globalThis.fetch
  const originalSocket = globalThis.WebSocket
  globalThis.fetch = async () => ({ json: async () => [
    { type: "page", url: input.tab, webSocketDebuggerUrl: "ws://debugger.test" },
  ] })
  globalThis.WebSocket = class {
    static OPEN = 1
    readyState = 1
    constructor() { queueMicrotask(() => this.onopen()) }
    send(raw) {
      const { id, method } = JSON.parse(raw)
      const answer = {
        "Page.getFrameTree": { frameTree: { frame: {
          id: "tab", loaderId: "replacement", url: input.tab, securityOrigin: origin,
        } } },
        "Page.createIsolatedWorld": { executionContextId: 1 },
        "Runtime.evaluate": { result: { objectId: "document" } },
        "Runtime.callFunctionOn": { result: { value: { problem: "missing", offers: [] } } },
      }[method] ?? {}
      queueMicrotask(() => this.onmessage({ data: JSON.stringify({ id, result: answer }) }))
    }
    close() {}
  }
  t.after(() => { globalThis.fetch = originalFetch; globalThis.WebSocket = originalSocket })

  assert.deepEqual(await fill({ destination: { ...destination, top: "tab:original", document: "tab:original" } }), {
    status: "page_changed", message: "The page changed. Inspect it and call again.",
  })
  assert.equal(items.length, 0)
})
