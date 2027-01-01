// Keeps what every conversation used per hour, provider and model, so a project's history stays when its chats are deleted.
// It counts OpenCode's own events, and compares with each conversation's total after a start and every hour, so a gap is found.
import { add, amounts, history, plus, report } from "./count.mjs"
import { compact, compactOpenRouter, covers, find, native, openRouterMatches } from "./prices.mjs"

const ID = "unbound.usage"
const RECORD = "session/"
const PRICES = "prices"
const OPENROUTER_PRICES = "prices/openrouter"
const START = "start"

const SECOND = 1000
const HOUR = 3600 * SECOND
const CHECK = 10 * SECOND
/** A total that stays the same this long, with no event, has no step on its way. */
const QUIET = 5 * SECOND
const RETRY = 60 * SECOND
const PATIENCE = 4 * SECOND
const DAY = 24 * HOUR

const wait = (time) => new Promise((resolve) => setTimeout(resolve, time).unref?.())
const modelFetchDisabled = () => ["1", "true"].includes(process.env.OPENCODE_DISABLE_MODELS_FETCH?.toLowerCase())
const matches = openRouterMatches(process.env.UNBOUND_USAGE_OPENROUTER_MODELS)
const identities = new Set(matches.values())
const identityKey = JSON.stringify([...identities].sort())

// OpenCode starts a copy of this plugin for every folder. They share one set of counts.
const shared = globalThis[Symbol.for(ID)] ??= {
  records: null, start: 0, loading: null, last: Promise.resolve(), events: new Set(), heard: new Map(), models: new Map(), checkAt: 0, catalog: null, pricing: null, asked: null, triedPrices: 0,
}
const folders = shared.folders ??= new Set()
const router = shared.openRouter ??= { catalog: null, loading: null, refreshing: null, triedAt: -Infinity }

/** One change at a time, so two steps never overwrite each other. */
const inOrder = (task) => shared.last = shared.last.then(task).catch(() => {})

async function load(ctx) {
  if (shared.records) return
  shared.loading ??= (async () => {
    const records = new Map()
    shared.start = await ctx.storage.get(START) ?? 0
    if (!shared.start) await ctx.storage.set(START, shared.start = Date.now())
    let after
    do {
      const page = await ctx.storage.scan({ prefix: RECORD, limit: 200, ...(after ? { after } : {}) })
      for (const { key, value } of page.entries) records.set(key.slice(RECORD.length), value)
      after = page.next
    } while (after)
    shared.records = records
  })().finally(() => { shared.loading = null })
  return shared.loading
}

async function save(ctx, sessionID, record) {
  await ctx.storage.set(RECORD + sessionID, record)
  shared.records.set(sessionID, record)
}

/** `known` is the total that is accounted for. It's null when the conversation is older than its record. */
async function recordOf(ctx, sessionID, session) {
  const saved = shared.records.get(sessionID)
  if (saved) return structuredClone(saved)
  session ??= await ctx.session.get({ sessionID }).catch(() => null)
  if (!session) return null
  const path = []
  for (let parent = session.parentID; parent && !path.includes(parent);) {
    path.unshift(parent)
    const known = shared.records.get(parent)
    if (known) { path.unshift(...known.path); break }
    parent = (await ctx.session.get({ sessionID: parent }).catch(() => null))?.parentID
  }
  const isNew = session.time.created >= shared.start
  return { path, title: session.title ?? null, model: session.model ?? null, known: isNew ? [0, 0, 0, 0] : null, hours: {} }
}

/** The model of one answer, or of the latest one, from the part of a conversation that a plugin can read. */
async function answeredBy(ctx, sessionID, messageID) {
  const answers = (await ctx.session.context({ sessionID }).catch(() => [])).filter((message) => message.type === "assistant")
  return (messageID ? answers.find((message) => message.id === messageID) : answers.at(-1))?.model
}

async function learn(ctx, event) {
  const { sessionID, assistantMessageID, tokens, source, title } = event.data
  if (event.type === "session.step.started") return void shared.models.set(assistantMessageID, event.data.model)
  const started = shared.models.get(assistantMessageID)
  shared.models.delete(assistantMessageID)
  if (event.type !== "session.renamed" && !tokens) return
  const record = await recordOf(ctx, sessionID)
  if (!record) return
  if (event.type === "session.renamed") record.title = title
  else {
    const used = amounts(tokens)
    // OpenCode doesn't say which model wrote a title, and leaves titles out of its own statistics too.
    if (source !== "title") {
      const model = started ?? (assistantMessageID && await answeredBy(ctx, sessionID, assistantMessageID)) ?? record.model ?? await answeredBy(ctx, sessionID)
      // Without a model it stays out of `known`, so the next comparison finds it.
      if (!model) return
      record.model = { providerID: model.providerID, id: model.id }
      add(record.hours, { model, time: event.created, tokens: used })
    }
    if (record.known) record.known = plus(record.known, used)
  }
  await save(ctx, sessionID, record)
}

