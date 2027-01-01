import assert from "node:assert/strict"
import { webcrypto } from "node:crypto"
import test from "node:test"
import { runInNewContext } from "node:vm"
import { guestCommentStore } from "./guest-comment-store.mjs"

const release = "3c8d05f9-f666-4e89-b711-499c05f64718"
const nextRelease = "ac67e6ca-dff9-4666-a44e-2e7d0bd1ed29"
const createdAt = "2026-12-30T21:00:00.000Z"
const current = { status: "current", commentID: "42", revision: 1, createdAt }
const deleted = { status: "deleted", commentID: "42", revision: 2 }
const anchor = { x: 0.25, y: 0.75, width: 400, height: 200, label: "A heading" }
const storageError = /comment storage/i
const acknowledgementError = /comment response/i

function fixture() {
  const values = new Map()
  let tick = 1000, generated = 0, randomCalls = 0, reject
  const crypto = {
    randomUUID() {
      return `7e9c3000-216a-49df-8bc5-${String(++generated).padStart(12, "0")}`
    },
    getRandomValues(bytes) {
      assert.equal(bytes.length, 32)
      return bytes.fill(++randomCalls === 1 ? 0xab : 0xcd)
    },
  }
  const storage = {
    get length() { return values.size },
    key: (index) => [...values.keys()][index] ?? null,
    getItem(key) {
      if (reject === "read") throw new Error("underlying sensitive details")
      if (reject === "readback") {
        reject = undefined
        throw new Error("underlying sensitive details")
      }
      return values.get(key) ?? null
    },
    setItem(key, value) {
      if (reject === "write") throw new Error(value)
      if (reject === "drop") return
      values.set(key, value)
      if (reject === "after write") reject = "readback"
    },
    removeItem(key) {
      if (reject === "remove") throw new Error(values.get(key))
      values.delete(key)
      if (reject === "after remove") reject = "readback"
    },
  }
  const queues = new Map()
  const locks = {
    request(name, run) {
      const queued = (queues.get(name) ?? Promise.resolve()).then(run)
      queues.set(name, queued.catch(() => {}))
      return queued
    },
  }
  // Like the shells, instantiate the serialized source, not its module closure.
  const factory = runInNewContext(`(${guestCommentStore})`, { navigator: { locks } })
  return {
    values, storage, crypto,
    store: (prefix = "public:share:viewer") => guestCommentStore(prefix, storage, crypto, () => tick),
    tab: (prefix = "public:share:viewer") => factory(prefix, storage, crypto, () => tick),
    at: (time) => { tick = time },
    reject: (mode) => { reject = mode },
    calls: () => randomCalls,
  }
}

function posted(store) {
  const entry = store.stageCreate({ text: "First version", anchor, release })
  return store.confirm(entry.key, entry.pending.operationID, current)
}

test("create persists its receipt and exact attempted payload before it returns them to a sender", () => {
  const f = fixture()
  const store = f.store()
  const entry = store.stageCreate({ text: "Before a POST", anchor, release })
  const bytes = [...f.values.values()][0]
  assert.deepEqual(JSON.parse(bytes), {
    key: entry.key, receipt: "ab".repeat(32), release, text: "Before a POST", anchor,
    pending: { operation: "create", operationID: entry.key, release, text: "Before a POST", anchor },
  })

  const afterReload = f.store()
  afterReload.fail(entry.key, entry.pending.operationID, { retryable: true })
  const replay = afterReload.get(entry.key)
  assert.deepEqual(replay, entry)
  assert.equal([...f.values.values()][0], bytes)
  assert.equal(f.calls(), 1)
})

test("receipt generation uses real Web Crypto and produces lowercase 256-bit hex", () => {
  const { storage } = fixture()
  const store = guestCommentStore("public:viewer", storage, webcrypto)
  assert.match(store.stageCreate({ text: "Test", release }).receipt, /^[a-f0-9]{64}$/)
})

