import { readFile } from "node:fs/promises"
import { isAbsolute, join } from "node:path"
import { createIngress } from "./ingress.mjs"
import { parseOwner } from "./pin-setup.mjs"
import { attachVoice, voiceSession } from "./voice.mjs"
import { bindSocket, verifySocket } from "./socket.mjs"

const model = "gpt-realtime-2.1"
const dialAddress = /^\+[1-9][0-9]{6,14}$/
const maxChannelBytes = 65_536
const maxChannelWait = 60 * 60_000
// Slightly longer than the ingress grant, so a call can no longer start once it lapses.
const unstartedWait = 31_000

async function jsonRequest(fetcher, url, options, unavailable) {
  try {
    const response = await fetcher(url, { ...options, redirect: "error" })
    if (response.ok) return await response.json()
    await response.body?.cancel()
  } catch {}
  throw new Error(unavailable)
}

// Only this one bounded session RPC is exposed to the transport. Neither side
// gains access to the other's credentials or API surface.
export function channelAsk(config, fetcher = fetch) {
  return async (text, { signal, onAccepted } = {}) => {
    let reader
    const timeout = AbortSignal.timeout(maxChannelWait)
    try {
      verifySocket(config.bridgeSocket, config.openCodeUid)
      const response = await fetcher("http://localhost/ask", {
        unix: config.bridgeSocket, redirect: "error",
        method: "POST",
        headers: { authorization: `Bearer ${config.bridgeSecret}`, "content-type": "application/json" },
        signal: signal ? AbortSignal.any([timeout, signal]) : timeout,
        body: JSON.stringify({ text }),
      })
      reader = response.body?.getReader()
      if (!reader || !response.ok ||
        response.headers.get("content-type")?.split(";")[0] !== "application/x-ndjson") throw new Error()
      const decoder = new TextDecoder("utf-8", { fatal: true })
      let buffered = "", bytes = 0, accepted = false, answer
      while (true) {
        const { done, value } = await reader.read()
        if (done) break
        bytes += value.byteLength
        if (bytes > maxChannelBytes) throw new Error()
        buffered += decoder.decode(value, { stream: true })
        let newline
        while ((newline = buffered.indexOf("\n")) !== -1) {
          const frame = JSON.parse(buffered.slice(0, newline))
          buffered = buffered.slice(newline + 1)
          if (!accepted && frame.type === "accepted") {
            accepted = true
            onAccepted?.()
          } else if (accepted && answer === undefined && frame.type === "answer" && typeof frame.text === "string") {
            answer = frame.text
          } else throw new Error()
        }
      }
      if (buffered + decoder.decode() || answer === undefined) throw new Error()
      return answer
    } catch (error) {
      if (timeout.aborted || error?.name === "TimeoutError") {
        throw new DOMException("Conversation timed out.", "TimeoutError")
      }
      throw new Error("Conversation unavailable.")
    } finally {
      void reader?.cancel().catch(() => {})
    }
  }
}

// The key is held by the transport OS user. OpenCode never receives it, and
// the ephemeral Realtime secret never crosses the native channel bridge.
export function realtimeMint(config, fetcher = fetch) {
  return async () => {
    const session = { ...voiceSession(config.voiceSettings), model, max_output_tokens: 256 }
    const result = await jsonRequest(fetcher, "https://api.openai.com/v1/realtime/client_secrets", {
      method: "POST",
      signal: AbortSignal.timeout(8_000),
      headers: { authorization: `Bearer ${config.openaiKey}`, "content-type": "application/json" },
      body: JSON.stringify({ expires_after: { anchor: "created_at", seconds: 60 }, session }),
    }, "Voice unavailable.")
    if (typeof result?.value !== "string" || !result.value) throw new Error("Voice unavailable.")
    return { url: `wss://api.openai.com/v1/realtime?model=${model}`, token: result.value }
  }
}

// Tracks each admitted call from its reservation to the end of its media stream.
// A call that never opens a stream is settled once its one-use grant has expired.
export function callReservations(budget) {
  const open = new Map()
  function end(id) {
    const call = open.get(id)
    if (!call) return
    open.delete(id)
    clearTimeout(call.timer)
    return budget.settle(call.seconds, call.startedAt)
  }
  return {
    async admit(id, skipPin = false) {
      const startedAt = Date.now()
      const seconds = await budget.tryReserve({ skipPin })
      if (seconds < 15) return 0
      open.set(id, { seconds, startedAt, timer: setTimeout(end, unstartedWait, id) })
      return seconds
    },
    begin(id) { clearTimeout(open.get(id)?.timer) },
    end,
  }
}

