import assert from "node:assert/strict"
import test from "node:test"
import { createModelSettingsNotices } from "./model-settings-notices.mjs"

const ROOT = "project-main"

function memory() {
  const data = new Map()
  const store = {
    data, scans: 0, writes: 0,
    get: async (key) => data.has(key) ? structuredClone(data.get(key)) : undefined,
    set: async (key, value) => {
      store.writes++
      data.set(key, structuredClone(value))
    },
    remove: async (key) => { data.delete(key) },
    scan: async () => {
      store.scans++
      return { entries: [] }
    },
  }
  return store
}

function entry(overrides = {}) {
  return {
    sessionID: "main", title: "Main chat", kind: "main",
    from: { providerID: "fixture", id: "old" }, to: { providerID: "fixture", id: "new" },
    selectionID: "sel-main", routeSince: 1000, agent: "build", scope: "scope-a",
    toName: "New Model", billsPerUse: false, active: true,
    ...overrides,
  }
}

function recorder(handler = async () => "kept") {
  const calls = []
  const restore = async (projectSessionID, item, startedAt) => {
    calls.push({ projectSessionID, item: structuredClone(item), startedAt })
    return handler(item, startedAt, calls.length)
  }
  return { calls, restore }
}

function ledger({ storage = memory(), restore, changed, now = () => 5000 } = {}) {
  const restored = restore ?? recorder()
  const changes = []
  const notices = createModelSettingsNotices({
    storage,
    restore: restored.restore,
    changed: async (event) => {
      changes.push(event)
      if (changed) await changed(event)
    },
    now,
  })
  return { storage, notices, restoreCalls: restored.calls, changes }
}

async function within(promise, ms = 250) {
  let timer
  try {
    return await Promise.race([
      promise,
      new Promise((_, reject) => { timer = setTimeout(() => reject(new Error("timed out waiting for ledger")), ms) }),
    ])
  } finally {
    clearTimeout(timer)
  }
}

test("an inactive main waits without a visible receipt, then joins active work in one round", async () => {
  const { storage, notices, changes } = ledger()
  const main = entry({ sessionID: "main", kind: "main", active: false, routeSince: 1000, selectionID: "sel-main" })
  const worker = entry({
    sessionID: "worker", title: "Worker", kind: "running", active: true, routeSince: 1000,
    agent: "general", selectionID: "sel-worker",
  })

  assert.deepEqual(await notices.read(ROOT), { notice: null })
  assert.deepEqual(await notices.record(ROOT, main), { notice: null })
  assert.deepEqual(await notices.read(ROOT), { notice: null })
  assert.equal(changes.length, 0)
  assert.equal(storage.data.size, 1)
  assert.equal(storage.scans, 0)

  const recorded = await notices.record(ROOT, worker)
  const view = await notices.read(ROOT)
  assert.deepEqual(recorded, view)
  assert.equal(changes.length, 1)
  assert.equal(changes[0].projectSessionID, ROOT)
  assert.equal(view.notice.state, "ready")
  assert.equal(view.notice.revision, 1)
  assert.equal(view.notice.time, 1000)
  assert.equal(typeof view.notice.id, "string")
  assert.deepEqual(view.notice.items, [
    { sessionID: "main", title: "Main chat", kind: "main", toName: "New Model", billsPerUse: false },
    { sessionID: "worker", title: "Worker", kind: "running", toName: "New Model", billsPerUse: false },
  ])
  assert.equal(view.notice.keptCount, 0)
  assert.equal(view.notice.skippedCount, 0)
  for (const field of ["from", "to", "selectionID", "routeSince", "agent", "scope", "active"]) {
    assert.equal(Object.hasOwn(view.notice.items[0], field), false)
  }
  assert.equal(Object.hasOwn(view.notice, "startedAt"), false)

  const before = structuredClone(view)
  assert.deepEqual(await notices.record(ROOT, main), before)
  assert.deepEqual(await notices.record(ROOT, worker), before)
  assert.equal(changes.length, 1)
  assert.equal(storage.data.size, 1)
  assert.equal(storage.scans, 0)
})

