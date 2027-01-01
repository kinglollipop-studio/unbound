import assert from "node:assert/strict"
import { createHash } from "node:crypto"
import test from "node:test"
import { plainCode, readingCode, textReadingCode } from "./apps.mjs"
import { registerBackground } from "./background.mjs"
import { TEXTS, TEXTS_CODE } from "./texts.mjs"

const GATE = "unbound_proactive_due"
const DIR = "/project"
const BASE = { enabled: true, model: "fix/m", timeZone: "America/New_York", briefOn: true, briefTime: "08:00", checksOn: true, checkTimes: ["10:30"], quietOn: false }
// The exact response-reading line shipped before the paging-error checks.
const oldReader = (kind) => readingCode(GATE, kind).replace(
  /      const response = [^\n]+\n      if \(!response [^\n]+\n      const page = response\.data/,
  "      const page = answer.data.results[0].response.data",
)

async function setup(initial = [], { acceptFull = true, acceptTexts = true, hasHome = true, automationsEnabled = true, saved } = {}) {
  const store = new Map()
  if (saved) {
    const key = `unbound.proactive.background:${createHash("sha256").update(DIR).digest("hex").slice(0, 16)}`
    store.set(key, { revision: 4, ...saved })
    store.set("unbound.proactive.background:home", key)
  }
  const schedules = initial.map((item) => ({ ...item, trigger: { ...item.trigger }, action: { ...item.action } }))
  const calls = { create: [], delete: [] }
  let modelReads = 0, readHistory = async () => []
  let nextID = 1, deleteFailure, refuseStorage = false
  const { promise: activated, resolve: finishSetup } = Promise.withResolvers()
  const home = { id: "home", location: { directory: DIR }, metadata: { "unbound.sidebar": { primary: true } } }
  const noop = async () => {}
  const hooks = new Map(), tools = new Map()
  const ctx = {
    location: { directory: DIR },
    options: { backupStatus: "/nonexistent-schedule-fixture-backup-status" },
    storage: { get: async (key) => store.get(key), set: async (key, value) => {
      if (refuseStorage) throw new Error("storage_write_refused")
      return store.set(key, value)
    } },
    session: { list: async () => hasHome ? [home] : [], get: async () => hasHome ? home : null, hook: noop },
    experimental: {
      push: { hook: async (name, hook) => hooks.set(name, hook) },
      automation: {
        list: async () => {
          if (!automationsEnabled) throw new Error("Automations are disabled. Set automations to true in config to enable them.")
          return schedules
        },
        create: async (input) => {
          await activated // The native scheduler validates tools only after activation.
          calls.create.push(input)
          if (!acceptFull && input.action.code.includes("composio")) throw new Error("composio_missing")
          if (!acceptTexts && input.name === "Morning brief" && input.action.code.includes("imessage")) throw new Error("imessage_missing")
          const created = { id: `new_${nextID++}`, status: "active", ...input }
          schedules.push(created)
          return created
        },
        delete: async ({ automationID }) => {
          calls.delete.push(automationID)
          const index = schedules.findIndex((item) => item.id === automationID)
          if (deleteFailure === "disabled") {
            automationsEnabled = false
            throw new Error("Automations are disabled")
          }
          if (index >= 0) schedules.splice(index, 1)
          if (deleteFailure === "removed") throw new Error("Automation.NotFoundError")
        },
      },
    },
    agent: { transform: noop },
    provider: { get: async () => { modelReads++; return null } },
    integration: { connection: { active: async () => ({ method: "oauth" }) } },
    permission: { hook: noop },
    tool: { transform: async (run) => run({ add: (tool) => tools.set(tool.name, tool), update: noop }), reload: noop },
    rpc: () => ({ getFallbacks: async () => { throw new Error("not installed") }, getOpenUpdates: async () => ({ items: [] }) }),
  }
  const bg = await registerBackground(ctx, {
    lock: (fn) => fn(),
    sessionDirectory: (session) => session.location.directory,
    emit: noop,
    suggestions: { history: () => readHistory() },
    channels: async () => hasHome ? [{ id: "home", primary: true, directory: DIR }] : [],
  })
  finishSetup()
  return {
    bg, schedules, calls, send: (event) => hooks.get("send")(event),
    storedSettings: () => store.get(store.get("unbound.proactive.background:home"))?.settings,
    disableAutomations: () => { automationsEnabled = false },
    enableAutomations: () => { automationsEnabled = true; deleteFailure = undefined },
    failDelete: (reason) => { deleteFailure = reason },
    failStorage: () => { refuseStorage = true },
    modelReads: () => modelReads,
    onHistory: (run) => { readHistory = run },
    gate: (kind, step, input = {}) => tools.get(GATE).execute({ kind, step, ...input }, { sessionID: home.id }),
    startTexts: () => tools.get(TEXTS).execute({ step: "start" }),
    runQuietWake: (wake = schedules.find(({ name }) => name === "Quiet hours catch-up")) => {
      const generation = wake?.action.code.match(/generation: "([^"]+)"/)?.[1]
      return tools.get(GATE).execute({ kind: "quiet", generation }, { sessionID: home.id })
    },
  }
}

