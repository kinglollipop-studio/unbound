// Takes pictures of a page the way Unbound shows it, so an agent can see what it made. Needs Chrome, and no packages.
import { spawn } from "node:child_process"
import http from "node:http"
import { access, constants, mkdtemp, rm } from "node:fs/promises"
import { tmpdir } from "node:os"
import path from "node:path"

// The app serves an artifact through unbound-artifact: with these rules (OCArtifactPage).
// A local server stands in for that scheme, so every file carries the same policy and headers.
const HOST = "artifact.unbound.test"

export const POLICY = [
  "default-src 'none'",
  "script-src {origin} blob: 'unsafe-inline' 'unsafe-eval'",
  "style-src {origin} 'unsafe-inline'",
  "img-src {origin} data: blob:",
  "font-src {origin} data:",
  "media-src {origin} data: blob:",
  "connect-src {origin} data: blob:",
  "worker-src blob:",
  "frame-src {origin} blob: data:",
  "base-uri 'none'",
  "form-action 'none'",
]

export function policy(origin) {
  return POLICY.map((directive) => directive.replaceAll("{origin}", origin)).join("; ")
}

// The same single byte range answer as OCArtifactPage (OCArtifactSandbox.byteRange).
export function byteRange(header, length) {
  if (header == null) return { kind: "full" }
  const value = String(header).trim()
  if (!value.toLowerCase().startsWith("bytes=")) return { kind: "full" }
  const list = value.slice("bytes=".length).trim()
  const dash = list.indexOf("-")
  if (list.includes(",") || dash < 0) return { kind: "full" }
  const first = list.slice(0, dash).trim()
  const second = list.slice(dash + 1).trim()
  const parse = (text) => /^\+?\d+$/.test(text) ? Number(text) : null
  if (!first) {
    const suffix = parse(second)
    if (suffix === null || suffix <= 0) return { kind: "full" }
    if (length <= 0) return { kind: "unsatisfiable" }
    return { kind: "partial", start: Math.max(0, length - suffix), end: length - 1 }
  }
  const start = parse(first)
  if (start === null) return { kind: "full" }
  if (!second) {
    if (start >= length) return { kind: "unsatisfiable" }
    return { kind: "partial", start, end: length - 1 }
  }
  const end = parse(second)
  if (end === null || end < start) return { kind: "full" }
  if (start >= length) return { kind: "unsatisfiable" }
  return { kind: "partial", start, end: Math.min(end, length - 1) }
}

// The same script the app adds to every frame (OCArtifactSandbox.withoutPeerConnections).
export const PEER_SCRIPT = `
for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection']) {
  Object.defineProperty(window, name, { value: undefined, writable: false, configurable: false });
}
`

// The app has no dialog panels, no new window and no download delegate. Behave like it and say so in a note.
// Links with target=_blank to https already reach the app's link handler, so only direct window.open() calls are noted.
export const APP_SCRIPT = `
(() => {
  const report = console.log.bind(console);
  const used = new Set();
  const note = (name) => { if (!used.has(name)) { used.add(name); report("__unboundLook:" + name); } };
  window.alert = function alert(message) { note("alert"); };
  window.confirm = function confirm(message) { note("confirm"); return false; };
  window.prompt = function prompt(message, fallback) { note("prompt"); return null; };
  window.open = function open(url, target, features) { note("window.open"); return null; };
  const click = HTMLAnchorElement.prototype.click;
  HTMLAnchorElement.prototype.click = function clickAnchor(...args) {
    if (this.hasAttribute && this.hasAttribute("download")) note("download");
    return click.apply(this, args);
  };
})();
`

export const VIEWS = {
  phone: { width: 390, height: 844, dark: false, most: 2600 },
  wide: { width: 1100, height: 800, dark: true, most: 1900 },
  // The other half of day and night: only the beginning, and smaller, to judge the colors.
  phoneNight: { width: 390, height: 844, dark: true, most: 1500, glance: "phone" },
  wideDay: { width: 1100, height: 800, dark: false, most: 1200, glance: "wide" },
  slides: { width: 1280, height: 720, dark: false, most: 720 * 8 },
}