test("distinct roles in one round coalesce in stable order; duplicates and older evidence stay quiet", async () => {
  const { storage, notices, changes } = ledger()
  const runA = entry({ sessionID: "run-a", title: "A", kind: "running", agent: "general", routeSince: 2000, selectionID: "sel-a" })
  const queueB = entry({ sessionID: "queue-b", title: "B", kind: "queued", agent: "explore", routeSince: 2400, selectionID: "sel-b" })
  const old = entry({ sessionID: "old-run", title: "Old", kind: "running", agent: "designer", routeSince: 500, selectionID: "sel-old" })
  const main = entry({ sessionID: "main", kind: "main", active: false, agent: "build", routeSince: 2100, selectionID: "sel-main" })

  const first = (await notices.record(ROOT, runA)).notice
  assert.equal(first.revision, 1)

  const second = (await notices.record(ROOT, queueB)).notice
  assert.equal(second.id, first.id)
  assert.equal(second.revision, 2)
  assert.deepEqual(second.items.map((item) => item.sessionID), ["run-a", "queue-b"])
  assert.equal(changes.length, 2)

  assert.deepEqual((await notices.record(ROOT, queueB)).notice, second)
  assert.equal((await notices.record(ROOT, old)).notice.revision, 2)
  assert.equal(changes.length, 2)

  const third = (await notices.record(ROOT, main)).notice
  assert.equal(third.id, first.id)
  assert.equal(third.revision, 3)
  assert.deepEqual(third.items.map((item) => item.sessionID), ["main", "run-a", "queue-b"])
  assert.equal(changes.length, 3)
  assert.equal(storage.data.size, 1)
  assert.equal(storage.scans, 0)
})

test("Group stays together while a newer same-role round splits and needs the exact revision", async () => {
  const { storage, notices, restoreCalls } = ledger()
  const groupA = entry({ sessionID: "run-a", kind: "running", agent: "general", routeSince: 3000, selectionID: "sel-a" })
  const first = (await notices.record(ROOT, groupA)).notice
  assert.equal(first.revision, 1)

  const newerB = entry({ sessionID: "run-b", title: "B", kind: "queued", agent: "general", routeSince: 3400, selectionID: "sel-b" })
  const split = (await notices.record(ROOT, newerB)).notice
  assert.notEqual(split.id, first.id)
  assert.equal(split.revision, 1)
  assert.equal(split.time, 3400)
  assert.deepEqual(split.items.map((item) => item.sessionID), ["run-b"])

  const oldTap = await notices.keep({ projectSessionID: ROOT, noticeID: first.id, revision: first.revision })
  assert.equal(oldTap.ok, false)
  assert.equal(oldTap.error, "notice_conflict")
  assert.equal(oldTap.notice.id, split.id)
  assert.equal(restoreCalls.length, 0)

  const main = entry({ sessionID: "main", kind: "main", active: false, agent: "build", routeSince: 3400, selectionID: "sel-main" })
  const grouped = (await notices.record(ROOT, main)).notice
  assert.equal(grouped.id, split.id)
  assert.equal(grouped.revision, 2)
  assert.deepEqual(grouped.items.map((item) => item.sessionID), ["main", "run-b"])

  const staleRevision = await notices.keep({ projectSessionID: ROOT, noticeID: grouped.id, revision: 1 })
  assert.equal(staleRevision.ok, false)
  assert.equal(staleRevision.error, "notice_conflict")
  assert.equal(staleRevision.notice.revision, 2)
  assert.equal(restoreCalls.length, 0)

  const kept = await notices.keep({ projectSessionID: ROOT, noticeID: grouped.id, revision: 2 })
  assert.equal(kept.ok, true)
  assert.equal(kept.notice.state, "kept")
  assert.equal(kept.notice.revision, 2)
  assert.deepEqual(restoreCalls.map((call) => call.item.sessionID), ["main", "run-b"])
  assert.equal(storage.data.size, 1)
})

