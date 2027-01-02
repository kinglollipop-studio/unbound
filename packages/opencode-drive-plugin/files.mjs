// Names and types of files, without anything from Google.
import fs from "node:fs/promises"
import os from "node:os"
import path from "node:path"

/** OpenCode loads the plugin once for every open folder, each with its own copy of this code. This is what they share. */
export const shared = globalThis[Symbol.for("unbound.drive")] ??= { copies: new Set(), turn: Promise.resolve(), triedAt: 0, places: new Map() }

export const dataFolder = path.join(process.env.XDG_DATA_HOME || path.join(os.homedir(), ".local", "share"), "unbound")

/** Leave enough room for the server and other projects while moving a file. */
export async function hasSpace(folder, bytes) {
  const disk = await fs.statfs(folder)
  return disk.bavail * disk.bsize >= bytes + 1e9
}

/** gwscli's media request ends at 60 seconds, even while bytes are arriving. */
export function downloadSeconds(bytes, sample, now = Date.now()) {
  if (!Number.isSafeInteger(bytes) || !Number.isFinite(sample?.rate) || sample.rate <= 0 ||
      !Number.isFinite(sample.at) || now - sample.at >= 86_400_000) return
  const seconds = Math.ceil(bytes / sample.rate)
  if (seconds > 60) return seconds
}

export function previewExport(mimeType) {
  if (!mimeType?.startsWith(google)) return { kind: "file" }
  const kind = mimeType.slice(google.length)
  if (kind === "folder") return { kind: "folder" }
  if (!["document", "spreadsheet", "presentation"].includes(kind)) return { kind: "unsupported" }
  return { kind: "export", ...exportAs(mimeType, "pdf") }
}

/** A name the cache and the system viewer can use, with an extension for what Google calls the type. */
export function previewName(title, mimeType, extension) {
  const name = safeName(title)
  if (extension) return `${name}.${extension}`
  if (path.extname(name)) return name
  const known = Object.entries(types).find(([, type]) => type === mimeType)?.[0]
  return known ? `${name}.${known}` : name
}

const downloads = {
  open: path.join(dataFolder, "drive-open"),
  check: path.join(dataFolder, "drive-check"),
  inline: path.join(dataFolder, "drive-inline"),
}

/** An abandoned preview copy is removed even while the same server keeps running. */
export const inlineStaleMs = 30 * 60_000

export async function pruneInlineFolder(folder, now = Date.now()) {
  for (const entry of await fs.readdir(folder, { withFileTypes: true })) {
    if (!entry.isDirectory()) continue
    const file = path.join(folder, entry.name)
    const pid = /^inline-(\d+)-[a-zA-Z0-9]{6}$/.exec(entry.name)?.[1]
    let alive = false
    if (pid) {
      try { process.kill(Number(pid), 0); alive = true } catch (error) { alive = error.code !== "ESRCH" }
    }
    const info = await fs.lstat(file, { bigint: true }).catch(() => undefined)
    if (!info) continue
    if (alive && now - Number(info.mtimeMs) < inlineStaleMs) continue
    try { await fs.rm(file, { recursive: true, force: true }) } catch {}
  }
}

export async function pruneInlineDownloads(now = Date.now()) {
  try { await pruneInlineFolder(downloads.inline, now) } catch {}
}

/** These private directories hold only downloaded copies, never the owner's originals. */
export function prepareDownloads() {
  return shared.preparingDownloads ??= Promise.all(Object.entries(downloads).map(async ([kind, folder]) => {
    await fs.mkdir(folder, { recursive: true, mode: 0o700 })
    if (!(await fs.lstat(folder)).isDirectory()) throw new Error("Google Drive's temporary folder isn't a directory.")
    if (kind === "inline") { await pruneInlineFolder(folder); return }
    for (const entry of await fs.readdir(folder, { withFileTypes: true })) {
      if (!entry.isDirectory()) continue
      const pid = new RegExp(`^${kind}-(\\d+)-[a-zA-Z0-9]{6}$`).exec(entry.name)?.[1]
      const file = path.join(folder, entry.name)
      if (pid) {
        try { process.kill(Number(pid), 0); continue } catch (error) { if (error.code !== "ESRCH") continue }
      } else if (kind !== "check" || !/^check-[a-zA-Z0-9]{6}$/.test(entry.name)
          || Date.now() - (await fs.lstat(file)).mtimeMs < 86_400_000) continue
      // A single inaccessible destination shouldn't block transfers to other folders.
      try {
        if (kind === "open") await clearOpen(file)
        await fs.rm(file, { recursive: true, force: true })
      } catch {}
    }
  })).catch((error) => { shared.preparingDownloads = undefined; throw error })
}

export async function downloadHome(kind) {
  await prepareDownloads()
  return downloads[kind]
}

export async function stageInline() {
  const home = await downloadHome("inline")
  await pruneInlineFolder(home)
  const folder = await fs.mkdtemp(path.join(home, `inline-${process.pid}-`))
  return { token: path.basename(folder), folder, file: path.join(folder, "file"),
    close: async () => { await fs.rm(folder, { recursive: true, force: true }).catch(() => {}) } }
}

