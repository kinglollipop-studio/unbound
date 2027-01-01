// Mail and calendar for the brief and check-ins, read by the schedule itself. A model that has to find its own way
// through mail can stop early without noticing. Code reads every page, so the model only judges.

const DAY = 24 * 60 * 60_000
const MOST = 30_000 // bytes. OpenCode refuses a schedule's answer above 32 KB.
const QUIET = ["CATEGORY_PROMOTIONS", "CATEGORY_SOCIAL", "CATEGORY_FORUMS", "CATEGORY_UPDATES"] // least urgent first

/**
 * The schedule runs this. Each page is its own call, because Composio cuts a large answer to a preview, and one failed
 * action fails the whole call. Without Composio, OpenCode refuses the code and `plainCode` takes its place.
 */
const readPage = `      const response = answer?.successful === false ? null : answer?.data?.results?.[0]?.response
      if (!response || response.successful === false || !response.data || typeof response.data !== "object") break
      const page = response.data`

// The brief also reads the texts that came in while the texts schedule was silent. Without Messages, OpenCode refuses this
// code and the one above stays. A brief that has no texts to read is told so by `plan.texts`.
const readTexts = (gate, kind) => `if (plan.texts) {
  try {
    const { conversations } = await tools.imessage.list_conversations({ limit: 40 })
    const { read } = await tools.${gate}({ kind: "${kind}", step: "texts", pages: conversations })
    const pages = []
    for (const id of read) pages.push({ id, messages: (await tools.imessage.get_conversation({ chat_id: id, limit: 20 })).messages })
    await tools.${gate}({ kind: "${kind}", step: "read", name: "texts", pages, done: true })
  } catch {}
}
`

const reader = (gate, kind, page, texts = "") => `const plan = await tools.${gate}({ kind: "${kind}", step: "start" })
if (!plan.read) return plan
for (const { name, action, input, most } of plan.read) {
  const pages = []
  let next = "", done = false
  try {
    while (!done && pages.length < most) {
      const answer = await tools.composio.COMPOSIO_MULTI_EXECUTE_TOOL({ tools: [{ tool_slug: action, arguments: next ? { ...input, page_token: next } : input }], sync_response_to_workbench: false })
${page}
      next = page.nextPageToken
      done = !next
      pages.push(page)
    }
  } catch {}
  await tools.${gate}({ kind: "${kind}", step: "read", name, pages, done })
}
${texts}return await tools.${gate}({ kind: "${kind}", step: "finish" })`

export const readingCode = (gate, kind) => reader(gate, kind, readPage)
export const textReadingCode = (gate, kind) => reader(gate, kind, readPage, readTexts(gate, kind))
// Native schedules keep the code they were created with, even after a plugin update.
export const legacyReadingCode = (gate, kind) => reader(gate, kind, "      const page = answer.data.results[0].response.data")

export const plainCode = (gate, kind) => `return await tools.${gate}({ kind: "${kind}" })`

const parts = (date, timeZone) => Object.fromEntries(new Intl.DateTimeFormat("en-US", {
  timeZone, year: "numeric", month: "2-digit", day: "2-digit", timeZoneName: "longOffset",
}).formatToParts(date).map(({ type, value }) => [type, value]))

/** Midnight at the owner's place, `days` from today. */
function midnight(now, timeZone, days) {
  const today = parts(new Date(now), timeZone)
  const noon = new Date(Date.UTC(Number(today.year), Number(today.month) - 1, Number(today.day) + days, 12))
  const day = parts(noon, timeZone)
  return `${noon.toISOString().slice(0, 10)}T00:00:00${day.timeZoneName.slice(3) || "+00:00"}`
}

/** What the schedule reads: two days of mail for the brief, one for a check-in, and the calendar until the day after tomorrow. */
export function readingPlan(kind, now, timeZone) {
  const after = Math.floor((now - (kind === "brief" ? 2 : 1) * DAY) / 1000)
  const mail = (query) => ({ query, max_results: 25, verbose: false, include_payload: false })
  return [
    { name: "inbox", action: "GMAIL_FETCH_EMAILS", input: mail(`in:inbox after:${after}`), most: 5 },
    { name: "sent", action: "GMAIL_FETCH_EMAILS", input: mail(`in:sent after:${after}`), most: 2 },
    { name: "calendar", action: "GOOGLECALENDAR_EVENTS_LIST_ALL_CALENDARS", most: 1,
      input: { time_min: midnight(now, timeZone, 0), time_max: midnight(now, timeZone, 3), single_events: true, response_detail: "minimal" } },
  ]
}

