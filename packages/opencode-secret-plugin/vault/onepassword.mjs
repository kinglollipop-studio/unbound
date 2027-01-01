// Reads and saves logins in the one 1Password vault its key can open.
import { createClient, Secrets } from "@1password/sdk"

export class VaultError extends Error {}

const listFor = 60_000

/** A saved login only goes to the site it was saved for, never over a weaker connection. */
export function belongs(website, origin) {
  if (website.autofillBehavior === "Never") return false
  const text = website.url.trim()
  const saved = URL.parse(/^[a-z][a-z0-9+.-]*:\/\//i.test(text) ? text : `https://${text}`)
  const page = URL.parse(origin)
  if (!saved?.hostname || !page) return false
  if (page.protocol !== "https:" && page.protocol !== saved.protocol) return false
  if (saved.port && saved.port !== page.port) return false
  if (saved.hostname === page.hostname) return true
  if (website.autofillBehavior === "ExactDomain") return false
  const host = saved.hostname.replace(/^www\./, "")
  return host.includes(".") && !/^[\d.]+$/.test(host) && (page.hostname === host || page.hostname.endsWith(`.${host}`))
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
  const logins = async (origin) => {
    const matches = (await overviews()).filter((item) => item.websites.some((website) => belongs(website, origin)))
    return Promise.all(matches.map((item) => client.items.get(vault.id, item.id)))
  }

  return {
    name: vault.title,
    /** The password or code for a site, or the usernames to choose from. */
    find: guard(async ({ origin, account, kind }) => {
      const all = (await logins(origin)).map((item) => ({ item, account: username(item) }))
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
