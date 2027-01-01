// Fills passwords and codes into web pages without returning the values to the conversation:
// from the owner's 1Password vault, texts or mail when it can, otherwise from a private card in Unbound.
import { createHash } from "node:crypto"
import { inspect } from "node:util"
import { ownerChrome, PageChangedError, PageError, serverChrome } from "./browsers.mjs"
import { codeLife, mail, searchCodes, siteOf, texts } from "./codes.mjs"
import { hide, isHiding, mapText, redact } from "./hide.mjs"
import { macWindow, seal } from "./mac.mjs"
import { ownerRequests, rememberOwnerText } from "./owner.mjs"
import { shared } from "./shared.mjs"
import { passwordsService } from "./vault-client.mjs"

const id = "unbound.secret"
const longest = 5000
// After this the owner gets a card too, and either the owner or a message can answer.
const codeWait = 45_000
// How long the service may take to check texts, and about how many characters it gets at once.
const patience = 10_000
const batch = 1_000_000
const heldBack = "This result was held back, because the passwords service isn't answering."

const descriptions = {
  fill: `Have a password or one-time code typed into a web page. The tool doesn't return the value.

Use this whenever a page needs a password or code, including when creating an owner or admin account they asked for. Do those steps yourself rather than telling a worker to leave them to the owner. It uses the owner's saved logins if they connected 1Password, and finds codes that were texted or mailed to them if that is set up. If it finds nothing, the owner gets a private card and can answer from anywhere, so never hand the step to them or send them to the computer. Never ask for a password in a message or with the question tool, never make one up, and never read a filled box back.

First open the page and fill in everything else yourself, such as the name and email. Then call this with a CSS selector for each password box. Boxes in a form embedded from another site work too: pass the selector as it is inside that form. If you can't tell, pass your best guess, and the error lists the selectors of the boxes showing. Afterwards press the page's own button yourself and check that it worked.

kind "password" signs in. kind "new_password" is for a new account: with 1Password connected it makes, saves and fills in a strong password; otherwise the owner chooses one on the card. Pass account and include the "repeat password" box. Only say a password was saved if the result says so. kind "code" is for a one-time code. Have the page send it, then call this right away; don't look in the owner's texts or mail for it yourself, because the code would then be in the conversation. If the page has a box for each character, pass a selector for each, in order. If the site refuses a saved password, call again with ask_owner.`,
  connect: `Connect the owner's 1Password so you can sign in to sites and save new accounts without asking. Use it only when the owner asks for this. The owner gets a private card for the key; you never see it.`,
  fillMac: `For a macOS window that asks for the owner's Mac account password, such as Safari's passkey window ("Enter the computer account password") or its system password sheet for Sign in with Apple, use fill_mac_password instead. It gives the owner the same private card and fills in that window. Never send them to the Mac for it.`,
  mac: `Have the owner's Mac password filled in to the macOS window that is asking for it, such as Safari's passkey window ("Enter the computer account password for the user …") or its system password sheet for Sign in with Apple. The owner types it on a private card, from any device; you never see it. Use this instead of sending them to the Mac, asking for a code, or looking for a saved password.

Call it as soon as that window is open, after its Continue button, and leave the window alone until this returns: don't move, click or close it. It fills in and confirms the window by itself. macOS closes such a window after about two minutes. If the result says it closed, open it again and call this again in the same turn, without asking. Never ask for this password in a message, and never type one there yourself. It can't approve windows that ask for an administrator.`,
}

const object = (properties = {}, required = Object.keys(properties)) => ({
  type: "object",
  additionalProperties: false,
  required,
  properties,
})
const text = (maxLength, description) => ({ type: "string", minLength: 1, maxLength, ...(description ? { description } : {}) })
const kinds = ["password", "new_password", "code"]
const asks = {
  password: "your password",
  new_password: "a password for your new account",
  code: "a code",
  vault_key: "the key for your vault",
  mac_password: "your Mac password",
}

