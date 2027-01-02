// Pauses a conversation when its model's plan has nothing left, and asks how to carry on.
// `model.request` runs before anything is sent, so holding it there spends nothing. The question
// is OpenCode's own form, which also alerts the owner's phone.

import { createHash } from "node:crypto"

const PAUSE = "unbound.fallback.pause:"
const CHOICE = "unbound.fallback.choice:"
const MINUTE = 60_000
const WEEK = 7 * 24 * 60 * MINUTE
const CHECK_EVERY = 5_000
const LOOK_EVERY = 1_000
const HELD_TRIES = 5
const REFUSED_FOR = 60 * MINUTE
// Hold a refusal past any usage refresh that the same refusal started.
const REFUSED_HOLD = MINUTE / 2
const READING_TIMEOUT = 8_000
const UNKNOWN_FOR = 5 * MINUTE
// Nothing listens here, so a request sent to it never reaches the provider.
export const NOWHERE = "http://127.0.0.1:1/v1"
const CLAUDE = "claude-agent"
const allowanceKey = (provider, limit) => limit?.account === "claude-2" ? `${provider}/claude-2` : provider

export const MODES = ["ask", "fallback", "continue"]

// A plan or a budget that is used up, not a short "too many requests".
export const isPlanLimit = (error, provider) => /limit|quota/.test(String(error?.type)) && error.type !== "provider.rate-limit" && !isNotOnPlan(error, provider)

function isClaudeRefusal(error) {
  if (error?.type !== "provider.rate-limit") return false
  try { return JSON.parse(error.response?.body ?? "")?.status === "rejected" } catch { return false }
}

/** OpenCode also reports a model or an account that Google's plan doesn't cover as a used-up quota. */
export const isNotOnPlan = (error, provider) => provider === "google-ai-plan" && error?.type === "provider.quota" && !/reached your monthly/i.test(error.message ?? "")

/** The owner can let a project keep going into credits. Entries are project IDs or folders. */
export function keepsGoing(projects, session) {
  const folder = session.location?.directory ?? ""
  return projects.some((entry) => typeof entry === "string" && entry.length > 1 && entry !== "global" &&
    (entry === session.projectID || folder === entry || folder.startsWith(`${entry.replace(/\/+$/, "")}/`)))
}

const balanceLeft = (reading) => {
  const left = reading?.credits?.left ?? reading?.balance
  return typeof left === "number" && Number.isFinite(left) && left > 0
}
const hasBalance = (reading) => {
  const left = reading?.credits?.left ?? reading?.balance
  return typeof left === "number" && Number.isFinite(left)
}

/** The one rule for whether a reading proves a hold is over: a positive credit balance or a
 * newer working subscription reading. An empty wallet or no proof never ends a hold. */
export function recovered(reading, refused, now = Date.now()) {
  if (!reading || reading.reached !== false) return false
  if (hasBalance(reading)) {
    return balanceLeft(reading) && (reading.checkedAt ?? 0) > (refused?.at ?? 0)
  }
  return (reading.checkedAt ?? 0) > (refused?.holdUntil ?? refused?.at ?? 0)
}

/** A provider's own refusal counts until a newer reading says otherwise. A readable credit balance above zero also ends it. */
export function combine(reading, refused, now = Date.now()) {
  const newer = recovered(reading, refused, now)
  if (!refused || refused.until <= now || newer) return reading ?? {}
  // It refused, so credits didn't help either.
  return { ...reading, reached: true, hasCredits: false, refused: true, meterHasCredits: reading?.hasCredits,
    ...(refused.credit ? { credit: true } : {}), ...(refused.again ? { refusedAgain: true } : {}) }
}

/** A stored wait for credit that ran out; it must not outlive a refill. */
export const isCreditWait = (value) => value?.credit === true || value?.resetAt == null

/** A refusal from credit that ran out, not a subscription with a reset time or purchased credits. */
export function isCreditRefusal(limit, now = Date.now()) {
  if (limit?.credit === false) return false
  if (limit?.credit === true) return true
  if (limit?.resetAt != null && limit.resetAt > 0) return false
  if ((limit?.refused ? limit.meterHasCredits : limit?.hasCredits) === true) return false
  return limit?.checkedAt == null || (limit?.resetAt == null && typeof limit?.credits?.left === "number")
}

// A refusal can block a retry, but a no-credit meter never blocks a new request.
const noCredits = (limit) => (limit.refused ? limit.meterHasCredits : limit.hasCredits) === false
// A credit wallet is only shown; until the provider itself refuses, it never blocks a request.
const balanceOnly = (limit) => typeof limit?.credits?.left === "number" && limit?.refused !== true
export const blocksRequest = (limit) => limit?.reached === true && !noCredits(limit) && !balanceOnly(limit)

export function question({ limit, provider, target, timeZone, providerName }) {
  const credit = limit.refused === true && limit.credit === true
  if (credit) {
    const name = providerName ?? limit.name ?? provider
    const again = limit.refusedAgain === true
    const title = again ? `${name} is still out of credits` : `${name} is out of credits`
    const options = [
      { value: "retry", label: "I've topped up, try again", description: `Sends your message to ${name} again. It stays paused if it's still out.` },
      ...(target ? [{ value: "switch", label: `Switch to ${target.name}`, description: `Its fallback. ${name} comes back after you top it up.` }] : []),
      { value: "wait", label: "Wait until I top up", description: "It stays paused until you send a new message or add credits." },
    ]
    return {
      title,
      metadata: { kind: "question", plugin: "unbound.fallback" },
      fields: [{
        key: "q0", type: "string", required: true, custom: false, title, default: options[0].value, options,
        description: again ? `${name} refused again just now. This project is paused, with its work kept.`
          : "This project is paused, with its work kept. Your answer covers its chats until you top up.",
      }],
    }
  }
  const name = limit.name ?? providerName ?? provider
  const label = limit.label ?? `${name} allowance`
  const day = (options) => new Intl.DateTimeFormat("en-US", { timeZone, weekday: "long", ...options }).format(limit.resetAt)
  const known = limit.resetAt && timeZone
  const reset = known ? `the allowance resets on ${day()} at ${day({ weekday: undefined, hour: "numeric", minute: "2-digit" })}` : "the allowance is available again"
  const title = `Your ${label} is used up`
  const options = [
    ...(target ? [{ value: "switch", label: `Switch to ${target.name}`, description: `Its fallback. ${name} comes back after the reset.` }] : []),
    { value: "wait", label: "Wait for the reset", description: known ? `It carries on by itself on ${day()}.` : "It carries on by itself." },
    ...(limit.hasCredits === true ? [{ value: "credits", label: "Use credits", description: `Keeps ${name} and spends credits you bought.` }] : []),
  ]
  return {
    title,
    // "question" makes OpenCode alert the owner's phone. The alert shows the description.
    metadata: { kind: "question", plugin: "unbound.fallback" },
    fields: [{
      key: "q0", type: "string", required: true, custom: false, title, default: options[0].value, options,
      description: `This project is paused, with its work kept. Your answer covers it until ${reset}.`,
    }],
  }
}

