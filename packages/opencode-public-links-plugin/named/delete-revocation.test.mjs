import assert from "node:assert/strict"
import { createHash } from "node:crypto"
import { test } from "node:test"
import { namedDeleteRevocations, stopAfterNativeDelete } from "./producer.mjs"

const artifactID = "art_deleted"
const directory = "/test/owner"
const namespace = "44444444-4444-4444-4444-444444444444"
const generation = "319409e7-a1e0-400f-8012-5069793fabea"
const renewed = "a7b9f31e-6c5d-4e2f-9a8b-7c6d5e4f3a2b"
const release = "42260b6b-6a09-400b-8a24-b077e1e64d01"
const otherRelease = "91c2d3e4-f5a6-4b7c-8d9e-0f1a2b3c4d5e"
const version = "8f4e2a1c-2b3d-4e5f-9a0b-1c2d3e4f5a6b"
const otherVersion = "7e6d5c4b-3a2f-4e1d-9c8b-7a6f5e4d3c2b"
const newerVersion = "5c4b3a29-8176-4f5e-a4d3-c2b1a0f9e8d7"
const shareKey = createHash("sha256").update(JSON.stringify([namespace, artifactID])).digest("hex")

function fakeClock() {
  let time = 0
  const timers = new Map()
  return {
    now: () => time,
    set(fn, delay) {
      const id = Symbol()
      timers.set(id, { fn, at: time + delay })
      return id
    },
    clear(id) { timers.delete(id) },
    pending: () => timers.size,
    async tick(ms) {
      const end = time + ms
      for (;;) {
        const next = [...timers].filter(([, entry]) => entry.at <= end).sort((a, b) => a[1].at - b[1].at)[0]
        if (!next) break
        const [id, entry] = next
        timers.delete(id)
        time = entry.at
        await entry.fn()
      }
      time = end
    },
  }
}

function memoryStorage() {
  const values = new Map()
  return {
    values,
    storage: {
      get: async (key) => structuredClone(values.get(key)),
      set: async (key, value) => { values.set(key, structuredClone(value)) },
      remove: async (key) => { values.delete(key) },
      scan: async ({ prefix, after = "", limit }) => {
        const keys = [...values.keys()].filter(key => key.startsWith(prefix) && key > after).sort()
        return { entries: keys.slice(0, limit).map(key => ({ key, value: structuredClone(values.get(key)) })),
          next: keys.length > limit ? keys[limit - 1] : undefined }
      },
    },
  }
}

function fixture({ failState = false, failManage = false } = {}) {
  let share = { id: generation, release, version, url: "https://share.example.invalid/s/" + generation + "/",
    allowComments: false, recipients: [] }
  let present = false, stateDown = failState, manageDown = failManage, loseStopReply = false
  let nativeResults, onNative
  const calls = []
  const { storage, values } = memoryStorage()
  const presentValue = (id, scope) =>
    ({ data: { info: { id, provider: "local", visibility: "local" } }, location: { directory: scope } })
  const native = async (id, scope) => {
    calls.push({ op: "native", id, scope })
    await onNative?.({ id, scope })
    if (nativeResults?.length) return nativeResults.shift()
    return present ? presentValue(id, scope) : undefined
  }
  const authority = async (operation, key, payload) => {
    calls.push({ op: operation, key, input: payload })
    if (operation === "state") {
      if (stateDown) throw new Error("authority unavailable")
      if (!share) return {}
      return share.stopped ? { stoppedVersion: share.version }
        : { share: { id: share.id, release: share.release, version: share.version } }
    }
    if (operation === "manage") {
      if (manageDown) throw new Error("authority unavailable")
      if (!share || share.stopped || payload?.operation !== "stop" || payload.expectedVersion !== share.version)
        throw new Error("Sharing changed. Review it again before making changes.")
      share = { ...share, stopped: true }
      if (loseStopReply) { loseStopReply = false; throw new Error("reply lost") }
      return { stoppedVersion: share.version }
    }
    throw new Error("unexpected authority operation: " + operation)
  }
  return {
    artifactID, directory, namespace, shareKey, storage, values, native, authority, calls, presentValue,
    plan: { directory, namespace, native, authority },
    share: () => share,
    setShare: (next) => { share = next },
    setPresent: (next) => { present = next },
    setStateDown: (next) => { stateDown = next },
    setManageDown: (next) => { manageDown = next },
    setLoseStopReply: (next) => { loseStopReply = next },
    setNativeResults: (next) => { nativeResults = next },
    setOnNative: (next) => { onNative = next },
    revocations(clock = fakeClock()) {
      return namedDeleteRevocations({ storage, namespace, directory, native, authority, clock })
    },
    pending(id = artifactID) {
      return [...values.entries()].filter(([key, value]) =>
        key.startsWith(`named:delete:${namespace}:`) && value?.artifactID === id)
    },
  }
}

