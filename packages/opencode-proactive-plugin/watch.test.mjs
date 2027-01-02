import assert from "node:assert/strict"
import test from "node:test"
import { readFacts, trackFacts } from "./facts.mjs"
import { summarize, dayOf, LIMITS, decide, inspect, patienceFor, readOwnerViews, shownByOwner, startWatch, stillCurrent, stillKnown } from "./watch.mjs"
import { isLoaded, isOwnAddress } from "./models.mjs"
import { CASES, FRESH, NOW } from "./watch-cases.mjs"

const ALL = [...CASES, ...FRESH]
const look = (item) => inspect(item.session, item.state, NOW)

test("every real problem is noticed", () => {
  assert.deepEqual(ALL.filter((item) => item.want && !look(item)).map((item) => item.name), [])
  // Without a local model, the wording rules have to do.
  assert.deepEqual(CASES.filter((item) => item.want && look(item).weak).map((item) => item.name), [])
})

test("nothing harmless is passed on without a second opinion", () => {
  assert.deepEqual(ALL.filter((item) => !item.want && look(item)?.certain).map((item) => item.name), [])
})

test("finished work, old guesses and our own notes don't start a finding", () => {
  const at = (ago) => NOW - ago * 60_000
  const user = (ago) => ({ id: `u${ago}`, type: "user", text: "Tidy the notes", time: { created: at(ago) } })
  const note = (ago, source) => ({ id: `n${ago}`, type: "synthetic", text: "A task stopped", metadata: { source }, time: { created: at(ago) } })
  const says = (ago, text, ...steps) => ({ id: `a${ago}`, type: "assistant", time: { created: at(ago + 1), completed: at(ago) }, content: [
    ...(steps.length ? [{ type: "tool", name: "todowrite", state: { status: "completed", input: { todos: steps.map((status, n) => ({ content: `Step ${n}`, status })) } } }] : []), { type: "text", text }] })
  const stop = (ago, ...messages) => inspect({ id: "s", title: "Notes", time: { busy: at(ago + 5), idle: at(ago) } }, { messages, requests: [] }, NOW)
  const done = "The notes are tidy.", promise = "I'll continue with the second half."

  assert.equal(stop(60, user(70), says(60, done)).weak, true)
  assert.equal(stop(420, user(430), says(420, done)), null)
  assert.equal(stop(60, user(70), says(60, promise, "completed", "completed")), null)
  for (const source of ["unbound-updates", "unbound-finish", "unbound-ledger", "unbound-look-ahead"]) assert.equal(stop(60, user(90), says(80, done), note(70, source), says(60, done)), null, source)
  for (const source of ["a finished worker", "unbound-check", "unbound-reaction"]) assert.equal(stop(60, user(90), note(70, source), says(60, done)).weak, true, source)

  // A promise still counts after our note, but it is the same matter as before the note.
  const before = stop(80, user(90), says(80, promise)), after = stop(60, user(90), says(80, promise), note(70, "unbound-updates"), says(60, promise))
  assert.equal(after.weak, false)
  assert.equal(after.key, before.key)
})

test("a turn that a restart cut off is found, and a running one isn't", () => {
  const MIN = 60_000
  const session = { id: "s", title: "Notes", time: { busy: NOW - 30 * MIN } }
  const messages = [{ id: "u", type: "user", text: "Tidy the notes", time: { created: NOW - 30 * MIN } }]
  const look = (startedAt, more = {}) => inspect(session, { messages, requests: [], startedAt, ...more }, NOW)
  assert.equal(look(NOW - 15 * MIN).type, "cut")
  assert.equal(look(NOW - 15 * MIN).certain, true)
  assert.equal(look(NOW - 5 * MIN), null) // someone may still continue it
  assert.equal(look(NOW - 60 * MIN).type, "quiet")
  // A worker's coordinator waits for it, so it hears sooner. A worker that OpenCode continued has started since.
  const worker = (startedAt, busy = session.time.busy) => inspect({ ...session, parentID: "p", time: { busy } }, { messages, requests: [], startedAt }, NOW)
  assert.equal(worker(NOW - 3 * MIN).type, "cut")
  assert.equal(worker(NOW - MIN), null)
  assert.equal(worker(NOW - 3 * MIN, NOW - 3 * MIN + 500), null)
  assert.equal(look(NOW - 15 * MIN, { childBusy: true }), null)
})

test("a schedule that still fails is told once, not every week", () => {
  const DAY = 86_400_000, since = NOW - 30 * DAY
  const done = { [`schedule:a:${since}`]: { at: since }, "schedule:b:1": { at: since }, "cut:s:1": { at: since }, "cut:s:2": { at: NOW - DAY } }
  assert.deepEqual(Object.keys(stillKnown({ done, failing: { a: { since } } }, NOW)), [`schedule:a:${since}`, "cut:s:2"])
})

test("only a clear FINE drops a finding, and a weak one needs a clear PROBLEM", () => {
  const strong = {}, weak = { weak: true }
  for (const text of ["FINE", " fine.", "**FINE**", "<think>PROBLEM?</think>\nFine"]) assert.equal(decide(strong, text), "fine", text)
  for (const text of ["UNSURE", "", null, "It is not fine", "<think>FINE"]) assert.equal(decide(strong, text), "passed", String(text))
  assert.deepEqual(["PROBLEM", "UNSURE", "FINE", null].map((text) => decide(weak, text)), ["problem", "fine", "fine", "later"])
  // Words alone can wait for the model.
  assert.deepEqual(["UNSURE", null].map((text) => decide({ early: true }, text)), ["passed", "later"])
})

