// The plugin with a pretend OpenCode, to stage the order in which steps, events and comparisons arrive.
import assert from "node:assert/strict"
import { afterEach, beforeEach, mock, test } from "node:test"

const MODEL = { providerID: "local", id: "muse" }
const TOKENS = { input: 500, output: 50, reasoning: 0, cache: { read: 0, write: 0 } }
const START = Date.parse("2026-12-24T12:00Z")
let stops, processes = 0

beforeEach(() => {
  process.env.OPENCODE_DISABLE_MODELS_FETCH = "1"
  delete process.env.UNBOUND_USAGE_OPENROUTER_MODELS
  mock.timers.enable({ apis: ["setTimeout", "Date"], now: START })
  stops = []
})
afterEach(() => { for (const stop of stops) stop(); mock.timers.reset() })

const settle = async () => { for (let i = 0; i < 40; i++) await new Promise((resolve) => setImmediate(resolve)) }
async function pass(seconds) {
  for (let i = 0; i < seconds; i++) { mock.timers.tick(1000); await settle() }
}

class Server {
  sessions = new Map(); saved = new Map(); streams = new Set(); lists = 0; serial = 0; answers = {}

  /** Each server is a new process: nothing is remembered from the one before. */
  constructor() {
    delete globalThis[Symbol.for("unbound.usage")]
    this.module = `./index.mjs?process=${++processes}`
  }

  add(id, more = {}) {
    this.sessions.set(id, { id, title: id, model: MODEL, tokens: { input: 0, output: 0, reasoning: 0, cache: { read: 0, write: 0 } }, time: { created: Date.now(), updated: Date.now() }, ...more })
  }
  spend(id) {
    const session = this.sessions.get(id)
    session.tokens = { ...session.tokens, input: session.tokens.input + 500, output: session.tokens.output + 50 }
    session.time = { ...session.time, updated: Date.now() }
  }
  send(type, data) {
    const event = { id: `evt_${++this.serial}`, type, created: Date.now(), data }
    for (const stream of this.streams) stream.push(event)
  }
  /** One whole step: OpenCode adds it to the conversation, and the event follows. */
  step(id, { late = false } = {}) {
    const assistantMessageID = `msg_${++this.serial}`
    this.send("session.step.started", { sessionID: id, assistantMessageID, model: MODEL })
    this.spend(id)
    const end = () => this.send("session.step.ended", { sessionID: id, assistantMessageID, tokens: TOKENS })
    if (late) return end
    end()
  }

  async open() {
    const server = this
    let handlers
    const stop = await (await import(server.module)).default.setup({
      storage: {
        get: async (key) => structuredClone(server.saved.get(key)),
        set: async (key, value) => { if (server.broken) throw new Error("disk"); server.saved.set(key, structuredClone(value)) },
        scan: async ({ prefix }) => ({ entries: [...server.saved].filter(([key]) => key.startsWith(prefix)).map(([key, value]) => ({ key, value: structuredClone(value) })) }),
      },
      session: {
        get: async ({ sessionID }) => structuredClone(server.sessions.get(sessionID)) ?? Promise.reject(new Error("gone")),
        list: async () => { server.lists++; const data = structuredClone([...server.sessions.values()]); await server.listed?.(); return { data, cursor: {} } },
        context: async ({ sessionID }) => server.answers[sessionID] ?? [],
      },
      event: { subscribe: ({ signal }) => ({ async *[Symbol.asyncIterator]() {
        const waiting = []
        let wake = () => {}
        const stream = { push: (event) => { waiting.push(event); wake() }, end: () => { stream.ended = true; wake() } }
        server.streams.add(stream)
        signal.addEventListener("abort", stream.end)
        try {
          while (true) {
            while (waiting.length) yield waiting.shift()
            if (stream.ended) return
            await new Promise((resolve) => { wake = resolve })
          }
        } finally { server.streams.delete(stream) }
      } }) },
      model: { list: async () => ({ data: server.models ?? [] }) }, provider: { list: async () => ({ data: [] }) },
      rpc: { register: async (_, value) => { handlers = value } },
    })
    stops.push(stop)
    await settle()
    this.stop = stop
    this.handlers = handlers
  }
  async used(sessionID) {
    const answer = this.handlers.getUsage({ sessionID, timeZone: "UTC" })
    await settle()
    const { days } = await answer
    return days.flatMap((day) => day.used).reduce((sum, item) => sum + item.tokens.reduce((a, b) => a + b, 0), 0)
  }
}

