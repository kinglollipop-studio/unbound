// Finds a one-time code in the owner's texts and mail, for the site that asked for it. Nothing here is shown or kept.
import { spawn } from "node:child_process"
import { createInterface } from "node:readline"
import { setTimeout as sleep } from "node:timers/promises"
import { getDomain } from "tldts"

export const codeLife = 10 * 60_000
const chats = 10
const mails = 10

const isAt = (host, domain) => host === domain || host.endsWith(`.${domain}`)
// Known brands and aliases are evidence only at their own domains.
const vendors = {
  "apple.com": ["Apple"],
  "godaddy.com": ["GoDaddy", "Go Daddy"],
  "google.com": ["Google"],
  "microsoft.com": ["Microsoft"],
  "microsoftonline.com": ["Microsoft"],
  "twilio.com": ["Twilio"],
  "x.com": ["X"],
}
const squash = (text) => text.toLowerCase().replace(/[^\p{L}\p{N}]/gu, "")
const knownNames = Object.values(vendors).flat().map(squash).filter((name) => name.length >= 4)
const registeredDomain = (host) => getDomain(host, { allowPrivateDomains: true })

const domainsOf = (host) => {
  if (/^[\d.]+$|:/.test(host)) return [host]
  const labels = host.split(".")
  const country = labels.at(-1).length === 2 && /^(?:co|com|org|net|gov|ac|edu)$/.test(labels.at(-2) ?? "")
  // A parent domain can identify its own subdomain, but a suffix such as com or co.uk can't.
  return labels.slice(0, Math.max(1, labels.length - (country ? 2 : 1))).map((_, index) => labels.slice(index).join("."))
}

const nameOf = (domain, service) => {
  if (!domain.includes(".") || /^[\d.]+$|:/.test(domain)) return []
  const [name] = domain.split(".")
  const words = squash(name ?? "")
  if (words.length < 2 || plainWords(name) || knownNames.some((known) => words.startsWith(known))) return []
  // Infer the spelling from the domain, not a possibly longer caller label.
  return [escape(name), [...words].map(escape).join("[\\p{Zs}\\p{Pd}.,'’&]*"),
    ...(squash(service) === words ? [escape(service)] : [])]
}