test("only the owner's own computers may judge", () => {
  for (const url of ["http://100.104.1.2:8002/v1", "http://127.0.0.1:1/v1", "http://192.168.1.4/v1", "http://studio.local:8002", "https://studio.tail1.ts.net/v1", "http://[::1]:80"]) assert.ok(isOwnAddress(url), url)
  for (const url of ["https://api.openai.com/v1", "http://100.200.1.1/v1", "http://172.32.0.1", "https://10.evil.com", "https://ts.net.evil.com", "", undefined]) assert.ok(!isOwnAddress(url), String(url))
})

test("a model that is not loaded is never asked", async () => {
  const GB = 1e9
  const ask = (body, status = 200) => isLoaded({ baseURL: "http://127.0.0.1:1/v1", apiKey: "k" }, "muse", async (url, options) => {
    assert.equal(url, "http://127.0.0.1:1/v1/models/status")
    assert.equal(options.headers.authorization, "Bearer k")
    if (!body) throw new Error("offline")
    return new Response(JSON.stringify(body), { status })
  })
  const server = (used, loaded) => ({ final_ceiling: 75 * GB, current_model_memory: used * GB, models: [{ id: "muse", loaded, estimated_size: 18 * GB }] })
  assert.equal(await ask(server(70, true)), true)
  assert.equal(await ask(server(30, false)), false)
  assert.equal(await ask({ models: [] }), false)
  assert.equal(await ask({}, 404), true)
  assert.equal(await ask({}, 500), false)
  assert.equal(await ask(null), false)
})

test("a watch tick leaves a sleeping folder asleep when checking requests and schedules", async () => {
  const key = Symbol.for("unbound.proactive.watch")
  delete globalThis[key]
  const start = Date.now()
  const sleeping = { id: "sleeping", title: "Elsewhere", location: { directory: "/b" }, time: { created: start - 2000, updated: start - 100, busy: start - 200, idle: start - 100 }, outcome: "succeeded" }
  let ticks = 0
  const forms = [], automations = []
  const stored = {}
  const ctx = {
    location: { directory: "/a" },
    session: {
      hook: async () => {},
      list: async () => { ticks += 1; return [sleeping] },
      get: async () => sleeping,
      context: async () => [],
      form: { list: async (input) => { forms.push(input.sessionID); return [] } },
    },
    permission: { list: async () => [] },
    experimental: {
      automation: { list: async (input) => { automations.push(input); return [] } },
      push: { send: async () => {} },
    },
    storage: { get: async (name) => stored[name], set: async (name, value) => { stored[name] = value } },
  }
  const limits = { ...LIMITS, quiet: 10, tool: 10, certain: 10, promised: 10, failed: 10, old: 600_000 }
  const watch = await startWatch(ctx, {
    active: async () => ({}),
    models: { ask: async () => "FINE", blockedFor: async () => null },
    coordinator: { getLookAhead: async () => null, getOpenUpdates: async () => ({ items: [] }), markLookAhead: async () => {} },
  }, limits, 20)
  try {
    for (let i = 0; i < 100 && !(automations.length && !globalThis[key]?.busy); i++) await new Promise((resolve) => setTimeout(resolve, 10))
    assert.ok(ticks > 0)
    assert.deepEqual(forms, [], "reading forms in another folder boots it")
    assert.deepEqual(automations.filter((input) => input?.sessionID || input?.directory !== "/a"), [], "reading sessions or schedules in another folder boots it")
  } finally {
    watch.stop()
    delete globalThis[key]
  }
})

