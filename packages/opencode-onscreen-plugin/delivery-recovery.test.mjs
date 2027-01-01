import assert from "node:assert/strict"
import test from "node:test"
import { setTimeout as delay } from "node:timers/promises"
import plugin from "./index.mjs"

const action = "Upload a new certificate."
const quiet = "<quiet>No update.</quiet>"
const assistant = (id, text) => ({ id, type: "assistant", finish: "stop", content: [{ type: "text", text }] })
const worker = { type: "synthetic", metadata: { source: "subagent" } }

let fixtureID = 0
async function fixture(t, { longestMs = 8, quietLines = true, resumeMs, againMs, storage = new Map(), sessionID = `chat-${++fixtureID}`,
  state, downstream = async () => {} } = {}) {
  const saved = state ?? {}
  const messages = saved.messages ?? [{ id: "previous", type: "idle", outcome: "succeeded", time: { created: Date.now() - 200 } }]
  const chat = saved.chat ?? { id: sessionID, time: {}, outcome: "succeeded" }
  let at = Date.now() - 100, send, onAsk, onList, deleted = false
  const tasks = []
  const submitted = [], storageCalls = []
  const dispose = await plugin.setup({
    options: { answerMs: 1, settleMs: 1, recheckMs: 1, longestMs, quietLines, resumeMs, againMs },
    rpc: { register: async (_, handlers) => ({ events: { emit: async (_, event) => {
      if (onAsk) await onAsk(event, handlers)
    } } }) },
    experimental: { push: { hook: async (_, run) => { send = run }, send: async (event) => { submitted.push(event) } } },
    session: {
      context: async () => [...messages],
      get: async () => {
        if (deleted) throw Object.assign(new Error("not found"), { status: 404 })
        return structuredClone(chat)
      },
      list: async () => {
        if (onList) await onList()
        return { data: tasks }
      },
    },
    storage: {
      get: async (key) => { storageCalls.push("get"); return storage.get(key) },
      set: async (key, value) => { storageCalls.push("set"); storage.set(key, value) },
      remove: async (key) => { storageCalls.push("remove"); storage.delete(key) },
      scan: async () => {
        storageCalls.push("scan")
        return { entries: Array.from(storage, ([key, value]) => ({ key, value })) }
      },
    },
    event: { async *subscribe() {} },
  })
  const stop = () => dispose?.()
  t.after(stop)
  return {
    chat, tasks, storage, storageCalls, submitted, stop, state: { chat, messages }, onAsk: (fn) => { onAsk = fn }, onList: (fn) => { onList = fn },
    delete: () => { deleted = true },
    add(id, replies, { cause = worker, outcome = "succeeded", idle } = {}) {
      const entries = [cause, ...replies, { id, type: "idle", outcome }]
      at = Math.max(at, chat.time.idle ?? 0)
      for (const entry of entries) messages.push({ ...entry, time: { created: ++at } })
      if (idle !== undefined) messages.at(-1).time.created = idle
      chat.time.idle = messages.at(-1).time.created
      chat.outcome = outcome
      return chat.time.idle
    },
    async push(fields) {
      const event = { id: sessionID, sessionID, skip: false, body: "Finished", ...fields }
      // Stock trigger captures the registered hooks and visits downstream even if a hook skips.
      await send(event)
      await downstream(event)
      return event
    },
  }
}

for (const body of [action, quiet]) {
  test(`late Role body ${body} still alerts once after a separate quiet turn`, async (t) => {
    const w = await fixture(t)
    w.add("mixed", [assistant("action", action), assistant("ending", quiet)])
    w.add("later", [assistant("routine", quiet)])
    w.tasks.push({ time: { busy: Date.now() + 1000 } })
    const raw = { type: "plugin", data: {}, body }
    const both = await Promise.all([w.push(raw), w.push(raw)])
    const allowed = both.filter(({ skip }) => !skip)
    assert.equal(allowed.length, 1)
    assert.deepEqual(allowed.map(({ body, data }) => ({ body, data })), [{ body: action, data: {} }])
    const lateNative = await w.push({ type: "turn", data: { idleMessageID: "mixed", messageID: "ending", text: quiet, outcome: "succeeded" } })
    assert.equal(lateNative.skip, true)
  })
}

