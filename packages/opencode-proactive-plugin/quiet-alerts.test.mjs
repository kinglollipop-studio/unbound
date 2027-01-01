import assert from "node:assert/strict"
import test from "node:test"
import { DEFAULTS, isQuiet, quietEndsAt, mergeSettings } from "./background.mjs"
import * as policy from "./quiet-alerts.mjs"
import { reminder, REMIND } from "./open.mjs"

const date = (text) => new Date(text)
const overnight = { ...DEFAULTS, quietOn: true, timeZone: "America/New_York" }
const night = date("2026-12-26T04:30:00Z")
const morning = date("2026-12-26T13:00:00Z")
const notification = (type, id = type, overrides) => ({
  type, id, sessionID: "chat", attention: type !== "turn",
  time: +night, data: { replySessionID: "worker" },
  title: "Do not store a title", body: "Do not store a body", skip: false, ...overrides,
})

function world() {
  const store = new Map(), sent = []
  let settings = overnight, fail = false, failNext, serverStarted = 0, wakeReady = true
  let beforeSend = async () => {}
  function read(part, value) {
    if (failNext === part) { failNext = undefined; throw new Error("transient " + part) }
    return value
  }
  const session = { id: "chat", time: {} }
  const pending = { form: [{ id: "form" }], permission: [{ id: "permission" }] }
  const messages = []
  let chain = Promise.resolve()
  const lock = (work) => {
    const next = chain.then(work)
    chain = next.catch(() => {})
    return next
  }
  const ctx = {
    storage: { get: async (key) => read("ledger", structuredClone(store.get(key))), set: async (key, value) => { store.set(key, structuredClone(value)) } },
    session: {
      get: async ({ sessionID }) => sessionID === "chat" ? session : { id: "worker", time: {} },
      context: async () => messages,
      form: { list: async () => pending.form },
    },
    experimental: { push: { send: async (event) => {
      if (await beforeSend(event) === false) return
      if (fail) throw new Error("delivery unavailable")
      sent.push(event)
    } } },
  }
  const options = { readSettings: async () => read("settings", settings), isQuiet, quietEndsAt, lock, canHold: async () => wakeReady, approvals: async () => {
      if (pending.permission instanceof Error) throw pending.permission
      return pending.permission
    } }
  return {
    store, sent, session, pending, messages, open: (clock = fakeClock(night)) => policy.quietAlerts(ctx, { ...options, clock, serverStarted }),
    restart: (at) => { serverStarted = +at; pending.form = [] },
    wakeReady: (value) => { wakeReady = value },
    change: (patch) => { settings = { ...settings, ...patch } },
    fail: (value) => { fail = value },
    failReadOnce: (part) => { failNext = part },
    beforeSend: (callback) => { beforeSend = callback },
  }
}

test("quiet hours use the owner's clock, with an inclusive start and exclusive end", () => {
  assert.equal(isQuiet(overnight, date("2026-12-26T03:59:59Z")), false)
  assert.equal(isQuiet(overnight, date("2026-12-26T04:00:00Z")), true)
  assert.equal(isQuiet(overnight, date("2026-12-26T12:59:59Z")), true)
  assert.equal(isQuiet(overnight, morning), false)
  assert.equal(isQuiet({ ...overnight, timeZone: "Asia/Tokyo" }, night), false)
  assert.equal(isQuiet({ ...overnight, quietEnd: overnight.quietStart }, night), false)
  const daytime = { ...overnight, quietStart: "12:00", quietEnd: "13:00", timeZone: "UTC" }
  assert.equal(isQuiet(daytime, morning), false)
  assert.equal(isQuiet(daytime, date("2026-12-26T12:30:00Z")), true)
})

test("the same local end applies after a spring jump and either repeated fall hour", () => {
  const early = { ...overnight, quietEnd: "02:30" }
  assert.equal(isQuiet(early, date("2026-03-08T06:59:59Z")), true)
  assert.equal(isQuiet(early, date("2026-03-08T07:00:00Z")), false)
  assert.equal(isQuiet(early, date("2026-11-01T05:15:00Z")), true)
  assert.equal(isQuiet(early, date("2026-11-01T06:15:00Z")), true)
  assert.equal(isQuiet(early, date("2026-11-01T07:30:00Z")), false)
})

