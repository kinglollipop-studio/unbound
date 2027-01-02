import assert from "node:assert/strict"
import { EventEmitter, on } from "node:events"
import test, { afterEach, beforeEach } from "node:test"
import fallbackPlugin, { fallbackFor, shouldWait } from "./index.mjs"
import { combine, NOWHERE, setupPause } from "./pause.mjs"

const LIVE = Symbol.for("unbound.fallback.pause")
const PAUSE = "unbound.fallback.pause:"
const CHOICE = "unbound.fallback.choice:"

function memory() {
  const data = new Map()
  const store = {
    data, scans: 0,
    get: async (key) => data.get(key),
    set: async (key, value) => { data.set(key, value) },
    remove: async (key) => { data.delete(key) },
    scan: async ({ prefix = "", limit = 1000 }) => {
      store.scans++
      return { entries: [...data.entries()].filter(([key]) => key.startsWith(prefix)).slice(0, limit).map(([key, value]) => ({ key, value })) }
    },
  }
  return store
}

function harness({ settings = { fallback: "good/m", agents: {}, planLimit: "ask" }, reading = ({ provider }) => provider === "openai" ? { reached: true, state: "reached", checkedAt: Date.now() } : { reached: false, state: "ok", checkedAt: Date.now() }, planAgents } = {}) {
  const storage = memory()
  const sessions = new Map()
  const transcripts = new Map()
  const hooks = new Map()
  const forms = new Map()
  const wakes = []
  const moved = []
  const compacted = []
  const interrupted = []
  let formSeq = 0
  const queue = []
  let notify = null

  const emit = (type, data) => {
    queue.push({ type, data })
    if (notify) { const wake = notify; notify = null; wake() }
  }

  let onCompact = null
  const ctx = {
    storage,
    rpc: ({ id }) => id === "unbound.limits"
      ? { getLimits: async (input) => reading(input), ...(planAgents ? { getPlanAgents: async () => (typeof planAgents === "function" ? planAgents() : planAgents) } : {}) }
      : { getBackground: async () => ({ settings: { timeZone: "UTC" } }) },
    session: {
      hook: async (name, fn, filter) => {
        const key = filter?.providerID ? `${name}:${filter.providerID}` : name
        const before = hooks.get(key)
        hooks.set(key, before ? async (event) => { await before(event); return fn(event) } : fn)
      },
      get: async ({ sessionID }) => sessions.get(sessionID) ?? null,
      context: async ({ sessionID }) => ({ data: transcripts.get(sessionID) ?? [] }),
      interrupt: async ({ sessionID }) => { interrupted.push(sessionID); emit("session.execution.interrupted", { sessionID }) },
      compact: async ({ sessionID }) => { compacted.push(sessionID); if (onCompact) await onCompact(sessionID) },
      synthetic: async ({ sessionID }) => { wakes.push(sessionID) },
      form: {
        create: async ({ sessionID, ...body }) => {
          const id = `f${++formSeq}`
          forms.set(id, { id, sessionID, body, status: "pending", answer: null })
          return { id }
        },
        get: async ({ formID }) => {
          const form = forms.get(formID)
          return { state: { status: form.status, answer: form.answer } }
        },
        cancel: async ({ formID }) => {
          const form = forms.get(formID)
          if (form && form.status === "pending") form.status = "cancelled"
        },
      },
    },
    event: {
      subscribe: ({ signal }) => ({
        async *[Symbol.asyncIterator]() {
          while (!signal.aborted) {
            if (!queue.length) {
              await new Promise((resolve) => {
                notify = resolve
                signal.addEventListener("abort", resolve, { once: true })
              })
            }
            if (signal.aborted) break
            while (queue.length) yield queue.shift()
          }
        },
      }),
    },
  }

  const addSession = (id, extra = {}) => {
    const session = { id, projectID: "proj-1", ...extra }
    sessions.set(id, session)
    return session
  }

  const start = async () => {
    const pause = await setupPause(ctx, {
      readSettings: async () => ({ settings }),
      usableFallback: async (current, agent, model) => {
        const ref = fallbackFor(current, agent)
        return !ref || (ref.providerID === model.providerID && ref.id === model.id) ? null : ref
      },
      agentOf: async (session) => ({ id: session.agent ?? "build" }),
      move: async (session, from, to, reason) => { moved.push({ sessionID: session.id, from, to, reason }) },
      nameOf: (ref) => `${ref.providerID}/${ref.id}`,
      labelOf: async (ref) => ref.id,
    })
    return pause
  }

  const runCheck = async () => {
    for (const run of globalThis[LIVE].checks) await run()
  }

  return {
    ctx, storage, sessions, transcripts, hooks, forms, wakes, moved, compacted, interrupted,
    emit, addSession, addMessages: (sessionID, messages) => transcripts.set(sessionID, messages), start, runCheck,
    setOnCompact: (fn) => { onCompact = fn },
    reply: (formID, value) => { const form = forms.get(formID); form.status = "answered"; form.answer = { q0: value } },
  }
}

const active = []
beforeEach(() => {
  const live = globalThis[LIVE]
  if (live) { live.asks.clear(); live.refused.clear(); live.unknown.clear(); live.accepted.clear(); live.following.clear(); live.probes?.clear(); live.prompted?.clear(); live.creditWaits?.clear() }
})
afterEach(() => {
  while (active.length) active.pop().stop()
  const live = globalThis[LIVE]
  if (live) { live.asks.clear(); live.refused.clear(); live.unknown.clear(); live.accepted?.clear(); live.following?.clear(); live.probes?.clear(); live.prompted?.clear(); live.creditWaits?.clear() }
})

test("two folders cannot both save revision zero, and unversioned patches merge", async () => {
  const storage = memory()
  async function folder() {
    const { ctx } = harness()
    ctx.storage = storage
    let rpc
    ctx.rpc.register = async (_, handlers) => { rpc = handlers; return { events: { emit: async () => {} } } }
    active.push({ stop: await fallbackPlugin.setup(ctx) })
    return rpc
  }
  const a = await folder(), b = await folder()
  const answers = await Promise.all([a, b].map((client, i) =>
    client.updateFallbacks({ expectedRevision: 0, settings: { fallback: `model/${i}` } })))
  assert.deepEqual(answers.filter(item => !item.ok), [{ ok: false, error: "settings_conflict" }])
  const winner = answers.find(item => item.ok)
  assert.equal((await b.getFallbacks()).settings.fallback, winner.settings.fallback)
  await Promise.all([a, b].map((client, i) => client.updateFallbacks({ settings: { agents: { [`agent${i}`]: "off" } } })))
  const saved = await a.getFallbacks()
  assert.equal(saved.revision, 3)
  assert.deepEqual(saved.settings.agents, { agent0: "off", agent1: "off" })
})

const ref = (providerID, id = "m") => ({ providerID, id })

async function projectPlugin(env, models) {
  let rpc
  const { ctx, hooks, sessions, moved } = env
  ctx.rpc.register = async (_, handlers) => { rpc = handlers; return { events: { emit: async () => {} } } }
  ctx.agent = { list: async (input) => [
    { id: "build" }, { id: "explore", mode: "subagent" }, { id: "general", mode: "subagent" },
    { id: "proactive" }, { id: "title", hidden: true },
    ...(input?.location?.directory === "/project-a" || !input ? [{ id: "reviewer" }] : []),
  ] }
  ctx.model = { list: async () => models }
  ctx.session.switchModel = async ({ sessionID, model }) => { moved.push({ sessionID, model }) }
  active.push({ stop: await fallbackPlugin.setup(ctx) })
  return {
    rpc,
    save: (projectSessionID, agents, expectedRevision) => rpc.updateProjectFallbacks({ projectSessionID, expectedRevision, settings: { agents } }),
    read: (projectSessionID) => rpc.getProjectFallbacks({ projectSessionID }),
    retry: async (sessionID) => {
      const session = sessions.get(sessionID)
      await hooks.get("retry")({ sessionID, agent: session.agent, model: session.model, attempt: 2,
        decision: { retry: false }, error: { type: "provider.invalid-request", status: 400 } })
      return moved.pop()?.model
    },
  }
}

test("project settings keep their own revision and do not edit legacy settings", async () => {
  const env = harness()
  env.addSession("ses_a", { location: { directory: "/project-a" } })
  env.addSession("ses_b", { location: { directory: "/project-b" } })
  env.addSession("ses_worker", { parentID: "ses_a" })
  const first = await projectPlugin(env, []), other = await projectPlugin(env, [])
  const settings = { fallback: "good/m", agents: { explore: "global/m" }, planLimit: "ask" }
  await first.rpc.updateFallbacks({ settings })

  assert.deepEqual(await first.read("ses_a"), { projectSessionID: "ses_a", revision: 0, settings, projectAgents: {} })
  const saves = await Promise.all([first, other].map((plugin) => plugin.save("ses_a", { reviewer: "claude-agent/sonnet#medium" }, 0)))
  assert.equal(saves.filter(({ ok }) => ok).length, 1)
  assert.deepEqual(saves.find(({ ok }) => !ok), { ok: false, projectSessionID: "ses_a", error: "settings_conflict" })
  assert.deepEqual(await first.read("ses_a"), { projectSessionID: "ses_a", revision: 1, settings,
    projectAgents: { reviewer: "claude-agent/sonnet#medium" } })
  for (const agent of ["reviewer", "proactive", "title"]) {
    assert.deepEqual(await other.save("ses_b", { [agent]: "other/m" }, 0),
      { projectSessionID: "ses_b", ok: false, error: `invalid_agent:${agent}` })
  }
  for (const id of ["ses_removed", "ses_worker"]) {
    assert.deepEqual(await first.read(id), { projectSessionID: id, ok: false, error: "invalid_project" })
  }
  assert.deepEqual(await first.rpc.updateProjectFallbacks({ projectSessionID: "ses_a", settings: { planLimit: "continue", agents: {} } }),
    { projectSessionID: "ses_a", ok: false, error: "invalid_setting:agents" })
  assert.deepEqual(await first.save("ses_a", { reviewer: "unqualified" }, 1),
    { projectSessionID: "ses_a", ok: false, error: "invalid_model:reviewer" })
  assert.equal((await first.rpc.getFallbacks()).revision, 1)
  await other.rpc.updateFallbacks({ expectedRevision: 1, settings: { agents: { explore: "new/m" } } })
  assert.equal((await other.read("ses_a")).settings.agents.explore, "new/m")
  const cleared = await other.save("ses_a", { reviewer: null }, 1)
  assert.deepEqual(cleared.projectAgents, {})
  assert.equal(cleared.revision, 2)
  assert.equal((await other.read("ses_b")).revision, 0)
})

test("retry follows exact native worker and fork lineage rather than repository or directory", async () => {
  const env = harness()
  const model = ref("primary"), global = ref("global"), local = ref("local")
  const common = { model, agent: "explore", location: { directory: "/project-a" } }
  const root = env.addSession("ses_a", common)
  env.addSession("ses_b", common)
  env.addSession("ses_parent", { ...common, parentID: "ses_a" })
  const worktree = { ...common, projectID: "linked-git-project", location: { directory: "/other/worktree" } }
  env.addSession("ses_worktree", { ...worktree, parentID: "ses_parent" })
  env.addSession("ses_fork", { ...worktree, fork: { sessionID: "ses_worktree" } })
  env.addSession("ses_unlinked", worktree)
  env.addSession("ses_orphan", { ...worktree, parentID: "ses_missing" })
  env.addSession("ses_loop", { ...worktree, parentID: "ses_loop" })
  env.addSession("ses_ambiguous", { ...worktree, parentID: "ses_a", fork: { sessionID: "ses_b" } })
  const plugin = await projectPlugin(env, [model, global, local])
  await plugin.rpc.updateFallbacks({ settings: { agents: { explore: "global/m" } } })
  assert.equal((await plugin.save("ses_a", { explore: "local/m" })).ok, true)
  assert.equal((await plugin.save("ses_b", { explore: "off" })).ok, true)
  root.location = { directory: "/moved" }

  for (const id of ["ses_a", "ses_worktree", "ses_fork"]) assert.deepEqual(await plugin.retry(id), local)
  assert.equal(await plugin.retry("ses_b"), undefined)
  for (const id of ["ses_unlinked", "ses_orphan", "ses_loop", "ses_ambiguous"]) assert.deepEqual(await plugin.retry(id), global)
  await plugin.save("ses_b", { explore: null })
  assert.deepEqual(await plugin.retry("ses_b"), global)
})

test("private-network preflight runs for a project-only backup, not for off", async () => {
  const env = harness({ reading: () => ({ reached: false }) })
  const model = ref("private")
  const baseURL = "http://127.0.0.1:1/fixture"
  env.addSession("ses_a", { agent: "build", model })
  env.addSession("ses_b", { agent: "build", model })
  const plugin = await projectPlugin(env, [model, ref("good")])
  await plugin.save("ses_a", { build: "good/m" })
  await plugin.save("ses_b", { build: "off" })
  await env.hooks.get("model.request")({ sessionID: "ses_a", agent: "build", model, baseURL })
  const requests = ["ses_a", "ses_b"].map((sessionID) => ({ sessionID, agent: "build", model, request: new Request(baseURL) }))
  await Promise.all(requests.map(env.hooks.get("http.request:private")))
  assert.equal(requests[0].response?.status, 503)
  assert.equal(requests[1].response, undefined)
})

test("a project-only reviewer can switch Claude models but not accounts", async () => {
  const env = harness()
  const opus = { ...ref("claude-agent", "opus"), settings: { configDir: "/fixture/first" }, variants: [{ id: "medium" }] }
  const sonnet = { ...ref("claude-agent", "sonnet"), settings: { configDir: "/fixture/first" },
    variants: [{ id: "medium" }, { id: "other-account", settings: { configDir: "/fixture/second" } }] }
  const otherAccount = { ...ref("claude-agent", "opus-2"), settings: { configDir: "/fixture/second" } }
  env.addSession("ses_a", { agent: "reviewer", model: { ...ref("claude-agent", "opus"), variant: "medium" }, location: { directory: "/project-a" } })
  env.addSession("ses_b", { agent: "reviewer", model: ref("claude-agent", "opus-2"), location: { directory: "/project-a" } })
  env.ctx.provider = { get: async () => ({ data: {} }) }
  const plugin = await projectPlugin(env, [opus, sonnet, otherAccount])
  await plugin.save("ses_a", { reviewer: "claude-agent/sonnet#medium" })
  await plugin.save("ses_b", { reviewer: "claude-agent/sonnet#medium" })
  assert.deepEqual(await plugin.retry("ses_a"), { ...ref("claude-agent", "sonnet"), variant: "medium" })
  assert.equal(await plugin.retry("ses_b"), undefined)
  await plugin.save("ses_a", { reviewer: "claude-agent/sonnet#other-account" })
  assert.equal(await plugin.retry("ses_a"), undefined)
})