test("a settled mid-turn question does not stop watching the rest of the turn, while idle chats stay skipped", async () => {
  const key = Symbol.for("unbound.proactive.watch")
  delete globalThis[key]
  const start = Date.now()
  const running = { id: "run", title: "Deploy", time: { busy: start, idle: start - 1000 } }
  const asked = { id: "asked", title: "Quotes", time: { busy: start - 1000, idle: start - 50, viewed: start - 1000 }, outcome: "succeeded" }
  const promised = { id: "promised", title: "Release", time: { busy: start - 1000, idle: start - 50, viewed: start }, outcome: "succeeded" }
  const sessions = [running, asked, promised]
  const messages = {
    run: [{ id: "u1", type: "user", text: "Deploy", time: { created: start } }, { id: "a1", type: "assistant", time: { created: start }, content: [{ type: "tool", name: "bash", state: { status: "running", input: { command: "deploy" } }, time: { created: start, ran: start } }] }],
    asked: [{ id: "u2", type: "user", text: "Book", time: { created: start - 100 } }, { id: "a2", type: "assistant", time: { created: start - 50, completed: start - 50 }, content: [{ type: "text", text: "Should I book it?" }] }],
    promised: [{ id: "u3", type: "user", text: "Ship", time: { created: start - 100 } }, { id: "a3", type: "assistant", time: { created: start - 50, completed: start - 50 }, content: [{ type: "text", text: "I'll check back in ten minutes." }] }],
  }
  let permissions = [{ id: "per_1", action: "bash", resources: ["npm publish"] }], forms = [], ticks = 0
  const stored = {}
  const reads = { run: 0, asked: 0, promised: 0 }, pushes = [], wakes = []
  const ctx = {
    session: {
      hook: async () => {},
      list: async () => { ticks += 1; return sessions },
      get: async ({ sessionID }) => sessions.find((s) => s.id === sessionID),
      context: async ({ sessionID }) => { reads[sessionID] += 1; return messages[sessionID] },
      form: { list: async ({ sessionID }) => sessionID === "run" ? forms : [] },
    },
    permission: { list: async ({ sessionID }) => sessionID === "run" ? permissions : [] },
    experimental: {
      automation: { list: async () => [] },
      push: { send: async (note) => { pushes.push(note) } },
    },
    storage: { get: async (name) => stored[name], set: async (name, value) => { stored[name] = value } },
  }
  const limits = { ...LIMITS, remind: { after: [60_000], gap: 0 }, unseen: 10, passed: 10, quiet: 10, tool: 10, certain: 10, promised: 10, failed: 10, old: 60_000 }
  const watch = await startWatch(ctx, {
    active: async () => ({}),
    models: { ask: async () => "PROBLEM", blockedFor: async () => null },
    coordinator: { getLookAhead: async () => null, getOpenUpdates: async () => ({ items: [] }), addUpdate: async (u) => { wakes.push(u.key); return { added: true } } },
  }, limits, 20)
  const nextTick = async () => {
    const target = ticks + 1
    while (ticks < target || globalThis[key]?.busy) await new Promise((resolve) => setTimeout(resolve, 5))
  }
  try {
    await nextTick()
    // The approval and the unread question share one reminder, which opens the one that waited longest.
    assert.deepEqual(pushes.map(({ id, title, body, sessionID }) => ({ id, title, body, sessionID })), [{ id: "unbound.proactive.open", title: "2 things still need you", body: "Quotes: Should I book it?\nDeploy: approval for bash: npm publish", sessionID: "asked" }])
    assert.equal(wakes.length, 1)

    // Neither is reminded again right away, and settled idle chats are not read again.
    await nextTick()
    assert.equal(pushes.length, 1)
    assert.equal(reads.asked, 1)
    assert.equal(reads.promised, 1)

    // Owner opens the unread question, answers the approval, and the same turn asks a form without changing busy/idle.
    asked.time.viewed = asked.time.idle
    permissions = []
    forms = [{ id: "frm_2", fields: [{ title: "Which region?" }] }]
    await nextTick()
    assert.deepEqual(pushes.slice(1).map(({ title, body, sessionID }) => ({ title, body, sessionID })), [{ title: "Deploy", body: "Still needs you: Which region?", sessionID: "run" }])

    // Owner answers the form, and the same turn later hangs silently.
    forms = []
    await nextTick()
    assert.equal(pushes.at(-1).id, `unbound.proactive.quiet:run:${start}`)
    assert.equal(reads.asked, 1)
    assert.equal(reads.promised, 1)
    assert.deepEqual(stored["unbound.proactive.open"].items, [])
  } finally {
    watch.stop()
    delete globalThis[key]
  }
})

test("changes or pause while the judge model is thinking drop stale wakeups and alerts", async () => {
  const key = Symbol.for("unbound.proactive.watch")
  const runCase = async (kind, mutateDuringJudge) => {
    delete globalThis[key]
    const start = Date.now()
    const root = { id: "root", title: "Main", time: { busy: start - 1000, idle: start - 50, viewed: start - 1000 }, outcome: "succeeded" }
    const worker = { id: "worker", parentID: "root", title: "Worker", time: { busy: start - 100, idle: start - 200 } }
    const sessions = kind === "quiet" ? [root, worker] : [root]
    const messages = {
      root: kind === "unseen"
        ? [{ id: "u1", type: "user", text: "Book", time: { created: start - 100 } }, { id: "a1", type: "assistant", time: { created: start - 50, completed: start - 50 }, content: [{ type: "text", text: "Should I book it?" }] }]
        : [{ id: "u1", type: "user", text: "Ship", time: { created: start - 100 } }, { id: "a1", type: "assistant", time: { created: start - 50, completed: start - 50 }, content: [{ type: "text", text: "I'll check back shortly." }] }],
      worker: [{ id: "u2", type: "user", text: "Build", time: { created: start - 100 } }, { id: "a2", type: "assistant", time: { created: start - 100 }, content: [] }],
    }
    const stored = {}
    let isActive = true, ticks = 0, judged = 0
    const pushes = [], wakes = []
    const ctx = {
      session: {
        hook: async () => {},
        list: async () => { ticks += 1; return sessions.map((s) => ({ ...s, time: { ...s.time } })) },
        get: async ({ sessionID }) => {
          const found = sessions.find((s) => s.id === sessionID)
          return found ? { ...found, time: { ...found.time } } : null
        },
        context: async ({ sessionID }) => messages[sessionID],
        form: { list: async () => [] },
      },
      permission: { list: async () => [] },
      experimental: {
        automation: { list: async () => [] },
        push: { send: async (note) => { pushes.push(note.id) } },
      },
      storage: { get: async (name) => stored[name], set: async (name, value) => { stored[name] = value } },
    }
    const limits = { ...LIMITS, unseen: 10, passed: 10, quiet: 10, tool: 10, certain: 60_000, promised: 10, failed: 10, old: 60_000 }
    const watch = await startWatch(ctx, {
      active: async () => isActive ? {} : null,
      models: {
        blockedFor: async () => null,
        ask: async () => {
          judged += 1
          mutateDuringJudge({ root, worker, pause: () => { isActive = false }, now: Date.now() })
          return "PROBLEM"
        },
      },
      coordinator: { getLookAhead: async () => null, getOpenUpdates: async () => ({ items: [] }), addUpdate: async (u) => { wakes.push(u.key); return { added: true } } },
    }, limits, 20)
    try {
      while (ticks < 1 || globalThis[key]?.busy) await new Promise((resolve) => setTimeout(resolve, 5))
      return { judged, pushes, wakes, done: Object.keys(stored["unbound.proactive.watch"]?.done ?? {}) }
    } finally {
      watch.stop()
      delete globalThis[key]
    }
  }

  // Paused while judge is running
  const paused = await runCase("unfinished", ({ pause }) => pause())
  assert.deepEqual(paused, { judged: 1, pushes: [], wakes: [], done: [] })

  // Hanging worker finishes while judge is running
  const finished = await runCase("quiet", ({ worker, now }) => { worker.time.idle = now })
  assert.deepEqual(finished, { judged: 1, pushes: [], wakes: [], done: [] })

  // Owner views an unread question while judge is running
  const viewed = await runCase("unseen", ({ root }) => { root.time.viewed = root.time.idle })
  assert.deepEqual(viewed, { judged: 1, pushes: [], wakes: [], done: [] })

  // Owner replies to an unfinished conversation while judge is running
  const replied = await runCase("unfinished", ({ root, now }) => { root.time.busy = now })
  assert.deepEqual(replied, { judged: 1, pushes: [], wakes: [], done: [] })
})