test("the existing settings validate separate opt-ins, with neither enabled by default", () => {
  assert.equal(DEFAULTS.quietAllowQuestions, false)
  assert.equal(DEFAULTS.quietAllowApprovals, false)
  const settings = mergeSettings(DEFAULTS, { quietAllowQuestions: true })
  assert.equal(settings.quietAllowQuestions, true)
  assert.equal(settings.quietAllowApprovals, false)
  assert.throws(() => mergeSettings(DEFAULTS, { quietAllowApprovals: "true" }), /invalid_setting:quietAllowApprovals/)
})

test("recording any quiet alert returns at once and does not store notification content", async () => {
  const w = world(), gate = w.open()
  for (const type of ["turn", "form", "permission", "plugin"]) {
    const event = notification(type)
    await gate.hold(event, night)
    assert.equal(event.skip, true, type)
  }
  assert.equal(w.sent.length, 0)
  const saved = JSON.stringify([...w.store.values()])
  assert.ok(!saved.includes("Do not store"))
  assert.ok(!saved.includes("fields"))
  assert.ok(saved.includes("worker"))
})

test("questions and approvals can be allowed independently; attention does not bypass quiet", async () => {
  for (const [field, allowed] of [["quietAllowQuestions", "form"], ["quietAllowApprovals", "permission"]]) {
    const w = world(), gate = w.open()
    w.change({ [field]: true })
    for (const type of ["turn", "form", "permission", "plugin"]) {
      const event = notification(type, type, { attention: true })
      await gate.hold(event, night)
      assert.equal(event.skip, type !== allowed, type)
    }
  }
})

test("a new plugin instance sends one catch-up per conversation and alert level", async () => {
  const w = world(), gate = w.open()
  for (const type of ["turn", "form", "permission", "plugin"]) await gate.hold(notification(type), night)
  await gate.hold(notification("plugin"), night) // retried producer
  await w.open().flush(date("2026-12-26T12:59:59Z"))
  assert.deepEqual(w.sent, [])
  await Promise.all([w.open().flush(morning), w.open().flush(morning)])
  assert.equal(w.sent.length, 3)
  assert.deepEqual(w.sent.map((item) => item.attention).sort(), [false, true, true])
  assert.ok(w.sent.every((item) => item.sessionID === "chat" && !("data" in item)))
  assert.match(w.sent.find((item) => item.attention && item.id.includes(":chat:")).body, /1 question.*1 approval/)
  assert.match(w.sent.find((item) => item.id.includes(":plugin:")).title, /received/)
  await w.open().flush(morning)
  assert.equal(w.sent.length, 3)
})

test("answered or cancelled native requests and obsolete replies are not described again", async () => {
  const w = world(), gate = w.open()
  for (const type of ["turn", "form", "permission"]) await gate.hold(notification(type), night)
  w.pending.form = []
  w.pending.permission = []
  w.session.time.viewed = +night + 60_000
  await gate.flush(morning)
  assert.deepEqual(w.sent, [])
})

test("a durable wake can deliver a held reply after its original folder timer was disposed", async () => {
  const w = world(), clock = fakeClock(night), gate = w.open(clock)
  await gate.start()
  try {
    await gate.hold(notification("turn"), night)
    await gate.rearm()
    assert.deepEqual(clock.pending(), [+morning])
    gate.stop()
    assert.deepEqual(clock.pending(), [])
    clock.move(morning)
    assert.deepEqual(w.sent, [])
    await w.open(clock).flush()
    assert.deepEqual(w.sent.map(({ body }) => body), ["1 reply"])
  } finally { gate.stop() }
})