test("a moved worker uses its root's visible-agent policy even if the worker's copy hides that agent", async () => {
  const env = harness()
  const model = ref("primary")
  env.addSession("ses_a", { location: { directory: "/project-a" } })
  env.addSession("ses_worker", { parentID: "ses_a", agent: "reviewer", model, location: { directory: "/worktree" } })
  const plugin = await projectPlugin(env, [model, ref("good"), ref("other")])
  env.ctx.agent.list = async (input) => [{ id: "reviewer", hidden: input?.location?.directory !== "/project-a" }]
  await plugin.rpc.updateFallbacks({ settings: { fallback: "good/m" } })

  await plugin.save("ses_a", { reviewer: "other/m" })
  assert.deepEqual(await plugin.retry("ses_worker"), ref("other"))
  await plugin.save("ses_a", { reviewer: "off" })
  assert.equal(await plugin.retry("ses_worker"), undefined)
  await plugin.save("ses_a", { reviewer: null })
  assert.deepEqual(await plugin.retry("ses_worker"), ref("good"))
})

test("a worker in its own worktree starts helpers on the project's model for their kind, and a named model is noted", async () => {
  const env = harness()
  const before = [], after = []
  env.ctx.tool = { hook: async (name, call) => { (name === "execute.before" ? before : after).push(call) } }
  env.addSession("ses_a", { location: { directory: "/project-a" } })
  env.addSession("ses_worker", { parentID: "ses_a", agent: "general", location: { directory: "/worktree" } })
  await projectPlugin(env, [])
  env.ctx.agent.list = async (input) => [{ id: "general",
    model: input?.location?.directory === "/project-a" ? { ...ref("local"), variant: "low" } : ref("main") }]
  const startOf = async (sessionID, id, input) => {
    const event = { tool: "subagent", sessionID, id, input }
    for (const call of before) await call(event)
    for (const call of after) await call({ ...event, status: "completed", result: { metadata: { sessionID: `ses_${id}` } } })
    return event.input.model
  }
  assert.equal(await startOf("ses_worker", "helper", { agent: "general" }), "local/m#low")
  assert.equal(await startOf("ses_a", "plain", { agent: "general" }), undefined)
  assert.equal(await startOf("ses_worker", "resumed", { agent: "general", sessionID: "ses_helper" }), undefined)
  assert.equal(await startOf("ses_worker", "chosen", { agent: "general", model: "good/m" }), "good/m")
  const noted = [...env.ctx.storage.data.keys()].filter((key) => key.includes("named:"))
  assert.deepEqual(noted.map((key) => key.split("named:")[1]), ["ses_chosen"])
})
test("a manual variant selection is not restored away, but explicit and implicit Default are equivalent", async () => {
  const env = harness({ reading: () => ({ reached: false }) })
  const primary = ref("original"), backup = ref("backup")
  const plugin = await projectPlugin(env, [primary, backup])
  for (const variant of ["other-account", "default"]) {
    const id = `ses_${variant}`
    env.addSession(id, { agent: "build", model: { ...backup, variant } })
    await env.storage.set(`unbound.fallback.session:${id}`, { active: { from: primary, to: backup }, changes: [] })
    await env.hooks.get("prompt")({ sessionID: id })
  }
  assert.deepEqual(env.moved, [{ sessionID: "ses_default", model: primary }])
  assert.deepEqual((await plugin.rpc.getChanges({ sessionID: "ses_other-account" })).changes, [])
})

test("Ask me holds exhausted plans and offers only the worker's usable project backup", async () => {
  const reached = new Set(["openai", "spent"])
  const env = harness({ reading: ({ provider }) => ({ reached: reached.has(provider),
    hasCredits: provider === "openai", checkedAt: Date.now() }) })
  const model = ref("openai")
  env.addSession("ses_a", { projectID: "a" })
  env.addSession("ses_worker_a", { parentID: "ses_a", agent: "general", model })
  env.addSession("ses_b", { projectID: "b" })
  env.addSession("ses_worker_b", { parentID: "ses_b", agent: "general", model })
  const create = env.ctx.session.form.create
  env.ctx.session.form.create = async (input) => {
    const { id } = await create(input)
    env.reply(id, "wait")
    return { id }
  }
  const plugin = await projectPlugin(env, [model, ref("good"), ref("spent")])
  await plugin.save("ses_a", { general: "good/m" })
  await plugin.save("ses_b", { general: "spent/m" })

  const requests = ["ses_worker_a", "ses_worker_b"].map((sessionID) => ({ sessionID, kind: "primary", model }))
  await Promise.all(requests.map(env.hooks.get("model.request")))
  assert.deepEqual(requests.map(({ baseURL }) => baseURL), [NOWHERE, NOWHERE])
  assert.deepEqual(env.moved, [])
  assert.deepEqual([...env.forms.values()].map((form) => [form.sessionID, form.body.fields[0].options.map(({ value }) => value)]).sort(),
    [["ses_a", ["switch", "wait", "credits"]], ["ses_b", ["wait", "credits"]]])
})

test("a failed connection probe does not wait out another native retry", () => {
  const event = { attempt: 2, decision: { retry: true, delay: 2300 } }
  const error = { type: "provider.internal", status: 503 }
  assert.equal(shouldWait({ ...event, error: { ...error, message: "The computer that runs this model can't be reached." } }), false)
  assert.equal(shouldWait({ ...event, error: { ...error, message: "Try again later" } }), true)
})

test("Claude fallback uses the configured account and cannot jump to another one", async (t) => {
  const { addSession, ctx, hooks, storage } = harness()
  const providerID = "claude-agent", next = { providerID, id: "next" }
  const current = { providerID, id: "current" }
  const row = { ...current, settings: { configDir: "/fixture/first" } }
  const target = { ...next }
  let configured = "/fixture/first"
  const switched = []
  addSession("claude-chat", { model: current })
  await storage.set("unbound.fallback.settings", { settings: { fallback: `${providerID}/${next.id}`, planLimit: "continue" } })
  ctx.model = { list: async () => [row, target] }
  ctx.provider = { get: async () => ({ data: { settings: { configDir: configured } } }) }
  ctx.agent = { list: async () => [{ id: "build" }] }
  ctx.session.switchModel = async ({ model }) => { switched.push(model) }
  ctx.rpc.register = async () => ({ events: { emit: async () => {} } })
  active.push({ stop: await fallbackPlugin.setup(ctx) })
  const retry = () => hooks.get("retry")({ sessionID: "claude-chat", agent: "build", model: current,
    attempt: 2, decision: { retry: false }, error: { type: "provider.auth" } })

  await retry()
  assert.deepEqual(switched.splice(0), [next], "an unpinned target uses the provider's configured account")
  configured = "/fixture/second"
  await retry()
  assert.deepEqual(switched, [], "an unpinned target cannot inherit a different account")

  target.settings = { configDir: "/fixture/first" }
  await retry()
  assert.deepEqual(switched.splice(0), [next], "a model pin overrides the provider default")

  target.variants = [{ id: "other", settings: { configDir: "/fixture/second" } }]
  await storage.set("unbound.fallback.settings", { settings: { fallback: `${providerID}/${next.id}#other`, planLimit: "continue" } })
  await retry()
  assert.deepEqual(switched, [], "the chosen variant cannot override the account for an automatic switch")

  delete row.settings
  delete target.settings
  delete target.variants
  await storage.set("unbound.fallback.settings", { settings: { fallback: `${providerID}/${next.id}`, planLimit: "continue" } })
  configured = ["/fixture/first", "/fixture/second"]
  await retry()
  assert.deepEqual(switched, [], "a pool that can rotate between accounts cannot prove a same-account switch")

  configured = undefined
  await retry()
  assert.deepEqual(switched.splice(0), [next], "two models can share the same implicit account")

  configured = ["/fixture/first", "/fixture/second"]
  row.experimental = { defaultVariant: "first" }
  row.variants = [{ id: "first", settings: { configDir: "/fixture/first" } }]
  target.settings = { configDir: "/fixture/first" }
  await retry()
  assert.deepEqual(switched, [], "a catalog default variant does not prove the variant used by the request")

  configured = "/fixture/first"
  row.settings = { configDir: "/fixture/first" }
  target.variants = [{ id: "unset", settings: { configDir: null } }]
  await storage.set("unbound.fallback.settings", { settings: { fallback: `${providerID}/${next.id}#unset`, planLimit: "continue" } })
  await retry()
  assert.deepEqual(switched, [], "null overrides a directory pin instead of inheriting it")

  target.settings.apiKey = "fixture-token"
  await storage.set("unbound.fallback.settings", { settings: { fallback: `${providerID}/${next.id}`, planLimit: "continue" } })
  await retry()
  assert.deepEqual(switched, [], "the same directory does not prove the same account with a credential override")

  delete target.settings.apiKey
  target.settings.authToken = ""
  await retry()
  assert.deepEqual(switched, [], "an empty token can still override the native environment")

  delete target.settings.authToken
  row.settings.baseURL = target.settings.baseURL = "https://${AWS_REGION}.example.invalid"
  row.settings.region = "west"
  target.settings.region = "east"
  await retry()
  assert.deepEqual(switched, [], "equal endpoint templates can resolve to different endpoints")

  const originalDirectory = process.env.CLAUDE_CONFIG_DIR
  t.after(() => {
    if (originalDirectory === undefined) delete process.env.CLAUDE_CONFIG_DIR
    else process.env.CLAUDE_CONFIG_DIR = originalDirectory
  })
  process.env.CLAUDE_CONFIG_DIR = ""
  configured = undefined
  delete row.settings
  target.settings = { configDir: "." }
  await retry()
  assert.deepEqual(switched, [], "an unknown inherited directory is not an explicit working-directory pin")
})

test("workers hitting the same project wait together all resume, including across folder copies", async () => {
  let reached = true
  const options = { reading: () => ({ reached, state: reached ? "reached" : "ok", checkedAt: Date.now() }) }
  const a = harness(options), b = harness(options)
  b.ctx.storage = a.storage
  for (const env of [a, b]) {
    env.addSession("root")
    for (const id of ["child1", "child2"]) env.addSession(id, { parentID: "root" })
    active.push(await env.start())
  }
  await a.storage.set(`${CHOICE}proj-1:openai`, { answer: "wait", model: "m", until: Date.now() + 60_000 })
  await Promise.all([a, b].map((env, i) => env.hooks.get("model.request")({
    sessionID: `child${i + 1}`, kind: "primary", model: { providerID: "openai", id: "m" },
  })))
  reached = false
  await a.runCheck()
  assert.deepEqual(a.wakes.sort(), ["child1", "child2", "root"])
  assert.deepEqual(b.wakes, [])
})

test("a temporary read failure keeps a paused group pending without blocking other groups", async () => {
  const env = harness({ reading: () => ({ reached: false, state: "ok" }) })
  const pause = await env.start()
  active.push(pause)
  const wait = { state: "waiting", provider: "openai", model: "m", project: "proj-1", since: 1 }
  for (const id of ["root", "first", "second", "other"]) env.addSession(id)
  await env.storage.set(`${PAUSE}root`, { ...wait, sessions: ["first", "second", "gone"] })
  await env.storage.set(`${PAUSE}other`, wait)
  const get = env.ctx.session.get
  env.ctx.session.get = async input => {
    if (input.sessionID === "second") throw new Error("temporary read failure")
    if (input.sessionID === "gone") throw Object.assign(new Error("missing"), { status: 404 })
    return get(input)
  }
  await env.runCheck()
  assert.deepEqual(env.wakes, ["other"])
  assert.equal((await pause.list()).length, 1)
  env.ctx.session.get = get
  await env.runCheck()
  await env.runCheck()
  assert.deepEqual(env.wakes, ["other", "first", "second", "root"])
  assert.deepEqual(await pause.list(), [])
})

test("a retry after a rejected resume skips children that already resumed", async () => {
  const env = harness({ reading: () => ({ reached: false, state: "ok" }) })
  const pause = await env.start()
  active.push(pause)
  for (const id of ["root", "first", "second", "other"]) env.addSession(id)
  const wait = { state: "waiting", provider: "openai", model: "m", project: "proj-1", since: 1 }
  await env.storage.set(`${PAUSE}root`, { ...wait, sessions: ["root", "first", "second"] })
  await env.storage.set(`${PAUSE}other`, wait)
  const resume = env.ctx.session.synthetic
  env.ctx.session.synthetic = async input => {
    if (input.sessionID === "second") throw new Error("not delivered")
    await resume(input)
  }
  await env.runCheck()
  assert.deepEqual(env.wakes, ["first", "other"])
  env.ctx.session.synthetic = resume
  await env.runCheck()
  assert.deepEqual(env.wakes, ["first", "other", "second", "root"])
  assert.deepEqual(await pause.list(), [])
})

test("a worker joining during recovery resumes before one root wake", async () => {
  const env = harness({ reading: () => ({ reached: false, state: "ok" }) })
  const pause = await env.start()
  active.push(pause)
  for (const id of ["root", "first", "late"]) env.addSession(id)
  const wait = { state: "waiting", provider: "openai", model: "m", project: "proj-1", since: 1 }
  await env.storage.set(`${PAUSE}root`, { ...wait, sessions: ["first"] })
  env.ctx.session.synthetic = async ({ sessionID }) => {
    env.wakes.push(sessionID)
    if (sessionID === "first") await env.storage.set(`${PAUSE}root`, { ...wait, sessions: ["first", "late"] })
  }
  await env.runCheck()
  await env.runCheck()
  assert.deepEqual(env.wakes, ["first", "late", "root"])
  assert.deepEqual(await pause.list(), [])
})

test("a lost resume receipt reuses the same native message ID only for that pause and session", async () => {
  const env = harness({ reading: () => ({ reached: false, state: "ok" }) })
  active.push(await env.start())
  for (const id of ["root", "child"]) env.addSession(id)
  const wait = { state: "waiting", provider: "openai", model: "m", project: "proj-1", sessions: ["child"] }
  const ids = []
  env.ctx.session.synthetic = async ({ id }) => {
    ids.push(id)
    if (ids.length === 1) throw new Error("receipt lost")
  }
  await env.storage.set(`${PAUSE}root`, { ...wait, since: 1 })
  await env.runCheck()
  await env.runCheck()
  await env.storage.set(`${PAUSE}root`, { ...wait, since: 2 })
  await env.runCheck()
  assert.equal(ids.length, 5)
  assert.match(ids[0], /^msg_/)
  assert.equal(ids[0], ids[1])
  assert.equal(new Set(ids).size, 4)
})

test("a new prompt during recovery cancels the pending wake", async () => {
  const env = harness({ reading: () => ({ reached: false, state: "ok" }) })
  const pause = await env.start()
  active.push(pause)
  const root = env.addSession("root")
  await env.storage.set(`${PAUSE}root`, { state: "waiting", provider: "openai", model: "m", project: "proj-1", since: 1 })
  env.ctx.session.get = async () => { await pause.onPrompt({}, root); return root }
  await env.runCheck()
  assert.deepEqual(env.wakes, [])
  assert.deepEqual(await pause.list(), [])
})