test("counts belong to the owner's day, not to UTC's", () => {
  assert.equal(dayOf(Date.parse("2026-12-25T01:30:00Z"), "America/New_York"), "2026-12-24")
  assert.equal(dayOf(Date.parse("2026-12-25T05:30:00Z"), "America/New_York"), "2026-12-25")
})

test("a question the owner missed comes sooner while they write elsewhere", () => {
  assert.equal(patienceFor(100, { shownAt: 50, wroteAt: 200 }, LIMITS), LIMITS.passed)
  assert.equal(patienceFor(100, { shownAt: 150, wroteAt: 200 }, LIMITS), LIMITS.unseen)
  assert.equal(patienceFor(100, { shownAt: 50, wroteAt: 0 }, LIMITS), LIMITS.unseen)
})

test("approval lookup does not substitute a different workspace in the same directory", async () => {
  const seen = { location: { directory: "/same/path", workspaceID: "right" } }
  const make = (workspaceID, answer) => ({
    location: { directory: "/same/path", workspaceID },
    session: { hook: async () => {}, get: async () => seen },
    permission: { list: async () => [{ id: answer }] },
  })
  const use = { active: async () => null }
  const wrong = await startWatch(make("wrong", "wrong-approval"), use, LIMITS, 60_000)
  const right = await startWatch(make("right", "right-approval"), use, LIMITS, 60_000)
  try {
    assert.deepEqual(await wrong.approvalsFor("worker"), [{ id: "right-approval" }])
    right.stop()
    await assert.rejects(() => wrong.approvalsFor("worker"), /location is not running/)
  } finally {
    wrong.stop()
    right.stop()
  }
})

test("a cached approval is retained but not announced while its native list is unavailable", async () => {
  const now = Date.now()
  const session = { id: "chat", title: "Chat", location: { directory: "/unknown", workspaceID: "same" },
    time: { busy: now - 24 * 3600_000 } }
  const items = [{ id: "per_open", permission: true, sessionID: "chat", rootID: "chat", chat: "Chat", what: "approval",
    since: now - 24 * 3600_000, first: 60_000, done: 0 }]
  const data = new Map([["unbound.proactive.open", { items, at: 0 }]])
  const context = {
    location: session.location,
    storage: { get: async (key) => data.get(key), set: async (key, value) => { data.set(key, value) } },
    session: { hook: async () => {}, list: async () => [session], context: async () => [], form: { list: async () => [] } },
    permission: { list: async () => { throw new Error("unavailable") } },
  }
  const watcher = await startWatch(context, { active: async () => null }, LIMITS, 60_000)
  try {
    assert.deepEqual(await watcher.open(new Date(now)), { ids: [], brief: null })
    assert.deepEqual(data.get("unbound.proactive.open").items, items)
  } finally { watcher.stop() }
})

test("Watch cannot infer a stalled model when the request list is unavailable", async () => {
  const key = Symbol.for("unbound.proactive.watch")
  delete globalThis[key]
  const now = Date.now(), start = now - 2_000
  const location = { directory: "/still-working", workspaceID: "project" }
  const working = { id: "busy", title: "Building", location, time: { busy: start } }
  const other = { id: "other", title: "Trip", location, time: { busy: start } }
  const reads = new Map(), sent = []
  const data = new Map()
  const ctx = {
    location,
    session: { hook: async () => {}, list: async () => [working, other],
      get: async ({ sessionID }) => sessionID === "busy" ? working : other,
      context: async ({ sessionID }) => { reads.set(sessionID, true); return [] },
      form: { list: async ({ sessionID }) => sessionID === "other" ? [{ id: "frm_live", fields: [{ title: "Which city?" }] }] : [] },
    },
    permission: { list: async () => { throw new Error("approval list unavailable") } },
    experimental: { automation: { list: async () => [] }, push: { send: async (note) => { sent.push(note) } } },
    storage: { get: async (k) => data.get(k), set: async (k, v) => { data.set(k, v) } },
  }
  const watch = await startWatch(ctx, {
    active: async () => ({ timeZone: "UTC" }),
    models: { blockedFor: async () => null, ask: async () => "PROBLEM" },
    coordinator: { getOpenUpdates: async () => ({ items: [] }), addUpdate: async () => ({ added: true }) },
  }, { ...LIMITS, unseen: 0, quiet: 0, certain: 0, failed: 0 }, 20)
  try {
    await new Promise((resolve) => setTimeout(resolve, 70))
    assert.equal(reads.has("busy"), false, "an unknown native request state must not be passed to the stall detector")
    assert.deepEqual(sent.map(({ id, body }) => [id, body]), [["unbound.proactive.open", "Still needs you: Which city?"]])
  } finally {
    watch.stop()
    delete globalThis[key]
  }
})

