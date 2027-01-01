// Deletes the server's copy of a saved file, but only after comparing it with what Google Drive really holds.
import { execFile } from "node:child_process"
import { createHash } from "node:crypto"
import { createReadStream } from "node:fs"
import fs from "node:fs/promises"
import path from "node:path"
import { pipeline } from "node:stream/promises"
import { downloadHome, hasSpace, placeFile } from "./files.mjs"

/** What changes when a file is written again or replaced. */
export async function fingerprint(file) {
  return signature(await fs.lstat(file, { bigint: true }))
}
const contents = (info) => [info.dev, info.ino, info.size, info.mtimeNs]
const signature = (info) => [...contents(info), info.ctimeNs].join(" ")

async function digest(stream, signal) {
  const hash = createHash("sha256")
  await pipeline(stream, hash, { signal })
  return hash.digest("hex")
}

/** Whether Git keeps this file. Anything but a clear no counts as yes. */
async function inGit(file) {
  if (file.split(path.sep).includes(".git")) return true
  let folder = path.dirname(file)
  while (!await fs.lstat(path.join(folder, ".git")).then(() => true, (error) => error.code !== "ENOENT")) {
    if (path.dirname(folder) === folder) return false
    folder = path.dirname(folder)
  }
  const env = Object.fromEntries(Object.entries(process.env).filter(([name]) => !name.startsWith("GIT_")))
  const args = ["--literal-pathspecs", "-C", path.dirname(file), "ls-files", "--error-unmatch", "--", path.basename(file)]
  return new Promise((resolve) => execFile("git", args, { env, timeout: 30_000 }, (error) => resolve(error?.code !== 1)))
}

/** Why the server's copy has to stay whatever Drive says, or undefined. `asked` is the path before links are followed. */
export async function mustStay(asked, source) {
  if (asked !== source) return "its path leads through a link to another place"
  if (await inGit(source)) return "it belongs to a Git repository"
}

/** Out of everyone's way first, so nothing written to this path in the last moment is deleted. */
export async function take(source, before, original, saved) {
  if (signature(await original.stat({ bigint: true })) !== before) return "it changed while it was being saved"
  const folder = await fs.mkdtemp(path.join(path.dirname(source), ".drive-"))
  const aside = path.join(folder, "file")
  try {
    await fs.rename(source, aside)
    try {
      // A program can give a file its old size and time back, so read it once more. Moving it changes only the
      // last part of what identifies it.
      if (await digest(createReadStream(aside)) !== saved
        || !before.startsWith(contents(await fs.lstat(aside, { bigint: true })).join(" ") + " ")) throw new Error("it changed while it was being saved")
      await fs.unlink(aside)
    } catch (error) {
      const back = await placeFile(aside, path.dirname(source), path.basename(source))
      await fs.unlink(aside)
      return `${error.message}${back === source ? "" : `. It is now at ${back}`}`
    }
  } finally {
    // Only when empty.
    await fs.rmdir(folder).catch(() => {})
  }
}

/**
 * Deletes `source` when a fresh download from Drive holds the same bytes and nobody touched the file since `before`.
 * Answers with why it stays, or undefined once it is gone. Google gives no checksum, so only a download can tell.
 */
export async function removeSaved({ asked, source, before, download, signal }) {
  // Hold the very inode we compare. If the name is replaced, the filesystem cannot recycle its inode
  // under that new file before take() has checked the identity after moving it aside.
  const original = await fs.open(source, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW)
  try {
    const info = await original.stat({ bigint: true })
    if (signature(info) !== before) return "it changed while it was being saved"
    const home = await downloadHome("check")
    const size = Number(info.size)
    if (!await hasSpace(home, size)) return "there isn't enough free space here to compare it with Drive's copy"
    const folder = await fs.mkdtemp(path.join(home, `check-${process.pid}-`))
    try {
      const received = path.join(folder, "file")
      await download(received)
      if ((await fs.stat(received)).size !== size) return "the comparison download was incomplete or a different size"
      const [there, here] = await Promise.all([
        digest(createReadStream(received), signal), digest(original.createReadStream({ autoClose: false }), signal),
      ])
      if (there !== here) return "Drive's copy isn't the same"
      if (await fingerprint(source) !== before) return "it changed while it was being saved"
      // Git may have taken it in meanwhile.
      const stays = await mustStay(asked, source)
      if (stays) return stays
      signal?.throwIfAborted()
      return await take(source, before, original, here)
    } finally {
      await fs.rm(folder, { recursive: true, force: true })
    }
  } finally {
    await original.close()
  }
}