const make = (id, name, cron, code, { tz = "America/New_York", status = "active" } = {}) => ({
  id,
  name,
  status,
  trigger: { type: "cron", cron, tz },
  action: { type: "code", code },
})

test("Quiet hours alone schedules catch-up even with Proactive off", async () => {
  const unrelated = make("u1", "Something else", "0 8 * * *", "return {}")
  const { bg, schedules, calls } = await setup([unrelated])
  try {
    await bg.update({ enabled: false, quietOn: true, quietEnd: "08:15", timeZone: "America/New_York" })
    assert.equal(schedules.length, 2)
    assert.deepEqual(schedules[1].trigger, { type: "cron", cron: "15 8 * * *", tz: "America/New_York" })
    assert.match(schedules[1].action.code, /^return await tools\.unbound_proactive_due\(\{ kind: "quiet", generation: "[0-9a-f-]{36}" \}\)$/)
    await bg.update({ quietAllowQuestions: true })
    assert.equal(calls.create.length, 1)
    await bg.update({ quietEnd: "09:20", timeZone: "UTC" })
    assert.deepEqual(schedules.map(({ id }) => id), ["u1", "new_2"])
    assert.deepEqual(schedules[1].trigger, { type: "cron", cron: "20 9 * * *", tz: "UTC" })
    await bg.update({ quietOn: false })
    assert.deepEqual(schedules.map(({ id }) => id), ["u1"])
  } finally { bg.stop() }
})

test("an unrelated first save does not turn on Quiet hours", async () => {
  const { bg, schedules } = await setup()
  try {
    const saved = await bg.update({ briefTime: "09:00" })
    assert.equal(saved.settings.quietOn, false)
    assert.deepEqual(schedules, [])
  } finally { bg.stop() }
})

test("an older client's quiet-alert patch changes the same Quiet hours switch", async () => {
  const { bg, schedules } = await setup()
  try {
    await bg.update({ quietOn: true })
    assert.equal(schedules.length, 1)
    const off = await bg.update({ quietAlertsOn: false })
    assert.equal(off.settings.quietOn, false)
    assert.deepEqual(schedules, [])
  } finally { bg.stop() }
})

test("upgrading uses saved Quiet hours without changing its window or exceptions", async () => {
  const brief = make("existing-brief", "Morning brief", "0 8 * * *", readingCode(GATE, "brief"))
  for (const quietAlertsOn of [true, false]) {
    const settings = { ...BASE, quietOn: true, quietAlertsOn, quietStart: "21:00", quietEnd: "07:00",
      quietAllowQuestions: true, quietAllowApprovals: true }
    const generation = "83e3fb37-46f1-4095-a521-fee8ee014113"
    const wake = make("existing-wake", "Quiet hours catch-up", "0 7 * * *",
      `return await tools.unbound_proactive_due({ kind: "quiet", generation: "${generation}" })`)
    const quietWake = quietAlertsOn ? { sessionID: "home", automationID: wake.id, generation } : null
    const { bg, schedules, calls, storedSettings } = await setup(quietWake ? [brief, wake] : [brief], { saved: { settings, quietWake } })
    try {
      const snapshot = await bg.read()
      const { quietOn, quietStart, quietEnd, timeZone, quietAllowQuestions, quietAllowApprovals } = snapshot.settings
      assert.deepEqual({ quietOn, quietStart, quietEnd, timeZone, quietAllowQuestions, quietAllowApprovals }, {
        quietOn: true, quietStart: "21:00", quietEnd: "07:00", timeZone: "America/New_York",
        quietAllowQuestions: true, quietAllowApprovals: true,
      })
      assert.equal(snapshot.quietAlertsReady, true)
      assert.deepEqual(schedules[0], brief)
      assert.deepEqual(schedules[1].trigger, wake.trigger)
      assert.equal(calls.create.length, quietWake ? 0 : 1)
      assert.deepEqual(calls.delete, [])
      const updated = await bg.update({ quietAllowApprovals: true })
      assert.equal(updated.settings.quietAlertsOn, undefined)
      assert.equal(storedSettings().quietAlertsOn, quietAlertsOn, "the previous plugin still needs its saved value on rollback")
    } finally { bg.stop() }
  }
})

