import assert from "node:assert/strict"
import { createHash } from "node:crypto"
import test from "node:test"
import plugin from "./index.mjs"

const DIR = "/work/project"
const DAY_MS = 24 * 60 * 60 * 1000

async function setupPlugin({
  directory = DIR,
  sessions = [],
  messages = new Map(),
  vcs = [],
  onCreate = null,
  onPrompt = null,
  onGet = null,
  onContext = null,
  onTextModel = null,
  openUpdates = [],
  openRequests = [],
  event,
  forms = [],
} = {}) {
  const storage = new Map()
  const tools = new Map()
  const pushes = []
  let rpc = null

  const ctx = {
    event,
    location: { directory },
    options: { watchTickMs: 60 * 60 * 1000 },
    storage: {
      get: async (key) => {
        const value = storage.get(key)
        return value === undefined ? undefined : structuredClone(value)
      },
      set: async (key, value) => { storage.set(key, structuredClone(value)) },
    },
    session: {
      list: async ({ directory: wanted } = {}) => {
        const list = wanted ? sessions.filter((s) => (s.location?.directory ?? s.directory) === wanted) : sessions
        return { data: structuredClone(list) }
      },
      get: async ({ sessionID }) => {
        if (onGet) return onGet(sessionID)
        const found = sessions.find((s) => s.id === sessionID)
        if (!found) {
          const err = new Error("session not found")
          err.status = 404
          throw err
        }
        return structuredClone(found)
      },
      context: async ({ sessionID }) => {
        if (onContext) return onContext(sessionID)
        return structuredClone(messages.get(sessionID) ?? [])
      },
      create: async (input) => {
        if (onCreate) return onCreate(input)
        const existing = sessions.find((s) => s.id === input.id)
        if (existing) return structuredClone(existing)
        const created = { id: input.id, parentID: input.parentID, title: input.title, location: { directory }, time: { created: Date.now(), updated: Date.now() } }
        sessions.push(created)
        return structuredClone(created)
      },
      prompt: async (input) => {
        if (onPrompt) return onPrompt(input)
        const list = messages.get(input.sessionID) ?? []
        const existing = list.find((m) => m.id === input.id)
        if (existing) return structuredClone(existing)
        const msg = { id: input.id, sessionID: input.sessionID, type: "user", text: input.text, time: { created: Date.now() } }
        list.push(msg)
        messages.set(input.sessionID, list)
        return structuredClone(msg)
      },
      form: { list: async () => forms },
      hook: async () => {},
      synthetic: async () => {},
    },
    vcs: { status: async () => structuredClone(vcs) },
    agent: { transform: async () => {}, list: async () => [{ id: "general" }] },
    permission: { hook: async () => {}, list: async () => [] },
    skill: { transform: async () => {} },
    tool: { transform: async (fn) => fn({ add: (tool) => tools.set(tool.name, tool), update: () => {} }), reload: async () => {} },
    model: { default: async () => ({ providerID: "fix", id: "main" }) },
    provider: { get: async () => ({ data: { settings: {} } }) },
    integration: { connection: { active: async () => ({ method: "oauth" }) } },
    generate: { text: async () => ({ text: "{}" }) },
    rpc: Object.assign(
      () => ({
        getOpenUpdates: async () => ({ items: openUpdates }),
        getOpenRequests: async () => ({ items: openRequests }),
        markUpdatesTold: async () => ({}),
        addUpdate: async () => ({ added: false }),
        getFallbacks: async () => { throw new Error("not installed") },
      }),
      {
        register: async (_def, handlers) => {
          rpc = handlers
          return { events: { emit: async () => {} } }
        },
      },
    ),
    experimental: {
      generate: { text: async (args) => ({ text: onTextModel ? await onTextModel(args) : '{"needed":false}' }) },
      push: {
        hook: async () => {},
        send: async (note) => { pushes.push(note) },
        clear: async () => {},
      },
      automation: {
        list: async () => [],
        create: async (item) => ({ id: "auto_1", status: "active", ...structuredClone(item) }),
        delete: async () => {},
      },
    },
  }

  const stop = await plugin.setup(ctx)
  return { rpc, tools, storage, sessions, messages, pushes, stop }
}

const rootSession = (id, title = "Main", extra = {}) => ({
  id,
  parentID: null,
  title,
  location: { directory: DIR },
  metadata: { "unbound.sidebar": { primary: id === "home", order: 1 } },
  time: { created: 1000, updated: 1000, archived: null },
  ...extra,
})

