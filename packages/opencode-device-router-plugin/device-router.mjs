// DeviceRouter runtime for the Unbound OpenCode plugin.
// One state directory and one agent-device daemon are shared by every open folder.
import { spawn } from "node:child_process"
import { randomUUID } from "node:crypto"
import fs from "node:fs"
import fsp from "node:fs/promises"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"

export const AGENT_DEVICE_VERSION = "0.22.21"
export const ROUTER_PLUGIN = "@agent-device/router@0.22.21"
export const CLOUD_DEFAULT = "https://cloud.agent-device.dev"
export const INTEGRATION_ID = "device-router"
export const METHOD_ID = "browser"
const WATCHDOG = fileURLToPath(new URL("./watchdog.mjs", import.meta.url))
const NAME = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/
const SIGNED_OUT = "DeviceRouter isn't signed in. Open Unbound, Settings, Connections, DeviceRouter and sign in."

const PENDING = new Set(["authorization_pending", "pending"])
const SLOW = new Set(["slow_down", "slowDown"])
const DAY = 86400000

export function defaultStateDir() {
  const base = process.env.XDG_STATE_HOME || path.join(os.homedir(), ".local", "state")
  return path.join(base, "unbound-device-router")
}

export function dateLabel(ms) {
  if (!Number.isFinite(ms)) return "Signed in"
  const date = new Date(ms)
  if (date.getTime() <= Date.now()) return "Sign-in expired"
  return "Signed in until " + date.toLocaleDateString("en-GB", { day: "numeric", month: "short", year: "numeric", timeZone: "UTC" })
}

function loopback(host) {
  return host === "localhost" || host === "127.0.0.1" || host === "[::1]" || host === "::1"
}

function parseOrigin(value, name = "cloud address") {
  let url
  try { url = new URL(value) } catch { throw new Error(name + " is not a valid address.") }
  if (url.username || url.password) throw new Error(name + " can't include a username or password.")
  if (url.protocol !== "https:" && !(url.protocol === "http:" && loopback(url.hostname))) throw new Error(name + " must use HTTPS, or HTTP on this computer.")
  return url.origin
}

async function atomicWrite(file, contents, mode = 0o600) {
  const dir = path.dirname(file)
  await fsp.mkdir(dir, { recursive: true, mode: 0o700 })
  const temp = file + `.tmp-${process.pid}-${randomUUID()}`
  await fsp.writeFile(temp, contents, { mode })
  await fsp.chmod(temp, mode)
  await fsp.rename(temp, file)
}

async function slack(ms) { await new Promise((resolve) => setTimeout(resolve, ms)) }

function stopChild(child) {
  if (!child || child.exitCode !== null) return
  try { child.kill("SIGTERM") } catch {}
  const timer = setTimeout(() => { try { child.kill("SIGKILL") } catch {} }, 5000)
  timer.unref?.()
}

export class DeviceRouter {
  constructor(options = {}) {
    this.options = options
    this.stateDir = path.resolve(options.stateDir || defaultStateDir())
    this.cloudBase = parseOrigin(options.cloudBaseUrl || process.env.AGENT_DEVICE_CLOUD_BASE_URL || CLOUD_DEFAULT, "DeviceRouter cloud address")
    this.agentState = path.join(this.stateDir, "agent-state")
    this.agentHome = path.join(this.stateDir, "agent-home")
    this.runtimeDir = path.join(this.stateDir, "runtime")
    this.journalDir = path.join(this.stateDir, "rentals")
    this.shotsDir = path.join(this.stateDir, "screenshots")
    this.sessionFile = path.join(this.agentState, "auth", "cli-session.json")
    this.cliOption = options.cli ? path.resolve(options.cli) : null
    this.cliPath = this.cliOption
    this.node = options.node || "node"
    this.releasing = new Map()
    this.pendingRents = new Set()
    this.pendingNames = new Map()
    this.journalWrites = new Map()
    this.signingOut = null
    this.loginAbort = null
    this.loginEpoch = 0
    this.env = {
      ...process.env,
      AGENT_DEVICE_STATE_DIR: this.agentState,
      AGENT_DEVICE_HOME: this.agentHome,
      AGENT_DEVICE_NO_UPDATE_NOTIFIER: "1",
      NO_COLOR: "1",
      ...(options.cloudBaseUrl ? { AGENT_DEVICE_CLOUD_BASE_URL: this.cloudBase } : {}),
      ...(this.cloudBase.startsWith("https:") ? {} : { AGENT_DEVICE_ALLOW_INSECURE_TRANSPORT: "1" }),
    }
    if (options.env) Object.assign(this.env, options.env)
    this.ready = null
  }

  async ensureDirs() {
    for (const dir of [this.stateDir, this.agentState, this.agentHome, this.runtimeDir, this.journalDir, this.shotsDir]) {
      await fsp.mkdir(dir, { recursive: true, mode: 0o700 })
    }
  }

  // MARK: Login state

  session() {
    try {
      const row = JSON.parse(fs.readFileSync(this.sessionFile, "utf8"))
      if (!row || typeof row !== "object" || row.version !== 2 || typeof row.id !== "string" ||
          typeof row.cloudBaseUrl !== "string" || typeof row.refreshCredential !== "string" || !row.refreshCredential) {
        return { signedIn: false }
      }
      const expires = Date.parse(row.expiresAt)
      return { signedIn: Number.isFinite(expires) && expires > Date.now(), expired: Number.isFinite(expires) && expires <= Date.now(), expires, cloudBaseUrl: row.cloudBaseUrl }
    } catch { return { signedIn: false } }
  }