test("bad anchor dimensions and failed staging writes never release an attempt", () => {
  const f = fixture()
  const store = f.store()
  assert.throws(() => store.stageCreate({ text: "Comment", anchor: { ...anchor, width: 0 }, release }))
  assert.equal(f.calls(), 0)
  for (const failure of ["write", "drop", "after write", "read"]) {
    f.reject(failure)
    assert.throws(() => store.stageCreate({ text: "Comment", release }), storageError)
    assert.equal(f.values.size, 0)
  }
})

test("precise anchors are stored whole and only as a complete group", () => {
  const f = fixture()
  const store = f.store()
  const precise = { x: 0.25, y: 0.75, width: 400, height: 200, path: "3/1:button", dx: 0.25, dy: 0.5, signature: "0123456789abcdef" }
  const entry = store.stageCreate({ text: "Precise", anchor: precise, release })
  const row = store.get(entry.key)
  assert.deepEqual(row.anchor, precise)
  assert.deepEqual(store.get(entry.key).anchor, precise)
  assert.deepEqual(store.stageCreate({ text: "Old", anchor, release }).anchor, anchor)
  for (const bad of [
    { ...precise, dx: undefined }, { ...precise, path: undefined }, { ...precise, signature: "" },
    { ...precise, dx: 1.2 }, { ...precise, dy: -0.1 }, { ...precise, path: "not a path" },
    { ...precise, signature: "x".repeat(161) }, { ...precise, extra: 1 },
  ]) {
    const value = Object.fromEntries(Object.entries(bad).filter(([, item]) => item !== undefined))
    assert.throws(() => store.stageCreate({ text: "Bad", anchor: value, release }))
  }
})

test("a lost edit or failed acknowledgement write leaves the exact edit and original visible text", () => {
  const f = fixture()
  const store = f.store()
  const entry = posted(store)
  const edited = store.stageEdit(entry.key, { text: "Second version", release: nextRelease })
  const attempt = { operation: "edit", operationID: edited.pending.operationID, release: nextRelease,
    expectedRevision: 1, text: "Second version" }
  assert.deepEqual(edited.pending, attempt)
  assert.notEqual(attempt.operationID, entry.key)
  assert.equal(edited.text, "First version")

  const answer = { ...current, revision: 2 }
  f.reject("after write")
  assert.throws(() => store.confirm(entry.key, attempt.operationID, answer), storageError)
  const afterReload = f.store()
  afterReload.fail(entry.key, attempt.operationID, { retryable: true })
  for (const input of [{ text: "Changed retry", release: nextRelease }, { text: "Second version", release }]) {
    assert.throws(() => afterReload.stageEdit(entry.key, input))
    assert.deepEqual(afterReload.get(entry.key), edited)
  }
  assert.deepEqual(afterReload.stageEdit(entry.key, { text: "Second version", release: nextRelease }), edited)
  const confirmed = afterReload.confirm(entry.key, attempt.operationID, answer)
  assert.deepEqual(confirmed, { ...entry, revision: 2, text: "Second version" })
  assert.equal(f.calls(), 1)
})

test("invalid, mismatched or stale acknowledgements cannot finalize an entry", () => {
  const f = fixture()
  const store = f.store()
  const create = store.stageCreate({ text: "First version", release })
  for (const answer of [{}, { ...current, status: "deleted" }, { ...current, commentID: 42 },
    { ...current, commentID: "042" }, { ...current, commentID: "0" }, { ...current, revision: 2 },
    { ...current, revision: 1.1 }, { ...current, createdAt: "2026-02-30T21:00:00.000Z" },
    { ...current, receipt: create.receipt }]) {
    assert.throws(() => store.confirm(create.key, create.pending.operationID, answer), acknowledgementError)
    assert.deepEqual(store.get(create.key), create)
  }
  store.confirm(create.key, create.pending.operationID, current)
  const edit = store.stageEdit(create.key, { text: "Edited", release })
  for (const answer of [{ ...current, revision: 3 }, { ...current, commentID: "43", revision: 2 },
    { ...current, createdAt: "2026-12-30T21:00:01.000Z", revision: 2 }]) {
    assert.throws(() => store.confirm(create.key, edit.pending.operationID, answer), acknowledgementError)
  }
  assert.throws(() => store.confirm(create.key, create.pending.operationID, { ...current, revision: 2 }), acknowledgementError)
  assert.deepEqual(store.get(create.key), edit)
})

