import assert from "node:assert/strict"
import test from "node:test"
import { oldModelBillsPerUse } from "./index.mjs"

const ref = { providerID: "fixture", id: "test", variant: "low" }
const location = { directory: "/fixture/project", workspace: "workspace-a" }

test("the old model's OpenScale billing credential comes from the project read", async () => {
  const providerReads = []
  const connectionReads = []
  const ctx = {
    provider: { async get(input) {
      providerReads.push(input)
      return { data: { integrationID: "fixture-payg", settings: { baseURL: "https://api.openscale.so" } } }
    } },
    integration: { connection: {
      async active(id) { connectionReads.push(id); return "fixture-connection" },
      async resolve() { return { type: "key", key: "sk-openscale-payg-invented" } },
    } },
  }
  assert.equal(await oldModelBillsPerUse(ctx, null, ref, location), true)
  assert.deepEqual(providerReads, [{ providerID: ref.providerID, location }])
  assert.deepEqual(connectionReads, ["fixture-payg"])
})

test("the effective URL and credential honor model and variant overrides and avoid resolving unused keys", async () => {
  const reads = []
  const ctx = {
    provider: { async get() { return { data: { settings: { baseURL: "https://example.invalid/v1" } } } } },
    integration: { connection: {
      async active(id) { reads.push(id); return "fixture-connection" },
      async resolve() { return { type: "key", key: "sk-openscale-payg-invented" } },
    } },
  }
  const model = { settings: { baseURL: "https://api.openscale.so" } }
  assert.equal(await oldModelBillsPerUse(ctx, model, ref, location), true)
  assert.deepEqual(reads, [ref.providerID])
  const variant = (baseURL, apiKey) => ({ ...model, variants: [{ id: "low", settings: { baseURL, apiKey } }] })
  assert.equal(await oldModelBillsPerUse(ctx, variant("https://api.openscale.so/v1", "sk-openscale-plan-invented"), ref, location), false)
  assert.equal(await oldModelBillsPerUse(ctx, variant("https://example.invalid/", "sk-openscale-payg-invented"), ref, location), false)
  assert.equal(await oldModelBillsPerUse(ctx, variant("https://api.openscale.so", "sk-openscale-payg-invented"), ref, location), true)
  assert.deepEqual(reads, [ref.providerID])
})