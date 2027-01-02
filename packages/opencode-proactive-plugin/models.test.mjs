import assert from "node:assert/strict"
import test from "node:test"
import { mergeSettings, savedSettings } from "./background.mjs"
import { PATIENCE_MS, planBlock, startModels } from "./models.mjs"

const OWN = { model: "omlx/muse#low", fallback: "openai/astra" }

/** `omlx` is on the owner's own computer; `openai` runs on a plan. */
function setup({ loaded = true, used = 10, agents = [], standard, answer = async ({ model }) => ({ text: model.id }) } = {}) {
  globalThis.fetch = async (url) => {
    if (String(url).includes("chatgpt.com")) return Response.json({ rate_limit: { primary_window: { used_percent: used } } })
    if (loaded === "offline") throw new Error("offline")
    return Response.json({ models: [{ id: "muse", loaded }] })
  }
  const asked = []
  return { asked, models: startModels({
    provider: { get: async ({ providerID }) => ({ data: { settings: { baseURL: providerID === "omlx" ? "http://100.64.0.1:8002/v1" : "https://api.openai.com/v1" } } }) },
    agent: { list: async () => ({ data: agents }) },
    model: { default: async () => { if (!standard) throw new Error("none"); return { data: standard } } },
    integration: { connection: { active: async () => ({}), resolve: async () => ({ type: "oauth", access: "t" }) } },
    experimental: { generate: { text: async (input) => { asked.push(input.model.id); return answer(input) } } },
  }) }
}

test("the chosen model does everything while it can", async () => {
  const { models, asked } = setup()
  assert.deepEqual(await models.choose(OWN), { model: "omlx/muse#low", local: true, reason: null })
  assert.equal(await models.ask(OWN, "?", 1000), "muse")
  assert.deepEqual(asked, ["muse"])
})

test("the fallback runs a brief at once when the chosen model isn't loaded or its computer is off", async () => {
  for (const loaded of [false, "offline"]) assert.deepEqual(await setup({ loaded }).models.choose(OWN), { model: "openai/astra", local: false, reason: null })
})

test("a slow local text model gives way on the next look and is preferred again when it answers", async (context) => {
  context.mock.timers.enable({ apis: ["Date"], now: 1_000_000 })
  let finish
  const { models, asked } = setup({ answer: ({ model }) => model.id === "muse"
    ? new Promise((resolve) => { finish = resolve }) : { text: model.id } })
  const options = { fallbackOnTimeout: true }
  assert.equal(await models.ask(OWN, "School closes at noon", 20, options), null)
  assert.deepEqual(asked, ["muse"])
  context.mock.timers.setTime(1_000_000 + 5 * 60_000)
  assert.deepEqual(await models.choose(OWN, PATIENCE_MS, options), { model: "openai/astra", local: false, reason: null })
  assert.equal(await models.ask(OWN, "School closes at noon", 1000, options), "astra")
  assert.deepEqual(asked, ["muse", "astra"])
  finish({ text: "late answer" })
  assert.equal((await models.choose(OWN, PATIENCE_MS, options)).model, "omlx/muse#low")
})

test("a slow local text model is still eligible when the backup is out of allowance", async (context) => {
  context.mock.timers.enable({ apis: ["Date"], now: 1_000_000 })
  const { models, asked } = setup({ used: 96, answer: () => new Promise(() => {}) })
  const options = { fallbackOnTimeout: true }
  assert.equal(await models.ask(OWN, "School closes at noon", 20, options), null)
  context.mock.timers.setTime(1_000_000 + 5 * 60_000)
  assert.equal((await models.choose(OWN, PATIENCE_MS, options)).model, "omlx/muse#low")
  assert.deepEqual(asked, ["muse"])
})

test("small checks wait out a short restart before they use the fallback", async (context) => {
  context.mock.timers.enable({ apis: ["Date"], now: 1_000_000 })
  const { models, asked } = setup({ loaded: false })
  assert.equal(await models.ask(OWN, "?", 1000), null)
  assert.equal((await models.choose(OWN, PATIENCE_MS)).reason, "model_not_loaded")
  context.mock.timers.setTime(1_000_000 + 5 * 60_000)
  assert.equal(await models.ask(OWN, "?", 1000), "astra")
  assert.deepEqual(asked, ["astra"])
})

test("a model that keeps failing gives way, and gets another chance later", async (context) => {
  context.mock.timers.enable({ apis: ["Date"], now: 1_000_000 })
  const { models, asked } = setup({ answer: async ({ model }) => { if (model.id === "muse") throw new Error("out of memory"); return { text: "ok" } } })
  for (const minutes of [0, 1, 5, 40]) {
    context.mock.timers.setTime(1_000_000 + minutes * 60_000)
    await models.ask(OWN, "?", 1000)
  }
  assert.deepEqual(asked, ["muse", "muse", "astra", "muse"])
})

test("nothing runs when neither can, and credits are never used", async () => {
  const { models, asked } = setup({ loaded: false, used: 96 })
  assert.deepEqual(await models.choose(OWN), { model: null, local: false, reason: "model_not_loaded" })
  assert.equal(await models.ask(OWN, "?", 1000), null)
  assert.equal((await models.choose({ model: "openai/astra", fallback: null })).reason, "plan_limit")
  assert.deepEqual(asked, [])
})

test("a plan that is used up hands over at once", async () => {
  const { models } = setup({ used: 96 })
  assert.equal(await models.ask({ model: "openai/astra", fallback: "omlx/muse" }, "?", 1000), "muse")
})

