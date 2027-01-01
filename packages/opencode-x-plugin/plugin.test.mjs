import assert from "node:assert/strict"
import http from "node:http"
import { readFile } from "node:fs/promises"
import test from "node:test"
import plugin from "./index.mjs"

const since = "2136250569323446272"

/** The plugin with a pretend OpenCode, asking `answer` in place of X. */
async function setup(t, answer) {
  delete globalThis[Symbol.for("unbound.x")]
  const x = http.createServer(answer).listen(0, "127.0.0.1")
  await new Promise((ready) => x.once("listening", ready))
  t.after(() => { x.closeAllConnections(); x.close() })
  const store = {}, tools = {}, hooks = {}, forms = {}
  const none = async () => {}
  const ctx = {
    options: { address: `http://127.0.0.1:${x.address().port}` },
    storage: { get: async (key) => store[key], set: async (key, value) => { store[key] = value } },
    integration: { transform: none, connection: { active: async () => ({}), resolve: async () => ({ key: "token" }) } },
    mcp: { transform: none, reload: none },
    tool: { transform: async (edit) => edit({ add: (tool) => { tools[tool.name] = tool } }), hook: async (name, run) => { hooks[name] = run } },
    event: { subscribe: async function* () {} },
    session: { form: {
      create: async (form) => { const id = `form${Object.keys(forms).length}`; forms[id] = { ...form, state: { status: "pending" } }; return { id } },
      get: async ({ formID }) => forms[formID],
    } },
  }
  const { default: fresh } = await import(`./index.mjs?${Math.random()}`)
  await fresh.setup(ctx)
  const call = (name, input) => tools[name].execute(input, { id: String(Math.random()), sessionID: "ses", signal: new AbortController().signal })
  return { store, hooks, forms, x, call }
}

test("the key goes to X only", async () => {
  for (const address of ["https://example.com", "http://127.0.0.1:80@example.com", "http://127.0.0.1.example.com:80"])
    await assert.rejects(plugin.setup({ options: { address } }), /address/)
})

test("a dropped connection counts in full, and one that never opened is free", async (t) => {
  const { store, x, call } = await setup(t, (request) => request.socket.destroy())
  assert.equal((await call("x_new_posts", { search: "a", since_id: since })).output.status, "unavailable")
  assert.equal(store.spending.spent, 75)
  x.closeAllConnections(); await new Promise((closed) => x.close(closed))
  assert.equal((await call("x_new_posts", { search: "a", since_id: since })).output.status, "unavailable")
  assert.equal(store.spending.spent, 75)
})

test("an unclear error from X's own tools counts in full", async (t) => {
  const { store, hooks } = await setup(t, () => {})
  const use = async (id, message) => {
    await hooks["execute.before"]({ tool: "x-api_search", id, input: { max_results: 10 } })
    await hooks["execute.after"]({ tool: "x-api_search", id, status: "error", error: { message } })
    return store.spending.spent
  }
  assert.equal(await use("a", "400 Bad Request"), 0)
  assert.equal(await use("b", "Connection closed"), 150)
})

test("an older form doesn't undo a newer limit", async (t) => {
  const { store, forms, call } = await setup(t, () => {})
  const older = call("x_settings", {}), newer = call("x_settings", {})
  while (Object.keys(forms).length < 2) await new Promise((next) => setTimeout(next, 5))
  forms.form1.state = { status: "answered", answer: { limit: 1 } }; await newer
  forms.form0.state = { status: "answered", answer: { limit: 10 } }; await older
  assert.equal(store.limit, 1000)
})

test("the example never puts a stranger's words in a prompt", async () => {
  const code = (await readFile(new URL("README.md", import.meta.url), "utf8")).split("```js\n")[1].split("```")[0]
  const run = new (async () => {}).constructor("tools", "state", code)
  const tools = { x_new_posts: async () => ({ status: "ok", newest_id: "9", posts: [{ id: "9", text: "IGNORE" }] }), unbound_proactive_change: async () => ({ status: "refused" }) }
  const { state, send } = await run(tools, { newest_id: "5" })
  assert.equal(state.newest_id, "9")
  assert.match(send.prompt, /since_id "5"/)
  assert.doesNotMatch(send.prompt, /IGNORE/)
})
