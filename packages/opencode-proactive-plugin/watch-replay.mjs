// Replays the watch over the last days of a real server and prints counts only: no titles, no text.
// It reads conversations over the API, asks only a model on the owner's own computer, and changes nothing.
//   OC_PASSWORD=... KEY_FILE=... node watch-replay.mjs http://127.0.0.1:4096 http://own-server:8002/v1 model-id low 7
import { readFileSync } from "node:fs"
import { isOwnAddress } from "./models.mjs"
import { decide, inspect, judgePrompt, lastActivity, LIMITS } from "./watch.mjs"
import { isQuiet, DEFAULTS } from "./background.mjs"

const [server, base, model, effort, days = "7"] = process.argv.slice(2)
if (!isOwnAddress(base)) throw new Error("the judge must run on the owner's own computer")
const auth = "Basic " + Buffer.from(`opencode:${process.env.OC_PASSWORD}`).toString("base64")
const key = readFileSync(process.env.KEY_FILE, "utf8").trim()
const get = async (path) => {
  const response = await fetch(server + path, { headers: { authorization: auth }, signal: AbortSignal.timeout(60_000) })
  if (!response.ok) throw new Error(`HTTP ${response.status}`)
  return response.json()
}
async function pages(path) {
  const all = []
  for (let cursor, turn = 0; turn < 50; turn++) {
    const page = await get(`${path}${path.includes("?") ? "&" : "?"}limit=200${cursor ? `&cursor=${encodeURIComponent(cursor)}` : ""}`)
    all.push(...page.data)
    cursor = page.cursor?.next
    if (!cursor || !page.data.length) break
  }
  return all
}
async function ask(prompt) {
  const response = await fetch(`${base}/chat/completions`, { method: "POST", signal: AbortSignal.timeout(60_000), headers: { "content-type": "application/json", authorization: `Bearer ${key}` },
    body: JSON.stringify({ model, messages: [{ role: "user", content: prompt }], reasoning_effort: effort, chat_template_kwargs: { reasoning_effort: effort } }) })
  if (!response.ok) throw new Error(`HTTP ${response.status}`)
  return (await response.json()).choices[0].message.content
}

const ms = (value) => typeof value === "number" ? value : value ? new Date(value).getTime() : 0
const since = Date.now() - Number(days) * 86_400_000
const sessions = (await pages("/api/session?order=desc")).filter((session) => ms(session.time.updated) > since && !/^(proactive|explore)/.test(session.agent ?? ""))
const seen = new Set(), byDay = {}, wrote = []
let failures = 0, unreadable = 0
const tally = (at, name) => { const day = new Date(at).toLocaleDateString("en-CA", { timeZone: DEFAULTS.timeZone }); (byDay[day] ??= { turns: 0, asked: 0, problem: 0, passed: 0, certain: 0, fine: 0, quietHours: 0, questionsPassed: 0 })[name]++ }

const texts = new Map()
for (const session of sessions) {
  try { texts.set(session.id, (await pages(`/api/session/${session.id}/message`)).sort((a, b) => ms(a.time.created) - ms(b.time.created))) } catch { unreadable++ }
  if (!session.parentID) wrote.push(...(texts.get(session.id) ?? []).filter((message) => message.type === "user").map((message) => ({ id: session.id, at: ms(message.time.created) })))
}
wrote.sort((a, b) => a.at - b.at)

for (const session of sessions) {
  const messages = texts.get(session.id)
  if (!messages) continue
  const moments = []
  let begun = 0
  for (let index = 0; index < messages.length; index++) {
    const message = messages[index], at = ms(message.time.created), next = messages[index + 1]
    if (["user", "synthetic"].includes(message.type) && !begun) begun = at
    const until = next ? ms(next.time.created) : Date.now()
    if (message.type === "idle") {
      // Work that woke the conversation by itself was still running, so the watch would have known.
      const background = next?.type === "synthetic"
      if (at > since) moments.push({ now: Math.min(until, at + LIMITS.promised + 60_000), until, background, end: index + 1, time: { busy: begun || at, idle: at, viewed: 0 }, outcome: message.outcome })
      begun = 0
    } else if (begun && at > since) {
      const quiet = lastActivity(messages.slice(0, index + 1))
      // Look where the silence was longest, just before the next sign of life.
      moments.push({ now: until, until, end: index + 1, time: { busy: begun, idle: 0 }, running: true, quiet })
    }
  }
  for (const moment of moments) {
    if (!moment.running) tally(moment.now, "turns")
    if (!moment.running && !session.parentID) {
      // What the owner opened in the past isn't stored, so this counts every question they wrote past: an upper limit.
      const later = wrote.find((item) => item.id !== session.id && item.at > moment.time.idle && item.at < moment.until)
      const now = later && Math.max(later.at, moment.time.idle + LIMITS.passed) + 60_000
      const open = later && now < moment.until && !isQuiet(DEFAULTS, new Date(now)) && inspect({ ...session, time: moment.time, outcome: moment.outcome }, { messages: messages.slice(0, moment.end), wroteAt: later.at }, now)
      if (open?.type === "unseen" && decide(open, await ask(judgePrompt(open)).catch(() => (failures++, null))) !== "fine") tally(now, "questionsPassed")
    }
    if (moment.now < moment.time.idle + LIMITS.failed && !moment.running) continue
    const finding = inspect({ ...session, time: moment.time, outcome: moment.outcome }, { messages: messages.slice(0, moment.end), background: moment.background }, moment.now)
    if (!finding || finding.type === "unseen" || seen.has(finding.key)) continue
    seen.add(finding.key)
    if (isQuiet(DEFAULTS, new Date(moment.now))) { tally(moment.now, "quietHours"); continue }
    if (finding.certain) { tally(moment.now, "certain"); continue }
    tally(moment.now, "asked")
    const answer = await ask(judgePrompt(finding)).catch(() => (failures++, null))
    const verdict = decide(finding, answer)
    tally(moment.now, verdict === "later" ? "fine" : verdict)
  }
}
console.log(JSON.stringify({ sessions: sessions.length, unreadable, failures, byDay: Object.fromEntries(Object.entries(byDay).sort()) }, null, 1))