test("combine keeps a refusal through its hold window and clears after a later reading", () => {
  assert.equal(combine({ reached: false, checkedAt: 3 }, { at: 2, holdUntil: 6, until: 9 }, 5).reached, true)
  assert.equal(combine({ reached: false, checkedAt: 3 }, { at: 2, holdUntil: 6, until: 9 }, 5).hasCredits, false)
  assert.equal(combine({ reached: false, checkedAt: 7 }, { at: 2, holdUntil: 6, until: 9 }, 8).reached, false)
  assert.equal(combine({ reached: false, checkedAt: 3 }, { at: 2, until: 9 }, 5).reached, false)
})

test("plan-limit refusal holds against an immediate near reading and caps retries", async () => {
  let freshCalls = 0
  let checkedAt = Date.now()
  const settings = { fallback: "good/m", agents: {}, planLimit: "ask" }
  const env = harness({
    settings,
    reading: ({ fresh }) => {
      if (fresh) freshCalls++
      return { state: "near", reached: false, hasCredits: true, checkedAt }
    },
  })
  env.addSession("s1")
  const pause = await env.start()
  active.push(pause)

  const retryEvent = (attempt, type = "provider.chatgpt-limit") => ({
    sessionID: "s1",
    attempt,
    model: { providerID: "openai", id: "m" },
    error: { type },
    decision: { retry: false, delay: 0 },
  })

  // First refusal retries once so model.request can pause and ask.
  const first = retryEvent(2)
  assert.equal(await pause.onRetry(first), true)
  assert.deepEqual(first.decision, { retry: true, delay: 0 })

  // A usage refresh that completes immediately after the refusal still reports reached: false.
  checkedAt = Date.now() + 50
  const limit = await pause.limitOf({ providerID: "openai", id: "m" })
  assert.equal(limit.reached, true)
  assert.equal(limit.hasCredits, false)
  assert.equal(freshCalls, 1, "the refusal checks current allowance before deciding")

  // If a second refusal still occurs on the same failure chain, ask mode stops instead of looping.
  const second = retryEvent(3)
  assert.equal(await pause.onRetry(second), true)
  assert.deepEqual(second.decision, { retry: false })

  // Fallback mode hands off instead of retrying forever.
  settings.planLimit = "fallback"
  const fbFirst = retryEvent(2)
  assert.equal(await pause.onRetry(fbFirst), true)
  assert.deepEqual(fbFirst.decision, { retry: true, delay: 0 })
  const fbSecond = retryEvent(3)
  assert.equal(await pause.onRetry(fbSecond), false)

  // A transient first failure still lets a plan-limit refusal on the same chain retry once, then stop.
  settings.planLimit = "ask"
  assert.equal(await pause.onRetry(retryEvent(2, "provider.internal")), false)
  const afterTransient = retryEvent(3)
  assert.equal(await pause.onRetry(afterTransient), true)
  assert.deepEqual(afterTransient.decision, { retry: true, delay: 0 })
  const third = retryEvent(4)
  assert.equal(await pause.onRetry(third), true)
  assert.deepEqual(third.decision, { retry: false })
})

test("refusal retry pauses and switches even when usage endpoint immediately reports near", async () => {
  let checkedAt = Date.now()
  const env = harness({
    reading: ({ provider }) => provider === "openai"
      ? { state: "near", reached: false, hasCredits: true, checkedAt }
      : { state: "ok", reached: false, checkedAt },
  })
  env.addSession("s1")
  const pause = await env.start()
  active.push(pause)

  const first = { sessionID: "s1", attempt: 2, model: { providerID: "openai", id: "m" }, error: { type: "provider.chatgpt-limit" }, decision: { retry: false, delay: 0 } }
  assert.equal(await pause.onRetry(first), true)
  assert.deepEqual(first.decision, { retry: true, delay: 0 })

  // Usage refresh finishes right after the refusal with reached: false.
  checkedAt = Date.now() + 50
  const req = { sessionID: "s1", kind: "primary", model: { providerID: "openai", id: "m" } }
  const held = env.hooks.get("model.request")(req)
  await new Promise((resolve) => setTimeout(resolve, 50))
  assert.equal(env.forms.size, 1)
  const [form] = env.forms.values()
  assert.deepEqual(form.body.fields[0].options.map((o) => o.value), ["switch", "wait"])
  env.reply(form.id, "switch")
  await held
  assert.equal(req.baseURL, "http://127.0.0.1:1/v1")

  const switched = { sessionID: "s1", attempt: 3, model: { providerID: "openai", id: "m" }, error: { type: "provider.transport" }, decision: { retry: false, delay: 0 } }
  assert.equal(await pause.onRetry(switched), true)
  assert.deepEqual(switched.decision, { retry: true, delay: 0 })
  assert.equal(env.moved.length, 1)
  assert.equal(env.moved[0].to.providerID, "good")
})

test("prompting a waiting chat after switching providers keeps sibling waiting chats paused", async () => {
  const env = harness()
  const chat1 = env.addSession("chat1")
  env.addSession("chat2")
  const pause = await env.start()
  active.push(pause)

  const until = Date.now() + 3_600_000
  await env.storage.set(`${CHOICE}proj-1:openai`, { answer: "wait", model: "m", target: "good/m", until, at: 100 })
  await env.storage.set(`${PAUSE}chat1`, { state: "waiting", provider: "openai", model: "m", project: "proj-1" })
  await env.storage.set(`${PAUSE}chat2`, { state: "waiting", provider: "openai", model: "m", project: "proj-1" })

  await pause.onPrompt({}, chat1)
  await env.hooks.get("model.request")({ sessionID: "chat1", kind: "primary", model: { providerID: "other", id: "m" } })
  await env.runCheck()

  assert.deepEqual(env.wakes, [])
  assert.deepEqual((await pause.list()).map((item) => [item.sessionID, item.state]), [["chat2", "waiting"]])
  assert.equal((await env.storage.get(`${CHOICE}proj-1:openai`))?.answer, "wait")
})

test("prompting a waiting chat on the same provider asks again without waking siblings when open or stopped", async () => {
  const env = harness()
  const chat1 = env.addSession("chat1")
  env.addSession("chat2")
  const pause = await env.start()
  active.push(pause)

  const until = Date.now() + 3_600_000
  await env.storage.set(`${CHOICE}proj-1:openai`, { answer: "wait", model: "m", target: "good/m", until, at: 100 })
  await env.storage.set(`${PAUSE}chat1`, { state: "waiting", provider: "openai", model: "m", project: "proj-1" })
  await env.storage.set(`${PAUSE}chat2`, { state: "waiting", provider: "openai", model: "m", project: "proj-1" })

  await pause.onPrompt({}, chat1)
  const req = { sessionID: "chat1", kind: "primary", model: { providerID: "openai", id: "m" } }
  const asking = env.hooks.get("model.request")(req)

  // Wait past one ask() poll cycle so we confirm the existing "wait" choice does not close chat1's form.
  await new Promise((resolve) => setTimeout(resolve, 1_200))
  assert.equal(env.forms.size, 1)
  const [form] = env.forms.values()
  assert.equal(form.status, "pending")

  // A periodic check while chat1 is asking must not wake chat2.
  await env.runCheck()
  assert.deepEqual(env.wakes, [])
  assert.equal((await env.storage.get(`${PAUSE}chat2`))?.state, "waiting")

  // Stopping chat1's question keeps the project's "wait" choice because chat2 is still waiting.
  env.emit("session.execution.interrupted", { sessionID: "chat1" })
  await asking
  await env.runCheck()
  assert.deepEqual(env.wakes, [])
  assert.equal((await env.storage.get(`${CHOICE}proj-1:openai`))?.answer, "wait")
  assert.equal((await env.storage.get(`${PAUSE}chat2`))?.state, "waiting")

  // If both chats re-ask and one answers "wait", the other closes its form and waits too.
  await env.storage.set(`${PAUSE}chat1`, { state: "waiting", provider: "openai", model: "m", project: "proj-1" })
  await pause.onPrompt({}, chat1)
  await pause.onPrompt({}, env.sessions.get("chat2"))
  const ask1 = env.hooks.get("model.request")({ sessionID: "chat1", kind: "primary", model: { providerID: "openai", id: "m" } })
  const ask2 = env.hooks.get("model.request")({ sessionID: "chat2", kind: "primary", model: { providerID: "openai", id: "m" } })
  await new Promise((resolve) => setTimeout(resolve, 50))
  const [form1, form2] = [...env.forms.values()].slice(-2)
  env.reply(form1.id, "wait")
  await Promise.all([ask1, ask2])
  assert.equal(form2.status, "cancelled")
  assert.equal((await env.storage.get(`${PAUSE}chat1`))?.state, "waiting")
  assert.equal((await env.storage.get(`${PAUSE}chat2`))?.state, "waiting")
})

test("stopping the only waiting chat's re-ask clears wait, and answering switch wakes siblings", async () => {
  const env = harness()
  const chat1 = env.addSession("chat1")
  const pause = await env.start()
  active.push(pause)

  const until = Date.now() + 3_600_000
  await env.storage.set(`${CHOICE}proj-1:openai`, { answer: "wait", model: "m", target: "good/m", until, at: 100 })
  await env.storage.set(`${PAUSE}chat1`, { state: "waiting", provider: "openai", model: "m", project: "proj-1" })

  await pause.onPrompt({}, chat1)
  const firstReq = { sessionID: "chat1", kind: "primary", model: { providerID: "openai", id: "m" } }
  const firstAsk = env.hooks.get("model.request")(firstReq)
  await new Promise((resolve) => setTimeout(resolve, 50))
  env.emit("session.execution.interrupted", { sessionID: "chat1" })
  await firstAsk
  assert.equal(await env.storage.get(`${CHOICE}proj-1:openai`), undefined)

  // Now with chat1 and chat2 waiting, answering "switch" on chat1 wakes chat2 on check().
  env.addSession("chat2")
  await env.storage.set(`${CHOICE}proj-1:openai`, { answer: "wait", model: "m", target: "good/m", until, at: 200 })
  await env.storage.set(`${PAUSE}chat1`, { state: "waiting", provider: "openai", model: "m", project: "proj-1" })
  await env.storage.set(`${PAUSE}chat2`, { state: "waiting", provider: "openai", model: "m", project: "proj-1" })

  await pause.onPrompt({}, chat1)
  const secondReq = { sessionID: "chat1", kind: "primary", model: { providerID: "openai", id: "m" } }
  const secondAsk = env.hooks.get("model.request")(secondReq)
  await new Promise((resolve) => setTimeout(resolve, 50))
  const form = [...env.forms.values()].at(-1)
  env.reply(form.id, "switch")
  await secondAsk
  await env.runCheck()
  assert.deepEqual(env.wakes, ["chat2"])
})

test("check keeps waiting chats paused when choice is missing and limit is still reached", async () => {
  let current = { reached: true, state: "reached", checkedAt: Date.now() }
  const env = harness({ reading: () => current })
  env.addSession("chat1")
  env.addSession("chat2")
  const pause = await env.start()
  active.push(pause)

  await env.storage.set(`${PAUSE}chat1`, { state: "waiting", provider: "openai", model: "m", project: "proj-1" })
  await env.runCheck()
  assert.deepEqual(env.wakes, [])

  current = { reached: false, state: "ok", checkedAt: Date.now() }
  await env.runCheck()
  assert.deepEqual(env.wakes, ["chat1"])

  // A provider without a usage endpoint still wakes once its wait choice expires.
  current = { reached: null, state: "unknown", checkedAt: null }
  await env.storage.set(`${CHOICE}proj-1:quota`, { answer: "wait", model: "m", target: null, until: Date.now() - 1 })
  await env.storage.set(`${PAUSE}chat2`, { state: "waiting", provider: "quota", model: "m", project: "proj-1" })
  await env.runCheck()
  assert.deepEqual(env.wakes, ["chat1", "chat2"])
})

test("automatic compaction still wakes after compact() emits a manual compaction event", async () => {
  const env = harness({ settings: { fallback: "good/m", agents: {}, planLimit: "fallback" } })
  env.addSession("auto-chat")
  env.addSession("manual-chat")
  const pause = await env.start()
  active.push(pause)

  // Reproduce the event loop delivering compact()'s manual event before compact() resolves.
  env.setOnCompact(async (sessionID) => {
    env.emit("session.compaction.started", { sessionID, reason: "manual" })
    await new Promise((resolve) => setTimeout(resolve, 20))
  })

  env.emit("session.compaction.started", { sessionID: "auto-chat", reason: "auto" })
  await new Promise((resolve) => setTimeout(resolve, 20))
  await env.hooks.get("model.request")({ sessionID: "auto-chat", kind: "compaction", model: { providerID: "openai", id: "m" } })
  assert.deepEqual(env.compacted, ["auto-chat"])
  assert.deepEqual(env.wakes, ["auto-chat"])
  assert.equal(env.moved[0].to.providerID, "good")

  // A manual compaction started by the owner must still stay quiet afterwards.
  env.emit("session.compaction.started", { sessionID: "manual-chat", reason: "manual" })
  await new Promise((resolve) => setTimeout(resolve, 20))
  await env.hooks.get("model.request")({ sessionID: "manual-chat", kind: "compaction", model: { providerID: "openai", id: "m" } })
  assert.deepEqual(env.compacted, ["auto-chat", "manual-chat"])
  assert.deepEqual(env.wakes, ["auto-chat"])
})

test("credits accepted for one model's limit are not spent on the plan's own limit", async () => {
  const label = (model) => model.includes("spark") ? "weekly ChatGPT allowance for Codex Spark" : "weekly ChatGPT allowance"
  const env = harness({ reading: ({ model }) => ({ reached: true, state: "reached", hasCredits: true, label: label(model), checkedAt: Date.now() }) })
  env.addSession("s1")
  active.push(await env.start())
  const request = env.hooks.get("model.request")
  const ask = async (id) => {
    const event = { sessionID: "s1", kind: "prompt", model: { providerID: "openai", id }, headers: {} }
    const before = env.forms.size
    let done = false
    const run = Promise.resolve(request(event)).finally(() => { done = true })
    await new Promise((resolve) => setTimeout(resolve, 100))
    const asked = env.forms.size > before
    if (asked) env.reply(`f${env.forms.size}`, "credits")
    await run
    assert.equal(done, true)
    return asked
  }
  assert.equal(await ask("codex-spark"), true)
  assert.equal(await ask("codex-spark"), false)
  assert.equal(await ask("codex"), true)
  assert.equal(await ask("codex"), false)
  assert.equal(await ask("codex-spark"), false)
})

