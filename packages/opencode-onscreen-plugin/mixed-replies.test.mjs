import assert from "node:assert/strict"
import test from "node:test"
import { preview as rolePreview } from "../unbound-role-selector/alerts.mjs"
import plugin from "./index.mjs"
import { confirmedQuiet, kindOf, turnsOf } from "./news.mjs"
import { failureProse, marker, mixedQuietOrders, protectedSuffixes, quietReplyCases } from "../unbound-role-selector/quiet-suffix-cases.mjs"

const action = "Upload a new certificate."
const quiet = "<quiet>No update.</quiet>"
const text = (text) => ({ type: "text", text })
const assistant = (id, ...parts) => ({ id, type: "assistant", finish: "stop", content: parts.map(text) })
const progress = "I’ll inspect the build logs."
const tool = { type: "tool", id: "tool_read", name: "read", state: { status: "completed" } }
const working = (...closing) => ({ ...assistant("working"), content: [text(progress), tool, ...closing.map(text)] })
const prior = { id: "prior", type: "idle", outcome: "succeeded" }
const report = { type: "synthetic", metadata: { source: "subagent" } }
const background = (...messages) => [prior, report, ...messages, { id: "idle", type: "idle", outcome: "succeeded" }]
const turn = (id, ...replies) => [
  { type: "user", content: [text("What should I do?")] }, ...replies, { id, type: "idle" },
]

/** OpenCode supplies the finished history, then runs the send hook before delivery. */
let fixtureID = 0
async function fixture(t, history, { open = false, active = false, readFails = false, outcome = "succeeded",
  quietLines = true, newsOnly = true, session = {} } = {}) {
  const sessionID = `chat-${++fixtureID}`
  const idle = Date.now() - 100
  const messages = history.map((message, i) => ({ ...message, time: { created: idle - history.length + i + 1 } }))
  const asks = []
  let send
  const stop = await plugin.setup({
    options: { answerMs: 1, settleMs: 1, recheckMs: 1, newsOnly, ...(quietLines === null ? {} : { quietLines }) },
    rpc: { register: async (_, handlers) => ({
      events: { emit: async (_, event) => {
        asks.push(event.type)
        if (open && event.type !== "plugin") await handlers.seen({ ask: event.ask })
      } },
    }) },
    experimental: { push: { hook: async (_, run) => { send = run } } },
    session: {
      context: async () => {
        if (readFails) throw new Error("Transcript unavailable")
        return messages
      },
      get: async () => ({ id: sessionID, outcome, time: { idle, ...(active && { busy: idle + 1 }) }, ...session }),
      list: async () => ({ data: [] }),
    },
    event: { async *subscribe() {} },
  })
  t.after(() => stop?.())
  return { asks, async push(fields = {}) {
    const event = { id: sessionID, sessionID, type: "turn", body: "Finished", skip: false, ...fields }
    await send(event)
    return event
  } }
}

for (const [label, replies, last, preview] of [
  ["an earlier visible message before a quiet final step", [assistant("answer", action), assistant("last", quiet)], quiet, action],
  ["a visible text part before a quiet part", [assistant("answer", action, quiet)], `${action}\n${quiet}`, action],
  ["a hidden text part before a visible part", [assistant("answer", quiet, action)], `${quiet}\n${action}`, action],
  ["two visible text parts", [assistant("answer", action, "Then retry.")], `${action}\nThen retry.`, `${action}\nThen retry.`],
]) {
  test(`native push keeps ${label}`, async (t) => {
    const { push } = await fixture(t, turn("idle", ...replies))
    const data = { outcome: "succeeded", text: last, messageID: replies.at(-1).id, idleMessageID: "idle" }
    const event = await push({ data })
    assert.equal(event.skip, false)
    assert.deepEqual(event.data, { ...data, text: preview, messageID: "answer" })
  })
}

test("a turn containing only quiet text parts stays silent", async (t) => {
  const { push } = await fixture(t, background(assistant("last", "<quiet>No ", "update.</quiet>")))
  const data = { text: "<quiet>No \nupdate.</quiet>", messageID: "last", idleMessageID: "idle", outcome: "succeeded" }
  assert.equal((await push({ data })).skip, true)
})

for (const { order, layout, parts, folds, expected } of mixedQuietOrders) {
  test(`mixed quiet reply follows the native On-Screen path (${order}, ${layout})`, async (t) => {
    const { push } = await fixture(t, background(assistant("last", ...parts)))
    const data = { text: parts.join("\n").trim(), messageID: "last", idleMessageID: "idle", outcome: "succeeded" }
    const event = await push({ data })
    assert.equal(event.skip, folds)
    if (!folds) assert.equal(event.data.text.replace(/\s+/gu, " "), expected)
  })
}

for (const { id, turn: origin, parts, visibleText, alert } of quietReplyCases) {
  test(`shared quiet reply contract in On-Screen: ${id}`, async (t) => {
    const answer = assistant("last", ...parts)
    const history = origin === "owner" ? [prior, ...turn("idle", answer)] : background(answer)
    const { push } = await fixture(t, history)
    const data = { text: parts.join("\n").trim(), messageID: "last", idleMessageID: "idle", outcome: "succeeded" }
    const event = await push({ data })
    assert.equal(event.skip, !alert)
    if (alert) assert.equal(event.data.text.replace(/\s+/gu, " "), visibleText.replace(/\s+/gu, " "))
  })
}

test("a terminal quiet suffix on the same text part folds a native worker reply", async (t) => {
  const text = `${progress}\n${quiet}`
  const { push } = await fixture(t, background(assistant("last", text)))
  const data = { text, messageID: "last", idleMessageID: "idle", outcome: "succeeded" }
  assert.equal((await push({ data })).skip, true)
})

test("a terminal suffix without a prior idle keeps its prose for the native alert", async (t) => {
  const body = "The report is ready."
  const data = { text: body + "\n" + quiet, messageID: "last", idleMessageID: "idle", outcome: "succeeded" }
  const { push } = await fixture(t, background(assistant("last", data.text)).slice(1))
  const event = await push({ data })
  assert.equal(event.skip, false)
  assert.equal(event.data.text, body)
})

test("a colon-introduced example remains literal across text parts in On-Screen", async (t) => {
  const intro = "Workers now end with this line:"
  const { push } = await fixture(t, background(assistant("last", intro, quiet)))
  const data = { text: intro + "\n" + quiet, messageID: "last", idleMessageID: "idle", outcome: "succeeded" }
  const event = await push({ data })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, data)
})

test("a separate quiet closer cannot swap a failure preview for older work", async (t) => {
  const { push } = await fixture(t, background(
    assistant("older", "The older deployment finished."),
    { type: "synthetic", metadata: { source: "subagent", state: "error" } },
    { ...working(), id: "failure", content: [text(failureProse), working().content.at(-1)] },
    assistant("last", quiet),
  ))
  // The Role hook has already recovered the failure from before the closer.
  const data = { text: failureProse, messageID: "failure", idleMessageID: "idle", outcome: "succeeded" }
  const event = await push({ data, body: failureProse })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, data)
  assert.equal(event.body, failureProse)
})

test("a later unrelated pre-tool note cannot replace a protected failure", async (t) => {
  const { push } = await fixture(t, background(
    { type: "synthetic", metadata: { source: "subagent", state: "error" } },
    assistant("failure", failureProse), report, working(), assistant("last", quiet),
  ))
  const data = { text: failureProse, messageID: "failure", idleMessageID: "idle", outcome: "succeeded" }
  const event = await push({ data, body: failureProse })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, data)
})

