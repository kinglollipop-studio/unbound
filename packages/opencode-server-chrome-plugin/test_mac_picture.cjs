// Runs the real way of a Mac's picture to the app: view, SSH and private sockets, with a stand-in for the Mac.
// It needs sshd, websockify and Node.js 22.  node test_mac_picture.cjs
// To check the picture RPC without an SSH login: node test_mac_picture.cjs --socket-only
const assert = require("node:assert/strict")
const { execFileSync, spawn } = require("node:child_process")
const { once } = require("node:events")
const fs = require("node:fs")
const net = require("node:net")
const os = require("node:os")
const path = require("node:path")

const root = fs.mkdtempSync(path.join(os.tmpdir(), "mac-"))
const state = path.join(root, "state")
const home = path.join(root, "home")
const tools = path.join(home, "Library/Application Support/Unbound/Tools")
const bin = path.join(root, "bin")
for (const folder of [state, tools, bin]) fs.mkdirSync(folder, { recursive: true })
const children = []
const start = (command, args, env = {}) => {
  const child = spawn(command, args, { stdio: ["ignore", "ignore", "inherit"], detached: true, env: { ...process.env, ...env } })
  children.push(child)
  return child
}
const until = async (check, what) => {
  for (const end = Date.now() + 15000; Date.now() < end; await new Promise((resolve) => setTimeout(resolve, 50))) {
    const value = await check()
    if (value) return value
  }
  throw new Error(`Timed out waiting for ${what}`)
}

// The Mac: it sends two packets for each watcher and says when they leave.
const watchers = new Set()
const requests = []
const packet = (kind, body) => Buffer.concat([Buffer.from([0, 0, body.length >> 8, body.length & 255, kind]), body])
const host = Buffer.from("test-mac-host-id")
const hello = packet(1, host)
const mac = net.createServer((socket) => {
  watchers.add(socket)
  socket.write(hello)
  socket.on("data", (data) => {
    requests.push(data.toString())
    if (data.includes("pixels")) socket.write(packet(3, Buffer.alloc(60000, 7)))
  })
  socket.on("error", () => {})
  socket.on("close", () => watchers.delete(socket))
})

const watch = async (port, token) => {
  const socket = new WebSocket(`ws://127.0.0.1:${port}/websockify?token=${token}`, ["binary"])
  socket.binaryType = "arraybuffer"
  const watcher = { socket, received: Buffer.alloc(0), closed: false }
  socket.onmessage = ({ data }) => (watcher.received = Buffer.concat([watcher.received, Buffer.from(data)]))
  socket.onclose = socket.onerror = () => (watcher.closed = true)
  await until(() => socket.readyState === WebSocket.OPEN || watcher.closed, "an answer")
  return watcher
}

async function loopbackPort() {
  const listener = net.createServer().listen(0, "127.0.0.1")
  await once(listener, "listening")
  const { port } = listener.address()
  await new Promise((resolve) => listener.close(resolve))
  return port
}

async function checkSocket(methods) {
  const socketPath = path.join(state, "mac.sock")
  const tokenPath = path.join(state, "token")
  const token = "a".repeat(64)
  const unavailable = { token: null, name: "Mac Studio" }
  fs.writeFileSync(tokenPath, `${token}: unix_socket:${socketPath}\n`, { mode: 0o600 })
  assert.deepEqual(await methods.mac({}), unavailable)

  // A killed tunnel can leave a socket file even though nothing is listening.
  const stale = start(process.execPath, ["-e", 'require("node:net").createServer().listen(process.argv[1])', socketPath])
  await until(() => fs.existsSync(socketPath), "the Unix socket")
  const stopped = once(stale, "exit")
  stale.kill("SIGKILL")
  await stopped
  assert.equal(fs.statSync(socketPath).isSocket(), true)
  assert.deepEqual(await methods.mac({}), unavailable, "a stale socket is not a screen")
  fs.unlinkSync(socketPath)

  // A listener can be stuck, or close after only part of the helper's first packet.
  let reply = () => {}
  const received = []
  const listener = net.createServer((socket) => {
    socket.on("data", (data) => received.push(data))
    socket.on("error", () => {})
    reply(socket)
  }).listen(socketPath)
  await once(listener, "listening")
  let timer
  try {
    const deadline = new Promise((_, reject) => { timer = setTimeout(() => reject(new Error("Mac readiness check hung")), 5000) })
    assert.deepEqual(await Promise.race([methods.mac({}), deadline]), unavailable, "a silent listener is not a screen")
    reply = (socket) => socket.end(packet(5, Buffer.alloc(0)))
    assert.deepEqual(await methods.mac({}), unavailable, "a still packet is not the helper's greeting")
    reply = (socket) => socket.end(hello.subarray(0, 5))
    assert.deepEqual(await methods.mac({}), unavailable, "a host header without its body is not a screen")
    reply = (socket) => socket.write(packet(1, Buffer.alloc(0)))
    assert.deepEqual(await methods.mac({}), { token, name: "Mac Studio" }, "the helper may have no host ID")
    reply = (socket) => {
      socket.write(hello.subarray(0, 3))
      setTimeout(() => socket.write(hello.subarray(3)), 10)
    }
    assert.deepEqual(await methods.mac({}), { token, name: "Mac Studio" })
  } finally {
    clearTimeout(timer)
    listener.close()
  }
  await once(listener, "close")
  assert.deepEqual(received, [], "checking readiness does not send a capture request")
  fs.unlinkSync(tokenPath)
}

