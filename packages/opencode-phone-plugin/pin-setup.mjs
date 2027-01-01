import { randomUUID } from "node:crypto"
import { constants } from "node:fs"
import { link, lstat, open, realpath, unlink } from "node:fs/promises"
import { isAbsolute, join } from "node:path"

const dialAddress = /^\+[1-9][0-9]{6,14}$/
const pinFormat = /^[0-9]{6,16}$/
const settingsName = "owner.json"
const headers = { "cache-control": "no-store", "referrer-policy": "same-origin",
  "content-security-policy": "default-src 'none'; form-action 'self'; frame-ancestors 'none'",
  "content-type": "text/html; charset=utf-8" }

function page(title, hint, fields) {
  return `<!doctype html><html lang="en"><meta charset="utf-8"><title>${title}</title>
<main><h1>${title}</h1><p>${hint}</p>
<form method="post" autocomplete="off">${fields}<button>Continue</button></form></main></html>`
}

const mobileForm = page("Private mobile number for Everything",
  "Enter the mobile number you’ll call from, starting with + and the country code. It won’t be shown or sent to the chat.",
  `<p><label>Mobile number <input type="password" name="mobile" id="mobile" pattern="[+][1-9][0-9]{6,14}"
maxlength="16" inputmode="tel" required></label></p>`)
const pinForm = page("Private keypad PIN for Everything",
  "Choose 6 to 16 digits. Enter this PIN on your keypad when you call Everything.",
  `<p><label>Keypad PIN <input type="password" name="pin" id="pin" pattern="[0-9]{6,16}" maxlength="16" inputmode="numeric" required></label></p>
<p><label>Repeat PIN <input type="password" name="confirm" id="confirm" pattern="[0-9]{6,16}" maxlength="16" inputmode="numeric" required></label></p>`)

function validOwner(record) {
  return record && Object.keys(record).length === 2 &&
    typeof record.from === "string" && dialAddress.test(record.from) &&
    typeof record.pin === "string" && pinFormat.test(record.pin)
}

export function parseOwner(raw) {
  let record
  try { record = JSON.parse(raw) } catch {}
  if (!validOwner(record)) throw new Error("Invalid owner configuration.")
  return record
}

async function verifyDirectory(directory) {
  const info = await lstat(directory)
  if (!isAbsolute(directory) || !info.isDirectory() || info.uid !== process.getuid() ||
    (info.mode & 0o777) !== 0o700 || await realpath(directory) !== directory) {
    throw new Error("Private owner configuration directory required.")
  }
}

export async function saveOwner(directory, owner) {
  if (!validOwner(owner)) throw new Error("Invalid owner configuration.")
  await verifyDirectory(directory)
  const staging = join(directory, ".owner-" + randomUUID())
  const file = await open(staging, "wx", 0o600)
  try {
    try { await file.writeFile(JSON.stringify(owner) + "\n"); await file.sync() }
    finally { await file.close() }
    await link(staging, join(directory, settingsName))
  } finally { await unlink(staging) }
  const dir = await open(directory, constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW)
  try { await dir.sync() } finally { await dir.close() }
}

export async function readOwner(directory) {
  await verifyDirectory(directory)
  const file = await open(join(directory, settingsName), constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK)
  try {
    const info = await file.stat()
    if (!info.isFile() || info.uid !== process.getuid() || (info.mode & 0o777) !== 0o600 || info.size > 256) {
      throw new Error("Private owner configuration required.")
    }
    return parseOwner(await file.readFile("utf8"))
  } finally { await file.close() }
}

export function ownerEnrollment({ path, origin, save }) {
  let from, saving = false, enrolled = false
  const show = (text, status = 200) => new Response(text, { headers, status })
  const deny = status => new Response(null, { headers, status })
  return async request => {
    const url = new URL(request.url)
    if (enrolled || url.origin !== origin || url.pathname !== path || url.search) return deny(404)
    if (request.method === "GET") return show(from ? pinForm : mobileForm)
    if (request.method !== "POST" || request.headers.get("origin") !== origin || saving ||
      request.headers.get("content-type")?.split(";")[0] !== "application/x-www-form-urlencoded") return deny(403)
    const fields = new URLSearchParams(await request.text())
    if (enrolled || saving) return deny(403)
    if (!from) {
      const mobile = fields.get("mobile")
      if (fields.size !== 1 || !dialAddress.test(mobile ?? "")) {
        return show(mobileForm.replace("</h1>", "</h1><p>Enter a mobile number with its country code.</p>"), 400)
      }
      from = mobile
      return show(pinForm)
    }
    const pin = fields.get("pin")
    if (fields.size !== 2 || !pinFormat.test(pin ?? "") || pin !== fields.get("confirm")) {
      return show(pinForm.replace("</h1>", "</h1><p>Enter the same 6 to 16 digits twice.</p>"), 400)
    }
    saving = true
    try {
      await save({ from, pin })
    } catch {
      return show("<p>Private call access could not be confirmed. Ask the operator to check before trying again.</p>", 503)
    } finally { saving = false }
    from = undefined
    enrolled = true
    return show("<p>Private call access is saved. You can close this page.</p>")
  }
}

// Run only after an operator proves the browser and gateway identity are out of
// reach of OpenCode's process, including sudo/SSH. A distinct UID is not enough.
async function setup() {
  const state = process.env.STATE_DIRECTORY
  const openCodeUID = Number(process.env.OPENCODE_UID)
  const uid = process.getuid()
  if (!isAbsolute(state ?? "") || !uid || !Number.isInteger(openCodeUID) || openCodeUID <= 0 || uid === openCodeUID) {
    throw new Error("Isolated service identity required.")
  }
  await verifyDirectory(state)
  const existing = await lstat(join(state, settingsName)).catch(error => {
    if (error.code !== "ENOENT") throw error
  })
  if (existing) throw new Error("Owner already enrolled.")
  const path = "/" + randomUUID()
  let handle
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0, idleTimeout: 10, maxRequestBodySize: 256,
    error: () => new Response(null, { status: 400, headers }),
    fetch: request => handle(request),
  })
  const origin = `http://127.0.0.1:${server.port}`
  const expires = setTimeout(() => void server.stop(true), 10 * 60_000)
  expires.unref?.()
  handle = ownerEnrollment({ path, origin, async save(owner) {
    await saveOwner(state, owner)
    clearTimeout(expires)
    setTimeout(() => void server.stop(true), 500).unref?.()
  } })
  console.log(origin + path)
}

if (import.meta.main) {
  try { await setup() }
  catch {
    console.error("Private phone enrollment could not start.")
    process.exitCode = 1
  }
}