const routerMappings = { "local/muse": "publisher/Fixture-30B" }
const openRouter = "https://openrouter.ai/api/v1/models"
const routerCatalog = {
  data: [
    { id: "publisher/fixture:tee", hugging_face_id: "publisher/Fixture-30B", pricing: { prompt: "1", completion: "1" } },
    { id: "publisher/fixture", hugging_face_id: "publisher/Fixture-30B", pricing: {
      prompt: "0.00000029", completion: "0.0000012", input_cache_read: "0.000000039",
    } },
    { id: "publisher/coder", hugging_face_id: "publisher/Fixture-64B-Coder", pricing: { prompt: "1", completion: "1" } },
  ],
}

test("an OpenRouter estimate is separate from API prices and requires an exact configured identity", async (t) => {
  t.mock.method(globalThis, "fetch", async (url) => url === openRouter ? Response.json(routerCatalog) : Response.json({}))
  delete process.env.OPENCODE_DISABLE_MODELS_FETCH
  const server = new Server()
  const coder = { providerID: "local", id: "muse-coder" }
  const api = { providerID: "cloud", id: "fixture" }
  const unmatched = { providerID: "local", id: "other" }
  server.models = [{ ...api, cost: [{ input: 1, output: 2 }] }]
  process.env.UNBOUND_USAGE_OPENROUTER_MODELS = JSON.stringify({
    ...routerMappings, "cloud/fixture": "publisher/Fixture-30B", "local/other": "publisher/Fixture",
  })
  await server.open()
  const firstFolder = server.handlers
  await server.open()
  for (const [id, model] of [MODEL, coder, api, unmatched].entries()) {
    server.add(`s${id}`)
    const data = { sessionID: `s${id}`, assistantMessageID: `msg_${id}`, model }
    server.send("session.step.started", data)
    server.send("session.step.ended", { ...data, tokens: { input: 1e6, output: 1e6, cache: { read: 1e6, write: 1e6 } } })
  }
  await settle()
  const result = await server.handlers.getUsage({})
  const byID = Object.fromEntries(result.days[0].used.map(row => [result.models[row.model].modelID, row]))
  assert.deepEqual(byID.fixture.cost, [1, 2, 1, 1])
  assert.equal(byID.fixture.openRouterEstimate, undefined)
  assert.equal(result.models.find(m => m.modelID === "muse").priced, false)
  assert.equal(byID.muse.cost, null)
  assert.equal(byID.muse.openRouterEstimate, 1.819)
  assert.equal(byID["muse-coder"].openRouterEstimate, undefined)
  assert.equal(byID.other.openRouterEstimate, undefined)
  assert.deepEqual(result.tasks.map(task => Object.values(task.days)[0]), [[4e6, 0], [4e6, 0], [4e6, 5], [4e6, 0]])
  assert.deepEqual(await firstFolder.getUsage({}), result)
})

test("usage never waits for OpenRouter and a failed refresh keeps the saved rates after a restart", async (t) => {
  let requests = 0, finish, offline
  t.mock.method(globalThis, "fetch", async (url, options) => {
    if (url !== openRouter) return Response.json({})
    requests++
    assert.equal(options.method ?? "GET", "GET")
    assert.equal(options.body, undefined)
    assert.equal(options.headers, undefined)
    return new Promise((resolve, reject) => { finish = resolve; offline = reject })
  })
  delete process.env.OPENCODE_DISABLE_MODELS_FETCH
  process.env.UNBOUND_USAGE_OPENROUTER_MODELS = JSON.stringify(routerMappings)
  const server = new Server()
  await server.open()
  server.add("a")
  server.step("a")
  await settle()
  const read = async (instance) => (await instance.handlers.getUsage({})).days[0].used[0]
  assert.equal((await read(server)).openRouterEstimate, undefined)
  assert.equal(requests, 1)
  finish(Response.json(routerCatalog))
  await settle()
  const price = (await read(server)).openRouterEstimate
  assert.ok(price > 0)
  await pass(60)
  assert.equal(requests, 1)
  server.stop()
  mock.timers.tick(24 * 3600 * 1000)
  const restarted = new Server()
  restarted.saved = server.saved
  await restarted.open()
  assert.equal((await read(restarted)).openRouterEstimate, price)
  assert.equal(requests, 2)
  offline(new Error("OpenRouter unavailable"))
  await settle()
  assert.equal((await read(restarted)).openRouterEstimate, price)
  mock.timers.tick(3600 * 1000)
  await settle()
  assert.equal(requests, 3)
  finish(Response.json({ data: [
    { ...routerCatalog.data[1], pricing: { prompt: "invalid", completion: "0.001" } }, routerCatalog.data[2],
  ] }))
  await settle()
  assert.equal((await read(restarted)).openRouterEstimate, price)
  mock.timers.tick(3600 * 1000)
  await settle()
  assert.equal(requests, 4)
  finish(Response.json({ data: [routerCatalog.data[2]] }))
  await settle()
  assert.equal((await read(restarted)).openRouterEstimate, undefined)
})

