// Google's own command line tool moves whole files by path, so their contents never pass through a model.
import { execFile } from "node:child_process"
import fs from "node:fs/promises"
import path from "node:path"
import { promisify } from "node:util"
import { dataFolder, hasSpace, shared } from "./files.mjs"

const run = promisify(execFile)
const builds = {
  "linux-x64": "linux", "linux-arm64": "linux_arm64", "darwin-arm64": "macos_silicon", "darwin-x64": "macos_intel",
}
const home = path.join(dataFolder, "google")
const quotaDay = new Intl.DateTimeFormat("en-US", { timeZone: "America/Los_Angeles", dateStyle: "short" })
const dailyLimit = "Google Drive's daily free requests are used up until the allowance resets."

/**
 * `kind` says what can be done about it. "missing": it is gone, or the owner lost access to it. "signIn", "busy",
 * "full" and "offline" pass, so a file can wait. "refused" is anything else Google said.
 */
export class DriveError extends Error {
  constructor(message, kind = "refused") { super(message); this.kind = kind }
}

/** One confirmed daily refusal pauses this Google client across all open conversations until the next quota day. */
export async function withinDailyQuota(clientID, work, now = Date.now()) {
  if (!clientID) return work()
  const days = shared.quotaDays ??= new Map()
  const day = quotaDay.format(now)
  if (days.get(clientID) === day) throw new DriveError(dailyLimit, "busy")
  try { return await work() }
  catch (error) {
    if (error.dailyQuota) days.set(clientID, day)
    throw error
  }
}

/** Reads the file Google offers after making a key, or the two values from its page. */
export function readClient(input) {
  let { client_id: id, client_secret: secret } = input ?? {}
  if (input?.file) {
    let file
    try { file = JSON.parse(input.file) } catch { throw new DriveError("That isn't the file Google gave you. It ends in .json.") }
    if (file?.web) throw new DriveError("This key is for a website. Make one for a desktop app.")
    id = file?.installed?.client_id
    secret = file?.installed?.client_secret
  }
  id = String(id ?? "").trim()
  secret = String(secret ?? "").trim()
  if (!/^[\w-]+\.apps\.googleusercontent\.com$/.test(id)) throw new DriveError("The client ID ends in .apps.googleusercontent.com. Copy it again from Google.")
  if (!/^[\w-]{10,200}$/.test(secret)) throw new DriveError("The client secret is missing or incomplete. Copy it again from Google.")
  return { id, secret }
}

const signInAgain = () => new DriveError("Google Drive needs the owner to sign in again: Settings, Connections, Google Drive.", "signIn")

/**
 * Google's access lasts an hour. OpenCode renews it only for its own connection to Google's server, and otherwise hands
 * out the old one. So this renews it for the tool, and keeps the result in memory only. `refused` is an access that
 * Google didn't take, whatever its time says.
 */
export async function access(credential, client, { refused, address = "https://oauth2.googleapis.com/token" } = {}) {
  const good = (token) => token?.access && token.access !== refused && (!token.expires || token.expires - Date.now() > 60_000)
  if (good(credential)) return credential.access
  const { refresh } = credential
  if (!refresh || !client) throw signInAgain()
  if (shared.renewed?.refresh === refresh && good(shared.renewed)) return shared.renewed.access
  // Conversations that need it at the same moment share one renewal.
  if (shared.renewing?.refresh !== refresh) {
    const work = renew(refresh, client, address).finally(() => { if (shared.renewing?.work === work) shared.renewing = undefined })
    shared.renewing = { refresh, work }
  }
  shared.renewed = { refresh, ...await shared.renewing.work }
  return shared.renewed.access
}

async function renew(refresh, client, address) {
  const response = await fetch(address, {
    method: "POST",
    body: new URLSearchParams({ grant_type: "refresh_token", refresh_token: refresh, client_id: client.id, client_secret: client.secret }),
    signal: AbortSignal.timeout(30_000),
  }).catch(() => undefined)
  const answer = await response?.json().catch(() => undefined)
  if (response?.ok && answer?.access_token) return { access: answer.access_token, expires: Date.now() + (answer.expires_in ?? 3600) * 1000 }
  // The owner took the access away, or the key is gone. Anything else passes.
  if (["invalid_grant", "invalid_client", "unauthorized_client", "deleted_client"].includes(answer?.error)) throw signInAgain()
  throw new DriveError("The Google sign-in can't be renewed right now.", "offline")
}

