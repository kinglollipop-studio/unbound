import assert from "node:assert/strict"
import { test } from "node:test"
import { guardedPublisher } from "./guarded-publisher.mjs"
import { ownerMethods, readNativeArtifact, verifiedFeedbackDestination } from "./public-owner.mjs"
import { storeOrderedFeedback } from "./public-feedback.mjs"

const scope = "/one"
const source = "art_original", copy = "art_copy"
const guard = { artifactID: source, publicationID: copy, generation: crypto.randomUUID(), release: crypto.randomUUID() }

test("provider reserves before routing, binds the stop to the receipt, and never falls back for a guarded copy", async () => {
  const trace = []
  const context = { signal: new AbortController().signal }
  const authority = async (op, data) => { trace.push([op, data]); return { state: "reserved" } }
  const storage = new Map()
  const base = {
    create: async (input) => { trace.push(["publish", input]); return { url: input.guard.shell, receipt: { script: "worker" } } },
    delete: async () => { trace.push(["cleanup"]); throw new Error("provider offline") },
  }
  const native = async (id) => ({ location: { directory: scope }, data: { info: {
    id, provider: id === source ? "local" : "cloudflare", visibility: id === source ? "local" : "public",
  } } })
  const review = { use: async () => ({ artifactID: source, owner: "ses_fixture", version: 7, entry: "index.html",
    intent: crypto.randomUUID(), bundleDigest: "a".repeat(64), manifest: {}, assets: {} }) }
  const pub = guardedPublisher(base, { authority, native, scope, domain: "example.invalid", controlWorker: "control", review,
    storage: { get: (k) => storage.get(k), set: (k, v) => storage.set(k, v) } })
  const marker = JSON.stringify({ of: source, version: 7 })
  const input = { id: copy, entry: "index.html", visibility: "public",
    assets: { "0-unbound-copy.json": { bytes: new TextEncoder().encode(marker) } } }
  const made = await pub.create(input, context)
  assert.deepEqual(trace.map(([x]) => x), ["reserve", "publish", "seal"])
  assert.equal(made.receipt.guard.artifactID, source)
  assert.equal(made.receipt.guard.version, 7)
  assert.notEqual(made.receipt.guard.shell, made.receipt.guard.content)
  assert.deepEqual(trace[1][1].assets, {})
  await assert.rejects(pub.delete(copy, made.receipt, context), /offline/)
  assert.deepEqual(trace.slice(-3).map(([x]) => x), ["stop", "record", "cleanup"])
  assert.equal(trace.at(-3)[1].generation, made.receipt.guard.generation)
})

test("owner methods check stored location, provider and private association before reading or changing settings", async () => {
  const seen = []
  const native = async (id) => ({
    location: { directory: id === "art_foreign" ? "/elsewhere" : scope },
    data: { info: { id, provider: id === copy ? "cloudflare" : "local", visibility: id === copy ? "public" : "local" } },
  })
  const methods = ownerMethods({ native, scope, authority: async (op, body) => {
    seen.push(op); return op === "record" ? { artifactID: source, generation: guard.generation, state: "active" } :
      op === "stop" ? { stopped: body.generation === guard.generation } : { allowComments: true }
  } })
  await assert.rejects(methods.listVisitorComments({ artifactID: "art_foreign" }))
  assert.deepEqual(seen, [])
  await assert.rejects(methods.setShareSettings({ artifactID: "art_other", publicationID: copy, allowComments: true }))
  assert.deepEqual(seen, ["record"])
  assert.deepEqual(await methods.shareSettings({ artifactID: source, publicationID: copy }), { allowComments: true, state: "active" })
  assert.deepEqual(await methods.stopPublicLink({ artifactID: source, publicationID: copy }), { stopped: true })
})

test("owner method native lookups include the project scope", async () => {
  const seen = []
  const native = async (id, directory) => {
    seen.push(directory)
    return { location: { directory: scope }, data: { info: {
      id, provider: id === source ? "local" : "cloudflare", visibility: id === source ? "local" : "public",
    } } }
  }
  const methods = ownerMethods({ native, scope, authority: async (op) => op === "record"
    ? { artifactID: source, state: "active" } : { allowComments: true, state: "active" } })
  await methods.shareSettings({ artifactID: source, publicationID: copy })
  assert.ok(seen.length >= 2)
  assert.ok(seen.every((directory) => directory === scope))
})

