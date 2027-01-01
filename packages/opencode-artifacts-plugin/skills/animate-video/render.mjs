#!/usr/bin/env node
// Turns a page into a video: render.mjs page.html out.mp4 --seconds 6 [--fps 30] [--size 1280x720] [--audio file]
// Or into one picture of a few moments: render.mjs page.html check.png --at 0,2,4
// Each frame is set by time, so a slow computer never drops one. Needs Chrome and ffmpeg, and no packages.
import { spawn } from "node:child_process"
import { access, constants, mkdir, mkdtemp, rm } from "node:fs/promises"
import { tmpdir } from "node:os"
import path from "node:path"
import { pathToFileURL } from "node:url"
import { parseArgs } from "node:util"

const { positionals, values } = parseArgs({
  allowPositionals: true,
  options: {
    seconds: { type: "string", default: "6" }, fps: { type: "string", default: "30" },
    size: { type: "string", default: "1280x720" }, audio: { type: "string" }, at: { type: "string" },
  },
})
const fail = (text) => { console.error(text); process.exit(1) }
const [page, out] = positionals
if (!page || !out) fail("Use: render.mjs page.html out.mp4 --seconds 6")
const [width, height] = values.size.split("x").map(Number)
const fps = Number(values.fps), seconds = Number(values.seconds)
const moments = values.at?.split(",").map(Number)
if (![width, height].every((side) => side >= 2 && side <= 3840 && side % 2 === 0)) fail("The size must be even numbers, such as 1280x720.")
if (!(fps >= 1 && fps <= 60)) fail("Frames per second must be from 1 to 60.")
if (!(seconds > 0 && seconds <= 180)) fail("The length must be from 0 to 180 seconds.")
if (moments && !(moments.length <= 12 && moments.every((time) => time >= 0))) fail("Give up to 12 moments, such as 0,2,4.")

const exists = (file, mode) => access(file, mode).then(() => true, () => false)
if (!(await exists(page))) fail(`There is no ${page}.`)
const places = [process.env.CHROME_PATH, "/usr/bin/google-chrome", "/usr/bin/chromium", "/usr/bin/chromium-browser",
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"].filter(Boolean)
let chrome
for (const place of places) if (!chrome && (await exists(place, constants.X_OK))) chrome = place
if (!chrome) fail("Chrome isn't installed here.")

const profile = await mkdtemp(path.join(tmpdir(), "animate-video-"))
const browser = spawn(chrome, ["--headless=new", "--remote-debugging-pipe", `--user-data-dir=${profile}`, "--no-first-run",
  "--hide-scrollbars", "--mute-audio", "--force-color-profile=srgb", "--disable-background-networking",
  // Nothing the page names is looked up, so it can't load or send anything.
  "--host-resolver-rules=MAP * ~NOTFOUND", ...(process.env.CHROME_ARGS?.split(" ") ?? []), "about:blank"],
  { stdio: ["ignore", "ignore", "ignore", "pipe", "pipe"] })

const waiting = new Map(), listening = new Map()
let last = 0, rest = "", closed
browser.stdio[4].setEncoding("utf8").on("data", (text) => {
  const messages = (rest + text).split("\0")
  rest = messages.pop()
  for (const message of messages.map((item) => JSON.parse(item))) {
    if (message.method) {
      const listener = listening.get(message.method)
      if (listener) { listening.delete(message.method); listener.resolve(message.params) }
      continue
    }
    const pending = waiting.get(message.id)
    if (!pending) continue
    waiting.delete(message.id)
    message.error ? pending.reject(new Error(message.error.message)) : pending.resolve(message.result)
  }
})
const ended = (reason) => {
  if (closed) return
  closed = reason
  for (const { reject } of [...waiting.values(), ...listening.values()]) reject(new Error(reason))
  waiting.clear()
  listening.clear()
}
browser.on("error", (error) => ended(error.message)).on("exit", () => ended("Chrome stopped early."))
browser.stdio[3].on("error", () => {})
let sessionId
const call = (method, params = {}) => new Promise((resolve, reject) => {
  if (closed) return reject(new Error(closed))
  waiting.set(++last, { resolve, reject })
  browser.stdio[3].write(JSON.stringify({ id: last, method, params, ...(sessionId ? { sessionId } : {}) }) + "\0")
})
const run = async (expression) => {
  const { result, exceptionDetails } = await call("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true })
  if (exceptionDetails) throw new Error(`The page failed: ${exceptionDetails.exception?.description ?? exceptionDetails.text}`)
  return result.value
}

function encode(args) {
  const encoder = spawn("ffmpeg", ["-y", "-loglevel", "error", "-f", "image2pipe", "-c:v", "mjpeg", ...args], { stdio: ["pipe", "inherit", "inherit"] })
  encoder.stdin.on("error", () => {})
  const done = new Promise((resolve, reject) => {
    encoder.on("error", () => reject(new Error("ffmpeg isn't installed here.")))
    encoder.on("close", (code) => (code ? reject(new Error(`ffmpeg stopped with ${code}.`)) : resolve()))
  })
  done.catch(() => {})
  return { done, add: (frame) => encoder.stdin.write(frame) || Promise.race([done, new Promise((next) => encoder.stdin.once("drain", next))]), end: () => encoder.stdin.end(), stop: () => encoder.kill("SIGKILL") }
}

let encoder
try {
  const { targetId } = await call("Target.createTarget", { url: "about:blank" })
  sessionId = (await call("Target.attachToTarget", { targetId, flatten: true })).sessionId
  await call("Page.enable")
  await call("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 1, mobile: false })
  const loaded = new Promise((resolve, reject) => (closed ? reject(new Error(closed)) : listening.set("Page.loadEventFired", { resolve, reject })))
  loaded.catch(() => {})
  await call("Page.navigate", { url: pathToFileURL(path.resolve(page)).href })
  await loaded
  await run("document.fonts.ready.then(() => null)")
  await mkdir(path.dirname(path.resolve(out)), { recursive: true })

  const times = moments ?? Array.from({ length: Math.round(seconds * fps) }, (_, frame) => frame / fps)
  const columns = Math.min(times.length, 2)
  encoder = encode(moments
    ? ["-framerate", "1", "-i", "-", "-vf", `scale=640:-2,tile=${columns}x${Math.ceil(times.length / columns)}`, "-frames:v", "1", out]
    : ["-framerate", String(fps), "-i", "-", ...(values.audio ? ["-i", values.audio, "-map", "0:v", "-map", "1:a", "-c:a", "aac", "-t", String(seconds)] : []),
      "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "20", "-movflags", "+faststart", out])
  for (const time of times) {
    await run(`(async () => { for (const a of document.getAnimations()) { a.pause(); a.currentTime = ${time * 1000} } await window.draw?.(${time}) })()`)
    const { data } = await call("Page.captureScreenshot", { format: "jpeg", quality: 92 })
    await encoder.add(Buffer.from(data, "base64"))
  }
  encoder.end()
  await encoder.done
  console.log(moments ? `Saved ${times.length} moments in ${out}` : `Saved ${out}: ${seconds} seconds, ${width} by ${height}`)
} catch (error) {
  encoder?.stop()
  console.error(error.message)
  process.exitCode = 1
} finally {
  if (!closed && browser.exitCode === null && browser.signalCode === null) {
    const gone = new Promise((resolve) => browser.once("exit", resolve).once("error", resolve))
    browser.kill()
    await gone
  }
  await rm(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 })
}