  async writeSession(approved, base, epoch) {
    if (epoch !== undefined && epoch !== this.loginEpoch) throw new Error("Sign-in was cancelled or replaced.")
    const cli = approved?.cliSession ?? approved?.session ?? {}
    const refresh = cli.refreshCredential ?? cli.refreshToken
    if (!approved?.accessToken || typeof refresh !== "string" || !refresh) throw new Error("DeviceRouter didn't return a complete sign-in.")
    let expires = Date.parse(cli.expiresAt)
    if (!Number.isFinite(expires)) expires = Date.now() + 90 * DAY
    const row = {
      version: 2,
      id: typeof cli.id === "string" && cli.id ? cli.id : randomUUID(),
      cloudBaseUrl: base,
      ...(cli.workspaceId ? { workspaceId: cli.workspaceId } : {}),
      ...(cli.accountId ? { accountId: cli.accountId } : {}),
      ...(cli.name ? { name: cli.name } : {}),
      refreshCredential: refresh,
      createdAt: new Date().toISOString(),
      expiresAt: new Date(expires).toISOString(),
    }
    await atomicWrite(this.sessionFile, JSON.stringify(row, null, 2) + "\n")
    await fsp.chmod(path.dirname(this.sessionFile), 0o700).catch(() => {})
    if (epoch !== undefined && epoch !== this.loginEpoch) {
      await fsp.rm(this.sessionFile, { force: true }).catch(() => {})
      throw new Error("Sign-in was cancelled or replaced.")
    }
    return expires
  }

  // Device-code browser sign-in. No localhost callback is needed, so the browser can be on any device.
  async beginSignIn() {
    if (this.loginAbort) this.loginAbort.abort()
    const epoch = ++this.loginEpoch
    const abort = new AbortController()
    this.loginAbort = abort
    const base = this.cloudBase
    const request = async (route, body) => {
      const response = await fetch(new URL(route, base), { method: "POST", headers: { "content-type": "application/json", accept: "application/json" }, body: JSON.stringify(body), signal: abort.signal })
      let data = null
      try { data = await response.json() } catch {}
      if (!response.ok) {
        const message = data?.error_description || data?.message || data?.error || `DeviceRouter answered HTTP ${response.status}`
        throw new Error(String(message))
      }
      if (!data || typeof data !== "object") throw new Error("DeviceRouter didn't answer the sign-in request.")
      return data
    }
    const start = await request("/api/control-plane/device-auth/start", { client: "agent-device" })
    if (typeof start.deviceCode !== "string" || typeof start.userCode !== "string" || typeof start.verificationUri !== "string") {
      throw new Error("DeviceRouter returned an unusable sign-in link.")
    }
    let url
    try {
      url = new URL(start.verificationUriComplete || start.verificationUri)
      if (!start.verificationUriComplete) url.searchParams.set("user_code", start.userCode)
    } catch { throw new Error("DeviceRouter returned an unusable sign-in link.") }
    if (url.protocol !== "https:" && !(url.protocol === "http:" && loopback(url.hostname))) throw new Error("DeviceRouter returned an unsafe sign-in link.")
    const codeText = /^[A-Za-z0-9-]{4,32}$/.test(start.userCode) ? ` Confirm the browser shows this code: ${start.userCode}.` : ""
    const result = {
      url: url.toString(),
      instructions: `Open this link and approve the sign-in for DeviceRouter.${codeText}`,
      expiresIn: Number(start.expiresIn) > 0 ? Number(start.expiresIn) : 600,
      deviceCode: start.deviceCode,
      poll: null,
    }
    // Start runtime installation while the owner approves, so it is ready when they finish.
    this.ensureRuntime().catch(() => {})
    result.poll = (async () => {
      const deadline = Date.now() + Math.min(result.expiresIn, 600) * 1000
      let wait = Math.max(1000, (Number(start.interval) > 0 ? Number(start.interval) : 5) * 1000)
      while (Date.now() < deadline) {
        if (abort.signal.aborted) throw new Error("Sign-in was cancelled or replaced.")
        const reply = await request("/api/control-plane/device-auth/poll", { deviceCode: start.deviceCode }).catch((error) => {
          if (abort.signal.aborted) throw new Error("Sign-in was cancelled or replaced.")
          return null
        })
        if (reply) {
          if (reply.status === "approved" || (reply.status === undefined && !reply.error && typeof reply.accessToken === "string")) {
            const expires = await this.writeSession(reply, base, epoch)
            await this.ensureRuntime()
            return { type: "oauth", methodID: METHOD_ID, access: "agent-device-cli-session", refresh: "", expires }
          }
          const reason = reply.error === null || reply.error === undefined || reply.error === "" ? reply.status : reply.error
          if (SLOW.has(String(reason))) wait += 1000
          else if (!PENDING.has(String(reason))) {
            const why = reply.error_description || reply.message || reason || "not approved"
            throw new Error(`DeviceRouter sign-in was not approved (${why}).`)
          }
        }
        await slack(wait)
      }
      throw new Error("DeviceRouter sign-in expired before it was approved. Try again.")
    })()
    result.poll.catch(() => {})
    return result
  }

  // MARK: Runtime

