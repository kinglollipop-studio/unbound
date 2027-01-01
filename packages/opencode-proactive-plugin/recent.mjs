// What the brief and check-ins hear about the owner's conversations: one entry for each main conversation, its tasks
// included, with the owner's own channels first. A long job in one conversation can't push the others out.

import { isTest } from "./open.mjs"
import { lastReply } from "./replies.mjs"
import { asksOwner } from "./watch.mjs"

const MOST = 12
const LOOSE = 3 // conversations that aren't a channel in the sidebar
const TASKS = 2

const millis = (value) => typeof value === "number" ? value : value ? new Date(value).getTime() : 0

/** A result opens a long reply and a question ends it, so keep both ends. */
export const bothEnds = (text, start = 250, end = 350) => text.length > start + end ? `${text.slice(0, start)} … ${text.slice(-end)}` : text

export function briefingTaskIsPrivate(id, tasks, automationID) {
  if (tasks.has(id)) return true
  if (!automationID || typeof id !== "string") return false
  const prefix = `ses_${automationID}_`
  return id.startsWith(prefix) && /^\d+$/.test(id.slice(prefix.length))
}

/** Project history for the briefing only, using native inputs rather than keywords in the reply. */
export function briefingMessages(messages, tasks, automationID) {
  const kept = [], privateIDs = new Set()
  const privateTask = (id) => briefingTaskIsPrivate(id, tasks, automationID)
  let start = 0, privateTail = false
  for (let end = 0; end < messages.length; end++) {
    if (messages[end].type !== "idle" && end < messages.length - 1) continue
    const turn = messages.slice(start, end + 1)
    privateTail = turn.some(({ type, metadata }) => {
      if (type === "user") {
        return privateIDs.has(metadata?.["unbound.replyTo"]?.messageID) ||
          privateTask(metadata?.sessionOrigin?.sessionID) || privateTask(metadata?.["unbound.from"]?.sessionID)
      }
      if (type !== "synthetic") return false
      const { source, childID, automation, reports } = metadata ?? {}
      return (source === "automation" && automationID && automation?.id === automationID) ||
        (source === "subagent" && privateTask(childID)) ||
        (Array.isArray(metadata?.["unbound.taskLinks"]?.items) && metadata["unbound.taskLinks"].items.some((item) => privateTask(item?.childID))) ||
        (source === "unbound-result-return" && Array.isArray(reports) && reports.some((id) => privateIDs.has(id)))
    })
    // A generated turn may combine its inputs in a single answer. Only the whole turn can be made safe.
    if (privateTail) {
      for (const { id } of turn) if (id) privateIDs.add(id)
    } else {
      for (const message of turn) kept.push(message)
    }
    start = end + 1
  }
  return { messages: kept, privateIDs, privateTail }
}

/** The app gives a channel its place in the sidebar. A plain conversation can carry an icon, but no place. */
export const isChannel = (session) => {
  const sidebar = session?.metadata?.["unbound.sidebar"]
  return typeof sidebar?.primary === "boolean" || sidebar?.project === true
}

/** The latest sessions as families: a main conversation and its tasks, with the time anything happened in one of them. */
export function families(sessions, roots = new Map()) {
  const byID = new Map([...roots, ...sessions.map((session) => [session.id, session])])
  const found = new Map()
  for (const session of sessions) {
    let root = session
    for (let depth = 0; root?.parentID && depth < 10; depth++) root = byID.get(root.parentID)
    if (!root || root.parentID) continue
    const family = found.get(root.id) ?? { root, tasks: [], updated: 0 }
    if (session !== root) family.tasks.push(session)
    family.updated = Math.max(family.updated, millis(session.time?.updated))
    found.set(root.id, family)
  }
  return [...found.values()]
}

/** Which families to read: channels first, then the latest. */
export function choose(all, most = MOST, loose = LOOSE) {
  const sorted = all.filter(({ root }) => !isTest(root) && root.time?.archived == null).sort((left, right) => right.updated - left.updated)
  const channels = sorted.filter(({ root }) => isChannel(root)).slice(0, most)
  return [...channels, ...sorted.filter(({ root }) => !isChannel(root)).slice(0, Math.min(loose, most - channels.length))]
}

/**
 * One entry, or null when the owner was told nothing new since then. `read(sessionID)` returns the messages.
 * For Everything, `home`, only its tasks count: the brief is its own next message, and what it said may have been about anything.
 */
export async function describeFamily({ root, tasks }, since, read, home = false, viewed = millis(root.time?.viewed),
  reply = async (id, idle) => lastReply(await read(id), idle)) {
  const said = home ? { at: 0, text: "" } : await reply(root.id, millis(root.time?.idle))
  // A result the conversation hasn't passed on yet. Later ones are in its own words.
  const untold = tasks.filter(({ agent, time }) => !/^explore/.test(agent ?? "") && millis(time?.idle) > Math.max(since, said.at) && millis(time?.idle) >= millis(time?.busy))
    .sort((left, right) => millis(right.time.idle) - millis(left.time.idle))
  const most = home ? 5 : TASKS
  const results = (await Promise.all(untold.slice(0, most).map(async ({ id, title, time }) => ({ title, lastReply: bothEnds((await reply(id, millis(time.idle))).text, 150, 150) }))))
    .filter((task) => task.lastReply)
  if (said.at <= since && !results.length) return null
  const tasksToo = { ...(results.length ? { newTaskResults: results } : {}), ...(untold.length > most ? { moreTaskResults: untold.length - most } : {}) }
  if (home) return { title: root.title, ...tasksToo }
  const seen = viewed >= said.at
  return {
    title: root.title,
    seen,
    ...(!seen && !said.answered && asksOwner(said.text) ? { asksOwner: true } : {}),
    lastReply: seen ? bothEnds(said.text, 150, 250) : bothEnds(said.text, 300, 700),
    ...tasksToo,
  }
}
