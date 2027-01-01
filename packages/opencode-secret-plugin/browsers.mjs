// Types a value into a page without it passing through a tool call, a file or a command line.
import { spawn } from "node:child_process"
import { randomUUID } from "node:crypto"

const patience = 20_000

export class PageError extends Error {
  name = "PageError"
}

export class PageChangedError extends PageError {
  name = "PageChangedError"
  constructor(message = "The page changed. Inspect it and call again.") {
    super(message)
  }
}

// Runs in the page. Only a box made for this kind of value may receive it.
const inspect = (selectors, kind) => {
  const problem = (box) => {
    const types = kind === "code" ? ["text", "tel", "number", "password"] : ["password"]
    if (!(box instanceof HTMLInputElement) || !types.includes(box.type) || box.disabled || box.readOnly) return "wrong"
    if (!box.checkVisibility({ visibilityProperty: true }) || box.closest("[inert]")) return "hidden"
  }
  // The conversation often can't look inside an embedded form, so a selector that finds nothing gets the ones that would.
  const offers = () => [...document.querySelectorAll("input")].filter((box) => !problem(box)).flatMap((box) => {
    const names = ["id", "name", "autocomplete"].filter((name) => box.getAttribute(name))
    const selectors = names.map((name) => `input[${name}="${CSS.escape(box.getAttribute(name))}"]`)
    return selectors.find((selector) => selector.length <= 100 && document.querySelectorAll(selector).length === 1) ?? []
  }).slice(0, 8)
  for (const selector of selectors) {
    const found = document.querySelectorAll(selector)
    if (found.length === 0) return { problem: "missing", offers: offers() }
    if (found.length > 1) return { problem: "several" }
    const wrong = problem(found[0])
    if (wrong) return { problem: wrong }
  }
  return {}
}

// Runs in the page, in one go: the box that was checked gets the value, or nothing does. Keys sent to the page would go
// to whatever has the focus by then, such as the email box, where the value can be read.
const enter = (inspect, selector, kind, value, pathname) => {
  if (pathname && location.pathname !== pathname) return { problem: "changed" }
  const found = inspect([selector], kind)
  if (found.problem) return found
  const box = document.querySelector(selector)
  if (box.maxLength >= 0 && value.length > box.maxLength) return { problem: "short" }
  box.focus()
  box.select()
  if (document.activeElement !== box) return { problem: "hidden" }
  if (pathname && location.pathname !== pathname) return { problem: "changed" }
  return document.execCommand("insertText", false, value) ? found : { problem: "refused" }
}

// Runs in the page that embeds a form, on the frame around it.
const isShowing = (frame) => frame.checkVisibility({ visibilityProperty: true }) && !frame.closest("[inert]")

/**
 * The one form with these boxes: in the page itself, or else embedded in it. `frames()` lists the embedded ones.
 * Each form has `inspect()`, and an embedded one `showing()`. One that goes away or doesn't answer is passed over.
 */
const locate = async (main, frames) => {
  const found = await main.inspect()
  if (found.problem !== "missing") return { form: main, found }
  const looks = await Promise.all((await frames()).map(async (form) => {
    try {
      const found = await form.inspect()
      if (found.problem === "missing" && !found.offers.length) return []
      return (await form.showing()) ? [{ form, found }] : found.problem === "missing" ? [] : [{ form, found: { problem: "hidden" } }]
    } catch {
      return []
    }
  }))
  const forms = looks.flat()
  const matches = forms.filter(({ found }) => found.problem !== "missing")
  const usable = matches.filter(({ found }) => !found.problem)
  if (usable.length > 1) return { found: { problem: "forms" } }
  if (matches.length) return usable[0] ?? matches[0]
  const offers = [found, ...forms.map(({ found }) => found)].flatMap(({ origin, offers }) => offers.map((selector) => ({ origin, selector })))
  return { found: { problem: "missing", offers: offers.slice(0, 8) } }
}

const problems = {
  missing: "A box wasn't found on that page. Look at the page again and pass a CSS selector for each box.",
  forms: "More than one embedded form on that page has such a box. Pass a more exact CSS selector.",
  several: "A selector matched more than one box. Pass a CSS selector that matches exactly one.",
  wrong: "That isn't a box for this kind of value. Passwords only go into password boxes.",
  hidden: "That box isn't showing on the page, or can't be typed in yet. Finish the step before it, then look at the page again.",
  short: "What has to go in is longer than that box. If the page has a box for each character, pass a selector for each, in order.",
  uneven: "The code doesn't have one character for each of those boxes.",
  refused: "The page didn't take what was typed.",
}
const check = (found) => {
  if (found?.problem === "changed") throw new PageChangedError()
  if (!found || found.problem) {
    const offers = found?.offers?.length
      ? ` Boxes showing now: ${found.offers.map(({ origin, selector }) => `${selector} (${origin})`).join(", ")}.`
      : ""
    throw new PageError((problems[found?.problem] ?? "The page couldn't be read.") + offers)
  }
  return found
}