test("an unanswered question gone after restart is described without replaying it", async () => {
  const w = world(), gate = w.open()
  const source = { type: "tool", messageID: "message", id: "call" }
  await gate.hold(notification("form", "form", { data: { replySessionID: "chat", source } }), night)
  w.messages.push({ id: "message", type: "assistant", content: [{ id: "call", type: "tool", name: "question", state: { status: "running" } }] })
  w.session.time.busy = +night - 1000
  w.restart(new Date(+night + 60_000))
  await w.open().flush(morning)
  assert.deepEqual(w.sent.map(({ body }) => body), ["1 question interrupted by a restart"])
  assert.equal("data" in w.sent[0], false)
})

test("stock shutdown-aborted question tools are distinguished from deliberate dismissals", async () => {
  for (const [message, expected] of [
    ["Interaction cancelled because the location shut down", ["1 question interrupted by a restart"]],
    ["The user dismissed this question", []],
    ["Another aborted tool", []],
  ]) {
    const w = world(), gate = w.open()
    const source = { type: "tool", messageID: "message", id: "call" }
    await gate.hold(notification("form", "form", { data: { replySessionID: "chat", source } }), night)
    w.messages.push({ id: "message", type: "assistant", content: [{ id: "call", type: "tool", name: "question",
      state: { status: "error", error: { type: "aborted", message } } }] })
    w.restart(new Date(+night + 60_000))
    await w.open().flush(morning)
    assert.deepEqual(w.sent.map(({ body }) => body), expected, message)
  }
})

test("a historical interruption cannot cover the same actionable question during or after submission", async () => {
  for (const arrival of ["during submit", "after commit"]) {
    const w = world()
    const source = { type: "tool", messageID: "message", id: "call" }
    const data = { replySessionID: "chat", source }
    await w.open().hold(notification("form", "old", { data }), night)
    w.messages.push({ id: "message", content: [{ id: "call", type: "tool", state: { status: "running" } }] })
    w.restart(new Date(+night + 60_000))
    const gate = w.open()
    const restored = notification("form", "actionable", { time: +morning - 1, data })
    const deliver = async () => {
      w.pending.form = [{ id: "actionable", metadata: { tool: source } }]
      await gate.hold(restored, morning)
    }
    if (arrival === "during submit") w.beforeSend(deliver)
    await gate.flush(morning)
    if (arrival === "after commit") await deliver()
    assert.equal(restored.skip, false, arrival)
    assert.deepEqual(await gate.coveredRequests(morning), [], arrival)
    await gate.flush(morning)
    assert.deepEqual(w.sent.map(({ body }) => body), ["1 question interrupted by a restart"], arrival)
  }
})

test("a live bypass retires its held request before either Watch or the deadline can announce it", async () => {
  for (const reason of ["exception", "unavailable wake"]) {
    const w = world(), clock = fakeClock(night), gate = w.open(clock)
    const source = { type: "tool", messageID: "message", id: "call" }
    const data = { replySessionID: "chat", source }
    await gate.start()
    try {
      await gate.hold(notification("form", "old", { data }), night)
      await gate.rearm()
      assert.deepEqual(clock.pending(), [+morning])
      if (reason === "exception") w.change({ quietAllowQuestions: true })
      else w.wakeReady(false)
      const restored = notification("form", "new", { time: +night + 1, data })
      w.pending.form = [{ id: "new", metadata: { tool: source } }]
      await gate.hold(restored, night)
      assert.equal(restored.skip, false, reason)
      assert.deepEqual(await gate.coveredRequests(night), ["new"], reason)
      assert.deepEqual(await gate.coveredRequests(new Date(+night + 3 * 3600_000)), [], reason)
      clock.move(morning)
      await clock.wake()
      assert.deepEqual(w.sent, [], reason)
    } finally { gate.stop() }
  }
})