test("running child tasks do not report stale outcomes or transient retries until idle", async () => {
  const t1 = Date.now() - 60_000
  const t2 = Date.now() - 10_000
  const root = rootSession("home", "Everything")
  const failedResumed = {
    id: "child_failed",
    parentID: "home",
    title: "Fix tests",
    location: { directory: DIR },
    time: { created: t1 - 5000, busy: t2, idle: t1, updated: t2, viewed: 0 },
  }
  const retrying = {
    id: "child_retry",
    parentID: "home",
    title: "Sync docs",
    location: { directory: DIR },
    time: { created: t2, busy: t2, updated: t2, viewed: 0 },
  }
  const messages = new Map([
    ["home", []],
    ["child_failed", [
      { id: "m1", type: "assistant", content: [{ type: "text", text: "Old failure" }], time: { created: t1 } },
      { id: "m2", type: "idle", outcome: "failed", time: { created: t1 } },
    ]],
    ["child_retry", [
      { id: "m3", type: "assistant", retry: { error: { message: "rate limit" } }, time: { created: t2 } },
    ]],
  ])
  const env = await setupPlugin({ sessions: [root, failedResumed, retrying], messages })
  try {
    const whileRunning = await env.rpc.getDailyBrief({ channelID: "home" })
    assert.deepEqual(whileRunning.morningBrief, [])
    assert.deepEqual(whileRunning.suggestions, [])
    const catchUpRunning = await env.rpc.catchMeUp({ channelID: "home" })
    assert.equal(catchUpRunning.counts.taskUpdates, 0)
    assert.equal(catchUpRunning.counts.unseenReplies, 0)

    // Once the resumed task stops with a failure, it appears normally.
    failedResumed.time.idle = t2 + 1000
    const afterIdle = await env.rpc.getDailyBrief({ channelID: "home" })
    assert.deepEqual(afterIdle.morningBrief.map((item) => item.sessionID), ["child_failed"])
    assert.deepEqual(afterIdle.suggestions.map((card) => card.sourceKind), ["task_outcome"])
  } finally {
    env.stop()
  }
})

test("viewed and marked-done child tasks stay cleared even when metadata updates advance time.updated", async () => {
  const t1 = Date.now() - 60_000
  const t2 = Date.now() - 5_000
  const root = rootSession("home", "Everything")
  const doneTask = {
    id: "child_done",
    parentID: "home",
    title: "Audit dependencies",
    location: { directory: DIR },
    time: { created: t1 - 5000, busy: t1 - 1000, idle: t1, viewed: t1, updated: t2 },
  }
  const unreadTask = {
    id: "child_unread",
    parentID: "home",
    title: "Draft changelog",
    location: { directory: DIR },
    time: { created: t1 - 5000, busy: t1 - 1000, idle: t1, viewed: 0, updated: t1 },
  }
  const messages = new Map([
    ["home", []],
    ["child_done", [{ id: "m1", type: "idle", outcome: "succeeded", time: { created: t1 } }]],
    ["child_unread", [{ id: "m2", type: "idle", outcome: "succeeded", time: { created: t1 } }]],
  ])
  const env = await setupPlugin({ sessions: [root, doneTask, unreadTask], messages })
  try {
    const overview = await env.rpc.getOverview({ channelID: "home" })
    assert.deepEqual(overview.morningBrief.map((item) => item.sessionID), ["child_unread"])
    assert.equal(overview.morningBrief[0].updatedAt, t1)

    const catchUp = await env.rpc.catchMeUp({ channelID: "home" })
    assert.deepEqual(catchUp.items.taskUpdates.map((item) => item.sessionID), ["child_unread"])
  } finally {
    env.stop()
  }
})

