import assert from "node:assert/strict"
import { createHash } from "node:crypto"
import test from "node:test"
import { ACTIVE, AGENT, asksForFullMail, registerBackground } from "./background.mjs"
import { bothEnds } from "./recent.mjs"

const STORE = "unbound.proactive.background"
const HOME_KEY = `${STORE}:home`
const keyFor = (dir) => `${STORE}:${createHash("sha256").update(dir).digest("hex").slice(0, 16)}`

function makeWorld(sessions, { permissions = new Map(), contexts = new Map(), getLimits } = {}) {
  const storage = new Map()
  const automations = []
  const locks = []
  const subscriptions = []
  const sessionHooks = new Map()
  const chains = new Map()
  let nextAuto = 1

  const lock = (fn, dir) => {
    locks.push(dir)
    const next = (chains.get(dir) ?? Promise.resolve()).then(fn, fn)
    chains.set(dir, next.catch(() => {}))
    return next
  }

  async function open(directory) {
    const tools = new Map()
    const permissionHooks = new Map()
    const ctx = {
      location: { directory },
      storage: {
        get: async (key) => storage.get(key),
        set: async (key, value) => storage.set(key, structuredClone(value)),
      },
      session: {
        // Like OpenCode: latest activity first, and a cursor carries the first page's filters.
        list: async ({ directory: wanted, parentID, cursor, limit = 100 } = {}) => {
          const query = cursor ? JSON.parse(cursor) : { wanted, parentID, start: 0 }
          const all = sessions
            .filter((session) => (!query.wanted || session.location?.directory === query.wanted) && (query.parentID !== null || !session.parentID))
            .sort((left, right) => (right.time?.updated ?? 0) - (left.time?.updated ?? 0))
          const start = query.start + limit
          return { data: all.slice(query.start, start), ...(start < all.length ? { cursor: { next: JSON.stringify({ ...query, start }) } } : {}) }
        },
        get: async ({ sessionID }) => sessions.find((session) => session.id === sessionID),
        context: async ({ sessionID }) => contexts.get(sessionID) ?? [],
        form: { list: async () => [] },
        hook: async (name, run) => { if (!sessionHooks.has(name)) sessionHooks.set(name, []); sessionHooks.get(name).push(run) },
        synthetic: async () => {},
      },
      provider: { get: async () => null },
      integration: { connection: { active: async () => ({ method: "oauth" }) } },
      agent: { transform: async () => {}, list: async () => [] },
      permission: {
        hook: async (name, fn) => permissionHooks.set(name, fn),
        list: async ({ sessionID }) => permissions.get(sessionID) ?? [],
      },
      tool: { transform: async (fn) => fn({ add: (tool) => tools.set(tool.name, tool), update: () => {} }), reload: async () => {} },
      rpc: () => ({
        getFallbacks: async () => { throw new Error("missing") },
        getOpenUpdates: async () => { throw new Error("missing") },
        ...(getLimits ? { getLimits } : {}),
      }),
      event: { async *subscribe({ signal } = {}) { subscriptions.push(signal) } },
      experimental: {
        push: { hook: async () => {}, send: async () => {} },
        automation: {
          list: async ({ sessionID }) => ({ data: automations.filter((item) => item.sessionID === sessionID) }),
          create: async (item) => {
            const created = { id: `a${nextAuto++}`, status: "active", ...structuredClone(item) }
            automations.push(created)
            return created
          },
          delete: async ({ automationID }) => {
            const index = automations.findIndex((item) => item.id === automationID)
            if (index >= 0) automations.splice(index, 1)
          },
        },
      },
    }
    const api = await registerBackground(ctx, {
      lock,
      sessionDirectory: (session) => session?.location?.directory ?? null,
      emit: async () => {},
      suggestions: { history: async () => [], save: async () => 0 },
      channels: async () => sessions.filter((session) => session.metadata?.["unbound.sidebar"] && !session.parentID && !session.fork && session.time.archived == null)
        .map((session) => ({ id: session.id, directory: session.location.directory, primary: true })),
    })
    return { ...api, tools, permissionHooks }
  }

  return { storage, automations, locks, subscriptions, sessionHooks, open }
}

const primary = (id, directory, extra = {}) => ({
  id,
  parentID: null,
  time: { archived: null },
  location: { directory },
  metadata: { "unbound.sidebar": { primary: true } },
  ...extra,
})