test("a conflicting selection for one session supersedes the receipt and stops an old tap", async () => {
  const { notices, restoreCalls } = ledger()
  const original = entry({ sessionID: "run-a", kind: "running", agent: "general", routeSince: 4000, selectionID: "sel-1" })
  const first = (await notices.record(ROOT, original)).notice

  const changed = entry({
    sessionID: "run-a", kind: "running", agent: "general", routeSince: 4000, selectionID: "sel-2",
    to: { providerID: "fixture", id: "newer" }, toName: "Newest",
  })
  const second = (await notices.record(ROOT, changed)).notice
  assert.notEqual(second.id, first.id)
  assert.equal(second.revision, 1)
  assert.equal(second.items[0].toName, "Newest")

  const oldTap = await notices.keep({ projectSessionID: ROOT, noticeID: first.id, revision: 1 })
  assert.equal(oldTap.ok, false)
  assert.equal(restoreCalls.length, 0)

  const kept = await notices.keep({ projectSessionID: ROOT, noticeID: second.id, revision: 1 })
  assert.equal(kept.ok, true)
  assert.equal(restoreCalls.length, 1)
  assert.equal(restoreCalls[0].item.selectionID, "sel-2")
  assert.equal(restoreCalls[0].item.toName, "Newest")
})

test("an inactive main from a newer round waits in pending without hiding an older visible receipt", async () => {
  const { storage, notices, changes, restoreCalls } = ledger()
  const oldWorker = entry({ sessionID: "old-worker", kind: "running", agent: "general", routeSince: 5000, selectionID: "sel-old" })
  const oldView = (await notices.record(ROOT, oldWorker)).notice
  assert.equal(changes.length, 1)

  const newMain = entry({
    sessionID: "new-main", title: "New main", kind: "main", active: false, agent: "build",
    routeSince: 7000, selectionID: "sel-new-main", toName: "New",
  })
  const pending = await notices.record(ROOT, newMain)
  assert.deepEqual(pending.notice, oldView)
  assert.deepEqual((await notices.read(ROOT)).notice, oldView)
  assert.equal(changes.length, 1)
  assert.equal((await notices.record(ROOT, newMain)).notice.revision, 1)

  const older = entry({ sessionID: "older-worker", kind: "running", agent: "explore", routeSince: 4500, selectionID: "sel-older" })
  assert.deepEqual((await notices.record(ROOT, older)).notice, oldView)
  assert.equal(changes.length, 1)
  assert.equal(storage.data.size, 1)

  const newWorker = entry({ sessionID: "new-worker", title: "New worker", kind: "running", active: true, agent: "general", routeSince: 7400, selectionID: "sel-new-worker", toName: "New" })
  const confirmed = (await notices.record(ROOT, newWorker)).notice
  assert.notEqual(confirmed.id, oldView.id)
  assert.equal(confirmed.revision, 1)
  assert.equal(confirmed.time, 7000)
  assert.deepEqual(confirmed.items.map((item) => item.sessionID), ["new-main", "new-worker"])
  assert.equal(changes.length, 2)

  const oldTap = await notices.keep({ projectSessionID: ROOT, noticeID: oldView.id, revision: oldView.revision })
  assert.equal(oldTap.ok, false)
  assert.equal(restoreCalls.length, 0)
  assert.equal(storage.data.size, 1)
})

test("keep restores only the seen set once, then is idempotent across duplicate calls and a new lifecycle", async () => {
  const storage = memory()
  const firstRestore = recorder()
  const first = ledger({ storage, restore: firstRestore, now: () => 7777 })
  const main = entry({ sessionID: "main", kind: "main", routeSince: 6000, selectionID: "sel-main" })
  const runA = entry({ sessionID: "run-a", title: "A", kind: "running", agent: "general", routeSince: 6000, selectionID: "sel-a" })
  const queueB = entry({ sessionID: "queue-b", title: "B", kind: "queued", agent: "explore", routeSince: 6000, selectionID: "sel-b" })
  await first.notices.record(ROOT, main)
  await first.notices.record(ROOT, runA)
  const view = (await first.notices.record(ROOT, queueB)).notice
  assert.equal(view.revision, 3)
  assert.deepEqual(view.items.map((item) => item.sessionID), ["main", "run-a", "queue-b"])

  const stale = await first.notices.keep({ projectSessionID: ROOT, noticeID: view.id, revision: 2 })
  assert.equal(stale.ok, false)
  assert.equal(firstRestore.calls.length, 0)

  const kept = await first.notices.keep({ projectSessionID: ROOT, noticeID: view.id, revision: 3 })
  assert.equal(kept.ok, true)
  assert.equal(kept.notice.state, "kept")
  assert.equal(kept.notice.revision, 3)
  assert.equal(kept.notice.keptCount, 3)
  assert.equal(kept.notice.skippedCount, 0)
  assert.deepEqual(firstRestore.calls.map((call) => call.item.sessionID), ["main", "run-a", "queue-b"])
  assert.deepEqual(firstRestore.calls.map((call) => call.startedAt), [7777, 7777, 7777])
  assert.equal(firstRestore.calls[0].item.selectionID, "sel-main")
  assert.deepEqual(firstRestore.calls[0].item.to, { providerID: "fixture", id: "new" })

  const duplicate = await first.notices.keep({ projectSessionID: ROOT, noticeID: view.id, revision: 3 })
  assert.deepEqual(duplicate, kept)
  assert.equal(firstRestore.calls.length, 3)

  const secondRestore = recorder()
  const second = ledger({ storage, restore: secondRestore, now: () => 9999 })
  const afterRestart = await second.notices.read(ROOT)
  assert.deepEqual(afterRestart.notice, kept.notice)
  const restartedKeep = await second.notices.keep({ projectSessionID: ROOT, noticeID: view.id, revision: 3 })
  assert.deepEqual(restartedKeep, kept)
  assert.equal(secondRestore.calls.length, 0)
})