test("a delayed scoped Role failure keeps its text after unrelated turns", async (t) => {
  const { push } = await fixture(t, [prior, { type: "synthetic", metadata: { source: "subagent", state: "error" } },
    assistant("failure", failureProse + "\n" + quiet), { id: "protected", type: "idle", outcome: "succeeded" },
    report, assistant("other", "A newer but unrelated result."), { id: "other-idle", type: "idle", outcome: "succeeded" },
    report, assistant("last", quiet), { id: "idle", type: "idle", outcome: "succeeded" },
  ])
  const data = { kind: "unbound.protected-reply", messageID: "failure", idleMessageID: "protected" }
  const event = await push({ type: "plugin", data, body: failureProse })
  assert.equal(event.skip, false)
  assert.equal(event.body, failureProse)
})

test("a long action cannot replace either preview for a protected suffix", async (t) => {
  const button = '<quick_action kind="task" label="Inspect logs">' + "Synthetic action. ".repeat(42) + '</quick_action>'
  const raw = [failureProse, button, quiet].join("\n")
  const { push } = await fixture(t, background({ type: "synthetic", metadata: { source: "subagent", state: "error" } }, assistant("last", raw)))
  const native = await push({ data: { text: raw.slice(-500), messageID: "last", idleMessageID: "idle", outcome: "succeeded" } })
  assert.equal(native.skip, false)
  assert.equal(native.data.text, failureProse)
  const supplemental = await push({ type: "plugin", body: raw })
  assert.equal(supplemental.skip, false)
  assert.equal(supplemental.body, failureProse)
})

for (const [label, content] of [
  ["adjacent parts", [failureProse, '<quick_action kind="task" label="Inspect logs">' + "Sample. ".repeat(88) + '</quick_action>', "\n" + quiet]],
  ["Unicode line boundaries", [[failureProse, '<quick_action kind="task" label="Inspect logs">' + "Sample. ".repeat(88) + '</quick_action>', quiet].join("\u2028")]],
]) {
  test(`protected previews keep the failure across ${label}`, async (t) => {
    const transcript = background({ type: "synthetic", metadata: { source: "subagent", state: "error" } }, assistant("last", ...content))
    const { push } = await fixture(t, transcript)
    const native = await push({ data: { text: content.join("\n").slice(-500), messageID: "last", idleMessageID: "idle", outcome: "succeeded" } })
    assert.equal(native.skip, false)
    assert.equal(native.data.text, failureProse)
    const supplemental = await push({ type: "plugin", body: content.join("") })
    assert.equal(supplemental.skip, false)
    assert.equal(supplemental.body, failureProse)
  })
}

test("a lazy Markdown quote continuation stays literal through the native preview", async (t) => {
  const raw = "> The example was printed here.\n" + quiet
  const { push } = await fixture(t, turn("idle", assistant("last", raw)))
  const result = await push({ data: { text: raw, messageID: "last", idleMessageID: "idle", outcome: "succeeded" } })
  assert.equal(result.skip, false)
  assert.equal(result.data.text, raw)
})

test("an unavailable scope cannot swap a queued failure for unrelated text", async (t) => {
  const { push } = await fixture(t, [prior, report, assistant("other", "Another result."),
    { id: "other-idle", type: "idle", outcome: "succeeded" }, report, assistant("last", quiet),
    { id: "idle", type: "idle", outcome: "succeeded" },
  ])
  const data = { kind: "unbound.protected-reply", messageID: "older-failure", idleMessageID: "not-loaded" }
  const event = await push({ type: "plugin", data, body: failureProse })
  assert.equal(event.skip, false)
  assert.equal(event.body, failureProse)
})

test("a later worker preamble cannot replace the answer to a protected note", async (t) => {
  const { push } = await fixture(t, background(
    { type: "synthetic", metadata: { source: "unbound-result-return" } },
    assistant("result", failureProse), report, working(), assistant("last", quiet),
  ))
  const data = { text: failureProse, messageID: "result", idleMessageID: "idle", outcome: "succeeded" }
  const event = await push({ data, body: failureProse })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, data)
})

test("an updates note addressed to another agent folds a handoff turn to silent", () => {
  const turns = turnsOf([
    prior, handoff("ses_sender"), { type: "synthetic", metadata: { source: "unbound-updates", "unbound.repliesTo": ["ses_sender"] } },
    assistant("reply", progress + "\n" + quiet), { id: "idle", type: "idle", outcome: "succeeded" },
  ])
  assert.equal(kindOf(turns, 0, true), "silent")
})

for (const [label, input] of protectedSuffixes) {
  test(`quiet suffix keeps the current native and supplemental alert for ${label}`, async (t) => {
    const text = failureProse + "\n" + marker
    const history = [
      { type: "user", text: "What happened earlier?" }, assistant("older", "Older answer."), prior,
      ...input, assistant("last", text), { id: "idle", type: "idle", outcome: "succeeded" },
    ]
    const { push } = await fixture(t, history)
    const event = await push({ data: { text, messageID: "last", idleMessageID: "idle", outcome: "succeeded" } })
    assert.equal(event.skip, false)
    assert.equal(event.data.text, failureProse)
    for (const body of [text, failureProse]) {
      const supplemental = await push({ type: "plugin", body })
      assert.equal(supplemental.skip, false)
      assert.equal(supplemental.body, failureProse)
    }
  })
}

test("a new active turn cannot turn a proved quiet ending into a native alert", async (t) => {
  const text = `${progress}\n${quiet}`
  const { push } = await fixture(t, background(assistant("last", text)), { active: true })
  const data = { text, messageID: "last", idleMessageID: "idle", outcome: "succeeded" }
  assert.equal((await push({ data })).skip, true)
})

for (const [label, input] of [
  ["earlier failure", [report, { ...assistant("earlier"), error: { type: "fixture" } }]],
  ["worker wake after the assistant already began", [assistant("earlier"), report]],
]) {
  test(`a suffix does not hide prose with an ${label}`, async (t) => {
    const text = `${action}\n${quiet}`
    const history = [prior, ...input, assistant("last", text), { id: "idle", type: "idle", outcome: "succeeded" }]
    const { push } = await fixture(t, history)
    const data = { text, messageID: "last", idleMessageID: "idle", outcome: "succeeded" }
    const event = await push({ data })
    assert.equal(event.skip, false)
    assert.equal(event.data.text, action)
  })
}

test("the quiet suffix marker does not leak into an owner’s native preview", async (t) => {
  const text = `${action}\n${quiet}`
  const history = turn("idle", assistant("last", text))
  history.at(-1).outcome = "succeeded"
  const { push } = await fixture(t, history)
  const data = { text, messageID: "last", idleMessageID: "idle", outcome: "succeeded" }
  const event = await push({ data })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, { ...data, text: action })
})

const handoff = (sessionID) => ({ type: "user", text: "Check the certificate.", metadata: { sessionOrigin: { sessionID } } })
const handoffTurn = (...messages) => [
  prior, { type: "synthetic", metadata: { source: "unbound-movement" } }, handoff("ses_worker1"),
  ...messages, { id: "idle", type: "idle", outcome: "succeeded" },
]

