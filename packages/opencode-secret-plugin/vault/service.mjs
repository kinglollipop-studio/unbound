// Holds the 1Password key under its own user, so conversations can use saved logins but can't read the key.
import { chmod, mkdir, readFile, realpath, rename, rm, writeFile } from "node:fs/promises"
import { createServer } from "node:http"
import { join } from "node:path"
import { fileURLToPath } from "node:url"
import { ownerChrome, PageChangedError, PageError, sameDestination, serverChrome } from "../browsers.mjs"
import { hide, isHiding, redact } from "../hide.mjs"
import { openVault, VaultError } from "./onepassword.mjs"

const codeLife = 10 * 60_000
const largest = 64 * 1024 * 1024

export async function startService({ socket, stateDir, browsers: settings, connect }) {
  const keyFile = join(stateDir, "key")
  const browsers = {
    ...(settings.server ? { server: serverChrome(settings.server) } : {}),
    ...(settings.owner ? { owner: ownerChrome(settings.owner) } : {}),
  }

  let vault
  const current = async () => {
    if (vault) return vault
    const key = await readFile(keyFile, "utf8").catch((error) => {
      if (error.code === "ENOENT") return undefined
      throw error
    })
    if (!key) return undefined
    hide(key)
    return (vault = await openVault(key, connect))
  }

  const actions = {
    status: async () => {
      const open = await current()
      return open ? { connected: true, vault: open.name } : { connected: false }
    },
    connect: async ({ key }) => {
      const trimmed = String(key).trim()
      if (!trimmed.startsWith("ops_")) throw new VaultError("That isn't a 1Password service account key. It starts with ops_.")
      hide(trimmed)
      const opened = await openVault(trimmed, connect)
      await mkdir(stateDir, { recursive: true, mode: 0o700 })
      await writeFile(`${keyFile}.new`, trimmed, { mode: 0o600 })
      await rename(`${keyFile}.new`, keyFile)
      vault = opened
      return { connected: true, vault: vault.name }
    },
    disconnect: async () => {
      await rm(keyFile, { force: true })
      vault = undefined
      return { connected: false }
    },
    fillBound: async ({ browser: name, tab, selectors, kind, account, service, destination }) => {
      const open = await current()
      if (!open) return { status: "none" }
      const browser = browsers[name]
      if (!browser) return { status: "none" }
      const checked = await browser.inspect({ tab, selectors, kind, destination })
      sameDestination(destination, checked)
      const { origin, topOrigin } = checked
      const found = kind === "new_password"
        ? await open.create({ origin, account, service })
        : await open.find({ origin, topOrigin, account, kind })
      if (!found.value) return found.accounts.length > 1 || (account && found.accounts.length)
        ? { status: "choose", accounts: found.accounts }
        : { status: "none" }
      hide(found.value, kind === "code" ? codeLife : undefined)
      await browser.fill({ tab, selectors, kind, destination: checked, value: found.value })
      return { status: "filled", account: found.account, site: origin, vault: open.name }
    },
    redact: async ({ texts }) => ({ texts: redact(texts) }),
    hiding: async () => ({ hiding: isHiding() }),
  }

  const read = async (request) => {
    const parts = []
    let size = 0
    for await (const part of request) {
      size += part.length
      if (size > largest) throw new Error("too large")
      parts.push(part)
    }
    return JSON.parse(Buffer.concat(parts).toString() || "{}")
  }

  const server = createServer(async (request, response) => {
    const reply = (status, body) => {
      response.writeHead(status, { "content-type": "application/json" })
      response.end(JSON.stringify(body))
    }
    const action = Object.hasOwn(actions, request.url.slice(1)) ? actions[request.url.slice(1)] : undefined
    if (!action || request.method !== "POST") return reply(404, {})
    try {
      reply(200, await action(await read(request)))
    } catch (error) {
      // Nothing is logged. Only messages written here are passed on.
      if (error instanceof PageChangedError) {
        return reply(200, { status: "page_changed", message: new PageChangedError().message })
      }
      const page = error instanceof PageError
      const known = page || error instanceof VaultError
      reply(known ? 200 : 500, { status: page ? "page_error" : "failed",
        message: known ? error.message : "Saved passwords aren't working on this server." })
    }
  })
  await rm(socket, { force: true })
  await new Promise((resolve, reject) => server.once("error", reject).listen(socket, resolve))
  await chmod(socket, 0o660)
  return server
}

// Installed behind a link, so compare the real paths.
if (process.argv[1] && (await realpath(process.argv[1])) === fileURLToPath(import.meta.url)) {
  const settings = JSON.parse(await readFile(process.argv[2], "utf8"))
  await startService(settings)
}