test("a live bypass withdraws only its request from an in-flight catch-up", async () => {
  const w = world(), gate = w.open()
  const source = { type: "tool", messageID: "message", id: "call" }
  const data = { replySessionID: "chat", source }
  await gate.hold(notification("form", "old", { data }), night)
  await gate.hold(notification("form", "other", { data: { replySessionID: "chat" } }), night)
  w.pending.form = [{ id: "old", metadata: { tool: source } }, { id: "other" }]
  const restored = notification("form", "new", { time: +morning, data })
  w.beforeSend(async (summary) => {
    w.wakeReady(false)
    w.pending.form = [{ id: "new", metadata: { tool: source } }, { id: "other" }]
    await gate.hold(restored, morning)
    const hook = { ...summary, type: "plugin", skip: false }
    await gate.hold(hook, morning)
    summary.body = hook.body
    return !hook.skip
  })
  await gate.flush(morning)
  assert.equal(restored.skip, false)
  assert.deepEqual(w.sent.map(({ body }) => body), ["1 question"])
  const covered = await gate.coveredRequests(morning)
  assert.deepEqual(covered.sort(), ["new", "other"])
  const item = { id: "new", since: +night, first: 1, done: 0, rootID: "chat", chat: "Chat", what: "The restored question" }
  assert.equal(reminder({ items: [item] }, +morning, REMIND, new Set(covered)), null)
  const later = new Date(+morning + 4 * 3600_000)
  assert.deepEqual(reminder({ items: [item] }, +later, REMIND, new Set(await gate.coveredRequests(later))).ids, ["new"])
  const otherNative = notification("form", "fresh", { time: +morning, data })
  await gate.hold(otherNative, morning)
  assert.equal(otherNative.skip, false, "a Watch receipt does not veto a native form")
})

test("an answered question stays settled when the transient form list is lost at restart", async () => {
  const w = world(), gate = w.open()
  const source = { type: "tool", messageID: "message", id: "call" }
  await gate.hold(notification("form", "form", { data: { replySessionID: "chat", source } }), night)
  w.messages.push({ id: "message", type: "assistant", content: [{ id: "call", type: "tool", name: "question",
    state: { status: "completed", metadata: { answers: [["Yes"]] } } }] })
  w.restart(new Date(+night + 60_000))
  await w.open().flush(morning)
  assert.deepEqual(w.sent, [])
})

test("the observed native answer clears the question before the tool result is recorded", async () => {
  const w = world(), gate = w.open()
  const source = { type: "tool", messageID: "message", id: "call" }
  w.messages.push({ id: "message", type: "assistant", content: [{ id: "call", type: "tool", name: "question", state: { status: "running" } }] })
  await gate.hold(notification("form", "form", { data: { replySessionID: "chat", source } }), night)
  await gate.answeredForm("chat", "form")
  w.restart(new Date(+night + 60_000))
  await w.open().flush(morning)
  assert.deepEqual(w.sent, [])
})

test("a managed restart that recreates the same question holds only the live request", async () => {
  const w = world(), gate = w.open()
  const source = { type: "tool", messageID: "message", id: "call" }
  const data = { replySessionID: "chat", source }
  await gate.hold(notification("form", "form", { data }), night)
  w.restart(new Date(+night + 60_000))
  w.pending.form = [{ id: "new-form", metadata: { tool: source } }]
  const restored = w.open()
  await restored.hold(notification("form", "new-form", { data, time: +night + 60_001 }), new Date(+night + 60_001))
  assert.deepEqual(await restored.coveredRequests(morning), ["new-form"])
  await restored.flush(morning)
  assert.deepEqual(w.sent.map(({ body }) => body), ["1 question"])
})

test("an interrupted newer turn does not replace an unread held reply", async () => {
  const w = world(), gate = w.open()
  await gate.hold(notification("turn"), night)
  w.session.time.busy = +night + 1000
  w.session.time.idle = +night
  await w.open().flush(morning)
  assert.deepEqual(w.sent.map(({ body }) => body), ["1 reply"])
})

test("a completed newer visible reply can supersede a held reply", async () => {
  const w = world(), gate = w.open()
  await gate.hold(notification("turn"), night)
  w.session.time.busy = +night + 1000
  w.session.time.idle = +night + 2000
  w.session.outcome = "succeeded"
  w.messages.push(
    { type: "user", time: { created: +night + 1000 } },
    { type: "assistant", content: [{ type: "text", text: "The newer answer" }], time: { created: +night + 1500 } },
    { type: "idle", outcome: "succeeded", time: { created: +night + 2000 } },
  )
  await gate.flush(morning)
  assert.deepEqual(w.sent, [])
})