function closeDeleted(f, revocations) {
  return stopAfterNativeDelete({ ...f.plan, revocations }, artifactID)
}

test("a transient authority outage keeps the deletion durable and a retry closes the exact share", async (t) => {
  const f = fixture({ failState: true })
  const revocations = f.revocations()
  t.after(() => revocations.dispose())
  await assert.rejects(closeDeleted(f, revocations), /unavailable/)
  assert.notEqual(f.share().stopped, true)
  assert.equal(f.pending().length, 1)
  assert.equal(f.calls.some(call => call.op === "manage"), false)

  f.setStateDown(false)
  await revocations.reconcile()
  assert.equal(f.share().stopped, true)
  assert.deepEqual(f.calls.filter(call => call.op === "manage").map(call => [call.key, call.input]),
    [[shareKey, { operation: "stop", expectedVersion: version }]])
  assert.equal(f.pending().length, 0)
})

test("an interrupted retry after restart closes the link from durable state", async (t) => {
  const f = fixture({ failManage: true })
  const first = f.revocations()
  t.after(() => first.dispose())
  await assert.rejects(closeDeleted(f, first), /unavailable/)
  assert.equal(f.pending().length, 1)
  first.dispose()

  const beforeRestart = f.calls.length
  f.setManageDown(false)
  const clock = fakeClock()
  const restarted = f.revocations(clock)
  t.after(() => restarted.dispose())
  restarted.start()
  await clock.tick(1_000)
  assert.equal(f.share().stopped, true)
  assert.equal(f.pending().length, 0)
  assert.deepEqual(f.calls.slice(beforeRestart).filter(call => call.op === "manage").map(call => call.input),
    [{ operation: "stop", expectedVersion: version }])
})

test("a restart closes the deleted artifact's link after an outage without a receipt", async (t) => {
  const f = fixture({ failState: true })
  const first = f.revocations()
  t.after(() => first.dispose())
  await assert.rejects(closeDeleted(f, first), /unavailable/)
  first.dispose()

  f.setStateDown(false)
  const restarted = f.revocations()
  t.after(() => restarted.dispose())
  await restarted.reconcile()
  assert.equal(f.share().stopped, true)
  assert.equal(f.pending().length, 0)
})

test("a retry closes a newer share generation of the same deleted artifact", async (t) => {
  const f = fixture({ failManage: true })
  const revocations = f.revocations()
  t.after(() => revocations.dispose())
  await assert.rejects(closeDeleted(f, revocations), /unavailable/)
  assert.equal(f.pending().length, 1)

  f.setManageDown(false)
  f.setShare({ id: renewed, release: otherRelease, version: otherVersion,
    url: "https://share.example.invalid/s/" + renewed + "/", allowComments: false, recipients: [] })
  await revocations.reconcile()
  assert.equal(f.share().id, renewed)
  assert.equal(f.share().stopped, true)
  assert.equal(f.pending().length, 0)
})

test("a retry stops the upload that finished for the deleted artifact", async (t) => {
  const f = fixture({ failManage: true })
  const revocations = f.revocations()
  t.after(() => revocations.dispose())
  await assert.rejects(closeDeleted(f, revocations), /unavailable/)
  assert.equal(f.pending().length, 1)

  f.setManageDown(false)
  f.setShare({ ...f.share(), release: otherRelease, version: newerVersion })
  await revocations.reconcile()
  assert.equal(f.share().id, generation)
  assert.equal(f.share().release, otherRelease)
  assert.equal(f.share().stopped, true)
  assert.deepEqual(f.calls.filter(call => call.op === "manage").at(-1),
    { op: "manage", key: shareKey, input: { operation: "stop", expectedVersion: newerVersion } })
  assert.equal(f.pending().length, 0)
})

test("the same exact release still stops after its comments or recipients version changed", async (t) => {
  const f = fixture({ failManage: true })
  const revocations = f.revocations()
  t.after(() => revocations.dispose())
  await assert.rejects(closeDeleted(f, revocations), /unavailable/)

  f.setManageDown(false)
  f.setShare({ ...f.share(), version: otherVersion, allowComments: true })
  await revocations.reconcile()
  assert.equal(f.share().stopped, true)
  assert.equal(f.pending().length, 0)
  assert.deepEqual(f.calls.filter(call => call.op === "manage").at(-1).input,
    { operation: "stop", expectedVersion: otherVersion })
})