const macProblems = {
  refused: "The Mac didn’t accept that password. Check it and try again.",
  closed: "The window on the Mac closed or changed. Nothing was filled in.",
  lost: "The connection to the Mac was lost. Check there whether it worked.",
  failed: "The Mac didn’t take the password. Nothing was filled in.",
  damaged: "The password didn’t arrive in one piece. Nothing was filled in.",
  long: "That is too long for a Mac password. Nothing was filled in.",
  limit: "The Mac refused three passwords. Unbound waits a day before it asks again, so macOS doesn’t lock you out.",
}

// Apps that don't know `mac_password` yet get the same card as for a website, so what is different is in its words.
const macCard = {
  note: "This is a macOS window, not a web page. No agent can read what you type into it.",
  closed: "The window on the Mac closed before you answered. Nothing was filled in.",
  gone: "That window can’t be filled in any more.",
  again: "To have it opened again, type anything below and tap Fill in. A new card follows.",
  stopped: "Tap Not now to close this card.",
}

const { pending } = shared
const unreachable = (error) => ["ENOENT", "ECONNREFUSED", "EACCES"].includes(error.code)
// Different project folders can load separate copies of the plugin and answer each other's cards.
const isPageChanged = (error) => error?.name === "PageChangedError"

const item = object({
  id: text(100), sessionID: text(200), rootID: text(200), kind: { type: "string", enum: Object.keys(asks) },
  service: text(80), reason: text(900), account: text(200), site: text(300), browser: text(40), askedAt: { type: "number" },
  // For the Mac's password: what to seal the password for, whether the window is gone, and whether there were too many wrong ones.
  key: text(100), closed: { type: "boolean" }, stopped: { type: "boolean" },
}, ["id", "sessionID", "rootID", "kind", "service", "reason", "askedAt"])
const vaultState = object({
  available: { type: "boolean" }, connected: { type: "boolean" }, vault: { type: "string" }, message: { type: "string" },
}, ["available", "connected"])