// One server opens many folders, and each one runs setup. A reload can also leave a request waiting.
const live = globalThis[Symbol.for("unbound.fallback.pause")] ??= { asks: new Map(), refused: new Map(), unknown: new Map(), checks: new Set(), busy: false, timer: null }
// Shared across locations, including when a new plugin copy replaces an old one.
live.accepted ??= new Map()
live.following ??= new Set()
live.writes ??= new Map()
// One real request may be sent to test a credit refusal after a top-up or a new message.
live.probes ??= new Map()
// A new owner message gets one try through a credit refusal.
live.prompted ??= new Map()
// Credit waits known from storage or this process, so a finished step only scans when one is open.
live.creditWaits ??= new Map()

// Storage is shared by every folder. Keep each read/modify/write together across setup calls.
export async function serialize(key, work) {
  const previous = live.writes.get(key) ?? Promise.resolve()
  const result = previous.then(work, work)
  live.writes.set(key, result)
  try { return await result }
  finally { if (live.writes.get(key) === result) live.writes.delete(key) }
}

/** Uses native links only; returns no root if the chain is missing, cyclic or ambiguous. */
export async function sessionRoot(session, getSession, includeFork = false) {
  const seen = new Set()
  while (typeof session?.id === "string" && session.id) {
    const { id, parentID } = session
    if (parentID != null && session.fork != null) return null
    const fork = includeFork ? session.fork : null
    if (parentID == null && fork == null) return session
    seen.add(id)
    const next = parentID ?? fork?.sessionID
    if (typeof next !== "string" || !next || seen.has(next)) return null
    session = await getSession(next)
    if (session?.id !== next) return null
  }
  return null
}

