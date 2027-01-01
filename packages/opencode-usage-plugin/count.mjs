// Adds up what models used by hour, and turns the hours into the days of a time zone.
import { cost } from "./prices.mjs"

const HOUR = 3_600_000
/** Long requests can have their own price. A count remembers which of these sizes its request was above. */
export const SIZES = [0, 100_000, 128_000, 200_000, 256_000, 272_000, 512_000]

/** [input, output, cache read, cache write]. Reasoning is output. */
export const amounts = (tokens) => [
  tokens?.input ?? 0, (tokens?.output ?? 0) + (tokens?.reasoning ?? 0), tokens?.cache?.read ?? 0, tokens?.cache?.write ?? 0,
]
export const plus = (a, b) => a.map((value, index) => value + b[index])

/** Adds one request, or `steps: 0` for tokens that were found later. */
export function add(hours, { model, time, tokens, steps = 1 }) {
  if (!model || !tokens.some(Boolean)) return
  const context = tokens[0] + tokens[2] + tokens[3]
  const size = steps ? Math.max(SIZES.findLastIndex((above) => context > above), 0) : 0
  const sizes = (hours[Math.floor(time / HOUR)] ??= {})[`${model.providerID}/${model.id}`] ??= {}
  sizes[size] = plus(sizes[size] ?? [0, 0, 0, 0, 0], [steps, ...tokens])
}

/** The hours of messages that were finished before the plugin started. A copied chat begins with its original's messages. */
export function history(messages, { from, until }) {
  const hours = {}
  let model
  for (const message of [...messages].sort((a, b) => a.time.created - b.time.created)) {
    if (message.type === "assistant") model = message.model
    if (message.time.created < from || (message.time.completed ?? message.time.created) >= until) continue
    add(hours, { model: message.model ?? model, time: message.time.created, tokens: amounts(message.tokens) })
  }
  return hours
}

const formatters = new Map()
function dayOf(hour, timeZone) {
  if (!formatters.has(timeZone)) {
    formatters.set(timeZone, new Intl.DateTimeFormat("en-CA", { timeZone, year: "numeric", month: "2-digit", day: "2-digit" }))
  }
  return formatters.get(timeZone).format(hour * HOUR)
}

/**
 * Everything used in one conversation and the tasks below it, or in all of them.
 * `records` holds [sessionID, record] pairs. `price` and `estimate` give independent price lists.
 */
export function report(records, { sessionID, timeZone = "UTC", price, estimate, name }) {
  const models = new Map(), days = new Map(), tasks = new Map(), dayNames = new Map()
  let since = null
  for (const [id, record] of records) {
    const line = [...record.path, id]
    if (sessionID && !line.includes(sessionID)) continue
    for (const [hour, used] of [...Object.entries(record.past ?? {}), ...Object.entries(record.hours)]) {
      const date = dayNames.get(hour) ?? dayOf(Number(hour), timeZone)
      dayNames.set(hour, date)
      since = Math.min(since ?? Infinity, Number(hour) * HOUR)
      for (const [key, sizes] of Object.entries(used)) {
        const [providerID, modelID] = [key.slice(0, key.indexOf("/")), key.slice(key.indexOf("/") + 1)]
        if (!models.has(key)) {
          const prices = price(providerID, modelID)
          models.set(key, { index: models.size, providerID, modelID, prices, estimated: prices ? null : estimate?.(key) })
        }
        const { index, prices, estimated } = models.get(key)
        if (!days.has(date)) days.set(date, new Map())
        const row = days.get(date).get(index) ?? { model: index, steps: 0, tokens: [0, 0, 0, 0], cost: prices && [0, 0, 0, 0] }
        days.get(date).set(index, row)
        const daily = (tasks.get(id) ?? tasks.set(id, {}).get(id))[date] ??= [0, 0]
        for (const [size, [steps, ...tokens]] of Object.entries(sizes)) {
          const dollars = prices && cost(prices, SIZES[size], tokens)
          if (estimated) {
            const amount = cost(estimated, SIZES[size], tokens).reduce((sum, value) => sum + value, 0)
            row.openRouterEstimate = (row.openRouterEstimate ?? 0) + amount
          }
          row.steps += steps
          tokens.forEach((value, kind) => {
            row.tokens[kind] += value
            daily[0] += value
            if (dollars) { row.cost[kind] += dollars[kind]; daily[1] += dollars[kind] }
          })
        }
      }
    }
  }
  const titles = new Map(records)
  return {
    since,
    models: [...models.values()].map(({ providerID, modelID, prices }) => ({ providerID, modelID, ...name(providerID, modelID), priced: Boolean(prices) })),
    days: [...days].sort(([a], [b]) => a < b ? -1 : 1).map(([date, used]) => ({ date, used: [...used.values()] })),
    tasks: [...tasks].map(([id, days]) => ({ id, title: titles.get(id)?.title ?? null, days })),
  }
}
