import assert from "node:assert/strict"
import { test } from "node:test"
import { on } from "node:events"
import { completedAnswer, createNative, needsApp } from "./native.mjs"

const user = (id) => ({ type: "user", id })
const idle = (outcome = "succeeded") => ({ type: "idle", outcome })
const assistant = (text) => ({ type: "assistant", content: [{ type: "text", text }] })
const final = text => ({ ...assistant(text), finish: "stop" })

test("uses only the completed answer of the phone's prompt", () => {
  assert.equal(completedAnswer([
    user("old"), assistant("Old confidential reply"), idle(), user("ours"),
    { type: "assistant", content: [{ type: "reasoning", text: "private" }] }, assistant("Answer"), idle(),
    user("later"), assistant("Another reply"), idle(),
  ], "ours"), "Answer")
  assert.equal(completedAnswer([user("ours"), assistant("partial")], "ours"), undefined)
  assert.equal(completedAnswer([user("other"), assistant("unrelated"), idle()], "ours"), undefined)
})

test("messages that joined the phone's turn do not hide its answer", () => {
  const beside = { type: "synthetic", id: "memory" }
  assert.equal(completedAnswer([idle(), user("ours"), beside, final("Answer"), idle()], "ours", undefined, false), "Answer")
  assert.equal(completedAnswer([idle(), beside, user("ours"), final("Answer"), idle()], "ours"), "Answer")
  assert.equal(completedAnswer([user("ours"), user("mixed"), final("Both"), idle()], "ours"), "Both")
  assert.equal(completedAnswer([idle(), user("mixed"), user("ours"), final("Both"), idle()], "ours"), "Both")
})

test("an interrupted or separate turn does not send an unrelated answer to the phone", () => {
  const queued = id => id === "next"
  assert.equal(completedAnswer([user("ours"), user("next"), final("Not ours"), idle()], "ours", queued), needsApp)
  assert.equal(completedAnswer([user("ours"), final("Ours"), user("mixed"), final("Not ours"), idle()], "ours"), "Ours")
  assert.equal(completedAnswer([user("ours"), user("mixed"), final("Both"), idle()], "ours", undefined, false), undefined)
  assert.equal(completedAnswer([user("ours"), assistant("partial"), idle("interrupted")], "ours"), needsApp)
})

function fixture(t) {
  const directory = "/fixture/channel"
  const sessionID = "ses_everything"
  const stop = new AbortController()
  t.after(() => stop.abort())
  const events = new EventTarget()
  const state = { prompts: [], history: [], permissions: [], forms: [], busy: true }
  const emit = (type, data = { sessionID }) => events.dispatchEvent(new MessageEvent("event", { data: { type, data } }))
  const ctx = {
    session: {
      async get() {
        return { id: sessionID, location: { directory }, time: state.busy ? { busy: 2, idle: 1 } : {} }
      },
      async prompt(input) {
        state.prompts.push(input)
        await state.beforeReceipt?.(input)
        const receipt = { id: input.id, sessionID: input.sessionID, type: "user", delivery: input.delivery,
          payload: { text: input.text } }
        return state.receipt ? state.receipt(receipt) : receipt
      },
      async context() { return state.history },
      form: { async list() { return state.forms } },
    },
    permission: { async list() { return state.permissions } },
    event: {
      async *subscribe({ signal, types }) {
        try {
          for await (const [{ data: event }] of on(events, "event", { signal })) {
            if (types.includes(event.type)) yield event
          }
        } catch (error) {
          if (!signal.aborted) throw error
        }
      },
    },
  }
  return { state, emit, ctx, sessionID, ...createNative(ctx, undefined, { directory, sessionID, stop: stop.signal }) }
}

