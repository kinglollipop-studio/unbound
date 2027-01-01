// Reads and saves logins in the one 1Password vault its key can open.
import { createClient, Secrets } from "@1password/sdk"

export class VaultError extends Error {}

const listFor = 60_000

const effectivePort = (url) => url.port || (url.protocol === "https:" ? "443" : "80")
const savedWebsite = (website) => {
  const text = website.url.trim()
  const address = /^[a-z][a-z0-9+.-]*:\/\//i.test(text) ? text : `https://${text}`
  const url = URL.parse(address)
  if (!url || !["http:", "https:"].includes(url.protocol)) return
  // URL.port strips written default ports. Read the authority to distinguish :443 (or :80) from no port.
  const authority = address.replace(/[\t\n\r]/g, "").replace(/^https?:[/\\]+/i, "").split(/[/?#\\]/, 1)[0]
  return { url, port: /:\d+$/.test(authority) ? effectivePort(url) : url.port }
}

/** Match saved website metadata to the checked document origin, without aliases. */
export function belongs(website, origin) {
  if (website.autofillBehavior === "Never") return false
  const saved = savedWebsite(website)
  const page = URL.parse(origin)
  if (!saved || !page) return false
  const { url, port } = saved
  if (page.protocol === "http:") {
    return url.protocol === "http:" && url.hostname === page.hostname && effectivePort(url) === effectivePort(page)
  }
  // HTTPS allows legacy HTTP entries to upgrade, but any explicitly saved port must agree.
  if (page.protocol !== "https:" || (port && port !== effectivePort(page))) return false
  if (url.hostname === page.hostname) return true
  if (website.autofillBehavior === "ExactDomain") return false
  const host = url.hostname.replace(/^www\./, "")
  return host.includes(".") && !/^[\d.]+$/.test(host) && (page.hostname === host || page.hostname.endsWith(`.${host}`))
}

const isICloudWebsite = (website, topOrigin) => {
  if (["Never", "ExactDomain"].includes(website.autofillBehavior)) return false
  const saved = savedWebsite(website)
  return saved && ["www.icloud.com", "icloud.com"].includes(saved.url.hostname) &&
    (!saved.port || saved.port === effectivePort(new URL(topOrigin)))
}

const field = (item, id) => item.fields.find((entry) => entry.id === id)
const username = (item) => field(item, "username")?.value ?? ""
const same = (a, b) => a.trim().toLowerCase() === b.trim().toLowerCase()

export async function openVault(key, connect = createClient) {
  const start = () => connect({ auth: key, integrationName: "Unbound", integrationVersion: "0.1.0" })
  const failed = (error) => {
    // 1Password's own text isn't passed on: it could name items.
    if (error instanceof VaultError) return error
    return new VaultError(/429|rate limit|too many requests/i.test(String(error?.message ?? error))
      ? "1Password's request limit is used up for now."
      : "1Password couldn't be reached, or its key no longer works.")
  }
  const guard = (work) => async (...input) => {
    try {
      return await work(...input)
    } catch (error) {
      throw failed(error)
    }
  }

  const { client, vault } = await guard(async () => {
    const client = await start()
    const vaults = await client.vaults.list()
    if (vaults.length !== 1) throw new VaultError(vaults.length
      ? "This key opens more than one vault. Make a key for just the vault Unbound should use."
      : "This key doesn't open any vault.")
    return { client, vault: vaults[0] }
  })()

  let known
  const overviews = async () => {
    if (!known || Date.now() - known.at > listFor) known = { at: Date.now(), items: await client.items.list(vault.id) }
    return known.items.filter((item) => item.category === "Login")
  }
  /** Every login saved for this site, with its username. */
  const logins = async (origin, topOrigin) => {
    const items = await overviews()
    let matches = items.filter((item) => item.websites.some((website) => belongs(website, origin)))
    // Apple presents iCloud sign-in in this one cross-site frame. Fall back only when no Login matches directly.
    if (!matches.length && origin === "https://idmsa.apple.com" &&
        ["https://www.icloud.com", "https://icloud.com"].includes(topOrigin)) {
      matches = items.filter((item) => item.websites.some((website) => isICloudWebsite(website, topOrigin)))
    }
    return Promise.all(matches.map((item) => client.items.get(vault.id, item.id)))
  }

  return {
    name: vault.title,
    /** The password or code for a site, or the usernames to choose from. */
    find: guard(async ({ origin, topOrigin, account, kind }) => {
      const all = (await logins(origin, topOrigin)).map((item) => ({ item, account: username(item) }))
      const chosen = account ? all.filter((login) => same(login.account, account)) : all
      if (chosen.length !== 1) return { accounts: (chosen.length ? chosen : all).map((login) => login.account) }
      const [{ item, account: name }] = chosen
      const value = kind === "code"
        ? item.fields.find((entry) => entry.fieldType === "Totp")?.details?.content?.code
        : field(item, "password")?.value
      return value ? { account: name, value } : { accounts: [] }
    }),
    /** Saves a new login before it is used, so its password can't be lost. A second try gets the same one. */
    create: guard(async ({ origin, account, service }) => {
      const earlier = (await logins(origin)).find((item) => same(username(item), account))
      const value = earlier && field(earlier, "password")?.value
      if (value) return { account, value }
      const { password } = Secrets.generatePassword({
        type: "Random",
        parameters: { includeDigits: true, includeSymbols: true, length: 24 },
      })
      await client.items.create({
        category: "Login",
        vaultId: vault.id,
        title: service,
        fields: [
          { id: "username", title: "username", fieldType: "Text", value: account },
          { id: "password", title: "password", fieldType: "Concealed", value: password },
        ],
        websites: [{ url: origin, label: "website", autofillBehavior: "AnywhereOnWebsite" }],
        tags: ["Unbound"],
      })
      known = undefined
      return { account, value: password }
    }),
  }
}