const webOrigin = (address, origin) => {
  try {
    const url = new URL(address)
    if (["https:", "http:"].includes(url.protocol) && url.origin === origin) return origin
  } catch {}
}
const inlineAddress = (address) => /^about:(?:blank|srcdoc)(?:[?#]|$)/.test(address)
const bindingOf = (top, target) => ({ origin: target?.origin, topOrigin: top.origin, top: top.id, document: target?.id })
const destinationOf = (top, target) => {
  if (!target?.origin || !top?.origin || !target.id || !top.id) throw new PageError("Only web pages can be filled in.")
  return bindingOf(top, target)
}
const matchesTop = (expected, top) => expected.top === top.id && expected.topOrigin === top.origin
const matchesDocument = (expected, form) => expected.document === form?.id && expected.origin === form?.origin
export const sameDestination = (expected, current) => {
  if (!expected || expected.origin !== current.origin || expected.topOrigin !== current.topOrigin ||
      expected.top !== current.top || expected.document !== current.document) {
    throw new PageChangedError()
  }
}

/** What goes into each box: the same password in all, or a character of the code in each. */
const share = (kind, selectors, value) => {
  if (kind !== "code") return selectors.map(() => value)
  if (selectors.length === 1) return [value]
  const characters = [...value.replace(/[\s-]/g, "")]
  if (characters.length !== selectors.length) throw new PageError(problems.uneven)
  return characters
}

const tabAddress = (address) => {
  if (typeof address !== "string") return
  try {
    const url = new URL(address)
    if (url.protocol === "http:" || url.protocol === "https:") return url
  } catch {}
}
const tabPath = (path) => path?.replace(/\/$/, "")
const sameRoute = (address, origin, path) =>
  address?.origin === origin && tabPath(address?.pathname) === tabPath(path)

/** Chrome on this server, through its debugging port on 127.0.0.1. */
export function serverChrome(endpoint, timeout = patience) {
  const open = async (tab, filling = false) => {
    const pages = await fetch(`${endpoint}/json`, { signal: AbortSignal.timeout(timeout) })
      .then((reply) => reply.json())
      .catch(() => { throw new PageError("Chrome on the server isn't running.") })
    const tabs = pages.filter((page) => page.type === "page").map((page) => ({ page, address: tabAddress(page.url) }))
    const exact = tabs.filter(({ page }) => page.url === tab)
    const wanted = tabAddress(tab)
    const matches = exact.length || !wanted || wanted.username || wanted.password ? exact
      : tabs.filter(({ address }) => address && !address.username && !address.password && sameRoute(address, wanted.origin, wanted.pathname))
    if (matches.length !== 1) {
      if (filling) throw new PageChangedError()
      const addresses = [...new Set(tabs.flatMap(({ address }) => address ? [`${address.origin}${address.pathname}`] : []))]
      const problem = matches.length
        ? "More than one tab matches that page. Close the other matching tabs, or use the exact current address from Chrome's tab list."
        : "No tab matches that address. Check which tab shows the sign-in page, then call again with its current address."
      const listed = addresses.length
        ? ` Open web tabs (without queries or fragments):\n${addresses.join("\n")}`
        : " No web tabs are open."
      throw new PageError(problem + listed)
    }
    const { page, address } = matches[0]
    if (!address) throw new PageError("Only web pages can be filled in.")
    return { page: await connect(page.webSocketDebuggerUrl, timeout), address }
  }
  const find = async ({ page, address, selectors, kind }, expected) => {
    const form = (frame) => ({
      ...frame,
      inspect: async () => ({ ...await frame.run(inspect, selectors, kind), origin: frame.origin }),
    })
    const main = await page.main()
    if (!sameRoute(address, main.origin, main.pathname) || (expected && !matchesTop(expected, main))) {
      throw new PageChangedError()
    }
    let seen
    const embedded = async () => seen ??= await page.embedded()
    const selected = await locate(form(main), async () => (await embedded()).frames.map(form))
    if (expected && selected.found.problem && !matchesDocument(expected, main)) {
      // A box can disappear without changing the document. Check for that document even if it no longer offers any boxes.
      const { frames, complete } = await embedded()
      if (complete && !frames.some((frame) => matchesDocument(expected, frame))) throw new PageChangedError()
    }
    if (expected && !selected.found.problem) sameDestination(expected, bindingOf(main, selected.form))
    return { main, ...selected }
  }
  return {
    inspect: async ({ tab, selectors, kind, destination }) => {
      const { page, address } = await open(tab, Boolean(destination))
      try {
        const { main, form, found } = await find({ page, address, selectors, kind }, destination)
        check(found)
        return { ...destinationOf(main, form), pathname: form.pathname }
      } finally {
        page.close()
      }
    },
    fill: async ({ tab, selectors, kind, destination, value, pathname }) => {
      const values = share(kind, selectors, value)
      if (!destination) throw new PageChangedError()
      const { page, address } = await open(tab, true)
      try {
        const { form, found } = await find({ page, address, selectors, kind }, destination)
        check(found)
        for (const [index, selector] of selectors.entries()) {
          check(await form.run(enter, inspect, selector, kind, values[index], pathname ?? null))
        }
      } finally {
        page.close()
      }
    },
  }
}

async function connect(url, timeout) {
  const socket = new WebSocket(url)
  const waiting = new Map()
  const fail = () => {
    for (const { reject } of waiting.values()) reject(new PageError("Chrome closed the page."))
    waiting.clear()
  }
  await new Promise((resolve, reject) => {
    const refuse = () => reject(new PageError("Chrome on the server didn't answer."))
    setTimeout(refuse, timeout).unref()
    socket.onopen = resolve
    socket.onerror = refuse
    socket.onclose = () => (refuse(), fail())
  })
  const attached = []
  socket.onmessage = ({ data }) => {
    const message = JSON.parse(data)
    if (message.method === "Target.attachedToTarget") attached.push({ inside: message.sessionId, ...message.params })
    waiting.get(message.id)?.resolve(message)
    waiting.delete(message.id)
  }
  let last = 0
  // `sessionId` names an embedded form that Chrome runs on its own. One that doesn't answer mustn't end the rest.
  const send = async (method, params, sessionId) => {
    // A closed socket drops what it is given without a word, so nothing would ever answer.
    if (socket.readyState !== WebSocket.OPEN) throw new PageError("Chrome closed the page.")
    const id = ++last
    const timer = sessionId
      ? setTimeout(() => waiting.get(id)?.reject(new PageError("An embedded form didn't answer.")), Math.min(timeout, 3000))
      : setTimeout(() => (fail(), socket.close()), timeout)
    try {
      const reply = await new Promise((resolve, reject) => {
        waiting.set(id, { resolve, reject })
        socket.send(JSON.stringify({ id, method, params, sessionId }))
      })
      if (reply.error) {
        const { code, message } = reply.error
        const stale = (method === "Page.createIsolatedWorld" && message === "No frame for given id found") ||
          (method.startsWith("Runtime.") && message === "Cannot find context with specified id") ||
          (method === "Runtime.callFunctionOn" && message === "Cannot find object with given id")
        if (code === -32000 && stale) throw new PageChangedError()
        throw new PageError("Chrome refused to fill in the page.")
      }
      return reply.result
    } finally {
      clearTimeout(timer)
      waiting.delete(id)
    }
  }
  const result = ({ result, exceptionDetails }) => {
    if (exceptionDetails) throw new PageError("That selector isn't valid CSS.")
    return result
  }
  /** Runs `work` on something in the page. The values go along as data, so they aren't in a script that Chrome keeps. */
  const callOn = async (objectId, work, values, session) =>
    result(await send("Runtime.callFunctionOn", {
      objectId,
      functionDeclaration: `function (...values) { return (${work})(...values) }`,
      arguments: values,
      returnByValue: true,
    }, session)).value
  const frame = (session, info, parent) => {
    const { id: frameId, loaderId, url, securityOrigin } = info
    // CDP attests both the effective origin and the direct parent. An inline URL by itself proves neither.
    const web = webOrigin(url, securityOrigin)
    const origin = web ?? (inlineAddress(url) && parent?.origin &&
      info.parentId === parent.frameId && securityOrigin === parent.origin ? securityOrigin : undefined)
    const showing = async () => {
      if (!parent) return true
      const { backendNodeId } = await send("DOM.getFrameOwner", { frameId }, parent.session)
      const { object } = await send("DOM.resolveNode", { backendNodeId }, parent.session)
      return (await callOn(object.objectId, isShowing, [{ objectId: object.objectId }], parent.session)) && parent.showing()
    }
    return {
      session,
      frameId,
      id: `${frameId}:${loaderId}`,
      origin: loaderId ? origin : undefined,
      pathname: web ? new URL(url).pathname : undefined,
      showing,
      /** Functions among the values go along as functions. The page's own scripts can't see or change any of it. */
      run: async (work, ...values) => {
        const { executionContextId: contextId } = await send("Page.createIsolatedWorld", { frameId, worldName: "unbound" }, session)
        const passed = await Promise.all(values.map(async (value) => typeof value === "function"
          ? { objectId: result(await send("Runtime.evaluate", { expression: `(${value})`, contextId }, session)).objectId }
          : { value }))
        const { objectId } = result(await send("Runtime.evaluate", { expression: "globalThis", contextId }, session))
        // Pin the execution object first, then attest its frame's current loader. Chrome won't run this
        // function on a replacement document if it navigates between this check and the call.
        const current = (await tree(session, parent)).find((each) => each.frameId === frameId)
        if (current?.id !== `${frameId}:${loaderId}` || current.origin !== origin) throw new PageChangedError()
        return callOn(objectId, work, passed, session)
      },
    }
  }
  const tree = async (session, parentOf) => {
    const frames = []
    const add = ({ frame: info, childFrames = [] }, parent) => {
      const here = frame(session, info, parent)
      frames.push(here)
      for (const child of childFrames) add(child, here)
    }
    add((await send("Page.getFrameTree", {}, session)).frameTree, parentOf)
    return frames
  }
  /** Embedded forms from another site run on their own in Chrome, each with its own connection. */
  const all = async (session, parent) => {
    const frames = await tree(session, parent)
    await send("Target.setAutoAttach", { autoAttach: true, waitForDebuggerOnStart: false, flatten: true }, session)
    const others = attached.filter(({ inside, targetInfo }) => inside === session && targetInfo.type === "iframe")
    const deeper = await Promise.all(others.map(({ sessionId, targetInfo }) =>
      all(sessionId, frames.find(({ frameId }) => frameId === targetInfo.parentFrameId) ?? frames[0])
        .catch(() => ({ frames: [], complete: false }))))
    return { frames: [...frames, ...deeper.flatMap(({ frames }) => frames)], complete: deeper.every(({ complete }) => complete) }
  }
  return {
    close: () => socket.close(),
    main: async () => (await tree())[0],
    embedded: async () => {
      const { frames, complete } = await all()
      return { frames: frames.slice(1), complete }
    },
  }
}

// Runs only in Browse's isolated world. For an inline document, the effective origin must also match Chrome's
// direct ancestor origin and the parent we inspected. The document marker lives on the isolated DOM wrapper:
// the page cannot read or copy it, and its replacement, even at the same URL, doesn't inherit it.
const ownerDocument = (seed, parentOrigin, inlineAddress) => {
  const url = location
  const effective = globalThis.origin
  const origin = /^(https?):$/.test(url.protocol) && url.origin === effective ? effective
    : inlineAddress(url.href) && parentOrigin && parentOrigin === effective && url.ancestorOrigins[0] === effective ? effective : null
  const key = Symbol.for("unbound.secret.document")
  if (seed && !document[key]) Object.defineProperty(document, key, { value: seed })
  return { origin, id: document[key], pathname: origin === url.origin ? url.pathname : undefined }
}

/** The owner's own Chrome, through OpenCode Browse. The script goes in on stdin, which other programs can't list. */
export function ownerChrome({ command, environment }) {
  const run = (tab, code) =>
    new Promise((resolve, reject) => {
      const child = spawn(command, ["execute", "--file", "-", "--tab", tab], {
        env: { ...process.env, ...environment },
        stdio: ["pipe", "pipe", "ignore"],
        timeout: patience * 2,
      })
      let output = ""
      child.stdout.setEncoding("utf8").on("data", (text) => (output += text))
      child.stdin.on("error", () => {})
      child.on("error", () => reject(new PageError("OpenCode Browse isn't available on this server.")))
      // What Browse prints on a failure can repeat the script, so none of it is passed on.
      child.on("close", (status) => status === 0
        ? resolve(output)
        : reject(new PageError("Chrome couldn't do that. Check that the tab is still open and is yours.")))
      child.stdin.end(code)
    })
  const mark = "unbound-secret:"
  const act = async (tab, body) => {
    const output = await run(tab, `const result = await (async () => { ${body} })(); return ${JSON.stringify(mark)} + JSON.stringify(result) + "\\n"`)
    const line = output.split("\n").find((text) => text.includes(mark))
    if (!line) throw new PageError("Chrome didn't answer.")
    try {
      return JSON.parse(line.slice(line.indexOf(mark) + mark.length))
    } catch {
      throw new PageError("Chrome didn't answer.")
    }
  }
  // Use Browse's native frame selector and isolated eval, rather than the Playwright-style page.frames()
  // adapter, which lists only the main frame. The frame selector is just a way to reach a document, never proof of its identity.
  const find = (selectors, kind, destination) => `
    const evaluate = (frame, expression, arg) => browse.eval({ frame, expression, arg, world: "isolated" })
    const field = ${JSON.stringify({ selectors, kind })}
    const seed = ${JSON.stringify(randomUUID())}
    const expected = ${JSON.stringify(destination ?? null)}
    async function make(frame, visible, path, parentOrigin) {
      const here = await evaluate(frame, ${JSON.stringify(`(_, { seed, path, field, parentOrigin }) => ({
        ...(${ownerDocument})(seed + ":" + path, parentOrigin, ${inlineAddress}),
        ...(${inspect})(field.selectors, field.kind),
        children: Array.from(document.querySelectorAll("iframe,frame"), ${isShowing}),
      })`)}, { seed, path, field, parentOrigin })
      const form = { frame, path, visible, parentOrigin, ...here, inspect: () => here, showing: () => visible }
      return form
    }
    const url = page.url()
    const main = await make(undefined, true, "")
    async function embedded(main) {
      const forms = []
      let complete = true
      const walk = async (parent) => {
        await Promise.all(parent.children.map(async (showing, index) => {
          const frame = (parent.frame ? parent.frame + " >> internal:control=enter-frame >> " : "") + "css=iframe,frame >> nth=" + index
          const child = await make(frame, parent.visible && showing, parent.path + "/" + index, parent.origin).catch(() => null)
          if (!child) { complete = false; return }
          forms.push(child)
          await walk(child)
        }))
      }
      await walk(main)
      return { forms, complete }
    }
    let seen
    const frames = async () => (seen ??= await embedded(main)).forms
    const { form: target, found } = await (${locate})(main, frames)
    const result = { found, topMatches: main.origin && (url === main.origin || url.startsWith(main.origin + "/")),
      main: { id: main.id, origin: main.origin }, target: target && { id: target.id, origin: target.origin, pathname: target.pathname } }
    const sameTop = (form) => (${matchesTop})(expected, form)
    const sameDocument = (form) => (${matchesDocument})(expected, form)
    const changed = { ...result, found: { problem: "changed" } }
    const absent = ({ forms, complete }) => complete && !forms.some(sameDocument)
    const selection = await (async () => {
      if (!expected) return result
      if (!result.topMatches || !sameTop(main)) return changed
      if (!found.problem) return sameDocument(target) ? result : changed
      if (!sameDocument(main) && absent(seen ??= await embedded(main))) return changed
      return result
    })()
  `
  const checked = ({ found, topMatches, main, target }) => {
    check(found)
    if (!topMatches && main.origin) throw new PageChangedError()
    return { ...destinationOf(main, target), pathname: target?.pathname }
  }
  return {
    inspect: async ({ tab, selectors, kind, destination }) => checked(await act(tab, `${find(selectors, kind, destination)}; return selection`)),
    fill: async ({ tab, selectors, kind, destination, value, pathname }) => {
      const values = share(kind, selectors, value)
      if (!destination) throw new PageChangedError()
      const step = `(_, { expectedDocument, origin, parentOrigin, selector, kind, value, pathname }) => {
        const current = (${ownerDocument})(undefined, parentOrigin, ${inlineAddress})
        if (current.id !== expectedDocument || current.origin !== origin) return { problem: "changed" }
        return (${enter})(${inspect}, selector, kind, value, pathname)
      }`
      const result = await act(tab, `${find(selectors, kind, destination)}
        if (selection.found.problem) return selection
        for (const [index, selector] of field.selectors.entries()) {
          let at
          try {
            at = await evaluate(target.frame, ${JSON.stringify(step)}, {
              expectedDocument: expected.document, origin: expected.origin, parentOrigin: target.parentOrigin,
              selector, kind: field.kind, value: ${JSON.stringify(values)}[index], pathname: ${JSON.stringify(pathname ?? null)},
            })
          } catch (error) {
            // A detached frame may fail before the atomic check can report its old marker as stale.
            const top = await make(undefined, true, "").catch(() => null)
            if (top && (!sameTop(top) || (!sameDocument(top) && absent(await embedded(top))))) return changed
            throw error
          }
          if (!at || at.problem) return { ...result, found: at ?? { problem: "changed" } }
        }
        return result
      `)
      sameDestination(destination, checked(result))
    },
  }
}