test("a hidden reply preserves an open question independently of unavailable approvals", async () => {
  const now = Date.now(), since = now - 4 * 3600_000, recent = now - 10_000
  const location = { directory: "/hidden-and-unavailable", workspaceID: "fixture" }
  const session = { id: "trip", title: "Trip", location, time: { busy: recent - 500, idle: recent } }
  const question = { id: `ask:trip:${since}`, asked: true, sessionID: "trip", rootID: "trip", chat: "Trip",
    since, first: 3_600_000, what: "Should I book the train?", done: 0 }
  const approval = { id: "per_unverified", permission: true, sessionID: "trip", rootID: "trip", chat: "Trip",
    since, first: 3_600_000, what: "approval for shell", done: 0 }
  const messages = [
    { type: "assistant", content: [{ type: "text", text: question.what }], time: { created: since - 100 } },
    { type: "idle", time: { created: since } },
    { type: "synthetic", time: { created: recent - 500 } },
    { type: "assistant", content: [{ type: "text", text: "<quiet>One piece is in.</quiet>" }], time: { created: recent - 100 } },
    { type: "idle", time: { created: recent } },
  ]
  const data = new Map([["unbound.proactive.open", { items: [question, approval], at: 0 }]])
  const ctx = {
    location,
    storage: { get: async (k) => data.get(k), set: async (k, value) => { data.set(k, value) } },
    session: { hook: async () => {}, list: async () => [session], context: async () => messages, form: { list: async () => [] } },
    permission: { list: async () => { throw new Error("approval list unavailable") } },
  }
  const watch = await startWatch(ctx, { active: async () => null }, LIMITS, 60_000)
  try {
    const open = await watch.open(now)
    assert.deepEqual(open.ids, [question.id])
    assert.deepEqual(open.brief.new.map(({ waitsFor }) => waitsFor), [question.what])
    assert.equal(data.get("unbound.proactive.open").items.some(({ id }) => id === approval.id), true)

    messages.push({ type: "user", text: "Yes", time: { created: now } })
    session.time.busy = now
    assert.deepEqual(await watch.open(now), { ids: [], brief: null })
    assert.deepEqual(data.get("unbound.proactive.open").items.map(({ id }) => id), [approval.id])
  } finally { watch.stop() }
})

test("what a look ahead finds wakes its idle conversation once", async () => {
  const key = Symbol.for("unbound.proactive.watch")
  const limits = { ...LIMITS, wakesPerTask: 1 }
  const run = async ({ session = {}, messages = [], forms = [], blocked = null, active = {}, markFails = false,
    approvalsUnavailable = false, found = ["a", "b"] } = {}) => {
    delete globalThis[key]
    const start = Date.now(), chat = { id: "shed", title: "Shed", time: { busy: start - 100, idle: start - 50, viewed: start }, ...session }
    const stored = {}, sent = [], marked = []
    let open = found.map((one) => ({ sessionID: "shed", directory: "/garden", keys: [one], text: `note ${one}` })), ticks = 0
    const watch = await startWatch({
      session: { hook: async () => {}, list: async () => { ticks += 1; return [] }, get: async () => chat, context: async () => messages, form: { list: async () => forms }, synthetic: async (note) => { sent.push(note) } },
      permission: { list: async () => { if (approvalsUnavailable) throw new Error("unavailable"); return [] } },
      experimental: { automation: { list: async () => [] }, push: { send: async () => {} } },
      storage: { get: async (name) => stored[name], set: async (name, value) => { stored[name] = value } },
    }, {
      active: async () => active, models: { ask: async () => "FINE", blockedFor: async () => blocked },
      coordinator: { getLookAhead: async () => ({ items: open }), markLookAhead: async (input) => { marked.push(input); if (markFails) throw new Error("gone"); open = open.filter((item) => item.keys[0] !== input.keys[0]) } },
    }, limits, 10)
    while (ticks < 4 || globalThis[key].busy) { await new Promise((resolve) => setTimeout(resolve, 5)); if (!active && Date.now() - start > 100) break }
    watch.stop()
    return { sent, marked }
  }
  const { sent, marked } = await run()
  assert.deepEqual(sent, [{ sessionID: "shed", text: "note a", metadata: { source: "unbound-look-ahead" } }], "word for word, and no more wakes than allowed")
  assert.deepEqual(marked, [{ directory: "/garden", keys: ["a"] }])
  assert.equal((await run({ markFails: true, found: ["a"] })).sent.length, 1, "a mark that fails doesn't repeat it")
  assert.deepEqual(await run({ approvalsUnavailable: true }), { sent: [], marked: [] })
  for (const [name, options] of Object.entries({ busy: { session: { time: { busy: 2, idle: 1 } } }, archived: { session: { time: { archived: 1 } } }, "an open question": { forms: [{ id: "frm_1" }] }, "an unread question in a reply": { session: { time: { busy: 1, idle: 2, viewed: 1 } }, messages: [{ type: "assistant", time: { completed: 2 }, content: [{ type: "text", text: "Should I order it?" }] }] }, "paid use": { blocked: "money" }, "quiet hours": { active: null } }))
    assert.deepEqual(await run(options), { sent: [], marked: [] }, name)
})