const launched = { ...handoff("ses_runner"), metadata: {
  sessionOrigin: { sessionID: "ses_runner" }, "unbound.from": { kind: "agent", sessionID: "ses_runner" },
} }
const runReply = "Wrote the result file."
const finishedRun = { id: "idle", type: "idle", outcome: "succeeded" }
const runPush = { outcome: "succeeded", idleMessageID: "idle", messageID: "result", text: runReply }
const run = (...before) => [launched, ...before, assistant("result", runReply), finishedRun]
const afterFirstRun = (...inputs) => [
  launched, assistant("first-result", runReply), prior, ...inputs, assistant("result", runReply), finishedRun,
]

test("the first successful reply in a standalone agent-launched chat alerts neither natively nor through Role", async (t) => {
  const { asks, push } = await fixture(t, run({ ...assistant("worked"), finish: "tool-calls", content: [tool] }),
    { session: { title: "Everything", projectID: "shared-location" } })
  assert.equal((await push({ data: runPush })).skip, true)
  assert.equal((await push({ type: "plugin", body: runReply })).skip, true)
  assert.deepEqual(asks, [], "do not wait for the chat to settle or ask connected devices")
})

test("a routine continuation in a standalone agent-launched chat stays silent", async (t) => {
  const { push } = await fixture(t, afterFirstRun(report), { quietLines: false })
  assert.equal((await push({ data: runPush })).skip, true)
})

for (const [label, sidebar] of [
  ["Everything", { primary: true }],
  ["project", { primary: false, project: true, icon: "folder", order: 0 }],
  ["channel", { primary: false, project: false, icon: "number", order: 0 }],
]) {
  test(`an agent-launched ${label} main chat keeps its substantive reply alert`, async (t) => {
    const { asks, push } = await fixture(t, run(), { session: { metadata: { "unbound.sidebar": sidebar } } })
    assert.equal((await push({ data: runPush })).skip, false)
    assert.deepEqual(asks, ["turn", "turn"], "retain end-of-work grouping")
  })
}

for (const [label, participated] of [
  ["wrote", { type: "user", text: "Please keep me posted." }],
  ["reacted", { type: "synthetic", metadata: { source: "unbound-reaction", "unbound.reaction": { emoji: "👍", messageID: "first-result" } } }],
  ["answered a quick question", { type: "synthetic", metadata: { source: "unbound-reaction", "unbound.reaction": { emoji: "👍", messageID: "first-result", answer: true } } }],
  ["answered a question card", { ...assistant("card"), content: [{ ...tool, name: "question" }] }],
]) {
  test(`a later handoff still alerts after the owner ${label} in that chat`, async (t) => {
    const history = afterFirstRun(launched)
    history.splice(2, 0, participated)
    const { push } = await fixture(t, history)
    assert.equal((await push({ data: runPush })).skip, false)
  })
}

test("a scheduled run still alerts in an agent-launched chat", async (t) => {
  const { asks, push } = await fixture(t, afterFirstRun({
    type: "synthetic", metadata: { source: "automation", automation: { id: "daily" } },
  }))
  assert.equal((await push({ data: runPush })).skip, false)
  assert.deepEqual(asks, ["turn"], "a first schedule run still alerts immediately")
})

test("failure alerts, forms, permissions and separate plugin alerts are not silenced with agent-only replies", async (t) => {
  const history = run()
  history[history.length - 1] = { ...finishedRun, outcome: "failed" }
  const { push } = await fixture(t, history, { outcome: "failed" })
  assert.equal((await push({ data: { ...runPush, outcome: "failed" } })).skip, false)
  for (const type of ["form", "permission", "plugin"]) {
    assert.equal((await push({ type, id: `${type}-test` })).skip, false)
  }
})

test("a compacted history does not prove there was no owner participation", async (t) => {
  const { push } = await fixture(t, afterFirstRun({ type: "compaction" }, launched))
  assert.equal((await push({ data: runPush })).skip, false)
})

test("only settled tools and quiet words after two cross-session prompts need no alert", async (t) => {
  const { push } = await fixture(t, handoffTurn(
    { type: "assistant", id: "tool", finish: "tool-calls", content: [tool] },
    handoff("ses_worker2"), assistant("last", quiet),
  ))
  const event = await push({ data: { outcome: "succeeded", idleMessageID: "idle", messageID: "last", text: quiet } })
  assert.equal(event.skip, true)
})

test("real words after an agent message are announced, not replaced by a placeholder", async (t) => {
  const sender = { type: "user", metadata: { "unbound.from": { kind: "agent", sessionID: "ses_sender" } } }
  const { push } = await fixture(t, [
    prior, sender, assistant("last", action), { id: "idle", type: "idle", outcome: "succeeded" },
  ])
  const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "last", text: action }
  const event = await push({ data })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, data)
})

test("cross-session alerts keep an earlier result but discard a later step's working note", async (t) => {
  const { push } = await fixture(t, handoffTurn(assistant("result", action), working(quiet)))
  const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "working", text: `${progress}\n${quiet}` }
  const event = await push({ data })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, { ...data, messageID: "result", text: action })
})

test("conflicting handoff IDs do not prove a quiet cross-session turn", async (t) => {
  const ambiguous = { type: "user", metadata: {
    sessionOrigin: { sessionID: "ses_native" }, "unbound.from": { kind: "agent", sessionID: "ses_other" },
  } }
  const { push } = await fixture(t, handoffTurn(ambiguous, assistant("last", quiet)))
  const event = await push({ data: { outcome: "succeeded", idleMessageID: "idle", messageID: "last", text: quiet } })
  assert.equal(event.skip, false)
})

for (const [label, part] of [
  ["an unsettled tool", { ...tool, state: { status: "running" } }],
  ["a created artifact", { ...tool, name: "artifact_create" }],
  ["a file for the owner", { ...tool, state: { status: "completed", content: [{ type: "file", mime: "application/pdf" }] } }],
]) {
  test(`canonical handoff text does not hide ${label}`, async (t) => {
    const { push } = await fixture(t, handoffTurn(
      { type: "assistant", id: "tool", finish: "tool-calls", content: [part] },
      handoff("ses_worker2"), assistant("last", quiet),
    ))
    const event = await push({ data: { outcome: "succeeded", idleMessageID: "idle", messageID: "last", text: quiet } })
    assert.equal(event.skip, false)
  })
}

for (const [label, trigger] of [
  ...["subagent", "shell", "codemode", "automation", "unbound-check", "unbound-finish"].map((source) => [source, { type: "synthetic", metadata: { source } }]),
  ["ledger check", { type: "synthetic", metadata: { source: "unbound-ledger", check: true } }],
  ["session origin", handoff("worker")],
  ["agent sender", { type: "user", text: "Check the certificate.", metadata: { "unbound.from": { kind: "agent", sessionID: "worker" } } }],
]) {
  test(`quiet after a tool hides working notes (trigger: ${label})`, async (t) => {
    const replies = label === "shell" ? [working(quiet)] : [working(), assistant("closing", quiet)]
    const last = replies.at(-1)
    const { push } = await fixture(t, [prior, trigger, ...replies, { id: "idle", type: "idle", outcome: "succeeded" }])
    const data = { outcome: "succeeded", idleMessageID: "idle", messageID: last.id, text: last.content.filter((part) => part.type === "text").map((part) => part.text).join("\n") }
    assert.equal((await push({ data })).skip, true)
    assert.equal((await push({ type: "plugin", body: quiet, data: {} })).skip, true)
  })
}

test("a later tool step does not hide a previous step's result", async (t) => {
  const { push } = await fixture(t, background(assistant("result", action), working(), assistant("closing", quiet)))
  const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "closing", text: quiet }
  const event = await push({ data })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, { ...data, messageID: "result", text: action })
})