test("Quiet hours cannot hold alerts without Everything or native automations", async () => {
  for (const [options, refusal] of [
    [{ hasHome: false }, /everything_conversation_unavailable/],
    [{ automationsEnabled: false }, /quiet_alerts_wake_unavailable/],
  ]) {
    const { bg, schedules } = await setup([], options)
    try {
      await assert.rejects(bg.update({ quietOn: true }), refusal)
      const snapshot = await bg.read()
      assert.equal(snapshot.revision, 0)
      assert.equal(snapshot.quietAlertsNow, false)
      assert.deepEqual(schedules, [])
    } finally { bg.stop() }
  }
})

test("a missing or disabled saved wake fails open and reports that quiet alerts are not ready", async () => {
  const at = (offset) => new Date(Date.now() + offset * 60_000).toISOString().slice(11, 16)
  for (const unavailable of ["deleted", "paused", "disabled"]) {
    const { bg, schedules, send, disableAutomations } = await setup()
    try {
      await bg.update({ quietOn: true, quietStart: at(-20), quietEnd: at(20), timeZone: "UTC" })
      assert.equal((await bg.read()).quietAlertsNow, true)
      if (unavailable === "deleted") schedules.pop()
      if (unavailable === "paused") schedules[0].status = "paused"
      if (unavailable === "disabled") disableAutomations()
      const event = { type: "plugin", id: "outside", sessionID: "home", time: Date.now(), skip: false }
      await send(event)
      assert.equal(event.skip, false)
      const readback = await bg.read()
      assert.equal(readback.settings.quietOn, true, "keep the choice, not a false claim of delivery")
      assert.equal(readback.quietAlertsReady, false)
      assert.equal(readback.quietAlertsNow, false)
    } finally { bg.stop() }
  }
})

test("quiet-alert revocation persists during a native list outage without saving unrelated edits", async () => {
  const unrelated = make("u1", "Something else", "0 8 * * *", "return {}")
  for (const together of [false, true]) {
    const { bg, schedules, calls, disableAutomations, runQuietWake } = await setup([unrelated])
    try {
      await bg.update({ quietOn: true, quietEnd: "08:15" })
      disableAutomations()
      if (together) {
        await assert.rejects(bg.update({ quietOn: false, quietEnd: "09:00", briefOn: false }),
          /quiet_alerts_off_other_changes_unsaved/)
      } else {
        assert.equal((await bg.update({ quietOn: false })).settings.quietOn, false)
      }
      const snapshot = await bg.read()
      assert.equal(snapshot.settings.quietOn, false)
      assert.equal(snapshot.settings.quietEnd, "08:15")
      assert.equal(snapshot.settings.briefOn, true)
      assert.equal(snapshot.quietAlertsNow, false)
      assert.deepEqual(calls.delete, [])
      assert.deepEqual(schedules.map(({ id }) => id), ["u1", "new_1"])
      assert.deepEqual((await runQuietWake()).output, { done: true }, "the inaccessible old wake retires without alerting")
    } finally { bg.stop() }
  }
})