  async ensureRuntime() {
    if (this.cliOption) return this.cliPath
    if (this.ready) return this.ready
    this.ready = (async () => {
      await this.ensureDirs()
      const marker = path.join(this.runtimeDir, "ready.json")
      const target = path.join(this.runtimeDir, "node_modules", "agent-device", "bin", "agent-device.mjs")
      const readMarker = async () => {
        try {
          const row = JSON.parse(await fsp.readFile(marker, "utf8"))
          if (row.agentDevice === AGENT_DEVICE_VERSION && row.router === ROUTER_PLUGIN && fs.existsSync(target)) return true
        } catch {}
        return false
      }
      if (await readMarker()) { this.cliPath = target; return target }
      const nodeVersion = await this.capture(this.node, ["--version"], 10000, this.env).catch(() => ({ code: 1, stdout: "", stderr: "Node.js wasn't found on PATH." }))
      const match = /^v?(\d+)\.(\d+)/.exec(nodeVersion.stdout.trim())
      if (nodeVersion.code !== 0 || !match || Number(match[1]) < 22 || (Number(match[1]) === 22 && Number(match[2]) < 12)) {
        throw new Error("DeviceRouter needs Node.js 22.12 or newer on this server.")
      }
      const lock = path.join(this.runtimeDir, ".install-lock")
      const lockOwner = path.join(lock, "owner.json")
      const alive = (pid) => {
        if (!Number.isFinite(pid) || pid <= 0) return false
        try { process.kill(pid, 0); return true } catch (error) { return error?.code === "EPERM" }
      }
      for (let tries = 0; ; tries++) {
        try {
          await fsp.mkdir(lock, { recursive: false, mode: 0o700 })
          await fsp.writeFile(lockOwner, JSON.stringify({ pid: process.pid, startedAt: Date.now() }), { mode: 0o600 })
          break
        } catch (error) {
          if (error?.code !== "EEXIST") throw error
          if (await readMarker()) { this.cliPath = target; return target }
          let abandoned = false
          try {
            const owner = JSON.parse(await fsp.readFile(lockOwner, "utf8"))
            abandoned = !alive(Number(owner?.pid)) || Date.now() - Number(owner?.startedAt) > 900000
          } catch {
            try { abandoned = Date.now() - (await fsp.stat(lock)).mtimeMs > 60000 } catch {}
          }
          if (abandoned) { await fsp.rm(lock, { recursive: true, force: true }).catch(() => {}); continue }
          if (tries > 240) throw new Error("DeviceRouter's runtime installation is taking too long. Try again.")
          await slack(500)
        }
      }
      try {
        if (await readMarker()) { this.cliPath = target; return target }
        const npm = await this.capture("npm", ["install", "--prefix", this.runtimeDir, "--no-save", "--no-audit", "--no-fund", "--loglevel=error", `agent-device@${AGENT_DEVICE_VERSION}`], 240000, this.env)
        if (npm.code !== 0 || !fs.existsSync(target)) {
          throw new Error("Couldn't install the pinned DeviceRouter command line (agent-device " + AGENT_DEVICE_VERSION + "). " + tail(npm.stderr || npm.stdout, 500))
        }
        this.cliPath = target
        const plugins = await this.capture(this.node, [target, "plugins", "add", ROUTER_PLUGIN, "--json"], 180000, this.env)
        if (plugins.code !== 0) throw new Error("Couldn't install the pinned DeviceRouter provider plugins (" + ROUTER_PLUGIN + "). " + tail(plugins.stderr || plugins.stdout, 500))
        await atomicWrite(marker, JSON.stringify({ agentDevice: AGENT_DEVICE_VERSION, router: ROUTER_PLUGIN, installedAt: new Date().toISOString() }, null, 2) + "\n")
        return target
      } finally { await fsp.rm(lock, { recursive: true, force: true }).catch(() => {}) }
    })().catch((error) => { this.ready = null; throw error })
    return this.ready
  }

  capture(command, args, timeoutMs, env = process.env, signal) {
    return new Promise((resolve) => {
      const started = Date.now()
      let child
      try { child = spawn(command, args, { env, cwd: this.options.cwd, stdio: ["ignore", "pipe", "pipe"] }) }
      catch (error) { resolve({ code: 1, stdout: "", stderr: String(error?.message || error), elapsedMs: Date.now() - started, timedOut: false }); return }
      let stdout = "", stderr = "", timedOut = false, settled = false
      const finish = (code, extra = {}) => {
        if (settled) return
        settled = true
        clearTimeout(timer)
        signal?.removeEventListener("abort", onAbort)
        resolve({ code: typeof code === "number" ? code : 1, stdout, stderr, elapsedMs: Date.now() - started, timedOut, ...extra })
      }
      const cap = (text, chunk) => (text + chunk.toString()).slice(-4 * 1024 * 1024)
      child.stdout.on("data", (chunk) => { stdout = cap(stdout, chunk) })
      child.stderr.on("data", (chunk) => { stderr = cap(stderr, chunk) })
      const timer = setTimeout(() => { timedOut = true; stopChild(child) }, timeoutMs)
      timer.unref?.()
      const onAbort = () => { stopChild(child) }
      signal?.addEventListener("abort", onAbort, { once: true })
      if (signal?.aborted) onAbort()
      child.on("error", (error) => finish(1, { stderr: error?.message || String(error) }))
      child.on("close", (code, sig) => finish(code ?? 1, { signal: sig || undefined }))
    })
  }

  async cli(args, options = {}) {
    const cliPath = await this.ensureRuntime()
    return this.capture(this.node, [cliPath, ...args], options.timeoutMs ?? 60000, { ...this.env, ...(options.env ?? {}) }, options.signal)
  }

  // MARK: Devices

  offers(input = {}) {
    return this.cli(["connect", "cloud", "list", ...(input.platform ? ["--platform", input.platform] : []), "--json"], { timeoutMs: 45000 })
  }

  loginCheck() {
    const state = this.session()
    if (!state.signedIn) {
      return { ok: false, status: state.expired ? "signed_out" : "signed_out", message: state.expired ? "DeviceRouter's sign-in has ended. Open Unbound, Settings, Connections, DeviceRouter and sign in again." : SIGNED_OUT }
    }
    return null
  }

  classify(result, fallback = "DeviceRouter didn't answer.") {
    let parsed = null
    const text = (result.stdout || "").trim()
    if (text.startsWith("{")) { try { parsed = JSON.parse(text) } catch {} }
    const error = parsed?.error ?? parsed
    const message = error?.message || result.stderr?.trim() || text || fallback
    const code = error?.code
    const hint = error?.hint
    const details = error?.details
    const joined = (String(message) + " " + String(hint || "")).toLowerCase()
    let status = "error"
    if (code === "ACCOUNT_ACTION_REQUIRED" || Array.isArray(details?.blockers) || joined.includes("balance") || joined.includes("billing")) status = joined.includes("balance") ? "no_balance" : "needs_account"
    else if (code === "UNAUTHORIZED" || joined.includes("sign in") || joined.includes("re-authenticate") || joined.includes("unauthorized")) status = "signed_out"
    else if (code === "FORBIDDEN" || joined.includes("access") || joined.includes("permission") || joined.includes("forbidden")) status = "no_access"
    return { ok: false, status, message: String(message).slice(0, 1200), ...(code ? { code } : {}), ...(hint ? { hint: String(hint).slice(0, 800) } : {}), ...(details ? { details } : {}), ...(result.timedOut ? { timedOut: true } : {}), elapsedMs: result.elapsedMs }
  }

  parseJson(result) {
    const text = (result.stdout || "").trim()
    if (!text) return null
    try { return JSON.parse(text) } catch { return null }
  }