export default {
  id,
  async setup(ctx) {
    const options = ctx.options ?? {}
    const browsers = {
      ...(options.serverChrome ? { server: { name: "Chrome on the server", ...serverChrome(options.serverChrome) } } : {}),
      ...(options.ownerChrome ? { owner: { name: options.ownerChrome.name ?? "Your Chrome", ...ownerChrome(options.ownerChrome) } } : {}),
    }
    const names = Object.keys(browsers)
    const mac = options.mac
    if (names.length === 0 && !mac) return
    const passwords = options.passwordsSocket ? passwordsService(options.passwordsSocket) : undefined

    const hasMessages = Boolean(options.texts || options.mail)
    /** Where a code can arrive, for one call of the tool. */
    const sources = (call) => [
      ...(options.texts ? [texts(options.texts)] : []),
      ...(options.mail ? [mail(async (input, signal) => {
        const name = `${options.mail.server}_COMPOSIO_MULTI_EXECUTE_TOOL`
        const tool = (await ctx.tool.list()).find(({ id }) => id === name)
        if (!tool) throw new Error("Mail isn't connected.")
        return tool.execute(input, { ...call, signal, progress: async () => {} })
      })] : []),
    ]

    const rootOf = async (sessionID) => {
      let current = sessionID
      for (let depth = 0; depth < 10; depth++) {
        const parent = (await ctx.session.get({ sessionID: current }).catch(() => undefined))?.parentID
        if (!parent) break
        current = parent
      }
      return current
    }

    let events
    const changed = (request) =>
      events?.emit("changed", { sessionID: request.sessionID, rootID: request.rootID })?.catch?.(() => {})

    const notify = (request, body) =>
      ctx.experimental?.push?.send({
        id: request.id,
        // A tap opens this conversation: the main one, which shows the card, not the worker that asked.
        sessionID: request.rootID,
        body: body ?? `${request.service} needs ${asks[request.kind]}.`,
        attention: true,
      })?.catch?.(() => {})

    /** Shows the card and waits. `use` receives the value; a correctable failure leaves the card open. */
    const ask = async (call, details, use, onShown, alert) => {
      const answer = Promise.withResolvers()
      const request = {
        id: crypto.randomUUID(),
        sessionID: call.sessionID,
        rootID: await rootOf(call.sessionID),
        ...details,
        askedAt: Date.now(),
      }
      const stop = () => answer.resolve("stopped")
      call.signal.addEventListener("abort", stop)
      if (call.signal.aborted) stop()
      const entry = { request, use, busy: false, finish: answer.resolve, fail: answer.reject }
      pending.set(request.id, entry)
      try {
        changed(request)
        notify(request, alert)
        onShown?.(entry)
        const outcome = await answer.promise
        if (outcome === "stopped") throw new Error("This was stopped before the owner answered.")
        return outcome
      } finally {
        pending.delete(request.id)
        call.signal.removeEventListener("abort", stop)
        changed(request)
        ctx.experimental?.push?.clear([request.id])?.catch?.(() => {})
      }
    }
    const declined = { content: "The owner chose not to do this now. Don't ask again unless they bring it up. Continue with what doesn't need it." }

    // Unbound's server-chrome plugin keeps conversations out while the owner uses that Chrome, but only when a tool starts.
    const chrome = ctx.rpc({ id: "unbound.server-chrome", methods: { status: { input: object(), output: { type: "object" } } }, events: {} })
    const taken = async (browser) =>
      browser === "server" && Boolean((await chrome.status({}).catch(() => undefined))?.heldUntil)

    const fillFromVault = async (input, destination) => {
      if (!passwords || input.ask_owner) return undefined
      const { browser, tab, selectors, kind, account, service } = input
      if (await taken(browser)) throw new Error(takenOver)
      // Other tools can read the page while this is still busy, so checking starts before the value is typed.
      shared.filling++
      // Older services don't bind a fill to this document; don't ask them to try it.
      const result = await passwords("fillBound", { browser, tab, selectors, kind, account, service, destination })
        .catch((error) => ({ status: "failed", unreachable: unreachable(error) }))
      shared.filling--
      if (!result.unreachable) shared.vaultUsed = true
      shared.clean = new Set()
      const what = kind === "code" ? "code" : "password"
      if (result.status === "page_changed") throw new PageChangedError()
      if (result.status === "page_error") throw new PageError(result.message)
      if (result.status === "filled") {
        const saved = kind === "new_password" ? ` It is saved in 1Password, in ${result.vault}.` : ""
        return { content: `The ${what}${result.account ? ` for ${result.account}` : ""} is filled in at ${new URL(result.site).host}.${saved} Press the page's button to continue.` }
      }
      if (result.status === "choose") {
        return { content: `Nothing was filled in. These accounts are saved for this site: ${result.accounts.map((name) => name || "(no username)").join(", ")}. Call again with the right account, or with ask_owner if it is none of them.` }
      }
      // 1Password being away shouldn't stop the work: the owner can still answer the card.
      return undefined
    }

    const takenOver = "The owner has taken over this Chrome. Nothing was filled in. Stop here and wait for them to hand it back; then look at the page again before you act, because it may have changed."

    /** Looks for a code in texts and mail, first alone and then beside the card. `use` types it. */
    const fillFromMessages = async (call, browser, site, details, use, started) => {
      const host = site.hosts[0]
      const fingerprint = (code) => createHash("sha256").update(host).update("\0").update(code.replace(/[\s-]/g, "")).digest("hex")
      const isUsed = (code) => shared.codeAttempts.has(fingerprint(code))
      const watch = searchCodes(sources(call), site, { since: started - codeLife, started, used: shared.usedTexts, isUsed })
      const answered = new AbortController()
      const enter = async ({ code, at }) => {
        if (await taken(browser)) throw new Error(takenOver)
        if (call.signal.aborted || answered.signal.aborted || at <= Math.max(Date.now() - codeLife, shared.usedTexts.get(host) ?? 0)) return false
        // Reserve it before typing: another conversation can see the same mail or text at the same time.
        const key = fingerprint(code)
        if (shared.codeAttempts.has(key)) return false
        shared.codeAttempts.add(key)
        try {
          // A message may show it in two halves.
          const half = code.length / 2
          for (const gap of ["", " ", "-"]) hide(code.slice(0, half) + gap + code.slice(half), codeLife)
          await use(code, site.mailFlow?.pathname)
        } catch (error) {
          shared.codeAttempts.delete(key)
          throw error
        }
        shared.usedTexts.set(host, Math.max(at, shared.usedTexts.get(host) ?? 0))
        // A copy sent near the end of the code's life can itself be visible for another full search window.
        setTimeout(() => shared.codeAttempts.delete(key), 2 * codeLife).unref()
        return true
      }
      const next = async (signal, entry) => {
        while (!signal.aborted) {
          const found = await watch.next(signal)
          if (!found?.code || entry?.busy) return found?.ambiguous ? "ambiguous" : undefined
          if (entry) entry.busy = true
          try {
            if (await enter(found)) return "found"
          } catch (error) {
            if (entry) entry.busy = false
            throw error
          }
          if (entry) entry.busy = false
        }
      }
      try {
        const found = await next(AbortSignal.any([call.signal, AbortSignal.timeout(options.codeWaitMs ?? codeWait)]))
        if (call.signal.aborted) throw new Error("This was stopped before a code was found.")
        if (found === "found") return found
        return await ask(call, details, use, found === "ambiguous" ? undefined : async (entry) => {
          try {
            if (await next(answered.signal, entry) === "found") entry.finish("found")
          } catch (error) {
            if (isPageChanged(error)) entry.fail(error)
          }
        })
      } finally {
        answered.abort()
        watch.close()
      }
    }

    /** Only conversations of the projects in the settings, and the workers they started. */
    const mayUseMac = async (sessionID) => {
      const folder = (await ctx.session.get({ sessionID: await rootOf(sessionID) }).catch(() => undefined))?.location?.directory
      return typeof folder === "string" && mac.folders?.some((allowed) => folder === allowed || folder.startsWith(`${allowed}/`)) === true
    }

    const noWindow = {
      none: "There is no macOS password window open on the Mac that this can fill in. Open it first, then call this again right away. For a passkey or Sign in with Apple, use the Mac password sheet after the sign-in button, not the first sign-in screen. This cannot fill in a web form or a prompt asking for an administrator.",
      several: "More than one password window is open on the Mac, so it isn't clear which one is meant. Close the ones that aren't needed, then call this again.",
      locked: "The Mac's screen is locked, so nothing can be filled in there.",
      permission: `permission_missing: accessibility on ${mac?.name}`,
    }

    const tooManyWrong = () => shared.macRefused.filter((at) => Date.now() - at < 24 * 60 * 60_000).length >= 3

    const fillMac = async (call) => {
      if (!(await mayUseMac(call.sessionID))) throw new Error("The Mac password can't be used from this project.")
      if (shared.macWindowBusy) throw new Error("The owner already has a card for the Mac password, or one is about to open.")
      if (tooManyWrong()) throw new Error("The Mac refused three passwords within a day, so this stopped before macOS locks the owner out. Don't try again today. Tell the owner.")
      shared.macWindowBusy = true
      try { return await fillMacWindow(call) }
      finally { shared.macWindowBusy = false }
    }

    const fillMacWindow = async (call) => {
      // The app's name and the words on the card come from macOS, not from the conversation.
      const shown = ({ app, text, key }) => mac.sealed
        ? { service: app, reason: text, key }
        : { service: `your ${mac.name}`, site: app === "macOS" ? "macOS window" : `macOS window in ${app}`, reason: `${text}\n\n${macCard.note}` }
      let entry, current, closedAt
      const update = (changes) => {
        if (!entry) return
        Object.assign(entry.request, changes)
        changed(entry.request)
      }
      const close = (...words) => {
        closedAt = Date.now()
        update({ closed: true, ...(mac.sealed ? {} : { reason: words.join(" ") }) })
      }
      const window = macWindow(mac, {
        opened: (reply) => { current = reply; update(shown(reply)) },
        // "stopped" is this side ending it.
        closed: (state) => state !== "stopped" && close(state === "closed" ? macCard.closed : macCard.gone, macCard.again),
      })
      const stop = () => window.stop()
      call.signal.addEventListener("abort", stop)
      try {
        const first = await window.first
        if (first.state !== "open") throw new Error(noWindow[first.state] ?? `${mac.name} didn't answer. Nothing was filled in.`)
        const use = async (value) => {
          if (!mac.sealed && entry.request.stopped) return entry.finish("declined")
          // What was typed for the closed window is dropped. Just after it closed, the owner can't have read that yet.
          if (!mac.sealed && entry.request.closed && Date.now() - closedAt > 2000) return entry.finish("again")
          const sealed = mac.sealed ? value : await seal(value, current)
          if (!sealed) throw new PageError(macProblems.long)
          const result = await window.fill(sealed)
          if (result === "entered") return
          if (result === "refused") {
            shared.macRefused.push(Date.now())
            if (tooManyWrong()) {
              update({ stopped: true })
              close(macProblems.limit, macCard.stopped)
              window.stop()
              throw new PageError(macProblems.limit)
            }
          } else close(macCard.gone, macCard.again)
          throw new PageError(macProblems[result] ?? macProblems.lost)
        }
        const card = mac.sealed ? { kind: "mac_password", browser: mac.name } : { kind: "password" }
        const outcome = await ask(call, { ...card, ...shown(current) }, use, (shownEntry) => {
          entry = shownEntry
          entry.mac = true
          if (closedAt) close(macCard.closed, macCard.again)
        }, `${first.app} needs ${asks.mac_password}.`)
        if (entry.request.stopped) return { content: "The Mac refused three passwords, so this stopped before macOS locks the owner out. Don't try again today." }
        if (outcome === "declined") return declined
        if (outcome === "again") return { content: "The password window on the Mac closed before the owner was done. Nothing was filled in. They want to try again: open the same window again, then call this right away." }
        return { content: `The owner's password went into the password window of ${first.app} on ${mac.name}, and the window closed. That doesn't prove it was accepted: check that what needed it worked.` }
      } finally {
        call.signal.removeEventListener("abort", stop)
        stop()
      }
    }

    await ctx.tool.transform((tools) => {
      if (mac) tools.add({
        name: "fill_mac_password",
        description: descriptions.mac,
        options: { codemode: false },
        input: object(),
        execute: (_, call) => fillMac(call),
      })
      if (names.length) tools.add({
        name: "fill_password",
        description: mac ? descriptions.fill.replace("\n\n", () => `\n\n${descriptions.fillMac}\n\n`) : descriptions.fill,
        options: { codemode: false },
        input: object({
          kind: { type: "string", enum: kinds },
          service: text(80, "The service's name, such as Paperclip"),
          reason: text(200, "One short sentence for the owner: why it is needed now"),
          account: text(200, "The email or username it belongs to. Required for new_password."),
          browser: { type: "string", enum: names, description: "server: the server-chrome tools. owner: the browse tools." },
          tab: text(2000, "server: the tab's full current address. owner: the tab id from browse."),
          selectors: { type: "array", minItems: 1, maxItems: 10, items: text(300), description: "A CSS selector for each box, each matching one box" },
          ask_owner: { type: "boolean", description: "Ask the owner even if a login is saved, because the site refused it" },
          from_app: { type: "boolean", description: "The code comes from the owner's authenticator app, so it isn't in their texts or mail" },
        }, ["kind", "service", "reason", "browser", "tab", "selectors"]),
        execute: async (input, call) => {
          const started = Date.now()
          const { tab, selectors, kind } = input
          if (kind === "new_password" && !input.account) throw new Error("Pass account: the email or username for the new account.")
          const browser = browsers[input.browser]
          // The browser identifies the exact document the card and automatic lookups are for.
          const { pathname, ...destination } = await browser.inspect({ tab, selectors, kind })
          const { origin, topOrigin } = destination
          const filled = await fillFromVault(input, destination)
          if (filled) return filled
          const details = {
            kind,
            service: input.service,
            reason: input.reason,
            ...(input.account ? { account: input.account } : {}),
            site: origin,
            browser: browser.name,
          }
          const use = (value, boundPath) => browser.fill({ tab, selectors, kind, destination, value, pathname: boundPath })
          const site = kind === "code" && hasMessages && !input.ask_owner && !input.from_app
            ? siteOf(origin, input.service, topOrigin, pathname) : undefined
          const outcome = site?.hosts.length
            ? await fillFromMessages(call, input.browser, site, details, use, started)
            : await ask(call, details, use)
          if (outcome === "found") return { content: `The code sent to the owner is filled in at ${new URL(origin).host}. Press the page's button to continue. If the site refuses it, have it send a new one and call this again.` }
          if (outcome === "declined") return declined
          const unsaved = kind === "new_password" ? " Unbound didn't save it: the owner chose it and keeps it. Say so when you report back." : ""
          return { content: `The owner's ${kind === "code" ? "code" : "password"} is filled in at ${new URL(origin).host}.${unsaved} Press the page's button to continue.` }
        },
      })
      if (passwords) tools.add({
        name: "connect_1password",
        description: descriptions.connect,
        options: { codemode: false },
        input: object(),
        execute: async (_, call) => {
          const outcome = await ask(call, {
            kind: "vault_key",
            service: "1Password",
            reason: "Lets Unbound sign in and save new accounts by itself, with one vault.",
          }, connect)
          return outcome === "declined" ? declined : { content: "1Password is connected. fill_password now uses the logins in that vault." }
        },
      })
    })

    const connect = async (key) => {
      const state = await passwords("connect", { key }).catch(() => undefined)
      if (!state?.connected) throw new PageError(state?.message ?? "Saved passwords aren't working on this server.")
      return state
    }

    // Settings changes reload this plugin while the service keeps running, so ask. A service that isn't running holds no values.
    const mustCheck = async () => {
      if (!passwords) return false
      if (shared.vaultUsed === undefined && !shared.filling) {
        const answer = await passwords("hiding", {}, patience).catch((error) => {
          if (!unreachable(error)) throw error
        })
        if (typeof answer?.hiding === "boolean") shared.vaultUsed ??= answer.hiding
        else if (answer !== undefined) throw new Error("The passwords service couldn't say.")
      }
      return shared.filling > 0 || shared.vaultUsed === true
    }
    const check = async (texts) => {
      const checked = new Map()
      for (let rest = texts; rest.length > 0;) {
        let size = 0
        const end = rest.findIndex((text) => (size += text.length) > batch)
        const some = rest.slice(0, end < 0 ? undefined : Math.max(end, 1))
        const reply = await passwords("redact", { texts: some }, patience)
        some.forEach((text, index) => checked.set(text, reply.texts[index]))
        rest = rest.slice(some.length)
      }
      return checked
    }
    const scrub = async (value) => {
      const local = redact(value)
      const known = shared.clean
      if (!(await mustCheck())) return local
      const found = new Map()
      mapText(local, (text) => (found.set(text, ""), text))
      for (const text of found.keys()) found.set(text, createHash("sha256").update(text).digest("base64"))
      const checked = await check([...found.keys()].filter((text) => !known.has(found.get(text))))
      if (known.size > 100_000) known.clear()
      for (const [text, result] of checked) if (text === result) known.add(found.get(text))
      return mapText(local, (text) => checked.get(text) ?? text)
    }
    // OpenCode's errors aren't plain objects, so one with a value in it is made again: same kind, clean message, no cause or stack.
    const scrubError = async (error) => {
      const remake = (message) => new error.constructor({ message })
      try {
        if (!isHiding() && !(await mustCheck())) return error
        const found = [String(error.message), inspect(error, { depth: null, maxArrayLength: null, maxStringLength: null })]
        const clean = await scrub(found)
        return clean.every((text, index) => text === found[index]) ? error : remake(clean[0])
      } catch {
        return remake("This error was held back, because it couldn't be checked for passwords.")
      }
    }
    await ctx.tool.hook("execute.after", async (event) => {
      if (event.status !== "completed") {
        event.error = await scrubError(event.error)
        return
      }
      try {
        event.result = await scrub(event.result)
      } catch {
        // A password could be in there, and it couldn't be checked.
        event.result = { content: heldBack }
      }
    })

    // Not everything the model reads is a tool result: OpenCode sends a background command's output as a message.
    // Nothing may be thrown here, because that would fail the chat. Results were checked when they came in, so while
    // the service is away only those messages are held back.
    const opening = /^<background-result(?: (?:kind|id)="[^"]*")*/
    const withhold = (message) => {
      if (message.role !== "user" || !Array.isArray(message.content) || !message.content.some((part) => opening.test(part.text))) return message
      const content = message.content.map((part) => {
        const start = opening.exec(part.text)?.[0]
        return start ? { type: "text", text: `${start}>\n${heldBack}\n</background-result>` } : part
      })
      return Object.assign(Object.create(Object.getPrototypeOf(message)), message, { content })
    }
    const checked = async (parts) => {
      try {
        return await scrub(parts)
      } catch {
        return redact(parts).map(withhold)
      }
    }
    const ownerText = ownerRequests(ctx)
    await ctx.session.hook("prompt", rememberOwnerText)
    for (const kind of ["context", "compaction", "generate", "title"]) await ctx.session.hook(kind, async (event) => {
      const system = checked(event.system)
      const authorship = kind === "title" ? undefined : await ownerText(event)
      event.system = await system
      const messages = await checked(authorship?.checkable ?? event.messages)
      event.messages = authorship ? authorship.restore(messages) : messages
    })

    const vault = async (action) => {
      if (!passwords) return { available: false, connected: false }
      const state = await passwords(action).catch(() => ({ message: "Saved passwords aren't working on this server." }))
      return {
        available: true,
        connected: state.connected === true,
        ...(state.vault ? { vault: state.vault } : {}),
        ...(state.message ? { message: state.message } : {}),
      }
    }

    const registration = await ctx.rpc.register(
      {
        id,
        methods: {
          pending: { input: object(), output: object({ items: { type: "array", items: item } }) },
          answer: {
            input: object({ id: text(100), value: text(longest) }),
            output: object({ status: { type: "string", enum: ["filled", "gone", "failed"] }, message: { type: "string" } }, ["status"]),
          },
          decline: { input: object({ id: text(100) }), output: object({ status: { type: "string", enum: ["declined", "gone"] } }) },
          again: { input: object({ id: text(100) }), output: object({ status: { type: "string", enum: ["again", "gone"] } }) },
          vault: { input: object(), output: vaultState },
          disconnectVault: { input: object(), output: vaultState },
        },
        events: { changed: { schema: object({ sessionID: text(200), rootID: text(200) }) } },
      },
      {
        pending: async () => ({ items: [...pending.values()].map((entry) => entry.request) }),
        answer: async ({ id, value }) => {
          const entry = pending.get(id)
          if (!entry || entry.busy) return { status: "gone" }
          entry.busy = true
          // Nothing a conversation reads can show a Mac password, so it isn't kept here to look for.
          if (!entry.mac) hide(value, entry.request.kind === "code" ? codeLife : undefined)
          try {
            await entry.use(value)
            entry.finish("filled")
            return { status: "filled" }
          } catch (error) {
            if (!entry.mac && isPageChanged(error)) {
              entry.fail(error)
              // The app displays a failed answer's message; it ignores the message on "gone".
              return { status: "failed", message: error.message }
            }
            entry.busy = false
            // It may come from another project's copy of the class.
            return { status: "failed", message: error?.name === "PageError" ? error.message : "The page couldn't be filled in." }
          }
        },
        decline: async ({ id }) => {
          const entry = pending.get(id)
          if (!entry || entry.busy) return { status: "gone" }
          entry.finish("declined")
          return { status: "declined" }
        },
        // The window closed while the owner was typing.
        again: async ({ id }) => {
          const entry = pending.get(id)
          if (!entry || entry.busy || !entry.request.closed || entry.request.stopped) return { status: "gone" }
          entry.finish("again")
          return { status: "again" }
        },
        vault: () => vault("status"),
        disconnectVault: () => vault("disconnect"),
      },
    )
    events = registration?.events
  },
}