test("quiet-alert opt-out survives a delete failure or a concurrent removal after listing", async () => {
  for (const reason of ["disabled", "removed"]) {
    const { bg, schedules, calls, failDelete, enableAutomations, runQuietWake, send } = await setup()
    try {
      const at = (offset) => new Date(Date.now() + offset * 60_000).toISOString().slice(11, 16)
      await bg.update({ quietOn: true, quietStart: at(-20), quietEnd: at(20), timeZone: "UTC" })
      failDelete(reason)
      const reply = await bg.update({ quietOn: false })
      assert.equal(reply.settings.quietOn, false)
      assert.deepEqual(calls.delete, ["new_1"])
      assert.equal(schedules.length, reason === "disabled" ? 1 : 0)
      enableAutomations()
      const snapshot = await bg.read()
      assert.equal(snapshot.settings.quietOn, false)
      assert.equal(snapshot.quietAlertsNow, false)
      const next = { id: "next", type: "plugin", sessionID: "home", time: Date.now(), skip: false }
      await send(next)
      assert.equal(next.skip, false)
      assert.deepEqual((await runQuietWake()).output, { done: true })
      await bg.update({ quietOn: true })
      assert.equal((await bg.read()).quietAlertsNow, true)
      assert.equal(schedules.length, 1, "explicit re-enable keeps only one native wake")
    } finally { bg.stop() }
  }
})

test("an opt-out blocked during cleanup does not touch a requested change to the brief", async () => {
  const { bg, calls, failDelete, schedules } = await setup()
  try {
    await bg.update({ ...BASE, checksOn: false, quietOn: true })
    failDelete("disabled")
    await assert.rejects(bg.update({ quietOn: false, briefTime: "09:00" }), /quiet_alerts_off_other_changes_unsaved/)
    assert.equal((await bg.read()).settings.quietOn, false)
    assert.equal((await bg.read()).settings.briefTime, "08:00")
    assert.equal(calls.create.length, 2)
    assert.equal(schedules.find(({ name }) => name === "Morning brief").trigger.cron, "0 8 * * *")
    assert.deepEqual(calls.delete, [schedules.find(({ name }) => name === "Quiet hours catch-up").id])
  } finally { bg.stop() }
})

test("the revoked wake's delayed settlement cannot retire a newly enabled quiet wake", async () => {
  const unrelated = make("u1", "Something else", "0 8 * * *", "return {}")
  const { bg, calls, failDelete, enableAutomations, schedules, runQuietWake } = await setup([unrelated])
  try {
    await bg.update({ quietOn: true, quietEnd: "08:15" })
    const old = schedules.find(({ name }) => name === "Quiet hours catch-up")
    failDelete("disabled")
    await bg.update({ quietOn: false })
    enableAutomations()
    const unfinished = await runQuietWake(old)
    assert.deepEqual(unfinished.output, { done: true })
    old.name = "Previous quiet wake"
    old.running = true
    // The scheduler has not yet committed the old action's done result.
    const readback = await bg.update({ quietOn: true })
    assert.equal(readback.settings.quietOn, true)
    const wakes = schedules.filter(({ name }) => name === "Quiet hours catch-up")
    const replacement = wakes.find(({ id }) => id !== old.id)
    assert.ok(replacement, "even an active old ID must not be reused")
    assert.notEqual(replacement.action.code, old.action.code, "an old invocation is distinguishable from the new one")
    old.running = false
    old.status = "done"
    assert.equal((await bg.read()).quietAlertsReady, true)
    assert.deepEqual((await runQuietWake(old)).output, { done: true })
    assert.equal((await runQuietWake(replacement)).output.done, undefined)
    assert.deepEqual(schedules[0], unrelated)
    assert.equal(calls.create.length, 2)
    assert.deepEqual(calls.delete, [old.id], "leave the old in-flight result to settle against its own ID")
  } finally { bg.stop() }
})

test("re-enabling does not replace or resume a paused leftover quiet wake", async () => {
  for (const name of ["Quiet hours catch-up", "My paused quiet wake"]) {
    const { bg, calls, failDelete, enableAutomations, schedules } = await setup()
    try {
      await bg.update({ quietOn: true })
      failDelete("disabled")
      await bg.update({ quietOn: false })
      enableAutomations()
      const old = schedules[0]
      old.name = name
      old.status = "paused"
      await bg.update({ quietEnd: "09:15" })
      assert.deepEqual(schedules.map(({ id, name, status }) => [id, name, status]), [["new_1", name, "paused"]])
      await assert.rejects(bg.update({ quietOn: true }), /resume_in_scheduled_first:Quiet hours catch-up/)
      assert.equal((await bg.read()).settings.quietOn, false)
      assert.deepEqual(schedules.map(({ id, name, status }) => [id, name, status]), [["new_1", name, "paused"]])
      assert.equal(calls.create.length, 1)
      assert.deepEqual(calls.delete, ["new_1"], "only the original failed opt-out attempted a delete")
    } finally { bg.stop() }
  }
})

