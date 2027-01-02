import assert from "node:assert/strict"
import { spawn } from "node:child_process"
import { once } from "node:events"
import { createServer } from "node:http"
import test from "node:test"

const moduleURL = new URL("./settings-native.mjs", import.meta.url).href

async function localRead(change = (input) => input) {
  const requests = []
  const server = createServer((req, reply) => {
    requests.push({ path: req.url, auth: req.headers.authorization })
    reply.end(JSON.stringify([{ type: "document" }]))
  })
  server.listen(0, "127.0.0.1")
  await once(server, "listening")
  const { port } = server.address()
  const fd = 44
  const code = `
    import { settingsNative } from ${JSON.stringify(moduleURL)};
    const native = settingsNative({ app: { channel: "latest" } });
    const rows = await Promise.all([native.config({ directory: "/fixture" }), native.active()]);
    console.log(JSON.stringify(rows[0]));
  `
  const child = spawn(process.execPath, ["--input-type=module", "-e", code, "--", "opencode", "serve", "--stdio",
    "--hostname", "127.0.0.1", "--port", "0"], {
    env: { UNBOUND_FALLBACK_ENDPOINT_FD: String(fd), OPENCODE_CONFIG_DIR: "/fixture",
      XDG_STATE_HOME: "/fixture", HOME: "/fixture" },
    stdio: ["ignore", "pipe", "pipe", ...Array(fd - 3).fill("ignore"), "pipe"],
  })
  let output = "", problems = ""
  child.stdout.setEncoding("utf8").on("data", (data) => { output += data })
  child.stderr.setEncoding("utf8").on("data", (data) => { problems += data })
  child.stdio[fd].on("error", () => {}) // the unmodified plugin exits without reading the pipe
  child.stdio[fd].end(JSON.stringify(change({ pid: child.pid, url: `http://127.0.0.1:${port}`, password: "fixture-only" })))
  const timeout = setTimeout(() => child.kill(), 5000)
  timeout.unref()
  try {
    const [exit] = await once(child, "close")
    assert.equal(exit, 0, problems)
    return { requests, result: JSON.parse(output) }
  } finally {
    clearTimeout(timeout)
    server.close()
    if (child.exitCode === null) child.kill()
  }
}

test("a leased OpenCode child uses the ephemeral native endpoint sent on its startup pipe", { timeout: 7000 }, async () => {
  const { requests, result } = await localRead()
  assert.deepEqual(result, [{ type: "document" }])
  assert.deepEqual(requests.map(({ path }) => path.split("?")[0]).sort(), ["/api/config", "/api/session/active"])
  assert.ok(requests.every(({ auth }) => auth === "Basic " + Buffer.from("opencode:fixture-only").toString("base64")))
})

test("the launch pipe cannot direct native reads to another process or beyond loopback", { timeout: 7000 }, async () => {
  for (const change of [({ pid, ...rest }) => ({ ...rest, pid: pid + 1 }),
    (input) => ({ ...input, url: input.url.replace("127.0.0.1", "example.invalid") })]) {
    assert.deepEqual(await localRead(change), { requests: [], result: null })
  }
})