test("a partial failure persists progress, leaves the same revision usable, and resumes after a restart", async () => {
  const storage = memory()
  const firstRestore = recorder((item, _startedAt, call) => {
    if (item.sessionID === "run-a" && call === 2) throw new Error("network down")
    return "kept"
  })
  const first = ledger({ storage, restore: firstRestore, now: () => 800 })
  await first.notices.record(ROOT, entry({ sessionID: "main", kind: "main", routeSince: 8000, selectionID: "sel-main" }))
  await first.notices.record(ROOT, entry({ sessionID: "run-a", title: "A", kind: "running", agent: "general", routeSince: 8000, selectionID: "sel-a" }))
  const view = (await first.notices.record(ROOT, entry({ sessionID: "queue-b", title: "B", kind: "queued", agent: "explore", routeSince: 8000, selectionID: "sel-b" }))).notice
  assert.equal(view.revision, 3)

  const failed = await first.notices.keep({ projectSessionID: ROOT, noticeID: view.id, revision: 3 })
  assert.equal(failed.ok, false)
  assert.equal(failed.error, "restore_failed")
  assert.equal(failed.notice.state, "ready")
  assert.equal(failed.notice.revision, 3)
  assert.equal(failed.notice.keptCount, 1)
  assert.equal(failed.notice.skippedCount, 0)
  assert.deepEqual(failed.notice.items.map((item) => item.sessionID), ["main", "run-a", "queue-b"])
  assert.deepEqual(firstRestore.calls.map((call) => call.item.sessionID), ["main", "run-a"])
  assert.deepEqual(firstRestore.calls.map((call) => call.startedAt), [800, 800])
  assert.deepEqual((await first.notices.read(ROOT)).notice, failed.notice)

  const secondRestore = recorder()
  const second = ledger({ storage, restore: secondRestore, now: () => 9000 })
  assert.deepEqual((await second.notices.record(ROOT, entry({ sessionID: "too-late", kind: "running",
    agent: "general", routeSince: 8000, selectionID: "late" }))).notice, failed.notice, "an in-progress confirmed set must not grow")
  const resumed = await second.notices.keep({ projectSessionID: ROOT, noticeID: view.id, revision: 3 })
  assert.equal(resumed.ok, true)
  assert.equal(resumed.notice.state, "kept")
  assert.equal(resumed.notice.revision, 3)
  assert.equal(resumed.notice.keptCount, 3)
  assert.equal(resumed.notice.skippedCount, 0)
  assert.deepEqual(secondRestore.calls.map((call) => call.item.sessionID), ["run-a", "queue-b"])
  assert.deepEqual(secondRestore.calls.map((call) => call.startedAt), [800, 800])

  const thirdRestore = recorder()
  const third = ledger({ storage, restore: thirdRestore, now: () => 12000 })
  const duplicate = await third.notices.keep({ projectSessionID: ROOT, noticeID: view.id, revision: 3 })
  assert.deepEqual(duplicate, resumed)
  assert.equal(thirdRestore.calls.length, 0)
})