test("an unfinished visible step after a completed hidden turn cannot supersede an unread reply", async () => {
  const w = world(), gate = w.open()
  await gate.hold(notification("turn"), night)
  w.session.time = { idle: +night + 2000, busy: +night + 3000 }
  w.session.outcome = "succeeded"
  w.messages.push(
    { type: "synthetic", time: { created: +night + 1000 } },
    { type: "assistant", content: [{ type: "text", text: "<quiet>One piece is in.</quiet>" }], time: { created: +night + 1500 } },
    { type: "idle", outcome: "succeeded", time: { created: +night + 2000 } },
    { type: "user", time: { created: +night + 3000 } },
    { type: "assistant", content: [{ type: "text", text: "I'll check." }], time: { created: +night + 3500 } },
  )
  await gate.flush(morning)
  assert.deepEqual(w.sent.map(({ body }) => body), ["1 reply"])
})

test("restoring a held form at the boundary selects one summary and does not hold an unrelated form", async () => {
  const w = world(), gate = w.open()
  const source = { type: "tool", messageID: "message", id: "call" }
  const data = { replySessionID: "chat", source }
  await gate.hold(notification("form", "old-form", { data }), night)
  w.pending.form = [
    { id: "old-form", metadata: { tool: source } },
    { id: "new-form", metadata: { tool: source } },
  ]
  const restored = notification("form", "new-form", { time: +morning, data })
  await gate.hold(restored, morning)
  assert.equal(restored.skip, true, "the catch-up owns this logical form")
  await gate.flush(morning)
  assert.deepEqual(w.sent.map(({ body }) => body), ["1 question"])
  assert.deepEqual(await gate.coveredRequests(morning), ["new-form"])

  const fresh = notification("form", "unrelated", { time: +morning, data: { ...data, source: { ...source, id: "other" } } })
  await gate.hold(fresh, morning)
  assert.equal(fresh.skip, false)
})

test("a restored form racing the summary send is not lost on rejection or sent twice", async () => {
  const w = world(), gate = w.open()
  const source = { type: "tool", messageID: "message", id: "call" }
  const data = { replySessionID: "chat", source }
  await gate.hold(notification("form", "old-form", { data }), night)
  w.pending.form = [{ id: "old-form", metadata: { tool: source } }]
  const racing = notification("form", "new-form", { time: +morning, data })
  w.beforeSend(async () => {
    w.pending.form = [{ id: "new-form", metadata: { tool: source } }]
    await gate.hold(racing, morning)
    throw new Error("unavailable")
  })
  await gate.flush(morning)
  assert.equal(racing.skip, true)
  assert.deepEqual(w.sent, [])
  w.beforeSend(async () => {})
  await gate.flush(morning)
  assert.deepEqual(w.sent.map(({ body }) => body), ["1 question"])
  assert.deepEqual(await gate.coveredRequests(morning), ["new-form"])
  const lateHook = notification("form", "new-form", { time: +morning, data })
  await gate.hold(lateHook, morning)
  assert.equal(lateHook.skip, true)
})

test("a successful summary commits the restored form ID without a second catch-up", async () => {
  const w = world(), gate = w.open()
  const source = { type: "tool", messageID: "message", id: "call" }
  const data = { replySessionID: "chat", source }
  await gate.hold(notification("form", "old-form", { data }), night)
  w.pending.form = [{ id: "old-form", metadata: { tool: source } }]
  const racing = notification("form", "new-form", { time: +morning, data })
  w.beforeSend(async () => {
    w.pending.form = [{ id: "new-form", metadata: { tool: source } }]
    await gate.hold(racing, morning)
  })
  await gate.flush(morning)
  await gate.flush(morning)
  assert.equal(racing.skip, true)
  assert.deepEqual(w.sent.map(({ body }) => body), ["1 question"])
  assert.deepEqual(await gate.coveredRequests(morning), ["new-form"])
})