const httpsPage = (origin) => {
  if (typeof origin !== "string" || !/^https:\/\//i.test(origin)) return undefined
  try {
    const url = new URL(origin)
    if (url.username || url.password || url.pathname !== "/" || url.search || url.hash) return undefined
    return url
  } catch {
    return undefined
  }
}

const dnsLabel = "[a-z0-9](?:[a-z0-9-]*[a-z0-9])?"
const dnsName = `${dnsLabel}(?:\\.${dnsLabel})*`
const boundCode = new RegExp(`^@(${dnsName})(?: @(${dnsName}))? #([a-z0-9-]{4,12})(?: [@%](${dnsName}))?$`, "i")
const mailbox = new RegExp(`^[^\\s@<>,;:()]+@(${dnsName})$`, "i")
const escape = (text) => text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
const afterService = "(?= +is\\b|[!?;]|\\.(?:$|\\s)|[ \\t]*$)"
const withoutLinks = (text) => text.replace(/(?:https?:\/\/|www\.)\S+/gi, " ")

// A hosted verifier can name the protected app, not its own domain, in the mail. Only use an
// audience from a recognized verifier route in the checked form, never a caller label or redirect query.
const hostedMail = [{
  host: /^[a-z0-9-]+\.cloudflareaccess\.com$/,
  path: new RegExp(`^/cdn-cgi/access/verify-code/(${dnsLabel}(?:\\.${dnsLabel})+)$`, "i"),
  sender: "cloudflare.com",
}]
const mailFlowOf = (page, pathname) => {
  if (page.port || typeof pathname !== "string") return
  for (const flow of hostedMail) {
    const audience = flow.host.test(page.hostname) && flow.path.exec(pathname)?.[1]
    if (audience) return { origin: page.origin, sender: flow.sender, audience: audience.toLowerCase(), pathname }
  }
}

/** The browser-identified form origin is authoritative, even when it matches the top origin. */
export function siteOf(origin, service = "", topOrigin, pathname) {
  const page = httpsPage(origin)
  const sameOrigin = origin === topOrigin
  if (!page || (page.port && !sameOrigin)) return { hosts: [] }
  const { hostname: host } = page
  const top = httpsPage(topOrigin)
  const vendor = Object.keys(vendors).find((domain) => isAt(host, domain))
  const domains = domainsOf(host)
  const registered = registeredDomain(host)
  const brands = vendor ? vendors[vendor].map(escape) : nameOf(registered ?? domains.at(-1), service)
  const names = [...domains.map(escape), ...brands].join("|")
  // Names can sit anywhere in the message, but not inside another word, a different domain or a link.
  const name = new RegExp(`(?<![\\p{L}\\p{N}._@/-])(?:${names})(?=$|[^\\p{L}\\p{N}._@/-]|\\.(?:\\s|$))`, "iu")
  // A message that names a hostname doesn't establish a custom port. The time-bound, same-origin
  // exception instead uses the browser's already checked document, including its actual port.
  const topHost = top && !top.port ? top.hostname : undefined
  return { hosts: [host], domains, registered, topHost, topDomains: topHost ? domainsOf(topHost) : [], sameOrigin,
    named: !page.port, vendor, name, mailFlow: mailFlowOf(page, pathname) }
}

const senderParts = (sender) => {
  const from = typeof sender === "string" ? sender.trim() : ""
  const [, display, address] = /^([^<>\r\n]*)<([^<>]+)>$/.exec(from) ?? []
  const domain = mailbox.exec(address ?? from)?.[1].toLowerCase()
  return { domain, display: domain ? display?.trim() : undefined }
}
const matchesSender = (sender, { hosts: [host], registered, vendor }) => {
  if (!host) return false
  const { domain } = senderParts(sender)
  return Boolean(domain && (domain === host ||
    (registered && registered === registeredDomain(domain)) ||
    (vendor && Object.keys(vendors).some((site) => vendors[site][0] === vendors[vendor][0] && isAt(domain, site)))))
}
const mentions = (text, site) => site.name?.test(withoutLinks(text))
const matchesSite = ({ text, sender, fromMail }, site) => matchesSender(sender, site) || mentions(text, site) ||
  (fromMail && mentions(senderParts(sender).display ?? "", site))

const mailAudience = ({ text, sender, fromMail }, { mailFlow }) => {
  if (!fromMail || !mailFlow) return
  const { domain } = senderParts(sender)
  if (!domain || !isAt(domain, mailFlow.sender)) return
  // A link in ordinary mail is not site evidence. This comparison is only for the issuer's own
  // mail on its recognized verifier route, and distinguishes tenants serving the same protected app.
  for (const [link] of text.matchAll(/https:\/\/[^\s"'<>]+/gi)) {
    try {
      const url = new URL(link)
      if (url.origin === mailFlow.origin && !url.username && !url.password) return mailFlow.audience
    } catch {}
  }
}

// Generic phone messages don't identify a recipient site. Any other words could name another service.
const plain = new Set(`a access account an and anyone app authentication be before by call code codes confirm confirmation continue
  did didn disregard do don enter expire expires for from get give hello here hi hour hours if ignore in is it login log
  message minute minutes mistake never no not notice on one only or otp other our passcode password pin please request requested
  reset s secure security sent share sign signing support t text the this time to use used valid verification verify verifying
  was we will with within you your`.split(/\s+/))
const plainWords = (text) => (text.toLowerCase().match(/\p{L}+/gu) ?? []).every((word) => plain.has(word))
const unnamedText = (text, codes, sender) => {
  if (sender && !/^[+\d\s()-]+$/.test(sender)) return false
  // Remove the candidate values before examining surrounding words, including codes containing letters.
  return plainWords(codes.reduce((message, code) => message.replaceAll(code, ""), text))
}
const explicitDomain = new RegExp(`\\b(?:code|passcode|pin|otp) for (?:https?://)?(${dnsLabel}(?:\\.${dnsLabel})+)(?=$|[^\\w.-]|\\.(?:$|\\s))`, "giu")
const namedSubject = new RegExp(`\\b(?:code|passcode|pin|otp) for ([\\p{L}][\\p{L}\\p{N}. -]{0,70}?)${afterService}`, "gimu")
const namesAnother = (text, site, audience) => {
  const labels = text.matchAll(/(?:^|\n)[ \t]*(?:[\w-]+ is )?your ([^\r\n:]+?) (?:codes?|passcode|pin|otp)\b/gimu)
  const prefix = text.matchAll(/^[ \t]*([\p{L}][\p{L}\p{N}. -]{0,70}):[ \t]+(?=[^\r\n]*\b(?:codes?|passcode|pin|otp)\b)/gimu)
  const subject = text.matchAll(namedSubject)
  return [...text.matchAll(explicitDomain)].some(([, domain]) => {
    const host = domain.toLowerCase()
    return host !== audience && !site.domains.includes(host)
  }) || [...labels, ...prefix, ...subject].some(([, label]) =>
    label.toLowerCase() !== audience && !plainWords(label) && !mentions(label, site))
}

const word = "(?:codes?|passcode|pin|otp|password|token)"
const digits = "\\d{3}[ -]\\d{3}|\\d{4,8}"
const mixed = "(?=[A-Z-]*\\d)[A-Z\\d]{4,10}|[A-Z\\d]{3,4}-[A-Z\\d]{3,4}"
// Not part of a phone number, a price, a date, a time or a longer word.
const before = "(?<![\\w$€£+#/.,=&%-]|\\d )"
const after = "(?![\\w/:%]|-\\w| \\d|[.,]\\d)"
const signInInstruction = new RegExp(`\\b(?:use|enter|type) (?:${digits}|${mixed}) to (?:sign[- ]in|log[- ]in)\\b`, "i")
const surest = [
  // The prefix of a code such as G-123456 isn't part of what is typed.
  new RegExp(`\\b${word}\\b(?: is|:| is:)?\\s*(?:[A-Z]{1,3}-(?=\\d{4}))?${before.replace("-]", "]")}(${digits}|${mixed})${after}`, "gi"),
  new RegExp(`${before}(?:[A-Z]{1,3}-(?=\\d{4}))?(${digits}|${mixed}) is (?:your|the)\\b`, "gi"),
  new RegExp(`\\b(?:use|enter|type) (${digits}|${mixed}) to (?:verify|confirm|continue|sign[- ]in|log[- ]in|reset|authenticate)\\b`, "gi"),
  new RegExp(`^[ \\t]*(${digits}|${mixed})[ \\t]*$`, "gim"),
]
const any = new RegExp(`${before}(?:[A-Z]{1,3}-(?=\\d{4}))?(${digits})${after}`, "g")

const valuesIn = (text) => {
  const clean = text.replace(/https?:\S+/gi, " ")
  if (!/\b(?:codes?|passcode|pin|otp|one[- ]time|verification|verify)\b/i.test(clean) && !signInInstruction.test(clean)) return []
  const found = (patterns) => new Set(patterns.flatMap((pattern) => [...clean.matchAll(pattern)].map(([, code]) => code))
    // Letters in a code are capitals. Digits alone are typed without the gap that makes them easier to read.
    .filter((code) => code === code.toUpperCase()).map((code) => (/[A-Z]/.test(code) ? code : code.replace(/\D/g, ""))))
  const sure = found(surest)
  return [...(sure.size ? sure : found([any]))]
}
const single = (codes) => codes.length === 1 ? codes[0] : undefined

/** The one code in a message, or undefined if there is none or it isn't clear which part it is. */
export const codeIn = (text) => single(valuesIn(text))

const valuesFor = (message, site) => {
  const { text, sender, fromMail, isNew } = message
  const [host] = site.hosts
  if (!host) return []
  const footer = text.trimEnd().split("\n").at(-1).trim()
  if (footer.startsWith("@")) {
    // A footer takes precedence over weaker evidence; malformed or mismatched bindings must not fall back to it.
    if (!site.named) return []
    const [, first, beforeCode, code, afterCode] = boundCode.exec(footer) ?? []
    const outer = first?.toLowerCase()
    const embedded = (beforeCode ?? afterCode)?.toLowerCase()
    if (embedded) {
      const appleInICloud = host === "idmsa.apple.com" && ["icloud.com", "www.icloud.com"].includes(site.topHost) &&
        outer === "apple.com" && embedded === "apple.com"
      return !fromMail && !(beforeCode && afterCode) &&
        site.domains.includes(embedded) && (site.topDomains.includes(outer) || appleInICloud) ? [code] : []
    }
    return site.domains.includes(outer) ? [code] : []
  }
  const codes = valuesIn(text)
  if (!codes.length || namesAnother(text, site, mailAudience(message, site))) return []
  if (site.named && matchesSite(message, site)) return codes
  return !fromMail && site.sameOrigin && isNew && unnamedText(text, codes, sender) ? codes : []
}

/** The code in a single message about this site, if only one can be found. */
export const codeFor = (message, site) => single(valuesFor(message, site))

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
        found.push(...messages.filter(({ is_from_me, text }) => !is_from_me && text).map(({ created_at, text, sender }) => ({ at: Date.parse(created_at), text, sender })))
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
const uncut = (body) => {
  const text = String(body ?? "")
  return /[.!?;]\s*$/.test(text) && !/\.\.\.\s*$/.test(text) ? text : text.replace(/[\d\s-]*\S*$/, "")
}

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
      if (!site.named) return []
      const query = `in:anywhere -in:sent -in:drafts after:${Math.floor(since / 1000)}`
      const [list] = await run([{ tool_slug: "GMAIL_FETCH_EMAILS", arguments: { query, max_results: mails, verbose: false, include_payload: false } }])
      if (!list) throw new Error("Mail can't be read.")
      const found = (list.messages ?? []).map((item) => ({
        id: item.messageId, at: Date.parse(item.messageTimestamp), sender: String(item.sender ?? ""), fromMail: true,
        text: toText(`${item.subject ?? ""}\n${uncut(item.preview?.body)}`),
      }))
      // A preview can contain a code and omit the last line that says which site it is for.
      const open = found.filter((item) => item.at > since && !read.has(item.id) && (matchesSite(item, site) || codeFor(item, site)))
      if (open.length) {
        // Asked for by its second, because fetching a mail by its id gives a large one shortened.
        // Gmail sometimes finds nothing at first, so a later look asks for more time around it, three times in all.
        const around = (id) => (missed.has(id) ? 30 : 2)
        const full = await run(open.map(({ id, at }) => ({ tool_slug: "GMAIL_FETCH_EMAILS", arguments: {
          query: `in:anywhere after:${Math.floor(at / 1000) - around(id)} before:${Math.floor(at / 1000) + around(id)}`, max_results: missed.has(id) ? mails : 3, verbose: true, include_payload: false,
        } }))).catch(() => [])
        open.forEach(({ id }, index) => {
          if (!full[index]) return
          const item = !full[index].shortened && full[index].messages?.find(({ messageId, messageText }) => messageId === id && messageText)
          const tries = missed.get(id) ?? 1
          if (!item && tries < 3) return missed.set(id, tries + 1)
          read.set(id, item ? toText(`${item.subject ?? ""}\n${item.messageText}`) : null)
        })
      }
      // If the full body isn't available, a clear, complete code in the preview still counts when
      // the sender's own address matches. Don't use a preview on a name or display label alone.
      return found.map((item) => ({ ...item, text: read.get(item.id) ?? (matchesSender(item.sender, site) ? item.text : "") }))
    },
    close: () => stop.abort(),
  }
}