  journalFile(name) {
    if (!NAME.test(name)) throw new Error("A rental name can use letters, numbers, dots, dashes and underscores (1 to 64 characters).")
    return path.join(this.journalDir, name + ".json")
  }

  async readJournal(name) {
    try { return JSON.parse(await fsp.readFile(this.journalFile(name), "utf8")) } catch { return null }
  }

  async saveJournal(entry) {
    await atomicWrite(this.journalFile(entry.name), JSON.stringify(entry, null, 2) + "\n")
  }

  // One journal mutation at a time per rental, so a slow cost lookup can't overwrite a release or a reused name.
  async mutateJournal(name, change) {
    const previous = this.journalWrites.get(name) ?? Promise.resolve()
    const run = previous.catch(() => {}).then(async () => {
      const latest = await this.readJournal(name)
      if (!latest) return null
      const next = await change(latest)
      if (!next) return latest
      await this.saveJournal(next)
      return next
    })
    let tracked
    tracked = run.finally(() => { if (this.journalWrites.get(name) === tracked) this.journalWrites.delete(name) })
    this.journalWrites.set(name, tracked)
    return run
  }

  async journals() {
    let files = []
    try { files = await fsp.readdir(this.journalDir) } catch { return [] }
    const rows = []
    for (const file of files) {
      if (!file.endsWith(".json")) continue
      try { rows.push(JSON.parse(await fsp.readFile(path.join(this.journalDir, file), "utf8"))) } catch {}
    }
    return rows.sort((a, b) => String(b.createdAt).localeCompare(String(a.createdAt)))
  }

  async status() {
    const state = this.session()
    const rows = await this.journals()
    return {
      ok: true,
      signedIn: state.signedIn,
      ...(state.expires ? { expiresAt: new Date(state.expires).toISOString(), expiresLabel: dateLabel(state.expires) } : {}),
      ...(state.expired ? { expired: true } : {}),
      ...(state.signedIn ? {} : { message: state.expired ? "DeviceRouter's sign-in has ended. Open Unbound, Settings, Connections, DeviceRouter and sign in again." : SIGNED_OUT }),
      active: rows.filter((row) => !row.released).map((row) => ({ name: row.name, createdAt: row.createdAt, deadlineAt: row.deadlineAt, minutes: row.minutes, maxUsd: row.maxUsd, vendor: row.vendor, device: row.device })),
      recent: rows.filter((row) => row.released).slice(0, 10).map((row) => ({ name: row.name, releasedAt: row.releasedAt, reason: row.releaseReason, charge: row.charge, releaseConfirmed: row.releaseConfirmed ?? null, closedBy: row.closedBy ?? null })),
    }
  }

  async list(input = {}) {
    const missing = this.loginCheck()
    if (missing) return missing
    const result = await this.offers(input)
    const parsed = this.parseJson(result)
    if (result.code !== 0 || !parsed?.success) return this.classify(result, "DeviceRouter couldn't list devices.")
    const rows = Array.isArray(parsed.data) ? parsed.data : Array.isArray(parsed.data?.vendors) ? parsed.data.vendors : []
    const devices = rows.map((row) => ({
      platform: row.platform, device: row.device, name: row.deviceName ?? row.name ?? row.device, os: row.os, vendor: row.vendor,
      usdPerMinute: row.usdPerMinute ?? (row.usdMicrosPerMinute ? Number(row.usdMicrosPerMinute) / 1e6 : undefined),
      needs: row.needs ?? [], available: row.available,
    }))
    return { ok: true, devices, elapsedMs: result.elapsedMs }
  }

  async rent(input, call) {
    if (this.signingOut) return { ok: false, status: "signed_out", message: "DeviceRouter is signing out. Try again after sign-out finishes." }
    const missing = this.loginCheck()
    if (missing) return missing
    const name = input?.name
    const reserve = typeof name === "string" && NAME.test(name)
    if (reserve && this.pendingNames.has(name)) {
      return { ok: false, status: "already_renting", message: `${name} is already being rented by another conversation. Wait for it to finish or use another name.` }
    }
    if (reserve && this.releasing.has(name)) {
      return { ok: false, status: "already_renting", message: `${name} is still being returned. Wait for release to finish or use another name.` }
    }
    const token = {}
    if (reserve) this.pendingNames.set(name, token)
    const controller = new AbortController()
    const onAbort = () => controller.abort()
    call?.signal?.addEventListener("abort", onAbort, { once: true })
    if (call?.signal?.aborted) controller.abort()
    const lease = { controller, operation: null, sessionID: call?.sessionID ?? null }
    this.pendingRents.add(lease)
    lease.operation = this.rentWithLease(input, call, controller.signal).finally(() => {
      call?.signal?.removeEventListener("abort", onAbort)
      this.pendingRents.delete(lease)
      if (reserve && this.pendingNames.get(name) === token) this.pendingNames.delete(name)
    })
    return lease.operation
  }

