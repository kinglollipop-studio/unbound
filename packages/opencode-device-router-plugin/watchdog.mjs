// Independent watchdog for rented DeviceRouter devices.
// It returns a device when its deadline passes or the OpenCode server that rented it exits.
import { spawn } from "node:child_process"
import fsp from "node:fs/promises"
import path from "node:path"

const [stateDir, parentArg, cliPath, configJson, bootArg] = process.argv.slice(2)
const parentPid = Number(parentArg)
const rawBoot = typeof bootArg === "string" ? bootArg : ""
let recoveryBoot = null
let recoveryBoots = new Set()
if (rawBoot.startsWith("recovery:")) {
  try {
    const spec = JSON.parse(rawBoot.slice("recovery:".length))
    if (spec && typeof spec.current === "string" && Array.isArray(spec.boots)) {
      recoveryBoot = spec.current
      recoveryBoots = new Set(spec.boots.map(String))
    }
  } catch {}
}
const originBootId = recoveryBoot === null ? rawBoot : ""
const config = (() => { try { return JSON.parse(configJson || "{}") } catch { return {} } })()
const journalDir = path.join(stateDir, "rentals")
const safe = (value) => value.replace(/[^A-Za-z0-9_.-]/g, "-")
const lockName = recoveryBoot !== null
  ? "watchdog-recovery-" + safe(recoveryBoot) + ".lock"
  : originBootId ? "watchdog-" + safe(originBootId) + ".lock" : "watchdog.lock"
const lock = path.join(stateDir, lockName)
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))
const waits = new Map()

function alive(pid) {
  if (!Number.isFinite(pid) || pid <= 0) return false
  try { process.kill(pid, 0); return true } catch (error) { return error?.code === "EPERM" }
}

function deadlineMs(entry) {
  const deadline = Date.parse(entry?.deadlineAt)
  if (Number.isFinite(deadline)) return deadline
  const created = Date.parse(entry?.createdAt)
  if (Number.isFinite(created)) return created + (Number(entry?.minutes) || 5) * 60000
  return null
}

function goneMatches(entry, result, parsed) {
  const error = parsed?.error
  const text = [error?.message, error?.hint, error?.code, result?.stderr, result?.stdout]
    .filter((value) => typeof value === "string").join(" ")
  const escape = (value) => value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
  const mentions = (value) => typeof value === "string" && value.length > 0 &&
    new RegExp(`(?<![A-Za-z0-9_.-])${escape(value)}(?![A-Za-z0-9_-])(?!\\.[A-Za-z0-9_-])`).test(text)
  return /not found|no active|no connection|no remote/i.test(text) && (mentions(entry.name) || mentions(entry.cloudSessionId))
}

async function acquire() {
  for (let tries = 0; tries < 60; tries++) {
    try {
      await fsp.mkdir(lock, { recursive: false, mode: 0o700 })
      await fsp.writeFile(path.join(lock, "pid"), String(process.pid), { mode: 0o600 })
      return true
    } catch (error) {
      if (error?.code !== "EEXIST") return false
      let other = NaN
      try { other = Number(await fsp.readFile(path.join(lock, "pid"), "utf8")) } catch {}
      if (alive(other) && other !== process.pid) { await sleep(200); continue }
      await fsp.rm(lock, { recursive: true, force: true }).catch(() => {})
    }
  }
  return false
}

async function atomicWrite(file, contents) {
  const temp = file + ".tmp-" + process.pid + "-" + Date.now()
  await fsp.writeFile(temp, contents, { mode: 0o600 })
  await fsp.rename(temp, file)
}

