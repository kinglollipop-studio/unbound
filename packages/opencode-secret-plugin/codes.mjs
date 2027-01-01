// Finds a one-time code in the owner's texts and mail, for the site that asked for it. Nothing here is shown or kept.
import { spawn } from "node:child_process"
import { createInterface } from "node:readline"
import { setTimeout as sleep } from "node:timers/promises"

const chats = 10
const mails = 10

const squash = (text) => text.toLowerCase().replace(/[^\p{L}\p{N}]/gu, "")
const isAt = (host, site) => host === site || host.endsWith(`.${site}`)

/** The part of a host that a company's messages would use: "godaddy" for sso.godaddy.com, "bank" for www.bank.co.uk. */
const nameOf = (host) => {
  if (/^[\d.]+$|:/.test(host)) return ""
  const labels = host.split(".")
  const last = labels.at(-1).length === 2 && /^(?:co|com|org|net|gov|ac|edu)$/.test(labels.at(-2) ?? "") ? 3 : 2
  return squash(labels.at(-last) ?? labels[0])
}

/**
 * The names a site goes by. `origins` are the form's and that of the page around it. What the conversation calls the
 * service counts only if it is close to the address, as Microsoft is to microsoftonline.com.
 */
export function siteOf(origins, service = "") {
  const pages = origins.map((origin) => new URL(origin))
  // A code never goes over a connection that others can read.
  if (pages.some(({ protocol, hostname }) => protocol !== "https:" && !["localhost", "127.0.0.1"].includes(hostname))) return { hosts: [], names: [] }
  const hosts = pages.map(({ hostname }) => hostname)
  const names = hosts.map(nameOf).filter(Boolean)
  const called = squash(service)
  if (called.length >= 4 && names.some((name) => name.length >= 4 && (name.includes(called) || called.includes(name)))) names.push(called)
  return { hosts, names: [...new Set(names)] }
}

const mentions = (text, { names }) => {
  const words = text.toLowerCase().split(/[^\p{L}\p{N}]+/u)
  return names.some((name) => (name.length < 4 ? words.includes(name) : squash(text).includes(name)))
}

// A text such as "Your verification code is 123456" names nobody.
const plain = new Set(`a account an and anyone app authentication be before by call code codes confirm confirmation do don enter
  expire expires for from get give hi hello hour hours if in is it login log minute minutes never no not on one only otp
  our passcode password pin please request requested secure security share sign t text the this time to use valid
  verification verify we will with within you your`.split(/\s+/))
const isPlain = (text) => (text.toLowerCase().match(/\p{L}+/gu) ?? []).every((word) => plain.has(word))

const word = "(?:codes?|passcode|pin|otp|password|token)"
const digits = "\\d{3}[ -]\\d{3}|\\d{4,8}"
const mixed = "(?=[A-Z-]*\\d)[A-Z\\d]{4,10}|[A-Z\\d]{3,4}-[A-Z\\d]{3,4}"
// Not part of a phone number, a price, a date, a time or a longer word.
const before = "(?<![\\w$€£+#/.,=&%-]|\\d )"
const after = "(?![\\w/:%]|-\\w| \\d|[.,]\\d)"
const surest = [
  // The prefix of a code such as G-123456 isn't part of what is typed.
  new RegExp(`\\b${word}\\b(?: is|:| is:)?\\s*(?:[A-Z]{1,3}-(?=\\d{4}))?${before.replace("-]", "]")}(${digits}|${mixed})${after}`, "gi"),
  new RegExp(`${before}(?:[A-Z]{1,3}-(?=\\d{4}))?(${digits}|${mixed}) is (?:your|the)\\b`, "gi"),
  new RegExp(`^[ \\t]*(${digits}|${mixed})[ \\t]*$`, "gim"),
]
const any = new RegExp(`${before}(?:[A-Z]{1,3}-(?=\\d{4}))?(${digits})${after}`, "g")