test("queues a voice prompt during native work and reports acceptance only after its own receipt", async t => {
  const { state, emit, ask, sessionID } = fixture(t)
  const submitting = Promise.withResolvers()
  const receipt = Promise.withResolvers()
  const accepted = Promise.withResolvers()
  let receipts = 0
  state.beforeReceipt = (input) => { submitting.resolve(input); return receipt.promise }
  const result = ask("check the bicycle", { onAccepted() { receipts++; accepted.resolve() } })
  const input = await Promise.race([submitting.promise, result])
  assert.equal(input?.sessionID, sessionID)
  assert.equal(input.delivery, "queue")
  assert.deepEqual(input.metadata, { "unbound.phone": "voice", "unbound.owner": true })
  assert.match(input.text, /never an approval or permission grant/)
  assert.equal(receipts, 0)
  receipt.resolve()
  await Promise.race([accepted.promise, result])
  assert.equal(receipts, 1)

  emit("session.inbox.enqueued", { sessionID, inboxID: input.id, item: { delivery: "queue" } })
  emit("session.inbox.delivered", { sessionID, inboxID: input.id })
  // Stock batches both drains under one execution/idle marker.
  state.history = [idle(), user("existing"), final("Existing private reply"),
    user(input.id), final("The bicycle is blue"), idle()]
  emit("session.execution.succeeded")
  assert.equal(await result, "The bicycle is blue")
  assert.equal(receipts, 1)
})

test("a queued text carries the same owner and phone tags without a Hold flag", async t => {
  const { state, ctx, ask } = fixture(t)
  const prompt = ctx.session.prompt
  ctx.session.prompt = async input => {
    state.history = [idle(), user(input.id), final("Done"), idle()]
    return prompt(input)
  }
  assert.equal(await ask("check", { type: "sms", id: "SM1" }), "Done")
  const [input] = state.prompts
  assert.equal(input.delivery, "queue")
  assert.deepEqual(input.metadata, { "unbound.phone": "sms", "unbound.owner": true })
})

test("does not queue a voice prompt when a permission or form is waiting", async t => {
  const { state, ask, ctx, emit, sessionID } = fixture(t)
  const options = { onAccepted() { assert.fail("a refused turn cannot be acknowledged") } }
  state.permissions = [{ id: "permission" }]
  assert.equal(await ask("continue", options), undefined)
  state.permissions = []
  state.forms = [{ id: "question" }]
  assert.equal(await ask("answer", options), undefined)
  state.forms = []
  ctx.permission.list = async () => {
    emit("form.created", { form: { sessionID } })
    await new Promise(resolve => setImmediate(resolve))
    return []
  }
  assert.equal(await ask("continue", options), undefined)
  assert.deepEqual(state.prompts, [])
})

test("an incorrect native receipt never acknowledges a call", async t => {
  const { state, ask } = fixture(t)
  state.busy = false
  const options = { onAccepted() { assert.fail("an incorrect receipt cannot be acknowledged") } }
  for (const badReceipt of [
    { sessionID: "ses_other" }, { id: "msg_other" }, { type: "synthetic" },
  ]) {
    state.receipt = receipt => ({ ...receipt, ...badReceipt })
    assert.equal(await ask("check stock receipt", options), undefined)
  }
})

test("a prompt that plugins relabel or that fails after admission is still received and answered", async t => {
  const { state, ctx, emit, ask, sessionID } = fixture(t)
  const prompt = ctx.session.prompt
  const cases = [
    receipt => ({ ...receipt, delivery: "steer" }),
    receipt => ({ ...receipt, payload: { text: receipt.payload.text + " More context.", metadata: { "other.plugin": null } } }),
    async receipt => {
      emit("session.inbox.enqueued", { sessionID, inboxID: receipt.id, item: { delivery: "steer" } })
      await new Promise(resolve => setImmediate(resolve))
      throw new Error("Receipt lost")
    },
    () => { throw new Error("Receipt lost") },
  ]
  for (const [index, receipt] of cases.entries()) {
    let accepted = 0
    ctx.session.prompt = async input => {
      const result = await prompt(input)
      state.history = [idle(), user(input.id), final(`Answer ${index}`), idle()]
      return receipt(result)
    }
    assert.equal(await ask("what's going on?", { onAccepted() { accepted++ } }), `Answer ${index}`)
    assert.equal(accepted, 1)
  }
})