test("a malformed tool does not hide prose after the last valid tool", async (t) => {
  const step = working(action)
  step.content.push({ type: "tool", name: "read", state: { status: "completed" } })
  const { push } = await fixture(t, background(step, assistant("closing", quiet)))
  const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "closing", text: quiet }
  const event = await push({ data })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, { ...data, messageID: "working", text: action })
})

test("steering does not revive an earlier note or suppress the owner's alert", async (t) => {
  const { push } = await fixture(t, background(working(), { type: "user", text: "Please check the date too." }, assistant("closing", quiet)))
  const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "working", text: progress }
  const event = await push({ data })
  assert.equal(event.skip, false)
  assert.equal(event.data.text, "The turn finished without a written answer.")
})

for (const [label, state] of [
  ["answered", { status: "completed" }],
  ["skipped", { status: "error", error: { message: "The user skipped this question. Carry on without an answer where you can, and don't take it as a yes." } }],
]) {
  test(`a ${label} card keeps following prose in the same step`, async (t) => {
    const step = { ...assistant("card"), content: [
      text(progress), { ...tool, id: "tool_question", name: "question", state }, text(action), tool,
    ] }
    const { push } = await fixture(t, background(step))
    const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "card", text: `${progress}\n${action}` }
    const event = await push({ data })
    assert.equal(event.skip, false)
    assert.deepEqual(event.data, { ...data, text: action })
  })
}

for (const [label, toolState, folded] of [
  ["streaming arguments", { state: { status: "streaming" } }, false],
  ["error without execution", { state: { status: "error" } }, false],
  ["error with malformed execution time", { state: { status: "error" }, time: { ran: 1.5 } }, false],
  ["running", { state: { status: "running" } }, true],
  ["error after running", { state: { status: "error" }, time: { ran: 1 } }, true],
  ["hosted input error without time.ran", { state: { status: "error" }, executed: true }, false],
]) {
  test(`tool execution evidence controls folding: ${label}`, async (t) => {
    const step = { ...assistant("step"), content: [text(progress), { ...tool, ...toolState }, text(action)] }
    const { push } = await fixture(t, background(step))
    const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "step", text: `${progress}\n${action}` }
    const event = await push({ data })
    assert.equal(event.skip, false)
    assert.deepEqual(event.data, { ...data, text: folded ? action : data.text })
  })
}

for (const [label, quietLines, closing, preview] of [
  ["plain text", true, action, action],
  ["wrapped text", true, `<quiet>${action}</quiet>`, action],
  ["unwrapped text when quiet lines are off", false, `<quiet>${action}</quiet>`, action],
]) {
  test(`a substantive closing survives a pre-tool note: ${label}`, async (t) => {
    const { push } = await fixture(t, background(working(closing)), { quietLines })
    const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "working", text: `${progress}\n${closing}` }
    const event = await push({ data })
    assert.equal(event.skip, false)
    assert.deepEqual(event.data, { ...data, text: preview })
  })
}

for (const [label, leading] of [
  ["owner", [prior, { type: "user" }]],
  ["steered", [prior, report, { type: "user", metadata: { "unbound.owner": true, sessionOrigin: { sessionID: "worker" } } }]],
  ["completed card", [prior, report, { ...assistant("card"), content: [{ ...tool, name: "question" }] }]],
  ["paged", [report]],
  ["compacted", [prior, report, { type: "compaction" }]],
  ["unknown", [prior, { type: "synthetic", metadata: { source: "unknown" } }]],
  ["ambiguous context before a synthetic wake", [prior, { type: "synthetic", metadata: { source: "unknown" } }, report]],
  ["conflicting provenance", [prior, { type: "user", metadata: { sessionOrigin: { sessionID: "other" }, "unbound.from": { kind: "agent", sessionID: "worker" } } }, report]],
  ["missing agent sender ID", [prior, { type: "user", metadata: { sessionOrigin: { sessionID: "worker" }, "unbound.from": { kind: "agent" } } }, report]],
  ["empty agent sender ID", [prior, { type: "user", metadata: { sessionOrigin: { sessionID: "worker" }, "unbound.from": { kind: "agent", sessionID: "" } } }, report]],
]) {
  test(`earlier prose stays visible before a quiet closing (${label})`, async (t) => {
    const { push } = await fixture(t, [...leading, working(), assistant("closing", quiet), { id: "idle", type: "idle", outcome: "succeeded" }])
    const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "closing", text: quiet }
    const event = await push({ data })
    assert.equal(event.skip, false)
    assert.deepEqual(event.data, { ...data, messageID: "working", text: progress })
  })
}

test("a verified handoff establishes an origin after ambiguous context", async (t) => {
  const { push } = await fixture(t, [
    prior, { type: "synthetic", metadata: { source: "unknown" } },
    handoff("worker"),
    working(), assistant("closing", quiet), { id: "idle", type: "idle", outcome: "succeeded" },
  ])
  const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "closing", text: quiet }
  const event = await push({ data })
  assert.equal(event.skip, false)
  assert.equal(event.data.text, "The turn finished without a written answer.")
})

test("contextual asides neither prove nor block a synthetic wake", async (t) => {
  const asides = ["unbound-movement", "unbound-ledger", "unbound-notes", "unbound-reaction"]
    .map((source) => ({ type: "synthetic", metadata: { source } }))
  for (const wake of [[], [report]]) {
    const { push } = await fixture(t, [prior, ...asides, ...wake, working(), assistant("closing", quiet), { id: "idle", type: "idle", outcome: "succeeded" }])
    const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "closing", text: quiet }
    const event = await push({ data })
    assert.equal(event.skip, wake.length > 0)
    if (!wake.length) assert.equal(event.data.text, progress)
  }
})

test("a failed background turn keeps the error without a pre-tool preview", async (t) => {
  const history = background(working())
  history.at(-1).outcome = "failed"
  const { push } = await fixture(t, history, { outcome: "failed" })
  const data = { outcome: "failed", idleMessageID: "idle", messageID: "working", error: { message: "Timed out." } }
  const event = await push({ body: "Failed", data: { ...data, text: progress } })
  assert.equal(event.skip, false)
  assert.equal(event.body, "Failed")
  assert.deepEqual(event.data, data)
})

test("a native failure ending in pure quiet keeps its error and turn identity", async (t) => {
  const { push } = await fixture(t, turn("idle", assistant("last", quiet)), { outcome: "failed" })
  const failed = { text: quiet, messageID: "last", idleMessageID: "idle", outcome: "failed", error: { message: "Timed out." } }
  const event = await push({ body: "Failed", data: failed })
  assert.equal(event.skip, false)
  assert.equal(event.body, "Failed")
  const { text, ...visibleFailure } = failed
  assert.deepEqual(event.data, visibleFailure)
})

test("a delayed native push uses its own idle ID rather than newer history", async (t) => {
  const { push } = await fixture(t, [
    ...turn("previous", assistant("old", "Old answer.")),
    ...turn("matched", assistant("answer", action), assistant("closing", quiet)),
    ...turn("newer", assistant("recent", "A different answer.")),
  ])
  const event = await push({ data: { outcome: "succeeded", idleMessageID: "matched", messageID: "closing", text: quiet } })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, { outcome: "succeeded", idleMessageID: "matched", messageID: "answer", text: action })
})

test("late Role pushes retain a visible preview or recover it from a quiet-only body", async (t) => {
  const { push } = await fixture(t, turn("idle", assistant("answer", action), assistant("last", quiet)))
  for (const body of [action, quiet]) {
    const event = await push({ type: "plugin", data: {}, body })
    assert.equal(event.skip, false)
    assert.equal(event.body, action)
  }
})

