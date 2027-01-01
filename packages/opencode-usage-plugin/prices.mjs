// What a model costs through its maker's API. Plan sign-ins have no price in OpenCode, so models.dev fills in.

/** Plans sell the same models under their own name. */
const MAKERS = { "claude-agent": "anthropic", "google-ai-plan": "google" }

const list = (cost) => ({ input: cost.input ?? 0, output: cost.output ?? 0, read: cost.cache_read ?? cost.input ?? 0, write: cost.cache_write ?? cost.input ?? 0 })
const free = (prices) => prices.every((price) => !price.input && !price.output)

/** Keeps only names, dates and prices from models.dev. */
export function compact(catalog, providers) {
  const result = {}
  for (const id of new Set(providers.map((provider) => MAKERS[provider] ?? provider))) {
    result[id] = {}
    for (const model of Object.values(catalog[id]?.models ?? {})) {
      const prices = model.cost ? [list(model.cost), ...(model.cost.tiers ?? [])
        .filter((tier) => tier.tier?.type === "context").map((tier) => ({ ...list(tier), above: tier.tier.size }))] : []
      result[id][model.id] = { name: model.name, released: model.release_date ?? "", prices: free(prices) ? null : prices }
    }
  }
  return result
}

export const covers = (catalog, providers) => providers.every((provider) => catalog?.[MAKERS[provider] ?? provider])

/** Claude Code also names models "sonnet" or "opus[1m]", which mean the newest of that family. */
export function find(catalog, providerID, modelID) {
  const models = catalog?.[MAKERS[providerID] ?? providerID]
  if (!models) return null
  const id = modelID.replace(/\[1m\]$/, "")
  if (models[id]) return models[id]
  if (MAKERS[providerID] !== "anthropic") return null
  const family = Object.entries(models).filter(([key]) => key.startsWith(`claude-${id}-`)).map(([, model]) => model)
  return family.sort((a, b) => a.released < b.released ? 1 : -1)[0] ?? null
}

/** OpenCode's own prices for a model, in the same shape. Null for plans and local models. It writes 0 for a cache price it doesn't know. */
export function native(costs = []) {
  const prices = costs.map((cost) => ({
    input: cost.input ?? 0, output: cost.output ?? 0, read: cost.cache?.read || (cost.input ?? 0), write: cost.cache?.write || (cost.input ?? 0),
    ...(cost.tier ? { above: cost.tier.size } : {}),
  }))
  return free(prices) ? null : prices
}

/** A publisher's exact model repository, not a name, model family, or quantization guess. */
export const publisherModel = (id) => typeof id === "string" && /^[\w.-]+\/[\w.-]+$/.test(id)

/** Usage history spans folders, so one server-wide mapping applies no matter where a report is read. */
export function openRouterMatches(value) {
  try {
    const options = JSON.parse(value)
    if (options && typeof options === "object" && !Array.isArray(options)) {
      return new Map(Object.entries(options).filter(([key, identity]) => key.includes("/") && publisherModel(identity)))
    }
  } catch {}
  return new Map()
}

/** OpenRouter prices are USD/token; keep the same USD/million format as the maker catalog. */
export function compactOpenRouter(catalog, identities) {
  if (!Array.isArray(catalog?.data) || !catalog.data.some((model) => publisherModel(model?.id))) return null
  const rate = (value) => {
    if (typeof value !== "string" || !/^(?:\d+(?:\.\d+)?|\.\d+)(?:e[+-]?\d+)?$/i.test(value)) return null
    const price = Number(value) * 1e6
    return Number.isFinite(price) ? price : null
  }
  const models = new Map()
  for (const model of catalog.data) {
    const identity = model?.hugging_face_id
    if (!identities.has(identity) || !publisherModel(model.id)) continue // No free, batch, TEE or other routing variants.
    models.set(identity, models.has(identity) ? null : model)
  }
  const valid = []
  for (const [identity, model] of models) {
    if (!model) continue // More than one standard route for this identity.
    const prices = model.pricing
    if (prices == null) continue
    if (typeof prices !== "object" || Array.isArray(prices)) return null
    if (prices.prompt == null && prices.completion == null) continue
    const input = rate(prices?.prompt), output = rate(prices?.completion)
    if (input === null || output === null) return null // Malformed quote, not a genuine delisting.
    if (input === 0 && output === 0) continue
    const cacheRate = (value) => value == null ? input : rate(value)
    const read = cacheRate(prices.input_cache_read), write = cacheRate(prices.input_cache_write)
    if (read === null || write === null) return null
    valid.push([identity, [{ input, output, read, write }]])
  }
  return Object.fromEntries(valid)
}

/** Dollars for [input, output, cache read, cache write] of requests larger than `size`. */
export function cost(prices, size, [input, output, read, write]) {
  const price = prices.filter((item) => item.above && item.above <= size).sort((a, b) => b.above - a.above)[0] ?? prices.find((item) => !item.above)
  if (!price) return [0, 0, 0, 0]
  return [input * price.input, output * price.output, read * price.read, write * price.write].map((value) => value / 1e6)
}