async function checkSSH(methods) {
  const sshPort = await loopbackPort()
  const key = path.join(root, "key")
  execFileSync("ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", key])
  fs.copyFileSync(`${key}.pub`, path.join(root, "authorized"))
  const known = path.join(root, "known_hosts")
  fs.writeFileSync(known, `[127.0.0.1]:${sshPort} ${fs.readFileSync(`${key}.pub`, "utf8")}`)
  fs.writeFileSync(path.join(root, "sshd"), `Port ${sshPort}\nListenAddress 127.0.0.1\nHostKey ${key}\nPidFile none
AuthorizedKeysFile ${root}/authorized\nStrictModes no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nSetEnv HOME=${home}\n`)
  const config = path.join(root, "ssh")
  fs.writeFileSync(config, `Host studio\nHostName 127.0.0.1\nPort ${sshPort}\nUser ${os.userInfo().username}\nIdentityFile ${key}
IdentitiesOnly yes\nIdentityAgent none\nStrictHostKeyChecking yes\nUserKnownHostsFile ${known}\nLogLevel ERROR\n`)
  fs.writeFileSync(path.join(bin, "ssh"), `#!/bin/sh\nexec /usr/bin/ssh -F "${config}" "$@"\n`, { mode: 0o755 })
  if (process.getuid() === 0) fs.mkdirSync("/run/sshd", { recursive: true })
  start("/usr/sbin/sshd", ["-D", "-e", "-f", path.join(root, "sshd")])
  await until(() => new Promise((resolve) => {
    const socket = net.connect(sshPort, "127.0.0.1")
    socket.on("connect", () => { socket.destroy(); resolve(true) }).on("error", () => resolve(false))
  }), "sshd")
  execFileSync("/usr/bin/ssh", ["-F", config, "-o", "BatchMode=yes", "-o", "ConnectTimeout=3", "studio", "true"], { stdio: "inherit" })

  const viewPort = await loopbackPort()
  const part = (name) => start(path.join(__dirname, "server/server-chrome.sh"), [name], {
    PATH: `${bin}:${process.env.PATH}`, SERVER_CHROME_STATE: state, SERVER_CHROME_VIEW_PORT: String(viewPort), SERVER_MAC_SSH_HOST: "studio" })
  part("view")
  const link = part("mac")
  await until(() => fs.existsSync(path.join(state, "mac.sock")) && fs.existsSync(path.join(state, "token")), "the SSH listener and its ticket")
  assert.deepEqual(await methods.mac({}), { token: null, name: "Mac Studio" }, "an SSH listener without its Mac helper is not a screen")
  await new Promise((resolve) => mac.listen(path.join(tools, "screen.sock"), resolve))
  const { token } = await until(async () => { const given = await methods.mac({}); return given.token && given }, "the Mac")
  assert.match(token, /^[0-9a-f]{64}$/)
  assert.equal(fs.statSync(path.join(state, "mac.sock")).mode & 0o777, 0o600)
  await until(() => watchers.size === 0, "the host check to close without recording")
  assert.deepEqual(requests, [], "nothing is recorded before somebody watches")

  const stranger = await watch(viewPort, "0".repeat(64))
  await until(() => stranger.closed, "the wrong key to be refused")
  assert.equal(watchers.size, 0)

  const first = await watch(viewPort, token)
  await until(() => watchers.size === 1, "the recording")
  first.socket.send(Buffer.from('{"pixels":960}\n'))
  await until(() => first.received.length === hello.length + 60005, "both packets")
  assert.deepEqual(first.received.subarray(5, hello.length), host)
  assert.equal(requests.join(""), '{"pixels":960}\n')
  const second = await watch(viewPort, token)
  await until(() => watchers.size === 2, "a recording for each watcher")
  first.socket.close()
  await until(() => watchers.size === 1, "the recording to end with its watcher")
  second.socket.close()
  await until(() => watchers.size === 0, "all recordings to end")

  // A lost connection to the Mac ends the recording too, and the service starts again.
  const third = await watch(viewPort, token)
  await until(() => watchers.size === 1, "a third recording")
  link.kill()
  await until(() => watchers.size === 0 && third.closed, "the lost connection to end everything")
  part("mac")
  await until(async () => {
    const again = await watch(viewPort, token)
    const works = !again.closed && (await until(() => again.received.length || again.closed, "an answer")) && again.received.length > 0
    again.socket.close()
    return works
  }, "the picture to come back")
}

async function main() {
  let methods
  const { default: plugin } = await import("./index.mjs")
  await plugin.setup({ options: { stateDir: state, macName: "Mac Studio" }, tool: { hook() {}, transform() {} },
    rpc: { register: (_, given) => (methods = given) } })
  await checkSocket(methods)
  console.log("ok: Mac picture RPC over Unix sockets")
  if (!process.argv.includes("--socket-only")) {
    await checkSSH(methods)
    console.log("ok: Mac picture through SSH and websockify")
  }
}

main().catch((error) => {
  console.error(error)
  process.exitCode = 1
}).finally(() => {
  for (const { pid } of children) try { process.kill(-pid) } catch {}
  fs.rmSync(root, { recursive: true, force: true })
  process.exit()
})
