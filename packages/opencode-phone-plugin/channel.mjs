import { timingSafeEqual } from "node:crypto"
import { constants, lstatSync } from "node:fs"
import { chmod, link, lstat, mkdtemp, open, rmdir, unlink } from "node:fs/promises"
import { dirname, isAbsolute, join, normalize } from "node:path"
import { createNative, needsApp, voiceAnswerTimeoutMs } from "./native.mjs"
import { socketDirectory } from "./socket.mjs"

const id = "unbound.phone.channel"
const registry = globalThis[Symbol.for("unbound.phone.channel.listeners")] ??= {
  tail: Promise.resolve(), channels: new Map(),
}
const maxConfig = 4096
const maxBody = 8192
const maxUnixPath = 103
const maxActive = 4
const maxVoiceAnswer = 4_000
const bodyTimeout = 5
const utf8 = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true })
const encoder = new TextEncoder()

function validSecret(secret) {
  return typeof secret === "string" && (/^[0-9a-f]{64}$/i.test(secret) ||
    (/^[A-Za-z0-9_-]{43}$/.test(secret) && Buffer.from(secret, "base64url").toString("base64url") === secret))
}

async function readConfig(path) {
  if (typeof path !== "string" || !isAbsolute(path)) throw new Error()
  const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK)
  let config
  try {
    const info = await file.stat()
    if (!info.isFile() || info.uid !== process.getuid() || (info.mode & 0o7777) !== 0o600 || info.size > maxConfig) {
      throw new Error()
    }
    const bytes = Buffer.alloc(maxConfig + 1)
    let size = 0
    while (size < bytes.length) {
      const { bytesRead } = await file.read(bytes, size, bytes.length - size, size)
      if (bytesRead === 0) break
      size += bytesRead
    }
    if (size > maxConfig) throw new Error()
    config = JSON.parse(utf8.decode(bytes.subarray(0, size)))
  } finally {
    await file.close()
  }
  const { socketPath, bridgeSecret } = config
  if (Object.keys(config).length !== 2 || typeof socketPath !== "string" || !isAbsolute(socketPath) ||
    normalize(socketPath) !== socketPath || socketPath.endsWith("/") || socketPath.includes("\0") ||
    Buffer.byteLength(socketPath) > maxUnixPath ||
    Buffer.byteLength(join(dirname(socketPath), ".uXXXXXX", "s")) > maxUnixPath || !validSecret(bridgeSecret)) {
    throw new Error()
  }
  return { socketPath, bridgeSecret }
}

async function existing(path) {
  try {
    return await lstat(path, { bigint: true })
  } catch (error) {
    if (error.code !== "ENOENT") throw error
  }
}

function sameFile(first, second) {
  return !!first && !!second && first.dev === second.dev && first.ino === second.ino
}

async function removeSocket(path, bound) {
  const entry = await existing(path)
  if (entry?.isSocket() && sameFile(entry, bound)) await unlink(path)
}

function socketParent(path) {
  const info = lstatSync(socketDirectory(path, process.getuid()), { bigint: true })
  if ((info.mode & 0o7777n) !== 0o2750n) throw new Error()
  return info
}

function empty(status, headers) {
  return new Response(null, { status, headers: { "cache-control": "no-store", connection: "close", ...headers } })
}

function interrupted(request, stop, deadline) {
  if (stop.aborted) return empty(503)
  if (request.signal.aborted) return empty(499)
  return empty(deadline)
}