test("a same-name unrelated schedule is not a quiet wake", async () => {
  const unrelated = make("u1", "Quiet hours catch-up", "0 8 * * *",
    'return { note: "unbound_proactive_due" }', { status: "paused" })
  const { bg, calls, schedules } = await setup([unrelated])
  try {
    await bg.update({ quietOn: true })
    assert.deepEqual(schedules[0], unrelated)
    assert.equal(schedules[1].status, "active")
    await bg.update({ quietOn: false })
    assert.deepEqual(schedules, [unrelated])
    assert.deepEqual(calls.delete, ["new_1"])
  } finally { bg.stop() }
})

test("renamed managed schedules keep their IDs despite labels that collide across all kinds", async () => {
  assert.notEqual(oldReader("check"), readingCode(GATE, "check"))
  const old = [
    make("brief", "Quiet hours catch-up", "0 8 * * *", textReadingCode(GATE, "brief")),
    make("check", "Morning brief", "30 10 * * *", oldReader("check")),
    make("texts", "Check-in", "*/5 * * * *", TEXTS_CODE),
    make("legacy-quiet", "New texts", "0 8 * * *", plainCode(GATE, "quiet")),
    make("foreign", "Morning brief", "0 8 * * *", 'return { note: "unbound_proactive_due" }'),
  ]
  const { bg, calls, schedules } = await setup(old)
  try {
    await bg.update({ ...BASE, textsOn: true, quietOn: true, quietEnd: "08:00" })
    for (const item of old.filter(({ id }) => id !== "legacy-quiet")) {
      assert.deepEqual(schedules.find(({ id }) => id === item.id), item)
    }
    assert.equal(calls.create.length, 1, "only the old quiet wake needs a generation")
    assert.deepEqual(calls.delete, ["legacy-quiet"])
    await bg.update({ quietAllowQuestions: true })
    assert.equal(calls.create.length, 1, "an unrelated save should not duplicate any wake")
    await bg.update({ briefOn: false, checksOn: false, textsOn: false, quietOn: false })
    assert.deepEqual(schedules, [old[4]])
    assert.deepEqual(calls.delete.sort(), ["brief", "check", "legacy-quiet", "new_1", "texts"].sort())
  } finally { bg.stop() }
})

test("a renamed paused legacy reader is neither replaced nor resumed by an unrelated save", async () => {
  const check = make("check", "New texts", "30 10 * * *", oldReader("check"), { status: "paused" })
  const { bg, calls, schedules } = await setup([check])
  try {
    await bg.update({ ...BASE, briefOn: false })
    assert.deepEqual(schedules, [check])
    assert.deepEqual(calls, { create: [], delete: [] })
    await assert.rejects(bg.update({ checkTimes: ["11:30"] }), /resume_in_scheduled_first:/)
    assert.deepEqual(schedules, [check])
  } finally { bg.stop() }
})

test("a stale Brief or Check-in invocation does not read or dispatch after its own switch is off", async () => {
  const { bg, gate, startTexts, modelReads } = await setup()
  try {
    await bg.update({ ...BASE, quietOn: false, textsOn: false })
    assert.ok((await gate("brief", "start")).output.read, "the enabled schedule can start")
    await bg.update({ briefOn: false, checksOn: false })
    const before = modelReads()
    for (const kind of ["brief", "check"]) {
      for (const step of [undefined, "start", "finish"]) {
        const { output } = await gate(kind, step)
        assert.equal(output.send, undefined, `${kind} ${step ?? "plain"}`)
        assert.equal(output.read, undefined, `${kind} ${step ?? "plain"}`)
        assert.equal(output.state.skipped, "disabled", `${kind} ${step ?? "plain"}`)
      }
    }
    assert.deepEqual((await startTexts()).output, { go: false })
    assert.equal(modelReads(), before)
  } finally { bg.stop() }
})

