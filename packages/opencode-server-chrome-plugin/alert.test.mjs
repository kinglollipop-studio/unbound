// The alert about a takeover goes out under the conversation the owner knows, so a tap on it opens that one.
import assert from "node:assert/strict"
import { mkdtemp, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test from "node:test"
import plugin from "./index.mjs"

test("a worker's takeover is announced under its main conversation", async () => {
  const stateDir = await mkdtemp(join(tmpdir(), "takeover-alert-"))
  await writeFile(join(stateDir, "app.json"), "{}")
  await writeFile(join(stateDir, "vnc.sock"), "")
  await writeFile(join(stateDir, "token"), `0123456789abcdef: unix_socket:${stateDir}/vnc.sock\n`)
  const sent = []
  const tools = {}
  const parents = { ses_worker: "ses_main" }
  let calls
  await plugin.setup({
    options: { stateDir },
    session: { get: async ({ sessionID }) => ({ parentID: parents[sessionID] }) },
    tool: { hook: async () => {}, transform: async (change) => change({ add: (tool) => (tools[tool.name] = tool) }) },
    rpc: { register: async (_, handlers) => ((calls = handlers), { events: { emit: async () => {} } }) },
    experimental: { push: { send: async (alert) => sent.push(alert), clear: async () => {} } },
  })
  const stop = new AbortController()
  const step = tools.ask_takeover.execute(
    { screen: "chrome", title: "Sign in", reason: "A fixture needs it." },
    { sessionID: "ses_worker", signal: stop.signal },
  )
  while (sent.length === 0) await new Promise((resolve) => setImmediate(resolve))
  const [ask] = (await calls.asks()).items
  stop.abort()
  await assert.rejects(step, /stopped/)
  assert.equal(sent[0].sessionID, "ses_main")
  // The card still knows which worker asked.
  assert.equal(ask.sessionID, "ses_worker")
  assert.equal(ask.rootID, "ses_main")
})