test("late Role does not revive a reply already viewed or handed to the sender", async (t) => {
  const w = await fixture(t)
  const owner = { type: "user" }
  const idle = w.add("mixed", [assistant("action", action), assistant("ending", quiet)], { cause: owner })
  const first = await w.push({ type: "turn", data: { idleMessageID: "mixed", messageID: "ending", text: quiet, outcome: "succeeded" } })
  assert.equal(first.skip, false)
  w.add("later", [assistant("routine", quiet)])
  assert.equal((await w.push({ type: "plugin", data: {}, body: quiet })).skip, true)
  const another = w.add("unseen", [assistant("another", action), assistant("end2", quiet)])
  w.add("quiet2", [assistant("routine2", quiet)])
  w.chat.time.viewed = another + 6000
  assert(another > idle)
  assert.equal((await w.push({ type: "plugin", data: {}, body: action })).skip, true)
})

test("a confirmed canonical Role notification with no earlier visible reply stays silent", async (t) => {
  const w = await fixture(t)
  w.add("quiet", [assistant("routine", quiet)])
  const event = await w.push({ type: "plugin", data: {}, body: quiet })
  assert.equal(event.skip, true)
})

test("a late Role notification cannot recover an earlier turn's working notes", async (t) => {
  const w = await fixture(t)
  const step = assistant("working", "I’ll inspect the build logs.")
  step.content.push({ type: "tool", id: "tool_read", name: "read", state: { status: "completed" } })
  w.add("earlier", [step, assistant("closing", quiet)])
  w.add("later", [assistant("routine", quiet)])
  assert.equal((await w.push({ type: "plugin", data: {}, body: quiet })).skip, true)
})

test("recovering an unseen reply skips a quiet turn's working notes", async (t) => {
  const w = await fixture(t)
  w.add("unseen", [assistant("answer", action)], { cause: { type: "user" } })
  const step = assistant("working", "I’ll inspect the build logs.")
  step.content.push({ type: "tool", id: "tool_read", name: "read", state: { status: "completed" } })
  w.add("quiet", [step, assistant("closing", quiet)])
  w.add("later", [assistant("ack", "Acknowledged.")], { cause: { type: "user", metadata: { "unbound.from": { kind: "agent", sessionID: "worker" } } } })
  const event = await w.push({ type: "turn", data: { outcome: "succeeded", idleMessageID: "later", messageID: "ack", text: "Acknowledged." } })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, { outcome: "succeeded", idleMessageID: "unseen", messageID: "answer", text: action })
})

test("removing a button cannot suppress recovery of an earlier unread answer", async (t) => {
  const w = await fixture(t)
  w.add("unseen", [assistant("answer", action)], { cause: { type: "user" } })
  const button = '<quick_action label="Inspect" kind="task">Check it</quick_action>'
  const reply = assistant("button", button)
  reply.model = { providerID: "claude-agent" }
  reply.content.unshift({ type: "tool", id: "tool_read", name: "read", state: { status: "completed" } })
  w.add("handoff", [reply], { cause: { type: "user", text: "Internal follow-up.",
    metadata: { "unbound.from": { kind: "agent", sessionID: "ses_worker" } } } })
  const event = await w.push({ type: "turn", data: { outcome: "succeeded", idleMessageID: "handoff", messageID: "button", text: button } })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, { outcome: "succeeded", idleMessageID: "unseen", messageID: "answer", text: action })
})

test("a Role alert supersedes a native send still waiting for an app response, not an already sent reply", async (t) => {
  const w = await fixture(t)
  w.add("mixed", [assistant("action", action), assistant("ending", quiet)], { cause: { type: "user" } })
  let arrived, release
  const asking = new Promise((resolve) => { arrived = resolve })
  const paused = new Promise((resolve) => { release = resolve })
  w.onAsk(async () => { w.onAsk(undefined); arrived(); await paused })
  const native = w.push({ type: "turn", data: { idleMessageID: "mixed", messageID: "ending", text: quiet, outcome: "succeeded" } })
  await asking
  try {
    w.add("later", [assistant("routine", quiet)])
    const role = await w.push({ type: "plugin", data: {}, body: action })
    assert.equal(role.skip, false)
  } finally { release() }
  assert.equal((await native).skip, true)
})

