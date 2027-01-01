// Asks Claude Code itself for the plan's usage, as its own /usage does. No prompt is sent and nothing is used up.
// The plugin never sees the sign-in.
import { spawn } from "node:child_process"
import { lstat } from "node:fs/promises"
import { homedir } from "node:os"
import { isAbsolute, join, resolve } from "node:path"

const TIMEOUT = 20_000

const absolute = (value) => {
  if (!value || typeof value !== "string") return undefined
  if (value.startsWith("~/")) return resolve(join(homedir(), value.slice(2)))
  return isAbsolute(value) ? resolve(value) : undefined
}

const mergeOverlay = (base, overlay) => {
  const merged = {}
  for (const layer of [base, overlay]) {
    if (!layer || typeof layer !== "object" || Array.isArray(layer)) continue
    for (const [key, value] of Object.entries(layer)) {
      if (value === undefined) continue
      if (value === null) delete merged[key]
      else merged[key] = value
    }
  }
  return merged
}

export function effectiveClaudeModel(model, variant) {
  if (!model || typeof model !== "object") return null
  const name = typeof variant === "string" && variant && variant !== "default" ? variant : undefined
  const selected = name && Array.isArray(model.variants)
    ? model.variants.find((item) => item?.id === name)
    : undefined
  return {
    ...model,
    settings: mergeOverlay(model.settings, selected?.settings),
    headers: mergeOverlay(model.headers, selected?.headers),
    body: mergeOverlay(model.body, selected?.body),
  }
}

export function subscriptionRoute(provider) {
  const { settings, headers, body } = provider ?? {}
  return Boolean(provider) && !settings?.apiKey && !settings?.authToken && !settings?.baseURL &&
    !Object.keys(headers ?? {}).length && !Object.keys(body ?? {}).length &&
    !Object.keys(process.env).some((name) => process.env[name] &&
      /^(?:ANTHROPIC_(?:API_KEY|AUTH_TOKEN|BASE_URL|CUSTOM_HEADERS)$|CLAUDE_CODE_(?:OAUTH_TOKEN$|EXTRA_BODY$|SIMPLE$|USE_))/.test(name))
}

export async function readLinkedClaude(provider) {
  if (!subscriptionRoute(provider)) return null
  // The effective provider includes repository config. Never launch Claude with a folder supplied only there.
  const configured = [provider.settings?.configDir].flat().find((value) => typeof value === "string")
  const folder = absolute(configured)
  const inherited = absolute(process.env.CLAUDE_CONFIG_DIR)
  const standard = join(homedir(), ".claude")
  if (configured !== undefined && (!folder || (folder !== standard && folder !== inherited))) return null
  if (configured === undefined && process.env.CLAUDE_CONFIG_DIR && !inherited) return null
  const selected = folder ?? inherited
  return askClaude(selected === standard ? undefined : selected, { reportIdentity: true })
}

export function showClaudeAccounts(value) {
  return Array.isArray(value) && value.length === 2 && value[0] === "~/.claude" && value[1] === "~/.claude-1"
}

/** Only explicit conventional account pins participate; model IDs are not a routing signal. */
export function claudeAccount(value) {
  const dir = absolute(value)
  if (dir === join(homedir(), ".claude")) return 1
  if (dir === join(homedir(), ".claude-1")) return 2
  return null
}

export async function readClaudeAccount(ordinal) {
  const folder = join(homedir(), ordinal === 1 ? ".claude" : ".claude-1")
  const info = await lstat(folder).catch(() => null)
  // lstat does not follow aliases, and the extra profile must belong to the server's account.
  if (!info?.isDirectory() || (process.getuid && info.uid !== process.getuid())) return null
  return askClaude(ordinal === 1 ? undefined : folder, { verifySubscription: true })
}

function subscriptionIdentity(account) {
  if (account?.apiProvider !== "firstParty" || account.apiKeySource || account.tokenSource === "none" ||
    typeof account.subscriptionType !== "string" || !/^(?:Claude )?(?:Pro|Max|Ultra|Team|Enterprise)$/i.test(account.subscriptionType.trim()) ||
    typeof account.email !== "string") return null
  return account.email.trim().toLowerCase() || null
}

export function askClaude(configDir, { command = process.env.OPENCODE_CLAUDE_PATH || "claude", timeout = TIMEOUT, verifySubscription = false, reportIdentity = false } = {}) {
  return new Promise((resolve, reject) => {
    // Do not inherit alternate authentication, runtime injection options, or a repository working directory.
    const env = verifySubscription
      ? Object.fromEntries(["HOME", "PATH", "USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR", "TEMP", "SystemRoot", "USERPROFILE"]
        .filter((name) => process.env[name] !== undefined).map((name) => [name, process.env[name]]))
      : { ...process.env }
    delete env.CLAUDE_CONFIG_DIR
    if (configDir) env.CLAUDE_CONFIG_DIR = configDir
    const child = spawn(command, ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
      "--no-session-persistence", "--strict-mcp-config", "--setting-sources", ""], {
      cwd: homedir(),
      env,
      stdio: ["pipe", "pipe", "ignore"],
    })
    let text = "", identity = null, finished = false
    const finish = (error, value) => {
      if (finished) return
      finished = true
      clearTimeout(timer)
      child.kill()
      error ? reject(error) : resolve(value)
    }
    const unavailable = (error) => identity && verifySubscription ? finish(null, { identity }) : finish(new Error(error))
    const timer = setTimeout(() => unavailable("claude_timeout"), timeout)
    child.once("error", () => unavailable("claude_missing"))
    child.once("close", () => unavailable("claude_closed"))
    child.stdin.on("error", () => {})
    const send = (id, request) => child.stdin.write(`${JSON.stringify({ type: "control_request", request_id: id, request })}\n`)
    const usage = () => send("usage", { subtype: "get_usage", skip_behaviors: true })
    child.stdout.setEncoding("utf8").on("data", (chunk) => {
      const lines = (text + chunk).split("\n")
      text = lines.pop()
      for (const line of lines) {
        let message
        try { message = JSON.parse(line) } catch { continue }
        if (message?.type !== "control_response" || finished) continue
        const answer = message.response
        if ((verifySubscription || reportIdentity) && answer?.request_id === "start") {
          identity = answer.subtype === "success" ? subscriptionIdentity(answer.response?.account) : null
          if (verifySubscription) {
            if (identity) usage()
            else finish(null, null)
          }
        } else if (answer?.request_id === "usage" && (!verifySubscription || identity)) {
          if (answer.subtype !== "success") unavailable("claude_refused")
          else finish(null, verifySubscription || reportIdentity ? { identity, usage: answer.response } : answer.response)
        }
      }
    })
    send("start", { subtype: "initialize" })
    if (!verifySubscription) usage()
  })
}