export function startGateway(config, {
  budget,
  ask = channelAsk(config),
  mint = realtimeMint(config),
  openSocket = (url, token) => new WebSocket(url, { headers: { authorization: `Bearer ${token}` } }),
  logger = record => console.error(JSON.stringify(record)),
} = {}) {
  if (!budget) throw new Error("A persistent voice budget is required.")
  let active
  const reservations = callReservations(budget)
  const ingress = createIngress(config, {
    logger,
    admitCall: async (id, skipPin) => active ? 0 : reservations.admit(id, skipPin),
  })
  return bindSocket(config.gatewaySocket, options => Bun.serve(options), {
    idleTimeout: 15, maxRequestBodySize: 16_384,
    fetch(request, server) {
      const { pathname } = new URL(request.url)
      if (request.url.includes("?") || !["/call", "/media", "/media/"].includes(pathname)) {
        return new Response(null, { status: 404 })
      }
      return ingress.fetch(request, () => server.upgrade(request, { data: {} }))
    },
    error: () => new Response(null, { status: 503 }),
    websocket: {
      idleTimeout: 15, maxPayloadLength: 16_384,
      open(socket) {
        let pin
        socket.data.call = attachVoice(socket, {
          ask, openSocket,
          log(event, fields) {
            if (pin) logger({ event, callId: pin.callId, ...fields })
          },
          skipPin: () => pin?.skipPin === true,
          async mint() {
            if (Date.now() >= pin.until - 3_000) throw new Error("Voice unavailable.")
            return mint()
          },
          validateStart(start) {
            if (active) return false
            pin = ingress.startCall(start)
            if (!pin) return false
            active = socket
            socket.data.callSid = start.callSid
            reservations.begin(start.callSid)
            return true
          },
          authorizeDigit(digit) {
            const matches = pin?.(digit)
            return matches === undefined ? undefined : budget.checkPin(matches)
          },
          callExpiry: () => pin?.until - 3_000,
        })
      },
      message(socket, data) { socket.data.call.message(data) },
      close(socket) {
        socket.data.call?.close()
        if (active === socket) active = undefined
        void reservations.end(socket.data.callSid)
      },
    },
  })
}

export function validatePhoneConfig(config, uid) {
  const configKeys = new Set(["bridgeSocket", "openCodeUid", "publicOrigin", "accountSid", "to", "callMinutes", "dailyMinutes", "voiceSettings"])
  const voiceKeys = new Set(["voice", "speed", "replyTiming", "style"])
  const isRecord = value => value !== null && typeof value === "object" && !Array.isArray(value)
  if (!isRecord(config) || !Object.keys(config).every(key => configKeys.has(key)) ||
    typeof config.bridgeSocket !== "string" || !isAbsolute(config.bridgeSocket) ||
    !Number.isInteger(config.openCodeUid) || !uid || config.openCodeUid <= 0 || config.openCodeUid === uid ||
    !/^https:\/\/[a-z0-9.-]+$/.test(config.publicOrigin) ||
    !/^AC[0-9a-f]{32}$/i.test(config.accountSid) ||
    typeof config.to !== "string" || !dialAddress.test(config.to) ||
    (config.voiceSettings !== undefined && (!isRecord(config.voiceSettings) ||
      !Object.entries(config.voiceSettings).every(([key, value]) => voiceKeys.has(key) && typeof value === "string")))) {
    throw new Error("Incomplete isolated transport configuration.")
  }
}

async function productionConfig() {
  const { CREDENTIALS_DIRECTORY: credentials, STATE_DIRECTORY: state, RUNTIME_DIRECTORY: runtime } = process.env
  if (![credentials, state, runtime].every(path => isAbsolute(path ?? ""))) throw new Error("Isolated system service required.")
  const credential = async name => (await readFile(join(credentials, name), "utf8")).trim()
  const config = JSON.parse(await credential("phone-config"))
  validatePhoneConfig(config, process.getuid())
  const [bridgeSecret, signingSecret, openaiKey, owner] = await Promise.all([
    credential("channel-bridge"), credential("twilio-signing"), credential("openai-voice"),
    credential("phone-owner").then(parseOwner),
  ])
  if (![bridgeSecret, signingSecret, openaiKey].every(value => value.length >= 32) || owner.from === config.to) {
    throw new Error("Incomplete isolated transport credentials.")
  }
  return { ...config, ...owner, bridgeSecret, signingSecret, openaiKey, state, gatewaySocket: join(runtime, "voice.sock") }
}

if (import.meta.main) {
  try {
    const { createVoiceBudget } = await import("./budget.mjs")
    const config = await productionConfig()
    startGateway(config, { budget: createVoiceBudget({
      directory: config.state, callMinutes: config.callMinutes, dailyMinutes: config.dailyMinutes,
    }) })
  } catch {
    console.error("Phone gateway did not start; verify isolated credentials, listener, and PIN.")
    process.exitCode = 1
  }
}
