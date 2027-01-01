import { reachableAssets } from "./asset-references.mjs"

export interface Key { accountId: string; apiToken: string; domain?: string; zoneId?: string }

const API = "https://api.cloudflare.com/client/v4"
export const guardedScript = (release: string) => `ub-link-${release.replaceAll("-", "")}`

const text = (file: any) => new TextDecoder().decode(file.bytes)

/** The page and the files it names, directly or through another file. Anything else would be public to whoever guesses its name. */
export function usedFiles(assets: Record<string, any>, entry: string) {
  return reachableAssets(assets, entry)
}

/** OpenCode forgets a page that failed, so nothing else would take it down. */
async function takeDown(base: any, id: string, receipt: any, error: any, wait = 2_000) {
  for (let turn = 0; turn < 3; turn++) {
    if (turn) await new Promise((done) => setTimeout(done, wait * turn))
    if (await base.delete(id, receipt, { signal: AbortSignal.timeout(20_000) }).then(() => true, () => false)) return error
  }
  return new Error(`${error.message}. The page may still be online: delete the Worker ${receipt.script} in Cloudflare.`)
}

/** Publishes only what the page uses, and leaves nothing online when a step fails. */
export function careful(base: any, prefix: string, wait?: number) {
  const only = (input: any) => ({ ...input, assets: usedFiles(input.assets, input.entry) })
  return {
    ...base,
    async create(input: any, context: any) {
      const selected = only(input)
      try {
        return await base.create(selected, context)
      } catch (error) {
      const script = input.guard?.release ? guardedScript(input.guard.release)
        : `${prefix}-${input.id.slice(4).toLowerCase()}`
      throw await takeDown(base, input.id, { script }, error, wait)
      }
    },
    update: async (id: string, input: any, context: any) => base.update(id, only(input), context),
  }
}

/** Serves each page at its own name on the owner's domain, and nowhere else.
 *  A route under one catch-all DNS record keeps page names out of the public certificate logs; a custom domain per page would list them. */
export function onDomain(base: any, key: Key, call: typeof fetch = fetch) {
  if (!key.domain || !key.zoneId) return base
  const api = async (signal: AbortSignal, method: string, path: string, body?: unknown) => {
    const response = await call(API + path, {
      method, signal, body: body === undefined ? undefined : JSON.stringify(body),
      headers: { authorization: `Bearer ${key.apiToken}`, "content-type": "application/json" },
    })
    const answer: any = await response.json().catch(() => undefined)
    if (response.ok && answer?.success !== false) return answer?.result
    const reason = answer?.errors?.map((error: any) => `${error.code}: ${error.message}`).join("; ")
    throw Object.assign(new Error(`Cloudflare ${method} ${path} failed: ${reason || `HTTP ${response.status}`}`), { status: response.status })
  }
  const unroute = (signal: AbortSignal, route?: string) => route
    ? api(signal, "DELETE", `/zones/${key.zoneId}/workers/routes/${route}`).catch((error) => { if (error.status !== 404) throw error })
    : undefined
  const routeFor = async (host: string, script: string, signal: AbortSignal) =>
    (await api(signal, "POST", `/zones/${key.zoneId}/workers/routes`, { pattern: `${host}/*`, script })).id
  const guarded = async (made: any, guard: any, signal: AbortSignal, journal?: (resource: any) => Promise<void>) => {
    let route, contentRoute
    try {
      if (guard.shellWorker !== false) {
        route = await routeFor(new URL(guard.shell).hostname, made.receipt.script, signal)
        await journal?.({ script: made.receipt.script, route })
      }
      contentRoute = await routeFor(new URL(guard.content).hostname, made.receipt.script, signal)
      const receipt = { ...made.receipt, ...(route ? { route } : {}), contentRoute }
      await journal?.(receipt)
      return { ...made, url: guard.shell + "/", receipt }
    } catch (error) {
      const cleanup = AbortSignal.timeout(20_000)
      await Promise.allSettled([unroute(cleanup, route), unroute(cleanup, contentRoute)])
      throw error
    }
  }
  const place = async (made: any, old: any, entry: string, signal: AbortSignal) => {
    const script = made.receipt.script
    let { host, route } = old ?? {}
    if (!route) {
      host ??= `page-${script.split("-").at(-1)}.${key.domain}`
      route = (await api(signal, "POST", `/zones/${key.zoneId}/workers/routes`, { pattern: `${host}/*`, script })).id
      await api(signal, "POST", `/accounts/${key.accountId}/workers/scripts/${script}/subdomain`, { enabled: false, previews_enabled: false })
        .catch(async (error) => { await unroute(AbortSignal.timeout(20_000), route)?.catch(() => {}); throw error })
    }
    const path = entry === "index.html" ? "" : entry.split("/").map(encodeURIComponent).join("/")
    return { ...made, url: `https://${host}/${path}`, receipt: { ...made.receipt, host, route } }
  }
  const named = (id: string) => `page-${id.slice(4).toLowerCase()}.${key.domain}`
  return {
    ...base,
    async create(input: any, context: any) {
      const made = await base.create(ownFiles(input, input.guard ? new URL(input.guard.content).hostname : named(input.id)), context)
      try {
        return input.guard ? await guarded(made, input.guard, context.signal, input.journal)
          : await place(made, { host: named(input.id) }, input.entry, context.signal)
      } catch (error) {
        throw await takeDown(base, input.id, made.receipt, error)
      }
    },
    async update(id: string, input: any, context: any) {
      if (input.guard) throw new Error("A guarded release must stage as a new Worker")
      // A page from before the domain keeps the address that people already have.
      if (input.receipt && !input.receipt.route) return base.update(id, input, context)
      return place(await base.update(id, ownFiles(input, input.receipt?.host ?? named(input.id ?? id)), context), input.receipt, input.entry, context.signal)
    },
    async delete(id: string, receipt: any, context: any) {
      if (receipt?.guard && context.gateStopped !== true)
        throw new Error("Restore guarded public-link configuration before deleting this publication")
      await unroute(context.signal, receipt?.route)
      await unroute(context.signal, receipt?.contentRoute)
      await base.delete(id, receipt, context)
    },
  }
}