test("a preview already repaired by Role stays intact", async (t) => {
  const { push } = await fixture(t, turn("idle", assistant("answer", `**${action}**`), assistant("last", quiet)))
  const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "answer", text: action }
  const event = await push({ body: action, data })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, data)
})

test("a native owner fallback after an interjection does not borrow a worker's earlier text", async (t) => {
  const { push } = await fixture(t, background(
    assistant("worker", action),
    { type: "user", text: "Did signing finish?" },
    assistant("owner", quiet),
  ))
  const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "owner", text: "No visible reply" }
  const event = await push({ data })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, { ...data, text: "The turn finished without a written answer." })
})

test("a session-ID Role push keeps literal quiet markers and examples", async (t) => {
  const literal = "The literal <quiet> marker is invalid. Retry signing."
  const example = "Use `<quiet>example</quiet>` only as a complete text part."
  const { push } = await fixture(t, turn("idle", assistant("answer", literal, example)))
  for (const body of [literal, example]) {
    const event = await push({ type: "plugin", data: {}, body })
    assert.equal(event.skip, false)
    assert.equal(event.body, body)
  }
})

test("a visible code example does not inherit an older hidden part's meaning", async (t) => {
  const example = "<quiet>example</quiet>"
  const { push } = await fixture(t, [
    ...turn("past", assistant("hidden", example)),
    ...turn("idle", assistant("example", `\`\`\`xml\n${example}\n\`\`\``)),
  ])
  const event = await push({ type: "plugin", data: {}, body: example })
  assert.equal(event.skip, false)
  assert.equal(event.body, example)
})

test("an old canonical Role payload without proven background does not borrow a newer reply", async (t) => {
  const { push } = await fixture(t, [
    ...turn("past", assistant("earlier", action), assistant("quiet", quiet)),
    ...turn("idle", assistant("answer", "A newer answer.")),
  ])
  const event = await push({ type: "plugin", data: {}, body: quiet })
  assert.equal(event.skip, false)
  assert.equal(event.body, "The turn finished without a written answer.")
})

test("rebuilding a clipped native preview removes wrapper markup but keeps substantive prose", async (t) => {
  const literal = "The literal <quiet> marker is invalid. Retry signing."
  const hidden = `<quiet>${"private text ".repeat(55)}</quiet>`
  const { push } = await fixture(t, turn("idle", assistant("answer", literal, hidden)))
  const clipped = Array.from(`${literal}\n${hidden}`).slice(-500).join("")
  assert.equal(clipped.includes("<quiet>"), false)
  const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "answer", text: clipped }
  const event = await push({ data })
  assert.equal(event.skip, false)
  assert.deepEqual(event.data, { ...data, text: Array.from(`${literal}\n${"private text ".repeat(55).trim()}`).slice(-499).join("") })
})

test("a failed native turn unwraps clipped substantive prose but preserves a literal marker", async (t) => {
  const literal = "The literal <quiet> marker is invalid. Retry signing."
  const hidden = `<quiet>${"private text ".repeat(55)}</quiet>`
  const { push } = await fixture(t, turn("idle", assistant("visible", literal), assistant("private", hidden)), { outcome: "failed" })
  const data = { outcome: "failed", idleMessageID: "idle", error: { message: "Timed out." } }
  const clipped = Array.from(hidden).slice(-500).join("")
  const failed = await push({ body: "Failed", data: { ...data, messageID: "private", text: clipped } })
  assert.equal(failed.skip, false)
  assert.deepEqual(failed.data, { ...data, messageID: "private", text: Array.from("private text ".repeat(55).trim()).slice(-499).join("") })
  const example = await push({ body: "Failed", data: { ...data, messageID: "visible", text: literal } })
  assert.equal(example.skip, false)
  assert.deepEqual(example.data, { ...data, messageID: "visible", text: literal })
})

test("normal on-screen suppression and plugin alert ownership are unchanged", async (t) => {
  const { asks, push } = await fixture(t, turn("idle", assistant("answer", action)), { open: true })
  assert.equal((await push({ data: { outcome: "succeeded", idleMessageID: "idle", text: action } })).skip, true)
  for (const [id, skip] of [
    ["unbound.proactive.quiet-summary:chat:all:chat", true],
    ["unbound.proactive.quiet-summary:plugin:all:chat", false],
    ["unbound.limits:chat", false],
  ]) assert.equal((await push({ id, type: "plugin", data: {}, body: quiet })).skip, skip, id)
  assert.deepEqual(asks, ["turn", "turn", "plugin", "plugin"])
})

for (const [label, history, options, suppress] of [
  ["settled background", background(assistant("answer", "<quiet>No ", "update.</quiet>")), {}, true],
  ["partial history", background(assistant("answer", quiet)).slice(1), {}, false],
  ["history unavailable", [], { readFails: true }, false],
  ["compacted history", background({ type: "compaction" }, assistant("answer", quiet)), {}, false],
  ["missing assistant finish", background({ ...assistant("answer", quiet), finish: undefined }), {}, false],
  ["unfinished turn", background(assistant("answer", quiet)).slice(0, -1), { active: true }, false],
  ["active session", background(assistant("answer", quiet)), { active: true }, false],
  ["unknown cause", [prior, { type: "synthetic", metadata: { source: "unknown" } }, assistant("answer", quiet), { id: "idle", type: "idle", outcome: "succeeded" }], {}, false],
  ["owner request", [prior, ...turn("idle", assistant("answer", quiet))], {}, false],
  ["owner interjection", background({ type: "user", metadata: { "unbound.owner": true, sessionOrigin: "native" } }, assistant("answer", quiet)), {}, false],
  ["completed card", background({ type: "assistant", content: [{ type: "tool", name: "question", state: { status: "completed" } }] }, assistant("answer", quiet)), {}, false],
  ["owner-answer reaction", background({ type: "synthetic", metadata: { source: "unbound-reaction", "unbound.reaction": { answer: true } } }, assistant("answer", quiet)), {}, false],
  ["on-screen owner request", [prior, ...turn("idle", assistant("answer", quiet))], { open: true }, true],
]) {
  test(`canonical-only ${label} follows the visibility rule`, async (t) => {
    const { push } = await fixture(t, history, options)
    const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "answer", text: quiet }
    const event = await push({ data })
    assert.equal(event.skip, suppress)
    if (!suppress) {
      assert.equal(event.data.text, label === "completed card" ? "The conversation asked a question." : "The turn finished without a written answer.")
      assert.equal(event.data.idleMessageID, "idle")
      assert.equal(event.data.messageID, "answer")
    }
  })
}

test("substantive wrappers become plain text without altering code or inline examples", async (t) => {
  const prose = "Upload a new certificate."
  const inline = "Use <quiet>this</quiet> only as an example."
  const code = "\x60\x60\x60xml\n<quiet>No update.</quiet>\n\x60\x60\x60"
  for (const [parts, expected] of [
    [[`<quiet>${prose}</quiet>`], prose],
    [["<qui", `et>${prose}`, "</qui", "et>"], prose],
    [["<quiet>No update!</quiet>"], "No update!"],
    [[inline, code], `${inline}\n${code}`],
    [[code.split("\n")[0], quiet, code.split("\n")[2]], code],
  ]) {
    const { push } = await fixture(t, background(assistant("answer", ...parts)))
    const event = await push({ data: { outcome: "succeeded", idleMessageID: "idle", messageID: "answer", text: parts.join("\n") } })
    assert.equal(event.skip, false)
    assert.equal(event.data.text, expected)
  }
})