test("Undo is available for 6500 milliseconds and stops once delivery starts", () => {
  const f = fixture()
  const store = f.store()
  const entry = posted(store)
  const first = store.stageDelete(entry.key, { release })
  assert.equal(first.pending.dueAt, 7500)
  f.at(7499)
  assert.deepEqual(store.undoDelete(entry.key), entry)

  const second = store.stageDelete(entry.key, { release })
  f.at(second.pending.dueAt)
  assert.equal(store.undoDelete(entry.key), undefined)
  assert.equal(store.markDeleteSending(entry.key, first.pending.operationID), undefined)
  assert.equal(store.markDeleteSending(entry.key, second.pending.operationID).pending.sending, true)
  assert.equal(store.markDeleteSending(entry.key, second.pending.operationID), undefined)

  const other = posted(store)
  const early = store.stageDelete(other.key, { release })
  assert.equal(store.markDeleteSending(other.key, early.pending.operationID).pending.sending, true)
  assert.equal(store.undoDelete(other.key), undefined, "page leave commits before the timer")
})

test("wrong delete acknowledgement does not remove the entry, even after a failed remove readback", () => {
  const f = fixture()
  const store = f.store()
  const entry = posted(store)
  const { pending } = store.stageDelete(entry.key, { release })
  assert.throws(() => store.confirm(entry.key, pending.operationID, deleted), acknowledgementError,
    "not sent yet")
  const sending = store.markDeleteSending(entry.key, pending.operationID)
  for (const answer of [{ ...deleted, commentID: "43" }, { ...deleted, revision: 1 }, { ...deleted, revision: 3 },
    { ...deleted, createdAt }, { ...deleted, receipt: entry.receipt }]) {
    assert.throws(() => store.confirm(entry.key, pending.operationID, answer), acknowledgementError)
    assert.deepEqual(store.get(entry.key), sending)
  }
  for (const failure of ["remove", "after remove"]) {
    f.reject(failure)
    assert.throws(() => store.confirm(entry.key, pending.operationID, deleted), storageError)
    assert.deepEqual(store.get(entry.key), sending)
  }
  assert.equal(store.confirm(entry.key, pending.operationID, deleted), true)
  assert.equal(store.get(entry.key), undefined)
})

test("a reverified delete 404 clears only the exact delivered pending delete", () => {
  const store = fixture().store()
  const create = store.stageCreate({ text: "Not posted yet", release })
  const entry = posted(store)
  const other = posted(store)
  const edit = store.stageEdit(other.key, { text: "Edited", release })
  const { pending } = store.stageDelete(entry.key, { release })
  for (const [key, operationID] of [[create.key, create.key], [edit.key, edit.pending.operationID],
    [entry.key, pending.operationID]]) {
    assert.throws(() => store.confirmAbsent(key, operationID), acknowledgementError)
  }
  store.markDeleteSending(entry.key, pending.operationID)
  assert.throws(() => store.confirmAbsent(entry.key, entry.key), acknowledgementError)
  assert.equal(store.confirmAbsent(entry.key, pending.operationID), true)
  assert.equal(store.get(entry.key), undefined)
  assert.deepEqual(store.get(create.key), create)
  assert.deepEqual(store.get(edit.key), edit)
})

test("only one next verified visit can claim an automatic retry, even with competing tabs", async () => {
  const f = fixture()
  const firstVisit = f.tab()
  const entry = posted(firstVisit)
  const { pending } = firstVisit.stageDelete(entry.key, { release: nextRelease })
  firstVisit.markDeleteSending(entry.key, pending.operationID)
  firstVisit.fail(entry.key, pending.operationID, { retryable: true })
  assert.equal(firstVisit.get(entry.key).pending.failed, true)
  assert.equal(await firstVisit.takeDeleteRetry(entry.key), undefined)

  const secondVisit = f.tab(), thirdVisit = f.tab()
  const claims = await Promise.all([secondVisit.takeDeleteRetry(entry.key), thirdVisit.takeDeleteRetry(entry.key)])
  const [retry] = claims.filter(Boolean)
  assert.equal(claims.filter(Boolean).length, 1)
  assert.equal(retry.pending.operationID, pending.operationID)
  assert.equal(retry.pending.release, nextRelease)
  assert.equal(retry.pending.expectedRevision, 1)
  assert.equal(retry.receipt, entry.receipt)
  secondVisit.fail(entry.key, retry.pending.operationID, { retryable: true })
  assert.equal(await f.tab().takeDeleteRetry(entry.key), undefined)
  assert.equal(f.tab().get(entry.key).pending.failed, true)
})