test("an older or unreachable feedback Worker does not advertise state changes or expose control errors", async () => {
  const native = async (id) => ({ location: { directory: scope }, data: { info: { id, provider: "local", visibility: "local" } } })
  const input = { ...guard, commentID: "1", expectedState: "open", state: "done" }
  for (const status of [400, 503]) {
    const methods = ownerMethods({ native, scope, ownsCommentRelease: async () => true, authority: async () => {
      throw Object.assign(new Error("internal control detail"), { status })
    } })
    assert.deepEqual(await methods.publicLinkCapabilities(), { guardedPublish: true })
    const response = await methods.setVisitorCommentState(input)
    assert.match(response.problem, /unavailable/i)
    assert.equal(response.comment, undefined)
    assert.doesNotMatch(response.problem, /internal/)
  }
})

test("scoped Stop never sends an unqualified request to a Worker lacking release comparison", async () => {
  const seen = []
  const { artifactID, publicationID, generation, release } = guard
  const native = async (id) => ({
    location: { directory: scope }, data: { info: { id, provider: id === source ? "local" : "cloudflare",
      visibility: id === source ? "local" : "public" } },
  })
  let supportsComparison = false
  const methods = ownerMethods({ native, scope, authority: async (op, body) => {
    if (op === "capabilities") return supportsComparison ? { comparesStopRelease: true, managesCommentState: true } : {}
    if (op === "record") return { artifactID, generation, release, state: "active" }
    seen.push([op, body])
    if (op === "stopExpectedRelease" && !supportsComparison) throw Object.assign(new Error("Unknown operation"), { status: 400 })
    return { stopped: true }
  } })
  const input = { artifactID, publicationID, generation, expectedRelease: release }
  assert.equal((await methods.publicLinkCapabilities()).comparesStopRelease, undefined)
  await assert.rejects(methods.stopPublicLink(input), /cannot stop a specific release/i)
  assert.deepEqual(seen, [["stopExpectedRelease", input]])
  supportsComparison = true
  assert.equal((await methods.publicLinkCapabilities()).comparesStopRelease, true)
  assert.deepEqual(await methods.stopPublicLink(input), { stopped: true })
  assert.deepEqual(await methods.stopPublicLink({ artifactID, publicationID }), { stopped: true })
  assert.deepEqual(seen.at(-1), ["stop", { artifactID, publicationID, generation }])
})

test("settings distinguish a committed stop from a known legacy copy without exposing a release", async () => {
  const native = async (id) => ({ location: { directory: scope }, data: { info: {
    id, provider: id === source ? "local" : "cloudflare", visibility: id === source ? "local" : "public",
  } } })
  for (const [record, state] of [[undefined, "legacy"], [{ artifactID: source, state: "stopped", release: guard.release }, "closed"]]) {
    const methods = ownerMethods({ native, scope, authority: async (op) => {
      assert.equal(op, "record")
      return record
    } })
    assert.deepEqual(await methods.shareSettings({ artifactID: source, publicationID: copy }), { state, allowComments: false })
  }
})

test("settings return an active release only after confirming the native copy", async () => {
  const native = async (id) => id === "art_missing" ? undefined : ({ location: { directory: scope }, data: { info: {
    id, provider: id === source ? "local" : "cloudflare", visibility: id === source ? "local" : "public",
  } } })
  const input = { artifactID: source, publicationID: copy }
  let answer = { state: "active", allowComments: true, release: guard.release }
  let verified
  const methods = ownerMethods({ native, scope, authority: async (op) => op === "record"
    ? { state: "active", artifactID: source } : answer,
  confirm: async (pair, release) => { verified = [pair, release]; return true } })
  assert.deepEqual(await methods.shareSettings(input), answer)
  assert.deepEqual(verified, [input, guard.release])
  verified = undefined
  answer = { state: "closed", allowComments: false, release: guard.release }
  assert.deepEqual(await methods.shareSettings(input), { state: "closed", allowComments: false })
  assert.equal(verified, undefined)
  await assert.rejects(methods.shareSettings({ ...input, publicationID: "art_missing" }), /location is not verified/)
})

test("settings verify ownership for Stop without presenting a failed update as the live revision", async () => {
  const native = async (id) => ({ location: { directory: scope }, data: { info: {
    id, provider: id === source ? "local" : "cloudflare", visibility: id === source ? "local" : "public",
  } } })
  const generation = "6e15bd9a-a687-4230-ae97-7a08c2ad752a"
  const methods = ownerMethods({ native, scope, authority: async (op, input) => {
    if (op === "record") return { state: "active", artifactID: source, generation }
    if (op === "settings") return { state: "active", allowComments: true, release: guard.release }
    assert.equal(op, "stop")
    assert.equal(input.generation, generation)
    return { stopped: true }
  }, confirm: async () => false })
  const input = { artifactID: source, publicationID: copy }
  assert.deepEqual(await methods.shareSettings(input), { state: "stopOnly", allowComments: false, generation })
  assert.deepEqual(await methods.stopPublicLink({ ...input, generation }), { stopped: true })
  await assert.rejects(methods.stopPublicLink({ ...input, generation: guard.release }), /generation/i)
})