test("a step that ends during a comparison counts once", async () => {
  for (const age of ["new", "old"]) {
    const server = new Server()
    if (age === "old") server.add("a", { time: { created: START - 1e6, updated: START - 1e6 } })
    await server.open()
    if (age === "new") server.add("a", { title: null })
    server.listed = async () => { server.listed = null; server.sessions.get("a").title = "Named"; server.step("a"); await settle() }
    await pass(7300)
    assert.equal(await server.used("a"), 550, age)
    server.stop()
  }
})

test("an event that arrives after the total was read counts once", async () => {
  for (const delay of [1, 4]) {
    const server = new Server()
    await server.open()
    server.add("a")
    let end
    server.listed = async () => { server.listed = null; end = server.step("a", { late: true }) }
    await pass(10)
    await pass(delay)
    end()
    await pass(7300)
    assert.equal(await server.used("a"), 550)
    server.stop()
  }
})

test("missed tokens wait until a model is known", async () => {
  const server = new Server()
  await server.open()
  server.add("a", { model: undefined })
  server.spend("a")
  await pass(3700)
  assert.equal(await server.used("a"), 0)
  server.answers.a = [{ id: "m", type: "assistant", model: MODEL }]
  await pass(3700)
  assert.equal(await server.used("a"), 550)
})

test("a step right after the start isn't imported again", async () => {
  const server = new Server()
  server.add("a", { time: { created: START - 1e6, updated: START - 1e6 } })
  await server.open()
  await pass(1)
  server.step("a")
  const completed = Date.now()
  await pass(5)
  const { ok } = await server.handlers.importHistory({ sessionID: "a", messages: [{ type: "assistant", model: MODEL, tokens: TOKENS, time: { created: completed, completed } }] })
  assert.equal(ok, true)
  assert.equal(await server.used("a"), 550)
})

test("a lost event connection starts again, and the gap is found", async () => {
  const server = new Server()
  await server.open()
  server.add("a")
  await pass(30)
  for (const stream of server.streams) stream.end()
  await settle()
  server.step("a")
  await pass(5)
  server.step("a")
  await pass(30)
  assert.equal(server.streams.size, 1)
  assert.equal(await server.used("a"), 1100)
})

test("a copied chat finds a missed step", async () => {
  const server = new Server()
  await server.open()
  server.add("copy", { fork: { sessionID: "a" } })
  server.spend("copy")
  await pass(3700)
  assert.equal(await server.used("copy"), 550)
})

test("two folders share one comparison an hour, and one takes over from the other", async () => {
  const server = new Server()
  server.add("a")
  await server.open()
  const first = server.stop
  await pass(90)
  await server.open()
  server.lists = 0
  await pass(7200)
  assert.equal(server.lists, 2)
  first()
  await pass(3700)
  assert.equal(server.lists, 3)
})

test("a failed write is repaired", async () => {
  const server = new Server()
  await server.open()
  server.add("a")
  await pass(30)
  server.broken = true
  server.step("a")
  await pass(2)
  server.broken = false
  await pass(3700)
  assert.equal(await server.used("a"), 550)
  assert.deepEqual(server.saved.get("session/a").known, [500, 50, 0, 0])
})

test("a failed parent lookup does not permanently orphan a worker's usage", async () => {
  const server = new Server()
  await server.open()
  server.add("root")
  server.add("worker", { parentID: "middle" })
  server.step("worker")
  await settle()
  assert.equal(await server.used("worker"), 550)
  server.add("middle", { parentID: "root" })
  await pass(30)
  assert.equal(await server.used("root"), 550)
  assert.equal(await server.used("middle"), 550)
  assert.equal(await server.used("worker"), 550)
  assert.equal(await server.used(), 550)
  server.stop()
  const restarted = new Server()
  restarted.saved = server.saved
  await restarted.open()
  assert.equal(await restarted.used("root"), 550, "the repaired path survives deletion and restart")
})

test("only a pair of folders listens and compares, with takeover when both leave", async () => {
  const server = new Server()
  const close = []
  for (let n = 0; n < 12; n++) {
    await server.open()
    close.push(server.stop)
  }
  assert.equal(server.streams.size, 2)
  server.add("a")
  server.step("a")
  await settle()
  close[0]()
  close[1]()
  await settle()
  assert.equal(server.streams.size, 2)
  server.step("a")
  await settle()
  assert.equal(await server.used("a"), 1100)
  server.spend("a")
  await pass(30)
  assert.equal(server.lists, 1)
  assert.equal(await server.used("a"), 1650)
  close.slice(2).forEach(stop => stop())
  await settle()
  assert.equal(server.streams.size, 0)
})
