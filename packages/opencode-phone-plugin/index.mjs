import { constants } from "node:fs"
import { open, lstat, mkdir } from "node:fs/promises"
import { isAbsolute } from "node:path"
import { createIngress } from "./ingress.mjs"
import { createNative } from "./native.mjs"
import { attachVoice } from "./voice.mjs"

const id = "unbound.phone"
const listeners = globalThis[Symbol.for("unbound.phone.listeners")] ??= new Map()
const loopback = /^http:\/\/127\.0\.0\.1:[1-9][0-9]{0,4}$/
const phone = /^\+[1-9][0-9]{6,14}$/

async function readConfig(path) {
  if (!path || !isAbsolute(path)) throw new Error("Select a private phone configuration file.")
  const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK)
  let config
  try {
    const info = await file.stat()
    if (!info.isFile() || info.uid !== process.getuid() || (info.mode & 0o077) || info.size > 65_536) {
      throw new Error("Phone configuration must be a private file owned by the server user.")
    }
    config = JSON.parse(await file.readFile("utf8"))
  } finally { await file.close() }

  if (!Number.isInteger(config?.port) || config.port < 1024 || config.port > 65535 ||
    !/^https:\/\/[a-z0-9.-]+$/i.test(config.publicOrigin) ||
    !/^AC[0-9a-f]{32}$/i.test(config.accountSid) ||
    !phone.test(config.from) || !phone.test(config.to) || config.from === config.to ||
    typeof config.pin !== "string" || !/^[0-9]{6}$/.test(config.pin) ||
    typeof config.signingSecret !== "string" || config.signingSecret.length < 16 ||
    ((config.twilioKeySid !== undefined || config.twilioKeySecret !== undefined) &&
      (!/^SK[0-9a-f]{32}$/i.test(config.twilioKeySid) ||
      typeof config.twilioKeySecret !== "string" || config.twilioKeySecret.length < 16)) ||
    !loopback.test(config.openCodeOrigin) || !loopback.test(config.smsApiOrigin) ||
    typeof config.receiptDirectory !== "string" || !isAbsolute(config.receiptDirectory) ||
    (config.voiceSettingsFile && !isAbsolute(config.voiceSettingsFile))) {
    throw new Error("Invalid private phone configuration.")
  }
  await mkdir(config.receiptDirectory, { mode: 0o700, recursive: true })
  const state = await lstat(config.receiptDirectory)
  if (!state.isDirectory() || state.uid !== process.getuid() || (state.mode & 0o077)) {
    throw new Error("Phone receipts need a private directory owned by the server user.")
  }
  return config
}

function smsSender(config, stop) {
  if (!config.twilioKeySid) return
  const host = config.smsApiOrigin
  const auth = Buffer.from(`${config.twilioKeySid}:${config.twilioKeySecret}`).toString("base64")
  return async function sendSms(body) {
    const result = await fetch(`${host}/2010-04-01/Accounts/${config.accountSid}/Messages.json`, {
      method: "POST", redirect: "error", signal: AbortSignal.any([stop, AbortSignal.timeout(10_000)]),
      headers: { authorization: `Basic ${auth}`, "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ To: config.from, From: config.to, Body: body }),
    })
    await result.body?.cancel()
    if (!result.ok) throw new Error("Twilio could not send the text.")
  }
}

export async function phoneSetup(ctx, transport = {}) {
  const { directory, sessionID, configFile } = ctx.options ?? {}
  if (!directory || directory !== ctx.location?.directory || ctx.location.workspaceID) return
  if (!/^ses[0-9a-z_]+$/i.test(sessionID ?? "")) throw new Error("Select a native phone conversation.")
  let config
  try { config = await readConfig(configFile) } catch {
    // File names, JSON parser errors and OS errors must not surface private settings.
    throw new Error("Phone configuration could not be loaded. Check its format and file permissions.")
  }
  const stop = new AbortController()
  const { ask } = createNative(ctx, config, { directory, sessionID, stop: stop.signal })
  const ingress = createIngress(config, { ask, sendSms: smsSender(config, stop.signal) })
  let activeCall
  listeners.get(config.port)?.()
  const serverOptions = {
    hostname: "127.0.0.1", port: config.port, idleTimeout: 15,
    fetch: (request, server) => ingress.fetch(request, () =>
      server.upgrade(request, { data: {} })),
    error: () => new Response(null, { status: 503 }),
    websocket: {
      idleTimeout: 15, maxPayloadLength: 16_384,
      open(socket) {
        let authorize
        socket.data.call = attachVoice(socket, {
          mint: transport.mint ?? (() => { throw new Error("The loopback fixture needs a fake voice transport.") }), ask,
          validateStart(start) {
            if (activeCall) return false
            authorize = ingress.startCall(start)
            if (!authorize) return false
            activeCall = socket
            return true
          },
          authorizeDigit: (digit) => authorize?.(digit),
          openSocket: transport.openSocket ?? ((url, token) =>
            new WebSocket(url, { headers: { authorization: `Bearer ${token}` } })),
        })
      },
      message(socket, data) { socket.data.call.message(data) },
      close(socket) {
        socket.data.call?.close()
        if (activeCall === socket) activeCall = undefined
      },
    },
  }
  let server
  try {
    server = Bun.serve(serverOptions)
  } catch {
    stop.abort()
    throw new Error("The phone listener could not open its loopback port.")
  }
  const close = () => {
    if (stop.signal.aborted) return
    stop.abort()
    if (listeners.get(config.port) === close) listeners.delete(config.port)
    void server.stop(true)
  }
  listeners.set(config.port, close)
  return close
}

export default { id, setup: phoneSetup }