test("late Role stops if the chat vanishes or is seen while the app is asked", async (t) => {
  for (const change of [(w) => w.delete(), (w) => { w.chat.time.viewed = Date.now() }]) {
    const w = await fixture(t)
    w.add("mixed", [assistant("action", action), assistant("ending", quiet)])
    w.add("later", [assistant("routine", quiet)])
    w.onAsk(() => change(w))
    assert.equal((await w.push({ type: "plugin", data: {}, body: action })).skip, true)
  }
})

test("a native reply with a different idle ID is not the recovered Role reply", async (t) => {
  const w = await fixture(t)
  const idle = w.add("mixed", [assistant("action", action), assistant("ending", quiet)])
  w.add("later", [assistant("routine", quiet)])
  assert.equal((await w.push({ type: "plugin", data: {}, body: action })).skip, false)
  w.add("distinct", [assistant("other", "Another reply.")], { cause: { type: "user" }, idle })
  const distinct = { idleMessageID: "distinct", messageID: "other", outcome: "succeeded", text: "Another reply." }
  const event = await w.push({ type: "turn", data: distinct })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, distinct)
})

for (const [label, next, skip] of [
  ["an unrelated quiet success", (w) => w.add("later", [assistant("routine", quiet)]), false],
  ["a separate visible scripted recovery without a native link", (w) => w.add("later", [assistant("recovered", "The retry succeeded.")]), false],
  ["a different visible subagent report", (w) => w.add("later", [assistant("report", "Updated the README.")]), false],
  ["worker prose before a still-unanswered owner interjection", (w) => w.add("later", [
    assistant("worker", "This worker finished."),
    { type: "user", text: "And what failed?" },
    assistant("unanswered", quiet),
  ]), false],
  ["an unrelated visible agent acknowledgment", (w) => w.add("later", [assistant("seen", "Acknowledged.")], { cause: { type: "user", metadata: { "unbound.from": {} } } }), false],
  ["a deleted chat", (w) => w.delete(), true],
  ["a viewed chat", (w) => { w.chat.time.viewed = Date.now() }, true],
]) {
  test(`a pending native failure after ${label}`, async (t) => {
    const w = await fixture(t)
    w.add("failed", [assistant("private", quiet)], { outcome: "failed" })
    w.onAsk(() => { w.onAsk(undefined); next(w) })
    const data = { idleMessageID: "failed", messageID: "private", text: quiet, outcome: "failed", error: { message: "Timed out." } }
    const event = await w.push({ type: "turn", body: "Failed", data })
    assert.equal(event.skip, skip)
    if (!skip) {
      const { text, ...safe } = data
      assert.deepEqual(event.data, safe)
      assert.equal(event.body, "Failed")
    }
  })
}

test("an unresolved failure is not discarded when a worker outlasts the settle limit", async (t) => {
  const w = await fixture(t)
  const idle = w.add("failed", [assistant("private", quiet)], { outcome: "failed" })
  w.tasks.push({ time: { busy: idle + 1 } })
  const data = { idleMessageID: "failed", messageID: "private", text: quiet, outcome: "failed" }
  assert.equal((await w.push({ type: "turn", body: "Failed", data })).skip, false)
})

test("a delayed native failure retains its own ID after the next quiet success", async (t) => {
  const w = await fixture(t)
  w.add("failed", [assistant("private", quiet)], { outcome: "failed" })
  w.add("later", [assistant("routine", quiet)])
  const data = { idleMessageID: "failed", messageID: "private", text: quiet, outcome: "failed" }
  const event = await w.push({ type: "turn", body: "Failed", data })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, { idleMessageID: "failed", messageID: "private", outcome: "failed" })
})

const recoveringText = "The retry succeeded; the certificate is uploaded."
const failureData = { outcome: "failed", idleMessageID: "failed", messageID: "closing", error: { message: "Signing timed out." } }
const recoveryData = { outcome: "succeeded", idleMessageID: "recovered", messageID: "result", text: recoveringText }