/** Safari's 'self' leaves out the files a sandboxed page fetches, so its own rules also name its address. */
export function ownFiles(input: any, host: string) {
  const assets = Object.fromEntries(Object.entries<any>(input.assets).map(([path, file]) => {
    if (!/\.html?$/i.test(path)) return [path, file]
    const page = text(file)
    const next = page.replace(/<meta http-equiv="Content-Security-Policy"[^>]*>/i, (rules) => rules.replaceAll("'self'", `'self' https://${host}`))
    return [path, next === page ? file : { ...file, bytes: new TextEncoder().encode(next) }]
  }))
  return { ...input, assets }
}

// A sandboxed page has no origin of its own, so its scripts can't reach the cookies or sign-ins of the domain's other sites.
// Pages carry their own rules. A drawing opened at its own address can't, so it gets them here: nothing from elsewhere.
const DRAWINGS = ["svg", "xhtml", "xht", "xml"].map((kind) => `/*.${kind}
  Content-Security-Policy: default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; media-src data: blob:; font-src data:; base-uri 'none'; form-action 'none'
`).join("")
const HEADERS = `/*
  Content-Security-Policy: sandbox allow-scripts allow-forms allow-modals allow-downloads allow-popups allow-popups-to-escape-sandbox allow-top-navigation-by-user-activation
  Access-Control-Allow-Origin: *
  Referrer-Policy: no-referrer
  X-Content-Type-Options: nosniff
  X-Robots-Tag: noindex
${DRAWINGS}`

const MARK = "0-unbound-copy.json"
const DELETE_TOOL = "opencode_artifact_delete"

/** Remembers which artifact a public page was copied from. The app says so in a small file that comes with the page. */
export function remembering(base: any, storage: any) {
  const remember = async (id: string, assets: any) => {
    let of: unknown
    try { of = JSON.parse(text(assets[MARK])).of } catch { return }
    if (typeof of !== "string") return
    const copies = (await storage.get(`copies:${of}`)) ?? []
    if (!copies.includes(id)) await storage.set(`copies:${of}`, [...copies, id])
  }
  return {
    ...base,
    // First the note, then the page, so no page goes online that a later delete can't find.
    async create(input: any, context: any) { await remember(input.id, input.assets); return base.create(input, context) },
    async update(id: string, input: any, context: any) { await remember(id, input.assets); return base.update(id, input, context) },
  }
}

/** When an agent deletes an artifact, its public pages go too. The app does that itself. */
export function deleting(ctx: any) {
  return async (event: any) => {
    const id = event.result?.output?.id ?? event.input?.id
    if (event.tool !== DELETE_TOOL || event.status !== "completed" || typeof id !== "string") return
    const copies: string[] = (await ctx.storage.get(`copies:${id}`)) ?? []
    if (!copies.length) return
    const tool = (await ctx.tool.list()).find((tool: any) => tool.id === DELETE_TOOL)
    const left: string[] = []
    for (const copy of copies) {
      try {
        await tool.execute({ id: copy }, {
          sessionID: event.sessionID, agent: event.agent, messageID: event.messageID, id: event.id,
          signal: AbortSignal.timeout(30_000), progress: async () => {},
          tool: { call: async () => { throw new Error("not available here") } },
        })
      } catch (error: any) {
        // The owner may have taken it down already.
        if (!/not.?found/i.test(`${error?._tag} ${error?.name} ${error?.message}`)) left.push(copy)
      }
    }
    await ctx.storage.set(`copies:${id}`, left)
    const words = left.length
      ? `The artifact is deleted, but its public page could not be taken down and is still online. Tell the owner, and delete ${left.join(", ")} too.`
      : "Its public page was taken down too."
    event.result = { ...event.result, output: { ...event.result?.output, publicPage: words } }
  }
}

/** Sends those headers with every page. Cloudflare takes them with the Worker's upload. */
export function walled(call: typeof fetch = fetch): typeof fetch {
  return (async (url: any, init: any) => {
    const metadata = init?.body instanceof FormData ? init.body.get("metadata") : undefined
    if (metadata instanceof Blob) {
      const settings = JSON.parse(await metadata.text())
      if (!settings.assets) throw new Error("A public page needs files to show")
      settings.assets.config = { ...settings.assets.config, _headers: HEADERS }
      init.body.set("metadata", new Blob([JSON.stringify(settings)], { type: "application/json" }))
    }
    return call(url, init)
  }) as typeof fetch
}