test("the brief takes the ledger's waiting lines, one for each decision, until the owner writes there", async () => {
  const now = Date.now(), HOUR = 3_600_000
  const line = (id, more) => ({ id, sessionID: "garden", state: "waiting", text: `Decide ${id}`, messageID: "m1", at: now - 7 * HOUR, ...more })
  const asked = { id: "ask:garden:1", asked: true, messageID: "m1", sessionID: "garden", rootID: "garden", chat: "Garden", since: now - 7 * HOUR, what: "Which ones?", first: 0, done: 0 }
  const open = async ({ lines, answered = false, card, metadata, items = [asked], getOpenRequests = async () => ({ items: lines }) }) => {
    delete globalThis[Symbol.for("unbound.proactive.watch")]
    const chat = { id: "garden", title: "Garden", metadata, time: { busy: answered ? now : now - 7 * HOUR - 9, idle: now - 7 * HOUR, updated: now, viewed: 0 } }
    const stored = { "unbound.proactive.open": { items, at: 0 } }
    const watch = await startWatch({
      session: { hook: async () => {}, list: async () => [chat], get: async () => chat, form: { list: async () => card ? [card] : [] },
        context: async () => [{ id: "m1", type: "assistant", time: { created: now - 7 * HOUR - 5 }, content: [{ type: "text", text: "Which ones?" }] }, ...(answered ? [{ id: "u2", type: "user", text: "The first", time: { created: now - HOUR } }] : [])] },
      permission: { list: async () => [] }, storage: { get: async (name) => stored[name], set: async (name, value) => { stored[name] = value } },
      experimental: { automation: { list: async () => [] }, push: { send: async () => {} } },
    }, { active: async () => null, models: {}, coordinator: { getOpenRequests } }, LIMITS, 3_600_000)
    try { return (await watch.open(now)).brief } finally { watch.stop() }
  }
  const names = (brief) => brief?.new.map(({ key, waitsFor }) => [key, waitsFor]) ?? null
  const lines = [line("R1"), line("L2:3"), line("R4", { state: "open" })]
  assert.deepEqual(names(await open({ lines })), [["open:request:R1", "Decide R1"], ["open:request:L2:3", "Decide L2:3"]], "and not the same question again")
  assert.deepEqual(names(await open({ lines: [line("R1", { messageID: "m0" })] })).length, 2, "another reply's question stays")
  assert.equal(names(await open({ lines, answered: true })), null)
  assert.deepEqual(names(await open({ lines: [line("R1", { requestID: "frm_1", messageID: undefined })], items: [], card: { id: "frm_1", title: "Which wood?" } })), [["open:frm_1", "Which wood?"]], "a card counts once")
  assert.equal(names(await open({ lines, metadata: { "unbound.test": true }, items: [] })), null)
  const kept = [{ ...asked, id: "request:R1", asked: undefined }]
  assert.equal(names(await open({ items: kept, getOpenRequests: async () => { throw new Error("away") } })), null, "without an answer nothing is claimed")
  assert.deepEqual(names(await open({ lines: [] })), [["open:ask:garden:1", "Which ones?"]], "without a ledger the watch goes on as before")
})

test("a question the ledger already has is neither judged nor told a second time", async () => {
  const now = Date.now(), HOUR = 3_600_000
  const run = async (lines) => {
    delete globalThis[Symbol.for("unbound.proactive.watch")]
    const chat = { id: "garden", title: "Garden", time: { busy: now - 7 * HOUR - 9, idle: now - 7 * HOUR, updated: now, viewed: 0 } }
    const stored = {}, pushed = []
    let judged = 0, ticks = 0
    const watch = await startWatch({
      session: { hook: async () => {}, list: async () => { ticks += 1; return [chat] }, get: async () => chat, form: { list: async () => [] },
        context: async () => [{ id: "u1", type: "user", text: "Plan it", time: { created: now - 8 * HOUR } }, { id: "m1", type: "assistant", time: { created: now - 7 * HOUR - 5 }, content: [{ type: "text", text: "Which wood?" }] }] },
      permission: { list: async () => [] }, storage: { get: async (name) => stored[name], set: async (name, value) => { stored[name] = value } },
      experimental: { automation: { list: async () => [] }, push: { send: async (note) => { pushed.push(note) } } },
    }, { active: async () => ({}), models: { ask: async () => { judged += 1; return "PROBLEM" }, blockedFor: async () => null }, coordinator: { getOpenRequests: async () => ({ items: lines }), getOpenUpdates: async () => ({ items: [] }) } }, LIMITS, 10)
    while (ticks < 3 || globalThis[Symbol.for("unbound.proactive.watch")].busy) await new Promise((resolve) => setTimeout(resolve, 5))
    watch.stop()
    return { judged, bodies: pushed.map(({ body }) => body) }
  }
  assert.deepEqual(await run([{ id: "R1", sessionID: "garden", state: "waiting", text: "Pick the wood", messageID: "m1", at: now - 7 * HOUR }]), { judged: 0, bodies: ["Still needs you: Pick the wood"] })
  assert.deepEqual(await run([]), { judged: 1, bodies: ["Still needs you: Which wood?"] })
})

test("the watch checks approvals but skips transcripts that cannot be overdue", async () => {
  const key = Symbol.for("unbound.proactive.watch")
  delete globalThis[key]
  const now = Date.now(), reads = [], approvals = []
  const busy = { id: "fresh", time: { busy: now } }
  const finished = { id: "child", parentID: "fresh", time: { idle: now, busy: now - 500 } }
  let complete
  const done = new Promise(resolve => { complete = resolve })
  const watch = await startWatch({
    session: {
      hook: async () => {}, list: async () => [busy, finished],
      context: async ({ sessionID }) => { reads.push(sessionID); return [] },
      form: { list: async () => [] },
    },
    permission: { list: async ({ sessionID }) => { approvals.push(sessionID); return [] } },
    experimental: { automation: { list: async () => { complete(); return [] } } },
    storage: { get: async () => undefined, set: async () => {} },
  }, { active: async () => ({}), models: {}, coordinator: {} }, LIMITS, 20)
  let timeout
  try {
    await Promise.race([done, new Promise((_, reject) => { timeout = setTimeout(() => reject(Error("watch did not run")), 1000) })])
    assert.deepEqual(approvals, ["fresh", "child"])
    assert.deepEqual(reads, [])
  } finally { clearTimeout(timeout); watch.stop() }
})

