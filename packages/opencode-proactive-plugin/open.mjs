// What still needs the owner: OpenCode's own open questions and approvals, plus unread questions a reply ended with.
// The coordinator plugin's ledger adds what a conversation wrote down as waiting for the owner.
// OpenCode and the ledger are the list. This file only remembers how often the owner was reminded of each item.

const MINUTE = 60_000
const HOUR = 60 * MINUTE
const DAY = 24 * HOUR
export const REMIND = Object.freeze({
  after: [DAY, 3 * DAY, 7 * DAY], // after the first reminder. The morning brief usually takes the place of the first of these
  gap: 3 * HOUR, // between two reminders
})
export const OPEN = "open:"
export const LINE = "request:"
const STORE = "unbound.proactive.open"

const clip = (text, max) => {
  const flat = String(text ?? "").replace(/\s+/g, " ").trim()
  return flat.length > max ? `${flat.slice(0, max - 1)}…` : flat
}

/** A made-up conversation that a check left behind. A tester marks the main conversation, which covers its tasks. */
export const isTest = (session) => session?.metadata?.["unbound.test"] === true

/** What a question or approval asks, in a few words. */
export function describe(request) {
  if (request.action) return clip(`approval for ${request.action}${request.resources?.length ? `: ${request.resources.join(", ")}` : ""}`, 120)
  const field = request.fields?.find((item) => !item.hidden)
  return clip(field?.description || field?.title || request.title || "a question", 120)
}

/** The sentence that asks, taken from the end of a reply. */
export const questionIn = (reply) => clip(String(reply).replace(/[*_`#]/g, "").match(/[^.!?\n]+\?(?=[^?]*$)/)?.[0] ?? String(reply).split("\n").findLast((line) => line.trim()) ?? "", 120)

/** How many reminders an item should have had by now. */
const steps = (item, now, { after }) => [item.first, ...after].filter((wait) => now - item.since >= wait).length

/**
 * Brings the remembered items in line with what is open now. What is gone was answered, skipped or closed.
 * A restart gives a question that is asked again a new id, so it keeps its age and its reminders.
 */
export function merge(items, found, boot) {
  const before = new Map(items.map((item) => [item.id, item]))
  const ids = new Set(found.map((item) => item.id))
  return found.map((item) => {
    const old = before.get(item.id) ?? items.find((old) => old.boot !== boot && !ids.has(old.id) && old.sessionID === item.sessionID && old.what === item.what)
    return { ...item, boot, since: Math.min(item.since, old?.since ?? Infinity), done: Math.max(item.done ?? 0, old?.done ?? 0) }
  })
}

const label = ({ chat, task, what }) => `${task ? `${chat}, ${task}` : chat}: ${what}`

/** Null, or one notification for everything that is still open. `skip` holds ids someone else is about to tell. */
export function reminder({ items, at = 0 }, now, limits, skip = new Set()) {
  if (now - at < limits.gap || !items.some((item) => !skip.has(item.id) && steps(item, now, limits) > item.done)) return null
  const named = items.filter((item) => !skip.has(item.id) && item.done <= limits.after.length).sort((left, right) => left.since - right.since)
  const [first] = named
  const more = named.length - 3
  return {
    title: named.length === 1 ? first.chat : `${named.length} things still need you`,
    body: named.length === 1 ? `Still needs you: ${first.task ? `${first.task}: ` : ""}${first.what}` : `${named.slice(0, 3).map(label).join("\n")}${more > 0 ? `\nand ${more} more` : ""}`,
    sessionID: first.rootID, // the one that has waited longest
    ids: named.map((item) => item.id),
  }
}

/** After a reminder named these items. The brief also stands in for the next day's reminder. */
export const told = ({ items }, ids, now, limits, brief = false) => ({
  at: now,
  items: items.map((item) => !ids.includes(item.id) || (brief && now - item.since < item.first) ? item
    : { ...item, done: Math.max(item.done, steps(item, now, limits), brief ? 2 : 1) }),
})

/** For the morning brief: what the last one didn't name yet, and how many older ones are left. */
export function forBrief({ items }, now, max = 6) {
  const fresh = items.filter((item) => item.done < 2).sort((left, right) => left.since - right.since)
  const older = items.length - Math.min(fresh.length, max)
  if (!items.length) return null
  return {
    new: fresh.slice(0, max).map((item) => ({ key: `${OPEN}${item.id}`, conversation: item.chat, ...(item.task ? { task: item.task } : {}), waitsFor: item.what, hours: Math.round((now - item.since) / HOUR) })),
    ...(older ? { older } : {}),
  }
}

/** The remembered items. Every folder has a copy of this plugin, so changes wait their turn. */
export function openStore(ctx, shared) {
  const read = async () => ({ items: [], at: 0, ...await ctx.storage.get(STORE) })
  return {
    read,
    change: (update) => {
      const next = (shared.turn ?? Promise.resolve()).then(async () => {
        const before = await read(), after = await update(before)
        if (JSON.stringify(after) !== JSON.stringify(before)) await ctx.storage.set(STORE, after)
        return after
      })
      shared.turn = next.catch(() => {})
      return next
    },
  }
}