async function readText(request, signal) {
  const reader = request.body?.getReader()
  if (!reader) return { status: 400 }
  const cancel = () => { void reader.cancel().catch(() => {}) }
  signal.addEventListener("abort", cancel, { once: true })
  try {
    signal.throwIfAborted()
    const bytes = Buffer.alloc(maxBody)
    let size = 0
    for (;;) {
      const { done, value } = await reader.read()
      signal.throwIfAborted()
      if (done) break
      if (size + value.length > maxBody) {
        cancel()
        return { status: 413 }
      }
      bytes.set(value, size)
      size += value.length
    }
    const body = utf8.decode(bytes.subarray(0, size))
    // Match one string member before parsing, so duplicate keys cannot be hidden by JSON.parse.
    if (!/^\s*{\s*"(?:[^"\\]|\\.)*"\s*:\s*"(?:[^"\\]|\\.)*"\s*}\s*$/s.test(body)) return { status: 400 }
    const { text } = JSON.parse(body)
    return typeof text === "string" && text.trim() ? { text } : { status: 400 }
  } catch {
    return { status: 400 }
  } finally {
    signal.removeEventListener("abort", cancel)
    reader.releaseLock()
  }
}

function streamReply(request, stop, ask, text, release) {
  const cancel = new AbortController()
  const signal = AbortSignal.any([request.signal, stop, cancel.signal, AbortSignal.timeout(voiceAnswerTimeoutMs)])
  const body = new ReadableStream({
    start(controller) {
      let accepted = false, closed = false
      const write = frame => controller.enqueue(encoder.encode(JSON.stringify(frame) + "\n"))
      const finish = reply => {
        if (closed) return
        closed = true
        signal.removeEventListener("abort", aborted)
        if (cancel.signal.aborted) return
        if (!request.signal.aborted && !stop.aborted) {
          const text = typeof reply === "string" ? reply.slice(0, maxVoiceAnswer) : needsApp
          write(accepted ? { type: "answer", text } : { type: "unavailable" })
        }
        controller.close()
      }
      const aborted = () => finish()
      const onAccepted = () => {
        if (closed || signal.aborted || accepted) return
        accepted = true
        write({ type: "accepted" })
      }
      signal.addEventListener("abort", aborted, { once: true })
      void (async () => {
        try {
          signal.throwIfAborted()
          finish(await ask(text, { signal, onAccepted }))
        } catch {
          finish()
        } finally {
          // Don't free a slot while a disconnected caller's submission is still
          // in flight. Otherwise reconnects could exceed the bridge's bound.
          release()
        }
      })()
    },
    cancel() { cancel.abort() },
  })
  return new Response(body, {
    headers: { "content-type": "application/x-ndjson", "cache-control": "no-store", connection: "close" },
  })
}