test("empty or whitespace child-task titles get a non-empty fallback title", async () => {
  const t1 = Date.now() - 30_000
  const root = rootSession("home", "Everything")
  const emptyTitle = {
    id: "child_empty",
    parentID: "home",
    title: "",
    location: { directory: DIR },
    time: { created: t1, idle: t1, updated: t1, viewed: 0 },
  }
  const blankTitle = {
    id: "child_blank",
    parentID: "home",
    title: "   ",
    location: { directory: DIR },
    time: { created: t1, idle: t1, updated: t1, viewed: 0 },
  }
  const messages = new Map([
    ["home", []],
    ["child_empty", [{ id: "m1", type: "idle", outcome: "succeeded", time: { created: t1 } }]],
    ["child_blank", [{ id: "m2", type: "idle", outcome: "failed", time: { created: t1 } }]],
  ])
  const env = await setupPlugin({ sessions: [root, emptyTitle, blankTitle], messages })
  try {
    const brief = await env.rpc.getDailyBrief({ channelID: "home" })
    assert.equal(brief.morningBrief.length, 2)
    for (const item of brief.morningBrief) assert.equal(item.title, "Task")
    const outcomeCard = brief.suggestions.find((card) => card.sourceKind === "task_outcome")
    assert.equal(outcomeCard.title, "Investigate “Task”")
  } finally {
    env.stop()
  }
})

test("failed prompt delivery clears pendingStart on reconcile so dismiss, snooze, and expiry work", async () => {
  const root = rootSession("home", "Everything")
  const vcs = [{ path: "notes.txt", status: "modified" }]
  let failPrompt = true
  let failGet = false
  const env = await setupPlugin({
    sessions: [root],
    vcs,
    onGet: async (sessionID) => {
      if (failGet && sessionID.startsWith("ses_")) throw new Error("temporary_server_error")
      const found = env.sessions.find((s) => s.id === sessionID)
      if (!found) {
        const err = new Error("not found")
        err.status = 404
        throw err
      }
      return structuredClone(found)
    },
    onPrompt: async (input) => {
      if (failPrompt) throw new Error("prompt_delivery_failed")
      const list = env.messages.get(input.sessionID) ?? []
      const msg = { id: input.id, sessionID: input.sessionID, type: "user", text: input.text, time: { created: Date.now() } }
      list.push(msg)
      env.messages.set(input.sessionID, list)
      return structuredClone(msg)
    },
  })
  try {
    const refreshed = await env.rpc.refreshSuggestions({ channelID: "home" })
    const card = refreshed.suggestions[0]
    assert.ok(card)

    // Child is created, then prompt throws -> pendingStart remains persisted in storage.
    await assert.rejects(() => env.rpc.startSuggestion({ cardID: card.id, channelID: "home" }), /prompt_delivery_failed/)
    assert.ok(env.sessions.some((s) => s.id === card.childSessionID))

    // While OpenCode cannot be queried, actOnSuggestion safely refuses instead of clearing pendingStart.
    failGet = true
    await assert.rejects(
      () => env.rpc.actOnSuggestion({ cardID: card.id, channelID: "home", action: "dismiss" }),
      /suggestion_start_in_progress/,
    )
    failGet = false

    // Once OpenCode confirms the prompt was not delivered, snooze and dismiss succeed.
    const snoozed = await env.rpc.actOnSuggestion({ cardID: card.id, channelID: "home", action: "snooze", snoozeMs: 1000 })
    assert.equal(snoozed.card.status, "snoozed")
    assert.equal(snoozed.card.pendingStart, null)

    const dismissed = await env.rpc.actOnSuggestion({ cardID: card.id, channelID: "home", action: "dismiss" })
    assert.equal(dismissed.card.status, "dismissed")

    // If prompt WAS delivered before a crash, actOnSuggestion reconciles it to started and refuses dismiss.
    const storedKey = [...env.storage.keys()].find((k) => k.startsWith("unbound.proactive.suggestions:"))
    const map = env.storage.get(storedKey)
    map[card.id].status = "open"
    map[card.id].dismissedAt = null
    map[card.id].pendingStart = {
      childSessionID: card.childSessionID,
      promptMessageID: card.promptMessageID,
      expectedText: card.actionPrompt,
      attemptedAt: Date.now(),
    }
    env.messages.set(card.childSessionID, [{ id: card.promptMessageID, sessionID: card.childSessionID, type: "user", text: card.actionPrompt }])
    await assert.rejects(
      () => env.rpc.actOnSuggestion({ cardID: card.id, channelID: "home", action: "dismiss" }),
      /suggestion_already_started/,
    )
    assert.equal(env.storage.get(storedKey)[card.id].status, "started")
  } finally {
    env.stop()
  }
})

