import assert from "node:assert/strict"
import { createHash } from "node:crypto"
import { test } from "node:test"
import { bundleDigest } from "../publish-intent.mjs"
import * as producer from "./producer.mjs"
import { namedRPC } from "./owner-plugin.mjs"

const artifactID = "art_reviewed"
const directory = "/test/owner"
const namespace = "installation-1"
const entry = "index.html"
const legitimate = { [entry]: Buffer.from("<h1>Reviewed</h1>"), "media/logo.svg": Buffer.from("<svg/>") }
const sourceDigest = bundleDigest(entry, legitimate)

function fixture() {
  const info = { id: artifactID, provider: "local", visibility: "local", entry, sessionID: "ses_fixture", time: { updated: 10 } }
  const record = { data: { info, files: { [entry]: legitimate[entry].toString() }, omitted: { "media/logo.svg": 6 } },
    location: { directory } }
  let reads = 0
  const native = async () => { reads++; return structuredClone(record) }
  native.files = async () => ({ ...legitimate })
  const written = []
  const authority = async (op, key, payload) => {
    written.push({ op, key, payload })
    return op === "comments" ? { comments: [] } : {}
  }
  const pack = async (path, files) => {
    assert.equal(path, entry)
    assert.deepEqual(files, legitimate)
    return "<h1>Packed only</h1>"
  }
  return { record, native, authority, pack, written, reads: () => reads }
}
const publish = { artifactID, sourceUpdatedAt: 10, sourceDigest }

test("named state includes only the review receipt tied to the exact active generation and release", async () => {
  const f = fixture()
  const release = "095447ff-d61c-44dc-a5d0-629f52856174"
  const generation = "08e23f5d-40fa-487c-b471-b92a3ed840ee"
  const share = { id: generation, release }
  const witness = { sourceUpdatedAt: 10, sourceDigest, sourceVersion: 2 }
  let active = { share, entry, publishVersion: 2 }
  let confirmed = true
  const methods = producer.namedMethods({ ...f, directory, namespace,
    authority: async (op) => { assert.equal(op, "receipt"); return active },
    confirmRelease: async (request) => {
      assert.equal(request.generation, generation)
      return confirmed && request.release === release
    },
    sourceForRelease: async ({ generation: id, release: candidate }) =>
      id === generation && candidate === release ? witness : undefined,
  })
  assert.deepEqual(await methods.namedLinkState({ artifactID }), { share: { ...share, ...witness } })
  active = { ...active, share: { ...share, release: crypto.randomUUID() } }
  assert.deepEqual(await methods.namedLinkState({ artifactID }), { share: active.share })
  active = { share, entry, publishVersion: 2 }
  confirmed = false
  assert.deepEqual(await methods.namedLinkState({ artifactID }), { share })
  active = { stoppedVersion: generation }
  assert.deepEqual(await methods.namedLinkState({ artifactID }), active)
})

test("a lost publication acknowledgement is accepted only after the exact active release is verified", async () => {
  for (const exact of [true, false]) {
    const f = fixture()
    let recorded, confirmed
    const authority = async (operation, key, input) => {
      assert.equal(key, recorded.shareKey)
      if (operation === "publish") {
        assert.equal(input.release, recorded.release)
        throw new Error("reply lost")
      }
      assert.equal(operation, "receipt")
      return { share: { id: "existing-generation", release: exact ? recorded.release : "newer-release" }, entry }
    }
    const producerRPC = producer.namedMethods({ ...f, directory, namespace, authority,
      recordRelease: async (row) => { recorded = row },
      confirmRelease: async (row) => { confirmed = row; return true },
    })
    if (exact) {
      assert.equal((await producerRPC.publishNamedLink(publish)).share.release, recorded.release)
      assert.equal(confirmed.generation, "existing-generation")
    } else {
      await assert.rejects(producerRPC.publishNamedLink(publish), /reply lost/)
      assert.equal(confirmed, undefined)
    }
  }
})

test("only the reviewed audience switch can remember and restore closed recipients", async () => {
  const f = fixture()
  const methods = producer.namedMethods({ ...f, directory, namespace })
  const change = { artifactID, expectedVersion: "viewed", retainRecipients: true }
  await assert.rejects(methods.manageNamedLink({ ...change, operation: "comments", allowComments: false }))
  assert.deepEqual(f.written, [])
  await methods.manageNamedLink({ ...change, operation: "stop" })
  assert.deepEqual(f.written[0].payload, { expectedVersion: "viewed", operation: "stop", retainRecipients: true })
  await assert.rejects(methods.prepareNamedLink({ ...publish, sourceDigest: "a".repeat(64) }), /match the review/)
  assert.equal(f.written.length, 1)
  await methods.prepareNamedLink(publish)
  assert.equal(f.written[1].op, "canRestore")
  await methods.publishNamedLink({ ...publish, expectedVersion: "closed", restoreRecipients: true })
  assert.equal(f.written[2].payload.restoreRecipients, true)
})