const arrivalOrders = [["success", false], ["failure", false], ["success", true]]
for (const quietLines of [false, true]) for (const [first, sameTime] of arrivalOrders) {
  for (const text of [recoveringText, "Updated the README."]) {
    test(`both native outcomes pass when ${first} enters first (quietLines=${quietLines}, tied times=${sameTime}): ${text}`, async (t) => {
      const w = await fixture(t, { longestMs: 100, quietLines })
      const failedAt = w.add("failed", [assistant("closing", "Signing failed.")], { cause: { type: "user", text: "Sign the release." }, outcome: "failed" })
      const data = { ...recoveryData, text }
      let successAt
      const addRecovery = () => { successAt = w.add("recovered", [assistant("result", text)], { idle: sameTime ? failedAt : undefined }) }
      const push = (name) => name === "failure"
        ? w.push({ type: "turn", body: "Failed", time: failedAt, data: failureData })
        : w.push({ type: "turn", time: successAt, data })
      let arrived, release
      const parked = new Promise((resolve) => { arrived = resolve })
      const gate = new Promise((resolve) => { release = resolve })
      const pause = async () => { arrived(); await gate }
      if (first === "failure") w.onAsk(async () => { w.onAsk(undefined); await pause() })
      else {
        addRecovery()
        w.tasks.push({ time: { busy: Date.now() } })
        w.onList(async () => {
          w.onList(() => { w.tasks.length = 0; w.onList(undefined) })
          await pause()
        })
      }
      const earlierHook = push(first)
      await parked
      if (first === "failure") addRecovery()
      let laterHook
      try { laterHook = await push(first === "failure" ? "success" : "failure") }
      finally { release() }
      const events = [laterHook, await earlierHook].sort((a, b) => a.data.outcome.localeCompare(b.data.outcome))
      assert.deepEqual(events.map(({ id, time, skip, data }) => ({ id, time, skip, data })), [
        { id: w.chat.id, time: failedAt, skip: false, data: failureData },
        { id: w.chat.id, time: successAt, skip: false, data },
      ])
      assert.equal(w.storage.size, 0)
      assert.deepEqual(w.submitted, [])
    })
  }
}

test("a failure missing from the transcript does not erase the visible update already waiting", async (t) => {
  const w = await fixture(t, { longestMs: 100 })
  w.add("recovered", [assistant("result", recoveringText)])
  let arrived, release
  const parked = new Promise((resolve) => { arrived = resolve })
  const gate = new Promise((resolve) => { release = resolve })
  w.tasks.push({ time: { busy: Date.now() } })
  w.onList(async () => {
    w.onList(() => { w.tasks.length = 0; w.onList(undefined) })
    arrived()
    await gate
  })
  const update = w.push({ type: "turn", data: recoveryData })
  await parked
  try {
    const failed = await w.push({ type: "turn", body: "Failed", data: failureData })
    assert.equal(failed.skip, false, "the history gap is not proof of recovery")
  } finally { release() }
  const event = await update
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, recoveryData)
})

test("an older owner failure survives quiet-only success without clearing a native control", async (t) => {
  const w = await fixture(t)
  w.add("failed", [assistant("closing", quiet)], { cause: { type: "user" }, outcome: "failed" })
  w.add("quiet", [assistant("routine", quiet)])
  const question = { type: "form", id: "request", data: { replySessionID: "worker" }, attention: true }
  const [control, failed] = await Promise.all([
    w.push(question), w.push({ type: "turn", body: "Failed", data: failureData }),
  ])
  assert.equal(control.skip, false)
  assert.equal(control.id, question.id)
  assert.deepEqual(control.data, question.data)
  assert.equal(failed.skip, false)
  assert.equal(failed.data.idleMessageID, "failed")
  assert.equal(failed.data.messageID, "closing")
  assert.deepEqual(failed.data.error, failureData.error)
})