test("a lost reply or expired undelivered intent stays recoverable without making an early delete", async () => {
  const f = fixture()
  const store = f.tab()
  const expired = posted(store), lost = posted(store)
  const a = store.stageDelete(expired.key, { release }), b = store.stageDelete(lost.key, { release })
  store.markDeleteSending(lost.key, b.pending.operationID)

  const reloaded = f.tab()
  assert.equal(await reloaded.takeDeleteRetry(expired.key), undefined)
  assert.equal((await reloaded.takeDeleteRetry(lost.key)).pending.operationID, b.pending.operationID)
  f.at(a.pending.dueAt)
  assert.equal(await store.takeDeleteRetry(expired.key), undefined, "the staging visit still owns normal delivery")
  assert.equal((await reloaded.takeDeleteRetry(expired.key)).pending.operationID, a.pending.operationID)
  assert.equal(await f.tab().takeDeleteRetry(expired.key), undefined)
})

test("a stale tab overwriting delivery state does not restore the spent retry allowance", async () => {
  const f = fixture()
  const store = f.tab()
  const entry = posted(store)
  const { pending } = store.stageDelete(entry.key, { release })
  store.markDeleteSending(entry.key, pending.operationID)
  store.fail(entry.key, pending.operationID, { retryable: true })
  const [[key, stale]] = f.values
  assert.ok(await f.tab().takeDeleteRetry(entry.key))
  f.values.set(key, stale)
  assert.equal(await f.tab().takeDeleteRetry(entry.key), undefined)
})

test("manual retry only restarts the Undo window, and Undo retains the uncertain delivery", async () => {
  const f = fixture()
  const store = f.tab()
  const entry = posted(store)
  const first = store.stageDelete(entry.key, { release })
  store.markDeleteSending(entry.key, first.pending.operationID)
  store.fail(entry.key, first.pending.operationID, { retryable: true })
  await f.tab().takeDeleteRetry(entry.key)
  store.fail(entry.key, first.pending.operationID, { retryable: true })

  f.at(8500)
  assert.throws(() => store.stageDelete(entry.key, { release: nextRelease }))
  const retried = store.stageDelete(entry.key, { release })
  assert.equal(retried.pending.dueAt, 15_000)
  assert.equal(retried.pending.operationID, first.pending.operationID)
  assert.equal(retried.pending.expectedRevision, first.pending.expectedRevision)
  const visible = store.undoDelete(entry.key)
  assert.equal(visible.pending.failed, true)
  assert.equal(visible.pending.operationID, first.pending.operationID)
  assert.equal(await f.tab().takeDeleteRetry(entry.key), undefined)
})

test("non-retryable failures and a browser without a lock cannot claim an automatic retry", async () => {
  const f = fixture()
  const store = f.tab()
  const entry = posted(store)
  const { pending } = store.stageDelete(entry.key, { release })
  store.markDeleteSending(entry.key, pending.operationID)
  store.fail(entry.key, pending.operationID, { retryable: false })
  assert.equal(await f.tab().takeDeleteRetry(entry.key), undefined)

  // Without a lock, do not fall back to a racy cross-tab claim.
  const other = posted(store)
  const next = store.stageDelete(other.key, { release })
  store.markDeleteSending(other.key, next.pending.operationID)
  store.fail(other.key, next.pending.operationID, { retryable: true })
  const fallback = runInNewContext(`(${guestCommentStore})`)("public:share:viewer", f.storage, f.crypto)
  assert.equal(await fallback.takeDeleteRetry(other.key), undefined)
  assert.equal(f.tab().get(other.key).pending.failed, true)
})