/** Downloads Google's tool from Google the first time it is needed. */
async function tool(custom) {
  if (custom) return custom
  const file = path.join(home, "gwscli")
  if (await fs.access(file, fs.constants.X_OK).then(() => true, () => false)) return file
  return shared.fetching ??= (async () => {
    const build = builds[`${process.platform}-${process.arch}`]
    if (!build) throw new DriveError("Google has no Drive tool for this computer.")
    const response = await fetch(`https://dl.google.com/workspace-cli/${build}/gwscli`).catch(() => undefined)
    if (!response?.ok) throw new DriveError("Google's Drive tool couldn't be downloaded. Try again later.", "offline")
    await fs.mkdir(home, { recursive: true, mode: 0o700 })
    const partial = `${file}.${process.pid}.partial`
    try {
      await fs.writeFile(partial, Buffer.from(await response.arrayBuffer()), { mode: 0o700 })
      await run(partial, ["version"], { timeout: 30_000, env: environment() })
      await fs.rename(partial, file)
    } finally {
      await fs.rm(partial, { force: true })
    }
    return file
  })().finally(() => { shared.fetching = undefined })
}

function environment(token) {
  const kept = ["PATH", "HOME", "TMPDIR", "HTTPS_PROXY", "https_proxy", "NO_PROXY", "no_proxy", "SSL_CERT_FILE", "SSL_CERT_DIR"]
  return {
    ...Object.fromEntries(kept.filter((name) => process.env[name]).map((name) => [name, process.env[name]])),
    GWSCLI_TELEMETRY_ENABLED: "false",
    ...(token ? { GWSCLI_OAUTH_TOKEN: token } : {}),
  }
}

function watchTransfer(child, flags, idleMs, stoppedFor) {
  if (!child?.pid || (!flags.filePath && !flags.destinationPath)) return
  // On Linux these counters include socket I/O as well as file I/O, even when the CLI
  // has already read the last upload chunk. Elsewhere we can observe download files only.
  const progress = process.platform === "linux"
    ? async () => (await fs.readFile(`/proc/${child.pid}/io`, "utf8")).match(/^([rw]char): \d+$/gm)?.join("\n")
    : flags.destinationPath && (async () => {
      const folder = path.dirname(flags.destinationPath)
      const files = await fs.readdir(folder)
      const sizes = await Promise.all(files.map((file) => fs.stat(path.join(folder, file)).then(({ size }) => size, () => 0)))
      return sizes.reduce((total, size) => total + size, 0)
    })
  if (!progress) return
  const destination = flags.destinationPath && path.dirname(flags.destinationPath)
  let last, changed = performance.now(), checking = false, stopped = false
  const timer = setInterval(async () => {
    if (checking) return
    checking = true
    try {
      if (destination && !await hasSpace(destination, 0)) {
        if (!stopped && child.kill("SIGKILL")) stoppedFor("disk")
        return
      }
      const current = await progress()
      if (stopped || current === undefined) return
      const now = performance.now()
      if (current !== last) { last = current; changed = now }
      else if (now - changed >= idleMs && child.kill("SIGKILL")) stoppedFor("stalled")
    } catch {
      // A child can exit between samples. An unreadable counter doesn't prove a stall.
    } finally { checking = false }
  }, Math.min(destination ? 250 : 5_000, idleMs / 4))
  timer.unref()
  return () => { stopped = true; clearInterval(timer) }
}

/** Runs one Drive command and returns what Google answered. */
export async function drive(command, flags, { token, signal, cli, idleMs = 5 * 60_000 }) {
  const args = ["drive", command, ...Object.entries(flags)
    .filter(([, value]) => value !== undefined && value !== false)
    .map(([name, value]) => (value === true ? `--${name}` : `--${name}=${value}`))]
  const file = await tool(cli)
  const pending = run(file, args, { env: environment(token), signal, maxBuffer: 16 * 1024 * 1024 })
  let interruption
  const stop = watchTransfer(pending.child, flags, idleMs, (kind) => { interruption = kind })
  let output
  try {
    output = await pending
  } catch (error) {
    if (signal?.aborted) throw new DriveError("Stopped before Google Drive finished.", "stopped")
    if (interruption === "disk") throw new DriveError("The download stopped because this computer is running out of free space.", "disk")
    if (interruption === "stalled") {
      console.warn("[Google Drive]", JSON.stringify({ command, reason: "Transfer stalled" }))
      throw new DriveError("The Google Drive transfer stopped making progress.", "stalled")
    }
    throw explain(command, flags, `${error.stderr ?? ""}\n${error.stdout ?? ""}`, error.code)
  } finally {
    stop?.()
  }
  let answer
  try { answer = JSON.parse(output.stdout) } catch { return {} }
  if (answer.isError) throw explain(command, flags, output.stdout)
  return answer
}