  async rentWithLease(input, call, signal) {
    const missing = this.loginCheck()
    if (missing) return missing
    const name = input.name
    if (typeof name !== "string" || !NAME.test(name)) return { ok: false, status: "error", message: "Give this job a name of 1 to 64 letters, numbers, dots, dashes or underscores." }
    const existing = await this.readJournal(name)
    if (existing && !existing.released) return { ok: false, status: "already_rented", message: `${name} already has a rented device. Release it first or use another name.`, rental: { name, deadlineAt: existing.deadlineAt } }
    const platform = input.platform ?? "ios"
    if (!["ios", "android", "harmonyos"].includes(platform)) return { ok: false, status: "error", message: "Platform must be ios, android or harmonyos." }
    const minutes = Number(input.minutes)
    if (!Number.isInteger(minutes) || minutes < 5 || minutes > 1440) return { ok: false, status: "error", message: "minutes must be a whole number from 5 to 1440. The cloud service requires at least 5 minutes." }
    const maxUsd = Number(input.max_usd)
    if (!Number.isFinite(maxUsd) || maxUsd <= 0 || maxUsd > 100000 || !/^\d+(\.\d{1,6})?$/.test(String(input.max_usd))) return { ok: false, status: "error", message: "max_usd must be a positive amount in dollars with at most six decimal places. Rent only after the owner has agreed to this cap." }
    const args = ["connect", "cloud", "--platform", platform, "--max-minutes", String(minutes), "--max-usd", String(input.max_usd), "--session", name, "--json"]
    if (input.vendor) args.push("--vendor", String(input.vendor))
    if (input.device) args.push("--device", String(input.device))
    if (input.os) args.push("--os", String(input.os))
    if (Array.isArray(input.needs) && input.needs.length) args.push("--needs", input.needs.map(String).join(","))
    else if (typeof input.needs === "string" && input.needs) args.push("--needs", input.needs)
    const startedAt = Date.now()
    const result = await this.cli(args, { timeoutMs: 330000, signal })
    const parsed = this.parseJson(result)
    if (result.code !== 0 || !parsed?.success) {
      const failure = this.classify(result, "DeviceRouter couldn't rent a device.")
      if (result.timedOut || signal.aborted) {
        const cleanup = await this.cli(["disconnect", "--session", name, "--json"], { timeoutMs: 20000 }).catch(() => null)
        const cleanupParsed = cleanup ? this.parseJson(cleanup) : null
        const cleaned = cleanup?.code === 0 && cleanupParsed?.success && cleanupParsed?.data?.released === true
        if (!cleaned) {
          // The cloud may have created a device before the command failed; keep a journal so it can be returned.
          const createdAt = new Date(startedAt).toISOString()
          const deadlineAt = new Date(startedAt + minutes * 60000).toISOString()
          const entry = {
            name, cloudSessionId: cleanupParsed?.data?.cloudSessionId ?? null, platform,
            vendor: input.vendor ?? null, device: input.device ?? null, os: input.os ?? null,
            minutes, maxUsd: Number(input.max_usd), createdAt, deadlineAt,
            ownerSessionID: call?.sessionID ?? null, bootId: this.bootId ?? null, released: false,
            creationUnconfirmed: true, releasePending: { reason: "creation_unconfirmed", at: new Date().toISOString() },
            readyElapsedMs: null, timings: null,
          }
          await this.saveJournal(entry)
          await this.startWatchdog()
          return {
            ...failure,
            rental: { name, createdAt, deadlineAt, creationUnconfirmed: true },
            message: `${failure.message} DeviceRouter may still be creating ${name}; it stays tracked until ${deadlineAt}, and release or the watchdog retries it.`,
          }
        }
      }
      return failure
    }
    const data = parsed.data ?? {}
    const deadline = data.deadlineAt || data.expiresAt || new Date(Date.now() + minutes * 60000).toISOString()
    const entry = {
      name, cloudSessionId: data.cloudSessionId, platform, vendor: data.vendor ?? input.vendor ?? null,
      device: data.grantedDevice?.model ?? input.device ?? null, os: data.grantedDevice?.osVersion ?? input.os ?? null,
      minutes, maxUsd: Number(input.max_usd), createdAt: new Date().toISOString(), deadlineAt: deadline,
      ownerSessionID: call?.sessionID ?? null, bootId: this.bootId ?? null, released: false,
      readyElapsedMs: data.readyElapsedMs ?? null, timings: data.timings ?? null,
    }
    await this.saveJournal(entry)
    await this.startWatchdog()
    return {
      ok: true, name, cloudSessionId: entry.cloudSessionId, platform, vendor: entry.vendor, device: entry.device, os: entry.os,
      minutes, maxUsd: entry.maxUsd, deadlineAt: entry.deadlineAt, readyElapsedMs: entry.readyElapsedMs, timings: entry.timings,
      message: "Device rented. Install a simulator app with device_router_device action install, then act on it. Always release it with device_router action release when finished; the device is also returned at the deadline, when this turn ends, or if the server stops.",
    }
  }

  async startWatchdog({ recovery = false, boots = [] } = {}) {
    if (this.options.watchdog === false) return
    const cliPath = await this.ensureRuntime().catch(() => this.cliPath)
    if (!cliPath) return
    const config = JSON.stringify({ cloudBaseUrl: this.cloudBase })
    const bootArg = recovery
      ? "recovery:" + JSON.stringify({ current: String(this.bootId ?? ""), boots: boots.map(String) })
      : String(this.bootId ?? "")
    try {
      const child = spawn(this.node, [WATCHDOG, this.stateDir, String(process.pid), cliPath, config, bootArg], { env: this.env, detached: true, stdio: "ignore" })
      child.unref()
    } catch {}
  }

  async release(name, reason = "requested") {
    if (!NAME.test(name)) return { ok: false, status: "error", message: "A rental name can use letters, numbers, dots, dashes and underscores (1 to 64 characters)." }
    const entry = await this.readJournal(name)
    const identity = entry ? `${entry.createdAt}|${entry.bootId ?? ""}|${entry.cloudSessionId ?? ""}` : null
    const active = this.releasing.get(name)
    if (active) {
      if (active.identity === identity) return active.task
      // The name was reused: wait for the older rental's release, then return the current one.
      return active.task.catch(() => {}).then(() => this.release(name, reason))
    }
    const task = this.releaseNow(name, reason).finally(() => {
      if (this.releasing.get(name)?.task === task) this.releasing.delete(name)
    })
    this.releasing.set(name, { identity, task })
    return task
  }

  deadlineMs(entry) {
    const deadline = Date.parse(entry?.deadlineAt)
    if (Number.isFinite(deadline)) return deadline
    const created = Date.parse(entry?.createdAt)
    if (Number.isFinite(created)) return created + (Number(entry?.minutes) || 5) * 60000
    return null
  }

  pastDeadline(entry, now = Date.now()) {
    const deadline = this.deadlineMs(entry)
    return deadline !== null && now >= deadline
  }

  goneMatches(entry, result, parsed) {
    const error = parsed?.error
    const text = [error?.message, error?.hint, error?.code, result?.stderr, result?.stdout]
      .filter((value) => typeof value === "string").join(" ")
    const escape = (value) => value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
    const mentions = (value) => typeof value === "string" && value.length > 0 &&
      new RegExp(`(?<![A-Za-z0-9_.-])${escape(value)}(?![A-Za-z0-9_-])(?!\\.[A-Za-z0-9_-])`).test(text)
    return /not found|no active|no connection|no remote/i.test(text) && (mentions(entry.name) || mentions(entry.cloudSessionId))
  }

