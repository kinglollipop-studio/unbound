import { chmodSync, lstatSync, realpathSync } from "node:fs"
import { dirname, isAbsolute, normalize } from "node:path"

export function socketDirectory(socketPath, uid) {
  if (typeof socketPath !== "string" || !isAbsolute(socketPath) || normalize(socketPath) !== socketPath) {
    throw new Error("A private Unix socket path is required.")
  }
  const dir = dirname(socketPath)
  const info = lstatSync(dir)
  if (!info.isDirectory() || info.uid !== uid || (info.mode & 0o022) || realpathSync(dir) !== dir) {
    throw new Error("The local phone socket directory is unsafe.")
  }
  for (let parent = dirname(dir); ; parent = dirname(parent)) {
    const ancestor = lstatSync(parent)
    // A root-owned sticky directory permits private fixture directories without
    // letting another UID rename an entry owned by root or the service.
    const stickyRoot = ancestor.uid === 0 && (ancestor.mode & 0o1000)
    if (!ancestor.isDirectory() || (ancestor.uid !== uid && ancestor.uid !== 0) ||
      ((ancestor.mode & 0o022) && !stickyRoot)) throw new Error("The local phone socket path is unsafe.")
    if (dirname(parent) === parent) break
  }
  return dir
}

export function verifySocket(socketPath, uid) {
  socketDirectory(socketPath, uid)
  const socket = lstatSync(socketPath)
  if (!socket.isSocket() || socket.uid !== uid || (socket.mode & 0o777) !== 0o660) {
    throw new Error("The local phone socket is unsafe.")
  }
}

export function bindSocket(socketPath, serve, options) {
  const uid = process.getuid()
  socketDirectory(socketPath, uid)
  try {
    lstatSync(socketPath)
    throw new Error("A file already occupies the phone socket path.")
  } catch (error) {
    if (error.code !== "ENOENT") throw error
  }
  const server = serve({ ...options, unix: socketPath })
  try {
    chmodSync(socketPath, 0o660)
    verifySocket(socketPath, uid)
    return server
  } catch {
    void server.stop(true)
    throw new Error("The local phone socket could not be secured.")
  }
}