test("native lookup uses only fixed loopback, server-derived placement and refuses redirects", async () => {
  let seen
  const read = readNativeArtifact("http://127.0.0.1:4444", "Basic fixture-only", async (url, init) => {
    seen = [String(url), init.headers.Authorization, init.redirect]
    return Response.json({ _tag: "ArtifactNotFoundError", artifactID: source, message: `Artifact not found: ${source}` }, { status: 404 })
  })
  assert.equal(await read(source), undefined)
  assert.deepEqual(seen, [`http://127.0.0.1:4444/api/experimental/artifacts/${source}`, "Basic fixture-only", "error"])
  assert.throws(() => readNativeArtifact("http://localhost.example.invalid"), /loopback/)
})

test("a recovery read scopes absence to the journal project, without treating rejection as absence", async () => {
  const reads = []
  const native = readNativeArtifact("http://127.0.0.1:4444", "Basic fixture-only", async (request) => {
    const scope = request.searchParams.get("location[directory]")
    reads.push(scope)
    return scope === "/project with spaces"
      ? Response.json({ _tag: "ArtifactNotFoundError", artifactID: copy, message: `Artifact not found: ${copy}` }, { status: 404 })
      : new Response("", { status: 403 })
  })
  assert.equal(await native(copy, "/project with spaces"), undefined)
  await assert.rejects(native(copy, "/another project"), /did not verify/)
  assert.deepEqual(reads, ["/project with spaces", "/another project"])
})

test("ingestion checkpoints ordered IDs only after delivery and never forwards comment text", async () => {
  let after = "0", failed = false
  const deliveries = []
  const records = ["1", "2", "3"].map((id) => ({ artifactID: source, publicationID: copy, id, release: guard.release, text: "private" }))
  const ingest = (enqueue) => storeOrderedFeedback({ after, events: records.filter(({ id }) => +id > +after),
    enqueue, checkpoint: (id) => { after = id } })
  const delivery = async (event) => {
    if (event.id === "2" && !failed) { failed = true; throw new Error("disconnect") }
    deliveries.push(event)
  }
  await assert.rejects(ingest(delivery))
  assert.equal(after, "1")
  await ingest(delivery)
  assert.deepEqual(deliveries.map(({ id }) => id), ["1", "2", "3"])
  assert.equal(JSON.stringify(deliveries).includes("private"), false)
  assert.equal(after, "3")
})

test("verified feedback follows native ancestors across projects, never a same-project stand-in", async () => {
  const sessions = {
    ses_author: { id: "ses_author", parentID: "ses_worker", projectID: "git-project", location: { directory: "/worker" } },
    ses_worker: { id: "ses_worker", parentID: "ses_main", projectID: "global", location: { directory: "/plain" } },
    ses_main: { id: "ses_main", projectID: "global", location: { directory: "/plain" } },
    ses_unrelated: { id: "ses_unrelated", projectID: "git-project", location: { directory: "/worker" } },
  }
  const known = { "/worker": "git-project", "/plain": "global", "/moved-plain": "global" }
  const reads = []
  const native = { project: async (directory) => { reads.push(directory); return known[directory] } }
  const ctx = { location: { directory: "/worker" }, session: { get: async ({ sessionID }) => sessions[sessionID] } }
  const resolve = (sourceSessionID = "ses_author", sessionID = "ses_main") =>
    verifiedFeedbackDestination(ctx, native, sourceSessionID, sessionID)
  const expected = { sessionID: "ses_main", sourceSessionID: "ses_author" }
  assert.deepEqual(await resolve(), expected)
  assert.deepEqual(reads.splice(0), ["/worker", "/plain"])
  assert.equal(await resolve("ses_unrelated"), undefined)
  assert.equal(await resolve("ses_author", "ses_unrelated"), undefined)
  reads.length = 0
  sessions.ses_main.location.directory = "/moved-plain"
  assert.deepEqual(await resolve(), expected)
  assert.deepEqual(reads.splice(0), ["/worker", "/plain", "/moved-plain"])
  known["/moved-plain"] = "unverified"
  assert.equal(await resolve(), undefined)
  known["/moved-plain"] = "global"
  sessions.ses_author.time = sessions.ses_worker.time = { archived: 1 }
  assert.deepEqual(await resolve(), expected)
  sessions.ses_main.time = { archived: 1 }
  assert.equal(await resolve(), undefined)
  delete sessions.ses_author.time
  delete sessions.ses_worker.time
  delete sessions.ses_main.time
  sessions.ses_worker.parentID = "ses_unrelated"
  assert.equal(await resolve(), undefined)
  delete sessions.ses_author
  assert.equal(await resolve(), undefined)
})