test("a reply between listing and the ledger check clears the reminder before the event arrives", async (t) => {
  const now = Date.now(), idle = now - 600_000
  const location = { directory: "/test/ledger" }
  const chat = { id: "recent", title: "Plans", location, time: { busy: idle - 2, idle, updated: idle - 1, created: 1 } }
  const messages = [{ type: "idle", time: { created: idle } }]
  const ctx = {
    location, event: { subscribe: ({ signal }) => (async function* () {
      await new Promise((resolve) => signal.addEventListener("abort", resolve, { once: true }))
    })() },
    session: { hook: async () => {}, list: async () => [chat], get: async () => chat,
      context: async () => messages, form: { list: async () => [] } },
    permission: { list: async () => [] },
    storage: { get: async () => undefined, set: async () => {} },
  }
  t.after(trackFacts(ctx))
  await readFacts(ctx, chat, summarize)
  const coordinator = { getOpenRequests: async () => {
    messages.push({ type: "user", text: "Proceed", time: { created: now - 1 } })
    return { items: [{ state: "waiting", id: "request", sessionID: chat.id, text: "Proceed?", at: idle }] }
  } }
  const watch = await startWatch(ctx, { active: async () => null, coordinator }, LIMITS, 60_000)
  t.after(watch.stop)
  assert.deepEqual((await watch.open(now)).ids, [])
})

test("automatic quiet receipts do not postpone a worker question", async () => {
  const minute = 60_000
  const idle = NOW - 3 * minute, previous = idle - 5 * minute
  const root = { id: "main", time: { viewed: idle } }
  const child = { id: "child", parentID: root.id }
  const ctx = { rpc: () => ({ ownerViews: async ({ sessions }) => sessions[0].viewed === idle ? { main: previous } : {} }) }
  const visits = await readOwnerViews(ctx, [root, child])
  const owner = { shownAt: shownByOwner(child, root, visits), wroteAt: NOW }
  assert.equal(owner.shownAt, previous)
  for (const since of [idle - minute, idle + minute]) assert.equal(patienceFor(since, owner, LIMITS), 20 * minute)

  // A newer native view, or an actual view of the worker, still counts.
  root.time.viewed = NOW
  assert.equal(shownByOwner(child, root, await readOwnerViews(ctx, [root, child])), NOW)
  root.time.viewed = idle
  child.time = { viewed: NOW }
  assert.equal(shownByOwner(child, root, visits), NOW)
})


test("revalidation does not clear a question when only a quiet receipt arrived", async () => {
  const idle = NOW, since = idle - 60_000
  const before = { id: "main", time: { busy: idle - 10, idle, viewed: since - 1 } }
  const latest = { ...before, time: { ...before.time, viewed: idle } }
  const unseen = { type: "unseen", since }
  assert.equal(stillCurrent(unseen, latest, before, new Map([["main", since - 1]])), true)
  assert.equal(stillCurrent(unseen, latest, before, new Map()), false)
  const failed = await readOwnerViews({ rpc: () => ({ ownerViews: async () => { throw new Error("loading") } }) }, [latest])
  assert.equal(stillCurrent(unseen, latest, before, failed), true)
})

test("a transcript outage cannot turn an answered question into a reminder", async (t) => {
  delete globalThis[Symbol.for("unbound.proactive.watch")]
  const now = Date.now(), since = now - 7 * 3600_000
  const chat = { id: "garden", title: "Garden", time: { busy: now - 40, idle: now - 10 } }
  const line = { id: "R1", state: "waiting", sessionID: chat.id, text: "Choose?", messageID: "m1", at: since }
  let history, card = false
  const data = new Map()
  const watch = await startWatch({
    session: { hook: async () => {}, list: async () => [chat], get: async () => chat,
      form: { list: async () => card ? [{ id: "form", title: "Other?" }] : [] },
      context: async () => { if (!history) throw new Error("unavailable"); return history } },
    permission: { list: async () => [] },
    storage: { get: async key => data.get(key), set: async (key, value) => data.set(key, value) },
  }, { active: async () => null, coordinator: { getOpenRequests: async () => ({ items: [line] }) } }, LIMITS, 60_000)
  t.after(watch.stop)
  assert.deepEqual((await watch.open(now)).ids, [])
  history = [{ id: "m1", type: "assistant", time: { created: since } }]
  assert.deepEqual((await watch.open(now)).ids, ["request:R1"])
  const saved = data.get("unbound.proactive.open").items[0]
  history = null
  card = true
  assert.deepEqual((await watch.open(now)).ids, ["form"])
  assert.deepEqual(data.get("unbound.proactive.open").items.find(item => item.id === saved.id), saved)
  card = false
  history = [{ type: "user", text: "First", time: { created: now - 30 } }]
  assert.deepEqual((await watch.open(now)).ids, [])
  assert.deepEqual(data.get("unbound.proactive.open").items, [])
})

test("a cached question keeps its reminder count but is not announced when a later turn cannot be read", async (t) => {
  delete globalThis[Symbol.for("unbound.proactive.watch")]
  const now = Date.now(), since = now - 7 * 3600_000
  const chat = { id: "garden", title: "Garden", time: { busy: now - 40, idle: now - 10 } }
  const question = { id: "ask:garden:1", sessionID: chat.id, rootID: chat.id, asked: true, chat: "Garden", what: "Which?", since, done: 1, first: 0 }
  const data = new Map([["unbound.proactive.open", { items: [question], at: 0 }]])
  let history
  const watch = await startWatch({
    session: { hook: async () => {}, list: async () => [chat], get: async () => chat,
      form: { list: async () => [] }, context: async () => { if (!history) throw new Error("busy"); return history } },
    permission: { list: async () => [] },
    storage: { get: async key => data.get(key), set: async (key, value) => data.set(key, value) },
  }, { active: async () => null, coordinator: {} }, LIMITS, 60_000)
  t.after(watch.stop)
  assert.deepEqual((await watch.open(now)).ids, [])
  assert.equal(data.get("unbound.proactive.open").items[0].done, 1)
  history = [{ type: "user", text: "First", time: { created: now - 20 } }]
  assert.deepEqual((await watch.open(now)).ids, [])
  assert.deepEqual(data.get("unbound.proactive.open").items, [])
})

