import { constants, createReadStream, fstatSync } from "node:fs"
import { open, stat } from "node:fs/promises"
import http from "node:http"
import { homedir } from "node:os"
import { join } from "node:path"

export function nativeEndpoint(registration, pid) {
  if (registration?.pid !== pid || typeof registration.password !== "string" || !registration.password) return null
  try {
    const url = new URL(registration.url)
    if (url.protocol !== "http:" || url.username || url.password || url.pathname !== "/" || url.search || url.hash) return null
    if (url.hostname === "0.0.0.0") url.hostname = "127.0.0.1"
    if (url.hostname === "[::]") url.hostname = "[::1]"
    if (!["127.0.0.1", "[::1]"].includes(url.hostname)) return null
    return { origin: url.origin, password: registration.password }
  } catch {
    return null
  }
}

const stockChannels = new Set(["latest", "dev", "beta", "next"])
function registrationFile(channel) {
  const name = stockChannels.has(channel) ? "service.json" : `service-${channel.replace(/[^a-zA-Z0-9._-]/g, "-")}.json`
  return join(process.env.XDG_STATE_HOME || join(homedir(), ".local", "state"), "opencode", name)
}

const APP_ENDPOINT = Symbol.for("unbound.fallback.local-app-endpoint")

// The Mac app verifies the leased Stock listener, then passes its ready URL
// and existing token down a one-shot inherited pipe. Only the descriptor
// number is in the environment. No settings, credential file or extra listener.
async function readAppEndpoint(fd) {
  try {
    const pipe = fstatSync(fd)
    if (!pipe.isFIFO() && !pipe.isSocket()) return null
    const input = createReadStream("", { fd, encoding: "utf8", signal: AbortSignal.timeout(45_000) })
    let data = ""
    for await (const chunk of input) {
      data += chunk
      if (data.length > 4096) return null
    }
    const record = JSON.parse(data)
    return new URL(record.url).hostname === "127.0.0.1" ? nativeEndpoint(record, process.pid) : null
  } catch {
    return null
  }
}

function appEndpoint(argv) {
  if (argv[0] !== "serve" || !argv.includes("--stdio")) return null
  const fd = process.env.UNBOUND_FALLBACK_ENDPOINT_FD
  if (!/^(?:4[4-9]|5[0-9]|6[0-3])$/.test(fd ?? "")) return null
  // Locations and plugin reloads share one process and one read of the pipe.
  return globalThis[APP_ENDPOINT] ??= readAppEndpoint(Number(fd))
}

// Use the stock service's own private registration, never a password from plugin
// options, a project, a remote URL or a different process. Foreground servers
// with an explicit port can use their own existing environment credential.
async function stockEndpoint(channel) {
  const argv = process.argv.slice(2)
  const app = await appEndpoint(argv)
  if (app) return app
  try {
    const file = await open(registrationFile(channel), constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK)
    try {
      const info = await file.stat()
      if (info.isFile() && info.uid === process.getuid?.() && (info.mode & 0o077) === 0 && info.size <= 16_384) {
        const endpoint = nativeEndpoint(JSON.parse(await file.readFile("utf8")), process.pid)
        if (endpoint) return endpoint
      }
    } finally {
      await file.close()
    }
  } catch {}
  if (argv[0] !== "serve" || argv.includes("--service")) return null
  const port = argv.find((item) => item.startsWith("--port="))?.slice(7) ?? argv[argv.indexOf("--port") + 1]
  if (!/^\d{1,5}$/.test(port ?? "") || Number(port) < 1 || Number(port) > 65535) return null
  return nativeEndpoint({
    pid: process.pid, url: `http://127.0.0.1:${port}`,
    password: process.env.OPENCODE_PASSWORD || process.env.OPENCODE_SERVER_PASSWORD,
  }, process.pid)
}

// node:http sends straight to loopback, does not follow redirects or use an
// environment proxy, and never exposes an authorization header in a reply.
function get(endpoint, path, query) {
  const url = new URL(path, endpoint.origin)
  if (query) url.search = new URLSearchParams(query)
  return new Promise((resolve, reject) => {
    const request = http.get(url, {
      headers: { authorization: `Basic ${Buffer.from(`opencode:${endpoint.password}`).toString("base64")}` },
      signal: AbortSignal.timeout(2500),
    }, (response) => {
      if (response.statusCode !== 200) {
        response.resume()
        reject(new Error(`OpenCode read returned HTTP ${response.statusCode}`))
        return
      }
      let text = ""
      response.setEncoding("utf8")
      response.on("data", (chunk) => {
        text += chunk
        if (text.length > 8_388_608) request.destroy(new Error("OpenCode response is too large"))
      })
      response.on("end", () => {
        try { resolve(JSON.parse(text)) } catch { reject(new Error("OpenCode read did not return JSON")) }
      })
      response.on("error", reject)
    })
    request.on("error", reject)
  })
}

export const isAutomationPrompt = (item) =>
  item?.type === "synthetic" && item.payload?.metadata?.source === "automation"

export function settingsNative(ctx) {
  let endpoint
  const request = async (path, query) => {
    endpoint ??= await stockEndpoint(ctx.app?.channel ?? "latest")
    return endpoint ? get(endpoint, path, query) : null
  }
  return {
    config: (location) => request("/api/config", {
      "location[directory]": location.directory,
      ...(location.workspaceID ? { "location[workspace]": location.workspaceID } : {}),
    }),
    active: async () => Object.keys((await request("/api/session/active"))?.data ?? {}),
    queued: async (sessionID) => (await request(`/api/session/${encodeURIComponent(sessionID)}/inbox`))
      ?.data?.some((item) => item.type === "user" || isAutomationPrompt(item)) === true,
    selection: async (sessionID) => (await request(`/api/session/${encodeURIComponent(sessionID)}/message`, {
      type: "model-switched", order: "desc", limit: 1,
    }))?.data?.[0],
    lastAssistant: async (sessionID) => (await request(`/api/session/${encodeURIComponent(sessionID)}/message`, {
      type: "assistant", order: "desc", limit: 1,
    }))?.data?.[0],
  }
}

export async function fileStamps(paths) {
  return Object.fromEntries(await Promise.all(paths.map(async (path) => {
    const info = await stat(path).catch(() => null)
    return [path, info?.isFile() ? info.mtimeMs : 0]
  })))
}