test("a stale item is skipped truthfully and never reported as kept", async () => {
  const { notices, restoreCalls } = ledger({ restore: recorder((item) => item.sessionID === "run-a" ? "stale" : "kept") })
  await notices.record(ROOT, entry({ sessionID: "main", kind: "main", routeSince: 1200, selectionID: "sel-main" }))
  const view = (await notices.record(ROOT, entry({ sessionID: "run-a", title: "A", kind: "running", agent: "general", routeSince: 1200, selectionID: "sel-a" }))).notice
  assert.equal(view.revision, 2)

  const result = await notices.keep({ projectSessionID: ROOT, noticeID: view.id, revision: 2 })
  assert.equal(result.ok, true)
  assert.equal(result.notice.state, "kept")
  assert.equal(result.notice.keptCount, 1)
  assert.equal(result.notice.skippedCount, 1)
  assert.equal(result.notice.revision, 2)
  assert.equal(restoreCalls.length, 2)

  const duplicate = await notices.keep({ projectSessionID: ROOT, noticeID: view.id, revision: 2 })
  assert.deepEqual(duplicate, result)
  assert.equal(restoreCalls.length, 2)
})

test("when every item is stale the receipt is superseded with zero kept", async () => {
  const { notices, restoreCalls } = ledger({ restore: recorder(async () => "stale") })
  const view = (await notices.record(ROOT, entry({ sessionID: "run-a", kind: "running", agent: "general", routeSince: 1300, selectionID: "sel-a" }))).notice

  const result = await notices.keep({ projectSessionID: ROOT, noticeID: view.id, revision: 1 })
  assert.equal(result.ok, true)
  assert.equal(result.notice.state, "superseded")
  assert.equal(result.notice.keptCount, 0)
  assert.equal(result.notice.skippedCount, 1)
  assert.equal(result.notice.items.length, 1)
  assert.equal(restoreCalls.length, 1)

  const duplicate = await notices.keep({ projectSessionID: ROOT, noticeID: view.id, revision: 1 })
  assert.deepEqual(duplicate, result)
  assert.equal(restoreCalls.length, 1)
})

test("recording during a restore neither blocks on its lock nor merges into the in-progress receipt", async () => {
  const storage = memory()
  let started
  let release
  const entered = new Promise((resolve) => { started = resolve })
  const gate = new Promise((resolve) => { release = resolve })
  const restore = recorder(async () => {
    started()
    await gate
    return "kept"
  })
  const completedWrites = []
  let writesDone = 0
  const originalSet = storage.set
  storage.set = async (key, value) => {
    await originalSet(key, value)
    writesDone++
  }
  const notices = createModelSettingsNotices({
    storage,
    restore: restore.restore,
    changed: async () => {
      completedWrites.push(writesDone)
      throw new Error("quiet RPC is down")
    },
    now: () => 4242,
  })
  const first = (await notices.record(ROOT, entry({ sessionID: "old-main", kind: "main", routeSince: 9000, selectionID: "sel-old" }))).notice
  assert.deepEqual(completedWrites, [1])

  const keeping = notices.keep({ projectSessionID: ROOT, noticeID: first.id, revision: 1 })
  await entered
  const incoming = entry({ sessionID: "new-worker", kind: "running", agent: "general", routeSince: 9500, selectionID: "sel-new" })
  const during = await within(notices.record(ROOT, incoming))
  assert.deepEqual(during.notice, first)
  assert.deepEqual((await notices.read(ROOT)).notice, first)
  assert.equal(restore.calls.length, 1)

  release()
  const finished = await keeping
  assert.equal(finished.ok, true)
  assert.equal(finished.notice.state, "kept")
  assert.equal(finished.notice.keptCount, 1)
  assert.deepEqual(finished.notice.items.map((item) => item.sessionID), ["old-main"])
  assert.ok(completedWrites.every((count, index) => count >= index + 1))
  assert.equal(storage.scans, 0)
})