test("distinct tabs append independent records and viewer namespaces do not overlap", () => {
  const f = fixture()
  const one = f.store("named:share:view"), two = f.store("named:share:view")
  const nearby = f.store("named:share:view:other")
  const alpha = one.stageCreate({ text: "First tab", release })
  const beta = two.stageCreate({ text: "Second tab", release })
  const gamma = nearby.stageCreate({ text: "Other viewer", release })
  one.confirm(alpha.key, alpha.pending.operationID, current)
  assert.deepEqual(two.list().map(({ text }) => text).sort(), ["First tab", "Second tab"])
  assert.deepEqual(two.get(beta.key), beta)
  assert.equal(two.get(gamma.key), undefined)
  assert.equal(nearby.get(alpha.key), undefined)
  assert.deepEqual(nearby.list(), [gamma])
})

test("creation release provenance survives confirmation and gates absent-delete finalization", () => {
  const f = fixture()
  const store = f.store()
  const entry = store.stageCreate({ text: "Provenance", release })
  assert.equal(entry.release, release)
  const confirmed = store.confirm(entry.key, entry.pending.operationID, current)
  assert.equal(confirmed.release, release)
  const edit = store.stageEdit(entry.key, { text: "Edited provenance", release })
  const edited = store.confirm(entry.key, edit.pending.operationID, { ...current, revision: 2 })
  assert.equal(edited.release, release)

  const mismatched = store.stageDelete(entry.key, { release: nextRelease })
  assert.equal(mismatched.release, release)
  store.markDeleteSending(entry.key, mismatched.pending.operationID)
  assert.throws(() => store.confirmAbsent(entry.key, mismatched.pending.operationID), acknowledgementError)
  const afterAbsentFailure = store.get(entry.key)
  assert.equal(afterAbsentFailure.pending.sending, true)
  assert.equal(afterAbsentFailure.pending.release, nextRelease)
  assert.equal(afterAbsentFailure.release, release)

  const legacyKey = "8e9c3000-216a-49df-8bc5-000000000099"
  const legacy = { key: legacyKey, receipt: "cd".repeat(32), text: "Older unproven row",
    commentID: "43", revision: 1, createdAt }
  f.values.set(`unbound:guest-comments:${JSON.stringify("public:share:viewer")}:${legacyKey}`, JSON.stringify(legacy))
  assert.deepEqual(store.get(legacyKey), legacy)
  assert.ok(store.list().some(row => row.key === legacyKey && row.release === undefined))
  const legacyDelete = store.stageDelete(legacyKey, { release })
  store.markDeleteSending(legacyKey, legacyDelete.pending.operationID)
  assert.throws(() => store.confirmAbsent(legacyKey, legacyDelete.pending.operationID), acknowledgementError)
  assert.equal(store.get(legacyKey).pending.sending, true)
})

test("malformed storage fails closed without clearing valid or unrelated records", () => {
  const f = fixture()
  const good = posted(f.store())
  const victim = f.store().stageCreate({ text: "Corrupt me", release })
  const other = f.store("named:other").stageCreate({ text: "Keep me", release })
  const [key] = [...f.values].find(([, value]) => JSON.parse(value).key === victim.key)
  for (const malformed of ["{", JSON.stringify({ ...victim, receipt: "leaked-details" }),
    JSON.stringify({ ...victim, release: 7 }),
    JSON.stringify({ ...victim, pending: { ...victim.pending, text: "Different attempted text" } }),
    JSON.stringify({ ...victim, pending: { ...victim.pending, release: nextRelease } }),
    JSON.stringify({ ...victim, key: good.key }),
  ]) {
    f.values.set(key, malformed)
    assert.equal(f.store().get(victim.key), undefined)
    assert.deepEqual(f.store().list(), [good])
    assert.deepEqual(f.store("named:other").get(other.key), other)
    assert.equal(f.values.get(key), malformed)
  }
  f.reject("read")
  assert.throws(() => f.store().list(), storageError)
  assert.equal(f.values.size, 3)
})