test("a no-update never stands in for recovery, even when its prose is delivered", async (t) => {
  for (const quietLines of [false, true]) {
    const w = await fixture(t, { quietLines })
    w.add("failed", [assistant("closing", quiet)], { cause: { type: "user" }, outcome: "failed" })
    w.add("routine", [assistant("routine-reply", quiet)])
    const data = { outcome: "succeeded", idleMessageID: "routine", messageID: "routine-reply", text: quiet }
    const routine = await w.push({ type: "turn", data })
    assert.equal(routine.skip, quietLines)
    if (!quietLines) assert.deepEqual(routine.data, { ...data, text: "No update." })
    const failed = await w.push({ type: "turn", body: "Failed", data: failureData })
    assert.equal(failed.skip, false)
    assert.equal(failed.data.idleMessageID, "failed")
  }
})

test("a failed turn and a separate success each honor an on-screen acknowledgment", async (t) => {
  const w = await fixture(t)
  w.add("failed", [assistant("closing", quiet)], { cause: { type: "user" }, outcome: "failed" })
  w.add("recovered", [assistant("result", recoveringText)])
  w.onAsk(({ ask }, handlers) => handlers.seen({ ask }))
  const recovery = await w.push({ type: "turn", data: recoveryData })
  const failed = await w.push({ type: "turn", body: "Failed", data: failureData })
  assert.equal(recovery.skip, true)
  assert.equal(failed.skip, true)
})

test("a view while the older failure is pending does not leave stale reply state", async (t) => {
  const w = await fixture(t, { longestMs: 100 })
  w.add("failed", [assistant("closing", "Signing failed.")], { cause: { type: "user" }, outcome: "failed" })
  let arrived, release
  const parked = new Promise((resolve) => { arrived = resolve })
  const gate = new Promise((resolve) => { release = resolve })
  w.onAsk(async () => { w.onAsk(undefined); arrived(); await gate })
  const failed = w.push({ type: "turn", body: "Failed", data: failureData })
  await parked
  try {
    w.add("recovered", [assistant("result", recoveringText)])
    const newer = await w.push({ type: "turn", data: recoveryData })
    assert.equal(newer.skip, false)
    w.chat.time.viewed = Date.now() + 6_000
  } finally { release() }
  assert.equal((await failed).skip, true)
  assert.equal(w.storage.size, 0)
})

function gate() {
  let entered, release
  const ready = new Promise((resolve) => { entered = resolve })
  const wait = new Promise((resolve) => { release = resolve })
  return { ready, release, park: async () => { entered(); await wait } }
}

const report = (id, text = action) => ({
  type: "turn", data: { outcome: "succeeded", idleMessageID: id, messageID: id + "-reply", text },
})
const addReport = (w, id, text = action) => w.add(id, [assistant(id + "-reply", text)])

for (const quietLines of [false, true]) {
  for (const clear of [false, true]) {
    test(`captured native callback survives replacement; stock still owns clear (quietLines=${quietLines}, clear=${clear})`, async (t) => {
      const sessionID = `reload-${quietLines}-${clear}`
      const delivered = [], captured = []
      let nativeCleared = false
      const old = await fixture(t, { sessionID, quietLines, resumeMs: 1, longestMs: 100,
        downstream: async (event) => {
          captured.push(structuredClone(event))
          if (!event.skip && !nativeCleared) delivered.push(event)
        },
      })
      const time = addReport(old, "old")
      const blocked = gate()
      old.onList(blocked.park)
      const original = old.push({ ...report("old"), time })
      await blocked.ready
      old.stop()
      const next = await fixture(t, { sessionID, quietLines: !quietLines, state: old.state, storage: old.storage, resumeMs: 1 })
      try {
        if (clear) nativeCleared = true
        await delay(10)
        assert.equal(next.submitted.length, 0, "new copy must not replace a native callback with a plugin push")
      } finally { blocked.release() }
      assert.equal((await original).skip, false)
      assert.deepEqual(captured.map(({ id, sessionID, type, time, data, skip }) => ({ id, sessionID, type, time, data, skip })), [
        { id: sessionID, sessionID, type: "turn", time, data: report("old").data, skip: false },
      ])
      assert.equal(delivered.length, clear ? 0 : 1)
      assert.deepEqual(old.storageCalls, [])
      assert.deepEqual(next.storageCalls, [])
    })
  }

  test(`cold boot does not read or reissue a legacy wait (quietLines=${quietLines})`, async (t) => {
    const sessionID = `cold-${quietLines}`
    const row = { sessionID, idle: Date.now() - 120, body: action }
    const storage = new Map([["waiting:" + sessionID, row]])
    const next = await fixture(t, { sessionID, storage, quietLines, resumeMs: 1 })
    addReport(next, "old")
    addReport(next, "routine", quiet)
    await delay(15)
    assert.deepEqual(next.submitted, [])
    assert.deepEqual(next.storageCalls, [])
    assert.deepEqual([...storage.values()], [row])
  })
}