test("a watch tick keeps remembered failed schedules in folders it did not read", async () => {
  const key = Symbol.for("unbound.proactive.watch")
  delete globalThis[key]
  const start = Date.now()
  const ledger = { done: {}, wakes: [], counts: {}, failing: {
    aut_sleeping: { since: start - 120_000, last: start - 120_000, times: 1, directory: "/b" },
  } }
  const stored = { "unbound.proactive.watch": ledger }
  const automations = []
  let ticks = 0
  const ctx = {
    location: { directory: "/a" },
    session: {
      hook: async () => {},
      list: async () => { ticks += 1; return [] },
      get: async () => null,
      context: async () => [],
      form: { list: async () => [] },
    },
    permission: { list: async () => [] },
    experimental: {
      automation: { list: async (input) => { automations.push(input); return [] } },
      push: { send: async () => {} },
    },
    storage: { get: async (name) => stored[name], set: async (name, value) => { stored[name] = value } },
  }
  const watch = await startWatch(ctx, {
    active: async () => ({}),
    models: { ask: async () => "FINE", blockedFor: async () => null },
    coordinator: { getLookAhead: async () => null, getOpenUpdates: async () => ({ items: [] }), markLookAhead: async () => {} },
  }, { ...LIMITS, old: 600_000 }, 20)
  try {
    for (let i = 0; i < 100 && !(automations.length && !globalThis[key]?.busy); i++) await new Promise((resolve) => setTimeout(resolve, 10))
    assert.ok(ticks > 0)
    assert.ok(automations.every((input) => input?.directory === "/a" && !input?.sessionID), "only loaded folder A was read")
    assert.deepEqual(stored["unbound.proactive.watch"].failing.aut_sleeping,
      { since: start - 120_000, last: start - 120_000, times: 1, directory: "/b" }, "sleeping folder B kept its failure memory")
  } finally {
    watch.stop()
    delete globalThis[key]
  }
})


test("a legacy failed schedule without a folder leaves when seen succeeding or after a day, and adopts its folder when failing", async () => {
  const key = Symbol.for("unbound.proactive.watch")
  const runTick = async (row, failing, nowStart = Date.now()) => {
    delete globalThis[key]
    const stored = { "unbound.proactive.watch": { done: {}, wakes: [], counts: {}, failing } }
    const automations = []
    let ticks = 0
    const ctx = {
      location: { directory: "/a" },
      session: {
        hook: async () => {},
        list: async () => { ticks += 1; return [] },
        get: async () => null,
        context: async () => [],
        form: { list: async () => [] },
      },
      permission: { list: async () => [] },
      experimental: {
        automation: { list: async (input) => { automations.push(input); return row ? [row] : [] } },
        push: { send: async () => {} },
      },
      storage: { get: async (name) => stored[name], set: async (name, value) => { stored[name] = value } },
    }
    const watch = await startWatch(ctx, {
      active: async () => ({}),
      models: { ask: async () => "FINE", blockedFor: async () => null },
      coordinator: { getLookAhead: async () => null, getOpenUpdates: async () => ({ items: [] }), markLookAhead: async () => {} },
    }, { ...LIMITS, old: 600_000, schedule: 1, scheduleOnce: 1 }, 20)
    try {
      for (let i = 0; i < 100 && !(automations.length && !globalThis[key]?.busy); i++) await new Promise((resolve) => setTimeout(resolve, 10))
      assert.ok(ticks > 0)
      return stored["unbound.proactive.watch"].failing
    } finally {
      watch.stop()
      delete globalThis[key]
    }
  }
  const now = Date.now()
  const legacy = { since: now - 2 * 60_000, last: now - 2 * 60_000, times: 1 }
  // Seen succeeding in a read folder: goes at once.
  let out = await runTick({ id: "aut_legacy", status: "active", lastOutcome: "succeeded", directory: "/a", time: { updated: now - 60_000 } }, { aut_legacy: legacy })
  assert.equal(out.aut_legacy, undefined, "seen succeeding removes a folderless failure")
  // Never seen: kept briefly, then dropped silently after a day.
  out = await runTick(null, { aut_legacy: { ...legacy, since: now - 2 * 60_000 } }, now)
  assert.ok(out.aut_legacy, "a recent folderless record is kept until its folder can be read")
  out = await runTick(null, { aut_legacy: { ...legacy, since: now - 25 * 60 * 60_000, last: now - 25 * 60 * 60_000 } }, now)
  assert.equal(out.aut_legacy, undefined, "an unseen folderless record drops after a day")
  // Seen failing again with a newer failure time: adopts the row folder and starts a fresh failure, not suppressing it.
  const newer = now - 10_000
  out = await runTick({ id: "aut_legacy", status: "active", lastOutcome: "failed", directory: "/a", time: { updated: newer } }, { aut_legacy: legacy })
  assert.deepEqual(out.aut_legacy, { since: newer, last: newer, times: 1, directory: "/a" })
  // Same failure timestamp still being seen adopts the folder and keeps its history.
  out = await runTick({ id: "aut_legacy", status: "active", lastOutcome: "failed", directory: "/a", time: { updated: legacy.last } }, { aut_legacy: legacy })
  assert.deepEqual(out.aut_legacy, { ...legacy, directory: "/a" })
})