test("an agent without a fallback asks for itself and leaves the project's switch alone", async () => {
  const settings = { fallback: "good/m", agents: { explore: "off" }, planLimit: "ask" }
  const env = harness({ settings })
  env.addSession("chat1", { agent: "build" })
  env.addSession("sub1", { parentID: "chat1", agent: "explore" })
  env.addSession("chat2", { agent: "build" })
  const pause = await env.start()
  active.push(pause)

  const model = { providerID: "openai", id: "m" }
  const ask = (sessionID) => env.hooks.get("model.request")({ sessionID, kind: "primary", model })
  const moves = (sessionID) => pause.onRetry({ sessionID, attempt: 1, model, error: { type: "provider.transport" }, decision: { retry: false, delay: 0 } })
  const answer = async (sessionID, value) => {
    const run = ask(sessionID)
    await new Promise((resolve) => setTimeout(resolve, 50))
    const form = [...env.forms.values()].at(-1)
    env.reply(form.id, value)
    await run
    return form.body.fields[0].options.map((option) => option.value)
  }

  assert.ok((await answer("chat1", "switch")).includes("switch"))
  assert.equal(await moves("chat1"), true)

  assert.deepEqual(await answer("sub1", "wait"), ["wait"])
  assert.equal(await moves("sub1"), false)
  await env.runCheck()
  assert.equal(env.wakes.length, 0)
  assert.equal((await env.storage.get(`${PAUSE}chat1`))?.state, "waiting")

  await ask("chat2")
  assert.equal(env.forms.size, 2)
  assert.equal(await moves("chat2"), true)

  // Nothing switches to a fallback that the owner removed.
  settings.fallback = null
  assert.deepEqual(await answer("chat2", "wait"), ["wait"])
  assert.equal(await moves("chat2"), false)
  assert.equal(env.moved.length, 2)
})

test("plan-limit redirect to NOWHERE does not attach the private-host probe to cloud providers", async () => {
  const storage = memory()
  const hooks = []
  const sessions = new Map([["s1", { id: "s1", projectID: "proj-1" }]])
  const ctx = {
    storage,
    rpc: (spec) => spec.id === "unbound.limits"
      ? { getLimits: async ({ provider }) => provider === "openai" ? { reached: true, state: "reached", checkedAt: Date.now() } : { reached: false, state: "ok", checkedAt: Date.now() } }
      : { getBackground: async () => ({ settings: { timeZone: "UTC" } }) },
    model: { list: async () => [], default: async () => null },
    agent: { list: async () => [{ id: "build" }] },
    session: {
      hook: async (name, fn, filter) => { hooks.push({ name, fn, filter }) },
      get: async ({ sessionID }) => sessions.get(sessionID) ?? null,
      switchModel: async () => {},
      interrupt: async () => {},
      compact: async () => {},
      synthetic: async () => {},
      form: { create: async () => ({ id: "f1" }), get: async () => ({ state: { status: "cancelled" } }), cancel: async () => {} },
    },
    event: {
      subscribe: ({ signal }) => ({
        async *[Symbol.asyncIterator]() {
          await new Promise((resolve) => signal.addEventListener("abort", resolve, { once: true }))
        },
      }),
    },
  }
  ctx.rpc.register = async () => ({ events: { emit: () => {} } })

  const stop = await fallbackPlugin.setup(ctx)
  active.push({ stop })

  const modelHooks = hooks.filter((h) => h.name === "model.request")
  const cloudEvent = { sessionID: "s1", kind: "title", model: { providerID: "openai", id: "m" }, baseURL: "https://api.openai.com/v1" }
  for (const hook of modelHooks) await hook.fn(cloudEvent)
  assert.equal(cloudEvent.baseURL, NOWHERE)
  assert.deepEqual(hooks.filter((h) => h.name === "http.request").map((h) => h.filter?.providerID), [])

  const localEvent = { sessionID: "s1", kind: "primary", model: { providerID: "local", id: "m" }, baseURL: "http://192.168.1.4:8000/v1" }
  for (const hook of modelHooks) await hook.fn(localEvent)
  assert.deepEqual(hooks.filter((h) => h.name === "http.request").map((h) => h.filter?.providerID), ["local"])
})

test("an agent without a fallback can wait or use credits without changing what the project chose", async () => {
  const env = harness({
    settings: { fallback: "good/m", agents: { explore: "off" }, planLimit: "ask" },
    reading: ({ model }) => ({ reached: true, state: "reached", hasCredits: true, label: model, checkedAt: Date.now() }),
  })
  env.addSession("chat")
  for (const id of ["sub1", "sub2"]) env.addSession(id, { parentID: "chat", agent: "explore" })
  env.addSession("chat2")
  const pause = await env.start()
  active.push(pause)
  const request = async (sessionID, answer, id = "m") => {
    const event = { sessionID, kind: "primary", model: { providerID: "openai", id } }
    const before = env.forms.size
    const run = env.hooks.get("model.request")(event)
    await new Promise((resolve) => setTimeout(resolve, 50))
    const asked = env.forms.size > before
    if (asked) env.reply(`f${env.forms.size}`, answer)
    await run
    return { asked, sent: event.baseURL !== NOWHERE }
  }
  assert.deepEqual(await request("chat", "switch"), { asked: true, sent: false })
  assert.deepEqual(await request("sub1", "wait"), { asked: true, sent: false })
  assert.deepEqual(await request("sub2", "wait"), { asked: false, sent: false }, "the next worker doesn't ask again")

  await pause.onPrompt({}, { id: "chat" })
  assert.deepEqual(await request("sub2", "credits"), { asked: true, sent: true })
  assert.deepEqual(await request("sub1", "credits"), { asked: false, sent: true })
  assert.deepEqual(await request("chat2", "credits"), { asked: false, sent: false }, "the others still switch and spend nothing")
  assert.equal((await env.storage.get("unbound.fallback.choice:proj-1:openai")).answer, "switch")
  assert.deepEqual(await request("sub1", "wait", "other-limit"), { asked: true, sent: false }, "credits only cover the limit that was named")
})

test("a title spends credits only for a limit the owner accepted them for, and an answer from an older version asks again", async () => {
  const label = (model) => model.includes("spark") ? "weekly ChatGPT allowance for Codex Spark" : "weekly ChatGPT allowance"
  const env = harness({ reading: ({ model }) => ({ reached: true, state: "reached", hasCredits: true, label: label(model), checkedAt: Date.now() }) })
  env.addSession("s1")
  active.push(await env.start())
  const send = async (kind, id) => {
    const event = { sessionID: "s1", kind, model: { providerID: "openai", id }, headers: {} }
    await env.hooks.get("model.request")(event)
    return event.baseURL === undefined
  }
  const save = (extra) => env.storage.set(`${CHOICE}proj-1:openai`, { answer: "credits", until: Date.now() + 60_000, ...extra })
  await save({ at: 1, limits: [label("codex-spark")] })
  assert.equal(await send("title", "codex-spark"), true)
  assert.equal(await send("title", "codex"), false)
  await save({})
  assert.equal(await send("title", "codex"), false)
  const message = send("prompt", "codex")
  await new Promise((resolve) => setTimeout(resolve, 100))
  assert.equal(env.forms.size, 1)
  env.reply("f1", "credits")
  assert.equal(await message, true)
  assert.equal(await send("title", "codex"), true)
})

test("Claude account two's refusal does not pause account one", async () => {
  const rig = harness({ reading: ({ model }) => ({
    account: model.endsWith("-2") ? "claude-2" : "claude-1",
    reached: false, state: "ok", checkedAt: Date.now(),
  }) })
  rig.addSession("pinned")
  const pause = await rig.start()
  active.push(pause)
  const alias = { providerID: "claude-agent", id: "opus-2" }
  assert.equal(await pause.onRetry({ sessionID: "pinned", model: alias, error: { type: "provider.quota" }, attempt: 1, decision: { retry: false } }), true)
  assert.equal((await pause.limitOf(alias)).reached, true)
  assert.equal((await pause.limitOf({ providerID: "claude-agent", id: "opus" })).reached, false)
})

test("a full no-credit meter does not stop a Claude request before the provider sees it", async () => {
  const env = harness({ reading: () => ({ reached: true, state: "reached", hasCredits: false, checkedAt: Date.now() }) })
  env.addSession("chat")
  const pause = await env.start()
  active.push(pause)
  const request = { sessionID: "chat", model: { providerID: "claude-agent", id: "opus" }, options: {} }
  // If the old guard opens a card, release it so the failing test still returns.
  const release = setTimeout(() => { for (const form of env.forms.values()) env.reply(form.id, "wait") }, 30)
  await env.hooks.get("context:claude-agent")(request)
  clearTimeout(release)
  assert.equal(env.forms.size, 0)
  assert.equal(request.options.effort, undefined)
})

test("a refusal asks once, tries later messages, and a fresh upgrade wakes the stopped child", async () => {
  let upgraded = false
  let reading = { reached: true, state: "reached", hasCredits: false, checkedAt: Date.now(), resetAt: Date.now() + 120_000 }
  const env = harness({ reading: ({ force }) => {
    if (force && upgraded) reading = { ...reading, reached: false, state: "ok", checkedAt: Date.now() }
    return reading
  } })
  const root = env.addSession("root")
  env.addSession("child", { parentID: root.id })
  const pause = await env.start()
  active.push(pause)
  const model = { providerID: "claude-agent", id: "opus" }
  const refused = (sessionID) => ({
    sessionID, model, agent: "build", kind: "primary", attempt: 2,
    error: { type: "provider.rate-limit", response: { body: '{"status":"rejected"}' } }, decision: { retry: false },
  })
  const child = refused("child")
  const stalled = pause.onRetry(child)
  await new Promise((resolve) => setTimeout(resolve, 50))
  assert.equal(env.forms.size, 1)
  env.reply("f1", "wait")
  await stalled
  assert.equal(child.decision.retry, false)
  for (let attempts = 0; attempts < 30 && (await pause.list())[0]?.state !== "waiting"; attempts++) {
    await new Promise((resolve) => setTimeout(resolve, 50))
  }
  assert.deepEqual((await pause.list())[0]?.sessions, ["child"])

  for (let i = 0; i < 3; i++) {
    await pause.onPrompt({}, root)
    const request = { sessionID: root.id, model, options: {} }
    await env.hooks.get("context:claude-agent")(request)
    assert.equal(request.options.effort, undefined)
    const turn = refused(root.id)
    await pause.onRetry(turn)
    assert.equal(turn.decision.retry, false)
  }
  assert.equal(env.forms.size, 1)
  for (let attempts = 0; attempts < 30 && !(await pause.list())[0]?.sessions?.includes("root"); attempts++) {
    await new Promise((resolve) => setTimeout(resolve, 50))
  }
  await new Promise((resolve) => setTimeout(resolve, 2))
  upgraded = true
  await env.runCheck()
  assert.deepEqual(env.wakes, ["child", "root"])
  assert.deepEqual(await pause.list(), [])
})
const until = async (test, ms = 1500) => {
  const end = Date.now() + ms
  while (Date.now() < end) { if (await test()) return true; await new Promise((resolve) => setTimeout(resolve, 10)) }
  return !!(await test())
}
const unknown = () => ({ state: "unknown", reached: null, hasCredits: null, checkedAt: null })
const creditModel = { providerID: "openuncensored", id: "kimi-k3.1-pro-uncensored" }
const creditRefusal = (sessionID, attempt = 2, model = creditModel) => ({
  sessionID, model, agent: "build", kind: "primary", attempt,
  error: { type: "provider.quota", message: "Insufficient credits" }, decision: { retry: false, delay: 0 },
})
const success = (env, sessionID, model = creditModel) => {
  const id = "step-" + Math.random().toString(36).slice(2)
  env.emit("session.step.started", { assistantMessageID: id, sessionID, model })
  env.emit("session.step.ended", { assistantMessageID: id, sessionID })
}
// Sends a model.request that should pass without a card; if old code opens one, release it so assertions report.
const passes = async (env, sessionID, model = creditModel) => {
  const req = { sessionID, kind: "primary", model }
  const work = env.hooks.get("model.request")(req)
  const done = await Promise.race([work.then(() => true), new Promise((resolve) => setTimeout(resolve, 80, false))])
  if (!done) {
    for (const [id, form] of env.forms) if (form.status === "pending") env.reply(id, "wait")
    await work
  }
  return req
}

test("a credit refusal asks in credit words, lets a new message try once, and success wakes all waiting chats", async () => {
  const env = harness({ reading: unknown })
  const root = env.addSession("root")
  env.addSession("other")
  env.addSession("child", { parentID: "other" })
  const pause = await env.start()
  active.push(pause)

  const refusal = creditRefusal("root")
  assert.equal(await pause.onRetry(refusal), true)
  assert.deepEqual(refusal.decision, { retry: true, delay: 0 })
  const req1 = { sessionID: "root", kind: "primary", model: creditModel }
  const held = env.hooks.get("model.request")(req1)
  assert.equal(await until(() => env.forms.size === 1), true)
  const form = [...env.forms.values()][0]
  const options = form.body.fields[0].options
  assert.deepEqual(options.map((o) => o.value), ["retry", "switch", "wait"])
  assert.match(form.body.title, /openuncensored is out of credits/i)
  assert.doesNotMatch(JSON.stringify(form.body), /reset|allowance/i)
  assert.match(options[0].label, /topped up, try again/i)
  assert.match(options[2].label, /wait until i top up/i)
  env.reply(form.id, "wait")
  await held
  assert.equal(req1.baseURL, NOWHERE)
  assert.equal((await env.storage.get(`${PAUSE}root`))?.state, "waiting")

  // Another conversation and its subagent wait on the same credit provider.
  await env.storage.set(`${PAUSE}other`, { state: "waiting", provider: "openuncensored", model: creditModel.id, project: "proj-1", since: 1, resetAt: null, sessions: ["other", "child"] })
  // The owner sends a new message on root: one real request goes out, no card.
  await pause.onPrompt({}, root)
  const req2 = await passes(env, "root")
  assert.equal(req2.baseURL, undefined)
  assert.equal(env.forms.size, 1)

  // It works: the hold ends for every conversation and waiting chats carry on.
  success(env, "root")
  assert.equal(await until(async () => (await env.storage.get(`${PAUSE}other`)) === undefined), true)
  assert.ok(env.wakes.includes("other"))
  assert.ok(env.wakes.includes("child"))
  assert.equal(await env.storage.get(`${CHOICE}proj-1:openuncensored`), undefined)
  assert.notEqual((await pause.limitOf(creditModel)).reached, true)
})

test("a credit probe from a chat whose subagent is waiting clears that group without waking the chat again", async () => {
  const env = harness({ reading: unknown })
  const root = env.addSession("root")
  env.addSession("child", { parentID: "root" })
  const pause = await env.start()
  active.push(pause)

  await pause.onRetry(creditRefusal("root"))
  const req1 = { sessionID: "root", kind: "primary", model: creditModel }
  const held = env.hooks.get("model.request")(req1)
  assert.equal(await until(() => env.forms.size === 1), true)
  env.reply("f1", "wait")
  await held
  await env.storage.set(`${PAUSE}root`, { state: "waiting", provider: "openuncensored", model: creditModel.id, project: "proj-1", since: 1, resetAt: null, sessions: ["root", "child"] })
  await env.storage.set(`${CHOICE}proj-1:openuncensored`, { answer: "wait", model: creditModel.id, target: null, until: Date.now() + 600000, at: 5, credit: true })

  await pause.onPrompt({}, root)
  const req2 = await passes(env, "root")
  assert.equal(req2.baseURL, undefined)
  success(env, "root")
  assert.equal(await until(async () => (await env.storage.get(`${PAUSE}root`)) === undefined), true)
  assert.ok(env.wakes.includes("child"))
  assert.ok(!env.wakes.includes("root"))
  assert.equal(await env.storage.get(`${CHOICE}proj-1:openuncensored`), undefined)
})

