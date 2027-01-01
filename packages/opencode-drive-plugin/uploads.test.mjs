import assert from "node:assert/strict"
import test from "node:test"
import { checkUpload } from "./uploads.mjs"

const started = "2026-12-29T15:00:00.000Z"
const attempt = { title: "Case's file.zip", parentID: "test-folder", size: 4, started }
const file = { title: attempt.title, parentId: attempt.parentID, createdTime: started, fileSize: "4", id: "received" }

test("recovery makes one exact, bounded lookup for a newly created file", async () => {
  const calls = []
  await assert.rejects(checkUpload(async (...args) => { calls.push(args); return { files: [file] } }, attempt), { kind: "held" })
  assert.equal(calls.length, 1)
  assert.equal(calls[0][0], "search_files")
  assert.match(calls[0][1].query, /title = 'Case\\'s file.zip' and parentId = 'test-folder'/)
  assert.equal(calls[0][1].pageSize, 10)
})

test("empty complete results can be retried, but uncertain results are held without paging", async () => {
  assert.equal(await checkUpload(async () => ({ files: [] }), attempt), undefined)
  for (const result of [
    { files: [], nextPageToken: "more" },
    { files: [], incompleteSearch: true },
    { files: [file, { ...file, id: "other" }] },
    { files: [{ ...file, fileSize: "3" }] },
    { files: [{ ...file, createdTime: "2026-12-29T14:00:00.000Z" }] },
    {},
  ]) {
    await assert.rejects(checkUpload(async () => result, attempt), { kind: "held" })
  }
})

test("a daily allowance refusal defers reconciliation instead of holding it for manual retry", async () => {
  await assert.rejects(checkUpload(async () => {
    throw Object.assign(new Error("Daily free requests"), { kind: "busy" })
  }, attempt), { kind: "busy" })
})

test("a known receipt is checked by ID, and a revision is retried only when its tag is unchanged", async () => {
  assert.deepEqual(await checkUpload(async (_, args) => {
    assert.equal(args.fileId, file.id)
    return file
  }, { ...attempt, fileID: file.id }), file)
  const revision = { ...attempt, revisionID: file.id, etag: "before" }
  assert.equal(await checkUpload(async () => ({ ...file, etag: "before" }), revision), undefined)
  const updated = { ...file, etag: "after", modifiedTime: started }
  await assert.rejects(checkUpload(async () => updated, revision), { kind: "held" })
  await assert.rejects(checkUpload(async () => file, revision), { kind: "held" })
})