function briefingFixture() {
  const now = Date.now()
  const inboxDir = "/work/inbox"
  const home = rootSession("home", "Main", { time: { updated: now, archived: null } })
  const inbox = rootSession("ses_inbox", "Side channel", { location: { directory: inboxDir } })
  const settings = { enabled: true, model: "fix/main", watchOn: false,
    textsOn: true, textsInbox: { sessionID: inbox.id, ownerName: "Avery", includeUnknown: true, excludeDirectChatIDs: [] } }
  const reply = (id, text, at) => ({ id, type: "assistant", content: [{ type: "text", text }], time: { completed: at } })
  const idle = (at) => ({ type: "idle", time: { created: at } })
  const context = async (env, kind) => {
    const run = await env.tools.get("unbound_proactive_due").execute({ kind }, { sessionID: home.id })
    assert.equal(run.output.state.started, true)
    return JSON.parse(/<context>\n([\s\S]*?)\n<\/context>/.exec(run.output.send.prompt)[1])
  }
  return { now, inboxDir, home, inbox, settings, reply, idle, context }
}

test("briefs and check-ins omit started inbox-card tasks and their relayed replies, not other work in the channel", async () => {
  const { now, inboxDir, home, inbox, settings, reply, idle, context } = briefingFixture()
  const task = (id, title, at) => ({ id, title, parentID: inbox.id, location: { directory: inboxDir }, time: { idle: at, updated: at } })
  const regular = task("ses_regular", "Review payment flow", now - 4000)
  const text = task("ses_text", "Private card title", now - 3000)
  const untold = task("ses_untold", "Private card not yet relayed", now - 500)
  inbox.time = { idle: now - 1000, updated: now - 1000 }
  const env = await setupPlugin({
    sessions: [home, inbox, untold, text, regular],
    messages: new Map([
      [regular.id, [reply("ordinary-task-reply", "The payment flow works.", regular.time.idle)]],
      [text.id, [reply("private-task-reply", "Private task result.", text.time.idle)]],
      [untold.id, [reply("private-untold-reply", "Private task result not yet relayed.", untold.time.idle)]],
      [inbox.id, [
        reply("ordinary-reply", "Shall I review the invoice?", now - 5000), idle(now - 5000),
        { type: "synthetic", metadata: { source: "subagent", childID: text.id } },
        reply("private-relay", "Private result passed on. Shall I draft a second reply?", now - 1000), idle(now - 1000),
      ]],
    ]),
    openUpdates: [
      { id: "text", taskID: text.id, title: "Private coordinator update", kind: "stalled" },
      { id: "regular", taskID: regular.id, title: "Ordinary coordinator update", kind: "stalled" },
    ],
    openRequests: [{ id: "text-question", sessionID: text.id, messageID: "private-task-reply", state: "waiting", text: "Private question", at: now - 2000 }],
  })
  try {
    const suggestionKey = `unbound.proactive.suggestions:${createHash("sha256").update(inboxDir).digest("hex").slice(0, 16)}`
    env.storage.set(suggestionKey, {
      text: { sourceKind: "background", textInbox: true, channelID: inbox.id, childSessionID: text.id, startedSessionID: text.id, status: "started" },
      untold: { sourceKind: "background", textInbox: true, channelID: inbox.id, childSessionID: untold.id, status: "started" },
      ordinary: { sourceKind: "background", channelID: inbox.id, childSessionID: regular.id, startedSessionID: regular.id, status: "started" },
    })
    await env.rpc.updateBackground({ settings })
    for (const kind of ["brief", "check"]) {
      const evidence = await context(env, kind)
      assert.doesNotMatch(JSON.stringify(evidence), /Private/)
      assert.deepEqual(evidence.conversations[0].newTaskResults, [{ title: regular.title, lastReply: "The payment flow works." }])
      assert.deepEqual(evidence.offeredInChats, [{ chat: inbox.title, offer: "Shall I review the invoice?" }])
      assert.deepEqual(evidence.taskUpdates.map(({ title }) => title), ["Ordinary coordinator update"])
    }
  } finally {
    env.stop()
  }
})