test("a credit probe refused again says it is still out, and the card retry sends once", async () => {
  const env = harness({ reading: unknown })
  const root = env.addSession("root")
  const pause = await env.start()
  active.push(pause)

  await pause.onRetry(creditRefusal("root"))
  const req1 = { sessionID: "root", kind: "primary", model: creditModel }
  const held = env.hooks.get("model.request")(req1)
  assert.equal(await until(() => env.forms.size === 1), true)
  env.reply("f1", "wait")
  await held

  // New message probes the provider once; the provider refuses again.
  await pause.onPrompt({}, root)
  const req2 = await passes(env, "root")
  assert.equal(req2.baseURL, undefined)
  const again = creditRefusal("root")
  assert.equal(await pause.onRetry(again), true)
  assert.deepEqual(again.decision, { retry: true, delay: 0 })
  const req3 = { sessionID: "root", kind: "primary", model: creditModel }
  const held2 = env.hooks.get("model.request")(req3)
  assert.equal(await until(() => env.forms.size === 2), true)
  const form = [...env.forms.values()][1]
  assert.match(form.body.title, /still out of credits/i)
  assert.match(form.body.fields[0].description, /refused again/i)

  // Picking "I've topped up, try again" sends this message once more.
  env.reply(form.id, "retry")
  await held2
  assert.equal(req3.baseURL, undefined)
  success(env, "root")
  assert.equal(await until(async () => (await pause.limitOf(creditModel)).reached !== true), true)
  assert.equal(await env.storage.get(`${PAUSE}root`), undefined)
})

test("a probe on one credit provider leaves another provider's hold and waiting chats alone", async () => {
  const env = harness({ reading: unknown })
  env.addSession("root")
  env.addSession("other")
  const pause = await env.start()
  active.push(pause)
  const second = { providerID: "deepseek", id: "deepseek-chat" }

  await pause.onRetry(creditRefusal("root"))
  const req1 = { sessionID: "root", kind: "primary", model: creditModel }
  const held = env.hooks.get("model.request")(req1)
  assert.equal(await until(() => env.forms.size === 1), true)
  env.reply("f1", "wait")
  await held

  await pause.onRetry(creditRefusal("other", 2, second))
  // Store a waiting chat on the second provider too.
  await env.storage.set(`${PAUSE}other`, { state: "waiting", provider: "deepseek", model: second.id, project: "proj-1", since: 1, resetAt: null, sessions: ["other"] })
  await env.storage.set(`${CHOICE}proj-1:deepseek`, { answer: "wait", model: second.id, target: null, until: Date.now() + 600000, at: 5 })

  // Probe openuncensored and let it work.
  await pause.onPrompt({}, env.sessions.get("root"))
  const req2 = await passes(env, "root")
  assert.equal(req2.baseURL, undefined)
  success(env, "root")
  assert.equal(await until(async () => (await pause.limitOf(creditModel)).reached !== true), true)
  assert.equal((await pause.limitOf(second)).reached, true)
  assert.equal((await env.storage.get(`${PAUSE}other`))?.state, "waiting")
  assert.equal((await env.storage.get(`${CHOICE}proj-1:deepseek`))?.answer, "wait")
  assert.ok(!env.wakes.includes("other"))
})

test("a subscription refusal with a known reset keeps asking before spending credits and is not auto-probed", async () => {
  const resetAt = Date.now() + 3 * 3600_000
  const env = harness({ reading: () => ({ name: "ChatGPT", label: "weekly ChatGPT allowance", state: "reached", reached: true, hasCredits: true, resetAt, checkedAt: Date.now() }) })
  const root = env.addSession("root")
  const pause = await env.start()
  active.push(pause)
  const model = { providerID: "openai", id: "m" }

  const first = { sessionID: "root", model, agent: "build", kind: "primary", attempt: 1, error: { type: "provider.chatgpt-limit" }, decision: { retry: false, delay: 0 } }
  assert.equal(await pause.onRetry(first), true)
  const req1 = { sessionID: "root", kind: "primary", model }
  const held = env.hooks.get("model.request")(req1)
  assert.equal(await until(() => env.forms.size === 1), true)
  const form = [...env.forms.values()][0]
  assert.deepEqual(form.body.fields[0].options.map((o) => o.value), ["switch", "wait"])
  assert.equal(form.body.fields[0].options[1].label, "Wait for the reset")
  assert.match(form.body.fields[0].description, /resets on/i)
  env.reply(form.id, "wait")
  await held
  assert.equal(req1.baseURL, NOWHERE)

  // A new message asks again instead of spending purchased credits by itself.
  await pause.onPrompt({}, root)
  const req2 = { sessionID: "root", kind: "primary", model }
  const held2 = env.hooks.get("model.request")(req2)
  assert.equal(await until(() => env.forms.size === 2), true)
  const form2 = [...env.forms.values()][1]
  assert.deepEqual(form2.body.fields[0].options.map((o) => o.value), ["switch", "wait"])
  env.reply(form2.id, "wait")
  await held2
  assert.equal(req2.baseURL, NOWHERE)
  assert.equal(globalThis[LIVE].probes?.size ?? 0, 0)
})

test("a readable balance above zero clears a credit hold and wakes waiting chats", async () => {
  let reading = unknown()
  const env = harness({ reading: () => reading })
  env.addSession("root")
  env.addSession("other")
  const pause = await env.start()
  active.push(pause)

  await pause.onRetry(creditRefusal("root"))
  const req = { sessionID: "root", kind: "primary", model: creditModel }
  const held = env.hooks.get("model.request")(req)
  assert.equal(await until(() => env.forms.size === 1), true)
  env.reply("f1", "wait")
  await held
  await env.storage.set(`${PAUSE}other`, { state: "waiting", provider: "openuncensored", model: creditModel.id, project: "proj-1", since: 1, resetAt: null, sessions: ["other"] })

  reading = { state: "ok", reached: false, hasCredits: null, checkedAt: Date.now() + 1, credits: { has: true, left: 8.42 } }
  assert.equal((await pause.limitOf(creditModel)).reached, false)
  await env.runCheck()
  assert.deepEqual([...env.wakes].sort(), ["other", "root"])
  assert.deepEqual(await pause.list(), [])
  assert.equal(await env.storage.get(`${CHOICE}proj-1:openuncensored`), undefined)
})

test("a leftover credit wait is cleared after the conversation worked, and the next refusal asks again", async () => {
  const env = harness({ reading: unknown })
  const root = env.addSession("root", { time: { updated: 200, idle: 200 } })
  env.addMessages("root", [{ type: "idle", outcome: "succeeded", time: { created: 200 } }])
  const pause = await env.start()
  active.push(pause)
  await env.storage.set(`${PAUSE}root`, { state: "waiting", provider: "openuncensored", model: creditModel.id, project: "proj-1", since: 100, resetAt: null, sessions: ["root"] })
  await env.storage.set(`${CHOICE}proj-1:openuncensored`, { answer: "wait", model: creditModel.id, target: null, until: Date.now() + 7 * 86400_000, at: 100 })
  await env.runCheck()
  assert.equal(await env.storage.get(`${PAUSE}root`), undefined)
  assert.equal(await env.storage.get(`${CHOICE}proj-1:openuncensored`), undefined)
  assert.deepEqual(env.wakes, [])

  await pause.onRetry(creditRefusal("root"))
  const req = { sessionID: "root", kind: "primary", model: creditModel }
  const held = env.hooks.get("model.request")(req)
  assert.equal(await until(() => env.forms.size === 1), true)
  assert.match([...env.forms.values()][0].body.title, /out of credits/i)
  env.reply("f1", "wait")
  await held
})

test("a successful request clears a leftover credit pause and choice even before its old wait time", async () => {
  const env = harness({ reading: unknown })
  env.addSession("root", { time: { updated: 50 } })
  const pause = await env.start()
  active.push(pause)
  await env.storage.set(`${PAUSE}root`, { state: "waiting", provider: "openuncensored", model: creditModel.id, project: "proj-1", since: 100, resetAt: null, sessions: ["root"] })
  await env.storage.set(`${CHOICE}proj-1:openuncensored`, { answer: "wait", model: creditModel.id, target: null, until: Date.now() + 7 * 86400_000, at: 100 })
  await env.runCheck()
  success(env, "root")
  assert.equal(await until(async () => (await env.storage.get(`${CHOICE}proj-1:openuncensored`)) === undefined), true)
  assert.equal(await env.storage.get(`${PAUSE}root`), undefined)
  assert.deepEqual(env.wakes, [])

  await pause.onRetry(creditRefusal("root"))
  const req = { sessionID: "root", kind: "primary", model: creditModel }
  const held = env.hooks.get("model.request")(req)
  assert.equal(await until(() => env.forms.size === 1), true)
  assert.match([...env.forms.values()][0].body.title, /out of credits/i)
  env.reply("f1", "wait")
  await held
})

test("a leftover credit pause clears while planLimit is continue", async () => {
  const env = harness({ settings: { fallback: "good/m", agents: {}, planLimit: "continue" }, reading: unknown })
  env.addSession("root", { time: { updated: 50 } })
  const pause = await env.start()
  active.push(pause)
  await env.storage.set(`${PAUSE}root`, { state: "waiting", provider: "openuncensored", model: creditModel.id, project: "proj-1", since: 100, resetAt: null, sessions: ["root"] })
  await env.storage.set(`${CHOICE}proj-1:openuncensored`, { answer: "wait", model: creditModel.id, target: null, until: Date.now() + 7 * 86400_000, at: 100 })
  await env.runCheck()
  assert.equal(await env.storage.get(`${PAUSE}root`), undefined)
  assert.equal(await env.storage.get(`${CHOICE}proj-1:openuncensored`), undefined)
})
test("a refill in another chat releases a pending credit question instead of cancelling it into stop", async () => {
  const env = harness({ reading: unknown })
  env.addSession("root")
  env.addSession("other")
  const pause = await env.start()
  active.push(pause)

  await pause.onRetry(creditRefusal("root"))
  const req = { sessionID: "root", kind: "primary", model: creditModel }
  const held = env.hooks.get("model.request")(req)
  assert.equal(await until(() => env.forms.size === 1), true)
  const form = [...env.forms.values()][0]
  assert.equal(form.status, "pending")

  // Another conversation works on the same provider after a refill.
  success(env, "other")
  await held
  assert.equal(form.status, "cancelled")
  assert.equal(req.baseURL, undefined, "the pending request is released")
  assert.ok(!env.interrupted.includes("root"), "it is not interrupted into stop")
  assert.equal(await env.storage.get(`${PAUSE}root`), undefined)
  assert.equal(env.wakes.includes("root"), false, "the released request does not need a separate wake")
})

test("after a restart, one chat working again keeps the resume record of others still waiting", async () => {
  let reading = unknown()
  const env = harness({ reading: () => reading })
  env.addSession("root", { time: { updated: 200, idle: 200 } })
  env.addMessages("root", [{ type: "idle", outcome: "succeeded", time: { created: 200 } }])
  env.addSession("child", { parentID: "root", time: { updated: 50 } })
  const pause = await env.start()
  active.push(pause)
  await env.storage.set(`${PAUSE}root`, { state: "waiting", provider: "openuncensored", model: creditModel.id, project: "proj-1", since: 100, resetAt: null, credit: true, sessions: ["root", "child"] })
  await env.storage.set(`${CHOICE}proj-1:openuncensored`, { answer: "wait", model: creditModel.id, target: null, until: Date.now() + 86400_000, at: 100, credit: true })

  // Root worked after the wait began; child is still waiting.
  await env.runCheck()
  const kept = await env.storage.get(`${PAUSE}root`)
  assert.ok(kept, "child's resume record is kept")
  assert.deepEqual(kept.sessions, ["child"])
  assert.equal(kept.rootActive, true)
  assert.equal((await env.storage.get(`${CHOICE}proj-1:openuncensored`))?.answer, "wait")

  // When the provider is readable again, only the still-waiting child wakes.
  reading = { state: "ok", reached: false, hasCredits: null, checkedAt: Date.now() + 1, credits: { has: true, left: 8.42 } }
  await env.runCheck()
  assert.deepEqual(env.wakes, ["child"])
  assert.equal(await env.storage.get(`${PAUSE}root`), undefined)
  assert.equal(await env.storage.get(`${CHOICE}proj-1:openuncensored`), undefined)
})

test("a new owner message in a paused subagent probes the provider", async () => {
  const env = harness({ reading: unknown })
  const root = env.addSession("root")
  const child = env.addSession("child", { parentID: "root" })
  const pause = await env.start()
  active.push(pause)

  await pause.onRetry(creditRefusal("child"))
  const first = { sessionID: "child", kind: "primary", model: creditModel }
  const held = env.hooks.get("model.request")(first)
  assert.equal(await until(() => env.forms.size === 1), true)
  env.reply([...env.forms.values()][0].id, "wait")
  await held
  assert.equal(first.baseURL, NOWHERE)
  assert.equal((await env.storage.get(`${PAUSE}root`))?.state, "waiting")

  await pause.onPrompt({}, child)
  const req = await passes(env, "child")
  assert.equal(req.baseURL, undefined, "the child's message reaches the provider")
  assert.equal(env.forms.size, 1, "no new card while probing")
  assert.equal(globalThis[LIVE].probes?.has("openuncensored"), true)
})

test("a child-only pause resumes the parent when the child works", async () => {
  let reading = unknown()
  const env = harness({ reading: () => reading })
  env.addSession("root")
  env.addSession("child", { parentID: "root" })
  const pause = await env.start()
  active.push(pause)
  await env.storage.set(`${PAUSE}root`, { state: "waiting", provider: "openuncensored", model: creditModel.id, project: "proj-1", since: 1, resetAt: null, credit: true, sessions: ["child"] })
  await env.storage.set(`${CHOICE}proj-1:openuncensored`, { answer: "wait", model: creditModel.id, target: null, until: Date.now() + 600000, at: 5, credit: true })
  await env.runCheck()

  // A successful step from the child proves the provider works and keeps the parent's recovery.
  success(env, "child")
  assert.equal(await until(() => env.wakes.includes("root")), true)
  assert.equal(await until(async () => (await env.storage.get(`${PAUSE}root`)) === undefined), true)
  assert.equal(await env.storage.get(`${CHOICE}proj-1:openuncensored`), undefined)
})