test("holding an expired unsent delete marks only that operation failed without changing its nonce", () => {
  const f = fixture()
  const store = f.store()
  const entry = posted(store)
  const staged = store.stageDelete(entry.key, { release })
  assert.deepEqual(store.fail(entry.key, staged.pending.operationID, { retryable: true }), staged,
    "an unsent delete before its deadline is not failed yet")
  f.at(staged.pending.dueAt)
  const held = store.fail(entry.key, staged.pending.operationID, { retryable: true })
  assert.equal(held.pending.failed, true)
  assert.equal(held.pending.retryable, true)
  assert.equal(held.pending.sending, undefined)
  assert.equal(held.pending.operationID, staged.pending.operationID)
  assert.equal(held.pending.dueAt, staged.pending.dueAt)
  assert.equal(held.receipt, staged.receipt)
  assert.equal(held.release, staged.release)
  assert.equal(store.fail(entry.key, "99999999-9999-4999-8999-999999999999", { retryable: true }), undefined)
  assert.deepEqual(store.get(entry.key), held)
})

test("delete suspends a pending edit, restores it on undo or refusal, and a stale 409 wait for a second delete", () => {
  const f = fixture()
  const store = f.store()
  const entry = posted(store)
  const edit = store.stageEdit(entry.key, { text: "Pending edit", release })
  const staged = store.stageDelete(entry.key, { release })
  assert.equal(staged.pending.operation, "delete")
  assert.equal(staged.pending.expectedRevision, 1)
  assert.deepEqual(staged.suspended, edit.pending)
  const undone = store.undoDelete(entry.key)
  assert.equal(undone.pending.operation, "edit")
  assert.equal(undone.pending.operationID, edit.pending.operationID)
  assert.equal(undone.pending.text, "Pending edit")
  assert.equal(undone.suspended, undefined)

  const second = store.stageDelete(entry.key, { release })
  store.markDeleteSending(entry.key, second.pending.operationID)
  const refused = store.refuseDelete(entry.key, second.pending.operationID, { retryable: false })
  assert.equal(refused.pending.operation, "edit")
  assert.equal(refused.pending.operationID, edit.pending.operationID)
  assert.equal(refused.pending.text, "Pending edit")

  const third = store.stageDelete(entry.key, { release })
  assert.equal(third.suspended.operationID, edit.pending.operationID)
  store.markDeleteSending(entry.key, third.pending.operationID)
  const conflict = store.refuseDelete(entry.key, third.pending.operationID, { retryable: false, revision: 2 })
  assert.equal(conflict.conflictRevision, 2)
  assert.equal(conflict.pending.operation, "edit")
  assert.equal(conflict.pending.operationID, edit.pending.operationID)

  const deliberate = store.stageDelete(entry.key, { release })
  assert.equal(deliberate.pending.expectedRevision, 2)
  assert.match(deliberate.pending.operationID, /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/)
  store.markDeleteSending(entry.key, deliberate.pending.operationID)
  assert.equal(store.confirm(entry.key, deliberate.pending.operationID,
    { status: "deleted", commentID: "42", revision: 3 }), true)
  assert.equal(store.get(entry.key), undefined)
})

test("a stale delete conflict without a suspended edit waits for a deliberate retry with the new known revision", () => {
  const f = fixture()
  const store = f.store()
  const entry = posted(store)
  const first = store.stageDelete(entry.key, { release })
  store.markDeleteSending(entry.key, first.pending.operationID)
  const conflict = store.refuseDelete(entry.key, first.pending.operationID, { retryable: false, revision: 2 })
  assert.equal(conflict.conflictRevision, 2)
  assert.equal(conflict.pending.operation, "delete")
  assert.equal(conflict.pending.expectedRevision, 2)
  assert.equal(conflict.pending.failed, true)
  assert.equal(conflict.pending.retryable, false)
  const second = store.stageDelete(entry.key, { release })
  assert.equal(second.pending.expectedRevision, 2)
  assert.equal(second.pending.operationID, first.pending.operationID)
  store.markDeleteSending(entry.key, second.pending.operationID)
  assert.equal(store.confirm(entry.key, second.pending.operationID,
    { status: "deleted", commentID: "42", revision: 3 }), true)
  assert.equal(store.get(entry.key), undefined)
})