test("remove clears only that root after a durable delete and invalidates only a visible removal", async () => {
  const storage = memory()
  const { notices, changes } = ledger({ storage })
  const otherRoot = "project-other"
  await notices.record(ROOT, entry({ sessionID: "run-a", kind: "running", agent: "general", routeSince: 1100, selectionID: "sel-a" }))
  await notices.record(otherRoot, entry({ sessionID: "run-b", kind: "running", agent: "general", routeSince: 1100, selectionID: "sel-b" }))
  assert.equal(storage.data.size, 2)
  assert.equal(changes.length, 2)

  assert.deepEqual(await notices.remove(ROOT), { notice: null })
  assert.deepEqual(await notices.read(ROOT), { notice: null })
  assert.equal((await notices.read(otherRoot)).notice.items[0].sessionID, "run-b")
  assert.equal(changes.length, 3)
  assert.equal(storage.data.size, 1)

  assert.deepEqual(await notices.remove(ROOT), { notice: null })
  assert.equal(changes.length, 3)
  assert.equal(storage.scans, 0)
})

test("all workers under the same role revision share a burst even when another role starts it", async () => {
  const { notices } = ledger()
  const first = (await notices.record(ROOT, entry({
    sessionID: "general-a", kind: "running", agent: "general", routeSince: 2000, selectionID: "sel-a",
  }))).notice
  await notices.record(ROOT, entry({
    sessionID: "explore-b", kind: "running", agent: "explore", routeSince: 2400, selectionID: "sel-b",
  }))
  const grouped = (await notices.record(ROOT, entry({
    sessionID: "explore-c", kind: "queued", agent: "explore", routeSince: 2400, selectionID: "sel-c",
  }))).notice
  assert.equal(grouped.id, first.id)
  assert.deepEqual(grouped.items.map(({ sessionID }) => sessionID), ["explore-b", "general-a", "explore-c"])
  assert.deepEqual((await notices.record(ROOT, entry({
    sessionID: "explore-obsolete", kind: "running", agent: "explore", routeSince: 2300, selectionID: "sel-old",
  }))).notice, grouped, "a late record for an older revision cannot replace the burst")
})

test("a newer settings round is not lost while the prior restore is in flight", async () => {
  let release
  let entered
  const started = new Promise((resolve) => { entered = resolve })
  const wait = new Promise((resolve) => { release = resolve })
  const restore = recorder(async () => {
    entered()
    await wait
    return "kept"
  })
  const { notices } = ledger({ restore })
  const general = (sessionID, routeSince) => entry({
    sessionID, routeSince, agent: "general", kind: "running", selectionID: "sel-" + sessionID,
  })
  await notices.record(ROOT, general("old-a", 2000))
  const old = (await notices.record(ROOT, general("old-b", 2000))).notice
  const pending = notices.keep({ projectSessionID: ROOT, noticeID: old.id, revision: old.revision })
  await within(started)
  let fresh
  try {
    fresh = (await within(notices.record(ROOT, general("new-c", 2100)))).notice
    assert.notEqual(fresh.id, old.id)
    assert.deepEqual(fresh.items.map(({ sessionID }) => sessionID), ["new-c"])
  } finally { release() }
  const outcome = await within(pending)
  assert.equal(outcome.ok, false)
  assert.equal(outcome.error, "notice_conflict")
  assert.deepEqual(outcome.notice, fresh)
  assert.deepEqual(restore.calls.map(({ item }) => item.sessionID), ["old-a"])
})

test("a deleted worker is removed from the actionable receipt without expanding a stale tap", async () => {
  const restore = recorder()
  const { notices } = ledger({ restore })
  await notices.record(ROOT, entry({ sessionID: "gone", kind: "running", selectionID: "gone-selection" }))
  const initial = (await notices.record(ROOT, entry({ sessionID: "live", kind: "running", selectionID: "live-selection" }))).notice
  const survivors = (await notices.read(ROOT, async (sessionID) => sessionID === "live")).notice
  assert.deepEqual(survivors.items.map(({ sessionID }) => sessionID), ["live"])
  assert.equal(survivors.revision, initial.revision + 1)
  assert.equal((await notices.keep({ projectSessionID: ROOT, noticeID: initial.id, revision: initial.revision })).error, "notice_conflict")
  assert.equal(restore.calls.length, 0)
  assert.deepEqual(await notices.read(ROOT, async () => false), { notice: null })
  assert.deepEqual(await notices.read(ROOT), { notice: null })
})