test("two voice requests received before either reply do not read each other's native turns", async t => {
  const { state, emit, ask } = fixture(t)
  const first = Promise.withResolvers()
  const second = Promise.withResolvers()
  const one = ask("first", { onAccepted: first.resolve })
  const two = ask("second", { onAccepted: second.resolve })
  assert.equal(await Promise.race([first.promise.then(() => "first accepted"), one]), "first accepted")
  assert.equal(await Promise.race([second.promise.then(() => "second accepted"), two]), "second accepted")
  const [a, b] = state.prompts
  assert.match(a.text, /\n\nfirst$/)
  assert.match(b.text, /\n\nsecond$/)
  assert.notEqual(a.id, b.id)

  state.history = [user(a.id), assistant("First answer"), idle(), user(b.id), user("another"), assistant("Mixed answer"), idle()]
  emit("session.idle")
  assert.deepEqual(await Promise.all([one, two]), ["First answer", "Mixed answer"])
})

test("a second confirmed queue delivery closes the first answer without waiting for the whole channel to go idle", async t => {
  const { state, emit, ask, sessionID } = fixture(t)
  const accepted = Promise.withResolvers()
  const result = ask("first", { onAccepted: accepted.resolve })
  await accepted.promise
  const id = state.prompts[0].id
  emit("session.inbox.enqueued", { sessionID, inboxID: "next", item: { delivery: "queue" } })
  emit("session.inbox.delivered", { sessionID, inboxID: "next" })
  state.history = [user(id), final("First answer"), user("next"), assistant("Unrelated partial text")]
  assert.equal(await result, "First answer")
})

test("a prompt changed to steer gets the answer of the turn it joined", async t => {
  const { state, emit, ask, sessionID } = fixture(t)
  const accepted = Promise.withResolvers()
  const result = ask("check", { onAccepted: accepted.resolve })
  await accepted.promise
  const id = state.prompts[0].id
  emit("session.inbox.enqueued", { sessionID, inboxID: id, item: { delivery: "queue" } })
  emit("session.inbox.delivery.changed", { sessionID, inboxID: id, delivery: "steer" })
  emit("session.inbox.delivered", { sessionID, inboxID: id })
  state.history = [user("earlier"), { ...assistant("Tool progress"), finish: "tool-calls" },
    user(id), final("Combined answer"), idle()]
  emit("session.idle")
  assert.equal(await result, "Combined answer")
})

test("aborting before native submission leaves no prompt", async t => {
  const { state, ctx, ask } = fixture(t)
  const caller = new AbortController()
  const checking = Promise.withResolvers()
  const permission = Promise.withResolvers()
  ctx.permission.list = () => { checking.resolve(); return permission.promise }
  const result = Promise.allSettled([ask("check", { signal: caller.signal })])
  const wait = await Promise.race([checking.promise.then(() => "checked"), result])
  assert.equal(wait, "checked")
  caller.abort()
  permission.resolve([])
  await result
  assert.deepEqual(state.prompts, [])
})

test("an admitted prompt keeps running when the voice listener disconnects", async t => {
  const { state, ctx, ask } = fixture(t)
  state.busy = false
  const caller = new AbortController()
  const accepted = Promise.withResolvers()
  const finish = Promise.withResolvers()
  const prompt = ctx.session.prompt
  ctx.session.abort = () => assert.fail("voice must never abort a native turn")
  ctx.session.prompt = async input => {
    const receipt = await prompt(input)
    void finish.promise.then(() => state.history.push(user(input.id), assistant("Native result"), idle()))
    return receipt
  }
  const result = ask("finish in the app", { signal: caller.signal, onAccepted: accepted.resolve })
  assert.equal(await Promise.race([accepted.promise.then(() => "accepted"), result]), "accepted")
  caller.abort()
  assert.equal(await result, needsApp)
  finish.resolve()
  await finish.promise
  assert.equal(completedAnswer(state.history, state.prompts[0].id), "Native result")
})