  sameRental(entry, latest) {
    return Boolean(entry && latest) && latest.createdAt === entry.createdAt &&
      (latest.bootId ?? "") === (entry.bootId ?? "") &&
      (latest.cloudSessionId ?? null) === (entry.cloudSessionId ?? null)
  }

  async finishEntry(entry, reason, { charge = null, confirmed = true, closedBy = "confirmed", cloudSessionId } = {}) {
    const done = await this.mutateJournal(entry.name, (latest) => {
      if (latest.released) return null
      // Only close the exact rental the result came from; another conversation may have reused the name.
      if (!this.sameRental(entry, latest)) return null
      const { releasePending: _pending, ...base } = latest
      const fields = {
        released: true, releasedAt: new Date().toISOString(), releaseReason: reason,
        releaseConfirmed: confirmed, closedBy, charge: charge ?? latest.charge ?? entry.charge ?? null,
      }
      if (cloudSessionId) fields.cloudSessionId = cloudSessionId
      return { ...base, ...fields }
    })
    if (done) return done
    const fallback = {
      ...entry, released: true, releasedAt: new Date().toISOString(), releaseReason: reason,
      releaseConfirmed: confirmed, closedBy, charge: charge ?? entry.charge ?? null,
    }
    if (cloudSessionId) fallback.cloudSessionId = cloudSessionId
    return fallback
  }

  async applyDisconnectAll(result) {
    const parsed = this.parseJson(result)
    const sessions = Array.isArray(parsed?.data?.sessions) ? parsed.data.sessions : []
    for (const item of sessions) {
      if (!item || typeof item !== "object" || item.released !== true || typeof item.session !== "string") continue
      const entry = await this.readJournal(item.session)
      if (!entry || entry.released) continue
      const cloudSessionId = item.cloudSessionId ?? entry.cloudSessionId
      let charge = item.charge ?? null
      if (!charge && cloudSessionId) charge = await this.readCost(cloudSessionId)
      await this.finishEntry(entry, entry.releaseReason ?? "signed_out", { charge, confirmed: true, closedBy: "disconnect_all", cloudSessionId })
    }
    return sessions
  }

  async releaseNow(name, reason) {
    const entry = await this.readJournal(name)
    if (!entry) return { ok: false, status: "unknown_rental", message: `No rented device named ${name}.` }
    if (entry.released) return { ok: true, name, alreadyReleased: true, charge: entry.charge, releasedAt: entry.releasedAt, reason: entry.releaseReason }
    let last = null
    let unconfirmed = null
    for (let attempt = 0; attempt < 2; attempt++) {
      // Stop if the watchdog closed this rental or the name now belongs to another one.
      const current = await this.readJournal(name)
      if (!current || current.released || !this.sameRental(entry, current)) break
      const result = await this.cli(["disconnect", "--session", name, "--json"], { timeoutMs: 150000 })
      last = result
      const parsed = this.parseJson(result)
      const data = parsed?.data
      if (result.code === 0 && parsed?.success && data?.released === true) {
        let charge = data.charge ?? null
        const cloudSessionId = data.cloudSessionId ?? entry.cloudSessionId
        if (!charge && cloudSessionId) charge = await this.readCost(cloudSessionId)
        const done = await this.finishEntry(entry, reason, { charge, confirmed: true, closedBy: "confirmed", cloudSessionId })
        return { ok: true, name, cloudSessionId: done.cloudSessionId, charge: done.charge, releasedAt: done.releasedAt, elapsedMs: result.elapsedMs }
      }
      if (result.code !== 0 || parsed?.success === false) {
        const error = parsed?.error ?? {}
        if (this.goneMatches(entry, result, parsed)) {
          const done = await this.finishEntry(entry, reason, {
            charge: data?.charge ?? entry.charge ?? null, confirmed: false, closedBy: "cli_gone", cloudSessionId: data?.cloudSessionId,
          })
          return { ok: true, name, releasedAt: done.releasedAt, charge: done.charge, releaseConfirmed: false, closedBy: "cli_gone",
            note: `The command line reported no remaining connection for ${name}.` }
        }
        unconfirmed = { ...this.classify(result, "DeviceRouter couldn't return the device."), name }
        if (attempt === 0 && (error.retryable || result.timedOut)) { await slack(1000); continue }
        break
      }
      if (result.code === 0 && parsed?.success && data?.released === false) {
        unconfirmed = { ok: false, status: "release_pending",
          message: "DeviceRouter hasn't confirmed that the device stopped yet.",
          ...(data?.cloudSessionId ? { cloudSessionId: data.cloudSessionId } : {}) }
        if (attempt === 0) { await slack(1000); continue }
        break
      }
      if (result.code === 0 && parsed?.success) {
        // The CLI knows no active local connection for this name; that is not a confirmation from DeviceRouter.
        unconfirmed = { ok: false, status: "release_unconfirmed",
          message: `The command line reports no active connection for ${name}, but DeviceRouter hasn't confirmed that the device stopped.`,
          ...(data?.cloudSessionId ? { cloudSessionId: data.cloudSessionId } : {}) }
        if (attempt === 0) { await slack(1000); continue }
        break
      }
      await slack(1000)
    }
    const current = await this.readJournal(name)
    if (current?.released) return { ok: true, name, alreadyReleased: true, charge: current.charge, releasedAt: current.releasedAt, reason: current.releaseReason }
    if (this.pastDeadline(entry)) {
      const data = last ? this.parseJson(last)?.data : null
      const done = await this.finishEntry(entry, reason, {
        charge: data?.charge ?? entry.charge ?? null, confirmed: false, closedBy: "deadline", cloudSessionId: data?.cloudSessionId,
      })
      return { ok: true, name, releasedAt: done.releasedAt, charge: done.charge, releaseConfirmed: false, closedBy: "deadline",
        deadlineAt: entry.deadlineAt,
        message: `Deadline ${entry.deadlineAt} has passed; the rental is marked returned without confirmation from DeviceRouter.` }
    }
    await this.mutateJournal(name, (latest) => {
      if (latest.released) return null
      if (latest.cloudSessionId !== entry.cloudSessionId || latest.createdAt !== entry.createdAt || (latest.bootId ?? "") !== (entry.bootId ?? "")) return null
      return { ...latest, releasePending: { reason, at: new Date().toISOString() } }
    }).catch(() => {})
    return {
      ok: false, status: unconfirmed?.status === "release_pending" ? "release_pending" : "release_unconfirmed", name,
      deadlineAt: entry.deadlineAt,
      ...(entry.cloudSessionId ? { cloudSessionId: entry.cloudSessionId } : {}),
      message: `${unconfirmed?.message ?? "DeviceRouter didn't confirm that the device stopped."} The rental is still open until ${entry.deadlineAt}. Try release again; it is retried automatically.`,
      ...(unconfirmed?.code ? { code: unconfirmed.code } : {}),
      ...(unconfirmed?.hint ? { hint: unconfirmed.hint } : {}),
      ...(unconfirmed?.details ? { details: unconfirmed.details } : {}),
    }
  }