/** Compares recent snapshots; `used` is the newest used timestamp for the site, and `isUsed` also rejects redeliveries. */
export function searchCodes(sources, site, { since, started = Date.now(), used, isUsed = () => false }) {
  const open = sources.map((make) => {
    const reader = make()
    return { make, reader, pause: reader.pause, messages: [], nextAt: 0, failed: 0 }
  })
  const key = site.hosts[0]
  const fresh = started - 60_000
  const earliest = () => Math.max(since, Date.now() - codeLife, used.get(key) ?? 0)
  const read = (source, from) => source.pending ??= Promise.resolve().then(async () => {
    // A stalled reader must not leave every other snapshot waiting forever.
    const deadline = AbortSignal.timeout(30_000)
    const timedOut = new Promise((resolve) => deadline.addEventListener("abort", () => resolve(undefined), { once: true }))
    try {
      const reader = source.reader ??= source.make()
      const messages = await Promise.race([reader.look(from, site), timedOut])
      if (deadline.aborted) {
        reader.close()
        source.reader = undefined
      }
      if (!messages) throw new Error("The code source did not answer.")
      source.messages = messages
      source.failed = 0
    } catch {
      source.messages = []
      source.failed++
    } finally {
      source.nextAt = Date.now() + Math.min(30_000, source.pause * 2 ** Math.min(source.failed, 5))
      source.pending = undefined
    }
  })
  const watch = async (stop) => {
    const refreshed = new Set()
    while (!stop.aborted) {
      const now = Date.now()
      // Compare the current snapshots before choosing a code. An SMS and a mail should not race
      // each other just because one source's first read was faster.
      await Promise.all(open.filter((source) => source.pending || source.nextAt <= now)
        .map((source) => read(source, earliest())))
      if (stop.aborted) return
      const from = earliest()
      const found = open.flatMap(({ messages }) => messages).filter(({ at }) => at > from).sort((a, b) => b.at - a.at)
        .flatMap((message) => {
          const named = valuesFor({ ...message, isNew: false }, site)
          const codes = named.length || message.at < fresh ? named : valuesFor({ ...message, isNew: true }, site)
          // Keep all competing values from an ambiguous message; a replay must not make it look unambiguous.
          return codes.some((code) => !isUsed(code))
            ? codes.map((code) => ({ at: message.at, code, unnamed: !named.length })) : []
        })
      const recent = found.filter(({ at }) => at >= fresh)
      if (recent.some(({ unnamed }) => unnamed) && new Set(recent.map(({ code }) => code)).size > 1) {
        return { ambiguous: true }
      }
      if (found.length) {
        // A slower source can leave another snapshot due for its next read before we use the code.
        const due = open.filter((source) => source.nextAt <= Date.now() && !refreshed.has(source))
        if (due.length) {
          due.forEach((source) => refreshed.add(source))
          continue
        }
        const { at, code } = found[0]
        // Site-identified messages can be ordered by time, but don't guess between equal timestamps.
        return new Set(found.filter((message) => message.at === at).map(({ code }) => code)).size === 1
          ? { at, code } : { ambiguous: true }
      }
      const nextAt = Math.min(...open.map((source) => source.nextAt))
      if (nextAt === Infinity) return
      await sleep(Math.max(0, nextAt - Date.now()), undefined, { signal: stop })
    }
  }
  return {
    /** A code, an ambiguity the owner has to resolve, or undefined when the search ends without a match. */
    next: (signal) => {
      if (site.hosts.length === 0 || signal.aborted) return Promise.resolve(undefined)
      const done = new AbortController()
      const stopped = new Promise((resolve) => signal.addEventListener("abort", () => resolve(undefined), { once: true, signal: done.signal }))
      return Promise.race([watch(AbortSignal.any([signal, done.signal])).catch(() => undefined), stopped])
        .finally(() => done.abort())
    },
    close: () => open.forEach((source) => source.reader?.close()),
  }
}
