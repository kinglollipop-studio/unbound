import assert from "node:assert/strict"
import { test } from "node:test"
import { registerQuickActionContext } from "./quick-actions.mjs"

async function run(options, marks = { "unbound.quickAction": true, "unbound.moreProactive": true }) {
  let hook
  await registerQuickActionContext({ session: {
    hook: async (_name, run) => { hook = run },
    get: async () => ({ id: "chat", metadata: { "unbound.sidebar": { primary: true } }, time: {} }),
    context: async () => [{ id: "msg", type: "user", metadata: marks }],
  } })
  const event = { sessionID: "chat", messages: [{ id: "msg", role: "user" }], system: [], options }
  await hook(event)
  return event
}

test("Claude models get the button text too: they read a copy made before the hooks run", async () => {
  const event = await run({ claudeCodeInstructions: "Folder rules" })
  assert.equal(event.system.length, 1)
  assert.equal(event.options.claudeCodeInstructions, `Folder rules\n\n${event.system[0].text}`)
})

test("other models' options stay as they are", async () => {
  assert.deepEqual((await run({ effort: "low" })).options, { effort: "low" })
  assert.equal((await run(undefined)).system.length, 1)
  assert.equal((await run({ claudeCodeInstructions: "Folder rules" }, {})).options.claudeCodeInstructions, "Folder rules")
})

test("few suggestions has its own rule, because one added to the firm wording changes nothing", async () => {
  const [often, few] = [await run({}), await run({}, { "unbound.quickAction": true })].map((event) => event.system[0].text)
  assert.ok(often.startsWith("When your reply finishes something") && !often.includes("few suggestions"))
  assert.ok(few.startsWith("The owner wants few suggestions.") && !few.includes("close with the one step"))
})

test("the checkpoint-only turn keeps the same instructions as the next worker return", async () => {
  const history = [{ id: "owner", type: "user", metadata: { "unbound.quickAction": true, "unbound.moreProactive": true } }]
  const hooks = {}
  await registerQuickActionContext({ session: {
    hook: async (name, callback) => { hooks[name] = callback },
    get: async () => ({ id: "chat", metadata: { "unbound.sidebar": { primary: true } } }),
    context: async () => history,
  } })
  async function project(id, kind = "context") {
    const event = { sessionID: "chat", messages: [{ id, role: "user" }], system: [], options: { claudeCodeInstructions: "Rules" } }
    await hooks[kind]?.(event)
    return [event.system, event.options.claudeCodeInstructions]
  }
  const original = await project("owner")
  assert.equal(original[0].length, 1)
  assert.deepEqual(await project("summary-prompt", "compaction"), original)
  assert.deepEqual(await project("title", "generate"), [[], "Rules"])
  history.splice(0, 1, { id: "checkpoint", type: "compaction", status: "completed" })
  assert.deepEqual(await project("checkpoint"), original)
  history.push({ id: "result", type: "synthetic" })
  assert.deepEqual(await project("result"), original)
  assert.deepEqual(await project("unknown"), [[], "Rules"])
  history.push({ id: "off", type: "user", metadata: {} })
  assert.deepEqual(await project("off"), [[], "Rules"])
  history.splice(0, history.length, { id: "again", type: "compaction", status: "completed" })
  assert.deepEqual(await project("again"), [[], "Rules"])
})

test("design candidates and late recall do not hide the channel's last native input", async () => {
  const history = [
    { id: "owner", type: "user", metadata: { "unbound.quickAction": true } },
    { id: "peer", type: "user", metadata: { "unbound.from": { kind: "agent" } } },
    { id: "report", type: "synthetic" },
  ]
  const hooks = {}
  await registerQuickActionContext({ session: {
    hook: async (name, callback) => { hooks[name] = callback },
    get: async () => ({ id: "chat", metadata: { "unbound.sidebar": { primary: true } } }),
    context: async () => history,
  } })
  async function project(messages) {
    const event = { sessionID: "chat", messages, system: [], options: { claudeCodeInstructions: "Rules" } }
    await hooks.context(event)
    return [event.system, event.options.claudeCodeInstructions]
  }
  const peer = { id: "peer", role: "user" }
  const report = { id: "report", role: "user" }
  const addition = { role: "user", content: [{ type: "text", text: "Additional context" }] }
  const original = await project([peer])
  assert.equal(original[0].length, 1)
  assert.deepEqual(await project([peer, addition]), original)
  assert.deepEqual(await project([peer, report, addition, { role: "tool" }]), original)
  assert.deepEqual(await project([addition]), [[], "Rules"])
  assert.deepEqual(await project([peer, { role: "user", id: "unknown" }]), [[], "Rules"])
  history.push({ id: "off", type: "user", metadata: {} })
  assert.deepEqual(await project([{ id: "off", role: "user" }, addition]), [[], "Rules"])
})

test("a settings save after compaction preserves only that channel's owner preference", async () => {
  const hooks = {}, saved = new Map()
  const owner = { type: "user", id: "owner", metadata: { "unbound.quickAction": true, "unbound.moreProactive": true, extra: "private" } }
  const checkpoint = { type: "compaction", id: "checkpoint", status: "completed" }
  const peer = { type: "user", id: "peer", metadata: { "unbound.from": { kind: "agent" } } }
  let history = [owner], writes = 0, unavailable = false
  const register = () => registerQuickActionContext({
    storage: { get: async (key) => saved.get(key), set: async (key, value) => { writes++; if (unavailable) throw new Error("offline"); saved.set(key, value) } },
    session: {
      hook: async (name, run) => { hooks[name] = run },
      context: async () => history,
      get: async ({ sessionID }) => ({ id: sessionID, metadata: { "unbound.sidebar": { primary: true } } }),
    },
  })
  async function project(sessionID = "chat") {
    const event = { sessionID, messages: [{ role: "user", id: history.at(-1).id }], system: [], options: { claudeCodeInstructions: "Rules" } }
    await hooks.context(event)
    return [event.system, event.options.claudeCodeInstructions]
  }
  await register()
  const before = await project()
  assert.equal(before[0].length, 1)
  await project()
  history = [checkpoint, peer]
  await register()
  assert.deepEqual(await project(), before)
  assert.deepEqual(await project("other"), [[], "Rules"])
  assert.equal(writes, 1)
  assert.doesNotMatch(JSON.stringify([...saved.values()]), /private/)
  history = [{ ...owner, metadata: { "unbound.quickAction": true } }]
  const few = await project()
  assert.notDeepEqual(few, before)
  history = [checkpoint, peer]
  await register()
  assert.deepEqual(await project(), few)
  history = [{ ...owner, metadata: {} }]
  unavailable = true
  assert.deepEqual(await project(), [[], "Rules"])
  unavailable = false
  assert.deepEqual(await project(), [[], "Rules"], "retry the failed opt-out write")
  history = [checkpoint, peer]
  await register()
  assert.deepEqual(await project(), [[], "Rules"])
})