test("only the configured native automation, not a lookalike schedule, is private in the brief and check-in", async () => {
  const { now, home, inbox, settings, reply, idle, context } = briefingFixture()
  const automation = (id) => ({ type: "synthetic", metadata: { source: "automation", automation: { id, name: "Fast check", run: 1, trigger: "schedule" } } })
  inbox.time = { idle: now - 1000, updated: now - 1000 }
  const env = await setupPlugin({
    sessions: [home, inbox],
    messages: new Map([[inbox.id, [
      automation("aut_other"), reply("other-schedule", "Would you like the weekly recap?", now - 5000), idle(now - 5000),
      automation("aut_private"), reply("private-schedule", "Private schedule result. Shall I draft another reply?", now - 1000), idle(now - 1000),
    ]]]),
    openRequests: [{ id: "private", sessionID: inbox.id, messageID: "private-schedule", state: "waiting", text: "Private schedule question", at: now - 1000 }],
  })
  try {
    await env.rpc.updateBackground({ settings: { ...settings, textsInbox: { ...settings.textsInbox, excludeAutomationID: "aut_private" } } })
    assert.equal((await env.rpc.getBackground()).settings.textsInbox.excludeAutomationID, "aut_private")
    for (const kind of ["brief", "check"]) {
      const evidence = await context(env, kind)
      assert.doesNotMatch(JSON.stringify(evidence), /Private/)
      assert.equal(evidence.conversations[0].lastReply, "Would you like the weekly recap?")
      assert.deepEqual(evidence.offeredInChats, [{ chat: inbox.title, offer: "Would you like the weekly recap?" }])
    }
  } finally {
    env.stop()
  }
})

test("a configured automation's native helper and relayed result stay private without hiding an ordinary owner turn", async () => {
  const { now, home, inbox, settings, reply, idle, context } = briefingFixture()
  const tab = (id, title) => ({ id, title, parentID: inbox.id, location: { directory: DIR }, time: { updated: now - 100, idle: now - 100 } })
  const helper = tab("ses_aut_private_3", "Private helper title")
  const other = tab("ses_aut_private_other_3", "Other schedule task")
  const relay = { type: "synthetic", metadata: { source: "subagent", childID: helper.id } }
  const env = await setupPlugin({
    sessions: [home, inbox, helper, other],
    messages: new Map([
      [inbox.id, [
        relay, reply("private-relay", "Private helper offer. Shall I draft it?", now - 9000), idle(now - 9000),
        { type: "user", text: "What about the design proof?" },
        reply("ordinary", "The ordinary design proof is ready.", now - 5000), idle(now - 5000),
      ]],
      [helper.id, [reply("helper-result", "Private helper result.", now - 100), idle(now - 100)]],
      [other.id, [reply("other-result", "The other schedule finished.", now - 100), idle(now - 100)]],
    ]),
    openUpdates: [{ id: "private-update", taskID: helper.id, title: "Private helper update" }, { id: "ordinary-update", taskID: other.id, title: "Ordinary helper update" }],
  })
  inbox.time = { idle: now - 5000, updated: now - 100 }
  try {
    await env.rpc.updateBackground({ settings: { ...settings, textsInbox: { ...settings.textsInbox, excludeAutomationID: "aut_private" } } })
    for (const kind of ["brief", "check"]) {
      const evidence = await context(env, kind)
      assert.doesNotMatch(JSON.stringify(evidence), /Private/)
      assert.match(JSON.stringify(evidence), /The ordinary design proof is ready/)
      assert.match(JSON.stringify(evidence), /The other schedule finished/)
      assert.match(JSON.stringify(evidence), /Ordinary helper update/)
    }
  } finally {
    env.stop()
  }
})

test("a briefing does not send evidence collected with a text-inbox setting that changed in flight", async () => {
  const { now, home, inbox, settings, reply, idle } = briefingFixture()
  inbox.time = { idle: now - 1000, updated: now - 1000 }
  let saved = false
  const env = await setupPlugin({
    sessions: [home, inbox],
    onContext: async (id) => {
      if (id !== inbox.id) return []
      if (!saved) {
        saved = true
        await env.rpc.updateBackground({ settings: { textsInbox: { ...settings.textsInbox, excludeAutomationID: "aut_private" } } })
      }
      return [
        { type: "synthetic", metadata: { source: "automation", automation: { id: "aut_private" } } },
        reply("private", "Private draft offer.", now - 1000), idle(now - 1000),
      ]
    },
  })
  try {
    await env.rpc.updateBackground({ settings })
    const run = await env.tools.get("unbound_proactive_due").execute({ kind: "brief" }, { sessionID: home.id })
    assert.equal(run.output.state.skipped, "text_inbox_changed")
    assert.equal(run.output.send, undefined)
    assert.equal((await env.rpc.getBackground()).lastRun.brief, undefined)
  } finally {
    env.stop()
  }
})

