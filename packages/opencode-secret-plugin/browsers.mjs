// Types a value into a page without it passing through a tool call, a file or a command line.
import { spawn } from "node:child_process"

const patience = 20_000

export class PageError extends Error {
  name = "PageError"
}

// Runs in the page. Only a box made for this kind of value may receive it.
const inspect = (selectors, kind) => {
  const problem = (box) => {
    const types = kind === "code" ? ["text", "tel", "number", "password"] : ["password"]
    if (!(box instanceof HTMLInputElement) || !types.includes(box.type) || box.disabled || box.readOnly) return "wrong"
    if (!box.checkVisibility({ visibilityProperty: true }) || box.closest("[inert]")) return "hidden"
  }
  // A page's own address, or that of the page that wrote an embedded form without one. A sandboxed form has none: "null".
  const origin = self.origin
  // The conversation often can't look inside an embedded form, so a selector that finds nothing gets the ones that would.
  const offers = () => [...document.querySelectorAll("input")].filter((box) => !problem(box)).flatMap((box) => {
    const names = ["id", "name", "autocomplete"].filter((name) => box.getAttribute(name))
    const selectors = names.map((name) => `input[${name}="${CSS.escape(box.getAttribute(name))}"]`)
    return selectors.find((selector) => selector.length <= 100 && document.querySelectorAll(selector).length === 1) ?? []
  }).slice(0, 8)
  for (const selector of selectors) {
    const found = document.querySelectorAll(selector)
    if (found.length === 0) return { problem: "missing", origin, offers: offers() }
    if (found.length > 1) return { problem: "several" }
    const wrong = problem(found[0])
    if (wrong) return { problem: wrong }
  }
  return { origin }
}

// Runs in the page, in one go: the box that was checked gets the value, or nothing does. Keys sent to the page would go
// to whatever has the focus by then, such as the email box, where the value can be read.
const enter = (inspect, selector, kind, origin, value) => {
  const found = inspect([selector], kind)
  if (found.problem || found.origin !== origin) return found
  const box = document.querySelector(selector)
  if (box.maxLength >= 0 && value.length > box.maxLength) return { problem: "short" }
  box.focus()
  box.select()
  if (document.activeElement !== box) return { problem: "hidden" }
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

const call = (work, ...values) => `(${work})(${values.map((value) => typeof value === "function" ? `(${value})` : JSON.stringify(value)).join(", ")})`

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
  if (!found || found.problem) {
    const offers = found?.offers?.length
      ? ` Boxes showing now: ${found.offers.map(({ origin, selector }) => `${selector} (${origin})`).join(", ")}.`
      : ""
    throw new PageError((problems[found?.problem] ?? "The page couldn't be read.") + offers)
  }
  if (!/^https?:/.test(found.origin)) throw new PageError("Only web pages can be filled in.")
  return found.origin
}

/** What goes into each box: the same password in all, or a character of the code in each. */
const share = (kind, selectors, value) => {
  if (kind !== "code") return selectors.map(() => value)
  if (selectors.length === 1) return [value]
  const characters = [...value.replace(/[\s-]/g, "")]
  if (characters.length !== selectors.length) throw new PageError(problems.uneven)
  return characters
}