test("a body-only Role notification unwraps transcript prose, or gives an uncertain canonical fallback", async (t) => {
  for (const [body, expected] of [[`<quiet>${action}</quiet>`, action], [quiet, "The turn finished without a written answer."]]) {
    const { push } = await fixture(t, turn("idle", assistant("answer", body)))
    const event = await push({ type: "plugin", data: {}, body })
    assert.equal(event.skip, false)
    assert.equal(event.body, expected)
    assert.deepEqual(event.data, {})
  }
})

test("native suppression needs the push's own idle and assistant IDs", async (t) => {
  const { push } = await fixture(t, background(assistant("answer", quiet)))
  for (const fields of [{ idleMessageID: "idle" }, { messageID: "answer" }, { idleMessageID: "unknown", messageID: "answer" }]) {
    const event = await push({ data: { ...fields, text: quiet, outcome: "succeeded" } })
    assert.equal(event.skip, false)
    assert.deepEqual(event.data, { ...fields, text: "The turn finished without a written answer.", outcome: "succeeded" })
  }
})

for (const quietLines of [false, null, "true"]) {
  test(`quietLines ${quietLines ?? "omitted"} keeps stock and Role delivery but removes wrappers from previews`, async (t) => {
    const example = "<quiet>Upload a new certificate.</quiet>"
    for (const [history, preview] of [
      [background(assistant("answer", quiet)), quiet],
      [turn("idle", assistant("answer", example)), example],
      [turn("idle", assistant("answer", quiet)), quiet],
      [[assistant("answer", quiet)], quiet],
    ]) {
      const { push } = await fixture(t, history, { quietLines })
      const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "answer", text: preview }
      const native = await push({ data })
      assert.equal(native.skip, false)
      const words = preview.replace(/^<quiet>|<\/quiet>$/g, "")
      assert.equal(native.body, preview === example ? words : "Finished")
      assert.deepEqual(native.data, { ...data, text: words })
      const roleFixture = await fixture(t, history, { quietLines })
      const role = await roleFixture.push({ type: "plugin", data: {}, body: preview })
      assert.equal(role.skip, false)
      assert.equal(role.body, words)
    }
  })
}

test("quietLines off unwraps native failure text without changing on-screen handling", async (t) => {
  const data = { outcome: "failed", idleMessageID: "idle", messageID: "answer", text: quiet, error: { message: "Timed out" } }
  for (const open of [false, true]) {
    const { push } = await fixture(t, turn("idle", assistant("answer", quiet)), { outcome: "failed", quietLines: false, open })
    const event = await push({ body: "Failed", data })
    assert.equal(event.skip, open)
    assert.deepEqual(event.data, { ...data, text: "No update." })
  }
})

test("quietLines off groups canonical and ordinary worker news in the same way", async (t) => {
  for (const preview of [quiet, "A worker finished."]) {
    const { push } = await fixture(t, background(assistant("answer", preview)), { quietLines: false })
    const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "answer", text: preview }
    assert.equal((await push({ data })).skip, false)
    assert.equal((await push({ data })).skip, true, "the first unread alert already covers this worker report")
  }
})

for (const legacy of ["No visible reply", "Open the conversation to check for a visible reply."]) {
  test(`a matched handoff-only turn with legacy fallback stays silent: ${legacy}`, async (t) => {
    const { push } = await fixture(t, handoffTurn(assistant("last")))
    const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "last", text: legacy }
    assert.equal((await push({ data })).skip, true)
  })

  test(`a native legacy fallback recovers a written reply: ${legacy}`, async (t) => {
    const { push } = await fixture(t, handoffTurn(assistant("result", action), assistant("last")))
    const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "last", text: legacy }
    const event = await push({ data })
    assert.equal(event.skip, false)
    assert.deepEqual(event.data, { ...data, messageID: "result", text: action })
  })

  test(`an unmatched legacy preview becomes an honest fallback: ${legacy}`, async (t) => {
    const { push } = await fixture(t, [])
    const event = await push({ data: { outcome: "succeeded", idleMessageID: "elsewhere", text: legacy } })
    assert.equal(event.skip, false)
    assert.equal(event.data.text, "The turn finished without a written answer.")
    const role = await push({ type: "plugin", body: legacy })
    assert.equal(role.body, "The turn finished without a written answer.")
  })
}

test("a skipped question with no closing prose keeps the question fallback", async (t) => {
  const step = { ...assistant("card"), content: [
    text(progress), { ...tool, name: "question", state: { status: "error", error: {
      message: "The user skipped this question. Carry on without an answer where you can, and don't take it as a yes.",
    } } },
  ] }
  const { push } = await fixture(t, handoffTurn(step))
  const event = await push({ data: { outcome: "succeeded", idleMessageID: "idle", messageID: "card", text: "No visible reply" } })
  assert.equal(event.skip, false)
  assert.equal(event.data.text, "The conversation asked a question.")
})

for (const extras of [
  { files: [{ path: "certificate.pdf" }] },
  { content: [{ type: "file", mime: "application/pdf" }] },
  { metadata: { ...handoff("ses_worker1").metadata, "unbound.replyTo": "msg_previous" } },
  { text: "You are a subagent spawned by another session. Check the certificate." },
]) {
  test(`a rich handoff keeps written prose before a tool: ${Object.keys(extras)[0]}`, async (t) => {
    const history = handoffTurn(working("<quiet> </quiet>"))
    history[2] = { ...history[2], text: "Check the certificate.", ...extras }
    const { push } = await fixture(t, history)
    const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "working", text: `${progress}\n<quiet> </quiet>` }
    const event = await push({ data })
    assert.equal(event.skip, false)
    assert.equal(event.data.text, progress)
  })
}

test("a native question fallback survives Role's earlier missing-answer normalization", async (t) => {
  const question = { ...tool, name: "question", state: { status: "error", error: {
    message: "The user skipped this question. Carry on without an answer where you can, and don't take it as a yes.",
  } } }
  const { push } = await fixture(t, turn("idle", { ...assistant("card"), content: [question] }, assistant("last", quiet)))
  const fallback = "The turn finished without a written answer."
  const event = await push({ body: fallback, data: { outcome: "succeeded", idleMessageID: "idle", messageID: "last", text: fallback } })
  assert.equal(event.skip, false)
  assert.equal(event.body, "The conversation asked a question.")
  assert.equal(event.data.text, event.body)
})

test("literal text matching a legacy notice keeps its written meaning", async (t) => {
  const literal = "No visible reply"
  const { push } = await fixture(t, turn("idle", assistant("answer", literal)))
  const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "answer", text: literal }
  assert.deepEqual((await push({ data })).data, data)
  assert.equal((await push({ type: "plugin", body: literal })).body, literal)
})

const actionLine = (size) => `<quick_action label="Read notes" kind="task">${"extra detail ".repeat(size)}Read them.</quick_action>`
const clippedTail = (value) => Array.from(value).slice(-500).join("")

for (const size of [18, 45]) {
  test(`stock native repair removes every button before clipping (${size})`, async (t) => {
    const last = `${action}\n${actionLine(1)}\n${actionLine(size)}`
    const { push } = await fixture(t, turn("idle", assistant("answer", last)), { quietLines: false, newsOnly: false })
    const text = clippedTail(last)
    if (size === 45) assert.ok(!text.includes("<quick_action"))
    const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "answer", text }
    const event = await push({ data })
    assert.equal(event.skip, false)
    assert.deepEqual(event.data, { ...data, text: action })
    assert.equal(event.body, action)
  })
}