test("alternate draft text stays distinct from the immutable edit envelope and preserves nearby records", () => {
  const f = fixture()
  const store = f.store()
  const alpha = posted(store)
  const beta = store.stageCreate({ text: "Nearby create", release })
  const edit = store.stageEdit(alpha.key, { text: "Attempted edit", release })
  const drafted = store.setDraft(alpha.key, "Alternate words")
  assert.equal(drafted.draft, "Alternate words")
  assert.deepEqual(drafted.pending, edit.pending)
  assert.equal(store.get(beta.key).pending.operation, "create")
  assert.deepEqual(store.get(alpha.key).pending, edit.pending)
  const confirmed = store.confirm(alpha.key, edit.pending.operationID, { ...current, revision: 2 })
  assert.equal(confirmed.text, "Attempted edit")
  assert.equal(confirmed.draft, "Alternate words")
  assert.equal(confirmed.release, release)
  assert.equal(store.setDraft(alpha.key, "Attempted edit").draft, undefined)
  assert.deepEqual(store.get(beta.key), beta)
})

test("setDraft keeps original confirmed words distinct while an edit is pending", () => {
  const f = fixture()
  const store = f.store()
  const entry = posted(store)
  const edit = store.stageEdit(entry.key, { text: "Attempted edit", release })
  const original = store.setDraft(entry.key, "First version")
  assert.equal(original.draft, "First version")
  assert.deepEqual(original.pending, edit.pending)
  assert.equal(store.get(entry.key).text, "First version")
  const cleared = store.setDraft(entry.key, "Attempted edit")
  assert.equal(cleared.draft, undefined)
  assert.deepEqual(cleared.pending, edit.pending)
  store.setDraft(entry.key, "First version")
  const confirmed = store.confirm(entry.key, edit.pending.operationID, { ...current, revision: 2 })
  assert.equal(confirmed.text, "Attempted edit")
  assert.equal(confirmed.draft, "First version")
  assert.equal(store.setDraft(entry.key, "Attempted edit").draft, undefined)
})

test("a pending create keeps an alternate draft separate from its exact create envelope", () => {
  const f = fixture()
  const store = f.store()
  const staged = store.stageCreate({ text: "Attempted create", anchor, release })
  const drafted = store.setDraft(staged.key, "Alternate create words")
  assert.equal(drafted.draft, "Alternate create words")
  assert.deepEqual(drafted.pending, staged.pending)
  assert.equal(drafted.receipt, staged.receipt)
  assert.equal(store.get(staged.key).pending.text, "Attempted create")
  const confirmed = store.confirm(staged.key, staged.pending.operationID, current)
  assert.equal(confirmed.text, "Attempted create")
  assert.equal(confirmed.draft, "Alternate create words")
  assert.equal(store.setDraft(staged.key, "Attempted create").draft, undefined)
})

test("stageCreate accepts a caller UUID and validation works without String.isWellFormed", () => {
  const f = fixture()
  const store = f.store()
  const key = "11111111-1111-4111-8111-111111111111"
  const staged = store.stageCreate({ text: "Caller key", release, operationID: key })
  assert.equal(staged.key, key)
  assert.equal(staged.pending.operationID, key)
  assert.throws(() => store.stageCreate({ text: "Bad key", release, operationID: "not-a-uuid" }))
  const legacyString = runInNewContext("String.prototype.isWellFormed = undefined; String")
  const factory = runInNewContext(`(${guestCommentStore})`, { navigator: {}, String: legacyString })
  const noForm = factory("public:share:viewer", f.storage, f.crypto, () => 1000)
  const entry = noForm.stageCreate({ text: "Valid 😀 text", release })
  assert.equal(entry.text, "Valid 😀 text")
  assert.throws(() => noForm.stageCreate({ text: "Broken \ud800", release }))
  assert.throws(() => noForm.stageCreate({ text: "Bad release", release: "Broken \ud800" }))
})