/** Chrome on this server, through its debugging port on 127.0.0.1. */
export function serverChrome(endpoint, timeout = patience) {
  const open = async (tab) => {
    const pages = await fetch(`${endpoint}/json`, { signal: AbortSignal.timeout(timeout) })
      .then((reply) => reply.json())
      .catch(() => { throw new PageError("Chrome on the server isn't running.") })
    const matches = pages.filter((page) => page.type === "page" && page.url === tab)
    if (matches.length !== 1) throw new PageError(matches.length
      ? "Two tabs show that page. Close one of them first."
      : "No tab shows that page. Pass the tab's full current address.")
    return connect(matches[0].webSocketDebuggerUrl, timeout)
  }
  const find = ({ page, selectors, kind }) => {
    const form = (frame) => ({
      ...frame,
      inspect: () => frame.run(inspect, selectors, kind),
    })
    return page.main().then((main) => locate(form(main), async () => (await page.embedded()).map(form)))
  }
  return {
    inspect: async ({ tab, selectors, kind }) => {
      const page = await open(tab)
      try {
        return check((await find({ page, selectors, kind })).found)
      } finally {
        page.close()
      }
    },
    fill: async ({ tab, selectors, kind, origin, value }) => {
      const values = share(kind, selectors, value)
      const page = await open(tab)
      try {
        const { form, found } = await find({ page, selectors, kind })
        if (check(found) !== origin) throw new PageError("The page changed to another site.")
        for (const [index, selector] of selectors.entries()) {
          if (check(await form.run(enter, inspect, selector, kind, origin, values[index])) !== origin) throw new PageError("The page changed to another site.")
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
      if (reply.error) throw new PageError("Chrome refused to fill in the page.")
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
  const frame = (session, frameId, parent) => {
    const showing = async () => {
      if (!parent) return true
      const { backendNodeId } = await send("DOM.getFrameOwner", { frameId }, parent.session)
      const { object } = await send("DOM.resolveNode", { backendNodeId }, parent.session)
      return (await callOn(object.objectId, isShowing, [{ objectId: object.objectId }], parent.session)) && parent.showing()
    }
    return {
      session,
      id: frameId,
      showing,
      /** Functions among the values go along as functions. The page's own scripts can't see or change any of it. */
      run: async (work, ...values) => {
        const { executionContextId: contextId } = await send("Page.createIsolatedWorld", { frameId, worldName: "unbound" }, session)
        const passed = await Promise.all(values.map(async (value) => typeof value === "function"
          ? { objectId: result(await send("Runtime.evaluate", { expression: `(${value})`, contextId }, session)).objectId }
          : { value }))
        const { objectId } = result(await send("Runtime.evaluate", { expression: "globalThis", contextId }, session))
        return callOn(objectId, work, passed, session)
      },
    }
  }
  const tree = async (session, parentOf) => {
    const frames = []
    const add = ({ frame: { id }, childFrames = [] }, parent) => {
      const here = frame(session, id, parent)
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
      all(sessionId, frames.find(({ id }) => id === targetInfo.parentFrameId) ?? frames[0]).catch(() => [])))
    return [...frames, ...deeper.flat()]
  }
  return {
    close: () => socket.close(),
    main: async () => (await tree())[0],
    embedded: async () => (await all()).slice(1),
  }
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
    return JSON.parse(line.slice(line.indexOf(mark) + mark.length))
  }
  // Browse runs one script at a time, so the whole search goes along with it.
  const find = (selectors, kind) => `
    const isShowing = ${isShowing}
    const form = (frame) => ({
      frame,
      inspect: () => frame.evaluate(${JSON.stringify(call(inspect, selectors, kind))}),
      showing: async () => {
        for (let here = frame; here.parentFrame(); here = here.parentFrame()) {
          if (!(await (await here.frameElement()).evaluate(isShowing))) return false
        }
        return true
      },
    })
    const main = page.mainFrame()
    let { form: target, found } = await (${locate})(form(main), async () => page.frames().filter((frame) => frame !== main).map(form))`
  return {
    inspect: async ({ tab, selectors, kind }) => check(await act(tab, `${find(selectors, kind)}; return found`)),
    fill: async ({ tab, selectors, kind, origin, value }) => {
      const values = share(kind, selectors, value)
      const steps = selectors.map((selector, index) => `
        if (found.problem || found.origin !== ${JSON.stringify(origin)}) return found
        found = await target.frame.evaluate(${JSON.stringify(call(enter, inspect, selector, kind, origin, values[index]))})`)
      const found = await act(tab, `${find(selectors, kind)}; ${steps.join("\n")}; return found`)
      if (check(found) !== origin) throw new PageError("The page changed to another site.")
    },
  }
}