/**
 * Finds what was used while this plugin wasn't listening. A conversation is read twice, and only counts
 * when nothing happened in between. Otherwise a step whose event is still on its way would count twice.
 * Returns whether a conversation has to be tried again soon.
 */
async function check(ctx, signal) {
  const different = new Map()
  const parents = new Map()
  let cursor
  do {
    const page = await ctx.session.list({ limit: 100, ...(cursor ? { cursor } : {}) })
    for (const session of page.data) {
      if (session.parentID) parents.set(session.id, session.parentID)
      const total = amounts(session.tokens)
      const record = shared.records.get(session.id)
      if (!record?.known || record.title !== (session.title ?? null) || total.some((value, index) => value > record.known[index])) different.set(session.id, total)
    }
    cursor = page.cursor?.next
  } while (cursor && !signal.aborted)
  // A failed ancestor lookup can leave a partial path even when the token totals match.
  // Extend it from this scan without rereading chats or trimming history for deleted tasks.
  for (const [id, record] of shared.records) {
    if (signal.aborted) return true
    if (!parents.has(record.path[0] ?? id)) continue
    await inOrder(async () => {
      const current = shared.records.get(id)
      const path = [...current.path]
      for (let parent = parents.get(path[0] ?? id); parent && parent !== id && !path.includes(parent); parent = parents.get(parent)) {
        path.unshift(parent)
      }
      if (path.length > current.path.length) await save(ctx, id, { ...current, path })
    })
  }
  if (!different.size) return signal.aborted

  const readAt = Date.now()
  await wait(QUIET)
  let again = false
  for (const [sessionID, before] of different) await inOrder(async () => {
    if (signal.aborted) return
    const session = await ctx.session.get({ sessionID }).catch(() => null)
    if (!session) return
    const total = amounts(session.tokens)
    if (shared.heard.get(sessionID) >= readAt || total.some((value, index) => value !== before[index])) return void (again = true)
    const record = await recordOf(ctx, sessionID, session)
    const missed = total.map((value, index) => Math.max(value - (record.known ?? total)[index], 0))
    if (missed.some(Boolean)) {
      const model = record.model ?? session.model ?? await answeredBy(ctx, sessionID)
      if (!model) return
      add(record.hours, { model, time: session.time.updated, tokens: missed, steps: 0 })
    }
    if (shared.heard.get(sessionID) >= readAt) return void (again = true)
    record.known = total
    record.title = session.title ?? record.title
    await save(ctx, sessionID, record)
  })
  return again || signal.aborted
}

async function loadPrices(ctx) {
  const providers = [...new Set([...shared.records.values()].flatMap((record) => [record.past ?? {}, record.hours].flatMap(Object.values).flatMap(Object.keys)).map((key) => key.slice(0, key.indexOf("/"))))]
  shared.catalog ??= await ctx.storage.get(PRICES) ?? null
  const current = shared.catalog && Date.now() - shared.catalog.at < DAY && covers(shared.catalog.models, providers)
  // Ask again right away only when there is a provider that wasn't there before.
  const asked = providers.sort().join()
  if (current || (asked === shared.asked && Date.now() - shared.triedPrices < HOUR)) return
  shared.asked = asked
  shared.triedPrices = Date.now()
  if (modelFetchDisabled() && !process.env.OPENCODE_MODELS_URL) return
  const response = await fetch(`${process.env.OPENCODE_MODELS_URL ?? "https://models.dev"}/api.json`, { signal: AbortSignal.timeout(20 * SECOND) })
  if (!response.ok) return
  shared.catalog = { at: Date.now(), models: compact(await response.json(), providers) }
  await ctx.storage.set(PRICES, shared.catalog)
}

/** Never awaited by the usage RPC. An unavailable catalog cannot replace working rates. */
function refreshOpenRouter(ctx) {
  const now = Date.now()
  if (!matches.size || modelFetchDisabled() || router.refreshing || now - router.triedAt < HOUR) return
  if (router.catalog?.identityKey === identityKey && now - router.catalog.at < DAY) return
  router.triedAt = now
  router.refreshing = (async () => {
    const response = await fetch("https://openrouter.ai/api/v1/models", {
      signal: AbortSignal.timeout(20 * SECOND), credentials: "omit", redirect: "error",
    })
    if (!response.ok) return
    const models = compactOpenRouter(await response.json(), identities)
    if (!models) return
    const catalog = { at: Date.now(), identityKey, models }
    await ctx.storage.set(OPENROUTER_PRICES, catalog)
    router.catalog = catalog
  })().catch(() => {}).finally(() => { router.refreshing = null })
}

