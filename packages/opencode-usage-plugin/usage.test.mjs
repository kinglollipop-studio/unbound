import assert from "node:assert/strict"
import { test } from "node:test"
import { add, amounts, history, report } from "./count.mjs"
import { compact, compactOpenRouter, cost, find, native } from "./prices.mjs"

const HOUR = 3_600_000
const model = { providerID: "openai", id: "astra" }
const name = () => ({ provider: "OpenAI", name: "Astra" })
const catalog = {
  openai: { models: { astra: { id: "astra", name: "Astra", release_date: "2026-01-01", cost: { input: 8, output: 40, cache_read: 0.4, cache_write: 10, tiers: [{ input: 16, output: 60, cache_read: 0.8, cache_write: 20, tier: { type: "context", size: 272000 } }] } } } },
  anthropic: { models: {
    "claude-sonnet-5-5": { id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", release_date: "2026-09-28", cost: { input: 1, output: 5 } },
    "claude-sonnet-5-6": { id: "claude-sonnet-5-6", name: "Claude Sonnet 5.6", release_date: "2026-11-01", cost: { input: 2, output: 10 } },
  } },
  lmstudio: { models: { free: { id: "free", name: "Free", cost: { input: 0, output: 0 } } } },
}

test("prices follow the size of a request", () => {
  const { prices } = find(compact(catalog, ["openai"]), "openai", "astra")
  assert.deepEqual(cost(prices, 0, [1e6, 1e6, 1e6, 1e6]), [8, 40, 0.4, 10])
  assert.deepEqual(cost(prices, 256_000, [1e6, 0, 0, 0]), [8, 0, 0, 0])
  assert.deepEqual(cost(prices, 272_000, [1e6, 1e6, 1e6, 1e6]), [16, 60, 0.8, 20])
})

test("a plan uses its maker's prices, and a family name means its newest model", () => {
  const prices = compact(catalog, ["claude-agent"])
  assert.equal(find(prices, "claude-agent", "claude-sonnet-5-5").name, "Claude Sonnet 5.5")
  assert.equal(find(prices, "claude-agent", "sonnet[1m]").name, "Claude Sonnet 5.6")
  assert.equal(find(prices, "claude-agent", "unknown"), null)
})

test("without a cache price, cached tokens cost what input costs", () => {
  assert.deepEqual(cost(find(compact(catalog, ["anthropic"]), "anthropic", "claude-sonnet-5-6").prices, 0, [0, 0, 1e6, 1e6]), [0, 0, 2, 2])
})

test("OpenRouter keeps only unambiguous standard rates and preserves explicit free cache reads", () => {
  const entry = (id, checkpoint, pricing = { prompt: "0.000002", completion: "0.000004", input_cache_read: "0" }) =>
    ({ id, hugging_face_id: `publisher/${checkpoint}`, pricing })
  const rates = compactOpenRouter({ data: [
    entry("publisher/one:free", "One"), entry("publisher/two:batch", "Two"),
    entry("publisher/two", "Two"), entry("another/two", "Two"),
    entry("publisher/paid", "Paid"), entry("publisher/free", "Free", { prompt: "0", completion: "0" }),
  ] }, new Set(["publisher/One", "publisher/Two", "publisher/Paid", "publisher/Free"]))
  assert.deepEqual(rates, { "publisher/Paid": [{ input: 2, output: 4, read: 0, write: 2 }] })
})

test("free and unknown models have no price", () => {
  assert.equal(find(compact(catalog, ["lmstudio"]), "lmstudio", "free").prices, null)
  assert.equal(find(compact(catalog, ["omlx"]), "omlx", "muse"), null)
  assert.equal(native([]), null)
  assert.equal(native([{ input: 0, output: 0, cache: { read: 0, write: 0 } }]), null)
  assert.deepEqual(native([{ input: 1, output: 2, cache: { read: 0.1, write: 3 } }]), [{ input: 1, output: 2, read: 0.1, write: 3 }])
  assert.deepEqual(native([{ input: 1, output: 2, cache: { read: 0, write: 0 } }]), [{ input: 1, output: 2, read: 1, write: 1 }])
})

test("days follow the time zone, also when clocks change", () => {
  const record = { path: [], hours: {} }
  // 11 PM and midnight in New York, before and after the change on November 1.
  for (const time of ["2026-10-31T03:00Z", "2026-10-31T04:00Z", "2026-11-02T04:00Z", "2026-11-02T05:00Z"]) {
    add(record.hours, { model, time: Date.parse(time), tokens: [1, 0, 0, 0] })
  }
  const days = (timeZone) => report([["a", record]], { timeZone, price: () => null, name }).days.map((day) => day.date)
  assert.deepEqual(days("America/New_York"), ["2026-10-30", "2026-10-31", "2026-11-01", "2026-11-02"])
  assert.deepEqual(days("UTC"), ["2026-10-31", "2026-11-02"])
})

test("rows, days and models add up to the same total", () => {
  const records = [["a", []], ["b", ["a"]], ["c", ["a", "b"]], ["d", []]].map(([id, path], index) => {
    const record = { path, title: id, hours: {}, past: {} }
    add(record.hours, { model, time: index * 30 * HOUR, tokens: [10 ** index, 0, 0, 0] })
    add(record.past, { model: { providerID: "local", id: "x/y" }, time: 0, tokens: [0, 5, 0, 0] })
    return [id, record]
  })
  const result = report(records, { sessionID: "a", timeZone: "UTC", price: (provider) => provider === "openai" ? [{ input: 1e6, output: 0, read: 0, write: 0 }] : null, name })
  const sum = (values) => values.reduce((a, b) => a + b, 0)
  assert.equal(sum(result.days.flatMap((day) => day.used.flatMap((used) => used.tokens))), 126)
  assert.equal(sum(result.tasks.flatMap((row) => Object.values(row.days).map(([tokens]) => tokens))), 126)
  assert.equal(sum(result.tasks.flatMap((row) => Object.values(row.days).map(([, dollars]) => dollars))), 111)
  assert.deepEqual(result.models.map((item) => [item.modelID, item.priced]).sort(), [["astra", true], ["x/y", false]])
})

test("history takes finished messages from before the start, once", () => {
  const message = (created, completed, more) => ({ type: "assistant", model, tokens: { input: 1, output: 1, reasoning: 1, cache: { read: 1, write: 1 } }, time: { created, completed }, ...more })
  const total = (messages, range) => Object.values(history(messages, range)).flatMap(Object.values).flatMap(Object.values).reduce((sum, item) => sum + item[0], 0)
  const messages = [message(10, 20), message(90, 110), message(120, 130), { type: "compaction", time: { created: 30 }, tokens: { input: 5, output: 1 } }]
  assert.equal(total(messages, { from: 0, until: 100 }), 2)
  assert.equal(total(messages, { from: 25, until: 100 }), 1)
  assert.deepEqual(amounts({ input: 1, output: 2, reasoning: 3, cache: { read: 4, write: 5 } }), [1, 5, 4, 5])
})