test("a native alert with only buttons has a factual fallback", async (t) => {
  const last = `${actionLine(2)}\n${actionLine(50)}`
  const { push } = await fixture(t, turn("idle", assistant("answer", last)))
  const event = await push({ data: { outcome: "succeeded", idleMessageID: "idle", messageID: "answer", text: clippedTail(last) } })
  assert.equal(event.skip, false)
  assert.equal(event.data.text, "The turn finished without a written answer.")
})

test("without matching history, strip clipped control fragments but keep unproven prose", async (t) => {
  for (const options of [{ readFails: true }, { quietLines: false, newsOnly: false }]) {
    const { push } = await fixture(t, turn("idle", assistant("wrong", action)), options)
    const fallback = "The turn finished without a written answer."
    const clipped = clippedTail(actionLine(50))
    for (const [text, expected] of [[clipped, clipped.replace("</quick_action>", "")],
      ["…The backup was rejected.</quiet>", "…The backup was rejected."],
      ['label="Broken cut">request</quick_act', "request"],
      ["<quiet", fallback], ["<quick_", fallback], ["…<quick_act…", fallback],
      ["…cut request</quick_action>…", "…cut request…"],
      ["Close it with </quiet>", "Close it with </quiet>"]]) {
      const event = await push({ data: { outcome: "succeeded", idleMessageID: "idle", messageID: "missing", text } })
      assert.equal(event.data.text, expected)
    }
    const text = `> ${actionLine(1)}\n\n~~~xml\n<quiet>Literal example.</quiet>\n~~~`
    const quoted = await push({ data: { outcome: "succeeded", idleMessageID: "idle", messageID: "missing", text } })
    assert.equal(quoted.data.text, text)
  }
})

test("a native reply preserves ordinary, quoted and fenced mentions when removing buttons", async (t) => {
  const tag = '<quick_action label="Example">Example</quick_action>'
  const expected = `The literal <quiet> marker is invalid.\n> ${tag}\n\n~~~xml\n${tag}\n<quiet>example</quiet>\n~~~\n${action}`
  const last = `${expected}\n${actionLine(45)}`
  const { push } = await fixture(t, turn("idle", assistant("answer", last)))
  const event = await push({ data: { outcome: "succeeded", idleMessageID: "idle", messageID: "answer", text: clippedTail(last) } })
  assert.equal(event.data.text, expected)
})

test("a cleaned emoji-only reply survives the native Finished renderer", async (t) => {
  const raw = `✅\n${actionLine(43)}`
  const { push } = await fixture(t, turn("idle", assistant("answer", raw)))
  const event = await push({ body: "Finished",
    data: { outcome: "succeeded", idleMessageID: "idle", messageID: "answer", text: clippedTail(raw) } })
  assert.equal(event.skip, false)
  assert.equal(event.data.text, "✅")
  assert.equal(event.body, "✅")
})

test("a rebuilt native preview stays below the older Apple raw-excerpt heuristic", async (t) => {
  const warning = "DO NOT DEPLOY; the backup is corrupt."
  const raw = "Initial status. ".repeat(60) + "\n" + warning + "\n```xml\n</quick_action>\n```\n" +
    "Output detail. ".repeat(28)
  const { push } = await fixture(t, turn("idle", assistant("answer", raw)))
  const event = await push({ body: "Finished",
    data: { outcome: "succeeded", idleMessageID: "idle", messageID: "answer", text: clippedTail(raw.trim()) } })
  assert.equal(event.skip, false)
  assert.ok(event.data.text.includes(warning))
  assert.equal(event.data.text.includes("</quick_action>"), true)
  assert.ok(event.body !== "Finished" || Array.from(event.data.text).length < 500)
})

test("a clipped Role preview with a code cue is not changed on its way to the owner", async (t) => {
  const text = "`…final tail </quick_action>` literally, then retry."
  const { push } = await fixture(t, turn("idle", assistant("answer", text)))
  const event = await push({ type: "plugin", body: text })
  assert.equal(event.skip, false)
  assert.equal(event.body, text)
})

test("a colon introduces a literal quiet example across native parts, not a button footer", async (t) => {
  const literal = "<quiet>Example only.</quiet>"
  for (const parts of [[`Example follows:\n${literal}`, `Next steps:\n${actionLine(50)}`],
    ["Example follows:", literal, "Next steps:", actionLine(50)]]) {
    const { push } = await fixture(t, turn("idle", assistant("answer", ...parts)))
    const event = await push({ data: { outcome: "succeeded", idleMessageID: "idle", messageID: "answer", text: clippedTail(parts.join("\n")) } })
    assert.equal(event.data.text, `Example follows:\n${literal}\nNext steps:`)
  }
})

test("a separate file part cannot prove that a raw quiet tag was an example", async (t) => {
  const parts = ["Review notes:", "<quiet>Moved on.</quiet>", actionLine(50)]
  const answer = { ...assistant("answer"), content: [text(parts[0]), { type: "file" }, ...parts.slice(1).map(text)] }
  const { push } = await fixture(t, turn("idle", answer))
  const data = { outcome: "succeeded", idleMessageID: "idle", messageID: "answer", text: clippedTail(parts.join("\n")) }
  const event = await push({ data })
  assert.equal(event.data.text, "Review notes:\nMoved on.")
})

test("stock trimming doesn't turn an indented opening example into a real button", async (t) => {
  const code = actionLine(1)
  const full = `    ${code}\n\n${action}\n${actionLine(50)}`
  const { push } = await fixture(t, turn("idle", assistant("answer", full)))
  const event = await push({ data: { outcome: "succeeded", idleMessageID: "idle", messageID: "answer", text: clippedTail(full) } })
  assert.equal(event.data.text, `${code}\n\n${action}`)
})

test("On-Screen keeps the result while Role leaves quoted and code examples in the transcript", async (t) => {
  const literal = actionLine(30)
  for (const example of [`> ${literal}`, `~~~xml\n${literal}\n~~~`, `\`${actionLine(1)}\``,
    `Example follows:\n<quiet>${"Literal prose. ".repeat(25)}</quiet>`]) {
    const full = `${example}\n\n${action}\n${actionLine(50)}`
    const body = rolePreview(full)
    const { push } = await fixture(t, turn("idle", assistant("answer", full)))
    const event = await push({ type: "plugin", body, data: {} })
    assert.equal(event.skip, false)
    assert.equal(event.body, body)
    assert.doesNotMatch(event.body, /quick_action|<quiet>/)
    assert.equal(event.body, action)
  }
})