async function clearOpen(record) {
  const json = await fs.readFile(path.join(record, "destination.json"), "utf8").catch((error) => {
    if (error.code !== "ENOENT") throw error
  })
  if (!json) return
  const entry = JSON.parse(json)
  if (typeof entry?.folder !== "string" || !path.isAbsolute(entry.folder) ||
      path.basename(entry.folder) !== `.drive-${path.basename(record)}`) return
  const info = await fs.lstat(entry.folder, { bigint: true }).catch((error) => {
    if (error.code !== "ENOENT") throw error
  })
  // If someone replaced the folder, leave it alone. Never scan a project for possible leftovers.
  if (info?.isDirectory() && String(info.dev) === entry.dev && String(info.ino) === entry.ino) {
    await fs.rm(entry.folder, { recursive: true, force: true })
  }
}

/** Stage beside the destination so publishing doesn't need to copy its bytes across disks. */
export async function stageOpen(target) {
  const home = await downloadHome("open")
  const record = await fs.mkdtemp(path.join(home, `open-${process.pid}-`))
  const folder = path.join(target, `.drive-${path.basename(record)}`)
  let created = false
  try {
    await fs.mkdir(folder, { mode: 0o700 })
    created = true
    const info = await fs.lstat(folder, { bigint: true })
    const pending = path.join(record, "destination.new")
    await fs.writeFile(pending, JSON.stringify({ folder, dev: String(info.dev), ino: String(info.ino) }), { mode: 0o600 })
    await fs.rename(pending, path.join(record, "destination.json"))
  } catch (error) {
    if (created) await fs.rmdir(folder).catch(() => {})
    await fs.rm(record, { recursive: true, force: true }).catch(() => {})
    throw error
  }
  return { folder, close: async () => {
    await clearOpen(record)
    await fs.rm(record, { recursive: true, force: true })
  } }
}

const types = {
  csv: "text/csv", css: "text/css", gif: "image/gif", heic: "image/heic", html: "text/html", jpeg: "image/jpeg", jpg: "image/jpeg",
  json: "application/json", m4a: "audio/mp4", md: "text/markdown", mov: "video/quicktime", mp3: "audio/mpeg", mp4: "video/mp4",
  pdf: "application/pdf", png: "image/png", svg: "image/svg+xml", txt: "text/plain", wav: "audio/wav", webm: "video/webm",
  webp: "image/webp", zip: "application/zip",
  docx: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
  pptx: "application/vnd.openxmlformats-officedocument.presentationml.presentation",
  xlsx: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
}

export const typeOf = (name) => types[path.extname(name).slice(1).toLowerCase()] ?? "application/octet-stream"

const google = "application/vnd.google-apps."
export const folderType = google + "folder"

/** The formats a Google document can be copied out as, the usual one first. */
const exports = {
  document: ["docx", "pdf", "txt", "md"],
  spreadsheet: ["xlsx", "csv", "pdf"],
  presentation: ["pptx", "pdf"],
  drawing: ["png", "pdf", "svg"],
}

/** Undefined for an ordinary file, which is copied as it is. */
export function exportAs(mimeType, format) {
  if (!mimeType?.startsWith(google)) return undefined
  const choices = exports[mimeType.slice(google.length)]
  if (!choices) throw new Error("Google Drive can't copy this kind of item out as a file.")
  const extension = format ?? choices[0]
  if (!choices.includes(extension)) throw new Error(`This can be copied as ${choices.join(", ")}.`)
  return { extension, mimeType: types[extension] }
}

/** A title from Drive as a plain file name. Someone else may have chosen it, so it can't lead out of the folder. */
export function safeName(title) {
  const name = String(title ?? "").replace(/[/\\:\u0000-\u001f\u007f]+/g, " ").replace(/^[.\s]+/, "").trim()
  const extension = path.extname(name).slice(0, 20)
  return name.slice(0, name.length - path.extname(name).length).slice(0, 120).trim() + extension || "File"
}

/** Puts a file in the folder under the first name that isn't taken: "Plan.pdf", then "Plan 2.pdf". */
export async function placeFile(file, folder, name) {
  const { name: base, ext } = path.parse(name)
  for (let number = 1; ; number++) {
    const target = path.join(folder, number === 1 ? name : `${base} ${number}${ext}`)
    try {
      // Neither of these replaces a file, even one that appeared just now. Not every disk can link.
      await fs.link(file, target).catch((error) => {
        if (error.code === "EEXIST") throw error
        return fs.copyFile(file, target, fs.constants.COPYFILE_EXCL)
      })
      return target
    } catch (error) {
      if (error.code !== "EEXIST") throw error
    }
  }
}

/** Where a path really leads, also when its last parts don't exist yet. */
export async function realPath(file) {
  try {
    return await fs.realpath(file)
  } catch (error) {
    if (error.code !== "ENOENT" || path.dirname(file) === file) throw error
    return path.join(await realPath(path.dirname(file)), path.basename(file))
  }
}

export function readableSize(bytes) {
  if (!Number.isFinite(bytes)) return undefined
  const units = ["bytes", "KB", "MB", "GB", "TB"]
  let unit = 0
  while (bytes >= 1000 && unit < units.length - 1) { bytes /= 1000; unit++ }
  return `${unit === 0 || bytes >= 100 ? Math.round(bytes) : Number(bytes.toFixed(1))} ${units[unit]}`
}