test("changing settings from another folder updates the main conversation's single record and schedules", async () => {
  const mainDir = "/work/main"
  const otherDir = "/work/trip"
  const world = makeWorld([primary("home", mainDir)])
  const main = await world.open(mainDir)
  const other = await world.open(otherDir)
  try {
    await main.update({ enabled: true, model: "fix/quiet", checksOn: false, quietOn: false })
    world.storage.set(keyFor(mainDir), {
      ...world.storage.get(keyFor(mainDir)),
      lastRun: { brief: 12345 },
      raised: [{ key: "k1", text: "item", at: Date.now() }],
    })
    world.locks.length = 0

    const settingsTool = other.tools.get("unbound_proactive_settings")
    const result = JSON.parse((await settingsTool.execute({ briefTime: "07:45", paused: true })).content)

    assert.equal(result.revision, 2)
    assert.equal(result.settings.briefTime, "07:45")
    assert.equal(result.settings.paused, true)
    assert.equal(result.settings.model, "fix/quiet")
    assert.deepEqual(world.locks, [mainDir])
    assert.equal(world.storage.get(HOME_KEY), keyFor(mainDir))
    assert.equal(world.storage.get(ACTIVE), true)
    assert.equal(world.storage.has(keyFor(otherDir)), false)
    assert.deepEqual(world.storage.get(keyFor(mainDir)).lastRun, { brief: 12345 })
    assert.equal(world.storage.get(keyFor(mainDir)).raised.length, 1)
    assert.equal(world.automations.length, 1)
    assert.equal(world.automations[0].sessionID, "home")
    assert.equal(world.automations[0].trigger.cron, "45 7 * * *")
    assert.deepEqual((await main.read()).settings, (await other.read()).settings)
    assert.equal((await main.read()).revision, 2)
    assert.equal((await other.read()).revision, 2)
  } finally {
    main.stop()
    other.stop()
  }
})

test("changing settings from another folder works before the main folder saved anything", async () => {
  const mainDir = "/work/main"
  const otherDir = "/work/trip"
  const world = makeWorld([primary("home", mainDir)])
  const main = await world.open(mainDir)
  const other = await world.open(otherDir)
  try {
    const updated = await other.update({ enabled: true, model: "fix/quiet", checksOn: false, quietOn: false })
    assert.equal(updated.revision, 1)
    assert.equal(world.storage.get(HOME_KEY), keyFor(mainDir))
    assert.equal(world.storage.has(keyFor(otherDir)), false)
    assert.equal(world.automations.length, 1)
    assert.equal(world.automations[0].sessionID, "home")
    assert.equal((await main.read()).revision, 1)
  } finally {
    main.stop()
    other.stop()
  }
})

test("expectedRevision is checked against the main conversation's record", async () => {
  const mainDir = "/work/main"
  const otherDir = "/work/trip"
  const world = makeWorld([primary("home", mainDir)])
  const main = await world.open(mainDir)
  const other = await world.open(otherDir)
  try {
    await main.update({ enabled: true, model: "fix/quiet", checksOn: false })
    await assert.rejects(() => other.update({ paused: true }, 0), /settings_conflict:1!=0/)
    const ok = await other.update({ paused: true }, 1)
    assert.equal(ok.revision, 2)
    assert.equal(world.storage.has(keyFor(otherDir)), false)
  } finally {
    main.stop()
    other.stop()
  }
})

test("missing, archived, child, or directory-less primary sessions are refused", async () => {
  const mainDir = "/work/main"
  const otherDir = "/work/trip"
  const cases = [
    [],
    [primary("home", mainDir, { time: { archived: 1 } })],
    [primary("home", mainDir, { parentID: "root" })],
    [primary("home", "")],
  ]
  for (const sessions of cases) {
    const world = makeWorld(sessions)
    const other = await world.open(otherDir)
    try {
      await assert.rejects(() => other.update({ enabled: true, model: "fix/quiet" }), /everything_conversation_unavailable/)
      assert.equal(world.storage.size, 0)
      assert.equal(world.automations.length, 0)
    } finally {
      other.stop()
    }
  }
})

test("a fork of the main conversation is not taken for it", async () => {
  const world = makeWorld([primary("fork", "/work/main", { fork: { sessionID: "home" } }), primary("home", "/work/main")])
  const main = await world.open("/work/main")
  try {
    await main.update({ enabled: true, model: "fix/quiet", quietOn: false })
    const run = await main.tools.get("unbound_proactive_due").execute({ kind: "check" }, { sessionID: "fork" })
    assert.equal(run.output.state.skipped, "everything_conversation_changed")
  } finally {
    main.stop()
  }
})

test("gate and report stay strict about the plugin copy's own folder", async () => {
  const mainDir = "/work/main"
  const otherDir = "/work/trip"
  const world = makeWorld([
    primary("home", mainDir),
    { id: "child", parentID: "home", time: { archived: null }, location: { directory: mainDir } },
  ])
  const main = await world.open(mainDir)
  const other = await world.open(otherDir)
  try {
    await other.update({ enabled: true, model: "fix/quiet", quietOn: false })
    // Even if another folder somehow had its own enabled record, gate() only trusts its own directory's home.
    world.storage.set(keyFor(otherDir), { revision: 1, settings: { enabled: true, paused: false, model: "fix/quiet", quietOn: false } })
    const due = await other.tools.get("unbound_proactive_due").execute({ kind: "check" }, { sessionID: "home" })
    assert.equal(due.output.state.skipped, "everything_conversation_changed")

    await assert.rejects(
      () => other.tools.get("unbound_proactive_report").execute({ kind: "check" }, { agent: AGENT, sessionID: "child" }),
      /background_run_only/,
    )
  } finally {
    main.stop()
    other.stop()
  }
})

