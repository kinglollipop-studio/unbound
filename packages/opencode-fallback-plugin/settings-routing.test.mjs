import assert from "node:assert/strict"
import test from "node:test"
import { inheritRouting, nextRouting, pickRoute, setupSettingsRouting } from "./settings-routing.mjs"
import { nativeEndpoint } from "./settings-native.mjs"

const model = (id, providerID = "fixture") => ({ id, providerID })
const scope = (defaultID, own = {}) => ({
  defaultModel: defaultID && { model: model(defaultID), source: "base" },
  agents: Object.fromEntries(Object.entries(own).map(([id, name]) => [id, { model: model(name), source: "role" }])),
})

test("only effective changes open a new round, for the exact role or inherited setting", () => {
  const initial = nextRouting(null, scope("old", { general: "own", explore: "find" }), 10)
  const current = nextRouting(initial, scope("new", { general: "own", explore: "find" }), 20)
  assert.equal(pickRoute(current, "build").since, 20)
  assert.equal(pickRoute(current, "general").since, 0)
  assert.equal(pickRoute(current, "explore").since, 0)
  assert.equal(pickRoute(current, "designer").model.id, "new")
  assert.equal(nextRouting(current, scope("new", { general: "own", explore: "find" }), 99), current)
})

test("clearing a role choice follows the current default and supersedes its old round", () => {
  const start = nextRouting(null, scope("base", { general: "old" }), 10)
  const configured = nextRouting(start, scope("base", { general: "chosen" }), 20)
  const cleared = nextRouting(configured, scope("base"), 30)
  assert.deepEqual(pickRoute(cleared, "general").model, model("base"))
  assert.equal(pickRoute(cleared, "general").since, 30)
  assert.equal(pickRoute(cleared, "explore").since, 0)
})

