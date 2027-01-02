import assert from "node:assert/strict"
import test from "node:test"
import { inheritRouting, namedKey, nextRouting, pickRoute, setupSettingsRouting } from "./settings-routing.mjs"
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
    ["main", { id: "main", agent: "general", model: model("old"), location, time: { created: 1 },
      metadata: { "unbound.sidebar": { project: true } } }],
    ...["running", "inherited", "queued", "idle", "other-role", "manual", "explicit", "named", "automation", "quiet", "no-move"].map((id) => [
      id, { id, parentID: "main", agent: id === "other-role" ? "explore" : "general", location,
        time: { created: 1, ...(["running", "inherited"].includes(id) ? { busy: 1 } : {}) },
        ...(id === "inherited" ? {} : { model: model("old") }) },
    ]),
  ])
  let selected = "old"
  const seen = new Map([[namedKey("named"), { at: 1 }]]) // its model was named for this job
  const hooks = {}
  const changes = []
  const preserved = []
  const notices = []
  const selections = new Map()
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
    } : selections.get(id),
    lastAssistant: async (id) => id === "inherited" ? { model: model("old"), time: { created: 2 } } : undefined,
    active: async () => ["running", "inherited", "other-role", "no-move", "named"],
    queued: async (id) => id === "queued",
  }
  const waitForActive = new Promise((resolve) => { publish = resolve })
  const waitForAutomation = new Promise((resolve) => { automated = resolve })
  const routing = await setupSettingsRouting(ctx, {
    native,
    getSession: async (id) => sessions.get(id),
    rootOf: async () => sessions.get("main"),
    onNotice: async (root, entry) => { notices.push({ root: root.id, ...entry }) },
    switchModel: async (session, target) => {
      if (session.id === "no-move") {
        // Placement can keep exactly the same native model for a plan-only settings change.
        preserved.push(session.id)
        return null
      }
      changes.push(session.id)
      sessions.set(session.id, { ...session, model: target })
      selections.set(session.id, { id: "selection-" + changes.length, type: "model-switched",
        time: { created: Date.now() }, previous: session.model, model: target })
      if (changes.length === 3) publish()
      if (session.id === "automation") automated()
      return target
    },
  })
  try {
    await hooks.prompt({ sessionID: "idle" }) // take the old effective baseline
    const previousPluginQueue = globalThis[Symbol.for("unbound.fallback.model-settings:")].queued
    previousPluginQueue.set("queued", new Set(["tracked-before-reload"]))
    emit({ type: "session.inbox.enqueued", created: 1, data: { sessionID: "queued", inboxID: "next", item: { type: "user" } } })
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
    assert.deepEqual([...changes].sort(), ["inherited", "queued", "running"])
    assert.equal(sessions.get("idle").model.id, "old")
    await hooks.prompt({ sessionID: "idle" })
    assert.equal(sessions.get("idle").model.id, "new")
    await hooks.prompt({ sessionID: "named" })
    assert.equal(sessions.get("named").model.id, "old")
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
    assert.deepEqual([...changes].sort(), ["idle", "inherited", "queued", "running"])
    emit({ type: "session.inbox.delivered", data: { sessionID: "queued", inboxID: "next" } })
    emit({ type: "session.inbox.delivered", data: { sessionID: "queued", inboxID: "tracked-before-reload" } })
    for (const [sessionID, source] of [["quiet", "notice"], ["automation", "automation"]]) {
      emit({ type: "session.inbox.enqueued", location,
        data: { sessionID, inboxID: "synthetic", item: { type: "synthetic", payload: { metadata: { source } } } } })
    }
    await Promise.race([waitForAutomation, new Promise((_, reject) => {
      setTimeout(() => reject(new Error("automation reconciliation did not run")), 1500).unref()
    })])
    assert.equal(sessions.get("automation").model.id, "new")
    assert.equal(sessions.get("quiet").model.id, "old")
    await new Promise((resolve) => setImmediate(resolve))
    assert.deepEqual(notices.map(({ root, sessionID, kind }) => [root, sessionID, kind]).sort(),
      [["main", "inherited", "running"], ["main", "queued", "queued"], ["main", "running", "running"]])
    assert.deepEqual(notices.find(({ sessionID }) => sessionID === "inherited").from, model("old"))
    assert.deepEqual(preserved, ["no-move"])
    assert.equal(sessions.get("no-move").model.id, "old")
    assert.deepEqual(await routing.applyToMain("main", model("new"), model("picked"), "general"),
      { ok: false, error: "selection_changed" })
    selections.set("main", { id: "deliberate-main", type: "model-switched", model: model("old"),
      time: { created: Date.now() + 100 } })
    assert.deepEqual(await routing.applyToMain("main", model("new"), model("old"), "general"),
      { ok: false, error: "selection_changed" }, "the settings apply may not claim a newer hand pick")
    selections.delete("main")
    assert.deepEqual(await routing.applyToMain("main", model("new"), model("old"), "general"), { ok: true })
    assert.equal(sessions.get("main").model.id, "new")
    assert.deepEqual(notices.filter(({ sessionID }) => sessionID === "main").map(({ kind, active }) => [kind, active]),
      [["main", false]], "the settings-driven idle main switch is context, not an active notice")
    const runningNotice = notices.find(({ sessionID }) => sessionID === "running")
    const queuedNotice = notices.find(({ sessionID }) => sessionID === "queued")
    assert.equal(await routing.restore("main", runningNotice, Date.now()), "kept")
    await hooks.prompt({ sessionID: "running" })
    assert.equal(sessions.get("running").model.id, "old", "a new prompt must honor the kept model")
    sessions.set("queued", { ...sessions.get("queued"), model: model("picked") })
    assert.equal(await routing.restore("main", queuedNotice, Date.now()), "stale")
    assert.equal(sessions.get("queued").model.id, "picked")
    sessions.set("queued", { ...sessions.get("queued"), model: model("new") })
    selections.set("queued", { id: "newest-hand-pick", type: "model-switched", model: model("new"),
      previous: model("picked"), time: { created: Date.now() } })
    assert.equal(await routing.restore("main", queuedNotice, Date.now()), "stale",
      "switching away and back leaves a newer selection even at the same model")
    const mainNotice = notices.find(({ sessionID }) => sessionID === "main")
    selected = "newer"
    assert.equal(await routing.restore("main", mainNotice, Date.now()), "stale", "a later settings round supersedes Keep")
    assert.equal(sessions.get("main").model.id, "new")
  } finally {
    routing.stop()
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

test("the billing warning follows the actual endpoint and excludes flat plans", async () => {
  const { meteredModelHost } = await import("./index.mjs")
  const provider = (baseURL) => ({ settings: { baseURL } })
  const modelRef = { providerID: "fixture", id: "model" }
  const openScale = provider("https://api.openscale.so/v1")
  const payg = "sk-openscale-payg-fixture"
  assert.equal(meteredModelHost(provider("https://api.openuncensored.com/v1"), null, modelRef), true)
  assert.equal(meteredModelHost(provider("https://api.openuncensored.com.example.invalid/v1"), null, modelRef), false)
  assert.equal(meteredModelHost(provider("http://127.0.0.1/v1"), null, { ...modelRef, providerID: "openuncensored" }), false)
  assert.equal(meteredModelHost(openScale, null, modelRef, payg), true)
  assert.equal(meteredModelHost(openScale, null, modelRef, "sk-openscale-plan-fixture"), false)
  assert.equal(meteredModelHost(openScale, null, modelRef, undefined), false)
  const overridden = { variants: [{ id: "low", settings: { baseURL: "http://127.0.0.1/v1" } }] }
  assert.equal(meteredModelHost(openScale, overridden, { ...modelRef, variant: "low" }, payg), false)
})
test("a notice that can't be saved doesn't hold up the worker", async () => {
  const directory = "/fixture/model-routing/slow-notice"
  const location = { directory }
  const root = { id: "slow-main", location, time: { created: 1 }, metadata: { "unbound.sidebar": { project: true } } }
  const sessions = new Map([[root.id, root], ["slow", { id: "slow", parentID: root.id, agent: "general", location,
    time: { created: 1, busy: 1 }, model: model("old") }]])
  let selected = "old", selection, asked = 0, save
  const hooks = {}, seen = new Map(), saved = new Promise((resolve) => { save = resolve })
  const routing = await setupSettingsRouting({
    location, agent: { list: async () => ({ data: [] }) }, tool: { hook: async () => {} },
    storage: { get: async (key) => seen.get(key), set: async (key, value) => { seen.set(key, value) }, remove: async (key) => { seen.delete(key) } },
    session: { hook: async (name, call) => { hooks[name] = call } },
    event: { subscribe: async function* () { await saved; yield { type: "config.updated", location, created: Date.now() } } },
  }, {
    native: {
      config: async () => [{ type: "document", path: directory + "/opencode.json", info: { agents: { general: { model: "fixture/" + selected } } } }],
      selection: async () => selection, active: async () => ["slow"], queued: async () => false,
    },
    getSession: async (id) => sessions.get(id), rootOf: async () => root,
    onNotice: () => { asked++; return new Promise(() => {}) },
    switchModel: async (value, target) => {
      sessions.set(value.id, { ...value, model: target })
      selection = { id: "switch", type: "model-switched", time: { created: Date.now() + 5 }, previous: value.model, model: target }
      return target
    },
  })
  try {
    await new Promise((resolve) => setTimeout(resolve, 50)) // the first look sets the baseline
    selected = "new"
    save()
    for (let n = 0; n < 50 && !asked; n++) await new Promise((resolve) => setTimeout(resolve, 20))
    assert.equal(asked, 1)
    let timer
    const late = new Promise((resolve) => { timer = setTimeout(resolve, 5000, "late") })
    const first = await Promise.race([hooks["experimental.step"]({ sessionID: "slow" }).then(() => "went on"), late])
    clearTimeout(timer)
    assert.equal(first, "went on")
    assert.equal(sessions.get("slow").model.id, "new")
  } finally {
    routing.stop()
  }
})
test("the add-on's own switch after a save isn't a choice for the worker, a pick or a kept model is", async () => {
  const directory = "/fixture/model-routing/choice"
  const location = { directory }
  const root = { id: "choice-main", location, time: { created: 1 } }
  const sessions = new Map([[root.id, root], ["placed", { id: "placed", parentID: root.id, agent: "general", location,
    time: { created: 1, busy: 1 }, model: model("old") }]])
  let selected = "old", selection, save
  const seen = new Map(), saved = new Promise((resolve) => { save = resolve })
  const pick = (id, at = Date.now()) => {
    const previous = sessions.get("placed").model
    sessions.set("placed", { ...sessions.get("placed"), model: model(id) })
    selection = { id: "row-" + id, type: "model-switched", time: { created: at }, previous, model: model(id) }
  }
  const routing = await setupSettingsRouting({
    location, agent: { list: async () => ({ data: [] }) }, tool: { hook: async () => {} },
    storage: { get: async (key) => seen.get(key), set: async (key, value) => { seen.set(key, value) }, remove: async (key) => { seen.delete(key) } },
    session: { hook: async () => {} },
    event: { subscribe: async function* () { await saved; yield { type: "config.updated", location, created: Date.now() } } },
  }, {
    native: {
      config: async () => [{ type: "document", path: directory + "/opencode.json", info: { agents: { general: { model: "fixture/" + selected } } } }],
      selection: async () => selection, active: async () => ["placed"], queued: async () => false,
    },
    getSession: async (id) => sessions.get(id), rootOf: async () => root,
    // Placement keeps the worker on the other plan, so the switch differs from the setting.
    switchModel: async () => { await new Promise((resolve) => setTimeout(resolve, 5)); pick("new-on-the-other-plan"); return model("new-on-the-other-plan") },
  })
  try {
    await new Promise((resolve) => setTimeout(resolve, 50))
    selected = "new"
    save()
    for (let n = 0; n < 50 && !selection; n++) await new Promise((resolve) => setTimeout(resolve, 20))
    await new Promise((resolve) => setTimeout(resolve, 50))
    assert.equal(sessions.get("placed").model.id, "new-on-the-other-plan")
    assert.equal((await routing.choiceOf("placed")).chosen, false)
    pick("picked", Date.now() + 1)
    assert.equal((await routing.choiceOf("placed")).chosen, true)
  } finally {
    routing.stop()
  }
})