test("the scheduled brief retains a known direct text but never reads the inbox's excluded direct thread", async () => {
  const textsInbox = { sessionID: "ses_assistant", ownerName: "Drew", includeUnknown: true, excludeDirectChatIDs: [88] }
  const { bg, gate } = await setup([], { saved: { settings: { ...BASE, textsOn: true, textsInbox } } })
  try {
    const at = new Date(Date.now() - 20 * 60_000).toISOString()
    const existing = { id: 87, identifier: "+12125550145", contact_name: "Sam", last_message_at: at }
    const excluded = { ...existing, id: 88, contact_name: "Parent" }
    assert.equal((await gate("brief", "start")).output.texts, true)
    const result = await gate("brief", "texts", { pages: [existing, excluded] })
    assert.deepEqual(result.output.read, [87])
    await gate("brief", "read", { name: "texts", done: true, pages: [
      { id: 87, messages: [{ id: 1, created_at: at, text: "Can you bring the forms?" }] },
      { id: 88, messages: [{ id: 2, created_at: at, text: "Can you call me?" }] },
    ] })
    const { output } = await gate("brief", "finish")
    assert.match(output.send.prompt, /Sam: Can you bring the forms\?/)
    assert.doesNotMatch(output.send.prompt, /Can you call me\?|Parent|2125550145/)
  } finally { bg.stop() }
})

test("turning off a briefing during its final read prevents dispatch and does not record it as run", async () => {
  const { bg, gate, onHistory } = await setup()
  try {
    await bg.update({ ...BASE, checksOn: false, quietOn: false })
    assert.ok((await gate("brief", "start")).output.read)
    onHistory(async () => {
      await bg.update({ briefOn: false })
      return []
    })
    const { output } = await gate("brief", "finish")
    assert.equal(output.send, undefined)
    assert.equal(output.state.skipped, "disabled")
    assert.equal((await bg.read()).lastRun.brief, undefined)
  } finally { bg.stop() }
})

test("explicit opt-out can retry cleanup of a renamed wake after its first delete failed", async () => {
  const { bg, calls, failDelete, enableAutomations, schedules } = await setup()
  try {
    await bg.update({ quietOn: true })
    failDelete("disabled")
    await bg.update({ quietOn: false })
    enableAutomations()
    schedules[0].name = "Former morning wake"
    await bg.update({ quietOn: false })
    assert.deepEqual(schedules, [])
    assert.deepEqual(calls.delete, ["new_1", "new_1"])
    assert.equal((await bg.read()).settings.quietOn, false)
  } finally { bg.stop() }
})

test("validation, stale revisions and failed settings writes still refuse opt-out", async () => {
  const { bg, calls, failStorage } = await setup()
  try {
    const first = await bg.update({ quietOn: true })
    await assert.rejects(bg.update({ quietOn: false, quietEnd: "bad" }, first.revision), /invalid_time:bad/)
    await assert.rejects(bg.update({ quietOn: false }, first.revision - 1), /settings_conflict/)
    failStorage()
    await assert.rejects(bg.update({ quietOn: false }, first.revision), /storage_write_refused/)
    assert.equal((await bg.read()).settings.quietOn, true)
    assert.deepEqual(calls.delete, [], "do not remove the wake before the new policy has been saved")
  } finally { bg.stop() }
})

test("a paused schedule later in the list stops the save before anything is created", async () => {
  const brief = make("b1", "Morning brief", "0 8 * * *", readingCode(GATE, "brief"))
  const check = make("c1", "Check-in", "30 10 * * *", readingCode(GATE, "check"), { status: "paused" })
  const { bg, schedules, calls } = await setup([brief, check])
  try {
    await assert.rejects(
      bg.update({ ...BASE, briefTime: "07:00", checkTimes: ["11:30"] }),
      /resume_in_scheduled_first:Check-in/,
    )
    assert.deepEqual(calls.create, [])
    assert.deepEqual(calls.delete, [])
    assert.deepEqual(schedules.map((item) => item.id), ["b1", "c1"])
  } finally { bg.stop() }
})

test("an active plain schedule is kept without making a second one when the full code is refused", async () => {
  const brief = make("b1", "Morning brief", "0 8 * * *", plainCode(GATE, "brief"))
  const { bg, schedules, calls } = await setup([brief], { acceptFull: false })
  try {
    await bg.update({ ...BASE, checksOn: false })
    assert.deepEqual(calls.create.map((item) => item.action.code), [readingCode(GATE, "brief")])
    assert.deepEqual(calls.delete, [])
    assert.deepEqual(schedules.map((item) => [item.id, item.action.code]), [["b1", plainCode(GATE, "brief")]])
  } finally { bg.stop() }
})