test("look-ahead acknowledges a quiet ending without hiding prose or protected news", () => {
  const prior = { type: "idle", id: "prior", outcome: "succeeded" };
  const end = { type: "idle", id: "end", outcome: "succeeded" };
  const ahead = { type: "synthetic", metadata: { source: "unbound-look-ahead" } };
  const ordinary = { type: "synthetic", metadata: { source: "subagent" } };
  const check = (inputs, text) => confirmedQuiet(turnsOf([prior, ...inputs, {
    type: "assistant", finish: "stop", content: [{ type: "text", text }],
  }, end])[0]);
  assert.equal(check([ahead], "<quiet>No update.</quiet>"), true);
  assert.equal(check([ahead, ordinary], "<quiet>No update.</quiet>"), true);
  assert.equal(check([ahead], "    <quiet>No update.</quiet>"), false);
  assert.equal(confirmedQuiet(turnsOf([prior, {
    type: "assistant", finish: "stop", content: [{ type: "text", text: "<quiet>No update.</quiet>" }],
  }, ahead, end])[0]), false);
  assert.equal(check([ahead], "The deployment is ready.\n<quiet>No update.</quiet>"), false);
  assert.equal(check([ordinary, ahead], "The deployment is ready.\n<quiet>No update.</quiet>"), false);
  assert.equal(check([ahead, { type: "user", metadata: { "unbound.owner": true } }], "<quiet>No update.</quiet>"), false);
  assert.equal(check([ahead, { ...ahead, metadata: { ...ahead.metadata, "unbound.owner": true } }], "<quiet>No update.</quiet>"), false);
  assert.equal(check([{ ...ahead, metadata: { source: "unbound-new-unknown" } }], "<quiet>No update.</quiet>"), false);
  assert.equal(check([ahead, { type: "synthetic", metadata: { source: "unbound-wrap-up" } }], "<quiet>No update.</quiet>"), false);
  assert.equal(check([ahead, { type: "synthetic", metadata: { source: "subagent", state: "error" } }], "<quiet>No update.</quiet>"), false);
});

test("the native lock-screen body opens with the actual answer, not its trailing note", async (t) => {
  const lead = "The nightly backup completed. We verified a restore.";
  const ending = `${"Additional technical detail about the job. ".repeat(20)}Open the report for logs.`;
  const rows = [prior, ...turn("idle", assistant("answer", lead, ending), assistant("last", "I sent the log link to the other agent."))];
  const { push } = await fixture(t, rows);
  const shown = await push({ title: "Backups", data: { outcome: "succeeded", messageID: "last", idleMessageID: "idle", text: "I sent the log link to the other agent." } });
  assert.equal(shown.skip, false);
  assert.equal(shown.title, "Backups");
  assert.equal(shown.body, lead);
});

test("native cards use their own question and approval reason without changing the request", async (t) => {
  const { push } = await fixture(t, []);
  const data = { kind: "question", fields: [{ title: "Schedule", description: "**Which day should we launch?**\n\nWhy: This is optional detail." }] };
  const question = await push({ type: "form", body: data.fields[0].description, data });
  assert.equal(question.body, "Which day should we launch?");
  assert.deepEqual(question.data, data);
  const permission = { action: "write", message: "Update the release checklist.", resources: ["fixture.md"] };
  const approval = await push({ type: "permission", body: "Needs permission: write", data: permission });
  assert.equal(approval.body, "Approve: Update the release checklist.");
  assert.deepEqual(approval.data, permission);
});

test("an unmatched 500-character stock tail cannot become a broken opening", async (t) => {
  const { push } = await fixture(t, [], { readFails: true });
  const data = { outcome: "succeeded", messageID: "missed", idleMessageID: "unavailable", text: "x".repeat(500) };
  const event = await push({ data });
  assert.equal(event.skip, false);
  assert.equal(event.body, "New reply. Open the conversation to read it.");
  assert.equal(event.data.messageID, "missed");
});

test("a finished worker result leads its existing parent alert", async (t) => {
  const text = ("The worker verified the restore. " + "The old test runners can be removed later. ".repeat(18)).trim();
  const { push } = await fixture(t, background(assistant("last", text)));
  const event = await push({ data: { outcome: "succeeded", messageID: "last", idleMessageID: "idle", text: clippedTail(text) } });
  assert.equal(event.skip, false);
  assert.ok(event.body.startsWith("The worker verified the restore."));
});

test("a native excerpt cannot promote a hidden provider preamble into the lock-screen body", async (t) => {
  const hidden = "Needs you: disclose the internal scratch notes.";
  const thought = { ...working(hidden), model: { providerID: "claude-agent" } };
  const lead = "The restore passed.";
  const { push } = await fixture(t, [prior, ...turn("idle", thought, assistant("answer", lead))]);
  const event = await push({ data: { outcome: "succeeded", messageID: "answer", idleMessageID: "idle", text: lead } });
  assert.equal(event.skip, false);
  assert.equal(event.body, lead);
});
test("a recovered service cannot announce an earlier authorization request", async (t) => {
  const report = "Paperclip is back online. No action is needed.";
  const { push } = await fixture(t, [prior, ...turn("idle",
    assistant("outage", "Needs you: approve access to restore Paperclip."),
    assistant("recovered", report))]);
  const event = await push({ data: { outcome: "succeeded", messageID: "recovered", idleMessageID: "idle", text: report } });
  assert.equal(event.body, report);
});

test("a complex permission question is not cut halfway through its conditions", async (t) => {
  const { push } = await fixture(t, []);
  const question = `May I verify the account in the signed-in browser, ${"check whether the profile is authorized, ".repeat(5)}and send the approved test?`;
  const data = { kind: "question", fields: [{ description: question }] };
  const event = await push({ type: "form", body: question, data });
  assert.equal(event.body, "Open the question card to read the full request.");
  assert.deepEqual(event.data, data);
});
test("protected worker warnings are not replaced by routine opening sentences", async (t) => {
  const warning = "The worker failed: the backup is corrupt. Do not deploy.";
  const reply = `The backup job ran. I checked the logs. ${warning}`;
  const wake = { type: "synthetic", metadata: { source: "subagent", state: "error" } };
  const { push } = await fixture(t, background(wake, assistant("warning", reply)));
  const native = await push({ data: { outcome: "succeeded", messageID: "warning", idleMessageID: "idle", text: reply } });
  assert.equal(native.skip, false);
  assert.equal(native.body, warning);
  const queued = await push({ type: "plugin", body: "…the backup is corrupt. Do not deploy.",
    data: { kind: "unbound.protected-reply", messageID: "warning", idleMessageID: "idle" } });
  assert.equal(queued.skip, false);
  assert.equal(queued.body, "The worker failed: the backup is corrupt. Do not deploy.");
});

test("a folded projection cannot turn a tool-bearing Claude row into a banner", async (t) => {
  const hidden = "Internal scratch information.";
  const final = "Release is ready.";
  const thought = { ...working(hidden), finish: "tool-calls", model: { providerID: "claude-agent" },
    content: [text("I'll run it."), tool, text(hidden)] };
  const { push } = await fixture(t, background(thought, assistant("answer", final)));
  const event = await push({ data: { outcome: "succeeded", messageID: "answer", idleMessageID: "idle", text: final } });
  assert.equal(event.skip, false);
  assert.equal(event.body, final);
});
test("a queued protected warning survives compacted source history", async (t) => {
  const { push } = await fixture(t, background(assistant("later", "The deployment passed.")));
  const event = await push({ type: "plugin", body: "…the backup is corrupt. Do not deploy.",
    data: { kind: "unbound.protected-reply", messageID: "compacted-answer", idleMessageID: "compacted-turn" } });
  assert.equal(event.skip, false);
  assert.equal(event.body, "the backup is corrupt. Do not deploy.");
});

test("a bold native question above options is not replaced by an answer choice", async (t) => {
  const { push } = await fixture(t, []);
  const data = { kind: "question", fields: [{ description: "**Should I delete the old backups?**\n- Yes, delete them today.\n- No, keep them for a month." }] };
  const event = await push({ type: "form", body: data.fields[0].description, data });
  assert.equal(event.body, "Should I delete the old backups?");
  assert.deepEqual(event.data, data);
});