test("only this managed instance and literal loopback endpoints can receive credentials", () => {
  const own = { pid: 55, url: "http://127.0.0.1:5000", password: "fixture" }
  assert.deepEqual(nativeEndpoint(own, 55), { origin: "http://127.0.0.1:5000", password: "fixture" })
  for (const url of ["http://192.0.2.1:5000", "http://127.0.0.1.example:5000", "http://127.0.0.1:5000/other",
    "http://example.invalid@127.0.0.1:5000", "http://127.0.0.1:5000?secret=no", "http://127.0.0.1:5000#foo"]) {
    assert.equal(nativeEndpoint({ ...own, url }, 55), null)
  }
  assert.equal(nativeEndpoint(own, 56), null)
})
test("a save changes only active and queued workers, and a resumed idle worker catches up before admission", async () => {
  const directory = "/fixture/model-routing/inventory"
  const location = { directory }
  const sessions = new Map([
    ["main", { id: "main", location, time: { created: 1 } }],
    ...["running", "queued", "idle", "other-role", "manual", "explicit", "automation", "quiet"].map((id) => [
      id, { id, parentID: "main", agent: id === "other-role" ? "explore" : "general", location,
        time: { created: 1 }, model: model("old") },
    ]),
  ])
  let selected = "old"
  const seen = new Map()
  const hooks = {}
  const changes = []
  let publish, automated
  const pending = []
  let eventReader
  const emit = (event) => {
    if (eventReader) { const receive = eventReader; eventReader = undefined; receive({ value: event, done: false }) }
    else pending.push(event)
  }
  const events = {
    [Symbol.asyncIterator]() { return this },
    next() {
      if (pending.length) return Promise.resolve({ value: pending.shift(), done: false })
      return new Promise((resolve) => { eventReader = resolve })
    },
  }
  const ctx = {
    // Native config loading can precede the agent catalog applying configured models.
    location, agent: { list: async () => ({ data: [
      { id: "build", mode: "primary" }, { id: "general" }, { id: "explore" },
    ] }) },
    session: { hook: async (name, call) => { hooks[name] = call } },
    tool: { hook: async (name, call) => { hooks[name] = call } },
    storage: {
      get: async (key) => structuredClone(seen.get(key)),
      set: async (key, value) => { seen.set(key, structuredClone(value)) },
      remove: async (key) => { seen.delete(key) },
    },
    event: { subscribe: ({ signal }) => {
      signal.addEventListener("abort", () => eventReader?.({ done: true }), { once: true })
      return events
    } },
  }
  const native = {
    config: async () => [{
      type: "document", path: directory + "/opencode.json",
      info: { agents: { general: { model: model(selected) }, explore: { model: model("explore") } } },
    }],
    selection: async (id) => id === "manual" ? {
      type: "model-switched", time: { created: Date.now() + 100 }, model: model("picked"),
    } : null,
    active: async () => ["running", "other-role"],
    queued: async (id) => id === "queued",
  }
  const waitForActive = new Promise((resolve) => { publish = resolve })
  const waitForAutomation = new Promise((resolve) => { automated = resolve })
  const stop = await setupSettingsRouting(ctx, {
    native,
    getSession: async (id) => sessions.get(id),
    rootOf: async () => sessions.get("main"),
    switchModel: async (session, target) => {
      changes.push(session.id)
      sessions.set(session.id, { ...session, model: target })
      if (changes.length === 2) publish()
      if (session.id === "automation") automated()
    },
  })
  try {
    await hooks.prompt({ sessionID: "idle" }) // take the old effective baseline
    emit({ type: "session.inbox.enqueued", data: { sessionID: "queued", inboxID: "next", item: { type: "user" } } })
    await hooks["execute.before"]({ tool: "subagent", sessionID: "main", id: "permission-pending",
      input: { sessionID: "running", model: "fixture/old", prompt: "Still waiting for permission." } })
    selected = "new"
    emit({ type: "agent.updated", location, created: Date.now() })
    let activeTimeout
    try {
      await Promise.race([waitForActive, new Promise((_, reject) => {
        activeTimeout = setTimeout(() => reject(new Error("running and queued changes were not applied")), 1500)
      })])
    } finally {
      clearTimeout(activeTimeout)
    }
    assert.deepEqual([...changes].sort(), ["queued", "running"])
    assert.equal(sessions.get("idle").model.id, "old")
    await hooks.prompt({ sessionID: "idle" })
    assert.equal(sessions.get("idle").model.id, "new")
    sessions.set("manual", { ...sessions.get("manual"), model: model("picked") })
    await hooks.prompt({ sessionID: "manual" })
    assert.equal(sessions.get("manual").model.id, "picked")
    await hooks["execute.before"]({
      tool: "subagent", sessionID: "main", id: "same-call",
      input: { sessionID: "explicit", model: "fixture/old", prompt: "Continue on the old model." },
    })
    await hooks.prompt({ sessionID: "explicit", prompt: { text: "Continue on the old model." } })
    assert.equal(sessions.get("explicit").model.id, "old")
    await hooks["execute.after"]({ tool: "subagent", id: "same-call", input: { sessionID: "explicit" } })
    await hooks.prompt({ sessionID: "explicit" })
    assert.equal(sessions.get("explicit").model.id, "old")
    assert.deepEqual([...changes].sort(), ["idle", "queued", "running"])
    emit({ type: "session.inbox.delivered", data: { sessionID: "queued", inboxID: "next" } })
    for (const [sessionID, source] of [["quiet", "notice"], ["automation", "automation"]]) {
      emit({ type: "session.inbox.enqueued", location,
        data: { sessionID, inboxID: "synthetic", item: { type: "synthetic", payload: { metadata: { source } } } } })
    }
    await Promise.race([waitForAutomation, new Promise((_, reject) => {
      setTimeout(() => reject(new Error("automation reconciliation did not run")), 1500).unref()
    })])
    assert.equal(sessions.get("automation").model.id, "new")
    assert.equal(sessions.get("quiet").model.id, "old")
  } finally {
    stop()
  }
})

test("a late agent refresh dates the role change to the save, not an earlier default refresh", () => {
  const initial = nextRouting(null, scope("old", { general: "vendor-a" }), 100, { base: 90, role: 90 })
  const defaultPublished = nextRouting(initial, scope("new", { general: "vendor-a" }), 460, { base: 200, role: 200 })
  const rolePublished = nextRouting(defaultPublished, scope("new", { general: "vendor-b" }), 520, { base: 200, role: 200 })
  assert.equal(pickRoute(rolePublished, "general").since, 200)
  assert.equal(pickRoute(rolePublished, "build").since, 200)
})

test("a cold scope inherits an observed global round, but not across a local override", () => {
  const general = nextRouting(nextRouting(null, scope("old"), 10), scope("new"), 20)
  const cold = nextRouting(null, scope("new"), 30)
  const inherited = inheritRouting(cold, general)
  assert.equal(pickRoute(inherited, "build").since, 20)
  const override = nextRouting(null, {
    defaultModel: { model: model("new"), source: "local" },
    agents: {},
  }, 30)
  assert.equal(pickRoute(inheritRouting(override, general), "build").since, 0)
})