test("a skipped summary does not discard a newer restored form that can still alert", async () => {
  const w = world(), gate = w.open()
  const source = { type: "tool", messageID: "message", id: "call" }
  const data = { replySessionID: "chat", source }
  await gate.hold(notification("form", "old-form", { data }), night)
  w.pending.form = [{ id: "old-form", metadata: { tool: source } }]
  const racing = notification("form", "new-form", { time: +morning, data })
  w.beforeSend(async (summary) => {
    w.pending.form = [{ id: "new-form", metadata: { tool: source } }]
    await gate.hold(racing, morning)
    await gate.hold({ ...summary, type: "plugin", skip: true }, morning)
    return false
  })
  await gate.flush(morning)
  assert.equal(racing.skip, true)
  assert.deepEqual(w.sent, [])
  assert.deepEqual(await gate.coveredRequests(morning), ["new-form"])
  w.beforeSend(async () => {})
  await gate.flush(morning)
  assert.deepEqual(w.sent.map(({ body }) => body), ["1 question"])
})

test("prior native skip stays in force and a later new event can pass after a silent submission", async () => {
  const w = world(), gate = w.open()
  const source = { type: "tool", messageID: "message", id: "call" }
  const data = { replySessionID: "chat", source }
  await gate.hold(notification("form", "old-form", { data }), night)
  w.pending.form = [{ id: "new-form", metadata: { tool: source } }]
  const skipped = notification("form", "new-form", { time: +morning, data, skip: true })
  await gate.hold(skipped, morning)
  assert.equal(skipped.skip, true)
  assert.deepEqual(await gate.coveredRequests(morning), ["old-form"])
  w.beforeSend(async () => false) // Stock can accept and filter the send, for example for a muted chat.
  await gate.flush(morning)
  assert.deepEqual(w.sent, [])
  const later = notification("form", "new-form", { time: +morning + 60_000, data })
  await gate.hold(later, new Date(later.time))
  assert.equal(later.skip, false)
})

test("delivery rejection leaves the same catch-up available to retry", async () => {
  const w = world(), gate = w.open()
  await gate.hold(notification("turn"), night)
  w.fail(true)
  await gate.flush(morning)
  assert.deepEqual(w.sent, [])
  w.fail(false)
  await w.open().flush(morning)
  assert.equal(w.sent.length, 1)
  await gate.flush(morning)
  assert.equal(w.sent.length, 1)
})

test("settings changes apply on the next check without replaying an onscreen skip", async () => {
  const w = world(), gate = w.open()
  await gate.hold(notification("plugin", "earlier"), night)
  await gate.hold(notification("turn", "seen", { skip: true }), night)
  w.change({ quietOn: false })
  await gate.flush(night)
  assert.equal(w.sent.length, 1)
  assert.equal(w.sent[0].attention, true)
  const after = notification("form")
  await gate.hold(after, night)
  assert.equal(after.skip, false)
})

test("an archived conversation produces no catch-up even for plugin alerts", async () => {
  const w = world(), gate = w.open()
  await gate.hold(notification("plugin"), night)
  w.session.time.archived = +night + 60_000
  await gate.flush(morning)
  assert.deepEqual(w.sent, [])
})

test("a later turn replaces an earlier reply without swallowing a different kind of alert", async () => {
  const w = world(), gate = w.open()
  await gate.hold(notification("turn", "chat"), night)
  await gate.hold(notification("turn", "chat", { time: +night + 1000 }), night)
  await gate.hold(notification("plugin"), night)
  await gate.flush(morning)
  assert.deepEqual(w.sent.map((item) => item.body), ["1 reply", "1 other alert"])
})

test("pending approvals in an unavailable folder do not stop other catch-up items", async () => {
  const w = world(), gate = w.open()
  await gate.hold(notification("permission"), night)
  await gate.hold(notification("plugin"), night)
  w.pending.permission = new Error("location unavailable")
  await gate.flush(morning)
  assert.deepEqual(w.sent.map((item) => item.body), ["1 other alert"])
  w.pending.permission = [{ id: "permission" }]
  await gate.flush(morning)
  assert.deepEqual(w.sent.map((item) => item.body), ["1 other alert", "1 approval"])
})