test("expired snoozes preserve expiry age, allow withdrawal, and obey the open-card cap", async () => {
  const root = rootSession("home", "Everything")
  const env = await setupPlugin({ sessions: [root] })
  try {
    await env.rpc.updateBackground({ settings: { enabled: true, model: "fix/main", quietOn: false, briefOn: false, checksOn: false, watchOn: false } })
    const report = env.tools.get("unbound_proactive_report")
    const bgChild = { id: "bg_run_1", parentID: "home", location: { directory: DIR }, time: { created: Date.now(), updated: Date.now() } }
    env.sessions.push(bgChild)

    const mkSuggestion = (key, title) => ({
      key,
      title,
      reason: `${title} needs attention.`,
      source: "Mail from Dana",
      kind: "reply",
      importance: "normal",
      steps: ["Reply to Dana"],
    })
    await report.execute({ kind: "check", suggestions: [mkSuggestion("card-1", "Answer Dana")] }, { agent: "proactive", sessionID: "bg_run_1" })
    const initial = await env.rpc.getOverview({ channelID: "home" })
    assert.equal(initial.suggestions.length, 1)
    const card = initial.suggestions[0]

    // Undo after Hide uses a 1 ms snooze.
    await env.rpc.actOnSuggestion({ cardID: card.id, channelID: "home", action: "snooze", snoozeMs: 1 })
    await new Promise((resolve) => setTimeout(resolve, 10))

    // Passive reads anchor updatedAt to snoozedUntil rather than Date.now().
    const read1 = await env.rpc.getOverview({ channelID: "home" })
    assert.equal(read1.suggestions.length, 1)
    assert.equal(read1.suggestions[0].status, "open")
    await new Promise((resolve) => setTimeout(resolve, 10))
    const read2 = await env.rpc.getOverview({ channelID: "home" })
    assert.equal(read2.suggestions[0].updatedAt, read1.suggestions[0].updatedAt)

    // Saving 4 new cards enforces MAX_OPEN = 4 even when an expired snooze is still "snoozed" in storage.
    for (let i = 2; i <= 5; i++) {
      const runID = `bg_run_${i}`
      env.sessions.push({ id: runID, parentID: "home", location: { directory: DIR }, time: { created: Date.now(), updated: Date.now() } })
      await report.execute({ kind: "check", suggestions: [mkSuggestion(`card-${i}`, `Item ${i}`)] }, { agent: "proactive", sessionID: runID })
    }
    const afterCap = await env.rpc.getOverview({ channelID: "home" })
    assert.equal(afterCap.suggestions.length, 4)
    assert.ok(!afterCap.suggestions.some((c) => c.id === card.id))

    // An expired snooze older than 3 days expires on overview instead of staying open forever.
    const storedKey = [...env.storage.keys()].find((k) => k.startsWith("unbound.proactive.suggestions:"))
    const map = env.storage.get(storedKey)
    const targetID = afterCap.suggestions[0].id
    map[targetID].status = "snoozed"
    map[targetID].updatedAt = Date.now() - 4 * DAY_MS
    map[targetID].snoozedUntil = Date.now() - 4 * DAY_MS + 1
    const afterExpiry = await env.rpc.getOverview({ channelID: "home" })
    assert.ok(!afterExpiry.suggestions.some((c) => c.id === targetID))
  } finally {
    env.stop()
  }
})