  async readCost(sessionId) {
    if (!sessionId) return null
    const result = await this.cli(["connection", "cost", sessionId, "--json"], { timeoutMs: 30000 })
    const parsed = this.parseJson(result)
    return parsed?.success ? parsed.data?.charge ?? null : null
  }

  async cost(input = {}) {
    const name = input.name
    if (name) {
      const entry = await this.readJournal(name)
      if (!entry) return { ok: false, status: "unknown_rental", message: `No rented device named ${name}.` }
      if (entry.cloudSessionId) {
        const charge = await this.readCost(entry.cloudSessionId)
        if (charge) await this.mutateJournal(name, (latest) => {
          if (latest.cloudSessionId !== entry.cloudSessionId || latest.createdAt !== entry.createdAt || (latest.bootId ?? "") !== (entry.bootId ?? "")) return null
          if (JSON.stringify(latest.charge) === JSON.stringify(charge)) return null
          return { ...latest, charge }
        })
        const latest = (await this.readJournal(name)) ?? entry
        return { ok: true, name, released: !!latest.released, charge: charge ?? latest.charge ?? entry.charge ?? null, cloudSessionId: entry.cloudSessionId }
      }
      return { ok: true, name, released: !!entry.released, charge: entry.charge ?? null }
    }
    const rows = await this.journals()
    return { ok: true, rentals: rows.map((row) => ({ name: row.name, released: !!row.released, deadlineAt: row.deadlineAt, charge: row.charge ?? null, cloudSessionId: row.cloudSessionId ?? null })) }
  }

  async device(input, ctxDirectory) {
    const name = input.name
    if (typeof name !== "string" || !NAME.test(name)) return { ok: false, status: "error", message: "Name the rented device with name." }
    const entry = await this.readJournal(name)
    if (!entry) return { ok: false, status: "unknown_rental", message: `No rented device named ${name}. Rent one first with device_router action rent.` }
    if (entry.released) return { ok: false, status: "released", message: `${name} was already returned. Rent a new device to continue.` }
    const action = input.action
    const session = ["--session", name]
    const settle = input.settle === false ? [] : ["--settle"]
    let args, timeoutMs = 60000, json = false
    switch (action) {
      case "install": {
        if (!input.path || typeof input.path !== "string") return { ok: false, status: "error", message: "install needs the path to a simulator .app build." }
        const build = path.resolve(ctxDirectory || process.cwd(), input.path)
        try { await fsp.access(build) } catch { return { ok: false, status: "error", message: `The build wasn't found at ${build}.` } }
        args = ["install", ...(input.app ? [String(input.app)] : []), build, ...session, "--json"]
        timeoutMs = 220000; json = true
        break
      }
      case "open": {
        if (!input.app && !input.url) return { ok: false, status: "error", message: "open needs the app bundle id (or a URL)." }
        args = ["open", String(input.app ?? input.url), ...(input.app && input.url ? [String(input.url)] : []), ...session]
        if (input.timeout_ms) args.push("--timeout", String(Number(input.timeout_ms)))
        timeoutMs = 160000
        break
      }
      case "snapshot": args = ["snapshot", "-i", ...session]; break
      case "screenshot": {
        const out = input.path ? path.resolve(ctxDirectory || process.cwd(), input.path) : path.join(this.shotsDir, `${name}-${Date.now()}.png`)
        await fsp.mkdir(path.dirname(out), { recursive: true })
        args = ["screenshot", out, ...session]
        const result = await this.cli(args, { timeoutMs: 60000 })
        const parsed = this.parseJson(result)
        if (result.code !== 0 || parsed?.success === false) return this.classify(result, "DeviceRouter couldn't take a screenshot.")
        return { ok: true, name, path: out, elapsedMs: result.elapsedMs, text: tail(result.stdout.trim(), 400) }
      }
      case "press": {
        if (!input.target) return { ok: false, status: "error", message: "press needs a snapshot ref or selector in target." }
        args = ["press", String(input.target), ...settle, ...session]; break
      }
      case "fill": {
        if (!input.target || typeof input.text !== "string") return { ok: false, status: "error", message: "fill needs a snapshot ref or selector in target and text to enter." }
        args = ["fill", String(input.target), input.text, ...settle, ...session]; break
      }
      case "type": {
        if (typeof input.text !== "string") return { ok: false, status: "error", message: "type needs text to enter." }
        args = ["type", input.text, ...session]; break
      }
      case "scroll": {
        const direction = input.direction ?? "down"
        args = ["scroll", String(direction), ...(input.amount !== undefined ? [String(input.amount)] : []), ...(input.until ? ["--until", String(input.until)] : []), ...settle, ...session]; break
      }
      case "orientation": {
        if (!input.value) return { ok: false, status: "error", message: "orientation needs value: portrait, landscape-left, landscape-right or portrait-upside-down." }
        args = ["orientation", String(input.value), ...session]; break
      }
      case "fold": {
        if (!input.pose) return { ok: false, status: "error", message: "fold needs pose: closed, half-open or open." }
        args = ["fold", String(input.pose), ...session]; break
      }
      case "close": args = ["close", ...session]; break
      default: return { ok: false, status: "error", message: "action must be install, open, snapshot, screenshot, press, fill, type, scroll, orientation, fold or close." }
    }
    const result = await this.cli(args, { timeoutMs, signal: input.signal })
    if (json) {
      const parsed = this.parseJson(result)
      if (result.code === 0 && parsed?.success) return { ok: true, name, ...(parsed.data ?? {}), elapsedMs: result.elapsedMs }
      return { ...this.classify(result, "DeviceRouter couldn't run " + action + "."), name }
    }
    if (result.code === 0) {
      const parsed = this.parseJson(result)
      return { ok: true, name, elapsedMs: result.elapsedMs, text: (result.stdout || "").trim().slice(-12000) }
    }
    // Some failures arrive as JSON even without --json.
    const parsed = this.parseJson(result)
    if (parsed?.error) return { ...this.classify(result), name, action }
    const message = (result.stderr || result.stdout || "DeviceRouter couldn't run " + action + ".").trim().slice(0, 1200)
    return { ok: false, status: "error", message, name, action, elapsedMs: result.elapsedMs, ...(result.timedOut ? { timedOut: true } : {}) }
  }