test("a pending and then summarized request stays out of the same reminder wake by its own ID", async () => {
  const w = world(), gate = w.open()
  await gate.hold(notification("form"), night)
  assert.deepEqual(await gate.coveredRequests(night), ["form"])
  const item = { id: "form", since: +night, first: 1, done: 0, rootID: "chat", chat: "Chat", what: "A question" }
  const current = { items: [item] }
  assert.equal(reminder(current, +morning, REMIND).ids[0], "form")
  const skip = async () => new Set(await w.open().coveredRequests(morning))
  assert.equal(reminder(current, +morning, REMIND, await skip()), null)
  await gate.flush(morning)
  assert.deepEqual(await w.open().coveredRequests(morning), ["form"])
  assert.equal(reminder(current, +morning, REMIND, await skip()), null)
  const other = { ...item, id: "other" }
  assert.deepEqual(reminder({ items: [item, other] }, +morning, REMIND, await skip()).ids, ["other"])
  assert.deepEqual(await w.open().coveredRequests(new Date(+morning + 4 * 3600_000)), [])
})

test("a known plugin clear removes its held alert without suppressing a native request", async () => {
  const w = world(), gate = w.open()
  await gate.hold(notification("form"), night)
  await gate.hold(notification("plugin", "form"), night)
  await gate.clearPlugin("form")
  await gate.flush(morning)
  assert.deepEqual(w.sent.map((item) => item.body), ["1 question"])
})

test("the one-shot boundary wakes inside a one-minute alert window after a restart", async () => {
  const w = world()
  let wall = date("2026-12-26T12:59:55Z")
  const timers = new Map()
  const clock = {
    now: () => wall,
    set: (fn, wait) => { timers.set(+wall + wait, fn); return +wall + wait },
    clear: (id) => timers.delete(id),
  }
  // The only time alerts are allowed is 08:00–08:01. No watch or brief is invoked.
  w.change({ quietStart: "08:01" })
  const before = w.open(clock)
  await before.hold(notification("turn", "chat"))
  await before.start()
  assert.deepEqual([...timers.keys()], [+morning])
  before.stop()
  assert.equal(timers.size, 0)

  const restarted = w.open(clock)
  await restarted.start()
  assert.equal(w.sent.length, 0)
  wall = morning
  const release = timers.get(+wall)
  timers.delete(+wall)
  await release()
  assert.deepEqual(w.sent.map((item) => item.body), ["1 reply"])
  assert.equal(timers.size, 0)
  restarted.stop()
})

test("quiet deadline handles spring-forward and both occurrences of a fall-back hour", () => {
  assert.equal(quietEndsAt({ ...overnight, quietEnd: "02:30" }, date("2026-03-08T06:45:00Z")),
    +date("2026-03-08T07:00:00Z"))
  const repeated = { ...overnight, quietEnd: "01:30" }
  assert.equal(quietEndsAt(repeated, date("2026-11-01T05:15:00Z")), +date("2026-11-01T05:30:00Z"))
  assert.equal(quietEndsAt(repeated, date("2026-11-01T06:15:00Z")), +date("2026-11-01T06:30:00Z"))
})

function fakeClock(now) {
  const timers = new Map()
  return {
    now: () => now,
    set: (fn, delay) => { const token = {}; timers.set(token, { at: +now + delay, fn }); return token },
    clear: (token) => timers.delete(token),
    move: (date) => { now = date },
    pending: () => [...timers.values()].map(({ at }) => at),
    wake: () => {
      const due = [...timers].filter(([, { at }]) => at <= +now).sort((a, b) => a[1].at - b[1].at)[0]
      if (!due) return
      const [token, { fn }] = due
      timers.delete(token)
      return fn()
    },
  }
}

