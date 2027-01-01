import { createHmac, randomUUID, timingSafeEqual } from "node:crypto"
import { open } from "node:fs/promises"
import { join } from "node:path"

export const unavailable = "I couldn't confirm an answer. Check the conversation in Unbound."
const hangup = "<Hangup/>"
const xml = (body = "") => new Response(body ? `<Response>${body}</Response>` : "<Response/>",
  { headers: { "content-type": "text/xml; charset=utf-8", "cache-control": "no-store" } })
const escape = (value) => value.replace(/[&<>"']/g, (char) =>
  ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&apos;" })[char])
const sid = (type, value) => typeof value === "string" && value.length === 34 &&
  value.startsWith(type) && /^[0-9a-f]{32}$/i.test(value.slice(2))
function equal(a, b) {
  const x = Buffer.from(a ?? ""), y = Buffer.from(b)
  return x.length === y.length && timingSafeEqual(x, y)
}

const basic = "@£$¥èéùìòÇØøÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà"
const extended = "^{}\\[~]|€"
const segments = new Intl.Segmenter(undefined, { granularity: "grapheme" })

export function smsReply(text) {
  const clean = text.replace(/\s+/gu, " ").trim() || unavailable
  const gsm = Array.from(clean).every(char => basic.includes(char) || extended.includes(char))
  const limit = gsm ? 160 : 70
  const cost = (value) => gsm ? Array.from(value).reduce((n, c) => n + (extended.includes(c) ? 2 : 1), 0) : value.length
  if (cost(clean) <= limit) return clean
  let result = "", size = 0
  for (const { segment } of segments.segment(clean)) {
    size += cost(segment)
    if (size > limit - 3) break
    result += segment
  }
  return result.trimEnd() + "..."
}

async function readForm(request) {
  if (request.headers.get("content-type")?.split(";")[0].trim().toLowerCase() !==
    "application/x-www-form-urlencoded" || !request.body) return
  const decoder = new TextDecoder("utf-8", { fatal: true })
  const reader = request.body.getReader()
  let size = 0, raw = ""
  try {
    while (true) {
      const { value, done } = await reader.read()
      if (done) break
      size += value.byteLength
      if (size > 16_384) { await reader.cancel(); return }
      raw += decoder.decode(value, { stream: true })
    }
    raw += decoder.decode()
  } catch { return }
  const params = new Map()
  for (const [key, value] of new URLSearchParams(raw)) {
    if (params.has(key)) return
    params.set(key, value)
  }
  return params
}

function verified(secret, request, urls, params = new Map()) {
  const signature = request.headers.get("x-twilio-signature")
  if (!signature || !/^[A-Za-z0-9+/]{27}=$/.test(signature)) return false
  const fields = [...params.keys()].sort().map(key => key + params.get(key)).join("")
  return urls.some(url => equal(signature, createHmac("sha1", secret).update(url + fields).digest("base64")))
}

async function claim(directory, id) {
  try {
    return await open(join(directory, id), "wx", 0o600)
  } catch (error) {
    if (error.code === "EEXIST") return false
    throw error
  }
}

export function createIngress(config, { ask, sendSms, admitCall = async () => 300, logger = () => {} } = {}) {
  const { accountSid, from, to, publicOrigin, signingSecret, pin, receiptDirectory } = config
  const wss = publicOrigin.replace(/^https:/, "wss:")
  const attempts = new Map(), grants = new Map()
  let admissions = Promise.resolve(), tails = Promise.resolve(), waiting = 0, failures = []
  const lock = (now) => {
    failures = failures.filter(at => now - at < 10 * 60_000)
    return failures.length >= 5
  }
  function expire(map, now) {
    for (const [key, value] of map) if (value.expires < now) map.delete(key)
  }

  async function fetch(request, upgrade = () => false) {
    const { pathname, search } = new URL(request.url)
    const path = pathname === "/media/" ? "/media" : pathname
    if (search || !["/sms", "/call", "/media"].includes(path)) return new Response(null, { status: 404 })
    if (path === "/media") {
      if (request.method !== "GET") return new Response(null, { status: 405 })
      // Twilio documents a trailing slash on some Voice handshakes. The configured origin
      // (never a forwarded Host header) is the only origin whose signature is accepted.
      const urls = [publicOrigin, wss].flatMap(origin => [origin + path, origin + path + "/"])
      if (!verified(signingSecret, request, urls)) return new Response(null, { status: 403 })
      return upgrade() ? undefined : new Response(null, { status: 426 })
    }
    if (request.method !== "POST") return new Response(null, { status: 405 })
    const params = await readForm(request)
    if (!params || !verified(signingSecret, request, [publicOrigin + path], params)) return new Response(null, { status: 403 })
    const get = name => params.get(name)
    const callId = () => randomUUID().replaceAll("-", "").slice(0, 12)
    const refuse = (reason, id = callId()) => {
      logger({ event: "call-refused", callId: id, reason })
      return xml('<Reject reason="rejected"/>')
    }
    if (get("AccountSid") !== accountSid || get("From") !== from || get("To") !== to) {
      return path === "/sms" ? xml() : refuse("identity")
    }
    if (path === "/sms") {
      if (!sendSms || params.has("OptOutType")) return xml()
      const id = get("MessageSid"), body = get("Body")?.trim()
      if (!sid("SM", id) || !body || Array.from(body).length > 1600) return xml()
      if (waiting >= 16) return new Response(null, { status: 503 })
      waiting++
      const admitted = admissions.then(async () => {
        let receipt
        // A crash can lose an in-flight reply; never retry an ambiguous paid send or replay a prompt.
        try { receipt = await claim(receiptDirectory, id) } catch {
          waiting--
          return new Response(null, { status: 503 })
        }
        if (receipt) {
          const mark = (state) => receipt.writeFile(state + "\n").catch(() => {})
          tails = tails.then(async () => {
            let reply
            try { reply = await ask(body, { type: "sms", id }) } catch { reply = unavailable }
            await mark("reply-ready")
            await sendSms(smsReply(reply))
            await mark("send-accepted")
          }).catch(() => mark("send-unconfirmed")).finally(async () => {
            waiting--
            await receipt.close().catch(() => {})
          })
        } else waiting--
        return xml()
      })
      admissions = admitted.catch(() => {})
      return admitted
    }
    const id = get("CallSid"), now = Date.now()
    expire(attempts, now)
    expire(grants, now)
    if (!sid("CA", id)) return refuse("invalid-call")
    const previous = attempts.get(id)
    const logId = previous?.logId ?? callId()
    const skipPin = get("StirVerstat") === "TN-Validation-Passed-A"
    if (previous && previous.skipPin !== skipPin) return refuse("changed-attestation", logId)
    if (!skipPin && lock(now)) return refuse("pin-locked", logId)
    if (!previous && attempts.size >= 64) return refuse("capacity", logId)
    const grant = previous?.grant ?? randomUUID()
    if (!previous) {
      const approval = Promise.resolve().then(() => admitCall(id, skipPin)).catch(() => 0)
      attempts.set(id, { grant, approval, skipPin, logId, expires: now + 10 * 60_000 })
      const seconds = await approval
      if (Number.isInteger(seconds) && seconds > 0 && seconds <= 60 * 60) {
        grants.set(grant, { id, skipPin, logId, expires: now + 30_000, until: now + seconds * 1000 })
        logger({ event: "call-accepted", callId: logId, reason: skipPin ? "verified" : "pin-required" })
      } else return refuse("admission", logId)
    } else {
      await previous.approval
    }
    if (!grants.has(grant)) return refuse("grant-unavailable", logId)
    // DTMF travels inside the media socket, not in a Gather webhook's logged HTTP form.
    const prompt = skipPin ? "" : "<Say>After this message, enter your Unbound keypad PIN.</Say>"
    return xml(`${prompt}<Connect><Stream url="${escape(wss + "/media")}"><Parameter name="grant" value="${grant}"/></Stream></Connect>${hangup}`)
  }

  function startCall(start) {
    const grant = start?.customParameters?.grant
    const delivery = grants.get(grant)
    const now = Date.now()
    if (!delivery || delivery.expires < now || (!delivery.skipPin && lock(now)) ||
        delivery.id !== start.callSid || start.accountSid !== accountSid) return
    grants.delete(grant)
    let digits = "", finished = false
    const authorize = (digit) => {
      if (finished) return false
      const typing = typeof digit === "string" && /^[0-9]$/.test(digit)
      if (typing) digits += digit
      if (typing && digits.length < pin.length) return
      finished = true
      const match = typing && equal(digits, pin)
      digits = ""
      if (!match) failures.push(Date.now())
      return match
    }
    return Object.assign(authorize, { until: delivery.until, skipPin: delivery.skipPin, callId: delivery.logId })
  }

  return { fetch, startCall, drained: () => tails }
}