/** The one code in a message, or undefined if there is none or it isn't clear which part it is. */
export function codeIn(text) {
  if (!/\b(?:codes?|passcode|pin|otp|one[- ]time|verification|verify)\b/i.test(text)) return undefined
  const clean = text.replace(/https?:\S+/gi, " ")
  const found = (patterns) => new Set(patterns.flatMap((pattern) => [...clean.matchAll(pattern)].map(([, code]) => code))
    // Letters in a code are capitals. Digits alone are typed without the gap that makes them easier to read.
    .filter((code) => code === code.toUpperCase()).map((code) => (/[A-Z]/.test(code) ? code : code.replace(/\D/g, ""))))
  const sure = found(surest)
  const codes = sure.size ? sure : found([any])
  return codes.size === 1 ? [...codes][0] : undefined
}

/** The code in a message that is about this site. */
export function codeFor({ text, sender, isNew }, site) {
  if (site.hosts.length === 0) return undefined
  // Some messages say which site they are for, on a last line such as "@example.com #123456".
  const bound = /^@([a-z0-9.-]+)(?: @[a-z0-9.-]+)? #([a-z0-9-]{4,12})(?:\s|$)/im.exec(text.trim().split("\n").at(-1))
  if (bound) return site.hosts.some((host) => isAt(host, bound[1].toLowerCase())) ? bound[2] : undefined
  if (!mentions(`${sender ?? ""}\n${text}`, site) && !(isNew && sender === undefined && isPlain(text))) return undefined
  return codeIn(text)
}