export function createChannelHandler(secret, ask, stop = new AbortController().signal) {
  if (!validSecret(secret)) throw new Error("Invalid phone channel capability.")
  const expected = Buffer.from(`Bearer ${secret}`)
  let active = 0
  return async function handle(request, answering) {
    // Check the supplied URL, not a normalized pathname that drops empty queries.
    if (!/^https?:\/\/[^/?#]+\/ask$/.test(request.url)) return empty(404)
    if (request.method !== "POST") return empty(405, { allow: "POST" })
    const supplied = request.headers.get("authorization") ?? ""
    const received = Buffer.alloc(expected.length)
    received.write(supplied.slice(0, expected.length))
    if (!timingSafeEqual(expected, received) || supplied.length !== expected.length) return empty(401)
    if (stop.aborted || request.signal.aborted) return interrupted(request, stop, 408)

    const contentType = request.headers.get("content-type") ?? ""
    if (!/^application\/json(?:\s*;\s*charset=utf-8)?$/i.test(contentType) ||
      request.headers.has("content-encoding")) return empty(415)
    const length = request.headers.get("content-length")
    if (length !== null && (!/^\d+$/.test(length) || Number(length) > maxBody)) return empty(413)
    if (active >= maxActive) return empty(429)
    active++
    let streaming = false
    try {
      const reading = AbortSignal.any([request.signal, stop, AbortSignal.timeout(bodyTimeout * 1000)])
      const { text, status } = await readText(request, reading)
      if (reading.aborted) return interrupted(request, stop, 408)
      if (status) return empty(status)

      answering?.()
      const response = streamReply(request, stop, ask, text, () => { active-- })
      streaming = true
      return response
    } catch {
      return request.signal.aborted ? empty(499) : empty(503)
    } finally {
      if (!streaming) active--
    }
  }
}

function withListeners(run) {
  const pending = registry.tail.then(run)
  registry.tail = pending.catch(() => {})
  return pending
}

async function closeListener(current) {
  try {
    await current.stop()
  } finally {
    registry.channels.delete(current.directory)
  }
}

async function bindSocket(bun, path, parent, handle, stop) {
  const parentPath = dirname(path)
  // Bun removes its bound pathname on stop even if a different inode is there.
  // Keep that name private and publish the listening inode using a no-replace link.
  const staging = await mkdtemp(join(parentPath, ".u"))
  const socketPath = join(staging, "s")
  let server, bound, published = false
  const close = async () => {
    stop.abort()
    try {
      if (published && sameFile(await existing(parentPath), parent)) await removeSocket(path, bound)
    } finally {
      try {
        await server?.stop(true)
      } finally {
        if (bound) await removeSocket(socketPath, bound)
        await rmdir(staging).catch(error => { if (error.code !== "ENOENT") throw error })
      }
    }
  }
  try {
    server = bun.serve({
      unix: socketPath, idleTimeout: bodyTimeout, maxRequestBodySize: maxBody,
      // Keep the short body timeout; validated streams have their own deadline.
      // Bun matches a registered route before normalizing Request.url.
      routes: { "/ask": (request, server) => handle(request, () => server.timeout(request, 0)) },
      fetch: () => empty(404),
      error: () => empty(503),
    })
    bound = await existing(socketPath)
    if (!bound?.isSocket() || bound.uid !== parent.uid || bound.gid !== parent.gid) throw new Error()
    await chmod(socketPath, 0o660)
    const ready = await existing(socketPath)
    if (!sameFile(ready, bound) || (ready.mode & 0o7777n) !== 0o660n) throw new Error()
    if (!sameFile(socketParent(path), parent)) throw new Error()
    await link(socketPath, path)
    published = true
    return { bound, stop: close }
  } catch (error) {
    await close()
    throw error
  }
}

export async function channelSetup(ctx, bun = globalThis.Bun) {
  const { directory, sessionID, configFile } = ctx.options ?? {}
  if (typeof directory !== "string" || !directory || directory !== ctx.location?.directory || ctx.location.workspaceID) return
  if (typeof sessionID !== "string" || !/^ses[0-9a-z_]+$/i.test(sessionID)) {
    throw new Error("Select a native phone conversation.")
  }
  return withListeners(async () => {
    let config
    try {
      config = await readConfig(configFile)
    } catch {
      throw new Error("Phone channel configuration could not be loaded. Check its format and file permissions.")
    }
    const previous = registry.channels.get(directory)
    const { socketPath, bridgeSecret } = config
    const occupied = [...registry.channels.values()].some(entry => entry !== previous && entry.socketPath === socketPath)
    if (occupied || (previous && previous.sessionID !== sessionID)) {
      throw new Error("The phone channel socket path is already assigned.")
    }
    let parent
    try {
      parent = socketParent(socketPath)
    } catch {
      throw new Error("The phone channel socket directory must be owner-controlled, with mode 2750 and no symlinks.")
    }
    const present = await existing(socketPath)
    if (present && (previous?.socketPath !== socketPath || !sameFile(present, previous.bound))) {
      throw new Error("The phone channel socket path already exists. Inspect it before restarting the channel.")
    }
    const stop = new AbortController()
    try {
      const { ask } = createNative(ctx, undefined, { directory, sessionID, stop: stop.signal })
      const handle = createChannelHandler(bridgeSecret, ask, stop.signal)
      if (previous) await closeListener(previous)
      const current = { directory, sessionID, socketPath, ...await bindSocket(bun, socketPath, parent, handle, stop) }
      registry.channels.set(directory, current)
      return () => withListeners(async () => {
        if (registry.channels.get(directory) === current) await closeListener(current)
      })
    } catch {
      stop.abort()
      throw new Error("The phone channel could not open its authenticated Unix socket.")
    }
  })
}

export default { id, setup: channelSetup }