/** Some CLI failures have an HTTP status; others contain only an MCP or transport error. */
function explain(command, flags, text, exit) {
  for (const key of ["filePath", "destinationPath", "title", "fileId", "parentId", "query", "etag", "revisionId"]) {
    const value = flags[key]
    if (typeof value !== "string" || !value) continue
    // Replace exact arguments, not words embedded in other words (e.g. a file titled "a").
    const quoted = JSON.stringify(value).slice(1, -1)
    for (const form of new Set([quoted, value])) {
      const literal = form.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
      text = text.replace(new RegExp(`(^|[^\\w])${literal}(?=$|[^\\w])`, "g"), "$1[Drive argument]")
    }
  }
  const status = text.match(/\b(?:HTTP(?: status)?|status(?: code)?)[: ]+([45]\d{2})\b/i)?.[1]
  const sentence = text.match(/"(?:message|text)":\s*"((?:[^"\\]|\\.)*)"/)?.[1] ??
    text.split("\n").find((line) => line.startsWith("Error:")) ?? ""
  const report = (reason, error) => {
    // CLI arguments and free-form error text can include private paths, IDs or credentials.
    // Log only the status and a recognized reason, never the whole reply or command line.
    console.warn("[Google Drive]", JSON.stringify({
      command, status: status && Number(status), exit: Number.isInteger(exit) ? exit : undefined, reason,
    }))
    return error
  }
  const failed = (reason, message, kind) => report(reason, new DriveError(message, kind))
  if (exit === "ENOENT" || exit === "EACCES") {
    return failed(exit, "Google's Drive tool couldn't start on this computer.", "refused")
  }
  if (status === "401" || /invalid authentication credentials|UNAUTHENTICATED/i.test(sentence)) {
    return report("UNAUTHENTICATED", signInAgain())
  }
  if (/storage ?quota/i.test(sentence)) return failed("Storage quota", "The owner's Google Drive is full.", "full")
  if (/Daily Free Requests|Requests per day/i.test(sentence)) {
    return report("Daily Free Requests", Object.assign(new DriveError(dailyLimit, "busy"), { dailyQuota: true }))
  }
  if (status === "429" || /rate[ _]?limit|too many requests/i.test(sentence)) {
    return failed("Too Many Requests", "Google Drive is temporarily limiting requests.", "busy")
  }
  if (/quota|RESOURCE_EXHAUSTED/i.test(sentence)) {
    return failed("Quota exceeded", "Google Drive says its allowance is used up for now.", "busy")
  }
  if (status === "404" || /not found|NOT_FOUND/i.test(sentence)) {
    return failed("File not found", "Google Drive: the item was not found or isn't accessible.", "missing")
  }
  if (/no space left on device|ENOSPC/i.test(sentence)) {
    return failed("no space left on device", "There isn't enough space on this computer for the Google Drive transfer.", "disk")
  }
  if (!status && /\b(write|writing|open|opening|rename|mkdir|create)\b/i.test(sentence)
      && /permission denied|read-only file system|access denied|input\/output error|EACCES|EPERM|EROFS|EIO/i.test(sentence)) {
    return failed("Local I/O failed", "Google's Drive tool couldn't read or write the file on this computer.", "disk")
  }
  if (/exportSizeLimitExceeded|too large to (be )?export|export.{0,45}(too large|size limit)/i.test(sentence)) {
    return failed("Export too large", "That Google document is too large to export.", "refused")
  }
  if (/download.{0,45}(disabled|blocked|restricted|not allowed)|owner.{0,45}(disabled|blocked|restricted).{0,20}download/i.test(sentence)) {
    return failed("Download blocked", "Google Drive says the file owner has blocked downloads.", "refused")
  }
  if (/permission.denied|insufficientFilePermissions|does not have permission/i.test(sentence)) {
    return failed("Permission denied", "This Google sign-in doesn't have permission for that Drive request.", "refused")
  }
  const deadline = sentence.match(/context deadline exceeded|DEADLINE_EXCEEDED|timeout|timed out/i)?.[0]
  if (status === "408" || status === "504" || deadline) {
    return failed(deadline ?? "Request Timeout", "The Google Drive request timed out.", "offline")
  }
  const interrupted = sentence.match(/unexpected EOF|\bEOF\b|connection reset|broken pipe/i)?.[0]
  if (interrupted) {
    return failed(interrupted, command === "download_file_content"
      ? "The Google Drive download ended before the file arrived."
      : "The connection to Google Drive ended before the request finished.", "offline")
  }
  if (status?.startsWith("5") || /\bUNAVAILABLE\b/i.test(sentence)) {
    return failed("Service Unavailable", "Google Drive's server is unavailable right now.", "offline")
  }
  const network = sentence.match(/connection refused|dial tcp|no such host|proxyconnect|connection/i)?.[0]
  if (network) return failed(network, "Google Drive can't be reached right now.", "offline")
  return failed("Unrecognized error", `Google Drive refused the request${status ? ` (HTTP ${status})` : ""} without a reason this app recognizes.`, "refused")
}
