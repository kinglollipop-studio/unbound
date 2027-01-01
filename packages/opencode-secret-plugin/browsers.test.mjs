// A stand-in for Chrome's debugging port that stops answering in different ways.
import assert from "node:assert/strict"
import { createHash } from "node:crypto"
import { createServer } from "node:http"
import test from "node:test"
import { serverChrome } from "./browsers.mjs"

const tab = "http://site.invalid/signup"
const origin = "http://site.invalid"
const answers = {
  "Page.getFrameTree": { frameTree: { frame: { id: "main", loaderId: "one", url: tab, securityOrigin: origin } } },
  "Page.createIsolatedWorld": { executionContextId: 1 },
  "Runtime.evaluate": { result: { objectId: "it" } },
  "Runtime.callFunctionOn": { result: { value: {} } },
}

/** The one message in a frame from the client. */
const unmask = (data) => {
  const size = data[1] & 127
  const start = size === 126 ? 4 : size === 127 ? 10 : 2
  const mask = data.subarray(start, start + 4)
  return JSON.parse(data.subarray(start + 4).map((byte, index) => byte ^ mask[index % 4]).toString())
}

/** `onMessage` gets the number of the step and ways to answer it. */
async function chrome(t, onMessage, accept = true) {
  const sockets = new Set()
  const server = createServer((_, response) => response.end(JSON.stringify([
    { type: "page", url: tab, webSocketDebuggerUrl: `ws://127.0.0.1:${server.address().port}/page` },
  ])))
  server.on("upgrade", (request, socket) => {
    sockets.add(socket)
    socket.on("error", () => {})
    if (!accept) return
    const answer = createHash("sha1").update(`${request.headers["sec-websocket-key"]}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest("base64")
    socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${answer}\r\n\r\n`)
    let step = 0
    socket.on("data", (data) => {
      if ((data[0] & 15) !== 1) return
      step++
      const { id, method, params } = unmask(data)
      const message = (body) => {
        const text = Buffer.from(JSON.stringify({ id, ...body }))
        return Buffer.concat([Buffer.from([0x81, 126, text.length >> 8, text.length & 255]), text])
      }
      onMessage(step, { method, params, reply: message({ result: answers[method] }), socket, message })
    })
  })
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve))
  t.after(() => {
    for (const socket of sockets) socket.destroy()
    server.close()
  })
  return serverChrome(`http://127.0.0.1:${server.address().port}`, 500)
}
const closing = Buffer.from([0x88, 0])
const input = { tab, selectors: ["#p"], kind: "password" }
const fill = (browser) => Promise.race([
  browser.inspect(input).then((destination) => browser.fill({ ...input, destination, value: "made-up" })),
  new Promise((resolve) => setTimeout(resolve, 5000, "still waiting").unref()),
])

test("fills a box", async (t) => {
  let steps = 0
  const browser = await chrome(t, (step, { reply, socket }) => (steps = step, socket.write(reply)))
  await fill(browser)
  assert.ok(steps > 2)
})
test("fails when Chrome closes the page between two steps", async (t) => {
  const browser = await chrome(t, (_, { reply, socket }) => socket.end(Buffer.concat([reply, closing])))
  await assert.rejects(fill(browser), /Chrome closed the page/)
})
test("fails when Chrome closes the page during a step", async (t) => {
  const browser = await chrome(t, (_, { socket }) => socket.destroy())
  await assert.rejects(fill(browser), /Chrome closed the page/)
})
test("fails when Chrome stops answering", async (t) => {
  const browser = await chrome(t, () => {})
  await assert.rejects(fill(browser), /Chrome closed the page/)
})
test("fails when Chrome never opens the connection", async (t) => {
  const browser = await chrome(t, () => {}, false)
  await assert.rejects(fill(browser), /didn't answer/)
})

test("reports a stale document when Chrome discards the pinned entry object", async (t) => {
  const browser = await chrome(t, (_, { method, params, reply, socket, message }) => {
    socket.write(method === "Runtime.callFunctionOn" && params.arguments.some(({ value }) => value === "made-up")
      ? message({ error: { code: -32000, message: "Cannot find object with given id" } })
      : reply)
  })
  await assert.rejects(fill(browser), { name: "PageChangedError", message: "The page changed. Inspect it and call again." })
})

test("reports a stale document when the checked frame disappears before entry", async (t) => {
  let worlds = 0
  const browser = await chrome(t, (_, { method, reply, socket, message }) => {
    socket.write(method === "Page.createIsolatedWorld" && ++worlds === 3
      ? message({ error: { code: -32000, message: "No frame for given id found" } })
      : reply)
  })
  await assert.rejects(fill(browser), { name: "PageChangedError", message: "The page changed. Inspect it and call again." })
})
