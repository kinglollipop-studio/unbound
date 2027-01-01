import assert from "node:assert/strict"
import { EventEmitter, on, once } from "node:events"
import { mkdtemp, rm, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import path from "node:path"
import test from "node:test"
import plugin from "./index.mjs"

const FIVE_MINUTES_MS = 5 * 60 * 1000

async function setupHarness(t, extraTools = []) {
  const directory = await mkdtemp(path.join(tmpdir(), "artifacts-plugin-test-"))
  t.after(() => rm(directory, { recursive: true, force: true }))

  const hooks = new Map()
  const tools = new Map()
  const messages = []
  const forms = []
  const formEvents = new EventEmitter()
  const storage = {}
  const nativePrompt = { calls: 0, inputs: [] }
  const store = new Map()
  const artifacts = new Map()
  const emitted = []
  let readCalls = 0
  let rpcHandlers = null
  let nextCall = 0

  const ctx = {
    location: { directory },
    skill: { async transform(fn) { fn({ add() {} }) } },
    agent: { async transform(fn) { fn({ update() {} }) } },
    tool: {
      async transform(fn) { fn({ get() { return undefined }, update() {}, add(tool) { tools.set(tool.name, tool) } }) },
      async list() {
        return [{
          id: "opencode_artifact_read",
          async execute({ id }) {
            readCalls += 1
            const current = artifacts.get(id)
            return current ? { output: structuredClone(current) } : { output: null }
          },
        }, ...extraTools]
      },
      async hook(name, fn) { hooks.set(name, fn) },
    },
    rpc: {
      async register(_def, handlers) {
        rpcHandlers = handlers
        return { events: { async emit(name, payload) { emitted.push({ name, payload }) } } }
      },
    },
    event: {
      subscribe({ types, signal }) {
        assert(types.includes("form.created"))
        return (async function* () {
          for await (const [form] of on(formEvents, "created", { signal })) {
            yield { type: "form.created", data: { form } }
          }
        })()
      },
    },
    session: {
      async get({ sessionID }) { return { id: sessionID, location: { directory } } },
      async context({ sessionID }) {
        return messages.filter((row) => row.sessionID === sessionID)
          .map(({ id, type, payload }) => ({ id, type, ...payload }))
      },
      async prompt(input) {
        nativePrompt.calls += 1
        nativePrompt.inputs.push(structuredClone(input))
        nativePrompt.beforeAdmission?.()
        const { id, sessionID, text, metadata } = input
        const receipt = { id, sessionID, type: "user", payload: { text, metadata } }
        messages.push(receipt)
        nativePrompt.afterAdmission?.(receipt)
        return receipt
      },
      form: {
        async list({ sessionID }) { return forms.filter((form) => form.sessionID === sessionID && !form.cancelled) },
        async cancel({ formID }) {
          forms.find((form) => form.id === formID).cancelled = messages.length
          formEvents.emit("cancelled", formID)
        },
      },
    },
    storage: {
      async get(key) { return store.has(key) ? structuredClone(store.get(key)) : undefined },
      async set(key, value) {
        store.set(key, structuredClone(value))
        await storage.afterSet?.(key, value)
      },
    },
  }

  const stop = await plugin.setup(ctx)
  t.after(() => stop?.())

  const makeEvent = (tool, input) => ({
    tool,
    sessionID: "sess_1",
    messageID: `msg_${++nextCall}`,
    id: `call_${nextCall}`,
    agent: "test",
    input: structuredClone(input),
  })

  const completeEvent = (event, artifactID, title, files, updated) => {
    const info = {
      id: artifactID,
      title,
      entry: "index.html",
      provider: "local",
      visibility: "local",
      sessionID: event.sessionID,
      time: { updated },
    }
    artifacts.set(artifactID, { info, files: { ...files }, omitted: {} })
    event.status = "completed"
    event.result = { output: info, metadata: {} }
    return event
  }

  const runTool = async (tool, input, artifactID, title, files, updated) => {
    const event = makeEvent(tool, input)
    await hooks.get("execute.before")(event)
    completeEvent(event, artifactID, title, files, updated)
    await hooks.get("execute.after")(event)
    return event.result.metadata.unboundArtifact
  }

  return {
    directory, tools, artifacts, messages, nativePrompt, forms, formEvents, stop, storage, store,
    hooks,
    rpc: rpcHandlers,
    emitted,
    makeEvent,
    completeEvent,
    runTool,
    readCount: () => readCalls,
  }
}

test("expired pending mutation does not mark the next update as overlapped", async (t) => {
  const start = Date.UTC(2026, 11, 25, 12, 0, 0)
  t.mock.timers.enable({ apis: ["Date"], now: start })

  const harness = await setupHarness(t)
  const artifactID = "art_expired_1"
  const v1 = { "index.html": `<style>body{background:#111}</style><h1>v1</h1>` }
  const v2 = { "index.html": `<style>body{background:#111}</style><h1>v2</h1>` }

  const created = await harness.runTool(
    "opencode_artifact_create",
    { title: "Demo", files: v1 },
    artifactID,
    "Demo",
    v1,
    start,
  )
  assert.equal(created.snapshotSaved, true)
  assert.equal(created.revision, 1)

  // Simulate a cancelled mutation whose execute.after hook never runs.
  const cancelled = harness.makeEvent("opencode_artifact_update", { id: artifactID, files: v2 })
  await harness.hooks.get("execute.before")(cancelled)

  t.mock.timers.tick(FIVE_MINUTES_MS + 1)

  const readsBefore = harness.readCount()
  const updated = await harness.runTool(
    "opencode_artifact_update",
    { id: artifactID, files: v2 },
    artifactID,
    "Demo",
    v2,
    start + FIVE_MINUTES_MS + 1000,
  )
  assert.equal(harness.readCount() - readsBefore, 2)
  assert.equal(updated.snapshotSaved, true)
  assert.equal(updated.revision, 2)
  assert.equal(updated.gap, undefined)

  const list = await harness.rpc.listRevisions({ artifactID })
  assert.equal(list.latestRevision, 2)
  assert.equal(list.latestRevisionVerified, true)
  assert.equal(list.coverageGap, undefined)

  const rev2 = await harness.rpc.getRevision({ artifactID, revision: 2 })
  assert.equal(rev2.found, true)
  assert.equal(rev2.files["index.html"], v2["index.html"])

  // A cancelled delete that expires should also be pruned without flagging overlap.
  const cancelledDelete = harness.makeEvent("opencode_artifact_delete", { id: artifactID })
  await harness.hooks.get("execute.before")(cancelledDelete)

  t.mock.timers.tick(FIVE_MINUTES_MS + 1)

  const v3 = { "index.html": `<style>body{background:#111}</style><h1>v3</h1>` }
  const afterDelete = await harness.runTool(
    "opencode_artifact_update",
    { id: artifactID, files: v3 },
    artifactID,
    "Demo",
    v3,
    start + 2 * (FIVE_MINUTES_MS + 1000),
  )
  assert.equal(afterDelete.snapshotSaved, true)
  assert.equal(afterDelete.revision, 3)
  assert.equal(afterDelete.gap, undefined)
})

test("in-flight pending mutation still marks a concurrent update as overlapped", async (t) => {
  const start = Date.UTC(2026, 11, 25, 12, 0, 0)
  t.mock.timers.enable({ apis: ["Date"], now: start })

  const harness = await setupHarness(t)
  const artifactID = "art_overlap_1"
  const v1 = { "index.html": `<style>body{background:#111}</style><h1>v1</h1>` }
  const v2 = { "index.html": `<style>body{background:#111}</style><h1>v2</h1>` }
  const v3 = { "index.html": `<style>body{background:#111}</style><h1>v3</h1>` }

  await harness.runTool("opencode_artifact_create", { title: "Demo", files: v1 }, artifactID, "Demo", v1, start)

  const first = harness.makeEvent("opencode_artifact_update", { id: artifactID, files: v2 })
  await harness.hooks.get("execute.before")(first)

  t.mock.timers.tick(1000)

  const second = harness.makeEvent("opencode_artifact_update", { id: artifactID, files: v3 })
  await harness.hooks.get("execute.before")(second)

  harness.completeEvent(first, artifactID, "Demo", v2, start + 1500)
  await harness.hooks.get("execute.after")(first)
  harness.completeEvent(second, artifactID, "Demo", v3, start + 2000)
  await harness.hooks.get("execute.after")(second)

  assert.equal(first.result.metadata.unboundArtifact.snapshotSaved, false)
  assert.equal(first.result.metadata.unboundArtifact.gap, "overlapping_artifact_update")
  assert.equal(second.result.metadata.unboundArtifact.snapshotSaved, false)
  assert.equal(second.result.metadata.unboundArtifact.gap, "overlapping_artifact_update")

  const list = await harness.rpc.listRevisions({ artifactID })
  assert.equal(list.latestRevision, 1)
  assert.equal(list.coverageGap, "overlapping_artifact_update")
})

test("a change that finishes after it expired leaves a gap that the next change recovers", async (t) => {
  const start = Date.UTC(2026, 11, 25, 12, 0, 0)
  t.mock.timers.enable({ apis: ["Date"], now: start })

  const harness = await setupHarness(t)
  const artifactID = "art_late_1"
  const page = (text) => ({ "index.html": `<style>body{background:#111}</style><h1>${text}</h1>` })
  await harness.runTool("opencode_artifact_create", { title: "Demo", files: page("v1") }, artifactID, "Demo", page("v1"), start)

  const late = harness.makeEvent("opencode_artifact_update", { id: artifactID, files: page("v2") })
  await harness.hooks.get("execute.before")(late)
  t.mock.timers.tick(FIVE_MINUTES_MS + 1)

  // A change to any other artifact drops the expired one.
  await harness.runTool("opencode_artifact_create", { title: "Other", files: page("a") }, "art_other_1", "Other", page("a"), Date.now())
  await harness.runTool("opencode_artifact_update", { id: "art_other_1", files: page("b") }, "art_other_1", "Other", page("b"), Date.now() + 1)

  harness.completeEvent(late, artifactID, "Demo", page("v2"), Date.now() + 2)
  await harness.hooks.get("execute.after")(late)
  assert.equal(late.result.metadata.unboundArtifact.gap, "overlapping_artifact_update")

  const next = await harness.runTool("opencode_artifact_update", { id: artifactID, files: page("v3") }, artifactID, "Demo", page("v3"), Date.now() + 3)
  assert.equal(next.snapshotSaved, true)
  const list = await harness.rpc.listRevisions({ artifactID })
  assert.equal(list.coverageGap, undefined)
  assert.equal(list.latestRevision, 3)
})

test("a native no-op delete leaves revision history untouched and reports no gap", async (t) => {
  // Stock 2.6.7 only returns true or throws. Exercise the false value in the native output schema here.
  const harness = await setupHarness(t, [{
    id: "opencode_artifact_delete",
    async execute({ id }) { return { output: { id, deleted: false } } },
  }])
  const artifactID = "art_delete_noop"
  const files = { "index.html": "<style>body{background:#111}</style><h1>Kept</h1>" }
  await harness.runTool("opencode_artifact_create", { title: "Kept", files }, artifactID, "Kept", files, Date.now())

  const input = { sessionID: "sess_1", artifactID, requestId: "noop-delete" }
  const call = { signal: new AbortController().signal }
  const receipt = await harness.rpc.deleteWithRevision(input, call)

  assert.deepEqual(receipt, { artifactID, deleted: false, snapshotSaved: false })
  assert.deepEqual(await harness.rpc.deleteWithRevision(input, call), receipt)
  const history = await harness.rpc.listRevisions({ artifactID })
  assert.equal(history.deleted, false)
  assert.equal(history.latestRevision, 1)
  assert.deepEqual(harness.emitted.map(({ payload }) => payload.action), ["create"])
})

const reviewFiles = { "index.html": "<div>Main</div>", "second.html": "<div>Alternate</div>" }
const reviewOptions = [{ label: "Main", path: "index.html" }, { label: "Alternate", path: "second.html" }]
const reviewInput = { artifactID: "art_review", revision: 1, updated: 100, kind: "approve", choice: "Alternate" }

async function reviewHarness(t) {
  const h = await setupHarness(t)
  await h.runTool("opencode_artifact_create", { files: reviewFiles }, reviewInput.artifactID, "Demo", reviewFiles, 100)
  h.request = (options, sessionID = "sess_1") => h.tools.get("artifact_request_review").execute(
    { id: reviewInput.artifactID, options }, { sessionID, id: "call_review", messageID: "msg_review", agent: "test" },
  )
  h.getReview = () => h.rpc.getReview({ artifactID: reviewInput.artifactID })
  h.submit = (fields = {}) => h.rpc.submitReview({ ...reviewInput, ...fields }, {
    error(type, message) { throw Object.assign(new Error(message), { code: type }) },
  })
  return h
}

function mockupForm(id, question, sessionID = "sess_1") {
  return {
    id, title: "Questions", sessionID,
    metadata: { kind: "question", tool: { id: "call_200", messageID: "msg_20" } },
    fields: [{
      key: "q0", type: "string", custom: true, title: question.header, description: question.question,
      options: question.options.map((option) => ({ ...option, value: option.label })),
    }],
  }
}

test("closes a late native review question only for its already decided artifact, session, and version", async (t) => {
  const h = await reviewHarness(t)
  const [v1] = (await h.request(reviewOptions)).output.questions
  await h.submit()
  await h.runTool("opencode_artifact_update", { id: reviewInput.artifactID, files: reviewFiles },
    reviewInput.artifactID, "Demo", reviewFiles, 200)
  const [v2] = (await h.request(reviewOptions)).output.questions
  const other = [
    mockupForm("form_other", { ...v1, question: "Which mockup do you want to see?" }),
    mockupForm("form_pending_v2", v2),
    mockupForm("form_other_artifact", { ...v1, question: v1.question.replace("art_review", "art_other") }),
    mockupForm("form_other_session", v1, "sess_2"),
  ]
  const late = mockupForm("form_late_v1", v1)
  const signal = new AbortController()
  const deadline = setTimeout(() => signal.abort(), 1000)
  t.after(() => clearTimeout(deadline))
  const closed = once(h.formEvents, "cancelled", { signal: signal.signal }).catch(() => [])
  for (const form of [...other, late]) {
    h.forms.push(form)
    h.formEvents.emit("created", form)
  }
  assert.deepEqual(await closed, [late.id])
  assert.equal(late.cancelled, 1)
  assert(other.every((form) => form.cancelled === undefined))
  assert.equal(h.nativePrompt.calls, 1)
  await h.stop()
  assert.equal(h.formEvents.listenerCount("created"), 0)
})

test("a definite stale rejection after reservation does not lock the owner into an unsent choice", async (t) => {
  const h = await reviewHarness(t)
  await h.request(reviewOptions)
  const racing = h.makeEvent("opencode_artifact_update", { id: reviewInput.artifactID, files: reviewFiles })
  h.storage.afterSet = async (key, value) => {
    if (key === "review:art_review" && value[1].pending) {
      delete h.storage.afterSet
      await h.hooks.get("execute.before")(racing)
    }
  }
  await assert.rejects(h.submit(), { code: "review_not_admitted", message: /stale/i })
  assert.equal(h.nativePrompt.calls, 0)
  racing.status = "error"
  await h.hooks.get("execute.after")(racing)
  const result = await h.submit({ choice: "Main" })
  assert.equal(result.revisions[0].choice, "Main")
  assert.equal(h.nativePrompt.calls, 1)
})

test("review is opt-in, uses the stock question contract, and does not carry decisions forward", async (t) => {
  const h = await reviewHarness(t)
  assert.deepEqual(await h.getReview(), { latestRevision: 1, revisions: [] })
  const question = (await h.request(reviewOptions)).output
  assert.equal(question.questions[0].header, "Mockup review")
  const description = "Build version 1 of Demo as shown?\n\nOpen mockup: /api/experimental/artifacts/art_review/view/"
  assert.equal(question.questions[0].question, description)
  assert.deepEqual(question.questions[0].options.map(({ label }) => label), ["Main", "Alternate", "Ask for changes"])
  assert.deepEqual(await h.getReview(), { latestRevision: 1, revisions: [{
    revision: 1, serverUpdatedTime: 100, title: "Demo", entry: "index.html", sessionID: "sess_1",
    options: reviewOptions, status: "pending", question: description,
  }] })
  const approved = (await h.submit()).revisions[0]
  assert.equal(approved.status, "approved")
  assert.equal(approved.choice, "Alternate")
  assert.equal(h.messages[0].payload.metadata["unbound.owner"], true)
  assert.match(h.messages[0].payload.text, /version 1 of “Demo” using “Alternate” \(second\.html\)/)
  assert.equal((await h.submit()).revisions[0].decisionID, approved.decisionID)
  assert.equal(h.messages.length, 1)
  assert.equal(h.emitted.filter((row) => row.name === "reviewChanged").length, 2)

  await h.runTool("opencode_artifact_update", { id: reviewInput.artifactID, files: reviewFiles }, reviewInput.artifactID, "Demo", reviewFiles, 200)
  const archived = await h.getReview()
  assert.equal(archived.latestRevision, 2)
  assert.deepEqual(archived.revisions, [approved])
  await assert.rejects(h.submit({ revision: 2, updated: 200 }), /not requested/i)
  await h.request()
  const current = await h.getReview()
  assert.equal(current.latestRevision, 2)
  assert.deepEqual(current.revisions.map((row) => [row.revision, row.status]), [[1, "approved"], [2, "pending"]])
  assert.deepEqual(current.revisions[1].options, [])
})

test("review refuses missing paths, cross-session retargets, and modified archives", async (t) => {
  const h = await reviewHarness(t)
  await assert.rejects(h.request([{ label: "Missing", path: "missing.html" }]), /HTML file/i)
  await assert.rejects(h.request([{ label: "Escape", path: "../index.html" }]), /HTML file/i)
  await assert.rejects(h.request(reviewOptions, "sess_other"), /session/i)
  await h.request(reviewOptions)
  const index = await h.rpc.listRevisions({ artifactID: reviewInput.artifactID })
  const archive = path.join(h.directory, "Artifacts", "Versions", index.folderName, "Revision 1", "index.html")
  await writeFile(archive, "<h1>Changed without a receipt</h1>")
  await assert.rejects(h.submit(), { code: "review_not_admitted", message: /archive/i })
  await writeFile(archive, reviewFiles["index.html"])
  h.artifacts.get(reviewInput.artifactID).info.sessionID = "sess_other"
  await assert.rejects(h.submit(), { code: "review_not_admitted", message: /session/i })
  await assert.rejects(h.submit({ artifactID: "art_missing" }), { code: "review_refused" })
  assert.equal(h.messages.length, 0)
})

test("review reconciles a lost native receipt when another plugin adds owner metadata", async (t) => {
  const h = await reviewHarness(t)
  await h.request(reviewOptions)
  h.nativePrompt.afterAdmission = (receipt) => {
    receipt.payload.metadata = { ...receipt.payload.metadata, "unbound.secret.typed": { length: receipt.payload.text.length } }
    throw new Error("lost response")
  }
  await assert.rejects(h.submit(), /retry the same decision/i)
  const result = await h.submit()
  assert.equal(result.revisions[0].decisionID, h.messages[0].id)
  assert.equal(h.messages.length, 1)
  assert.equal(h.nativePrompt.calls, 1)
})

test("owner approvals name the artifact even when the chat has two mockups with the same title", async (t) => {
  const h = await reviewHarness(t)
  const duplicate = "art_another_demo"
  await h.runTool("opencode_artifact_create", { files: reviewFiles }, duplicate, "Demo", reviewFiles, 100)
  await h.request(reviewOptions)
  await h.tools.get("artifact_request_review").execute({ id: duplicate, options: reviewOptions },
    { sessionID: "sess_1", id: "call_second", messageID: "msg_second", agent: "test" })
  await h.submit()
  await h.submit({ artifactID: duplicate })
  assert.match(h.messages[0].payload.text, /\bart_review\b/)
  assert.match(h.messages[1].payload.text, /\bart_another_demo\b/)
  assert.notEqual(h.messages[0].payload.text, h.messages[1].payload.text)
})

test("retry reconciles a lost native receipt before applying freshness checks", async (t) => {
  const h = await reviewHarness(t)
  const question = (await h.request(reviewOptions)).output.questions[0]
  const field = {
    key: "q0", type: "string", custom: true, title: question.header, description: question.question,
    options: question.options.map((option) => ({ ...option, value: option.label })),
  }
  h.forms.push(...["match", "other"].map((id) => ({
    id, title: "Questions", sessionID: "sess_1",
    metadata: { kind: "question", tool: { id: "call_200", messageID: "msg_20" } },
    fields: [id === "match" ? field : { ...field, description: field.description.replace("art_review", "art_other") }],
  })))
  h.nativePrompt.afterAdmission = () => { throw new Error("transport lost after admission") }
  await assert.rejects(h.submit(), /could not confirm/)
  assert.equal((await h.getReview()).revisions[0].status, "pending")
  assert.equal(h.forms[0].cancelled, undefined)
  await assert.rejects(h.submit({ choice: "Main" }), /pending/i)
  await h.runTool("opencode_artifact_update", { id: reviewInput.artifactID, files: reviewFiles }, reviewInput.artifactID, "Demo", reviewFiles, 200)
  const confirmed = await h.submit()
  assert.equal(confirmed.latestRevision, 2)
  assert.equal(confirmed.revisions[0].decisionID, h.messages[0].id)
  assert.equal(confirmed.revisions[0].status, "approved")
  assert.equal(h.nativePrompt.calls, 1)
  assert.equal(h.forms[0].cancelled, 1)
  assert.equal(h.forms[1].cancelled, undefined)
})

test("an uncertain pre-admission failure replays exactly the same ID and payload", async (t) => {
  const h = await reviewHarness(t)
  await h.request(reviewOptions)
  h.nativePrompt.beforeAdmission = () => { throw new Error("transport lost before admission") }
  await assert.rejects(h.submit(), /could not confirm/)
  const first = h.nativePrompt.inputs[0]
  h.nativePrompt.beforeAdmission = null
  assert.equal((await h.submit()).revisions[0].decisionID, first.id)
  assert.deepEqual(h.nativePrompt.inputs, [first, first])
  assert.equal(h.messages.length, 1)
})

test("replaces a confirmed choice only by compare-and-swap and preserves native pinned-comment text", async (t) => {
  const h = await reviewHarness(t)
  await h.request(reviewOptions)
  const { decisionID } = (await h.submit()).revisions[0]
  await assert.rejects(h.submit({ choice: "Main" }), /decision changed/i)
  const comments = { title: "Demo · v1", publication: "art_review", notes: [{ text: "Bigger heading", part: { path: "second.html" } }] }
  const text = "My comments on the artifact “Demo · v1” (art_review):\n\n1. Heading in second.html: Bigger heading"
  await assert.rejects(h.submit({
    kind: "changes", choice: undefined, expectedDecisionID: decisionID,
    feedback: { text, metadata: { "unbound.comments": { ...comments, publication: "art_other" } } },
  }), /pinned comments/i)
  const changes = {
    kind: "changes", choice: undefined, expectedDecisionID: decisionID,
    feedback: { text, metadata: { "unbound.comments": comments, "unbound.owner": false, unexpected: true } },
  }
  const changed = (await h.submit(changes)).revisions[0]
  assert.equal(changed.status, "changes")
  assert.equal(changed.choice, undefined)
  assert.notEqual(changed.decisionID, decisionID)
  assert.deepEqual(h.messages[1].payload, { text, metadata: { "unbound.owner": true, "unbound.comments": comments } })
  assert.equal((await h.submit(changes)).revisions[0].decisionID, changed.decisionID)
  assert.equal(h.messages.length, 2)
})

test("a superseded exact retry returns its original receipt without reverting the newer decision", async (t) => {
  const h = await reviewHarness(t)
  await h.request(reviewOptions)
  await h.submit() // Device A loses this response.
  const firstID = (await h.getReview()).revisions[0].decisionID
  const deviceB = { choice: "Main", expectedDecisionID: firstID }
  const replacement = (await h.submit(deviceB)).revisions[0]
  const retry = await h.submit()
  assert.deepEqual(retry.receipt, {
    revision: 1, updated: 100, kind: "approve", choice: "Alternate", messageID: firstID, superseded: true,
  })
  assert.deepEqual(retry.revisions, [replacement])
  assert.deepEqual(await h.getReview(), { latestRevision: 1, revisions: [replacement] })

  // The same option with a different CAS is a different request, not A's receipt.
  await assert.rejects(h.submit({ expectedDecisionID: "msg_unrelated" }), { code: "review_not_admitted" })
  assert.deepEqual((await h.submit(deviceB)).receipt, {
    revision: 1, updated: 100, kind: "approve", choice: "Main", messageID: replacement.decisionID, superseded: false,
  })
  assert.equal(h.nativePrompt.calls, 2)
  assert.equal(h.emitted.filter((event) => event.name === "reviewChanged").length, 3)
})

test("an exact historical comment receipt is separate from unsent feedback and an unrelated pending attempt", async (t) => {
  const h = await reviewHarness(t)
  await h.request(reviewOptions)
  const approveID = (await h.submit()).revisions[0].decisionID
  const comments = { title: "Demo · v1", publication: "art_review", notes: [{ text: "Wider", part: { path: "second.html" } }] }
  const text = "My comments on the artifact “Demo · v1” (art_review):\n\n1. Heading in second.html: Wider"
  const change = { kind: "changes", choice: undefined, expectedDecisionID: approveID,
    feedback: { text, metadata: { "unbound.comments": comments } } }
  const changeID = (await h.submit(change)).revisions[0].decisionID
  const current = (await h.submit({ choice: "Main", expectedDecisionID: changeID })).revisions[0]
  const differentFeedback = { ...change, feedback: { text, metadata: { "unbound.comments": { ...comments, notes: [
    { text: "Wider", part: { path: "index.html" } },
  ] } } } }
  await assert.rejects(h.submit(differentFeedback), { code: "review_not_admitted" })

  // A third device has an uncertain, different decision in flight. Both
  // historical receipts and that pending attempt must remain independent.
  h.nativePrompt.beforeAdmission = () => { throw new Error("transport lost") }
  await assert.rejects(h.submit({ expectedDecisionID: current.decisionID }), { code: "review_unconfirmed" })
  await assert.rejects(h.submit(differentFeedback), { code: "review_refused" })
  const recovered = await h.submit(change)
  assert.deepEqual(recovered.receipt, {
    revision: 1, updated: 100, kind: "changes", messageID: changeID, superseded: true,
  })
  assert.deepEqual(recovered.revisions, [current])
  assert.equal(h.nativePrompt.calls, 4)
  assert.equal(h.messages.length, 3)
})

test("legacy replacement records without their predecessor cannot prove a historical decision unsent", async (t) => {
  const h = await reviewHarness(t)
  await h.request(reviewOptions)
  await h.submit()
  const firstID = (await h.getReview()).revisions[0].decisionID
  const current = (await h.submit({ choice: "Main", expectedDecisionID: firstID })).revisions[0]
  const row = h.store.get("review:art_review")[1]
  // Earlier packages saved the latest decision and its CAS, but not the
  // replaced receipt. Preserve this deliberately incomplete stored shape.
  h.store.set("review:art_review", { 1: { record: row.record, options: row.options, decision: row.decision } })
  await assert.rejects(h.submit(), { code: "review_refused" })
  assert.equal((await h.submit({ choice: "Main", expectedDecisionID: firstID })).receipt.messageID, current.decisionID)
  assert.equal(h.nativePrompt.calls, 2)
})

test("artifact_look checks a manifest artifact through its assets folder", async (t) => {
  const h = await setupHarness(t)
  h.artifacts.set("art_manifest", {
    info: { id: "art_manifest", title: "Manifest", entry: "index.html", provider: "local", visibility: "local", sessionID: "sess_1", time: { updated: 1 } },
    files: {
      "artifact.json": JSON.stringify({ assets: "dist" }),
      "dist/index.html": "<!doctype html><body><h1>Hello</h1></body>",
    },
    omitted: {},
  })
  const result = await h.tools.get("artifact_look").execute({ id: "art_manifest" }, { sessionID: "sess_1", signal: new AbortController().signal })
  const text = result.content.map((part) => part.text ?? "").join("\n")
  assert.doesNotMatch(text, /404/)
  assert.match(text, /no layout or page errors detected/)
})