export default {
  id: ID,
  async setup(ctx) {
    const stop = new AbortController()
    // Sets the start before the first event, so the import and the events never cover the same step.
    await load(ctx).catch(() => {})
    if (matches.size) {
      router.loading ??= ctx.storage.get(OPENROUTER_PRICES).then((saved) => { router.catalog = saved ?? null }).catch(() => {})
      await router.loading
      refreshOpenRouter(ctx)
    }
    let timer
    const later = (time) => {
      clearTimeout(timer)
      if (stop.signal.aborted) return
      timer = setTimeout(compare, time)
      timer.unref?.()
    }
    const compare = async () => {
      refreshOpenRouter(ctx)
      if (Date.now() >= shared.checkAt) {
        shared.checkAt = Date.now() + HOUR
        const again = await load(ctx).then(() => check(ctx, stop.signal)).catch(() => true)
        if (again) shared.checkAt = Date.now() + RETRY
      }
      later(Math.min(Math.max(shared.checkAt - Date.now(), SECOND), RETRY))
    }

    const listen = async () => {
      const types = ["session.step.started", "session.step.ended", "session.step.failed", "session.usage.recorded", "session.renamed"]
      while (!stop.signal.aborted) {
        try {
          for await (const event of ctx.event.subscribe({ types, signal: stop.signal })) {
            if (stop.signal.aborted) return
            if (shared.events.has(event.id)) continue
            shared.events.add(event.id)
            if (shared.events.size > 5000) shared.events.delete(shared.events.values().next().value)
            shared.heard.set(event.data.sessionID, Date.now())
            inOrder(async () => { await load(ctx); await learn(ctx, event) })
          }
        } catch {}
        if (stop.signal.aborted) return
        // The connection ended. Listen again, and look for what was missed.
        await wait(SECOND)
        if (stop.signal.aborted) return
        refreshOpenRouter(ctx)
        shared.checkAt = 0
        later(CHECK)
      }
    }

    const object = { type: "object" }
    await ctx.rpc.register({ id: ID, methods: { getUsage: { input: object, output: object }, importHistory: { input: object, output: object } }, events: {} }, {
      getUsage: async (input) => {
        await load(ctx)
        refreshOpenRouter(ctx)
        await Promise.race([shared.last, wait(PATIENCE)])
        shared.pricing ??= loadPrices(ctx).catch(() => {}).finally(() => { shared.pricing = null })
        await Promise.race([shared.pricing, wait(PATIENCE)])
        const [models, providers] = await Promise.all([ctx.model.list(), ctx.provider.list()]).then((lists) => lists.map((item) => item.data), () => [[], []])
        const own = new Map(models.map((model) => [`${model.providerID}/${model.id}`, model]))
        const catalog = shared.catalog?.models
        const result = report([...shared.records], {
          sessionID: input?.sessionID,
          timeZone: input?.timeZone,
          price: (provider, model) => native(own.get(`${provider}/${model}`)?.cost) ?? find(catalog, provider, model)?.prices ?? null,
          estimate: (key) => router.catalog?.models?.[matches.get(key)],
          name: (provider, model) => ({
            provider: providers.find((item) => item.id === provider)?.name ?? provider,
            name: own.get(`${provider}/${model}`)?.name ?? find(catalog, provider, model)?.name ?? model,
          }),
        })
        return { ...result, pricesAt: shared.catalog?.at ?? null }
      },
      // Old conversations come from import_history.py. Sending one again replaces what was imported.
      importHistory: async ({ sessionID, messages }) => {
        await load(ctx)
        let ok = false
        await inOrder(async () => {
          const session = await ctx.session.get({ sessionID })
          const record = await recordOf(ctx, sessionID, session)
          record.past = history(messages, { from: session.fork ? session.time.created : 0, until: shared.start })
          await save(ctx, sessionID, record)
          ok = true
        })
        return { ok }
      },
    })

    // Every folder gets the same events. Keep one listener and a second for handover.
    let listening = false
    const start = () => {
      if (listening) return
      listening = true
      void listen()
      later(CHECK)
    }
    if (!folders.size) shared.checkAt = 0
    folders.add(start)
    if (folders.size <= 2) start()
    return () => {
      if (!folders.delete(start)) return
      stop.abort()
      clearTimeout(timer)
      if (listening) for (const next of [...folders].slice(0, 2)) next()
    }
  },
}