test("a slow answer is left for the next look", async () => {
  const slow = setup({ answer: () => new Promise(() => {}) })
  assert.equal(await slow.models.ask(OWN, "?", 20), null)
  assert.deepEqual(slow.asked, ["muse"])
})

test("settings from before 0.6.0 become one model with a fallback", () => {
  const old = savedSettings({ enabled: true, model: "openai/astra", watchModel: "omlx/muse#low", briefTime: "07:30" })
  assert.deepEqual([old.model, old.fallback, old.briefTime, "watchModel" in old], ["omlx/muse#low", "openai/astra", "07:30", false])
  assert.deepEqual([savedSettings({ model: "a/b", watchModel: null }).model, savedSettings({ model: "a/b" }).fallback], ["a/b", null])
  assert.deepEqual([savedSettings({ watchModel: "a/b" }).model, savedSettings({ watchModel: "a/b" }).fallback], ["a/b", null])
  assert.equal(mergeSettings(old, { fallback: "omlx/muse#low" }).fallback, null)
  assert.equal(mergeSettings(old, { fallback: null }).fallback, null)
})

test("a conversation without its own model is checked on the one it follows", async () => {
  const astra = { providerID: "openai", id: "astra" }, muse = { providerID: "omlx", id: "muse" }
  const check = (session, more) => setup({ used: 96, ...more }).models.blockedFor(session)
  const agents = [{ id: "title", hidden: true, model: muse }, { id: "general", mode: "subagent", model: muse }, { id: "build", mode: "primary", model: astra }, { id: "local", mode: "primary", model: muse }]
  assert.equal(await check({ model: astra }), "plan_limit")
  assert.equal(await check({}, { agents, standard: muse }), "plan_limit")
  assert.equal(await check({ agent: "local" }, { agents, standard: astra }), null)
  assert.equal(await check({}, { standard: astra }), "plan_limit")
  assert.equal(await check({}, { standard: muse }), null)
  assert.equal(await check({}), "model_unknown")
})

test("only a plan or the owner's own computer is free, and anything unclear counts as paid", async () => {
  const check = (model, { connection, settings = {}, integrationID, state, fails } = {}) => planBlock({
    provider: { get: async () => { if (fails) throw new Error("offline"); return { data: { settings, integrationID } } } },
    integration: { connection: { active: async (id) => id === (integrationID ?? model.split("/")[0]) ? connection : undefined } },
    rpc: () => ({ getLimits: async () => { if (!state) throw new Error("not installed"); return { state } } }),
  }, model)
  const paid = "model_pay_per_use", plan = { method: "oauth" }
  assert.equal(await check("anthropic/opus", { connection: { method: "key" } }), paid)
  assert.equal(await check("gemini/pro", { connection: { type: "env" }, integrationID: "google" }), paid)
  assert.equal(await check("custom/model", { settings: { baseURL: "https://models.example/v1", apiKey: "k" } }), paid)
  assert.equal(await check("nobody/knows"), paid)
  assert.equal(await check("xai/grok", { connection: plan, fails: true }), paid)
  assert.equal(await check("omlx/muse", { settings: { baseURL: "http://100.64.0.1:8002/v1" } }), null)
  assert.equal(await check("google-ai-plan/helium#low", { connection: plan }), null)
  assert.equal(await check("gemini/pro", { connection: plan, integrationID: "google", state: "unknown" }), null)
  assert.equal(await check("claude-agent/sonnet", { state: "ok" }), null)
  assert.equal(await check("claude-agent/sonnet", { state: "reached" }), "plan_limit")
  assert.equal(await check("opencode-go/kimi", { connection: { method: "key" } }), null)
})

test("a model's own limit counts, another model's doesn't, and an unclear one does", async () => {
  const ctx = { integration: { connection: { active: async () => ({}), resolve: async () => ({ type: "oauth", access: "t" }) } } }
  const check = (model, limit_name) => planBlock(ctx, model, async () => Response.json({
    rate_limit: { allowed: true, primary_window: { used_percent: 10 } },
    additional_rate_limits: [{ limit_name, rate_limit: { allowed: false, primary_window: { used_percent: 100 } } }],
  }))
  assert.equal(await check("openai/gpt-5.3-codex#high", "GPT-5.3-Codex-Spark"), null)
  assert.equal(await check("openai/gpt-5.4", "GPT-5.4-Pro"), null)
  assert.equal(await check("openai/gpt-6.3-astra", "GPT-5.3-Codex-Spark"), null)
  for (const name of ["GPT-5.3-Codex", "GPT-5.3-Codex limit", "Codex", "GPT-5.2-Codex", undefined]) assert.equal(await check("openai/gpt-5.3-codex", name), "plan_limit", name)
  assert.equal(await check("openai/gpt-5.3-codex-spark", "GPT-5.3-Codex-Spark"), "plan_limit")
})

test("plan checks keep the model variant all the way to limits", async () => {
  const asked = []
  const models = startModels({
    provider: { get: async () => ({ data: { settings: {} } }) },
    integration: { connection: { active: async () => ({ method: "oauth" }) } },
    rpc: () => ({ getLimits: async (input) => { asked.push(input); return { state: "reached" } } }),
    agent: { list: async () => [] },
  })
  assert.equal(await models.blockedFor({ model: { providerID: "claude-agent", id: "sonnet", variant: "account2" } }), "plan_limit")
  assert.deepEqual(asked, [{ provider: "claude-agent", model: "sonnet", variant: "account2" }])
})