test("archived channels, stale cards, and expired snoozes interact cleanly with text cards", async () => {
  const root = rootSession("home", "Everything")
  const yoga = rootSession("yoga", "Harbor Yoga", { metadata: { "unbound.sidebar": { primary: false, order: 2 } } })
  const prompts = []
  let replyJson = '{"needed":false}'
  const env = await setupPlugin({
    sessions: [root, yoga],
    onTextModel: async ({ prompt }) => { prompts.push(prompt); return replyJson },
  })
  try {
    await env.rpc.updateBackground({ settings: { enabled: true, model: "fix/main", quietOn: false, briefOn: false, checksOn: false, watchOn: false, textsOn: true } })
    const textsTool = env.tools.get("unbound_proactive_texts")
    const report = env.tools.get("unbound_proactive_report")
    env.sessions.push({ id: "bg_t1", parentID: "home", location: { directory: DIR }, time: { created: Date.now(), updated: Date.now() } })
    await report.execute({
      kind: "check",
      suggestions: [{ key: "text-1-10", title: "Reply to Sam", reason: "Sam asked.", source: "Text from Sam", kind: "reply", importance: "normal", steps: ["Reply"] }],
    }, { agent: "proactive", sessionID: "bg_t1" })
    const card = (await env.rpc.getOverview({ channelID: "home" })).suggestions[0]
    await env.rpc.actOnSuggestion({ cardID: card.id, channelID: "home", action: "snooze", snoozeMs: 1 })
    await new Promise((resolve) => setTimeout(resolve, 10))

    // 1) Expired-snooze card updates in place without a duplicate card or push alert when Sam texts again.
    const t0 = new Date(Date.now() - 40 * 60_000).toISOString()
    const t1 = new Date(Date.now() - 25 * 60_000).toISOString()
    const t2 = new Date(Date.now() - 15 * 60_000).toISOString()
    env.storage.set("unbound.proactive.texts", {
      chats: { 1: { at: t0, key: "text-1-10", place: "home", title: "Reply to Sam", reply: true, tries: 0 } },
      offers: [],
      alerts: [],
    })
    replyJson = JSON.stringify({ needed: true, title: "Reply to Sam about lunch", why: "Sam followed up.", urgent: false, kinds: ["reply"], project: "", steps: ["Reply to Sam"], reply: "[Sure / Busy]" })
    const chatFollowUp = { id: 1, contact_name: "Sam", identifier: "+14155550100", is_group: false, last_message_at: t1 }
    await textsTool.execute({ step: "list", conversations: [chatFollowUp] })
    await textsTool.execute({ step: "messages", chats: [{ id: 1, messages: [
      { id: 10, created_at: t0, is_from_me: false, text: "Lunch?" },
      { id: 11, created_at: t1, is_from_me: false, text: "At noon?" },
    ] }] })
    await new Promise((resolve) => setTimeout(resolve, 25))
    const updated = (await env.rpc.getOverview({ channelID: "home" })).suggestions
    assert.equal(updated.length, 1)
    assert.equal(updated[0].id, card.id)
    assert.equal(updated[0].title, "Reply to Sam about lunch")
    assert.equal(env.pushes.length, 0)

    // 2) Re-snooze for 1 ms, then owner replies -> withdrawal removes the expired-snooze card.
    await env.rpc.actOnSuggestion({ cardID: card.id, channelID: "home", action: "snooze", snoozeMs: 1 })
    await new Promise((resolve) => setTimeout(resolve, 10))
    const chatReply = { ...chatFollowUp, last_message_at: t2 }
    await textsTool.execute({ step: "list", conversations: [chatReply] })
    await textsTool.execute({ step: "messages", chats: [{ id: 1, messages: [
      { id: 10, created_at: t0, is_from_me: false, text: "Lunch?" },
      { id: 11, created_at: t1, is_from_me: false, text: "At noon?" },
      { id: 12, created_at: t2, is_from_me: true, text: "Sure!" },
    ] }] })
    await new Promise((resolve) => setTimeout(resolve, 25))
    assert.deepEqual((await env.rpc.getOverview({ channelID: "home" })).suggestions, [])
    const sugKey = [...env.storage.keys()].find((k) => k.startsWith("unbound.proactive.suggestions:"))
    assert.equal(env.storage.get(sugKey)[card.id], undefined)

    // 3) Card in an archived project channel reports status null, so a new text lands in Everything and advances the ledger.
    const t3 = new Date(Date.now() - 20 * 60_000).toISOString()
    replyJson = JSON.stringify({ needed: true, title: "Draft intake form for Theo", why: "Theo asked.", urgent: false, kinds: ["document"], project: "Harbor Yoga", steps: ["Draft it"], reply: "" })
    const theo1 = { id: 2, contact_name: "Theo", identifier: "+14155550102", is_group: false, last_message_at: t1 }
    await textsTool.execute({ step: "list", conversations: [theo1] })
    await textsTool.execute({ step: "messages", chats: [{ id: 2, messages: [{ id: 20, created_at: t1, is_from_me: false, text: "Intake form?" }] }] })
    await new Promise((resolve) => setTimeout(resolve, 25))
    assert.equal((await env.rpc.getOverview({ channelID: "yoga" })).suggestions.length, 1)

    yoga.time.archived = Date.now()
    replyJson = JSON.stringify({ needed: true, title: "Answer Theo about coffee", why: "Theo asked about coffee.", urgent: false, kinds: ["reply"], project: "", steps: ["Reply"], reply: "[Yes / No]" })
    const theo2 = { ...theo1, last_message_at: t3 }
    await textsTool.execute({ step: "list", conversations: [theo2] })
    await textsTool.execute({ step: "messages", chats: [{ id: 2, messages: [
      { id: 20, created_at: t1, is_from_me: false, text: "Intake form?" },
      { id: 21, created_at: t3, is_from_me: false, text: "Coffee Friday?" },
    ] }] })
    await new Promise((resolve) => setTimeout(resolve, 25))
    assert.match(prompts.at(-1), /already offered help/)
    const homeCards = (await env.rpc.getOverview({ channelID: "home" })).suggestions
    assert.equal(homeCards.length, 1)
    assert.equal(homeCards[0].title, "Answer Theo about coffee")
    assert.equal(env.pushes.at(-1).sessionID, "home")
    assert.deepEqual((await textsTool.execute({ step: "list", conversations: [theo2] })).output.read, [])

    // 4) An open background card older than 3 days is treated as no longer open by status().
    const map = env.storage.get(sugKey)
    map[homeCards[0].id].updatedAt = Date.now() - 4 * DAY_MS
    const t4 = new Date(Date.now() - 12 * 60_000).toISOString()
    const theo3 = { ...theo1, last_message_at: t4 }
    const promptsBefore = prompts.length
    await textsTool.execute({ step: "list", conversations: [theo3] })
    await textsTool.execute({ step: "messages", chats: [{ id: 2, messages: [
      { id: 22, created_at: t4, is_from_me: false, text: "Still on for Friday?" },
    ] }] })
    await new Promise((resolve) => setTimeout(resolve, 25))
    assert.equal(prompts.length, promptsBefore + 1)
    assert.match(prompts.at(-1), /already offered help/)
  } finally {
    env.stop()
  }
})