export async function setupPause(ctx, { readSettings, usableFallback, agentOf, move, nameOf, labelOf }) {
  const objects = { input: { type: "object" }, output: { type: "object" } }
  const limits = ctx.rpc({ id: "unbound.limits", methods: { getLimits: objects }, events: {} })
  const proactive = ctx.rpc({ id: "unbound.proactive", methods: { getBackground: objects }, events: {} })
  const switching = new Map()
  const retried = new Set()
  const reask = new Map()
  const exempt = Array.isArray(ctx.options?.keepGoing) ? ctx.options.keepGoing : []
  const modeOf = (settings, session) => keepsGoing(exempt, session) ? "continue" : settings.planLimit
  let changed = async () => {}

  /** True only while this provider has a refusal, probe or stored credit wait that a balance could clear. */
  const hasHold = (providerID) => {
    if (!providerID) return false
    const matches = (source) => source === providerID || source.startsWith(`${providerID}/`)
    return [...live.refused.keys()].some(matches) || [...live.probes.keys()].some(matches) ||
      [...live.creditWaits.values()].some(matches)
  }

  /** `reached` is true, false or unknown. Unknown never pauses anything. */
  async function limitOf(ref, force = false) {
    // A request without a hold never touches balances. With one, Limits returns only that
    // provider's known balance and refreshes it in the background, so this never waits for it.
    const balances = hasHold(ref.providerID)
    const read = (fresh) => {
      let timer
      return Promise.race([
        limits.getLimits({ provider: ref.providerID, model: ref.id, ...(balances ? { balance: true } : {}),
          ...(fresh ? { fresh } : {}), ...(force && fresh ? { force: true } : {}) }).catch(() => null),
        new Promise((resolve) => { timer = setTimeout(resolve, READING_TIMEOUT, null) }),
      ]).finally(() => clearTimeout(timer))
    }
    let reading = await read(false)
    // Nothing is known just after a restart, and a page that is down shouldn't slow every request.
    const source = allowanceKey(ref.providerID, reading)
    const unknown = reading?.state === "unknown" && !(live.unknown.get(source) > Date.now())
    if (unknown) live.unknown.set(source, Date.now() + UNKNOWN_FOR)
    if (force || unknown || (reading?.state === "near" && combine(reading, live.refused.get(source)).reached !== true)) reading = await read(true) ?? reading
    const refused = live.refused.get(source)
    const current = combine(reading, refused)
    if (refused && current.refused !== true && current.reached === false) live.refused.delete(source)
    if (noCredits(current) && live.accepted.get(nameOf(ref)) > (current.checkedAt ?? 0)) {
      return { ...current, reached: false }
    }
    return current
  }

  async function rootOf(session) {
    // Fork origins are only for backup settings; they do not change who answers a plan-limit question.
    const root = await sessionRoot(session, (sessionID) => ctx.session.get({ sessionID }))
    if (!root) throw new Error("invalid_session_lineage")
    return root
  }
  // "global" is every folder without a repository, so a conversation there answers for itself.
  const projectOf = (root) => root.projectID && root.projectID !== "global" ? root.projectID : root.id
  const choiceKey = (project, provider) => `${CHOICE}${project}:${provider}`

  async function choiceOf(project, provider) {
    const choice = await ctx.storage.get(choiceKey(project, provider))
    return choice?.until > Date.now() ? choice : null
  }

  // Credits were accepted for the limits the owner was asked about, not for another one of the same provider.
  // Each approval keeps its own model and expiry, including choices saved as a plain list of labels.
  const approvalsOf = (choice, now = Date.now()) => {
    const active = new Map()
    for (const entry of choice?.limits ?? []) {
      if (entry !== null && typeof entry === "object") {
        if (entry.until > now) active.set(entry.label ?? null, { label: entry.label ?? null, model: entry.model, until: entry.until })
      } else if (choice?.until > now) {
        active.set(entry ?? null, { label: entry ?? null, model: choice.model, until: choice.until })
      }
    }
    return active
  }
  const spends = (choice, limit, now = Date.now()) =>
    choice?.answer === "credits" && approvalsOf(choice, now).has(limit.label ?? null)

  const PROBE_FOR = 5 * MINUTE
  const pruneProbes = () => {
    const now = Date.now()
    for (const [source, probe] of live.probes) if ((probe.until ?? 0) <= now) live.probes.delete(source)
  }
  const probing = (source, sessionID) => live.probes.get(source)?.sessions?.has(sessionID) === true
  function startProbe(source, sessionID) {
    pruneProbes()
    let probe = live.probes.get(source)
    if (!probe) { probe = { until: 0, sessions: new Set() }; live.probes.set(source, probe) }
    probe.until = Date.now() + PROBE_FOR
    probe.sessions.add(sessionID)
    if (probe.sessions.size > 100) probe.sessions.delete(probe.sessions.values().next().value)
  }
  const stopProbe = (source, sessionID) => {
    const probe = live.probes.get(source)
    if (!probe) return false
    const found = probe.sessions.delete(sessionID)
    if (!probe.sessions.size) live.probes.delete(source)
    return found
  }
  const sourceMatches = (source, provider) => source === provider || source.startsWith(`${provider}/`)

  async function dropWait(project, source) {
    const key = choiceKey(project, source)
    const current = await ctx.storage.get(key)
    if (current?.answer === "wait") await ctx.storage.remove(key)
  }

  /** A successful request on one provider source ends its credit holds and credit waits for every conversation. */
  async function settleCredit(settled, sessionID, { quiet = false } = {}) {
    const matches = (source) => source === settled
    const pauses = (await ctx.storage.scan({ prefix: PAUSE, limit: 1000 })).entries
    const choices = (await ctx.storage.scan({ prefix: CHOICE, limit: 1000 })).entries
    const sources = new Set()
    const projects = new Map()
    const note = (source, project) => {
      sources.add(source)
      if (!project) return
      if (!projects.has(source)) projects.set(source, new Set())
      projects.get(source).add(project)
    }
    for (const [source, value] of live.refused) if (value?.credit === true && matches(source)) note(source)
    for (const source of live.probes.keys()) if (matches(source)) note(source)
    for (const { value } of pauses) {
      const source = value?.source ?? value?.provider
      if (source && matches(source) && isCreditWait(value)) note(source, value.project)
    }
    for (const { key, value } of choices) {
      if (value?.answer !== "wait") continue
      const source = key.slice(key.lastIndexOf(":") + 1)
      if (!matches(source)) continue
      const project = key.slice(CHOICE.length, key.length - source.length - 1)
      if (value.credit === true) note(source, project)
    }
    if (!sources.size) return
    for (const source of sources) { live.refused.delete(source); live.probes.delete(source) }
    for (const { key, value } of choices) {
      if (value?.answer !== "wait") continue
      const source = key.slice(key.lastIndexOf(":") + 1)
      const project = key.slice(CHOICE.length, key.length - source.length - 1)
      if (!sources.has(source) || !(value.credit === true || projects.get(source)?.has(project))) continue
      if ((await ctx.storage.get(key))?.at === value.at) await ctx.storage.remove(key)
    }
    for (const { key, value } of pauses) {
      const source = value?.source ?? value?.provider
      if (!source || !sources.has(source) || !isCreditWait(value)) continue
      if (value.state !== "waiting" && value.state !== "asking") continue
      const root = key.slice(PAUSE.length)
      const latest = await ctx.storage.get(key)
      if (latest?.state !== value.state || latest?.since !== value.since) continue
      if (latest.state === "asking") {
        // A live question holds real requests: release them to go through instead of canceling into stop.
        const entry = live.asks.get(`${root}:${latest.source ?? latest.provider}`)
        if (entry) {
          entry.release = true
          entry.kick?.()
          if (latest.formID) await ctx.session.form.cancel({ sessionID: root, formID: latest.formID }).catch(() => {})
          continue
        }
        if (quiet) {
          await ctx.storage.remove(key)
          live.creditWaits.delete(root)
        } else await resumeGroup(root, latest)
        continue
      }
      // The root is an implicit holder unless it already worked (rootActive).
      const holders = [...new Set([...(latest.sessions ?? []), ...(latest.rootActive ? [] : [root])])]
      if (sessionID && holders.includes(sessionID)) {
        const remaining = holders.filter((id) => id !== sessionID)
        if (!remaining.length) {
          if (quiet) {
            await ctx.storage.remove(key)
            live.creditWaits.delete(root)
          } else await savePause(root, null)
        } else {
          const next = { ...latest, sessions: remaining, ...(sessionID === root || latest.rootActive ? { rootActive: true } : {}) }
          await ctx.storage.set(key, next)
          if (!quiet) await resumeGroup(root, next)
        }
      } else if (!quiet) {
        await resumeGroup(root, latest)
      }
    }
  }

  async function savePause(root, value) {
    if (value && (value.state === "waiting" || value.state === "asking") && isCreditWait(value)) {
      live.creditWaits.set(root, value.source ?? value.provider)
    } else live.creditWaits.delete(root)
    if (value) await ctx.storage.set(PAUSE + root, value)
    else await ctx.storage.remove(PAUSE + root)
    await changed({ sessionID: root, provider: value?.provider ?? null, state: value?.state ?? "cleared" }).catch(() => {})
  }
  const record = (root, value) => serialize(PAUSE + root, () => savePause(root, value))

  function waitForPlan(root, project, source, provider, model, limit, sessions, alone) {
    return serialize(PAUSE + root, async () => {
      const current = await ctx.storage.get(PAUSE + root)
      const previous = (current?.source ?? current?.provider) === source ? current.sessions : []
      await savePause(root, { state: "waiting", ...(alone ? { alone } : {}), provider,
        ...(source === provider ? {} : { source }), model, project, since: current?.since ?? Date.now(),
        resetAt: limit.resetAt ?? null, sessions: [...new Set([...(previous ?? []), ...sessions])],
        ...(limit.credit === true ? { credit: true } : {}),
        ...(noCredits(limit) ? { afterRefusal: true } : {}),
      })
    })
  }

  async function ask(entry, limit, target) {
    const { root, project, provider, source, ignore } = entry
    const timeZone = (await proactive.getBackground({}).catch(() => null))?.settings?.timeZone
    const named = target && { ref: nameOf(target), name: await labelOf(target) }
    const providerName = (await ctx.provider?.get?.({ providerID: provider }).catch(() => null))?.data?.name
    const { id } = await ctx.session.form.create({ sessionID: root, ...question({ limit, provider, target: named, timeZone, providerName }) })
    await record(root, { state: "asking", provider, ...(source === provider ? {} : { source }), model: entry.model, project, since: entry.since,
      resetAt: limit.resetAt ?? null, sessions: [...entry.holders], formID: id, ...(limit.credit === true ? { credit: true } : {}) })
    const cancel = () => ctx.session.form.cancel({ sessionID: root, formID: id }).catch(() => {})
    const clearWait = async () => {
      if (ignore?.answer !== "wait") return
      const current = await choiceOf(project, source)
      if (!current || current.answer !== ignore.answer || current.at !== ignore.at) return
      const { entries } = await ctx.storage.scan({ prefix: PAUSE, limit: 1000 })
      if (!entries.some(({ key, value }) => key !== PAUSE + root && value.state === "waiting" && value.project === project && (value.source ?? value.provider) === source)) {
        await ctx.storage.remove(choiceKey(project, source))
      }
    }
    for (let look = 1; ; look++) {
      await new Promise((resolve) => {
        const timer = setTimeout(resolve, LOOK_EVERY)
        entry.kick = () => { clearTimeout(timer); resolve() }
      })
      entry.kick = null
      if (entry.release) {
        await cancel()
        await dropWait(project, source)
        await clearWait()
        await record(root, null)
        return "go"
      }
      if (!entry.holders.size) { await cancel(); await clearWait(); await record(root, null); return "stop" }
      const { state } = await ctx.session.form.get({ sessionID: root, formID: id })
      if (state.status === "answered") {
        const answer = state.answer.q0
        // This agent has no fallback, but the others keep the switch that was chosen for the project.
        if (answer === "wait" && ignore?.answer === "switch") {
          await waitForPlan(root, project, source, provider, entry.model, limit, entry.holders, true)
          return "stop"
        }
        if (answer === "retry") {
          if (ignore?.answer === "wait" || limit.credit === true) await dropWait(project, source)
          await record(root, null)
          return "probe"
        }
        const at = Math.max(Date.now(), (ignore?.at ?? 0) + 1)
        if (answer === "credits" && ignore?.answer === "switch") {
          await ctx.storage.set(choiceKey(project, source), { ...ignore, at, credits: [...ignore.credits ?? [], limit.label ?? null] })
          await record(root, null)
          return "chosen"
        }
        if (answer === "credits") {
          const approvals = approvalsOf(ignore?.answer === "credits" ? ignore : null)
          const label = limit.label ?? null
          approvals.set(label, { label, model: entry.model, until: limit.resetAt > Date.now() ? limit.resetAt : Date.now() + WEEK })
          const limits = [...approvals.values()]
          await ctx.storage.set(choiceKey(project, source), { answer, model: entry.model, target: named?.ref ?? null,
            until: Math.max(...limits.map((item) => item.until)), at, ...(limit.credit === true ? { credit: true } : {}), limits })
        } else {
          await ctx.storage.set(choiceKey(project, source), { answer, model: entry.model, target: named?.ref ?? null,
            until: limit.resetAt > Date.now() ? limit.resetAt : Date.now() + WEEK, at, ...(limit.credit === true ? { credit: true } : {}) })
        }
        if (answer === "wait") await waitForPlan(root, project, source, provider, entry.model, limit, entry.holders)
        else await record(root, null)
        return "chosen"
      }
      if (state.status !== "pending") { await clearWait(); await record(root, null); return "stop" }
      // Another conversation in this project was answered, or the plan is available again.
      const current = await choiceOf(project, source)
      const answered = current && (!ignore || current.answer !== ignore.answer || current.at !== ignore.at)
      const over = !answered && (live.accepted.get(`${provider}/${entry.model}`) > entry.since ||
        (look % (provider === CLAUDE ? 5 : 10) === 0 &&
          (await limitOf({ providerID: provider, id: entry.model }, provider === CLAUDE)).reached === false))
      if (answered || over) { await cancel(); await record(root, null); return over ? "go" : "chosen" }
    }
  }

  /** Decides what one request does: "go", "stop", or the model to move to. */
  async function decide(event, session, limit, freshPrompt = false) {
    const { providerID: provider, id: model } = event.model
    const { settings } = await readSettings()
    const agent = (await agentOf(session))?.id
    // Proactive never asks. It uses the fallback chosen for it, or skips the run.
    if (agent === "proactive") return await usableFallback(settings, agent, event.model, session) ?? "stop"
    const root = await rootOf(session)
    const project = projectOf(root)
    const source = allowanceKey(provider, limit)
    let bypass = reask.get(event.sessionID) === source
    for (;;) {
      // A request already probing this credit provider in this conversation goes through.
      if (limit.credit === true && probing(source, event.sessionID)) return "go"
      const target = await usableFallback(settings, agent, event.model, session)
      const saved = await choiceOf(project, source)
      // Keep the project's "wait" choice in storage until a new answer replaces it.
      // Credits were accepted for the limits the owner was asked about, not for another one of the same provider.
      const other = saved?.answer === "credits" && !spends(saved, limit)
      // The project switches to its fallback, but this agent has none it can use.
      const noSwitch = saved?.answer === "switch" && !target
      if (noSwitch && limit.hasCredits !== false && saved.credits?.includes(limit.label ?? null)) return "go"
      if (noSwitch) {
        const paused = await ctx.storage.get(PAUSE + root.id)
        if (paused?.alone && paused.state === "waiting" && (paused.source ?? paused.provider) === source) return "stop"
      }
      const ignore = (bypass && saved?.answer === "wait") || other || noSwitch ? saved : null
      const choice = ignore ? null : saved
      const probe = (bypass || freshPrompt) && limit.refused === true && limit.credit === true && limit.hasCredits !== true
      if (bypass) reask.delete(event.sessionID)
      bypass = false
      freshPrompt = false
      if (probe) {
        await dropWait(project, source)
        startProbe(source, event.sessionID)
        return "go"
      }
      if (choice?.answer === "credits" && limit.hasCredits !== false) return "go"
      if (choice?.answer === "wait") {
        await waitForPlan(root.id, project, source, provider, model, limit, [event.sessionID])
        return "stop"
      }
      if (target && (choice?.answer === "switch" || (!choice && settings.planLimit === "fallback"))) return target
      if (choice) await ctx.storage.remove(choiceKey(project, source))

      const key = `${root.id}:${source}`
      let entry = live.asks.get(key)
      if (!entry) {
        entry = { root: root.id, project, provider, source, model, ignore, since: Date.now(), holders: new Set() }
        live.asks.set(key, entry)
        entry.holders.add(event.sessionID)
        entry.done = (async () => {
          const fresh = await limitOf(event.model, true)
          if (fresh.reached === false || (!limit.refused && noCredits(fresh))) return "go"
          return ask(entry, fresh.reached === true ? fresh : limit, target)
        })().finally(() => live.asks.delete(key))
      }
      entry.holders.add(event.sessionID)
      const answer = await entry.done
      if (answer === "probe") {
        await dropWait(project, source)
        startProbe(source, event.sessionID)
        return "go"
      }
      if (answer === "stop" || answer === "go") return answer
      limit = await limitOf(event.model)
      if (limit.reached !== true) return "go"
    }
  }

  // An error must not fail the owner's message. With the plan used up, it must not spend credits either.
  const held = new Set()
  async function inspectSafely(event) {
    held.delete(event.sessionID)
    try {
      await inspect(event)
    } catch (error) {
      console.error("unbound pause:", error?.message ?? error)
      if (!blocksRequest(await limitOf(event.model).catch(() => null))) return
      event.baseURL = NOWHERE
      held.add(event.sessionID)
    }
  }
  await ctx.session.hook("model.request", (event) => event.model.providerID === CLAUDE ? undefined : inspectSafely(event))
  // Claude Code ignores the request's address, but refuses an effort it doesn't know before it sends anything.
  for (const [hook, kind] of [["context", "primary"], ["compaction", "compaction"], ["generate", "generate"], ["title", "title"]]) {
    await ctx.session.hook(hook, async (event) => {
      const request = { sessionID: event.sessionID, agent: event.agent, model: event.model, kind }
      await inspectSafely(request)
      if (request.baseURL === NOWHERE) event.options.effort = "paused"
    }, { providerID: CLAUDE })
  }

  async function inspect(event) {
    const primary = event.kind !== "title" && event.kind !== "generate"
    const freshPrompt = primary && live.prompted.delete(event.sessionID) === true
    const { settings } = await readSettings()
    if (settings.planLimit === "continue") return
    const limit = await limitOf(event.model)
    const source = allowanceKey(event.model.providerID, limit)
    if (primary && reask.get(event.sessionID) && reask.get(event.sessionID) !== source) reask.delete(event.sessionID)
    if (!blocksRequest(limit)) return
    const session = await ctx.session.get({ sessionID: event.sessionID })
    if (modeOf(settings, session) === "continue") return
    if (!primary) {
      // Not worth a question. It works again once the owner chose to spend credits.
      const choice = await choiceOf(projectOf(await rootOf(session)), source)
      if (!spends(choice, limit) || limit.hasCredits === false) event.baseURL = NOWHERE
      return
    }
    const result = await decide(event, session, limit, freshPrompt)
    if (result === "go") return
    event.baseURL = NOWHERE
    if (result === "stop") await ctx.session.interrupt({ sessionID: event.sessionID }).catch(() => {})
    else if (event.kind === "compaction") await restartCompaction(event, session, result)
    else switching.set(event.sessionID, result)
  }

  // OpenCode repeats a summary on the model it started with, so start it again on the new one.
  const byOwner = new Map()
  async function restartCompaction({ sessionID, model }, session, target) {
    await ctx.session.interrupt({ sessionID }).catch(() => {})
    await move(session, model, target, "limit")
    // Read before compact() emits its own manual compaction event.
    const manual = byOwner.get(sessionID)
    await ctx.session.compact({ sessionID })
    if (!manual) await wake(sessionID)
  }

  /** Runs first in the retry hook. Returns true when it handled the failure. */
  async function onRetry(event) {
    // Stock OpenCode's first failure in a chain is attempt 2.
    if (event.attempt <= 2) retried.delete(event.sessionID)
    const target = switching.get(event.sessionID)
    if (target) {
      switching.delete(event.sessionID)
      retried.delete(event.sessionID)
      await move(await ctx.session.get({ sessionID: event.sessionID }), event.model, target, "limit")
      event.decision = { retry: true, delay: 0 }
      return true
    }
    // Try again first, so that a short hiccup still ends in the question.
    if (held.delete(event.sessionID) && event.attempt <= HELD_TRIES) {
      event.decision = { retry: true, delay: 2_000 }
      return true
    }
    const provider = event.model.providerID
    if (!isPlanLimit(event.error, provider) && !(provider === CLAUDE && isClaudeRefusal(event.error))) return false
    const session = await ctx.session.get({ sessionID: event.sessionID })
    const mode = modeOf((await readSettings()).settings, session)
    if (mode === "continue") return false
    const limit = await limitOf(event.model)
    const source = allowanceKey(provider, limit)
    // A refused probe asks again rather than counting as another retry in the same chain.
    const wasProbe = stopProbe(source, event.sessionID)
    if (wasProbe) retried.delete(event.sessionID)
    // Retry a refusal at most once per failure chain so a contradicting usage reading can't loop.
    if (!noCredits(limit) && retried.has(event.sessionID)) {
      if (mode === "fallback") return false
      event.decision = { retry: false }
      return true
    }
    // Only the refusal showed that the plan is used up. The repeated request then asks.
    retried.add(event.sessionID)
    const now = Date.now()
    const wait = event.decision.retry ? event.decision.delay : 0
    const credit = isCreditRefusal(limit, now)
    live.accepted.delete(nameOf(event.model))
    live.refused.set(source, { at: now, holdUntil: now + (noCredits(limit) ? (limit.reached === true ? 0 : CHECK_EVERY) : REFUSED_HOLD),
      until: now + Math.max(REFUSED_FOR, wait), ...(credit ? { credit: true } : {}), ...(wasProbe ? { again: true } : {}) })
    if (noCredits(limit)) {
      // It really refused. Ask independently of the failed turn, so a new message can try while the card is open.
      event.decision = { retry: false }
      if (live.following.has(event.sessionID)) return true
      live.following.add(event.sessionID)
      const observed = { ...limit, reached: true, refused: true, meterHasCredits: false }
      void decide(event, session, observed).then(async (result) => {
        if (result === "stop") return
        if (result !== "go") await move(session, event.model, result, "limit")
        await wake(event.sessionID)
      }).catch((error) => console.error("unbound pause:", error?.message ?? error))
        .finally(() => live.following.delete(event.sessionID))
      return true
    }
    event.decision = { retry: true, delay: 0 }
    return true
  }

  /** A new message in a waiting conversation means the owner is back, so it asks again. */
  async function onPrompt(event, session) {
    retried.delete(session.id)
    if (event.metadata?.["unbound.from"]) return
    live.prompted.set(session.id, Date.now())
    if (live.prompted.size > 500) live.prompted.delete(live.prompted.keys().next().value)
    reask.delete(session.id)
    // A child has no pause record or choice of its own; the prompt marker still lets its request probe.
    if (session.parentID) return
    await serialize(PAUSE + session.id, async () => {
      const paused = await ctx.storage.get(PAUSE + session.id)
      if (paused?.state !== "waiting" || paused.afterRefusal) return
      reask.set(session.id, paused.source ?? paused.provider)
      // A credit refusal's wait keeps its other paused chats so a successful try can wake them.
      const credit = paused.credit === true || live.refused.get(paused.source ?? paused.provider)?.credit === true
      const remaining = credit && Array.isArray(paused.sessions) ? paused.sessions.filter((id) => id !== session.id) : []
      if (remaining.length) await savePause(session.id, { ...paused, sessions: remaining, rootActive: true })
      else await savePause(session.id, null)
    })
  }

  /** Before a turn: true when this model's plan is used up and the owner chose the fallback. */
  async function leaves(session, ref) {
    const { settings } = await readSettings()
    if (modeOf(settings, session) === "continue") return false
    const limit = await limitOf(ref)
    if (!blocksRequest(limit)) return false
    const choice = await choiceOf(projectOf(await rootOf(session)), allowanceKey(ref.providerID, limit))
    return choice ? choice.answer === "switch" : settings.planLimit === "fallback"
  }

  // Stop in the app ends the turn, but the held request doesn't notice.
  const abort = new AbortController()
  const steps = new Map()
  ;(async () => {
    for await (const { type, data } of ctx.event.subscribe({ types: ["session.execution.interrupted", "session.deleted",
      "session.compaction.started", "session.step.started", "session.step.ended", "session.step.failed"], signal: abort.signal })) {
      if (type === "session.step.started") {
        if (data.model) {
          steps.set(data.assistantMessageID, { model: data.model, sessionID: data.sessionID })
          if (steps.size > 200) steps.delete(steps.keys().next().value)
        }
        continue
      }
      if (type === "session.step.ended" || type === "session.step.failed") {
        const entry = steps.get(data.assistantMessageID)
        steps.delete(data.assistantMessageID)
        const model = entry?.model
        const sessionID = data.sessionID ?? entry?.sessionID
        if (model && type === "session.step.ended") {
          retried.delete(sessionID)
          if (model.providerID === CLAUDE) {
            const key = nameOf(model)
            live.accepted.set(key, Date.now())
            if (live.accepted.size > 200) live.accepted.delete(live.accepted.keys().next().value)
          }
          // A successful request shows that a credit provider works again and clears old credit waits.
          // Only scan storage when a credit hold, probe or known stored credit wait is open,
          // and only for the account or source that actually worked.
          const now = Date.now()
          const provider = model.providerID
          const anyOpen = [...live.refused].some(([source, value]) => value?.credit === true && sourceMatches(source, provider)) ||
            [...live.probes].some(([source, probe]) => sourceMatches(source, provider) && (probe.until ?? 0) > now) ||
            [...live.creditWaits.values()].some((source) => sourceMatches(source, provider))
          if (anyOpen) {
            const limit = provider === CLAUDE ? await limitOf(model).catch(() => null) : null
            const source = allowanceKey(provider, limit)
            const refused = live.refused.get(source)?.credit === true
            const probed = (live.probes.get(source)?.until ?? 0) > now
            const known = [...live.creditWaits.values()].some((waitSource) => waitSource === source)
            if (refused || probed || known) {
              await settleCredit(source, sessionID).catch((error) => console.error("unbound pause:", error?.message ?? error))
            }
          }
        } else if (model && type === "session.step.failed") {
          for (const [source, probe] of live.probes) {
            if (sourceMatches(source, model.providerID) && probe.sessions?.delete(sessionID) && !probe.sessions.size) live.probes.delete(source)
          }
        }
        continue
      }
      if (type === "session.compaction.started") byOwner.set(data.sessionID, data.reason === "manual")
      else {
        if (type === "session.deleted") {
          byOwner.delete(data.sessionID); retried.delete(data.sessionID); reask.delete(data.sessionID); live.prompted.delete(data.sessionID)
          for (const [source, probe] of live.probes) {
            if (probe.sessions?.delete(data.sessionID) && !probe.sessions.size) live.probes.delete(source)
          }
        }
        for (const entry of live.asks.values()) entry.holders.delete(data.sessionID)
      }
    }
  })().catch((error) => abort.signal.aborted || console.error("unbound pause:", error?.message ?? error))

  // A metadata-only update (like viewing or marking done) moves time.updated without any work.
  // Only a finished, successful turn since the wait proves the conversation worked again.
  async function workedSince(sessionID, since) {
    const at = since ?? 0
    const session = await ctx.session.get({ sessionID }).catch(() => null)
    if (!session) return false
    const time = session.time ?? {}
    if (Math.max(time.updated ?? 0, time.idle ?? 0) <= at) return false
    let result
    try {
      result = await ctx.session.context?.({ sessionID })
    } catch {
      return false
    }
    const messages = Array.isArray(result) ? result : Array.isArray(result?.data) ? result.data : null
    if (!messages) return false
    return messages.some((message) => message?.type === "idle" && message.outcome === "succeeded" &&
      (message.time?.created ?? message.time?.completed ?? 0) > at)
  }

  const wake = (sessionID, id) => ctx.session.synthetic({
    sessionID, ...(id ? { id } : {}), resume: true, description: "Carrying on after the pause",
    text: "This conversation, or one of its subagents, was paused because a plan's allowance was used up. It can carry on now. Continue the unfinished work, including any subagent that was stopped. Don't repeat commands that already finished.",
  })

  async function resumeGroup(root, pause) {
    const key = PAUSE + root
    const matches = current => current?.state === pause.state && current.since === pause.since &&
      current.formID === pause.formID && (current.source ?? current.provider) === (pause.source ?? pause.provider)
    // Read the group before sending anything. A temporary failure isn't a deleted chat.
    const ids = new Set(pause.sessions)
    ids.delete(root)
    if (!pause.rootActive) ids.add(root)
    const ready = new Set()
    for (const sessionID of ids) {
      const session = await ctx.session.get({ sessionID }).catch(error => {
        if (error?.status === 404 || error?.name === "SessionNotFoundError" || error?._tag === "SessionNotFoundError") return null
        throw error
      })
      if (session && !session.time?.archived) ready.add(sessionID)
    }
    if (pause.formID) await ctx.session.form.cancel({ sessionID: root, formID: pause.formID }).catch(() => {})
    // A child does not resume with its parent. Keep progress so a later failure doesn't replay it.
    for (const id of ids) {
      const current = await serialize(key, () => ctx.storage.get(key))
      if (!matches(current)) return
      if (id === root && current.sessions?.some(sessionID => sessionID !== root)) return
      if (ready.has(id)) {
        // OpenCode deduplicates this ID even if a receipt or the following storage write is lost.
        const seed = [key, pause.source ?? pause.provider, pause.since, pause.formID, id]
        await wake(id, "msg_" + createHash("sha256").update(JSON.stringify(seed)).digest("hex").slice(0, 32))
      }
      const more = await serialize(key, async () => {
        const current = await ctx.storage.get(key)
        if (!matches(current)) return false
        const sessions = (current.sessions ?? []).filter(sessionID => sessionID !== id)
        if (!sessions.length && (id === root || pause.rootActive)) await savePause(root, null)
        else await ctx.storage.set(key, { ...current, sessions })
        return true
      })
      if (!more) return
    }
  }

  /** Continues what waited for a reset, and what a restart cut off. */
  async function check() {
    let { entries } = await ctx.storage.scan({ prefix: PAUSE, limit: 1000 })
    live.creditWaits.clear()
    for (const { key, value } of entries) {
      if ((value.state === "waiting" || value.state === "asking") && isCreditWait(value)) {
        live.creditWaits.set(key.slice(PAUSE.length), value.source ?? value.provider)
      }
    }
    // Credit waits must not outlive a refill: clear ones whose conversation worked later, or that
    // were left behind while nothing pauses. Quiet: the work already carried on.
    // Keep unfinished sessions in a group when only some of them worked.
    const settings = (await readSettings()).settings
    const planContinue = settings.planLimit === "continue"
    const stale = []
    for (const { key, value } of entries) {
      if (value.state !== "waiting" || !isCreditWait(value)) continue
      const source = value.source ?? value.provider
      if (planContinue) { stale.push({ key, value, source }); continue }
      if (live.refused.has(source) || live.probes.has(source)) continue
      const root = key.slice(PAUSE.length)
      // A child-only group also has the root waiting unless the root already worked.
      const holders = [...new Set([...(Array.isArray(value.sessions) ? value.sessions : []), ...(value.rootActive ? [] : [root])])]
      const worked = []
      for (const id of holders) {
        if (await workedSince(id, value.since)) worked.push(id)
      }
      if (!worked.length) continue
      if (worked.length === holders.length) { stale.push({ key, value, source }); continue }
      const remaining = holders.filter((id) => !worked.includes(id))
      const next = { ...value, sessions: remaining, ...(worked.includes(root) ? { rootActive: true } : {}) }
      const updated = await serialize(key, async () => {
        const latest = await ctx.storage.get(key)
        if (latest?.state !== value.state || latest?.since !== value.since || (latest.source ?? latest.provider) !== source) return false
        await savePause(root, next)
        return true
      })
      if (updated) Object.assign(value, next)
    }
    if (stale.length) {
      const staleKeys = new Set(stale.map((item) => item.key))
      for (const { key, value, source } of stale) {
        const root = key.slice(PAUSE.length)
        await serialize(key, async () => {
          const latest = await ctx.storage.get(key)
          if (latest?.state !== value.state || latest?.since !== value.since || (latest.source ?? latest.provider) !== source) return
          await savePause(root, null)
        })
        const blocking = entries.some((entry) => entry.key !== key && !staleKeys.has(entry.key) && entry.value.state === "waiting" &&
          entry.value.project === value.project && (entry.value.source ?? entry.value.provider) === source)
        if (!blocking) {
          const choice = await ctx.storage.get(choiceKey(value.project, source))
          if (choice?.answer === "wait" && (choice.credit === true || value.credit === true || value.resetAt == null)) {
            await ctx.storage.remove(choiceKey(value.project, source))
          }
        }
        if (live.refused.get(source)?.credit === true) live.refused.delete(source)
      }
      entries = entries.filter((entry) => !staleKeys.has(entry.key))
    }
    const readings = new Map()
    // The two Claude slots are independent, but all waiting chats on one slot
    // share a single probe per pass. Limits also coalesces simultaneous readers.
    const readingFor = (provider, model, source, force) => {
      const key = `${source}:${model}`
      if (!readings.has(key)) readings.set(key, limitOf({ providerID: provider, id: model }, force))
      return readings.get(key)
    }
    await Promise.all(entries.filter(({ value }) => value.state === "waiting").map(({ value }) =>
      readingFor(value.provider, value.model, value.source ?? value.provider, value.provider === CLAUDE)))
    // An answer lasts until the plan is available again.
    const choices = await ctx.storage.scan({ prefix: CHOICE, limit: 1000 })
    for (const { key, value } of choices.entries) {
      const source = key.slice(key.lastIndexOf(":") + 1)
      const provider = source.replace(/\/claude-2$/, "")
      if (value.answer === "credits" && Array.isArray(value.limits)) {
        const active = []
        for (const entry of approvalsOf(value).values()) {
          if (!recovered(await readingFor(provider, entry.model, source, false))) active.push(entry)
        }
        if (!active.length) {
          if ((await ctx.storage.get(key))?.at === value.at) await ctx.storage.remove(key)
          continue
        }
        const until = Math.max(...active.map((item) => item.until))
        const model = active.some((item) => item.model === value.model) ? value.model : active.at(-1).model
        if (active.length !== value.limits.length || until !== value.until) {
          if ((await ctx.storage.get(key))?.at === value.at)
            await ctx.storage.set(key, { ...value, limits: active, until, model })
        }
        continue
      }
      if (value.until <= Date.now() || recovered(await readingFor(provider, value.model, source, false))) {
        if ((await ctx.storage.get(key))?.at === value.at) await ctx.storage.remove(key)
      }
    }
    // A marked credit wait choice with no waiting pause left is a leftover too.
    const left = (await ctx.storage.scan({ prefix: PAUSE, limit: 1000 })).entries
    for (const { key, value } of choices.entries) {
      if (value?.answer !== "wait" || value.credit !== true) continue
      const source = key.slice(key.lastIndexOf(":") + 1)
      if (live.refused.has(source) || live.probes.has(source)) continue
      const project = key.slice(CHOICE.length, key.length - source.length - 1)
      const waiting = left.some(({ value: pause }) => pause.state === "waiting" && pause.project === project && (pause.source ?? pause.provider) === source)
      if (!waiting && (await ctx.storage.get(key))?.at === value.at) await ctx.storage.remove(key)
    }
    for (const { key, value } of entries) {
      const root = key.slice(PAUSE.length)
      const source = value.source ?? value.provider
      const choice = await choiceOf(value.project, source)
      if (value.state === "asking") {
        if (live.asks.has(`${root}:${source}`)) continue
      } else {
        const worked = live.accepted.get(`${value.provider}/${value.model}`) > (value.since ?? 0)
        const reading = await readingFor(value.provider, value.model, source, value.provider === CLAUDE)
        const over = worked || recovered(reading)
        if (value.alone || choice?.answer === "wait" ? !over : !choice && reading?.reached === true) continue
      }
      const latest = await ctx.storage.get(key)
      if (latest?.state !== value.state || latest?.since !== value.since || (latest.source ?? latest.provider) !== source) continue
      await resumeGroup(root, latest).catch(error => console.error("unbound pause:", error?.message ?? error))
    }
  }
  const run = () => check().catch((error) => console.error("unbound pause:", error?.message ?? error))
  live.checks.add(run)
  live.timer ??= setInterval(async () => {
    const [first] = live.checks
    if (!first || live.busy) return
    live.busy = true
    await first()
    live.busy = false
  }, CHECK_EVERY).unref()

  return {
    limitOf, onRetry, onPrompt, leaves, tryWithoutCredits: async (ref) => noCredits(await limitOf(ref)),
    forget: (provider) => {
      live.refused.delete(provider)
      if (provider === CLAUDE) live.refused.delete(`${provider}/claude-2`)
      for (const key of live.accepted.keys()) if (key.startsWith(`${provider}/`)) live.accepted.delete(key)
      for (const source of live.probes.keys()) if (sourceMatches(source, provider)) live.probes.delete(source)
    },
    onChange: (send) => { changed = send },
    list: async () => (await ctx.storage.scan({ prefix: PAUSE, limit: 1000 })).entries
      .map(({ key, value }) => ({ sessionID: key.slice(PAUSE.length), ...value })),
    stop: () => {
      abort.abort()
      live.checks.delete(run)
      if (!live.checks.size) { clearInterval(live.timer); live.timer = null }
    },
  }
}