test("a paused plain schedule allows saving when the full code is refused", async () => {
  const brief = make("b1", "Morning brief", "0 8 * * *", plainCode(GATE, "brief"), { status: "paused" })
  const { bg, schedules, calls } = await setup([brief], { acceptFull: false })
  try {
    await bg.update({ ...BASE, checksOn: false })
    assert.deepEqual(calls.create, [])
    assert.deepEqual(calls.delete, [])
    assert.deepEqual(schedules.map((item) => [item.id, item.status]), [["b1", "paused"]])
  } finally { bg.stop() }
})

test("an active plain schedule switches to the full code once accepted", async () => {
  const brief = make("b1", "Morning brief", "0 8 * * *", plainCode(GATE, "brief"))
  const { bg, schedules, calls } = await setup([brief], { acceptFull: true })
  try {
    await bg.update({ ...BASE, checksOn: false })
    assert.deepEqual(calls.create.map((item) => item.action.code), [readingCode(GATE, "brief")])
    assert.deepEqual(calls.delete, ["b1"])
    assert.deepEqual(schedules.map((item) => [item.name, item.action.code]), [["Morning brief", readingCode(GATE, "brief")]])
  } finally { bg.stop() }
})

test("a paused plain schedule stays paused and plain when the full code would be accepted", async () => {
  const check = make("c1", "Check-in", "30 10 * * *", plainCode(GATE, "check"), { status: "paused" })
  const { bg, schedules, calls } = await setup([check])
  try {
    await bg.update({ ...BASE, briefOn: false })
    assert.deepEqual(calls, { create: [], delete: [] })
    assert.deepEqual(schedules.map((item) => [item.id, item.status]), [["c1", "paused"]])
  } finally { bg.stop() }
})

test("a plain schedule with another time or time zone is replaced as before", async () => {
  const brief = make("b1", "Morning brief", "0 8 * * *", plainCode(GATE, "brief"))
  const active = await setup([brief], { acceptFull: false })
  try {
    await active.bg.update({ ...BASE, briefTime: "07:30", checksOn: false })
    assert.deepEqual(active.calls.create.map((item) => item.action.code), [readingCode(GATE, "brief"), plainCode(GATE, "brief")])
    assert.deepEqual(active.calls.delete, ["b1"])
    assert.deepEqual(active.schedules.map((item) => [item.trigger.cron, item.action.code]), [["30 7 * * *", plainCode(GATE, "brief")]])
  } finally { active.bg.stop() }

  const paused = await setup([make("b2", "Morning brief", "0 8 * * *", plainCode(GATE, "brief"), { status: "paused" })], { acceptFull: false })
  try {
    await assert.rejects(
      paused.bg.update({ ...BASE, timeZone: "UTC", checksOn: false }),
      /resume_in_scheduled_first:Morning brief/,
    )
    assert.deepEqual(paused.calls.create, [])
    assert.deepEqual(paused.calls.delete, [])
  } finally { paused.bg.stop() }
})

test("a brief learns to read texts, and stays as it is where Messages is missing", async () => {
  const old = () => make("b1", "Morning brief", "0 8 * * *", readingCode(GATE, "brief"))
  const connected = await setup([old()])
  try {
    await connected.bg.update({ ...BASE, checksOn: false, textsOn: true })
    assert.deepEqual(connected.schedules.filter(({ name }) => name === "Morning brief").map(({ action }) => action.code), [textReadingCode(GATE, "brief")])
    const { length } = connected.calls.create
    await connected.bg.update({})
    await connected.bg.update({ textsOn: false })
    assert.equal(connected.calls.create.length, length, "the code asks each time whether texts are on")
  } finally { connected.bg.stop() }
  const without = await setup([old()], { acceptTexts: false })
  try {
    await without.bg.update({ ...BASE, checksOn: false, textsOn: true })
    assert.deepEqual(without.schedules.filter(({ name }) => name === "Morning brief").map(({ id }) => id), ["b1"])
  } finally { without.bg.stop() }
  const paused = make("b2", "Morning brief", "0 8 * * *", oldReader("brief"), { status: "paused" })
  const still = await setup([paused])
  try {
    await still.bg.update({ ...BASE, checksOn: false, textsOn: true })
    assert.deepEqual(still.schedules.find(({ id }) => id === "b2"), paused)
  } finally { still.bg.stop() }
})