test("cold-start and deadline read failures can be retried by an existing wake", async () => {
  for (const part of ["settings", "ledger"]) {
    for (const moment of ["start", "deadline"]) {
      const w = world(), clock = fakeClock(moment === "start" ? morning : night)
      const gate = w.open(clock)
      await gate.hold(notification("turn"), night)
      if (moment === "start") w.failReadOnce(part)
      await gate.start()
      if (moment === "deadline") {
        assert.deepEqual(clock.pending(), [+morning])
        clock.move(morning)
        w.failReadOnce(part)
        await clock.wake()
      }
      try {
        assert.deepEqual(clock.pending(), [], `${moment} ${part}: fault consumed the timer`)
        assert.equal(w.sent.length, 0)
        await gate.retry()
        await clock.wake()
        assert.equal(w.sent.length, 1, `${moment} ${part}: existing wake retried`)
        assert.equal(clock.pending().length, 0)
      } finally { gate.stop() }
    }
  }
})

test("a wake requested during a blocked flush is not lost after hours change twice", async () => {
  const w = world(), clock = fakeClock(night), gate = w.open(clock)
  let release, started
  const blocked = new Promise((resolve) => { release = resolve })
  const sending = new Promise((resolve) => { started = resolve })
  w.beforeSend((event) => {
    if (!event.id.endsWith(":first")) return
    started()
    return blocked
  })
  await gate.hold(notification("turn", "first", { sessionID: "first" }), night)
  await gate.start()
  clock.move(morning)
  const flush = clock.wake()
  await sending
  try {
    w.change({ quietEnd: "09:00" })
    await gate.rearm()
    await gate.hold(notification("plugin", "second", { sessionID: "second", time: +morning }))
    w.change({ quietOn: false })
    await gate.rearm()
    await clock.wake()
    assert.deepEqual(w.sent, [])
  } finally {
    release()
    await flush
  }
  try {
    await clock.wake()
    assert.deepEqual(w.sent.map(({ sessionID }) => sessionID), ["first", "second"])
    assert.deepEqual(clock.pending(), [])
  } finally { gate.stop() }
})

test("a DST skip over the only open minute waits for the next actual opening", () => {
  const almostAlwaysQuiet = { ...overnight, quietStart: "03:00", quietEnd: "02:59" }
  const saturday = date("2026-03-07T08:00:00Z")
  assert.equal(quietEndsAt(almostAlwaysQuiet, saturday), +date("2026-03-09T06:59:00Z"))
})

test("a broken policy reschedule does not let the old alarm prevent later recovery", async () => {
  for (const fault of ["settings", "ledger"]) {
    for (const target of ["07:00", "09:00", "off"]) {
      const w = world(), clock = fakeClock(night), gate = w.open(clock)
      await gate.hold(notification("turn"), night)
      try {
        await gate.start()
        assert.deepEqual(clock.pending(), [+morning])
        if (target === "off") w.change({ quietOn: false })
        else w.change({ quietStart: target === "07:00" ? "07:01" : "09:01", quietEnd: target })
        w.failReadOnce(fault)
        await gate.rearm()
        // A normal Proactive wake occurs before the earlier deadline.
        await gate.retry()
        const expected = target === "off" ? +night : +date(target === "07:00" ? "2026-12-26T12:00:00Z" : "2026-12-26T14:00:00Z")
        assert.deepEqual(clock.pending(), [expected], `${fault}: ${target}`)
        clock.move(new Date(expected))
        await clock.wake()
        assert.deepEqual(w.sent.map((item) => item.body), ["1 reply"])
        await gate.retry()
        assert.deepEqual(clock.pending(), [])
      } finally { gate.stop() }
    }
  }
})

test("a failed redundant read does not discard a still-correct deadline", async () => {
  const w = world(), clock = fakeClock(night), gate = w.open(clock)
  await gate.hold(notification("turn"), night)
  try {
    await gate.start()
    w.failReadOnce("ledger")
    await gate.rearm()
    assert.deepEqual(clock.pending(), [+morning])
    clock.move(morning)
    await clock.wake()
    assert.equal(w.sent.length, 1)
    assert.deepEqual(clock.pending(), [])
  } finally { gate.stop() }
})
