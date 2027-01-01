// Runs real briefs or check-ins without posting them: the schedule's own reading, the same request, a muted conversation
// of its own. The report tool refuses it, and this prints what the report would have said. It prints private mail: keep it local.
//   OC_PASSWORD=... node brief-check.mjs http://127.0.0.1:4096 <Everything's conversation id> provider/model [brief|check] [times]
import { AGENT_PROMPT, BRIEF_PROMPT, CHECK_PROMPT } from "./background.mjs"
import { describeApps, readingPlan } from "./apps.mjs"
import { OFFERS_MS, offersIn } from "./offers.mjs"

const [base, home, model, kind = "brief", times = "1"] = process.argv.slice(2)
const timeZone = process.env.TIME_ZONE ?? "America/New_York"
const headers = { authorization: `Basic ${Buffer.from(`opencode:${process.env.OC_PASSWORD}`).toString("base64")}`, "content-type": "application/json" }
async function call(method, path, body) {
  const response = await fetch(base + path, { method, headers, body: body && JSON.stringify(body) })
  const text = await response.text()
  if (!response.ok) throw new Error(`${method} ${path}: ${response.status} ${text.slice(0, 300)}`)
  return text ? JSON.parse(text).data ?? JSON.parse(text) : null
}
const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms))
const until = async (look, ms) => { for (const end = Date.now() + ms; Date.now() < end; await pause(500)) { const value = await look(); if (value) return value } throw new Error("too slow") }

/** One page through a one-time schedule, cut to the fields the brief uses. The schedule is deleted, and its result with it. */
async function page({ action, input }) {
  const code = `const r = await tools.composio.COMPOSIO_MULTI_EXECUTE_TOOL({ tools: [{ tool_slug: ${JSON.stringify(action)}, arguments: ${JSON.stringify(input)} }], sync_response_to_workbench: false })
const d = r.data.results[0].response.data
return { done: true, state: { nextPageToken: d.nextPageToken, bounded_outcome: d.bounded_outcome && { complete: d.bounded_outcome.complete },
  summary_view: d.summary_view && d.summary_view.map(({ calendar, title, start, end, is_all_day }) => ({ calendar, title, start, end, is_all_day })),
  messages: d.messages && d.messages.map((m) => ({ messageId: m.messageId, threadId: m.threadId, sender: m.sender, to: m.to, subject: m.subject, messageTimestamp: m.messageTimestamp, labelIds: m.labelIds, preview: { body: String((m.preview && m.preview.body) || "").slice(0, 240) } })) } }`
  const { id } = await call("POST", "/api/experimental/automation", { sessionID: home, name: "Brief check", trigger: { type: "at", at: "in 3 hours" }, action: { type: "code", code } })
  try {
    await call("POST", `/api/experimental/automation/${id}/run`)
    return await until(async () => (await call("GET", "/api/experimental/automation")).find((item) => item.id === id)?.state, 60_000)
  } finally { await call("DELETE", `/api/experimental/automation/${id}`).catch(() => {}) }
}

const now = Date.now(), read = {}
for (const { name, most, ...query } of readingPlan(kind, now, timeZone)) {
  const pages = []
  let next = "", done = false
  try {
    while (!done && pages.length < most) {
      pages.push(await page({ ...query, input: next ? { ...query.input, page_token: next } : query.input }))
      next = pages.at(-1).nextPageToken
      done = !next
    }
  } catch (error) { console.error(`${name}: ${error.message}`) }
  read[name] = { pages, done }
}
const apps = describeApps(read, { since: now - 24 * 60 * 60_000, timeZone })
console.log(`${apps}\n\n== ${apps.length} characters`)
const chats = (await call("GET", "/api/session?limit=60")).filter((item) => !item.parentID && item.agent !== "proactive" && item.time?.archived == null && now - item.time.updated < OFFERS_MS).slice(0, 12)
const offers = (await Promise.all(chats.map(async (item) => offersIn((await call("GET", `/api/session/${item.id}/message?limit=100`)).reverse(), now).map((offer) => ({ chat: item.title, ...offer }))))).flat()
console.log(`== ${offers.length} offers from chats`)
const context = { now: new Intl.DateTimeFormat("en-US", { timeZone, dateStyle: "full", timeStyle: "short" }).format(now), timeZone, alreadyRaised: [], ...(offers.length ? { offeredInChats: offers } : {}) }
const [providerID, rest] = [model.slice(0, model.indexOf("/")), model.slice(model.indexOf("/") + 1)]
const [id, variant] = rest.split("#")
const { location } = await call("GET", `/api/session/${home}`)
for (let run = 1; run <= Number(times); run++) {
  const started = Date.now()
  const session = await call("POST", "/api/session", { title: "Brief check", metadata: { "unbound.test": true }, agent: "proactive", model: { providerID, id, ...(variant ? { variant } : {}) }, location: { directory: location.directory } })
  try {
    await call("PUT", `/api/experimental/push/session/${session.id}`, { level: "none" })
    await call("POST", `/api/session/${session.id}/prompt`, { text: `${AGENT_PROMPT}\n\n${kind === "brief" ? BRIEF_PROMPT : CHECK_PROMPT}\n\nRun type: ${kind}\n<context>\n${JSON.stringify(context, null, 1)}\n</context>\n<apps>\n${apps}\n</apps>` })
    const messages = await until(async () => { const all = await call("GET", `/api/session/${session.id}/message?limit=100`); return all.some((item) => item.type === "idle") && all }, 10 * 60_000)
    const calls = messages.filter((item) => item.type === "assistant").flatMap((item) => item.content).filter((part) => part.type === "tool")
    console.log(`\n== Run ${run}: ${Math.round((Date.now() - started) / 1000)} s, ${calls.length} tool calls`)
    for (const part of calls) console.log(JSON.stringify(part.state?.input ?? part.input ?? part).slice(0, 3000))
  } finally {
    // OpenCode looks up "muted" when it sends the alert, a moment after the end. A session deleted by then isn't muted any more.
    await new Promise((resolve) => setTimeout(resolve, 3000))
    await call("DELETE", `/api/session/${session.id}`)
  }
}