function runCli(args, timeoutMs) {
  return new Promise((resolve) => {
    const env = { ...process.env, ...(config.cloudBaseUrl ? { AGENT_DEVICE_CLOUD_BASE_URL: config.cloudBaseUrl } : {}) }
    if (config.cloudBaseUrl && !String(config.cloudBaseUrl).startsWith("https:")) env.AGENT_DEVICE_ALLOW_INSECURE_TRANSPORT = "1"
    let child
    try { child = spawn(process.execPath, [cliPath, ...args], { env, stdio: ["ignore", "pipe", "pipe"] }) }
    catch (error) { resolve({ code: 1, stdout: "", stderr: String(error) }); return }
    let stdout = "", stderr = ""
    const finish = (code) => { clearTimeout(timer); resolve({ code: typeof code === "number" ? code : 1, stdout, stderr }) }
    const timer = setTimeout(() => { try { child.kill("SIGTERM") } catch {} ; setTimeout(() => { try { child.kill("SIGKILL") } catch {} }, 3000).unref?.() }, timeoutMs)
    child.stdout.on("data", (c) => { stdout = (stdout + c).slice(-2 * 1024 * 1024) })
    child.stderr.on("data", (c) => { stderr = (stderr + c).slice(-2 * 1024 * 1024) })
    child.on("error", () => finish(1))
    child.on("close", (code) => finish(code))
  })
}

async function readJournal(file) {
  try { return JSON.parse(await fsp.readFile(file, "utf8")) } catch { return null }
}

async function close(file, entry, reason, fields) {
  // Preserve a release written by the server or a replacement rental with the same name.
  const latest = await readJournal(file)
  if (!latest || latest.released) return
  if (latest.createdAt !== entry.createdAt || latest.cloudSessionId !== entry.cloudSessionId ||
      (latest.bootId ?? "") !== (entry.bootId ?? "")) return
  const next = { ...latest, released: true, releasedAt: new Date().toISOString(), releaseReason: reason, ...fields }
  await atomicWrite(file, JSON.stringify(next, null, 2) + "\n")
}

async function tick() {
  let files = []
  try { files = (await fsp.readdir(journalDir)).filter((file) => file.endsWith(".json")) } catch { return 0 }
  const now = Date.now()
  const parentAlive = alive(parentPid)
  let active = 0
  for (const file of files) {
    const full = path.join(journalDir, file)
    const entry = await readJournal(full)
    if (!entry || entry.released) continue
    const owned = recoveryBoot !== null
      ? recoveryBoots.has(String(entry.bootId ?? ""))
      : (!originBootId || !entry.bootId || entry.bootId === originBootId)
    if (!owned) continue
    active++
    const pendingRelease = Boolean(entry.releasePending)
    const orphaned = recoveryBoot !== null || !parentAlive || pendingRelease
    const deadline = deadlineMs(entry)
    const past = deadline !== null && now >= deadline
    const due = orphaned ? now : (deadline !== null ? deadline + 5000 : now)
    if (!orphaned && now < due && !past) continue
    if (!past && (waits.get(full) ?? 0) > now) continue
    const result = await runCli(["disconnect", "--session", entry.name, "--json"], 145000)
    let parsed = null
    try { parsed = JSON.parse(result.stdout.trim()) } catch {}
    const data = parsed?.data
    let reason = "deadline"
    if (!parentAlive) reason = "server_stopped"
    else if (!past) reason = recoveryBoot !== null ? "server_restarted" : (entry.releasePending?.reason || "release_retry")
    if (result.code === 0 && parsed?.success && data?.released === true) {
      const fields = { releaseConfirmed: true, closedBy: "confirmed", charge: data.charge ?? null }
      if (data.cloudSessionId) fields.cloudSessionId = data.cloudSessionId
      await close(full, entry, reason, fields)
      waits.delete(full)
    } else if ((result.code !== 0 || parsed?.success === false) && goneMatches(entry, result, parsed)) {
      await close(full, entry, reason, { releaseConfirmed: false, closedBy: "cli_gone", charge: data?.charge ?? null })
      waits.delete(full)
    } else if (past) {
      const fields = { releaseConfirmed: false, closedBy: "deadline", charge: data?.charge ?? entry.charge ?? null }
      if (data?.cloudSessionId) fields.cloudSessionId = data.cloudSessionId
      await close(full, entry, reason, fields)
      waits.delete(full)
    } else {
      waits.set(full, Date.now() + 5000)
    }
  }
  return active
}

if (await acquire()) {
  try {
    for (;;) {
      const active = await tick().catch(() => 0)
      if (!active) break
      await sleep(1500)
    }
  } finally {
    await fsp.rm(lock, { recursive: true, force: true }).catch(() => {})
  }
}