test("after a restart, a child-only pause still wakes its parent for a readable balance", async () => {
  const env = harness({ reading: () => ({ state: "ok", reached: false, hasCredits: null, checkedAt: Date.now() + 1, credits: { has: true, left: 8.42 } }) })
  env.addSession("root")
  env.addSession("child", { parentID: "root", time: { updated: 200, idle: 200 } })
  env.addMessages("child", [{ type: "idle", outcome: "succeeded", time: { created: 200 } }])
  const pause = await env.start()
  active.push(pause)
  await env.storage.set(`${PAUSE}root`, { state: "waiting", provider: "openuncensored", model: creditModel.id, project: "proj-1", since: 100, resetAt: null, credit: true, sessions: ["child"] })
  await env.runCheck()
  assert.deepEqual(env.wakes, ["root"])
  assert.equal(await env.storage.get(`${PAUSE}root`), undefined)
})

test("a metadata-only update to a paused session doesn't count as a refill", async () => {
  const env = harness({ reading: () => ({ state: "ok", reached: false, hasCredits: null, checkedAt: Date.now() + 1, credits: { has: true, left: 8.42 } }) })
  env.addSession("root", { time: { updated: 200 } })
  const pause = await env.start()
  active.push(pause)
  await env.storage.set(`${PAUSE}root`, { state: "waiting", provider: "openuncensored", model: creditModel.id, project: "proj-1", since: 100, resetAt: null, credit: true, sessions: ["root"] })
  await env.storage.set(`${CHOICE}proj-1:openuncensored`, { answer: "wait", model: creditModel.id, target: null, until: Date.now() + 86400_000, at: 100, credit: true })
  await env.runCheck()
  assert.deepEqual(env.wakes, ["root"], "the still-paused conversation is woken by the readable balance")
  assert.equal(await env.storage.get(`${PAUSE}root`), undefined)
  assert.equal(await env.storage.get(`${CHOICE}proj-1:openuncensored`), undefined)
})

test("a failed turn after the wait doesn't count as a refill", async () => {
  const env = harness({ reading: () => ({ state: "reached", reached: true, hasCredits: false, checkedAt: Date.now() + 1 }) })
  env.addSession("root", { time: { updated: 200, idle: 200 } })
  env.addMessages("root", [{ type: "idle", outcome: "failed", time: { created: 200 } }])
  const pause = await env.start()
  active.push(pause)
  await env.storage.set(`${PAUSE}root`, { state: "waiting", provider: "openuncensored", model: creditModel.id, project: "proj-1", since: 100, resetAt: null, credit: true, sessions: ["root"] })
  await env.storage.set(`${CHOICE}proj-1:openuncensored`, { answer: "wait", model: creditModel.id, target: null, until: Date.now() + 86400_000, at: 100, credit: true })
  await env.runCheck()
  assert.deepEqual(env.wakes, [])
  assert.ok(await env.storage.get(`${PAUSE}root`), "a failed turn does not discard the wait")
  assert.ok(await env.storage.get(`${CHOICE}proj-1:openuncensored`))
})

test("a finished step with no credit hold, probe or known credit wait does not scan storage", async () => {
  const env = harness({ reading: unknown })
  env.addSession("root")
  const pause = await env.start()
  active.push(pause)

  const before = env.storage.scans
  success(env, "root")
  await new Promise((resolve) => setTimeout(resolve, 40))
  assert.equal(env.storage.scans, before)
})

test("a Claude account's success clears only that account's credit wait", async () => {
  const env = harness({ reading: ({ model }) => ({
    ...(model.endsWith("-2") ? { account: "claude-2" } : {}),
    reached: true, state: "reached", checkedAt: Date.now(),
  }) })
  env.addSession("root")
  const pause = await env.start()
  active.push(pause)
  await env.storage.set(`${PAUSE}root`, { state: "waiting", provider: "claude-agent", source: "claude-agent/claude-2", model: "opus-2", project: "proj-1", since: 1, resetAt: null, credit: true, sessions: ["root"] })
  await env.storage.set(`${CHOICE}proj-1:claude-agent/claude-2`, { answer: "wait", model: "opus-2", target: null, until: Date.now() + 600000, at: 5, credit: true })
  await env.runCheck()

  // Account one works: account two still has its wait.
  success(env, "root", { providerID: "claude-agent", id: "opus" })
  await new Promise((resolve) => setTimeout(resolve, 60))
  assert.ok(await env.storage.get(`${PAUSE}root`))
  assert.ok(await env.storage.get(`${CHOICE}proj-1:claude-agent/claude-2`))

  // Account two works: its wait clears.
  success(env, "root", { providerID: "claude-agent", id: "opus-2" })
  assert.equal(await until(async () => (await env.storage.get(`${PAUSE}root`)) === undefined), true)
  assert.equal(await env.storage.get(`${CHOICE}proj-1:claude-agent/claude-2`), undefined)
})

test("credits accepted for two limits of one provider keep their own expiry", async () => {
  const readings = {
    "five-hour": { label: "five-hour allowance", resetAt: Date.now() + 2500 },
    "weekly": { label: "weekly allowance", resetAt: Date.now() + 3_600_000 },
  }
  const env = harness({ reading: ({ model }) => ({ reached: true, state: "reached", hasCredits: true, ...readings[model], checkedAt: Date.now() }) })
  env.addSession("s1")
  env.addSession("s2", { projectID: "proj-2" })
  active.push(await env.start())
  const request = env.hooks.get("model.request")
  const ask = async (sessionID, id, answer) => {
    const event = { sessionID, kind: "prompt", model: { providerID: "openai", id }, headers: {} }
    const before = env.forms.size
    let done = false
    const run = Promise.resolve(request(event)).finally(() => { done = true })
    await new Promise((resolve) => setTimeout(resolve, 50))
    const asked = env.forms.size > before
    if (asked) env.reply(`f${env.forms.size}`, answer)
    await run
    assert.equal(done, true)
    return { asked, sent: event.baseURL !== NOWHERE }
  }
  const title = async (sessionID, id) => {
    const event = { sessionID, kind: "title", model: { providerID: "openai", id }, headers: {} }
    await request(event)
    return event.baseURL === undefined
  }
  // The first approval expires before the second: it must stop covering the first limit, and the second stays covered.
  assert.equal((await ask("s1", "five-hour", "credits")).asked, true)
  assert.equal((await ask("s1", "weekly", "credits")).asked, true)
  await new Promise((resolve) => setTimeout(resolve, 900))
  assert.equal(await title("s1", "five-hour"), false, "an expired approval must not spend credits")
  assert.equal(await title("s1", "weekly"), true, "the other approval is still valid")
  assert.equal((await ask("s1", "five-hour", "credits")).asked, true, "the expired limit asks again")

  // When the second approval expires, it must not wipe the first one.
  assert.equal((await ask("s2", "weekly", "credits")).asked, true)
  readings["five-hour"].resetAt = Date.now() + 1400
  assert.equal((await ask("s2", "five-hour", "credits")).asked, true)
  await new Promise((resolve) => setTimeout(resolve, 600))
  assert.deepEqual(await ask("s2", "weekly", "credits"), { asked: false, sent: true }, "the newer expiry must not erase the older approval")
})

test("OpenScale placement reserves launch slots, releases streams, and keeps projects pinned", { timeout: 5000 }, async () => {
  const { ctx, storage, hooks, addSession } = harness()
  const home = "openscale-plan", other = "openscale-plan-2", id = "deepseek/deepseek-v4.1-flash"
  const ref = (providerID) => ({ providerID, id, variant: "low" })
  const project = addSession("placement-project", { model: ref(home) })
  const locked = addSession("placement-locked", { model: ref(home) })
  const nested = addSession("placement-nested", { parentID: project.id, model: ref(other) })
  const workers = [{ id: "general", mode: "subagent" }]
  await storage.set(`unbound.fallback.project:${project.id}`, { projectAgents: { general: `${other}/${id}` } })
  await storage.set(`unbound.fallback.project:${locked.id}`, { projectAgents: { general: "off" } })
  ctx.options = { placeOpenScaleWorkers: true }
  ctx.tool = { hook: ctx.session.hook }
  ctx.agent = { list: async () => ({ data: workers }) }
  ctx.model = { list: async () => ({ data: [ref(home), { ...ref(other), variants: [{ id: "low" }] }] }) }
  let providerReads = 0
  ctx.provider = { get: async ({ providerID }) => {
    providerReads++
    return { data: { settings: { apiKey: `sk-openscale-plan-${providerID}` } } }
  } }
  ctx.rpc.register = async () => ({ events: { emit: async () => {} } })
  active.push({ stop: await fallbackPlugin.setup(ctx) })

  let next = 0
  const dispatch = async (sessionID, input = {}) => {
    const event = { tool: "subagent", id: `call-${++next}`, sessionID, input: { agent: "general", ...input } }
    await hooks.get("execute.before")?.(event)
    return event.input.model
  }
  const start = async (providerID) => {
    const scope = { sessionID: `capacity-${++next}`, model: ref(providerID), kind: "primary" }
    const request = new Request("https://api.openscale.so/v1/chat/completions", { method: "POST" })
    const event = { ...scope, request }
    await hooks.get(`http.request:${providerID}`)?.(event)
    const response = { ...event, response: new Response("fixture") }
    await hooks.get(`http.response:${providerID}`)?.(response)
    return () => response.response.bodyUsed ? undefined : response.response.text()
  }
  // A project keeps its home while the home has space, without reading the backup's credentials or meter.
  assert.equal(await dispatch(project.id), undefined)
  assert.equal(providerReads, 0)
  const live = []
  for (let i = 0; i < 15; i++) live.push(await start(home))
  for (let i = 0; i < 15; i++) live.push(await start(other))
  try {
    // Two simultaneous starts can't both take the spare slot on the second account.
    const found = await Promise.all([dispatch(project.id), dispatch(project.id)])
    assert.deepEqual(found.sort(), [`${other}/${id}`, undefined], "an unqualified backup uses its configured default effort")
    assert.equal(await dispatch(locked.id), undefined)
    assert.equal(await dispatch(project.id, { sessionID: "old-child" }), undefined)
    assert.equal(await dispatch(project.id, { model: "chosen/model" }), "chosen/model")
    assert.equal(await dispatch(nested.id), undefined, "a nested worker already on plan 2 never goes to plan 1")
    await Promise.all([live[0](), live[1](), live[15]()])
    assert.equal(await dispatch(project.id), undefined, "closed responses make a home slot available while the backup also has room")
    let backupChecks = 0
    ctx.provider.get = () => { backupChecks++; return new Promise(() => {}) }
    assert.equal(await dispatch(project.id), undefined, "a hung backup lookup falls back to the ordinary home launch")
    assert.equal(backupChecks, 2, "the timeout case was actually eligible to check the backup")
  } finally {
    for (const finish of live) await finish()
  }
})

test("OpenScale placement uses each plan's own agent limit", { timeout: 5000 }, async () => {
  const home = "openscale-plan", other = "openscale-plan-2", id = "deepseek/deepseek-v4.1-flash"
  const ref = (providerID) => ({ providerID, id, variant: "low" })
  const { ctx, storage, hooks, addSession } = harness({
    planAgents: { agents: { [home]: 16, [other]: 8 }, default: 16 },
  })
  const project = addSession("limit-project", { model: ref(home) })
  const workers = [{ id: "general", mode: "subagent" }]
  await storage.set(`unbound.fallback.project:${project.id}`, { projectAgents: { general: `${other}/${id}` } })
  ctx.options = { placeOpenScaleWorkers: true }
  ctx.tool = { hook: ctx.session.hook }
  ctx.agent = { list: async () => ({ data: workers }) }
  ctx.model = { list: async () => ({ data: [ref(home), { ...ref(other), variants: [{ id: "low" }] }] }) }
  ctx.provider = { get: async ({ providerID }) => ({ data: { settings: { apiKey: `sk-openscale-plan-${providerID}` } } }) }
  ctx.rpc.register = async () => ({ events: { emit: async () => {} } })
  active.push({ stop: await fallbackPlugin.setup(ctx) })
  let next = 0
  const dispatch = async () => {
    const event = { tool: "subagent", id: `limit-call-${++next}`, sessionID: project.id, input: { agent: "general" } }
    await hooks.get("execute.before")?.(event)
    await hooks.get("execute.after")?.({ ...event, status: "error" })
    return event.input.model
  }
  const start = async (providerID) => {
    const event = { kind: "primary", sessionID: `limit-${++next}`, model: ref(providerID),
      request: new Request("https://api.openscale.so/v1/chat/completions", { method: "POST" }) }
    await hooks.get(`http.request:${providerID}`)?.(event)
    const response = { ...event, response: new Response("fixture") }
    await hooks.get(`http.response:${providerID}`)?.(response)
    return () => response.response.bodyUsed ? undefined : response.response.text()
  }
  const live = []
  try {
    for (let i = 0; i < 8; i++) live.push(await start(home))
    assert.equal(await dispatch(), undefined, "home still has room at 8 of 16")
    for (let i = 0; i < 8; i++) live.push(await start(home))
    for (let i = 0; i < 7; i++) live.push(await start(other))
    assert.equal(await dispatch(), `${other}/${id}`, "a full home spills when the backup is under its own 8")
    live.push(await start(other))
    assert.equal(await dispatch(), undefined, "the backup is full at its own 8 even though home allows 16")
    await live[16]()
    assert.equal(await dispatch(), `${other}/${id}`, "a freed backup slot takes a new worker again")
  } finally {
    for (const finish of live) await finish()
  }
})

test("OpenScale placement shares reservations across separately loaded folders and releases them on finish", async () => {
  const home = { providerID: "openscale-plan", id: "deepseek/deepseek-v4.1-flash" }
  const backup = { ...home, providerID: "openscale-plan-2" }
  const option = `${backup.providerID}/${backup.id}`
  const candidate = async () => ({ home, backup, inherited: home, usable: async () => true })
  async function load(suffix) {
    const { setupWorkerPlacement } = await import(`./worker-placement.mjs?${suffix}`)
    const { ctx, hooks } = harness()
    ctx.tool = { hook: ctx.session.hook }
    const quiet = (name, run) => async (event) => { try { await run(event) } catch {} }
    active.push({ stop: await setupWorkerPlacement(ctx, { candidate, quietly: quiet }) })
    return hooks
  }
  const a = await load("placement-folder-a"), b = await load("placement-folder-b")
  let next = 0
  async function launch(hooks) {
    const event = { tool: "subagent", sessionID: "parent", id: `launch-${++next}`, input: { agent: "general" } }
    await hooks.get("execute.before")(event)
    return event
  }
  async function request(hooks, model, sessionID = "hold", body = new Response("fixture")) {
    const event = { kind: "primary", sessionID, model,
      request: new Request("https://api.openscale.so/v1/chat/completions", { method: "POST" }) }
    await hooks.get(`http.request:${model.providerID}`)(event)
    const output = { ...event, response: body }
    await hooks.get(`http.response:${model.providerID}`)(output)
    return output.response
  }
  const holds = []
  for (let i = 0; i < 15; i++) holds.push(await request(a, home))
  holds.push(await request(a, { ...home, id: "another-plan-model" }))
  for (let i = 0; i < 15; i++) holds.push(await request(b, backup))
  try {
    const first = await launch(b)
    assert.equal(first.input.model, option, "pressure in folder A spills a new worker in folder B")
    assert.equal((await launch(a)).input.model, undefined, "a launch in A cannot take B's reserved slot")
    await b.get("execute.after")({ ...first, status: "error" })

    const nextWorker = await launch(a)
    assert.equal(nextWorker.input.model, option, "a failed launch gives back its reservation")
    await a.get("execute.after")({ ...nextWorker, status: "completed", result: { metadata: { sessionID: "slow-child" } } })
    const slow = await request(b, backup, "slow-child")
    await slow.text()

    const fastWorker = await launch(b)
    assert.equal(fastWorker.input.model, option, "a finished request gives back the child's slot")
    await (await request(a, backup, "fast-child")).text()
    await b.get("execute.after")({ ...fastWorker, status: "completed", result: { metadata: { sessionID: "fast-child" } } })
    const afterFast = await launch(a)
    assert.equal(afterFast.input.model, option, "a child that finished before the tool returned leaves no reservation")
    await a.get("execute.after")({ ...afterFast, status: "error" })

    const locked = new Response("already locked")
    const reader = locked.body.getReader()
    try {
      assert.equal(await request(a, backup, "locked-response", locked), locked)
      assert.equal((await launch(b)).input.model, option, "an unwrappable response must not leave an in-flight slot")
    } finally {
      await reader.cancel()
    }
  } finally {
    await Promise.all(holds.map((response) => response.text()))
  }
})

