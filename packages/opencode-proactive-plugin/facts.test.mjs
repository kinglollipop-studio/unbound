import assert from "node:assert/strict"
import test from "node:test"
import { readFacts, trackFacts } from "./facts.mjs"
import { summarize } from "./watch.mjs"

function fixture() {
  const location = { directory: "/test/facts", workspaceID: "w1" }
  const session = { id: "s", location, time: { created: 1, updated: 2, busy: 2, idle: 3 } }
  let stream
  const events = new ReadableStream({ start(controller) { stream = controller } })
  let calls = 0
  const ctx = {
    location, event: { subscribe({ types, signal }) {
      signal.addEventListener("abort", () => { if (stream.desiredSize !== 0) stream.close() })
      return events
    } },
    session: {
      get: async () => session,
      async context() {
        calls++
        return [{ type: "assistant", content: [{ type: "text", text: `Answer ${calls}` }] },
          { type: "idle", time: { created: session.time.idle } }]
      },
    },
  }
  const close = trackFacts(ctx)
  return {
    ctx, session, close, stream, calls: () => calls,
    read: (s = session) => readFacts(ctx, s, summarize),
    async invalidate(type) {
      stream.enqueue({ type, data: { sessionID: session.id } })
      await new Promise(setImmediate)
    },
  }
}

test("only a settled, matching transcript in a watched location is reused", async (t) => {
  const f = fixture()
  t.after(f.close)
  const { session } = f
  await f.read()
  await f.read()
  assert.equal(f.calls(), 1)
  for (const type of ["session.synthetic", "session.revert.committed", "session.deleted", "session.compaction.ended", "session.moved"]) {
    const before = f.calls()
    await f.invalidate(type)
    assert.equal((await f.read()).said.text, `Answer ${before + 1}`)
  }
  session.time.updated++
  await f.read()
  session.time.idle++
  await f.read()
  const before = f.calls()
  for (const other of [{ ...session, revert: {} }, { ...session, location: { ...session.location, workspaceID: "w2" } }]) {
    await f.read(other)
    await f.read(other)
  }
  assert.equal(f.calls(), before + 4)
  f.close()
  await f.read()
  await f.read()
  assert.equal(f.calls(), before + 6)
})

test("invalidation during a read cannot repopulate the cache; retries don't reuse failures or partial transcripts", async (t) => {
  const f = fixture()
  t.after(f.close)
  let release
  const next = f.ctx.session.context
  f.ctx.session.context = () => new Promise(resolve => { release = resolve })
  const old = f.read()
  await f.invalidate("session.execution.started")
  f.ctx.session.context = next
  await f.read()
  release([{ type: "idle", time: { created: 3 } }])
  await old
  assert.equal((await f.read()).said.text, "Answer 1")
  await f.invalidate("session.synthetic")
  f.ctx.session.context = async () => { throw Error("offline") }
  await assert.rejects(f.read(), /offline/)
  f.ctx.session.context = async () => [{ type: "user" }]
  await f.read()
  f.ctx.session.context = next
  assert.equal((await f.read()).said.text, "Answer 2")
  f.stream.close()
  await new Promise(setImmediate)
  assert.equal((await f.read()).said.text, "Answer 3")
})

test("snapshot and watch facts do not hold on to tool results or private message metadata", () => {
  const transcript = [
    { type: "user", text: "Do it", metadata: { ignored: "discard-me" } },
    { type: "assistant", content: [
      { type: "tool", name: "artifact.make", state: { status: "completed", output: "discard-me" } },
      { type: "tool", name: "todowrite", state: { status: "completed", input: { todos: [{ status: "pending", content: "Check" }] } } },
      { type: "text", text: "Shall I?" },
    ] },
    { type: "idle", outcome: "succeeded", time: { created: 3 } },
  ]
  const facts = summarize(transcript, 3)
  assert.doesNotMatch(JSON.stringify(facts), /discard-me/)
  assert.equal(facts.said.text, "Shall I?")
  assert.equal(facts.todos[0].content, "Check")
  assert.deepEqual(facts.steps, ["Check"])
  assert.equal(facts.artifacts[0].tool, "artifact.make")
})