test("packing failures explain known compatibility problems without returning private error text", async () => {
  for (const [problem, explanation] of [
    ["missing local dependency in the approved snapshot", "A file this page needs isn’t included in the artifact."],
    ["parser failed on a private file at a private path", "This page uses files or interactions that can’t be shared with specific people yet."],
  ]) {
    const f = fixture()
    const methods = producer.namedMethods({ ...f, directory, namespace, pack: async () => { throw new Error(problem) } })
    for (const method of [methods.prepareNamedLink, methods.publishNamedLink]) {
      await assert.rejects(method(publish), { message: explanation })
    }
    assert.deepEqual(f.written, [])
  }
})
test("only the reviewed native bytes go to the packer; only packed bytes go to the authority", async () => {
  const f = fixture()
  const handle = producer.namedMethods({ ...f, directory, namespace })
  await handle.publishNamedLink(publish)
  assert.ok(f.reads() >= 2)
  assert.equal(f.written.length, 1)
  const [{ op, key, payload }] = f.written
  assert.equal(op, "publish")
  assert.match(key, /^[a-f0-9]{64}$/)
  assert.equal(payload.html, "<h1>Packed only</h1>")
  assert.equal(payload.entry, "index.html")
  assert.equal(payload.expectedVersion, undefined)
  assert.equal(payload.allowComments, undefined)
})

test("changed bytes, another location, and an unnumbered stale release never go to the authority", async () => {
  const stale = fixture()
  stale.native.files = async () => ({ ...legitimate, [entry]: Buffer.from("Edited after review") })
  await assert.rejects(producer.namedMethods({ ...stale, directory }).publishNamedLink(publish), /review/i)
  assert.deepEqual(stale.written, [])
  const other = fixture()
  await assert.rejects(producer.namedMethods({ ...other, directory: "/test/other" }).namedLinkState({ artifactID }), /location/i)
  assert.deepEqual(other.written, [])
  const raced = fixture()
  raced.pack = async () => { raced.record.data.info.time.updated++; return "<p>old</p>" }
  await assert.rejects(producer.namedMethods({ ...raced, directory }).publishNamedLink(publish), /changed/i)
  assert.deepEqual(raced.written, [])
})

test("owner retry cannot remove a newer confirmation or remove from a different artifact", async () => {
  const f = fixture()
  const handle = producer.namedMethods({ ...f, directory, namespace })
  const base = { operation: "remove", artifactID, email: "someone@example.invalid", expectedVersion: "v1" }
  await assert.rejects(handle.manageNamedLink(base), /confirmation/i)
  await assert.rejects(handle.manageNamedLink({ ...base, scope: "s1", artifactID: "art_other" }), /location/i)
  assert.deepEqual(f.written, [])
  await handle.manageNamedLink({ ...base, scope: "s1" })
  assert.deepEqual(f.written[0].payload, { operation: "remove", email: base.email, expectedVersion: "v1", scope: "s1" })
})

test("all reads require an authenticated context and the exact source identity", async () => {
  const f = fixture()
  f.record.location.workspaceID = "wsp_fixture"
  const handle = producer.namedMethods({ ...f, directory, namespace })
  await assert.rejects(handle.namedLinkComments({ artifactID }), /location/i)
  assert.deepEqual(f.written, [])
})

test("moving a project does not orphan its already shared artifact", async () => {
  const f = fixture()
  await producer.namedMethods({ ...f, directory, namespace }).namedLinkState({ artifactID })
  f.record.location.directory = "/test/moved"
  await producer.namedMethods({ ...f, directory: "/test/moved", namespace }).namedLinkState({ artifactID })
  await producer.namedMethods({ ...f, directory: "/test/moved", namespace: "installation-2" }).namedLinkState({ artifactID })
  assert.equal(f.written[0].key, f.written[1].key)
  assert.notEqual(f.written[0].key, f.written[2].key)
})

test("native artifact lookups include the project directory", async () => {
  const f = fixture()
  const strict = async (id, scope) => {
    assert.equal(scope, directory)
    return structuredClone(f.record)
  }
  strict.files = async () => ({ ...legitimate })
  await producer.namedMethods({ ...f, native: strict, directory, namespace }).namedLinkState({ artifactID })
  const gone = async (id, scope) => { assert.equal(scope, directory); return undefined }
  const authority = async (op) => op === "state" ? { share: { version: "v" } } : {}
  assert.equal(await producer.stopAfterNativeDelete({ directory, namespace, native: gone, authority }, artifactID), true)
})