test("OpenScale placement honors configured effort and refuses an unusable backup", async () => {
  const home = "openscale-plan", other = "openscale-plan-2", id = "deepseek/deepseek-v4.1-flash"
  let blocked = false
  const { ctx, storage, hooks, addSession } = harness({
    reading: ({ provider }) => ({ reached: blocked && provider === other, checkedAt: Date.now() }),
  })
  const worker = { id: "general", mode: "subagent" }
  const project = addSession("eligibility-project", { model: { providerID: home, id, variant: "low" } })
  const ref = { providerID: other, id, variants: [{ id: "high" }, { id: "low" }] }
  await storage.set(`unbound.fallback.project:${project.id}`, { projectAgents: { general: `${other}/${id}#high` } })
  ctx.options = { placeOpenScaleWorkers: true }
  ctx.tool = { hook: ctx.session.hook }
  ctx.agent = { list: async () => ({ data: [worker] }) }
  let models = [ref]
  ctx.model = { list: async () => ({ data: models }) }
  let keys = { [home]: "sk-openscale-plan-home", [other]: "sk-openscale-plan-other" }
  ctx.provider = { get: async ({ providerID }) => ({ data: { settings: { apiKey: keys[providerID] } } }) }
  ctx.rpc.register = async () => ({ events: { emit: async () => {} } })
  const { default: isolatedPlugin } = await import("./index.mjs?placement-eligibility")
  active.push({ stop: await isolatedPlugin.setup(ctx) })

  for (let i = 0; i < 16; i++) {
    await hooks.get(`http.request:${home}`)({ kind: "primary", sessionID: `hold-${i}`, model: project.model,
      request: new Request("https://api.openscale.so/v1/chat/completions", { method: "POST" }) })
  }
  let next = 0
  const expect = async (model, detail, explicit, parent = project.id) => {
    const event = { tool: "subagent", sessionID: parent, id: `eligibility-${++next}`, input: { agent: worker.id, ...(explicit ? { model: explicit } : {}) } }
    await hooks.get("execute.before")(event)
    assert.equal(event.input.model, model, detail)
    await hooks.get("execute.after")({ ...event, status: "error" })
  }

  await expect(`${other}/${id}#high`, "the alternate uses the project's explicit effort, not the home effort")
  const explicit = `${home}/${id}#low`
  await expect(`${other}/${id}#low`, "an explicit plan 1 model is eligible and keeps its effort", explicit)
  const pinned = addSession("pinned-to-backup", { model: { providerID: other, id } })
  await expect(explicit, "an explicit launch in a plan 2 project is not rewritten", explicit, pinned.id)
  await storage.remove(`unbound.fallback.project:${project.id}`)
  models = [{ ...ref, variants: [{ id: "high" }, { id: "low" }] }]
  await expect(`${other}/${id}#low`, "without a project override, keep the explicit worker effort", explicit)
  await storage.set(`unbound.fallback.project:${project.id}`, { projectAgents: { general: `${other}/${id}#high` } })
  models = []
  await expect(undefined, "missing backup is not routed")
  models = [{ ...ref, enabled: false }]
  await expect(undefined, "disabled backup is not routed")
  models = [{ ...ref, variants: [{ id: "low" }] }]
  await expect(undefined, "unavailable effort is not routed")
  models = [ref]
  keys[other] = "fixture-pay-as-you-go"
  await expect(undefined, "the backup must be a plan key")
  keys[other] = keys[home]
  await expect(undefined, "the same key is not a second plan")
  keys[other] = "sk-openscale-plan-other"
  blocked = true
  await expect(undefined, "a blocked allowance is not routed")
  blocked = false
  const backupSession = addSession("boot-failed", { agent: worker.id, model: ref })
  await hooks.get("retry")({ sessionID: backupSession.id, agent: worker.id, model: ref,
    error: { type: "provider.auth", message: "bad fixture key" }, attempt: 2, decision: { retry: false } })
  await expect(undefined, "a resting backup is not routed")
})

const homePlan = "openscale-plan", secondPlan = "openscale-plan-2"
const placementModel = "deepseek/deepseek-v4.1-flash"
const onPlan = (providerID) => ({ providerID, id: placementModel, variant: "low" })
let reviewInstance = 0

async function placementReview({ workerModel, rootModel = onPlan(homePlan) } = {}) {
  const { ctx, hooks, addSession, sessions } = harness()
  const root = addSession("review-root", { model: rootModel })
  const switches = []
  ctx.options = { placeOpenScaleWorkers: true, waitForOpenScaleCapacity: true }
  ctx.tool = { hook: ctx.session.hook }
  ctx.agent = { list: async () => ({ data: [{ id: "general", mode: "subagent", model: workerModel }] }) }
  ctx.model = { list: async () => ({ data: [onPlan(homePlan), onPlan(secondPlan), { providerID: "paid", id: "m" }].map(
    (model) => ({ ...model, variants: [{ id: "low" }] })) }) }
  ctx.provider = { get: async ({ providerID }) => ({ data: { settings: { apiKey: `sk-openscale-plan-${providerID}` } } }) }
  const bus = new EventEmitter()
  ctx.event.subscribe = ({ types, signal }) => {
    const events = on(bus, "event", { signal })
    return { async *[Symbol.asyncIterator]() {
      try {
        for await (const [event] of events) if (types.includes(event.type)) yield event
      } catch (error) { if (!signal.aborted) throw error }
    } }
  }
  ctx.session.switchModel = async ({ sessionID, model }) => {
    switches.push({ sessionID, model })
    const session = sessions.get(sessionID), previous = session.model
    session.model = model
    bus.emit("event", { type: "session.model.selected", created: Date.now(), data: { sessionID, previous, model } })
    await new Promise((resolve) => setImmediate(resolve))
  }
  let rpc
  ctx.rpc.register = async (_, handlers) => { rpc = handlers; return { events: { emit: async () => {} } } }
  const { default: isolatedPlugin } = await import(`./index.mjs?placement-review-${++reviewInstance}`)
  active.push({ stop: await isolatedPlugin.setup(ctx) })
  let sequence = 0
  const dispatch = async (input = {}, parent = root) => {
    const event = { tool: "subagent", sessionID: parent.id, id: `review-tool-${++sequence}`, input: { agent: "general", ...input } }
    await hooks.get("execute.before")(event)
    return event
  }
  const send = async (sessionID, { providerID = homePlan, kind = "primary" } = {}) => {
    const request = new Request("https://api.openscale.so/v1/chat/completions", { method: "POST" })
    const event = { sessionID, request, kind, model: onPlan(providerID) }
    await hooks.get("model.request")?.({ ...event, baseURL: "https://api.openscale.so/v1" })
    await hooks.get(`http.request:${providerID}`)(event)
    return async () => {
      const output = { ...event, response: new Response("fixture") }
      await hooks.get(`http.response:${providerID}`)(output)
      return output.response
    }
  }
  const fill = () => Promise.all(Array.from({ length: 16 }, (_, i) => send(`review-pressure-${i}`)))
  const place = async () => {
    await fill()
    const launch = await dispatch({ model: `${homePlan}/${placementModel}#low` })
    assert.equal(launch.input.model, `${secondPlan}/${placementModel}#low`)
    const child = addSession(`review-child-${sequence}`, { parentID: root.id, agent: "general", model: onPlan(secondPlan) })
    await hooks.get("execute.after")({ ...launch, status: "completed", result: { metadata: { sessionID: child.id } } })
    return child
  }
  const busy = async (session, code = "plan_slots_busy", status = 429) => {
    const event = { sessionID: session.id, agent: "general", model: session.model ?? workerModel, attempt: 4, decision: { retry: true, delay: 200 },
      error: { type: "provider.rate-limit", status, response: { body: JSON.stringify({ error: { code } }) } } }
    await hooks.get("retry")(event)
    return event.decision.delay
  }
  return { ctx, hooks, root, addSession, rpc, switches, dispatch, send, fill, place, busy }
}

test("placement review: a repeated plan-one model keeps a placed child on plan two even when disabled", async () => {
  const { root, addSession, rpc, dispatch, place } = await placementReview()
  const child = await place()
  const prior = `${homePlan}/${placementModel}#low`, actual = `${secondPlan}/${placementModel}#low`
  assert.equal((await dispatch({ sessionID: child.id, model: prior })).input.model, actual)
  await rpc.updateFallbacks({ settings: { placeOpenScaleWorkers: false } })
  assert.equal((await dispatch({ sessionID: child.id, model: prior })).input.model, actual)
  for (const model of [`${homePlan}/different`, "paid/m"]) {
    assert.equal((await dispatch({ sessionID: child.id, model })).input.model, model)
  }
  const native = addSession("review-not-placed", { parentID: root.id, model: onPlan(secondPlan) })
  assert.equal((await dispatch({ sessionID: native.id, model: prior })).input.model, prior)
})

test("placement review: a different main provider can launch a worker configured for plan one", async () => {
  const { fill, dispatch } = await placementReview({ workerModel: onPlan(homePlan), rootModel: { providerID: "paid", id: "m" } })
  await fill()
  assert.equal((await dispatch()).input.model, `${secondPlan}/${placementModel}#low`)
})

test("placement review: repeated pre-header failures do not fill the plan", async () => {
  const { send, dispatch } = await placementReview()
  for (let i = 0; i < 16; i++) await send(`failed-${i % 2}`)
  assert.equal((await dispatch()).input.model, undefined)
})

test("placement review: a primary request on a different provider also retires its pre-header plan attempt", async () => {
  const { hooks, send, dispatch } = await placementReview()
  for (let i = 0; i < 15; i++) await send(`other-${i}`)
  await send("moved")
  await hooks.get("model.request")?.({ kind: "primary", sessionID: "moved", model: { providerID: "paid", id: "m" },
    baseURL: "https://example.invalid" })
  assert.equal((await dispatch()).input.model, undefined)
})

test("placement review: a retry leaves a responding stream and a different request kind counted", async () => {
  const { send, dispatch } = await placementReview()
  for (let i = 0; i < 13; i++) await send(`other-${i}`)
  const stream = await (await send("multi"))()
  await send("multi", { kind: "compaction" })
  await send("multi")
  try {
    assert.equal((await dispatch()).input.model, `${secondPlan}/${placementModel}#low`)
  } finally { await stream.text() }
})

test("placement review: a worker without a paired fallback keeps ordinary slot refusal handling", async () => {
  const { root, addSession, rpc, switches, busy } = await placementReview()
  await rpc.updateFallbacks({ settings: { fallback: "paid/m" } })
  const worker = addSession("review-unpaired", { parentID: root.id, agent: "general", model: onPlan(secondPlan) })
  assert.equal(await busy(worker), 0)
  assert.equal(switches.at(-1)?.model.providerID, "paid")
})

test("placement review: an unrelated worker's slot refusal does not move a placed worker on its next prompt", async () => {
  const { root, hooks, addSession, rpc, switches, busy, place } = await placementReview()
  const placed = await place()
  await rpc.updateFallbacks({ settings: { fallback: "paid/m" } })
  const worker = addSession("review-unpaired", { parentID: root.id, agent: "general", model: onPlan(secondPlan) })
  assert.equal(await busy(worker), 0)
  await hooks.get("prompt")({ sessionID: placed.id })
  assert.deepEqual(switches.map((event) => event.sessionID), [worker.id])
  const failed = addSession("review-real-provider-failure", { parentID: root.id, agent: "general", model: onPlan(secondPlan) })
  await hooks.get("retry")({ sessionID: failed.id, agent: "general", model: failed.model, attempt: 4,
    decision: { retry: false }, error: { type: "provider.auth" } })
  await hooks.get("prompt")({ sessionID: placed.id })
  assert.deepEqual(switches.map((event) => event.sessionID), [worker.id, failed.id, placed.id], "a real provider failure still uses the ordinary fallback")
})

test("placement review: the off switch keeps wait for placed workers but not new paired workers", async () => {
  const { root, addSession, rpc, busy, switches, place } = await placementReview()
  const placed = await place()
  await rpc.updateFallbacks({ settings: { fallback: `${homePlan}/${placementModel}` } })
  const old = addSession("review-paired-on", { parentID: root.id, agent: "general", model: onPlan(secondPlan) })
  assert.ok(await busy(old) >= 5000, "paired worker waits when enabled")
  await rpc.updateFallbacks({ settings: { placeOpenScaleWorkers: false } })
  assert.ok(await busy(placed) >= 5000, "already placed worker still waits")
  const fresh = addSession("review-paired-off", { parentID: root.id, agent: "general", model: onPlan(secondPlan) })
  assert.equal(await busy(fresh), 0)
  assert.equal(switches.at(-1)?.model.providerID, homePlan)
  assert.ok(await busy(fresh, "model_at_capacity", 200) >= 5000, "legacy capacity wait is unchanged")
})

test("placement review: an early provider refusal waits for the real child ID, not just a matching parent", async () => {
  const { root, hooks, addSession, rpc, fill, dispatch, busy } = await placementReview()
  await rpc.updateFallbacks({ settings: { fallback: "paid/m" } })
  await fill()
  const launch = await dispatch()
  assert.equal(launch.input.model, `${secondPlan}/${placementModel}#low`)
  const worker = (id) => addSession(id, { parentID: root.id, agent: "general", model: onPlan(secondPlan) })
  const child = worker("review-early-child"), twin = worker("review-early-unplaced")
  const refused = busy(child), unplaced = busy(twin)
  await new Promise((resolve) => setImmediate(resolve))
  await hooks.get("execute.after")({ ...launch, status: "completed", result: { metadata: { sessionID: child.id } } })
  assert.ok(await refused >= 5000, "the actual placed child stays on plan 2")
  assert.equal(await unplaced, 0, "a different child with the same parent and model is not placed")
})