/** `command` starts the reading half of Unbound's iMessage server, the same way OpenCode does. */
export const texts = ({ command }) => () => {
  const child = spawn(command[0], command.slice(1), { stdio: ["pipe", "pipe", "ignore"] })
  const waiting = new Map()
  let ended = false
  const end = () => {
    ended = true
    for (const { reject } of waiting.values()) reject(new Error("Messages can't be read."))
    waiting.clear()
  }
  child.on("error", end).on("close", end)
  child.stdin.on("error", () => {})
  createInterface({ input: child.stdout }).on("line", (line) => {
    try {
      const { id, result } = JSON.parse(line)
      if (result.isError) waiting.get(id)?.reject(new Error("Messages can't be read."))
      else waiting.get(id)?.resolve(JSON.parse(result.content[0].text))
      waiting.delete(id)
    } catch {}
  })
  let last = 0
  const read = (name, input) => new Promise((resolve, reject) => {
    if (ended) return reject(new Error("Messages can't be read."))
    const id = ++last
    waiting.set(id, { resolve, reject })
    child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id, method: "tools/call", params: { name, arguments: input } })}\n`)
  })
  return {
    pause: 3000,
    look: async (since) => {
      const { conversations } = await read("list_conversations", { limit: chats })
      const found = []
      for (const { id } of conversations.filter((chat) => !chat.is_group && Date.parse(chat.last_message_at) > since)) {
        const { messages } = await read("get_conversation", { chat_id: id, limit: 5 })
        found.push(...messages.filter(({ is_from_me, text }) => !is_from_me && text).map(({ created_at, text }) => ({ at: Date.parse(created_at), text })))
      }
      return found
    },
    close: () => child.kill(),
  }
}

const toText = (body) => body
  .replace(/<(style|script|head)\b[\s\S]*?<\/\1>/gi, " ").replace(/<[^>]+>/g, "\n")
  .replace(/&nbsp;|&#160;|\u00a0/g, " ").replace(/&#8203;|&zwnj;|[\u200b-\u200d\u034f\u00ad]/g, "")

/** The start of a mail without its last word or number, which may be only half there. */
const uncut = (text) => String(text ?? "").replace(/[\d\s-]*\S*$/, "")

/** Gmail through Composio. `execute` runs OpenCode's own Composio tool, so OpenCode keeps the sign-in and its rules apply. */
export const mail = (execute) => () => {
  const stop = new AbortController()
  const run = async (tools) => {
    const signal = AbortSignal.any([stop.signal, AbortSignal.timeout(20_000)])
    const { output } = await execute({ tools, sync_response_to_workbench: false }, signal)
    const answer = typeof output === "string" ? JSON.parse(output) : output
    return (answer?.data?.results ?? []).map(({ response }) => {
      if (response?.successful === false) return undefined
      // Composio gives a large answer shortened, under another name.
      return response?.data ?? (response?.data_preview && { ...response.data_preview, shortened: true })
    })
  }
  const read = new Map()
  const missed = new Map()
  return {
    pause: 5000,
    look: async (since, site) => {
      const query = `in:anywhere -in:sent -in:drafts after:${Math.floor(since / 1000)}`
      const [list] = await run([{ tool_slug: "GMAIL_FETCH_EMAILS", arguments: { query, max_results: mails, verbose: false, include_payload: false } }])
      if (!list) throw new Error("Mail can't be read.")
      const found = (list.messages ?? []).map((item) => ({
        id: item.messageId, at: Date.parse(item.messageTimestamp), sender: String(item.sender ?? ""),
        text: toText(`${item.subject ?? ""}\n${uncut(item.preview?.body)}`),
      }))
      // The list has only the start of each mail. Open the ones about this site whose code comes later.
      const open = found.filter((item) => item.at > since && !read.has(item.id) && mentions(`${item.sender}\n${item.text}`, site) && !codeFor(item, site))
      if (open.length) {
        // Asked for by its second, because fetching a mail by its id gives a large one shortened.
        // Gmail sometimes finds nothing at first, so a later look asks for more time around it, three times in all.
        const around = (id) => (missed.has(id) ? 30 : 2)
        const full = await run(open.map(({ id, at }) => ({ tool_slug: "GMAIL_FETCH_EMAILS", arguments: {
          query: `in:anywhere after:${Math.floor(at / 1000) - around(id)} before:${Math.floor(at / 1000) + around(id)}`, max_results: missed.has(id) ? mails : 3, verbose: true, include_payload: false,
        } })))
        open.forEach(({ id }, index) => {
          if (!full[index]) return
          const item = full[index].messages?.find(({ messageId }) => messageId === id)
          const tries = missed.get(id) ?? 1
          if (!item && tries < 3) return missed.set(id, tries + 1)
          const messageText = item?.messageText ?? ""
          read.set(id, toText(full[index].shortened ? uncut(messageText) : messageText))
        })
      }
      return found.map((item) => ({ ...item, text: read.has(item.id) ? `${item.text}\n${read.get(item.id)}` : item.text }))
    },
    close: () => stop.abort(),
  }
}

/** Looks in all `sources` from `since` on. `used` remembers, for each site, when the last message was sent whose code was used. */
export function searchCodes(sources, site, { since, started = Date.now(), used }) {
  const open = sources.map((source) => source())
  const key = site.hosts[0]
  const watch = async ({ look, pause }, stop) => {
    let failed = 0
    while (!stop.aborted) {
      const from = Math.max(since, used.get(key) ?? 0)
      try {
        const messages = await look(from, site)
        failed = 0
        const found = messages.filter(({ at }) => at > from).sort((a, b) => b.at - a.at)
          .map((message) => ({ at: message.at, code: codeFor({ ...message, isNew: message.at > started - 60_000 }, site) })).find(({ code }) => code)
        if (found) return found
      } catch (error) {
        if (++failed === 2) throw error
      }
      await sleep(pause, undefined, { signal: stop })
    }
    throw new Error("Stopped")
  }
  return {
    /** The first code found, or undefined when `signal` ends the search or nothing can be read. */
    next: (signal) => {
      if (site.hosts.length === 0 || signal.aborted) return Promise.resolve(undefined)
      const stopped = new Promise((resolve) => signal.addEventListener("abort", () => resolve(undefined), { once: true }))
      const done = new AbortController()
      return Promise.race([Promise.any(open.map((source) => watch(source, AbortSignal.any([signal, done.signal])))).catch(() => undefined), stopped])
        .finally(() => done.abort())
    },
    close: () => open.forEach((source) => source.close()),
  }
}