test("the native agent delete stops a verified residual share, not a live source or a guessed share", async () => {
  const f = fixture()
  const gone = async () => undefined
  const calls = []
  const authority = async (op, key, input) => {
    calls.push({ op, key, input })
    return op === "state" ? { share: { version: "observed" } } : {}
  }
  const plan = { directory, namespace, authority }
  assert.equal(await producer.stopAfterNativeDelete({ ...plan, native: f.native }, artifactID), false)
  assert.deepEqual(calls, [])
  assert.equal(await producer.stopAfterNativeDelete({ ...plan, native: gone }, artifactID), true)
  assert.deepEqual(calls.map(({ op, input }) => [op, input]), [
    ["state", undefined], ["manage", { operation: "stop", expectedVersion: "observed" }],
  ])
  assert.equal(calls[0].key, calls[1].key)
})

test("the publish-time receipt uses only an exact verified numbered source revision", async () => {
  const f = fixture()
  f.native.revision = async () => ({ found: true, artifactID, revision: 4,
    meta: { serverUpdatedTime: 10, entry },
    fileManifest: Object.fromEntries(Object.entries(legitimate).map(([path, value]) =>
      [path, { sha256: createHash("sha256").update(value).digest("hex") }])) })
  const seen = []
  const handle = producer.namedMethods({ ...f, directory, namespace, recordRelease: async (receipt) => {
    assert.equal(f.written.length, 0, "receipt must be durable before sending HTML")
    seen.push(receipt)
  } })
  await assert.rejects(handle.publishNamedLink({ ...publish, sourceVersion: 3 }), /numbered version/i)
  assert.equal(f.written.length, 0)
  await handle.publishNamedLink({ ...publish, sourceVersion: 4 })
  assert.deepEqual(seen, [{ artifactID, shareKey: f.written[0].key, release: f.written[0].payload.release,
    entry, sourceSessionID: "ses_fixture", sourceVersion: 4, sourceUpdatedAt: 10, sourceDigest }])
})

test("the named exact RPC and an old alert distinguish confirmed deletion from unavailability", async () => {
  const f = fixture()
  const publicationID = crypto.randomUUID(), release = crypto.randomUUID(), commentID = "19"
  const target = { artifactID, publicationID, release, commentID }
  const tap = { pushID: "fixture-push", sessionID: "ses_main" }
  const alert = { ...tap, artifactID, directory, sourceSessionID: "ses_fixture" }
  const raw = { id: commentID, generation: publicationID, release, entry,
    email: "guest@example.org", message: "Updated text", at: 1234, state: "open" }
  let exact = { status: "current", comment: raw }, legacy = raw
  const calls = []
  const methods = producer.namedMethods({ ...f, directory, namespace,
    alertDestination: async (input) => input.pushID === tap.pushID &&
      { artifactID, directory, sourceSessionID: alert.sourceSessionID, release, generation: publicationID, commentID },
    async authority(op, key, input) {
      calls.push({ op, key, input })
      if (op === "readVisitorComment" && exact) return exact
      if (op === "comment" && legacy) return legacy
      throw new Error("unavailable")
    },
  })
  assert.deepEqual(namedRPC.methods.readVisitorComment.input.required, Object.keys(target))
  assert.ok(namedRPC.methods.resolveVisitorAlert.output.properties.commentDeleted)
  const current = await methods.readVisitorComment(target)
  assert.equal(current.status, "current")
  assert.equal(current.comment.text, "Updated text")
  assert.equal((await methods.resolveVisitorAlert(tap)).comment.text, "Updated text")

  exact = { status: "deleted" }
  assert.deepEqual(await methods.readVisitorComment(target), { status: "deleted", comment: null })
  assert.deepEqual(await methods.resolveVisitorAlert(tap), { ...alert, commentDeleted: true, comment: null, problem: null })
  assert.deepEqual(await methods.resolveVisitorAlert({ ...tap, pushID: "wrong" }), {})
  const count = calls.length
  f.record.location.directory = "/other/project"
  await assert.rejects(methods.readVisitorComment(target), /location/i)
  assert.equal(calls.length, count)
  f.record.location.directory = directory

  exact = undefined
  await assert.rejects(methods.readVisitorComment(target), /unavailable/)
  assert.equal((await methods.resolveVisitorAlert(tap)).comment.text, "Updated text", "old authority still supplies current alerts")
  legacy = undefined
  assert.deepEqual(await methods.resolveVisitorAlert(tap), alert)
  exact = { status: "current", comment: { ...raw, release: crypto.randomUUID() } }
  await assert.rejects(methods.readVisitorComment(target), /verify/i)
  assert.deepEqual(await methods.resolveVisitorAlert(tap), alert)
})