const works = (file) => access(file, constants.X_OK).then(() => true, () => false)
export async function findChrome(chosen) {
  for (const place of [chosen, process.env.CHROME_PATH, "/usr/bin/google-chrome", "/usr/bin/chromium", "/usr/bin/chromium-browser", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"])
    if (place && (await works(place))) return place
}

const EDGE = "margin:0 auto;padding:24px 20px"
const COLUMN = "max-width:42em;" + EDGE

// What the app puts in front of every HTML page (OCArtifactPage.head and page).
function designed(page) {
  return /<html\b[^>]*data-look\s*=\s*["']?own/i.test(page)
    || /(^|[}\s,>])body\b[^{}<]*\{[^}]*(padding|margin|display\s*:\s*(flex|grid))/i.test(page)
}

function wide(page) {
  return /[;\s"'](display\s*:\s*(inline-)?(flex|grid)|max-width\s*:\s*(?!100%))|\d[dls]?v[wh]\s*[;}),"']|<canvas\b/i.test(page)
}

function page(html, origin) {
  const text = String(html)
  const colored = text.includes("color") || text.includes("background") || text.includes("stylesheet")
  const dark = !colored || text.includes("prefers-color-scheme")
  const body = designed(text) ? "margin:0" : wide(text) ? EDGE : COLUMN
  return `<!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="${policy(origin)}">
<meta http-equiv="x-dns-prefetch-control" content="off">
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>@layer app{:where(:root){color-scheme:${dark ? "light dark" : "light"}}:where(body){font:17px/1.55 -apple-system,system-ui,sans-serif;${body};overflow-wrap:break-word}:where(body>:not(section,.slide,script,style)){max-width:100%}:where(img,svg,video){max-width:100%;height:auto}}</style>

${text}`
}

const TYPES = {
  html: "text/html; charset=utf-8", htm: "text/html; charset=utf-8", svg: "image/svg+xml",
  js: "text/javascript; charset=utf-8", mjs: "text/javascript; charset=utf-8", cjs: "text/javascript; charset=utf-8",
  css: "text/css; charset=utf-8", json: "application/json; charset=utf-8", txt: "text/plain; charset=utf-8",
  png: "image/png", jpg: "image/jpeg", jpeg: "image/jpeg", webp: "image/webp", gif: "image/gif", avif: "image/avif",
  mp4: "video/mp4", webm: "video/webm", mov: "video/quicktime", m4v: "video/x-m4v",
  mp3: "audio/mpeg", wav: "audio/wav", m4a: "audio/mp4", ogg: "audio/ogg",
  woff2: "font/woff2", woff: "font/woff", ttf: "font/ttf", otf: "font/otf",
}

function contentType(name) {
  return TYPES[path.posix.extname(name).slice(1).toLowerCase()] ?? "application/octet-stream"
}

// Serves the artifact's files the way the app's scheme handler does, and nothing else.
async function serve(files, entry) {
  const prepared = new Map()
  for (const [name, value] of Object.entries(files)) {
    const clean = path.posix.normalize(name)
    if (clean.startsWith("../") || clean === ".." || path.posix.isAbsolute(name) || name.startsWith("/")) throw new Error(`${name} leaves the artifact's folder.`)
    prepared.set(clean, Buffer.from(value))
  }
  const folder = path.posix.dirname(entry).split("/").filter((part) => part && part !== ".")
  const allowed = (name) => {
    const parts = name.split("/")
    return parts.length > folder.length && folder.every((part, i) => parts[i] === part) && prepared.has(name)
  }
  let origin = ""
  const server = http.createServer((request, response) => {
    if (request.method !== "GET" && request.method !== "HEAD") return response.writeHead(405).end()
    let name
    try { name = decodeURIComponent(new URL(request.url, origin).pathname).replace(/^\/+/, "") } catch { return response.writeHead(400).end() }
    if (name === "favicon.ico" && !allowed(name)) return response.writeHead(204).end()
    if (!allowed(name)) return response.writeHead(404, { "Content-Type": "text/plain; charset=utf-8" }).end("Not found")
    const type = contentType(name)
    const raw = prepared.get(name)
    const full = name === entry || type.startsWith("text/html") ? Buffer.from(page(raw.toString("utf8"), origin)) : raw
    let status = 200
    let body = full
    const headers = {
      "Content-Type": name === entry ? "text/html; charset=utf-8" : type, "Accept-Ranges": "bytes",
      "Content-Security-Policy": policy(origin), "Cache-Control": "no-store",
      "Referrer-Policy": "no-referrer",
    }
    const answer = byteRange(request.headers.range, full.length)
    if (answer.kind === "partial") {
      status = 206
      body = full.subarray(answer.start, answer.end + 1)
      headers["Content-Range"] = `bytes ${answer.start}-${answer.end}/${full.length}`
    } else if (answer.kind === "unsatisfiable") {
      status = 416
      body = Buffer.alloc(0)
      headers["Content-Range"] = `bytes */${full.length}`
    }
    headers["Content-Length"] = String(body.length)
    response.writeHead(status, headers)
    response.end(request.method === "HEAD" ? undefined : body)
  })
  await new Promise((resolve, reject) => server.once("error", reject).listen(0, "127.0.0.1", resolve))
  const port = server.address().port
  origin = `http://${HOST}:${port}`
  return { origin, url: (name) => origin + "/" + name.split("/").map(encodeURIComponent).join("/"), close: () => new Promise((resolve) => server.close(resolve)) }
}

// Returns { pictures: [{ name, mime, data }], notes: [text] }. The notes are faults that a picture hides.
export async function look(files, { entry = "index.html", chrome, signal, includePictures = true, omitted = {} } = {}) {
  const program = await findChrome(chrome)
  if (!program) throw new Error("Chrome isn't installed here, so the layout couldn't be checked. Read the page through instead.")
  const folder = await mkdtemp(path.join(tmpdir(), "unbound-look-"))
  let browser, site
  try {
    site = await serve(files, entry)
    browser = open(program, path.join(folder, "profile"), signal, site.origin)
    const { targetId } = await browser.call("Target.createTarget", { url: "about:blank" })
    browser.session = (await browser.call("Target.attachToTarget", { targetId, flatten: true })).sessionId
    await browser.call("Page.enable")
    await browser.call("Runtime.enable")
    await browser.call("Log.enable")
    await browser.call("Network.enable")
    await browser.call("Page.addScriptToEvaluateOnNewDocument", { source: PEER_SCRIPT })
    await browser.call("Page.addScriptToEvaluateOnNewDocument", { source: APP_SCRIPT })
    const pictures = [], notes = new Set()
    const deck = /<section\b[^>]*\bclass\s*=\s*["'][^"']*\bslide\b/i.test(files[entry] ?? "")
    let checkedStorage = false, checkedDownloads = false
    for (const name of deck ? ["slides"] : ["phone", "wide", "phoneNight", "wideDay"]) {
      const { width, height, dark, most, glance } = VIEWS[name]
      await browser.call("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 1, mobile: false })
      await browser.call("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: dark ? "dark" : "light" }] })
      browser.faults.length = 0
      const loaded = browser.once("Page.loadEventFired")
      await browser.call("Page.navigate", { url: site.url(entry) })
      await loaded
      const size = await browser.run(`document.fonts.ready.then(() => new Promise((done) => setTimeout(() => {
        const inside = (el) => { for (let at = el.parentElement; at && at !== document.body; at = at.parentElement) if (/auto|scroll|hidden|clip/.test(getComputedStyle(at).overflowX)) return true }
        const out = [...document.body.querySelectorAll("*")].filter((el) => !el.closest("svg svg,svg *,[aria-hidden=true]") && el.getClientRects().length && el.getBoundingClientRect().right > innerWidth + 1 && !inside(el)).slice(0, 3)
          .map((el) => el.tagName.toLowerCase() + (typeof el.className === "string" && el.className ? "." + el.className.trim().split(/\\s+/)[0] : ""))
        done({ high: Math.max(document.documentElement.scrollHeight, document.body.scrollHeight), out })
      }, 700)))`)
      if (!checkedDownloads) {
        checkedDownloads = true
        const downloads = await browser.run(`(() => {
          let found = 0;
          const visit = (doc) => {
            if (!doc) return;
            found += doc.querySelectorAll("a[download], area[download]").length;
            for (const frame of doc.querySelectorAll("iframe,frame")) {
              try { visit(frame.contentDocument); } catch (error) {}
            }
          };
          visit(document);
          return found;
        })()`)
        if (downloads > 0) browser.uses.add("download")
      }
      if (!checkedStorage) {
        checkedStorage = true
        const storage = await browser.run(`(() => {
          const out = {};
          for (const key of ["localStorage", "sessionStorage"]) {
            try { const store = window[key]; const probe = "__unbound_look__"; store.setItem(probe, "1"); store.removeItem(probe); out[key] = "ok"; }
            catch (error) { out[key] = ((error && error.name) || "Error") + ": " + ((error && error.message) || "unavailable"); }
          }
          return out;
        })()`)
        for (const [key, value] of Object.entries(storage ?? {})) if (value !== "ok") browser.faults.push(`Browser storage ${key} is blocked: ${value}`)
      }
      if (size.out.length && !deck) notes.add(`At ${width} wide, this reaches past the right edge: ${size.out.join(", ")}.`)
      for (const fault of browser.faults) notes.add(`The page reports: ${fault}`)
      if (!includePictures) continue
      const high = Math.min(Math.max(size.high, height), most)
      if (size.high > most && !glance) notes.add(`The ${name} picture shows the first ${most} of ${size.high} pixels.`)
      const { data } = await browser.call("Page.captureScreenshot", { format: "jpeg", quality: 80, captureBeyondViewport: true, clip: { x: 0, y: 0, width, height: high, scale: deck || glance ? 0.6 : 1 } })
      pictures.push({ name: `${glance ?? name}${dark ? "-dark" : "-light"}.jpg`, mime: "image/jpeg", data })
    }
    const listed = [...notes]
    const shown = listed.slice(0, 8)
    if (listed.length > shown.length) shown.push(`And ${listed.length - shown.length} more faults.`)
    const appNotes = {
      alert: "The app shows no alert() dialog; build it into the page.",
      confirm: "The app shows no confirm() dialog (it returns false); build it into the page.",
      prompt: "The app shows no prompt() dialog (it returns null); build it into the page.",
      "window.open": "The app opens no new window for window.open() (it returns null); build it into the page.",
      download: "The app saves no downloaded files; keep the content in the page instead.",
    }
    for (const use of browser.uses) if (appNotes[use]) shown.push(appNotes[use])
    const skipped = Object.entries(omitted ?? {}).map(([name, size]) => typeof size === "number" ? `${name} (${size} bytes)` : name)
    if (skipped.length) shown.push(`Not checked because they are too large to read back: ${skipped.slice(0, 5).join(", ")}${skipped.length > 5 ? ` and ${skipped.length - 5} more` : ""}.`)
    return { pictures, notes: shown }
  } finally {
    await browser?.close()
    await site?.close()
    await rm(folder, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 })
  }
}

function open(program, profile, signal, origin) {
  const child = spawn(program, ["--headless=new", "--remote-debugging-pipe", `--user-data-dir=${profile}`, "--no-first-run", "--hide-scrollbars",
    "--mute-audio", "--force-color-profile=srgb", "--disable-background-networking",
    // The app's page is a secure context: isSecureContext, crypto.subtle and the clipboard API are present.
    `--unsafely-treat-insecure-origin-as-secure=${origin}`,
    // Nothing the page names is looked up, so it can't load or send anything. Only our artifact host is served.
    `--host-resolver-rules=MAP ${HOST} 127.0.0.1, MAP * ~NOTFOUND`,
    // Chrome refuses its own sandbox for root. The page is the agent's own, and has no network.
    ...(process.getuid?.() === 0 ? ["--no-sandbox"] : []), ...(process.env.CHROME_ARGS?.split(" ") ?? []), "about:blank"],
    { stdio: ["ignore", "ignore", "ignore", "pipe", "pipe"], signal, killSignal: "SIGKILL" })
  const waiting = new Map(), events = new Map(), faults = [], requests = new Map(), uses = new Set()
  let last = 0, rest = "", over
  const end = (reason) => { over ??= new Error(reason); for (const { reject } of [...waiting.values(), ...events.values()]) reject(over); waiting.clear(); events.clear() }
  const slow = setTimeout(() => child.kill("SIGKILL"), 60_000)
  const gone = new Promise((resolve) => child.once("exit", resolve).once("error", resolve))
  child.on("error", (error) => end(error.message)).on("exit", () => end("Chrome stopped before the picture was ready."))
  child.stdio[3].on("error", () => {})
  child.stdio[4].on("error", () => {}).setEncoding("utf8").on("data", (text) => {
    const messages = (rest + text).split("\0")
    rest = messages.pop()
    for (const { id, method, params, result, error } of messages.map((one) => JSON.parse(one))) {
      if (method === "Runtime.exceptionThrown") faults.push((params.exceptionDetails.exception?.description ?? params.exceptionDetails.text).split("\n")[0].slice(0, 200))
      if (method === "Runtime.consoleAPICalled") {
        const text = params.args.map((arg) => arg.value ?? arg.description ?? "").join(" ")
        if (text.startsWith("__unboundLook:")) uses.add(text.slice("__unboundLook:".length))
        else if (params.type === "error") faults.push(text.slice(0, 200))
      }
      if (method === "Log.entryAdded" && params.entry.level === "error") {
        const text = String(params.entry.text ?? "").replace(/\s+/g, " ").trim()
        // A blocked fetch logs once as a policy violation and again as a Fetch API error.
        const duplicateCsp = params.entry.source === "javascript" && text.includes("Content Security Policy") && faults.some((one) => one.includes("Content Security Policy"))
        const reportedStatus = params.entry.source === "network" && /^Failed to load resource: the server responded with a status of \d+/.test(text)
        if (!duplicateCsp && !reportedStatus && text) faults.push(text.slice(0, 240))
      }
      if (method === "Network.requestWillBeSent" && params.request?.url) requests.set(params.requestId, params.request.url)
      if (method === "Network.responseReceived" && params.response?.status >= 400 && params.response.status !== 416) {
        const url = requests.get(params.requestId) ?? params.response.url
        faults.push(`Request for ${url} failed (${params.response.status}).`)
      }
      const waiter = method ? events.get(method) : waiting.get(id)
      if (!waiter) continue
      method ? events.delete(method) : waiting.delete(id)
      error ? waiter.reject(new Error(error.message)) : waiter.resolve(method ? params : result)
    }
  })
  const browser = {
    faults, uses,
    call: (method, params = {}) => new Promise((resolve, reject) => {
      if (over) return reject(over)
      waiting.set(++last, { resolve, reject })
      child.stdio[3].write(JSON.stringify({ id: last, method, params, ...(browser.session ? { sessionId: browser.session } : {}) }) + "\0")
    }),
    once: (method) => { const seen = new Promise((resolve, reject) => (over ? reject(over) : events.set(method, { resolve, reject }))); seen.catch(() => {}); return seen },
    run: async (expression) => {
      const { result, exceptionDetails } = await browser.call("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true })
      if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text)
      return result.value
    },
    close: async () => { clearTimeout(slow); if (child.exitCode === null && child.signalCode === null) { child.kill("SIGKILL"); await gone } },
  }
  return browser
}