test("non-array tools input is refused cleanly without throwing inside permission evaluation", async () => {
  for (const bad of [{ tools: { tool_slug: "GMAIL_FETCH_EMAILS" } }, { tools: "GMAIL_FETCH_EMAILS" }, { tools: 42 }, null, undefined]) {
    assert.equal(asksForFullMail(bad), false)
  }
  assert.equal(asksForFullMail({ tools: [{ tool_slug: "GMAIL_FETCH_EMAILS" }] }), true)
  assert.equal(asksForFullMail({ tools: [{ tool_slug: "GMAIL_FETCH_EMAILS", arguments: { verbose: false } }] }), false)

  const world = makeWorld([primary("home", "/work/main")])
  const main = await world.open("/work/main")
  try {
    const evaluate = main.permissionHooks.get("evaluate")
    for (const input of [{ tools: { tool_slug: "GMAIL_FETCH_EMAILS" } }, { tools: "GMAIL_FETCH_EMAILS" }]) {
      const event = { agent: AGENT, action: "composio_COMPOSIO_MULTI_EXECUTE_TOOL", effect: "allow", metadata: { input } }
      evaluate(event)
      assert.equal(event.effect, "deny")
      assert.match(event.message, /can only read/)
    }
  } finally {
    main.stop()
  }
})

test("many background runs don't hide Everything or a conversation that waits for the owner", async () => {
  const directory = "/work/main"
  const now = Date.now()
  const DAY = 24 * 60 * 60 * 1000
  const runs = Array.from({ length: 120 }, (_, index) => ({
    id: `run_${index}`, parentID: "home", agent: AGENT, title: `Check ${index}`,
    time: { archived: null, updated: now - index * 1000 }, location: { directory },
  }))
  const waiting = {
    id: "waiting", parentID: null, title: "Needs approval",
    time: { archived: null, updated: now - 2 * DAY, idle: now - 2 * DAY, viewed: 0 }, location: { directory: "/work/other" },
  }
  const home = primary("home", directory, { model: { providerID: "fix", id: "quiet" }, time: { archived: null, updated: now - 20 * DAY } })
  const world = makeWorld([...runs, waiting, home], {
    permissions: new Map([["waiting", [{ id: "perm_1" }]]]),
    contexts: new Map([["waiting", [{ type: "assistant", content: [{ type: "text", text: "Waiting on approval." }] }]]]),
  })
  const main = await world.open(directory)
  try {
    await main.update({ enabled: true, model: "fix/quiet", quietOn: false })
    const run = await main.tools.get("unbound_proactive_due").execute({ kind: "check" }, { sessionID: "home" })
    assert.equal(run.output.state.started, true)
    const context = JSON.parse(/<context>\n([\s\S]*?)\n<\/context>/.exec(run.output.send.prompt)[1])
    assert.deepEqual(context.conversations.map((item) => [item.title, item.waitingOnOwner]), [["Needs approval", true]])
    const reported = await main.tools.get("unbound_proactive_report").execute(
      { kind: "check", message: "Approval waiting.", items: [{ key: "perm:1", summary: "Approval waiting." }] },
      { agent: AGENT, sessionID: "run_0" },
    )
    assert.equal(reported.content, "Sent.")
  } finally {
    main.stop()
  }
})

test("a long reply keeps its result and its question", () => {
  const kept = bothEnds(`Two problems must be fixed.${"x".repeat(2000)}Shall I start?`)
  assert.ok(kept.startsWith("Two problems must be fixed.") && kept.endsWith("Shall I start?") && kept.length < 650)
  assert.equal(bothEnds("Done."), "Done.")
})

test("stopping a folder copy ends its event subscription", async () => {
  const world = makeWorld([primary("home", "/work/main")])
  const main = await world.open("/work/main")
  assert.equal(world.subscriptions.length, 1)
  assert.equal(world.subscriptions[0]?.aborted, false)
  main.stop()
  assert.equal(world.subscriptions[0]?.aborted, true)
})

test("a background model request keeps the model variant", async () => {
  const asked = []
  const world = makeWorld([primary("home", "/work/main")], { getLimits: async (input) => { asked.push(input); return { state: "reached" } } })
  const main = await world.open("/work/main")
  try {
    const hook = world.sessionHooks.get("model.request")[0]
    await assert.rejects(() => hook({ agent: AGENT, sessionID: "home", model: { providerID: "claude-agent", id: "sonnet", variant: "account2" } }), /Background run stopped: plan_limit/)
    assert.deepEqual(asked, [{ provider: "claude-agent", model: "sonnet", variant: "account2" }])
  } finally {
    main.stop()
  }
})