const short = (value, size) => { const text = String(value ?? "").replace(/\s+/g, " ").trim(); return text.length > size ? `${text.slice(0, size)}…` : text }
const rows = (value) => Array.isArray(value) ? value : []

/** Sign-in codes expire within minutes and don't belong in a brief, or with a cloud model. */
export function isCode(mail) {
  const text = `${mail.subject} ${mail.preview?.body}`.replace(/&#39;|’/g, "'")
  const secret = /\bexpires?\b.{0,30}\b(minutes?|hours?)\b|\bvalid for\b.{0,20}\b(minutes?|hours?)\b|\b(don't|do not|never) share\b/i.test(text)
  if (/\b(confirmation|access) code\b/i.test(text) && secret) return true // also words for bookings and doors, so those need more
  return /\b(verification|security|sign(ing)?[- ]?in|log(ging)?[- ]?in|one[- ]time|authentication) (pass)?code\b|\bpasscode\b|\bOTP\b/i.test(text) &&
    (secret || /\b(code|passcode|OTP)( is|:) ?[A-Z\d-]*\d|\b\d{3}[- ]?\d{1,5} is your\b|\benter \d{4,8}\b/i.test(text))
}

/** Null for a missing or odd time, because formatting one would stop the whole brief. */
const toDate = (at) => {
  const date = new Date(at ?? NaN)
  return Number.isNaN(date.getTime()) ? null : date
}

/** The newest mail of each conversation, without the ones the owner answered since. */
export function openMail(inbox, sent, since) {
  const answered = new Map()
  for (const mail of sent) {
    const at = toDate(mail?.messageTimestamp)?.getTime()
    if (at !== undefined) answered.set(mail.threadId, Math.max(answered.get(mail.threadId) ?? -Infinity, at))
  }
  const newest = new Map()
  for (const mail of inbox) {
    const at = toDate(mail?.messageTimestamp)?.getTime()
    if (at !== undefined && !isCode(mail) && at > (newest.get(mail.threadId)?.at ?? -Infinity)) newest.set(mail.threadId, { mail, at })
  }
  return [...newest.values()].filter(({ mail, at }) => !(answered.get(mail.threadId) > at)).map(({ mail, at }) => {
    const labels = rows(mail.labelIds)
    const kind = QUIET.findIndex((label) => labels.includes(label))
    return { mail, at, rank: labels.some((label) => ["IMPORTANT", "STARRED"].includes(label)) ? QUIET.length : kind < 0 ? QUIET.length : kind,
      flags: [at > since && "new", labels.includes("UNREAD") && "unread", labels.includes("STARRED") && "starred", kind >= 0 && QUIET[kind].slice(9).toLowerCase()].filter(Boolean) }
  }).sort((left, right) => right.rank - left.rank || right.at - left.at)
}

/** One entry for an event that several calendars show. */
export function openEvents(events, clock) {
  const seen = new Set()
  return events.filter((event) => {
    if (!toDate(event?.start)) return false
    const key = `${event.title}|${event.start}|${event.end}`
    return !seen.has(key) && seen.add(key)
  }).sort((left, right) => toDate(left.start) - toDate(right.start)).map((event) => {
    const end = toDate(event.end)
    const when = event.is_all_day
      ? `${event.start}, all day${end && end - toDate(event.start) > DAY ? `, until before ${event.end}` : ""}`
      : end ? `${clock(event.start)} to ${clock(event.end)}` : clock(event.start)
    return `${when}: ${short(event.title, 120)} (${short(event.calendar, 40)})`
  })
}

/**
 * The <apps> part of the request. `read` holds what the schedule saw; `room` is what the rest of the request leaves.
 * When it doesn't fit, the least urgent mail goes first, and the model is told.
 */
export function describeApps(read, { since, timeZone, texts = null, room = MOST }) {
  const clockFormat = new Intl.DateTimeFormat("en-US", { timeZone, weekday: "short", month: "short", day: "numeric", hour: "numeric", minute: "2-digit" })
  const clock = (at) => clockFormat.format(new Date(at))
  // No clock times for mail: in a long list, a small model repeats the time of a neighbouring line.
  const day = new Intl.DateTimeFormat("en-US", { timeZone, weekday: "long" }), hour = new Intl.DateTimeFormat("en-US", { timeZone, hour: "numeric", hourCycle: "h23" })
  const partOfDay = (at) => {
    const date = toDate(at)
    if (!date) return ""
    const h = Number(hour.format(date)), name = day.format(date)
    return h < 5 ? `early ${name}` : `${name} ${h < 12 ? "morning" : h < 17 ? "afternoon" : "evening"}`
  }
  const pages = (name) => rows(read[name]?.pages)
  const mails = (name) => pages(name).flatMap((page) => rows(page?.messages))
  const mailLines = [], notes = []
  const calendar = pages("calendar")[0]
  const events = Array.isArray(calendar?.summary_view) ? openEvents(calendar.summary_view, clock) : null
  const calendarPartial = Boolean(events && calendar.bounded_outcome?.complete === false)
  if (!events) notes.push("The calendar could not be read. Try it yourself.")
  const list = []
  if (pages("inbox").length) {
    const inbox = openMail(mails("inbox"), mails("sent"), since)
    mailLines.push("", "Mail in the inbox, newest of each conversation, without the ones already answered:")
    if (!inbox.length) mailLines.push("None.")
    for (const { mail, at, flags, rank } of inbox) list.push(`[${[partOfDay(at), ...flags].filter(Boolean).join(", ")}] ${short(mail.sender, 80)}: ${short(mail.subject, 120)} | ${short(mail.preview?.body, rank === QUIET.length ? 220 : 90)} (id ${mail.messageId})`)
    if (!read.inbox.done) notes.push("Older mail was left out.")
    if (!read.sent?.done) notes.push("The owner may have answered some of these already: not all sent mail could be read.")
  } else notes.push("Mail could not be read. Try it yourself.")
  const mine = mails("sent").filter((mail) => mail && typeof mail === "object").slice(0, 10).map((mail) => {
    const when = partOfDay(mail.messageTimestamp)
    return `${when ? `[${when}] ` : ""}to ${short(mail.to, 80)}: ${short(mail.subject, 100)} | ${short(mail.preview?.body, 160)}`
  })
  // Null when nobody read them, so that the owner isn't told there were none.
  const textLines = texts ? ["", "New texts from people, without an answer yet:", ...(texts.length ? [] : ["None."]), ...texts.map(({ name, at, text }) => `[${partOfDay(at)}] ${short(name, 60)}: ${short(text, 300)}`)] : []
  const text = (size, sent, shownEvents) => {
    const all = [
      ...(events ? ["Calendar, today to the day after tomorrow:", ...(events.length ? events.slice(0, shownEvents) : ["Nothing."])] : []),
      ...textLines, ...mailLines, ...list.slice(0, size), ...(sent.length ? ["", "Sent by the owner:", ...sent] : []),
      ...(size < list.length ? [`${list.length - size} more, less urgent, are not shown.`] : []),
      ...(calendarPartial || (events && shownEvents < events.length) ? ["Some calendar entries are missing here."] : []),
      ...notes,
    ]
    return all.join("\n").replace(/<\/?\s*(apps|context)\s*>/gi, "")
  }
  // Counted as JSON, which is how the schedule hands it over.
  const fits = (value) => Buffer.byteLength(JSON.stringify(value)) <= room
  let size = list.length, sent = mine, shownEvents = events ? Math.min(events.length, 60) : 0
  if (!fits(text(size, sent, shownEvents))) sent = []
  while (size > 0 && !fits(text(size, sent, shownEvents))) size -= 1
  while (shownEvents > 0 && !fits(text(size, sent, shownEvents))) shownEvents -= 1
  return text(size, sent, shownEvents)
}

export const roomAfter = (value) => MOST - Buffer.byteLength(JSON.stringify(value))
