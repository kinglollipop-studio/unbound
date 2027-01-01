import assert from "node:assert/strict"
import { execFile } from "node:child_process"
import { chmod, mkdtemp, readdir, stat, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import path from "node:path"
import { test } from "node:test"
import { fileURLToPath } from "node:url"
import { promisify } from "node:util"

const run = promisify(execFile)
const script = fileURLToPath(new URL("./skills/animate-video/render.mjs", import.meta.url))
const folder = await mkdtemp(path.join(tmpdir(), "animate-test-"))
const page = path.join(folder, "page.html")
await writeFile(page, `<style>html,body{margin:0;width:320px;height:180px;overflow:hidden;background:#123}
b{position:absolute;width:40px;height:40px;background:#fc8;animation:go 1s linear both}@keyframes go{to{transform:translateX(280px)}}</style>
<b></b><img src="https://example.invalid/x.png"><script>window.draw=(t)=>{document.title=String(t)}</script>`)

test("a page becomes a video of the right length and size", { concurrency: true }, async () => {
  const out = path.join(folder, "Videos", "a.mp4")
  await run("node", [script, page, out, "--seconds", "1", "--fps", "10", "--size", "320x180"])
  const { stdout } = await run("ffmpeg", ["-i", out, "-f", "null", "-"]).then((r) => ({ stdout: r.stderr }))
  assert.match(stdout, /Duration: 00:00:01\.00/)
  assert.match(stdout, /320x180/)
})

test("a few moments become one picture", async () => {
  const out = path.join(folder, "check.png")
  await run("node", [script, page, out, "--at", "0,0.5,0.9"])
  assert.ok((await stat(out)).size > 500)
})

test("problems are said plainly", async () => {
  await assert.rejects(run("node", [script, "missing.html", "a.mp4"]), /There is no missing\.html/)
  const broken = path.join(folder, "broken.html")
  await writeFile(broken, "<script>window.draw=()=>{throw new Error('no paint')}</script>")
  await assert.rejects(run("node", [script, broken, path.join(folder, "b.mp4"), "--seconds", "1"]), /no paint/)
})

test("stops cleanly and deletes its temp profile if Chrome crashes or won't start", async () => {
  const bin = await mkdtemp(path.join(folder, "bin-"))
  const chromeScript = path.join(bin, "fake-chrome.mjs")
  const chrome = path.join(bin, "fake-chrome")
  const ffmpegScript = path.join(bin, "fake-ffmpeg.mjs")
  const ffmpeg = path.join(bin, "ffmpeg")
  const badSpawn = path.join(bin, "bad-chrome")

  await writeFile(chromeScript, `import fs from "node:fs"
import net from "node:net"
const mode = process.env.FAKE_CHROME_MODE
const mark = (name) => process.env.MARKER && fs.writeFileSync(process.env.MARKER, name)
const input = new net.Socket({ fd: 3, readable: true, writable: false }).setEncoding("utf8")
const output = new net.Socket({ fd: 4, readable: false, writable: true })
const send = (msg, done) => output.write(JSON.stringify(msg) + "\\0", done)
let rest = ""
input.on("data", (text) => {
  const parts = (rest + text).split("\\0")
  rest = parts.pop()
  for (const raw of parts) {
    const { id, method } = JSON.parse(raw)
    if (method === "Target.createTarget") {
      if (mode === "signal") process.kill(process.pid, "SIGKILL")
      send({ id, result: { targetId: "t1" } })
    } else if (method === "Target.attachToTarget") {
      send({ id, result: { sessionId: "s1" } })
    } else if (method === "Page.navigate") {
      if (mode === "nav-error") send({ id, error: { message: "bad page" } })
      else if (mode === "load") { mark("nav"); send({ id, result: {} }, () => setTimeout(() => process.exit(1), 20)) }
      else { send({ id, result: {} }); send({ method: "Page.loadEventFired", params: {} }) }
    } else if (method === "Runtime.evaluate") {
      send({ id, result: { result: { value: null } } })
    } else if (method === "Page.captureScreenshot") {
      if (mode === "backpressure") send({ id, result: { data: Buffer.alloc(512 * 1024).toString("base64") } }, () => setTimeout(() => process.exit(1), 30))
      else send({ id, result: { data: Buffer.alloc(64).toString("base64") } })
    } else {
      send({ id, result: {} })
    }
  }
})
`)
  await writeFile(chrome, `#!/bin/sh\nexec "${process.execPath}" "${chromeScript}" "$@"\n`)
  await chmod(chrome, 0o755)
  await writeFile(ffmpegScript, `import fs from "node:fs"
process.stdin.pause()
setTimeout(() => process.stdin.resume(), 150)
process.stdin.once("data", () => { if (process.env.MARKER) fs.writeFileSync(process.env.MARKER, "ffmpeg") })
process.stdin.on("end", () => process.exit(0))
`)
  await writeFile(ffmpeg, `#!/bin/sh\nexec "${process.execPath}" "${ffmpegScript}" "$@"\n`)
  await chmod(ffmpeg, 0o755)
  await writeFile(badSpawn, "#!/nonexistent-animate-video-interp\n")
  await chmod(badSpawn, 0o755)

  const check = async (name, env, pattern) => {
    const runTmp = await mkdtemp(path.join(folder, `tmp-${name}-`))
    const out = path.join(folder, `${name}.png`)
    const error = await run("node", [script, page, out, "--at", "0,1"], {
      timeout: 5000,
      env: { ...process.env, TMPDIR: runTmp, ...env },
    }).then(() => null, (err) => err)
    assert.ok(error, `${name}: expected failure`)
    assert.equal(error.killed, false, `${name}: timed out`)
    assert.equal(error.code, 1, `${name}: exit code ${error.code}`)
    assert.match(error.stderr, pattern, `${name}: stderr`)
    const left = (await readdir(runTmp)).filter((item) => item.startsWith("animate-video-"))
    assert.deepEqual(left, [], `${name}: left temp profile behind`)
  }

  await check("signal", { CHROME_PATH: chrome, FAKE_CHROME_MODE: "signal" }, /Chrome stopped early\./)
  const loadMark = path.join(folder, "load.mark")
  await check("load", { CHROME_PATH: chrome, FAKE_CHROME_MODE: "load", MARKER: loadMark }, /Chrome stopped early\./)
  assert.ok((await stat(loadMark)).size > 0)
  const bpMark = path.join(folder, "bp.mark")
  await check("backpressure", {
    CHROME_PATH: chrome,
    FAKE_CHROME_MODE: "backpressure",
    MARKER: bpMark,
    PATH: `${bin}:${process.env.PATH ?? ""}`,
  }, /Chrome stopped early\./)
  // The script may end ffmpeg while it writes this file, so only its presence counts.
  await stat(bpMark)
  await check("nav-error", { CHROME_PATH: chrome, FAKE_CHROME_MODE: "nav-error" }, /bad page/)
  await check("spawn", { CHROME_PATH: badSpawn }, /ENOENT/)

  const okTmp = await mkdtemp(path.join(folder, "tmp-ok-"))
  await run("node", [script, page, path.join(folder, "ok.png"), "--at", "0,1"], {
    timeout: 5000,
    env: { ...process.env, TMPDIR: okTmp, CHROME_PATH: chrome, FAKE_CHROME_MODE: "ok", PATH: `${bin}:${process.env.PATH ?? ""}` },
  })
  assert.deepEqual((await readdir(okTmp)).filter((item) => item.startsWith("animate-video-")), [])
})
