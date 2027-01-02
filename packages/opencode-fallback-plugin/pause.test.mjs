import assert from "node:assert/strict"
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

function harness({ settings = { fallback: "good/m", agents: {}, planLimit: "ask" }, reading = ({ provider }) => provider === "openai" ? { reached: true, state: "reached", checkedAt: Date.now() } : { reached: false, state: "ok", checkedAt: Date.now() } } = {}) {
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
      ? { getLimits: async (input) => reading(input) }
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

test("a later refusal in the same chat pauses again at stock attempt 2 and after a finished turn", async () => {
  const settings = { fallback: "good/m", agents: {}, planLimit: "ask" }
  const env = harness({ settings, reading: () => ({ state: "near", reached: false, hasCredits: true, checkedAt: Date.now() + 50 }) })
  env.addSession("s1")
  const pause = await env.start()
  active.push(pause)
  const refusal = (attempt) => ({ sessionID: "s1", attempt, model: { providerID: "openai", id: "m" },
    error: { type: "provider.chatgpt-limit" }, decision: { retry: false, delay: 0 } })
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
  env.emit("session.step.started", { assistantMessageID: "ok", sessionID: "s1", model: { providerID: "good", id: "m" } })
  env.emit("session.step.ended", { assistantMessageID: "ok", sessionID: "s1" })
  const third = refusal(3)
  assert.equal(await pause.onRetry(third), true)
  assert.deepEqual(third.decision, { retry: true, delay: 0 })
})