test("placement review: expired capacity reservations do not erase provenance of a slow launch", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: Date.now() })
  const { root, hooks, addSession, fill, dispatch } = await placementReview()
  await fill()
  const launch = await dispatch()
  assert.equal(launch.input.model, `${secondPlan}/${placementModel}#low`)
  t.mock.timers.tick(31_000)
  await dispatch({}, addSession("sweep-expired", { model: onPlan(homePlan) }))
  const child = addSession("review-slow-child", { parentID: root.id, agent: "general", model: onPlan(secondPlan) })
  await hooks.get("execute.after")({ ...launch, status: "completed", result: { metadata: { sessionID: child.id } } })
  const followup = await dispatch({ sessionID: child.id, model: `${homePlan}/${placementModel}#low` })
  assert.equal(followup.input.model, `${secondPlan}/${placementModel}#low`)
})

test("placement review: a slow initial lookup cannot delay home admission or mutate it later", async () => {
  const { ctx, fill, dispatch } = await placementReview()
  await fill()
  const original = ctx.storage.get
  let release
  const held = new Promise((resolve) => { release = resolve })
  ctx.storage.get = async (key) => { await held; return original(key) }
  const launch = dispatch()
  let timer
  try {
    const event = await Promise.race([launch, new Promise((resolve) => { timer = setTimeout(resolve, 650, null) })])
    assert.ok(event, "the whole launch must finish well before a hung initial lookup")
    assert.equal(event.input.model, undefined)
    release()
    await new Promise((resolve) => setImmediate(resolve))
    assert.equal(event.input.model, undefined, "expired lookup cannot change tool input after admission")
  } finally { clearTimeout(timer); release(); await launch }
})

for (const { home, backup, launches, spill } of [
  { home: 15, backup: 0, launches: 2, spill: 1 },
  { home: 0, backup: 0, launches: 20, spill: 4 },
  { home: 15, backup: 15, launches: 4, spill: 1 },
]) {
  test(`final review: counts reservations during a ${home}+${launches} parallel batch with ${backup} on backup`, async () => {
    const { send, dispatch } = await placementReview()
    await Promise.all([
      ...Array.from({ length: home }, (_, i) => send(`pre-home-${i}`)),
      ...Array.from({ length: backup }, (_, i) => send(`pre-backup-${i}`, { providerID: secondPlan })),
    ])
    const results = await Promise.all(Array.from({ length: launches }, () => dispatch()))
    assert.equal(results.filter(({ input }) => input.model?.startsWith(`${secondPlan}/`)).length, spill)
  })
}

test("final review: automatic recovery keeps a placement, deliberate model changes clear it", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: Date.now() })
  const { ctx, hooks, rpc, place, dispatch } = await placementReview()
  const child = await place()
  await rpc.updateFallbacks({ settings: { fallback: "paid/m" } })
  await hooks.get("retry")({ sessionID: child.id, agent: "general", model: child.model, attempt: 4,
    decision: { retry: false }, error: { type: "provider.auth" } })
  assert.equal(child.model.providerID, "paid")
  t.mock.timers.tick(12 * 60_000)
  await hooks.get("prompt")({ sessionID: child.id })
  assert.equal(child.model.providerID, secondPlan)
  const repeat = `${homePlan}/${placementModel}`
  assert.equal((await dispatch({ sessionID: child.id, model: repeat })).input.model, `${secondPlan}/${placementModel}#low`)
  await ctx.session.switchModel({ sessionID: child.id, model: { providerID: "paid", id: "m" } })
  await ctx.session.switchModel({ sessionID: child.id, model: onPlan(secondPlan) })
  assert.equal((await dispatch({ sessionID: child.id, model: repeat })).input.model, repeat)
})

test("final review: a plan-two project with a plan-one backup gets the ordinary retry", async () => {
  const { root, addSession, rpc, busy } = await placementReview({ rootModel: onPlan(secondPlan) })
  await rpc.updateProjectFallbacks({ projectSessionID: root.id, settings: { agents: { general: `${homePlan}/${placementModel}` } } })
  const worker = addSession("reverse-pair", { parentID: root.id, agent: "general", model: onPlan(secondPlan) })
  assert.equal(await busy(worker), 0)
})

test("final review: an ordinary settings patch does not persist the runtime placement default", async () => {
  const { ctx, rpc } = await placementReview()
  assert.equal((await rpc.getFallbacks()).settings.placeOpenScaleWorkers, true)
  await rpc.updateFallbacks({ settings: { fallback: "paid/m" } })
  assert.equal(Object.hasOwn((await ctx.storage.get("unbound.fallback.settings")).settings, "placeOpenScaleWorkers"), false)
  await rpc.updateFallbacks({ settings: { placeOpenScaleWorkers: false } })
  assert.equal((await ctx.storage.get("unbound.fallback.settings")).settings.placeOpenScaleWorkers, false)
})

test("final review: the paired wait follows an inherited worker model", async () => {
  const { root, addSession, rpc, busy } = await placementReview({ workerModel: onPlan(homePlan) })
  await rpc.updateProjectFallbacks({ projectSessionID: root.id, settings: { agents: { general: `${secondPlan}/${placementModel}` } } })
  const worker = addSession("inherited-pair", { parentID: root.id, agent: "general" })
  assert.ok(await busy(worker) >= 5000)
})

test("final review: an accepted spill is recorded after a slow child lookup", async () => {
  const { ctx, hooks, root, addSession, fill, dispatch } = await placementReview()
  await fill()
  const launch = await dispatch()
  const child = addSession("late-attribution", { parentID: root.id, agent: "general", model: onPlan(secondPlan) })
  const get = ctx.session.get
  let release
  const gate = new Promise((resolve) => { release = resolve })
  let saved
  const stored = new Promise((resolve) => { saved = resolve })
  const set = ctx.storage.set
  ctx.storage.set = async (key, value) => { await set(key, value); if (key.endsWith(`placement:${child.id}`)) saved(true) }
  ctx.session.get = async (input) => { await gate; return get(input) }
  const ending = hooks.get("execute.after")({ ...launch, status: "completed", result: { metadata: { sessionID: child.id } } })
  let timer
  try {
    await new Promise((resolve) => setTimeout(resolve, 315))
    release()
    await ending
    const recorded = await Promise.race([stored, new Promise((resolve) => { timer = setTimeout(resolve, 350, false) })])
    assert.equal(recorded, true)
    assert.equal((await dispatch({ sessionID: child.id, model: `${homePlan}/${placementModel}` })).input.model, `${secondPlan}/${placementModel}#low`)
  } finally { release(); clearTimeout(timer); await ending }
})

for (const kind of ["title", "compaction"]) {
  test(`final review: an unanswered ${kind} is replaced by the next attempt of its kind`, async () => {
    const { send, dispatch } = await placementReview()
    for (let i = 0; i < 16; i++) await send(`repeated-${kind}`, { kind })
    assert.equal((await dispatch()).input.model, undefined)
  })
}

test("a later refusal in the same chat pauses again at stock attempt 2 and after a finished turn", async () => {
  const settings = { fallback: "good/m", agents: {}, planLimit: "ask" }
  const env = harness({ settings, reading: () => ({ state: "near", reached: false, hasCredits: true, checkedAt: Date.now() + 50 }) })
  env.addSession("s1")
  const pause = await env.start()
  active.push(pause)
  const refusal = (attempt) => ({ sessionID: "s1", attempt, model: { providerID: "openai", id: "m" },
    error: { type: "provider.chatgpt-limit" }, decision: { retry: false, delay: 0 } })

  // First failure of one turn is attempt 2. A later turn starts at attempt 2 again.
  const first = refusal(2)
  assert.equal(await pause.onRetry(first), true)
  assert.deepEqual(first.decision, { retry: true, delay: 0 })
  const req = { sessionID: "s1", kind: "primary", model: { providerID: "openai", id: "m" } }
  const held = env.hooks.get("model.request")(req)
  assert.equal(await until(() => env.forms.size === 1), true)
  env.reply("f1", "wait")
  await held
  const second = refusal(2)
  assert.equal(await pause.onRetry(second), true)
  assert.deepEqual(second.decision, { retry: true, delay: 0 }, "a new failure chain asks again")

  // After a successful step the retry guard is clear even if the next failure reports a later attempt.
  env.emit("session.step.started", { assistantMessageID: "ok", sessionID: "s1", model: { providerID: "good", id: "m" } })
  env.emit("session.step.ended", { assistantMessageID: "ok", sessionID: "s1" })
  const third = refusal(3)
  assert.equal(await pause.onRetry(third), true)
  assert.deepEqual(third.decision, { retry: true, delay: 0 })
})

test("an empty credit wallet does not pause a request before the provider refuses", async () => {
  const env = harness({ reading: () => ({ state: "reached", reached: true, hasCredits: null, checkedAt: Date.now() + 1000, credits: { left: 0 } }) })
  env.addSession("s1")
  const pause = await env.start()
  active.push(pause)
  const req = { sessionID: "s1", kind: "primary", model: { providerID: "openuncensored", id: "m" } }
  const hook = env.hooks.get("model.request")(req)
  const result = await Promise.race([hook.then(() => "done"), new Promise((resolve) => setTimeout(resolve, 60, "held"))])
  assert.equal(result, "done", "a wallet balance alone never holds a request")
  assert.equal(req.baseURL, undefined)
  assert.equal(env.forms.size, 0)
})

test("an empty wallet timestamp does not end an existing credit hold; a refill does", async () => {
  let reading = unknown()
  const env = harness({ reading: () => reading })
  env.addSession("root")
  const pause = await env.start()
  active.push(pause)
  await pause.onRetry(creditRefusal("root"))
  const req = { sessionID: "root", kind: "primary", model: creditModel }
  const held = env.hooks.get("model.request")(req)
  assert.equal(await until(() => env.forms.size === 1), true)
  env.reply("f1", "wait")
  await held
  // A newer empty-wallet reading must not clear the refusal hold.
  reading = { state: "ok", reached: false, hasCredits: null, checkedAt: Date.now() + 100000, credits: { left: 0 } }
  assert.equal((await pause.limitOf(creditModel)).reached, true)
  // A positive refill still ends it.
  reading = { state: "ok", reached: false, hasCredits: null, checkedAt: Date.now() + 100001, credits: { left: 4 } }
  assert.equal((await pause.limitOf(creditModel)).reached, false)
})

test("a cold plan lookup uses the known 16 default at once and learns in the background", { timeout: 5000 }, async () => {
  const home = "openscale-plan", other = "openscale-plan-2", id = "deepseek/deepseek-v4.1-flash"
  const ref = (providerID) => ({ providerID, id, variant: "low" })
  let release
  const slow = new Promise((resolve) => { release = resolve })
  const { ctx, storage, hooks, addSession } = harness({ planAgents: () => slow })
  const project = addSession("cold-placement", { model: ref(home) })
  const workers = [{ id: "general", mode: "subagent" }]
  await storage.set(`unbound.fallback.project:${project.id}`, { projectAgents: { general: `${other}/${id}` } })
  ctx.options = { placeOpenScaleWorkers: true }
  ctx.tool = { hook: ctx.session.hook }
  ctx.agent = { list: async () => ({ data: workers }) }
  ctx.model = { list: async () => ({ data: [ref(home), { ...ref(other), variants: [{ id: "low" }] }] }) }
  ctx.provider = { get: async ({ providerID }) => ({ data: { settings: { apiKey: `sk-openscale-plan-${providerID}` } } }) }
  ctx.rpc.register = async () => ({ events: { emit: async () => {} } })
  active.push({ stop: await fallbackPlugin.setup(ctx) })
  let next = 0
  const start = async (providerID) => {
    const event = { kind: "primary", sessionID: `cold-${++next}`, model: ref(providerID),
      request: new Request("https://api.openscale.so/v1/chat/completions", { method: "POST" }) }
    await hooks.get(`http.request:${providerID}`)?.(event)
    const response = { ...event, response: new Response("fixture") }
    await hooks.get(`http.response:${providerID}`)?.(response)
    return () => response.response.bodyUsed ? undefined : response.response.text()
  }
  const live = []
  try {
    for (let i = 0; i < 16; i++) live.push(await start(home))
    const event = { tool: "subagent", id: "cold-launch", sessionID: project.id, input: { agent: "general" } }
    const at = Date.now()
    await hooks.get("execute.before")?.(event)
    assert.equal(event.input.model, `${other}/${id}`, "first worker spills immediately when home has its known 16")
    assert.ok(Date.now() - at < 240, "the cold plan lookup did not wait for placement budget")
    release({ agents: { [home]: 16, [other]: 4 }, default: 16 })
    await new Promise((resolve) => setTimeout(resolve, 20))
  } finally {
    release?.({ agents: {}, default: 16 })
    for (const finish of live) await finish()
  }
})


test("after a restart an empty wallet does not clear a saved wait; a positive balance or a successful turn does", async () => {
  let reading = { state: "ok", reached: false, hasCredits: null, checkedAt: Date.now() + 1, credits: { left: 0 } }
  const env = harness({ reading: () => reading })
  env.addSession("root", { time: { updated: 50, idle: 50 } })
  const pause = await env.start()
  active.push(pause)
  await env.storage.set(`${PAUSE}root`, { state: "waiting", provider: "openuncensored", model: creditModel.id, project: "proj-1", since: 100, resetAt: null, credit: true, sessions: ["root"] })
  await env.storage.set(`${CHOICE}proj-1:openuncensored`, { answer: "wait", model: creditModel.id, target: null, until: Date.now() + 86400_000, at: 100, credit: true })
  await env.runCheck()
  assert.ok(await env.storage.get(`${PAUSE}root`), "empty wallet did not end the saved wait")
  assert.equal((await env.storage.get(`${CHOICE}proj-1:openuncensored`))?.answer, "wait")
  assert.deepEqual(env.wakes, [])
  reading = { state: "ok", reached: false, hasCredits: null, checkedAt: Date.now() + 2, credits: { left: 0 } }
  success(env, "root")
  assert.equal(await until(async () => (await env.storage.get(`${PAUSE}root`)) === undefined), true, "a successful turn ends it")
  assert.equal(await env.storage.get(`${CHOICE}proj-1:openuncensored`), undefined)
  // A positive refill also ends a saved wait, without a successful turn.
  await env.storage.set(`${PAUSE}root`, { state: "waiting", provider: "openuncensored", model: creditModel.id, project: "proj-1", since: 200, resetAt: null, credit: true, sessions: ["root"] })
  await env.storage.set(`${CHOICE}proj-1:openuncensored`, { answer: "wait", model: creditModel.id, target: null, until: Date.now() + 86400_000, at: 200, credit: true })
  reading = { state: "ok", reached: false, hasCredits: null, checkedAt: Date.now() + 3, credits: { left: 3 } }
  await env.runCheck()
  assert.equal(await env.storage.get(`${PAUSE}root`), undefined, "positive balance ends the saved wait")
  assert.equal(await env.storage.get(`${CHOICE}proj-1:openuncensored`), undefined)
})