  // MARK: Cleanup

  async releaseSession(sessionID, reason = "session_ended") {
    if (!sessionID) return
    const pending = [...this.pendingRents].filter((lease) => lease.sessionID === sessionID)
    for (const lease of pending) lease.controller.abort()
    await Promise.allSettled(pending.map((lease) => lease.operation ?? Promise.resolve()))
    const rows = (await this.journals()).filter((row) => !row.released && row.ownerSessionID === sessionID)
    for (const row of rows) await this.release(row.name, reason).catch(() => {})
  }

  async signOut() {
    if (this.signingOut) return this.signingOut
    this.signingOut = (async () => {
      this.loginEpoch++
      this.loginAbort?.abort()
      this.loginAbort = null
      const pending = [...this.pendingRents]
      for (const lease of pending) lease.controller.abort()
      await Promise.allSettled(pending.map((lease) => lease.operation ?? Promise.resolve()))
      const rows = (await this.journals()).filter((row) => !row.released)
      const closedByDeadline = []
      for (const row of rows) {
        const released = await this.release(row.name, "signed_out").catch(() => null)
        if (released?.ok && released.closedBy === "deadline") closedByDeadline.push({ name: row.name, deadlineAt: row.deadlineAt })
      }
      // Release anything the journal doesn't know about, then revoke the login.
      if (rows.length > 0 || fs.existsSync(this.agentState) || fs.existsSync(path.join(this.stateDir, "cloud-connections"))) {
        const result = await this.cli(["disconnect", "--all", "--json"], { timeoutMs: 150000 }).catch((error) => ({ code: 1, stdout: "", stderr: String(error?.message || error) }))
        await this.applyDisconnectAll(result).catch(() => {})
      }
      let outcome = null
      try {
        const result = await this.cli(["auth", "logout", "--json"], { timeoutMs: 30000 })
        outcome = this.parseJson(result)
      } catch {}
      await fsp.rm(this.sessionFile, { force: true }).catch(() => {})
      await fsp.rm(this.sessionFile + ".lock", { recursive: true, force: true }).catch(() => {})
      // Only close what DeviceRouter confirmed or what is past its deadline. Anything else stays open and visible.
      const remaining = (await this.journals()).filter((row) => !row.released)
      const open = []
      for (const row of remaining) {
        if (this.pastDeadline(row)) {
          const done = await this.finishEntry(row, row.releaseReason ?? "signed_out", {
            charge: row.charge ?? null, confirmed: false, closedBy: "deadline",
          })
          if (!closedByDeadline.some((item) => item.name === done.name)) closedByDeadline.push({ name: done.name, deadlineAt: done.deadlineAt })
        } else {
          open.push({ name: row.name, deadlineAt: row.deadlineAt, cloudSessionId: row.cloudSessionId ?? null })
        }
      }
      return {
        logout: outcome, open, closedByDeadline,
        ...(open.length > 0 ? { message: `Signed out, but ${open.length} rental${open.length === 1 ? " is" : "s are"} still open until ${open.map((row) => `${row.name} at ${row.deadlineAt}`).join(", ")}. DeviceRouter hasn't confirmed the device stopped; release or wait for the deadline.` } : {}),
      }
    })().finally(() => { this.signingOut = null })
    return this.signingOut
  }

  async sweepOnStartup() {
    const rows = await this.journals()
    const stale = rows.filter((row) => !row.released && row.bootId !== this.bootId)
    const hasState = fs.existsSync(path.join(this.stateDir, "cloud-connections")) || fs.existsSync(this.agentState) || stale.length > 0
    if (!hasState) return
    for (const row of stale) await this.release(row.name, "server_restarted").catch(() => {})
    if (stale.length > 0 || fs.existsSync(this.agentState) || fs.existsSync(path.join(this.stateDir, "cloud-connections"))) {
      const result = await this.cli(["disconnect", "--all", "--json"], { timeoutMs: 150000 }).catch(() => null)
      if (result) await this.applyDisconnectAll(result).catch(() => {})
    }
    const leftover = (await this.journals()).filter((row) => !row.released && row.bootId !== this.bootId)
    const staleBoots = [...new Set(leftover.map((row) => String(row.bootId ?? "")))]
    if (staleBoots.length > 0) await this.startWatchdog({ recovery: true, boots: staleBoots })
  }

  async refreshCredential(credential) {
    const state = this.session()
    if (!state.signedIn) throw new Error("DeviceRouter's sign-in has ended. Sign in again under Settings, Connections, DeviceRouter.")
    return { ...credential, type: "oauth", methodID: METHOD_ID, access: credential.access || "agent-device-cli-session", refresh: credential.refresh ?? "", expires: state.expires }
  }
}

function tail(text, max) {
  const value = String(text || "").trim()
  return value.length > max ? value.slice(-max) : value
}