test("a recreated artifact is left alone and clears an interrupted deletion retry", async (t) => {
  const f = fixture({ failManage: true })
  const revocations = f.revocations()
  t.after(() => revocations.dispose())
  await assert.rejects(closeDeleted(f, revocations), /unavailable/)
  f.setManageDown(false)
  f.setPresent(true)
  f.setShare({ id: renewed, release: otherRelease, version: otherVersion,
    url: "https://share.example.invalid/s/" + renewed + "/", allowComments: false, recipients: [] })
  const calls = f.calls.length
  await revocations.reconcile()
  assert.equal(f.share().stopped, undefined)
  assert.equal(f.calls.slice(calls).some(call => call.op === "state" || call.op === "manage"), false)
  assert.equal(f.pending().length, 0)
})

test("a source recreated after the first lookup is rechecked before the stop", async (t) => {
  const f = fixture({ failState: true })
  const revocations = f.revocations()
  t.after(() => revocations.dispose())
  await assert.rejects(closeDeleted(f, revocations), /unavailable/)
  f.setStateDown(false)
  const nativeBefore = f.calls.filter(call => call.op === "native").length
  f.setNativeResults([undefined, f.presentValue(artifactID, directory)])
  const manageBefore = f.calls.filter(call => call.op === "manage").length
  await revocations.reconcile()
  assert.equal(f.share().stopped, undefined, "the recreated source's link was left alone")
  assert.equal(f.calls.filter(call => call.op === "manage").length, manageBefore)
  assert.equal(f.calls.filter(call => call.op === "native").length, nativeBefore + 2)
  assert.equal(f.pending().length, 0)
})

test("a lost stop reply is settled by a later read without stopping again", async (t) => {
  const f = fixture({ failManage: true })
  const revocations = f.revocations()
  t.after(() => revocations.dispose())
  await assert.rejects(closeDeleted(f, revocations), /unavailable/)
  f.setManageDown(false)
  f.setLoseStopReply(true)
  const before = f.calls.filter(call => call.op === "manage").length
  await assert.rejects(revocations.reconcile(), /reply lost/)
  assert.equal(f.share().stopped, true)
  assert.equal(f.pending().length, 1)
  assert.equal(f.calls.filter(call => call.op === "manage").length, before + 1)
  await revocations.reconcile()
  assert.equal(f.pending().length, 0)
  assert.equal(f.calls.filter(call => call.op === "manage").length, before + 1)
})

test("a stale stop is refused and retries against a new authority version", async (t) => {
  const f = fixture()
  const revocations = f.revocations()
  t.after(() => revocations.dispose())
  let lookups = 0
  f.setOnNative(() => {
    if (++lookups === 2) f.setShare({ ...f.share(), release: otherRelease, version: newerVersion })
  })
  await assert.rejects(closeDeleted(f, revocations), /Sharing changed/)
  assert.equal(f.share().stopped, undefined)
  assert.equal(f.pending().length, 1)
  await revocations.reconcile()
  assert.equal(f.share().stopped, true)
  assert.equal(f.pending().length, 0)
  assert.deepEqual(f.calls.filter(call => call.op === "manage").map(call => [call.key, call.input.expectedVersion]),
    [[shareKey, version], [shareKey, newerVersion]])
})

test("a competing fresh pending record is never cleared by an older failed attempt", async (t) => {
  const f = fixture({ failState: true })
  const revocations = f.revocations()
  t.after(() => revocations.dispose())
  await assert.rejects(closeDeleted(f, revocations), /unavailable/)
  const [[storageKey, original]] = f.pending()
  assert.ok(original.token)
  f.setStateDown(false)
  const freshToken = "11111111-2222-4333-8444-555555555555"
  const fresh = { ...original, token: freshToken }
  let replaced = false
  f.setOnNative(async () => {
    if (replaced) return
    replaced = true
    f.values.set(storageKey, structuredClone(fresh))
  })
  f.setNativeResults([f.presentValue(artifactID, directory)])
  await assert.rejects(revocations.reconcile(), /still pending/)
  assert.equal(replaced, true)
  assert.deepEqual(f.values.get(storageKey), fresh, "the competing fresh record survived")
  assert.equal(f.pending().length, 1)
})

test("pending records past a scan page limit are all reached even when earlier ones fail", async (t) => {
  const count = 550
  const f = fixture({ failState: true })
  const revocations = f.revocations()
  t.after(() => revocations.dispose())
  for (let index = 0; index < count; index++) {
    const id = "art_batch_" + index
    await assert.rejects(revocations.closeAfterNativeDelete(id), /unavailable/)
  }
  const statesBefore = f.calls.filter(call => call.op === "state").length
  const nativesBefore = f.calls.filter(call => call.op === "native").length
  await assert.rejects(revocations.reconcile(), /unavailable/)
  assert.equal(f.calls.filter(call => call.op === "state").length - statesBefore, count)
  assert.equal(f.calls.filter(call => call.op === "native").length - nativesBefore, count)
})