test("an idle transcript is read once across scans; views and forms stay live", async () => {
  const root = rootSession("home", "Inbox", { time: { created: 10, updated: 100, busy: 80, idle: 101 } })
  const child = { ...rootSession("child"), parentID: root.id, time: { ...root.time }, outcome: "succeeded" }
  const reads = [], forms = []
  const data = (id) => [
    { type: "assistant", id: "answer", time: { created: 96 }, content: [{ type: "text", text: "One reply." }] },
    { type: "idle", outcome: "succeeded", time: { created: id === root.id ? root.time.idle : child.time.idle } },
  ]
  const feed = new EventTarget()
  const event = {
    subscribe: ({ types, signal }) => (async function* () {
      while (!signal?.aborted) {
        const item = await new Promise((resolve) => {
          feed.addEventListener("message", (e) => resolve(e.detail), { once: true, signal })
          signal?.addEventListener("abort", () => resolve(null), { once: true })
        })
        if (item && types.includes(item.type)) yield item
      }
    })(),
  }
  const env = await setupPlugin({ sessions: [root, child], event, forms,
    onContext: async (id) => { reads.push(id); return data(id) } })
  const scan = () => env.rpc.getDailyBrief({ channelID: root.id })
  try {
    const [first, second] = await Promise.all([scan(), scan()])
    assert.deepEqual(first.morningBrief, second.morningBrief)
    assert.deepEqual(reads, ["home", "child"])
    child.time.viewed = 101
    forms.push({ id: "form-new", title: "New question" })
    const later = await scan()
    assert.equal(later.morningBrief.some(item => item.sessionID === child.id && item.kind === "task_outcome"), false)
    assert.match(JSON.stringify(later), /New question/)
    assert.equal(reads.length, 2)
    root.time.busy = 110
    await scan()
    await scan()
    assert.deepEqual(reads.slice(2), ["home", "home"])
    root.time.idle = 115
    await scan()
    await scan()
    assert.equal(reads.length, 5)
    feed.dispatchEvent(new CustomEvent("message", { detail: { type: "session.compaction.ended", data: { sessionID: child.id } } }))
    await new Promise(setImmediate)
    await scan()
    assert.deepEqual(reads.slice(5), ["child"])
  } finally { env.stop() }
})