test("another session and a suppressed quiet turn cannot replace an outstanding native report", async (t) => {
  const old = await fixture(t, { sessionID: "project-one", quietLines: true })
  addReport(old, "old")
  const blocked = gate()
  old.onList(blocked.park)
  const original = old.push(report("old"))
  await blocked.ready
  old.stop()
  const next = await fixture(t, { sessionID: old.chat.id, state: old.state, quietLines: true })
  const other = await fixture(t, { sessionID: "project-two" })
  try {
    addReport(next, "routine", quiet)
    assert.equal((await next.push(report("routine", quiet))).skip, true)
    other.add("direct", [assistant("direct-reply", "Direct answer.")], { cause: { type: "user" } })
    assert.equal((await other.push(report("direct", "Direct answer."))).skip, false)
  } finally { blocked.release() }
  assert.equal((await original).skip, false)
})

test("live replacement survives the older callback's cleanup, and the failed outcome keeps its IDs", async (t) => {
  const old = await fixture(t, { sessionID: "two-live-copies", longestMs: 100 })
  addReport(old, "old")
  const blocked = gate()
  old.onList(blocked.park)
  const original = old.push(report("old"))
  await blocked.ready
  const next = await fixture(t, { sessionID: old.chat.id, state: old.state, quietLines: false })
  const latestWait = gate()
  let latest
  try {
    next.add("failed", [assistant("closing", "Signing failed.")], { cause: { type: "user" }, outcome: "failed" })
    const failed = await next.push({ type: "turn", body: "Failed", data: failureData })
    assert.equal(failed.skip, false)
    assert.deepEqual(failed.data, failureData)
    addReport(next, "new", "New report.")
    next.onList(latestWait.park)
    latest = next.push(report("new", "New report."))
    await latestWait.ready
    blocked.release()
    assert.equal((await original).skip, true)
  } finally { blocked.release(); latestWait.release() }
  assert.equal((await latest).skip, false)
})

test("new grouping does not claim or mutate the old process-global replay slots", async (t) => {
  const sessionID = "legacy-slot"
  const key = Symbol.for("unbound.onscreen.ends")
  const anonymous = {}
  const legacy = new Map([[sessionID, anonymous]])
  globalThis[key] = legacy
  t.after(() => { delete globalThis[key] })
  const w = await fixture(t, { sessionID, resumeMs: 1 })
  addReport(w, "fresh")
  assert.equal((await w.push(report("fresh"))).skip, false)
  assert.equal(legacy.get(sessionID), anonymous)
  assert.deepEqual(w.submitted, [])
  assert.deepEqual(w.storageCalls, [])
})

test("the unread window follows a native report that finishes after replacement", async (t) => {
  const old = await fixture(t, { sessionID: "unread-reload" })
  addReport(old, "first")
  const blocked = gate()
  old.onList(blocked.park)
  const first = old.push(report("first"))
  await blocked.ready
  const next = await fixture(t, { sessionID: old.chat.id, state: old.state })
  old.stop()
  blocked.release()
  assert.equal((await first).skip, false)
  addReport(next, "second")
  assert.equal((await next.push(report("second"))).skip, true)
  const expired = await fixture(t, { sessionID: old.chat.id, state: old.state, againMs: 0 })
  addReport(expired, "third")
  assert.equal((await expired.push(report("third"))).skip, false)
})
