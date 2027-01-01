// The alert about a private card goes out under the conversation the owner knows, so a tap on it opens that one.
import assert from "node:assert/strict"
import test from "node:test"
import plugin from "./index.mjs"

test("a worker's private card is announced under its main conversation", async () => {
  const sent = []
  const tools = {}
  const hook = async () => {}
  const parents = { ses_worker: "ses_main" }
  await plugin.setup({
    options: { serverChrome: "http://127.0.0.1:1", passwordsSocket: "/nowhere" },
    session: { hook, get: async ({ sessionID }) => ({ parentID: parents[sessionID] }) },
    tool: { hook, transform: async (change) => change({ add: (tool) => (tools[tool.name] = tool) }) },
    rpc: Object.assign(() => ({}), { register: async () => ({ events: { emit: async () => {} } }) }),
    experimental: { push: { send: async (alert) => sent.push(alert), clear: async () => {} } },
  })
  const stop = new AbortController()
  const card = tools.connect_1password.execute({}, { sessionID: "ses_worker", signal: stop.signal })
  while (sent.length === 0) await new Promise((resolve) => setImmediate(resolve))
  stop.abort()
  await assert.rejects(card, /stopped/)
  assert.equal(sent[0].sessionID, "ses_main")
})