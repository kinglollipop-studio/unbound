import fs from "node:fs/promises"
import { constants } from "node:fs"
import { isAbsolute } from "node:path"
import { createHash } from "node:crypto"
import { provider } from "./cloudflare.ts"
import { careful, deleting, onDomain, remembering, walled } from "./domain.ts"
import { guardedPublisher } from "./guarded-publisher.mjs"
import { publicAuthority, readNativeArtifact } from "./public-owner.mjs"
import { installPublicOwner } from "./public-runtime.mjs"
import { stableRole } from "./stable-hosts.mjs"

const PROMPT = `Puts a page on the public web, where anyone who has its link can open it. Only publish here when the owner asked for a public link, and only what they asked to share. The page is static files: HTML, CSS, scripts, pictures and data. It has no server, database or secrets.`

/** Read only the stable authority, never a second copy of the account key. */
async function readGuardedFile(file: unknown) {
  try {
    if (typeof file !== "string" || !isAbsolute(file)) throw new Error()
    const handle = await fs.open(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK)
    try {
      const info = await handle.stat()
      const max = 16 * 1024
      if (!info.isFile() || info.uid !== process.geteuid?.() || info.nlink !== 1 || (info.mode & 0o077) || info.size > max)
        throw new Error()
      // Bound the read even if the file grows after stat.
      const bytes = Buffer.alloc(max + 1)
      let length = 0
      while (length < bytes.length) {
        const { bytesRead } = await handle.read(bytes, length, bytes.length - length, length)
        if (!bytesRead) break
        length += bytesRead
      }
      if (length > max) throw new Error()
      const guard = JSON.parse(bytes.toString("utf8", 0, length))
      if (guard?.stable !== true || Object.keys(guard).length !== 4 || typeof guard.controlOrigin !== "string" ||
          typeof guard.controlToken !== "string" || !/^[A-Za-z0-9_-]{32,256}$/.test(guard.controlToken) ||
          typeof guard.authorityID !== "string" || !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(guard.authorityID))
        throw new Error()
      return guard
    } finally {
      await handle.close()
    }
  } catch {
    // Filesystem and JSON errors can contain the filename or the secret itself.
    return undefined
  }
}

function guardClients(key: any, settings: any, separate: boolean, openCodeOrigin: unknown) {
  if (settings?.stable !== undefined && typeof settings.stable !== "boolean")
    throw new Error("Guarded public links stable setting must be a boolean")
  const stable = settings?.stable === true
  if (!settings || !key.zoneId || !/^(?:[a-z\d](?:[a-z\d-]*[a-z\d])?\.)+[a-z]{2,}$/.test(key.domain ?? "") ||
      (!stable && !/^[a-z\d][a-z\d-]{0,62}$/.test(settings.controlWorker ?? "")) ||
      !/^[0-9a-f-]{36}$/.test(settings.authorityID ?? ""))
    throw new Error("Guarded public links needs a configured control Worker and domain")
  let controlOrigin = settings.controlOrigin
  if (stable) {
    const owner = typeof controlOrigin === "string" ? URL.parse(controlOrigin) : null
    if (!owner || stableRole(owner, key.domain)?.role !== "owner" || owner.href !== owner.origin + "/")
      throw new Error("Stable public links needs the fixed HTTPS owner origin for its domain")
    controlOrigin = owner.origin
  }
  const password = process.env.OPENCODE_SERVER_PASSWORD ?? process.env.OPENCODE_PASSWORD
  const username = process.env.OPENCODE_SERVER_USERNAME ?? process.env.OPENCODE_USERNAME ?? "opencode"
  const authorization = password ? "Basic " + Buffer.from(username + ":" + password).toString("base64") : undefined
  if (separate && (typeof openCodeOrigin !== "string" ||
      !/^http:\/\/(?:127\.0\.0\.1|\[::1\]):[1-9]\d{0,4}\/?$/.test(openCodeOrigin) || !URL.parse(openCodeOrigin)))
    throw new Error("Guarded public links needs a fixed numeric OpenCode loopback origin with a port")
  const native = readNativeArtifact(separate ? openCodeOrigin : settings.openCodeOrigin, authorization)
  const authority = publicAuthority(controlOrigin, settings.controlToken)
  const identity = createHash("sha256").update(controlOrigin + ":" + settings.authorityID).digest("hex").slice(0, 24)
  return { native, authority, identity, stable }
}

// Throwing a setup error can leave the preceding plugin active during a stock reload.
const invalidGuard = () => console.error("unbound public links: off, because the guarded authority file or OpenCode loopback options are invalid")

/** OpenCode's own Cloudflare provider, for static pages only, with its key in a private file.
 *  A key among the plugin's options comes back from OpenCode's settings address, and one in the environment reaches every shell. */
export default {
  id: "unbound.public-links",
  async setup(context: any) {
    const { keyFile: file, guardedFile, openCodeOrigin } = context.options
    const separate = guardedFile !== undefined
    if (separate && context.location.workspaceID) return // never register the legacy publisher for this workspace
    if (!separate && openCodeOrigin !== undefined) return invalidGuard()
    if (typeof file !== "string") return
    const stat = await fs.stat(file).catch(() => undefined)
    if (!stat) return
    if (stat.mode & 0o077) return console.error("unbound public links: off, because other users can read the key file")
    const key = await fs.readFile(file, "utf8").then(JSON.parse).catch(() => undefined)
    if (!key?.accountId || !key?.apiToken) return console.error("unbound public links: off, because the key file isn't complete")
    if (separate && key.guarded !== undefined) return invalidGuard()
    const settings = separate ? await readGuardedFile(guardedFile) : key.guarded
    if (separate && !settings) return invalidGuard()
    const prefix = context.options.prefix ?? "unbound"
    const cloudflare = provider({ accountId: key.accountId, apiToken: key.apiToken, prefix, fetch: walled() })
    const base = onDomain(careful(cloudflare, prefix), key)
    let active
    let publishing = base
    if (settings !== undefined) {
      if (context.location.workspaceID) return // never register the legacy publisher for this workspace
      let clients
      try {
        clients = guardClients(key, settings, separate, openCodeOrigin)
      } catch (error) {
        if (!separate) throw error
        return invalidGuard()
      }
      active = await installPublicOwner(context, clients)
      publishing = guardedPublisher(base, {
        native: clients.native, authority: clients.authority, scope: context.location.directory, domain: key.domain,
        controlWorker: settings.controlWorker, stable: clients.stable,
        storage: context.storage, wake: active.wake, namespace: active.namespace, review: active.review,
      })
      active.setCleanup(publishing.cleanup)
    }
    await context.experimental.artifact.transform((editor: any) =>
      editor.add({
        ...(active ? publishing : remembering(publishing, context.storage)),
        capabilities: ["static"],
        prompt: PROMPT,
      }))
    await context.tool.hook("execute.after", deleting(context))
    return active?.dispose
  },
}
