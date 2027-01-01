import { isUtf8 } from "node:buffer"
import { createHash, randomUUID } from "node:crypto"
import fs from "node:fs/promises"
import path from "node:path"
import { fileURLToPath } from "node:url"

const PLUGIN_ID = "unbound.artifacts"
const SKILL_ID = "unbound.make"
const SKILL_PATH = fileURLToPath(new URL("./skills/make-artifacts/SKILL.md", import.meta.url))
const DRAW_SKILL_ID = "unbound.draw"
const DRAW_SKILL_PATH = fileURLToPath(new URL("./skills/draw-in-replies/SKILL.md", import.meta.url))
const VIDEO_SKILL_ID = "unbound.animate"
const VIDEO_SKILL_PATH = fileURLToPath(new URL("./skills/animate-video/SKILL.md", import.meta.url))

import { setupDesigner } from "./designer.mjs"
import { setupReviews, reviewEvent, reviewMethods, ReviewError } from "./review.mjs"
import { dress, OURS } from "./theme.mjs"

const CREATE_TOOL = "opencode_artifact_create"
const UPDATE_TOOL = "opencode_artifact_update"
const DELETE_TOOL = "opencode_artifact_delete"
const READ_TOOL = "opencode_artifact_read"

const MAX_INLINE_FILE_BYTES = 64 * 1024
const MAX_INLINE_TOTAL_BYTES = 256 * 1024
const MAX_FOLDER_FILE_BYTES = 25 * 1024 * 1024
const MAX_FOLDER_TOTAL_BYTES = 100 * 1024 * 1024
const MAX_PENDING_MUTATION_AGE_MS = 5 * 60 * 1000
const MANIFEST_FILE = "artifact.json"

const HISTORY_KEY_PREFIX = "history:"
const encoder = new TextEncoder()

// Serialize archive mutations. Native tools may still overlap before capture.
const artifactLocks = new Map()
async function withArtifactLock(artifactID, fn) {
  const previous = artifactLocks.get(artifactID) ?? Promise.resolve()
  let release
  const next = new Promise((resolve) => {
    release = resolve
  })
  const tail = previous.then(() => next)
  artifactLocks.set(artifactID, tail)
  await previous
  try {
    return await fn()
  } finally {
    release()
    if (artifactLocks.get(artifactID) === tail) artifactLocks.delete(artifactID)
  }
}

function callKey(event) {
  return JSON.stringify([event.sessionID, event.messageID, event.id])
}

function isValidArtifactID(value) {
  return typeof value === "string" && /^art_[A-Za-z0-9_-]+$/.test(value)
}

function sha256Hex(bytes) {
  return createHash("sha256").update(bytes).digest("hex")
}

function normalizeRelativePath(raw) {
  if (typeof raw !== "string") return null
  const trimmed = raw
    .replaceAll("\\", "/")
    .replace(/^(?:\.\/)+/u, "")
    .replace(/^\/+/u, "")
  if (!trimmed || trimmed.includes("\0")) return null
  const segments = trimmed.split("/")
  if (segments.some((part) => !part || part === "." || part === "..")) return null
  return segments.join("/")
}

function sanitizeTitle(title) {
  const cleaned = String(title ?? "Artifact")
    .trim()
    .replace(/[<>:"/\\|?*\u0000-\u001f]+/g, " ")
    .replace(/\s+/g, " ")
    .trim()
    .slice(0, 64)
  return cleaned || "Artifact"
}

function idSuffix10(artifactID) {
  return sha256Hex(artifactID).slice(0, 10)
}

function folderNameFor(title, artifactID) {
  return `${sanitizeTitle(title)} - ${idSuffix10(artifactID)}`
}

function versionsRoot(directory) {
  return path.join(directory, "Artifacts", "Versions")
}

function manifestPath(directory, folderName) {
  return path.join(versionsRoot(directory), folderName, "manifest.json")
}

function revisionDir(directory, folderName, revision) {
  return path.join(versionsRoot(directory), folderName, `Revision ${revision}`)
}

async function writeAtomicFile(filePath, content) {
  const tempPath = `${filePath}.tmp-${randomUUID()}`
  try {
    await fs.writeFile(tempPath, content, { flag: "wx", mode: 0o600 })
    await fs.rename(tempPath, filePath)
  } finally {
    await fs.rm(tempPath, { force: true }).catch(() => undefined)
  }
}

async function statIfPresent(target) {
  try {
    return await fs.lstat(target)
  } catch (error) {
    if (error.code === "ENOENT") return undefined
    throw error
  }
}

async function checkedDirectory(target, create) {
  if (create) {
    try {
      await fs.mkdir(target, { mode: 0o700 })
      return true
    } catch (error) {
      if (error.code !== "EEXIST") throw error
    }
  }
  // lstat refuses a symlink even when it points to a directory.
  if (!(await statIfPresent(target))?.isDirectory()) throw new Error("archive_directory_unavailable")
  return false
}

async function checkArchiveFolder(directory, folderName, artifactID, create = false) {
  if (path.basename(folderName) !== folderName || !/ - [0-9a-f]{10}$/u.test(folderName)) {
    throw new Error("invalid_archive_folder")
  }
  await checkedDirectory(path.join(directory, "Artifacts"), create)
  await checkedDirectory(versionsRoot(directory), create)
  const archive = path.join(versionsRoot(directory), folderName)
  const created = await checkedDirectory(archive, create)
  const owner = path.join(archive, ".artifact-id")
  if (created) {
    await fs.writeFile(owner, artifactID + "\n", { flag: "wx", mode: 0o600 })
  } else if (!(await statIfPresent(owner))?.isFile() || await fs.readFile(owner, "utf8") !== artifactID + "\n") {
    // Never adopt or overwrite a folder that belongs to another artifact.
    throw new Error("archive_folder_collision")
  }
}

async function commitRevision(directory, folderName, artifactID, revision, fileMap) {
  await checkArchiveFolder(directory, folderName, artifactID, true)
  const targetDir = revisionDir(directory, folderName, revision)
  if (await statIfPresent(targetDir)) throw new Error("archive_revision_collision")
  const staging = `${targetDir}.staging-${randomUUID()}`
  await fs.mkdir(staging, { mode: 0o700 })
  try {
    for (const [rel, bytes] of Object.entries(fileMap)) {
      const clean = normalizeRelativePath(rel)
      if (clean !== rel) throw new Error("invalid_archive_path")
      const dest = path.join(staging, ...clean.split("/"))
      await fs.mkdir(path.dirname(dest), { recursive: true, mode: 0o700 })
      await fs.writeFile(dest, bytes, { flag: "wx", mode: 0o600 })
    }
    // Reserve the revision path exclusively before publishing. A pre-existing
    // empty directory is as much a collision as one containing files.
    try {
      await fs.mkdir(targetDir, { mode: 0o700 })
    } catch (error) {
      if (error.code === "EEXIST") throw new Error("archive_revision_collision")
      throw error
    }
    await fs.rename(staging, targetDir)
  } finally {
    await fs.rm(staging, { recursive: true, force: true }).catch(() => undefined)
  }
}

async function readDirectoryBytes(baseDir) {
  const out = Object.create(null)
  let total = 0
  async function walk(current, prefix) {
    const entries = await fs.readdir(current, { withFileTypes: true })
    for (const entry of entries) {
      const rel = prefix ? `${prefix}/${entry.name}` : entry.name
      const full = path.join(current, entry.name)
      if (entry.isDirectory()) await walk(full, rel)
      else if (entry.isFile()) {
        const { size } = await fs.lstat(full)
        total += size
        if (size > MAX_FOLDER_FILE_BYTES || total > MAX_FOLDER_TOTAL_BYTES) throw new Error("archive_too_large")
        out[rel] = new Uint8Array(await fs.readFile(full))
      } else throw new Error("invalid_archive_entry")
    }
  }
  await walk(baseDir, "")
  return out
}

// The index records the bytes at capture time. Check the saved files before
// returning them to a reader or carrying them into a new revision.
async function verifiedRevision(directory, index, meta) {
  const expected = meta.fileManifest
  if (!expected || !Object.keys(expected).length) return null
  let actual
  try {
    await checkArchiveFolder(directory, index.folderName, index.artifactID)
    const revision = revisionDir(directory, index.folderName, meta.revision)
    if (!(await statIfPresent(revision))?.isDirectory()) return null
    actual = await readDirectoryBytes(revision)
  } catch {
    return null
  }
  const names = Object.keys(actual)
  if (names.length !== Object.keys(expected).length) return null
  for (const name of names) {
    const entry = expected[name]
    if (!Object.hasOwn(expected, name) || !entry ||
        entry.bytes !== actual[name].byteLength || entry.sha256 !== sha256Hex(actual[name])) return null
  }
  return actual
}

function buildFileManifest(fileBuffers) {
  const keys = Object.keys(fileBuffers).toSorted((a, b) => a.localeCompare(b))
  const manifest = Object.create(null)
  for (const rel of keys) {
    const bytes = fileBuffers[rel]
    manifest[rel] = {
      bytes: bytes.byteLength,
      sha256: sha256Hex(bytes),
      binary: !isUtf8(bytes),
    }
  }
  return manifest
}

// Mirrors Stock OpenCode packages/core/src/artifact.ts inlineFiles() limits.
function computeOmittedPaths(fileBuffers, entry) {
  const omitted = Object.create(null)
  let total = 0
  const keys = Object.keys(fileBuffers).toSorted(
    (a, b) => Number(b === entry) - Number(a === entry) || a.localeCompare(b),
  )
  for (const rel of keys) {
    const bytes = fileBuffers[rel]
    if (bytes.byteLength > MAX_INLINE_FILE_BYTES || total + bytes.byteLength > MAX_INLINE_TOTAL_BYTES || !isUtf8(bytes)) {
      omitted[rel] = bytes.byteLength
      continue
    }
    total += bytes.byteLength
  }
  return omitted
}

function parseManifestAssets(bytes) {
  if (!bytes) return { present: false, assets: undefined, server: undefined, migrations: [] }
  try {
    const parsed = JSON.parse(Buffer.from(bytes).toString("utf8"))
    const assets = typeof parsed.assets === "string" ? normalizeRelativePath(parsed.assets) ?? undefined : undefined
    const server = typeof parsed.server === "string" ? normalizeRelativePath(parsed.server) ?? undefined : undefined
    const migrations = Array.isArray(parsed.bindings)
      ? parsed.bindings.flatMap((b) =>
          Array.isArray(b?.migrations)
            ? b.migrations.map((m) => normalizeRelativePath(m)).filter((m) => m !== null)
            : [],
        )
      : []
    return { present: true, assets, server, migrations }
  } catch {
    return { present: true, assets: undefined, server: undefined, migrations: [] }
  }
}

function snapshotEntryFor(entry, manifestBytes) {
  const manifest = parseManifestAssets(manifestBytes)
  if (!manifest.present || !manifest.assets) return entry
  return entry.startsWith(`${manifest.assets}/`) ? entry : `${manifest.assets}/${entry}`
}

function insideDirectory(directory, target) {
  const relative = path.relative(directory, target)
  return relative !== "" && !path.isAbsolute(relative) && relative !== ".." && !relative.startsWith("../")
}

async function readFolderForSnapshot(inputDir, baseDir) {
  // The tool resolves relative paths against a session's cwd. The plugin has
  // no cwd API, so only an explicit absolute folder below this location is safe.
  if (!path.isAbsolute(inputDir)) return { ok: false, reason: "relative_folder_unverified" }
  const resolved = path.resolve(inputDir)
  if (!insideDirectory(baseDir, resolved)) return { ok: false, reason: "folder_outside_location" }
  let canonicalSource
  try {
    const canonicalBase = await fs.realpath(baseDir)
    canonicalSource = await fs.realpath(resolved)
    if (!insideDirectory(canonicalBase, canonicalSource) ||
        path.relative(baseDir, resolved) !== path.relative(canonicalBase, canonicalSource) ||
        !(await fs.lstat(resolved)).isDirectory()) {
      return { ok: false, reason: "symlink_refused" }
    }
  } catch {
    return { ok: false, reason: "unresolvable_directory" }
  }

  const out = Object.create(null)
  const manifestPathFull = path.join(canonicalSource, MANIFEST_FILE)
  const manifestStat = await fs.lstat(manifestPathFull).catch(() => null)
  let declared = null
  if (manifestStat) {
    if (manifestStat.isSymbolicLink() || !manifestStat.isFile()) return { ok: false, reason: "invalid_manifest" }
    const raw = new Uint8Array(await fs.readFile(manifestPathFull))
    out[MANIFEST_FILE] = raw
    declared = parseManifestAssets(raw)
  }

  const pending = declared
    ? [declared.assets, declared.server, ...declared.migrations].filter((item) => typeof item === "string")
    : [""]
  const found = []
  let totalBytes = 0

  for (let i = 0; i < pending.length; i++) {
    const rel = pending[i]
    const full = rel ? path.join(canonicalSource, ...rel.split("/")) : canonicalSource
    const info = await statIfPresent(full)
    if (info && await fs.realpath(full) !== full) return { ok: false, reason: "symlink_refused" }
    if (!info) continue
    if (info.isSymbolicLink()) return { ok: false, reason: "symlink_refused" }
    if (info.isDirectory()) {
      const entries = await fs.readdir(full, { withFileTypes: true })
      for (const entry of entries) {
        if (entry.name.startsWith(".") || entry.name === "node_modules") continue
        const childRel = rel ? `${rel}/${entry.name}` : entry.name
        pending.push(childRel)
      }
      continue
    }
    if (!info.isFile()) return { ok: false, reason: "special_file_refused" }
    if (info.size > MAX_FOLDER_FILE_BYTES) return { ok: false, reason: "file_too_large" }
    totalBytes += info.size
    if (totalBytes > MAX_FOLDER_TOTAL_BYTES) return { ok: false, reason: "folder_too_large" }
    found.push(rel)
  }

  for (const rel of found) {
    const clean = normalizeRelativePath(rel)
    if (clean !== rel) return { ok: false, reason: "invalid_source_path" }
    out[clean] = new Uint8Array(await fs.readFile(path.join(canonicalSource, ...clean.split("/"))))
  }
  return { ok: true, files: out }
}

const AUTHORING_GUIDE = "Open the make-artifacts skill for authoring guidance."

// The look is a kindness, never a gate: when anything is unusual, the model's files go through untouched.
async function withLook(input) {
  try {
    if (input?.files && typeof input.files === "object") {
      const files = dress(input.files, input.title)
      return files === input.files ? input : { ...input, files }
    }
  } catch {
    // Fall through to the original input.
  }
  return input
}

function withoutLook(result) {
  const files = result?.output?.files
  if (!files || !OURS.some((name) => Object.hasOwn(files, name))) return result
  const kept = Object.fromEntries(Object.entries(files).filter(([name]) => !OURS.includes(name)))
  const content = Array.isArray(result.content)
    ? result.content.map((part) => (part?.type === "text" ? { ...part, text: OURS.reduce((text, name) => text.replace(files[name] ?? "\0", "(Unbound's own)"), part.text) } : part))
    : result.content
  return { ...result, output: { ...result.output, files: kept }, content }
}

function executeNativeTool(tool, input, event, signal) {
  return tool.execute(input, {
    sessionID: event.sessionID,
    agent: event.agent,
    messageID: event.messageID,
    id: event.id,
    signal,
    progress: async () => {},
    tool: {
      call: async () => {
        throw new Error("Nested tool calls are not supported from artifact capture")
      },
    },
  })
}

async function readViaReadTool(ctx, artifactID, event) {
  const tools = await ctx.tool.list()
  const readTool = tools.find((tool) => tool.id === READ_TOOL)
  if (!readTool) return null
  try {
    const res = await executeNativeTool(readTool, { id: artifactID }, event, AbortSignal.timeout(10_000))
    return res?.output ?? null
  } catch {
    return null
  }
}

async function loadIndex(ctx, artifactID) {
  const stored = await ctx.storage.get(HISTORY_KEY_PREFIX + artifactID)
  return stored && typeof stored === "object" ? stored : null
}

function locationKey(directory) {
  return sha256Hex(directory)
}

function ownsIndex(directory, index) {
  return index.locationKey === locationKey(directory)
}

async function saveIndex(ctx, directory, index) {
  index.locationKey = locationKey(directory)
  await ctx.storage.set(HISTORY_KEY_PREFIX + index.artifactID, index)
  if (index.revisions.length === 0) return
  try {
    await checkArchiveFolder(directory, index.folderName, index.artifactID)
    await writeAtomicFile(manifestPath(directory, index.folderName), JSON.stringify(index, null, 2) + "\n")
  } catch {
    // During a missing or occupied archive, preserve the authoritative status
    // in plugin storage without recreating or replacing the project folder.
  }
}

function nativeFilesMatch(content, candidate) {
  const files = Object.entries(content.files)
  const omitted = Object.entries(content.omitted)
  if (files.length + omitted.length === 0 || Object.keys(candidate).length !== files.length + omitted.length) return false
  return files.every(([name, text]) => Object.hasOwn(candidate, name) && isUtf8(candidate[name]) &&
    new TextDecoder().decode(candidate[name]) === text) &&
    omitted.every(([name, size]) => Object.hasOwn(candidate, name) && candidate[name].byteLength === size)
}

function newIndex(artifactID, title) {
  return {
    artifactID,
    folderName: folderNameFor(title ?? artifactID, artifactID),
    latestRevision: 0,
    deleted: false,
    lastKnownServerUpdatedTime: null,
    snapshotsDisabled: false,
    revisions: [],
  }
}

async function disableSnapshots(ctx, directory, artifactID, existing, title, reason) {
  const index = existing ?? newIndex(artifactID, title)
  index.snapshotsDisabled = true
  index.disabledReason = reason
  await saveIndex(ctx, directory, index)
  return index
}

function setGapReceipt(event, info, gap) {
  event.result = {
    ...event.result,
    metadata: {
      ...(event.result.metadata ?? {}),
      unboundArtifact: {
        id: info.id, ...(info.title === undefined ? {} : { title: info.title }),
        ...(info.entry === undefined ? {} : { entry: info.entry }), snapshotSaved: false,
        gap, codemode: Boolean(event.codemode),
      },
    },
  }
}

const string = { type: "string" }
const rpcObject = (properties, required = []) => ({ type: "object", properties, required, additionalProperties: false })
const writeInput = { sessionID: string, requestId: { type: "string", minLength: 1, maxLength: 256 } }
const fileInput = {
  type: "object",
  minProperties: 1,
  additionalProperties: {
    oneOf: [rpcObject({ text: string }, ["text"]), rpcObject({ base64: string }, ["base64"])],
  },
}
const writeReceipt = {
  artifactID: string, revision: { type: "integer", minimum: 1 },
  snapshotSaved: { type: "boolean" }, coverageGap: string,
}
const publishReceipt = rpcObject(
  { ...writeReceipt, entry: string, url: string },
  ["artifactID", "entry", "url", "snapshotSaved"],
)
const writeErrors = {
  invalid_artifact_write: rpcObject({}),
  unsupported_artifact_write: rpcObject({}),
  native_artifact_write_failed: rpcObject({}),
  artifact_write_outcome_unknown: rpcObject({}),
}

function decodeRpcFiles(files) {
  const entries = Object.entries(files)
  if (entries.length === 0) throw new Error("Provide at least one artifact file")
  return Object.fromEntries(entries.map(([rel, value]) => {
    if (normalizeRelativePath(rel) !== rel || /^[A-Za-z]:/.test(rel)) throw new Error("Expected artifact-relative file paths")
    if (Object.keys(value).length === 1 && typeof value.text === "string") return [rel, value.text]
    if (Object.keys(value).length === 1 && typeof value.base64 === "string") {
      const bytes = Buffer.from(value.base64, "base64")
      if (bytes.toString("base64") === value.base64) return [rel, bytes]
    }
    throw new Error("Each artifact file must contain exactly one of text or canonical base64")
  }))
}

async function stageRpcFiles(directory, files) {
  const staged = await fs.mkdtemp(path.join(directory, ".unbound-artifact-"))
  try {
    for (const [rel, content] of Object.entries(files)) {
      const target = path.join(staged, ...rel.split("/"))
      await fs.mkdir(path.dirname(target), { recursive: true })
      await fs.writeFile(target, content, { flag: "wx", mode: 0o600 })
    }
    return staged
  } catch (error) {
    await fs.rm(staged, { recursive: true, force: true })
    throw error
  }
}

const rpcDefinition = {
  id: PLUGIN_ID,
  methods: {
    createWithRevision: {
      input: rpcObject({ ...writeInput, title: string, entry: string, files: fileInput,
        visibility: { enum: ["local", "private", "public"] } }, ["sessionID", "requestId", "title", "files"]),
      output: publishReceipt,
      errors: writeErrors,
    },
    updateWithRevision: {
      input: rpcObject({ ...writeInput, artifactID: string, title: string, entry: string, files: fileInput },
        ["sessionID", "requestId", "artifactID"]),
      output: publishReceipt,
      errors: writeErrors,
    },
    deleteWithRevision: {
      input: rpcObject({ ...writeInput, artifactID: string }, ["sessionID", "requestId", "artifactID"]),
      output: rpcObject({ ...writeReceipt, deleted: { type: "boolean" } }, ["artifactID", "deleted", "snapshotSaved"]),
      errors: writeErrors,
    },
    ...reviewMethods,
    capabilities: {
      input: { type: "object", additionalProperties: false, properties: {} },
      output: {
        type: "object",
        required: [
          "pluginID",
          "opencodeVersion",
          "experimentalArtifactKeys",
          "sessionKeys",
          "hasArtifactReadApi",
          "hasArtifactListApi",
          "hasSessionCwdApi",
          "officeExportsEnabled",
          "hookedTools",
          "readToolAvailable",
        ],
        properties: {
          pluginID: { type: "string" },
          opencodeVersion: { type: "string" },
          experimentalArtifactKeys: { type: "array", items: { type: "string" } },
          sessionKeys: { type: "array", items: { type: "string" } },
          hasArtifactReadApi: { type: "boolean" },
          hasArtifactListApi: { type: "boolean" },
          hasSessionCwdApi: { type: "boolean" },
          officeExportsEnabled: { type: "boolean" },
          hookedTools: { type: "array", items: { type: "string" } },
          readToolAvailable: { type: "boolean" },
        },
      },
    },
    listRevisions: {
      input: {
        type: "object",
        required: ["artifactID"],
        additionalProperties: false,
        properties: { artifactID: { type: "string" } },
      },
      output: {
        type: "object",
        required: ["found", "artifactID", "deleted", "snapshotsDisabled", "revisions"],
        properties: {
          found: { type: "boolean" },
          artifactID: { type: "string" },
          folderName: { type: "string" },
          latestRevision: { type: "number" },
          latestRevisionVerified: { type: "boolean" },
          deleted: { type: "boolean" },
          snapshotsDisabled: { type: "boolean" },
          disabledReason: { type: "string" },
          coverageGap: { type: "string" },
          lastKnownServerUpdatedTime: { type: "number" },
          revisions: { type: "array", items: { type: "object" } },
        },
      },
    },
    getRevision: {
      input: {
        type: "object",
        required: ["artifactID", "revision"],
        additionalProperties: false,
        properties: {
          artifactID: { type: "string" },
          revision: { type: "number" },
        },
      },
      output: {
        type: "object",
        required: ["found", "artifactID", "revision", "files", "binaryFiles", "fileManifest"],
        properties: {
          found: { type: "boolean" },
          artifactID: { type: "string" },
          revision: { type: "number" },
          meta: { type: "object" },
          files: { type: "object" },
          binaryFiles: { type: "object" },
          fileManifest: { type: "object" },
          error: { type: "string" },
        },
      },
    },
  },
  events: {
    reviewChanged: reviewEvent,
    revisionRecorded: {
      schema: {
        type: "object",
        required: [
          "artifactID",
          "revision",
          "action",
          "title",
          "entry",
          "fileCount",
          "snapshotSaved",
          "captureStatus",
          "codemode",
        ],
        properties: {
          artifactID: { type: "string" },
          revision: { type: "number" },
          action: { type: "string" },
          title: { type: "string" },
          entry: { type: "string" },
          fileCount: { type: "number" },
          snapshotSaved: { type: "boolean" },
          captureStatus: { type: "string" },
          codemode: { type: "boolean" },
        },
      },
    },
  },
}

export default {
  id: PLUGIN_ID,
  async setup(ctx) {
    const directory = ctx.location.directory
    const pendingMutations = new Map()
    const skillBody = await fs.readFile(SKILL_PATH, "utf8")
    const drawBody = await fs.readFile(DRAW_SKILL_PATH, "utf8")
    const videoBody = await fs.readFile(VIDEO_SKILL_PATH, "utf8")

    // 1. Register the Make artifact authoring skill with a real AbsolutePath. Without it in every chat, some models
    // write a plain HTML file instead, because Code Mode keeps the artifact tools out of sight.
    await ctx.skill.transform((editor) => {
      editor.add({
        id: SKILL_ID,
        name: "make-artifacts",
        description:
          "Use when making or changing an artifact in Unbound, from a page or deck to an interactive workspace. An HTML file in the project is not an artifact.",
        autoinvoke: true,
        path: SKILL_PATH,
        content: skillBody,
      })
      // Models read this description in every chat, so they know that a reply can show more than words.
      editor.add({
        id: DRAW_SKILL_ID,
        name: "draw-in-replies",
        description:
          "Show a small chart, drawing or interactive piece inside a reply. Use Make for a page, report, deck or anything to keep.",
        autoinvoke: true,
        path: DRAW_SKILL_PATH,
        content: drawBody,
      })
      editor.add({
        id: VIDEO_SKILL_ID,
        name: "animate-video",
        description:
          "Make a video by drawing and animating it yourself: motion graphics, explainers, titles and moving diagrams. Needs no video model. For footage that looks filmed, use generate_video.",
        autoinvoke: true,
        path: VIDEO_SKILL_PATH,
        content: videoBody,
      })
    })

    // Point direct and Code Mode callers to the same authoring skill.
    await ctx.tool.transform((editor) => {
      for (const id of [CREATE_TOOL, UPDATE_TOOL]) {
        if (!editor.get(id)) continue
        editor.update(id, (tool) => {
          tool.description = `${tool.description}\n${AUTHORING_GUIDE}`
        })
      }
    })

    // 2. Register typed RPC surface + live SSE event emitter.
    await setupDesigner(ctx, (id, call) => (isValidArtifactID(id) ? readViaReadTool(ctx, id, call) : null),
      (entry, files) => snapshotEntryFor(entry, files?.[MANIFEST_FILE]))

    const reviews = await setupReviews(ctx, {
      withArtifactLock,
      loadOwnedIndex: async (id) => {
        const index = isValidArtifactID(id) && await loadIndex(ctx, id)
        return index && ownsIndex(directory, index) ? index : null
      },
      readNative: (id, call) => readViaReadTool(ctx, id, call),
      verifyArchive: (index, record) => verifiedRevision(directory, index, record),
      nativeFilesMatch,
      normalizeRelativePath,
      snapshotEntryFor: (entry, files) => snapshotEntryFor(entry, files[MANIFEST_FILE]),
      hasPendingMutation: (id) => [...pendingMutations.values()].some((item) =>
        item.artifactID === id && Date.now() - item.started <= MAX_PENDING_MUTATION_AGE_MS),
      emit: async (payload) => {
        try {
          await rpc.events.emit("reviewChanged", payload)
        } catch {
          // The review is already stored; a refresh still sees it.
        }
      },
    })

    const rpc = await ctx.rpc.register(rpcDefinition, {
      createWithRevision: (input, call) => writeWithRevision(CREATE_TOOL, input, call),
      updateWithRevision: (input, call) => writeWithRevision(UPDATE_TOOL, input, call),
      deleteWithRevision: (input, call) => writeWithRevision(DELETE_TOOL, input, call),
      getReview: reviews.getReview,
      submitReview: async (input, call) => {
        try {
          return await reviews.submitReview(input)
        } catch (error) {
          if (error instanceof ReviewError) return call.error(error.code, error.message, {})
          return call.error("review_unconfirmed", "OpenCode could not confirm this decision. Retry the same decision.", {})
        }
      },
      capabilities: async () => {
        const experimentalArtifactKeys = Object.keys(ctx.experimental?.artifact ?? {}).toSorted()
        const sessionKeys = Object.keys(ctx.session ?? {}).toSorted()
        const tools = await ctx.tool.list()
        return {
          pluginID: PLUGIN_ID,
          opencodeVersion: ctx.app?.version ?? "unknown",
          experimentalArtifactKeys,
          sessionKeys,
          hasArtifactReadApi: experimentalArtifactKeys.includes("read") || experimentalArtifactKeys.includes("get"),
          hasArtifactListApi: experimentalArtifactKeys.includes("list"),
          hasSessionCwdApi: sessionKeys.includes("cwd"),
          officeExportsEnabled: false,
          hookedTools: [CREATE_TOOL, UPDATE_TOOL, DELETE_TOOL],
          readToolAvailable: tools.some((tool) => tool.id === READ_TOOL),
        }
      },
      listRevisions: async ({ artifactID }) => {
        if (!isValidArtifactID(artifactID)) {
          return { found: false, artifactID, deleted: false, snapshotsDisabled: false, revisions: [] }
        }
        const index = await loadIndex(ctx, artifactID)
        if (!index || !ownsIndex(directory, index)) {
          return { found: false, artifactID, deleted: false, snapshotsDisabled: false, revisions: [] }
        }
        return {
          found: true,
          artifactID,
          folderName: index.folderName,
          latestRevision: index.latestRevision,
          latestRevisionVerified: Boolean(index.revisions.at(-1) &&
            await verifiedRevision(directory, index, index.revisions.at(-1))),
          deleted: Boolean(index.deleted),
          snapshotsDisabled: Boolean(index.snapshotsDisabled),
          ...(index.disabledReason ? { disabledReason: index.disabledReason } : {}),
          ...(index.coverageGap ? { coverageGap: index.coverageGap } : {}),
          ...(typeof index.lastKnownServerUpdatedTime === "number"
            ? { lastKnownServerUpdatedTime: index.lastKnownServerUpdatedTime }
            : {}),
          revisions: index.revisions,
        }
      },
      getRevision: async ({ artifactID, revision }) => {
        if (!isValidArtifactID(artifactID) || !Number.isInteger(revision) || revision < 1) {
          return { found: false, artifactID, revision, files: {}, binaryFiles: {}, fileManifest: {} }
        }
        const index = await loadIndex(ctx, artifactID)
        const meta = index?.revisions?.find((r) => r.revision === revision)
        if (!index || !ownsIndex(directory, index) || !meta) {
          return { found: false, artifactID, revision, files: {}, binaryFiles: {}, fileManifest: {} }
        }
        const raw = await verifiedRevision(directory, index, meta)
        if (!raw) {
          return {
            found: false, artifactID, revision, error: "revision_incomplete",
            files: {}, binaryFiles: {}, fileManifest: {},
          }
        }
        const files = Object.create(null)
        const binaryFiles = Object.create(null)
        for (const [rel, bytes] of Object.entries(raw).toSorted(([a], [b]) => a.localeCompare(b))) {
          if (isUtf8(bytes)) {
            files[rel] = Buffer.from(bytes).toString("utf8")
          } else {
            binaryFiles[rel] = {
              bytes: bytes.byteLength,
              sha256: sha256Hex(bytes),
              base64: Buffer.from(bytes).toString("base64"),
            }
          }
        }
        return {
          found: true,
          artifactID,
          revision,
          meta,
          files,
          binaryFiles,
          fileManifest: meta.fileManifest ?? {},
        }
      },
    })

    const emitRevision = async (payload) => {
      try {
        await rpc.events.emit("revisionRecorded", payload)
      } catch {
        // Non-fatal: state is already persisted on disk and in plugin storage.
      }
    }

    const reportGap = async (event, info, index, gap) => {
      setGapReceipt(event, info, gap)
      await emitRevision({
        artifactID: info.id, revision: index?.latestRevision ?? 0,
        action: event.tool === CREATE_TOOL ? "create" : "update",
        title: info.title, entry: info.entry, fileCount: 0, snapshotSaved: false,
        captureStatus: gap, codemode: Boolean(event.codemode),
      })
    }

    // Record overlap before reading a baseline. Since a cancelled call can
    // lack an after hook, this records uncertainty without blocking native tools.
    const prepareMutation = async (event) => {
      if (event.tool === CREATE_TOOL || event.tool === UPDATE_TOOL) event.input = await withLook(event.input)
      if (event.tool !== UPDATE_TOOL && event.tool !== DELETE_TOOL) return
      const artifactID = event.input?.id
      if (!isValidArtifactID(artifactID)) return
      const key = callKey(event)
      const now = Date.now()
      const capture = { artifactID, started: now, overlapped: false, beforeContent: null }
      for (const [pendingKey, pending] of pendingMutations) {
        if (now - pending.started > MAX_PENDING_MUTATION_AGE_MS) {
          pendingMutations.delete(pendingKey)
          continue
        }
        if (pending.artifactID === artifactID) {
          pending.overlapped = true
          capture.overlapped = true
        }
      }
      pendingMutations.set(key, capture)
      if (event.tool === UPDATE_TOOL && !capture.overlapped) {
        capture.beforeContent = await readViaReadTool(ctx, artifactID, event)
      }
      return capture
    }
    await ctx.tool.hook("execute.before", async (event) => {
      await prepareMutation(event)
    })

    const captureResult = async (event, stashed, alreadyLocked = false) => {
      const captureLocked = async (artifactID, fn) => alreadyLocked ? fn() : withArtifactLock(artifactID, fn)
      if (event.status !== "completed") return
      if (![CREATE_TOOL, UPDATE_TOOL, DELETE_TOOL].includes(event.tool)) return

      if (event.tool === DELETE_TOOL) {
        const artifactID = event.result?.output?.id ?? event.input?.id
        if (!isValidArtifactID(artifactID)) return
        await captureLocked(artifactID, async () => {
          const index = await loadIndex(ctx, artifactID)
          if (!index || !ownsIndex(directory, index)) return
          index.deleted = true
          index.deletedAt = Date.now()
          await saveIndex(ctx, directory, index)
          event.result = {
            ...event.result,
            metadata: {
              ...(event.result?.metadata ?? {}),
              unboundArtifact: {
                id: artifactID,
                deleted: true,
                latestRevision: index.latestRevision,
                snapshotSaved: false,
                codemode: Boolean(event.codemode),
              },
            },
          }
          const last = index.revisions[index.revisions.length - 1]
          await emitRevision({
            artifactID,
            revision: index.latestRevision,
            action: "delete",
            title: last?.title ?? artifactID,
            entry: last?.entry ?? "",
            fileCount: 0,
            snapshotSaved: false,
            captureStatus: "deleted",
            codemode: Boolean(event.codemode),
          })
        }).catch(() => setGapReceipt(event, { id: artifactID }, "archive_write_failed"))
        return
      }

      const info = event.result?.output
      const artifactID = info?.id
      if (!isValidArtifactID(artifactID)) return

      await captureLocked(artifactID, async () => {
        let index = await loadIndex(ctx, artifactID)
        if (index && !ownsIndex(directory, index)) {
          setGapReceipt(event, info, "artifact_location_mismatch")
          return
        }
        const session = await ctx.session.get({ sessionID: event.sessionID })
        if (session.location.directory !== directory || ctx.location.workspaceID || info.provider !== "local" || info.visibility !== "local") {
          setGapReceipt(event, info, "artifact_location_unverified")
          return
        }
        const hasFiles = event.input?.files && typeof event.input.files === "object"
        const hasDirectory = typeof event.input?.directory === "string" && event.input.directory.length > 0
        const writeRevision = async (folderName, revision, buffers) => {
          try {
            await commitRevision(directory, folderName, artifactID, revision, buffers)
            return true
          } catch (error) {
            if (error.message !== "archive_revision_collision") throw error
            index = await disableSnapshots(ctx, directory, artifactID, index, info.title, error.message)
            await reportGap(event, info, index, error.message)
            return false
          }
        }
        const recordOverlap = async () => {
          const reason = "overlapping_artifact_update"
          index ??= newIndex(artifactID, info.title)
          index.coverageGap = reason
          await saveIndex(ctx, directory, index)
          await reportGap(event, info, index, reason)
        }

        if (event.tool === UPDATE_TOOL && index?.snapshotsDisabled) {
          await reportGap(event, info, index, index.disabledReason ?? "snapshots_disabled")
          return
        }
        // A change that waited too long lost its baseline. The next change can recover from a gap.
        if (stashed?.overlapped || (event.tool === UPDATE_TOOL && !stashed)) return recordOverlap()
        const afterContent = await readViaReadTool(ctx, artifactID, event)
        if (stashed?.overlapped) return recordOverlap()
        if (afterContent?.info?.id !== artifactID || afterContent.info.time.updated !== info.time.updated ||
            afterContent.info.sessionID !== info.sessionID || afterContent.info.title !== info.title ||
            afterContent.info.entry !== info.entry) {
          await disableSnapshots(ctx, directory, artifactID, index, info.title, "native_readback_mismatch")
          await reportGap(event, info, index, "native_readback_mismatch")
          return
        }

        // For updates, enforce strict continuity before writing any new revision.
        if (event.tool === UPDATE_TOOL) {
          const beforeContent = stashed?.artifactID === artifactID ? stashed.beforeContent : null
          const untrackedCreate = !index
          const coverageGap = index?.coverageGap
          const omittedCount = Object.keys(beforeContent?.omitted ?? {}).length
          const canReadBaseline = beforeContent?.info && omittedCount === 0
          const outOfBandEdit =
            Boolean(index) &&
            typeof beforeContent?.info?.time?.updated === "number" &&
            index.lastKnownServerUpdatedTime !== beforeContent.info.time.updated

          if (coverageGap && !canReadBaseline && !hasDirectory && Object.keys(afterContent.omitted).length > 0) {
            await reportGap(event, info, index, "overlap_baseline_unverified")
            return
          }
          const needsBaseline = untrackedCreate || outOfBandEdit || !beforeContent?.info || coverageGap
          if (needsBaseline && (!coverageGap || canReadBaseline)) {
            if (!beforeContent?.info) {
              index = await disableSnapshots(ctx, directory, artifactID, index, info.title, "artifact_read_unavailable")
            } else if (omittedCount > 0) {
              const reason = untrackedCreate
                ? "unreadable_omitted_files"
                : "out_of_band_http_mutation_with_omitted_files"
              index = await disableSnapshots(ctx, directory, artifactID, index, beforeContent.info.title, reason)
            } else {
              // Complete baseline is natively available in beforeContent.files (zero omitted files).
              const baseBuffers = Object.create(null)
              for (const [rawPath, text] of Object.entries(beforeContent.files ?? {})) {
                const clean = normalizeRelativePath(rawPath)
                if (clean && typeof text === "string") baseBuffers[clean] = encoder.encode(text)
              }
              const folderName = index?.folderName ?? folderNameFor(beforeContent.info.title, artifactID)
              const baseRev = (index?.latestRevision ?? 0) + 1
              if (!nativeFilesMatch(beforeContent, baseBuffers)) {
                setGapReceipt(event, info, "baseline_readback_mismatch")
                return
              }
              if (stashed?.overlapped) return recordOverlap()
              if (!await writeRevision(folderName, baseRev, baseBuffers)) return
              const baseManifest = buildFileManifest(baseBuffers)
              const baseAction = untrackedCreate || coverageGap ? "recovered-baseline" : "recovered-http-edit"
              const baseRecord = {
                revision: baseRev,
                action: baseAction,
                title: beforeContent.info.title,
                entry: beforeContent.info.entry,
                provider: beforeContent.info.provider,
                visibility: beforeContent.info.visibility ?? null,
                sessionID: beforeContent.info.sessionID ?? event.sessionID,
                codemode: false,
                source: "opencode_artifact_read",
                captureStatus: "complete",
                ...(coverageGap ? { coverageGap } : {}),
                serverUpdatedTime: beforeContent.info.time.updated,
                files: Object.keys(baseManifest),
                fileManifest: baseManifest,
                timestamp: Date.now(),
              }
              index ??= newIndex(artifactID, beforeContent.info.title)
              index.latestRevision = baseRev
              index.lastKnownServerUpdatedTime = beforeContent.info.time.updated
              index.revisions.push(baseRecord)
              delete index.coverageGap
              await saveIndex(ctx, directory, index)
              await emitRevision({
                artifactID,
                revision: baseRev,
                action: baseAction,
                title: baseRecord.title,
                entry: baseRecord.entry,
                fileCount: baseRecord.files.length,
                snapshotSaved: true,
                captureStatus: "complete",
                codemode: baseRecord.codemode,
              })
            }

            if (index.snapshotsDisabled) {
              const gap = index.disabledReason
              event.result = {
                ...event.result,
                metadata: {
                  ...(event.result?.metadata ?? {}),
                  unboundArtifact: {
                    id: artifactID,
                    title: info.title,
                    entry: info.entry,
                    snapshotSaved: false,
                    gap,
                    codemode: Boolean(event.codemode),
                  },
                },
              }
              await emitRevision({
                artifactID,
                revision: index.latestRevision,
                action: "update",
                title: info.title,
                entry: info.entry,
                fileCount: 0,
                snapshotSaved: false,
                captureStatus: gap,
                codemode: Boolean(event.codemode),
              })
              return
            }
          }
        }

        const folderName = index?.folderName ?? folderNameFor(info.title, artifactID)
        const prevMeta = index?.revisions?.[index.revisions.length - 1] ?? null
        const prevBuffers = prevMeta && !index.coverageGap
          ? await verifiedRevision(directory, index, prevMeta)
          : Object.create(null)
        if (!prevBuffers) {
          const gap = "previous_revision_incomplete"
          await disableSnapshots(ctx, directory, artifactID, index, info.title, gap)
          event.result = {
            ...event.result,
            metadata: {
              ...(event.result?.metadata ?? {}),
              unboundArtifact: {
                id: artifactID, title: info.title, entry: info.entry,
                snapshotSaved: false, gap, codemode: Boolean(event.codemode),
              },
            },
          }
          await emitRevision({
            artifactID, revision: prevMeta.revision, action: "update", title: info.title,
            entry: info.entry, fileCount: 0, snapshotSaved: false,
            captureStatus: gap, codemode: Boolean(event.codemode),
          })
          return
        }

        let nextBuffers = Object.create(null)
        let source = "files"

        if (hasDirectory && Object.keys(afterContent.omitted).length === 0) {
          source = "opencode_artifact_read"
          for (const [name, text] of Object.entries(afterContent.files)) {
            nextBuffers[name] = encoder.encode(text)
          }
        } else if (hasDirectory) {
          source = "directory"
          const loaded = await readFolderForSnapshot(event.input.directory, directory)
          if (!loaded.ok) {
            index = await disableSnapshots(ctx, directory, artifactID, index, info.title, loaded.reason)
            event.result = {
              ...event.result,
              metadata: {
                ...(event.result?.metadata ?? {}),
                unboundArtifact: {
                  id: artifactID,
                  title: info.title,
                  entry: info.entry,
                  snapshotSaved: false,
                  gap: loaded.reason,
                  codemode: Boolean(event.codemode),
                },
              },
            }
            await emitRevision({
              artifactID,
              revision: index.latestRevision,
              action: event.tool === CREATE_TOOL ? "create" : "update",
              title: info.title,
              entry: info.entry,
              fileCount: 0,
              snapshotSaved: false,
              captureStatus: loaded.reason,
              codemode: Boolean(event.codemode),
            })
            return
          }
          nextBuffers = loaded.files
        } else if (hasFiles) {
          source = "files"
          const supplied = Object.create(null)
          for (const [rawPath, text] of Object.entries(event.input.files)) {
            const clean = normalizeRelativePath(rawPath)
            if (clean && typeof text === "string") supplied[clean] = encoder.encode(text)
          }

          if (event.tool === UPDATE_TOOL && prevMeta) {
            // Replicate Stock OpenCode packages/core/src/artifact.ts:548-566 carry-forward rules.
            const prevManifestBytes = prevBuffers[MANIFEST_FILE]
            const prevSnapshotEntry = snapshotEntryFor(prevMeta.entry, prevManifestBytes)
            const prevOmittedFromBuffers = computeOmittedPaths(prevBuffers, prevSnapshotEntry)
            const prevManifest = parseManifestAssets(prevManifestBytes)
            const suppliedManifestBytes = supplied[MANIFEST_FILE]
            const sameLayout =
              suppliedManifestBytes === undefined
                ? !prevManifest.present
                : prevManifest.present &&
                  prevManifest.assets !== undefined &&
                  parseManifestAssets(suppliedManifestBytes).assets === prevManifest.assets

            if (sameLayout) {
              for (const rel of Object.keys(prevOmittedFromBuffers)) {
                if (prevManifest.assets === undefined || rel.startsWith(`${prevManifest.assets}/`)) {
                  nextBuffers[rel] = prevBuffers[rel]
                }
              }
            }
          }

          Object.assign(nextBuffers, supplied)
        } else {
          index = await disableSnapshots(ctx, directory, artifactID, index, info.title, "missing_input_payload")
          event.result = {
            ...event.result,
            metadata: {
              ...(event.result?.metadata ?? {}),
              unboundArtifact: {
                id: artifactID,
                title: info.title,
                entry: info.entry,
                snapshotSaved: false,
                gap: "missing_input_payload",
                codemode: Boolean(event.codemode),
              },
            },
          }
          return
        }

        if (stashed?.overlapped) return recordOverlap()
        if (!nativeFilesMatch(afterContent, nextBuffers)) {
          await disableSnapshots(ctx, directory, artifactID, index, info.title, "native_readback_mismatch")
          await reportGap(event, info, index, "native_readback_mismatch")
          return
        }
        const rev = (index?.latestRevision ?? 0) + 1
        if (!await writeRevision(folderName, rev, nextBuffers)) return

        const fileManifest = buildFileManifest(nextBuffers)
        const fileKeys = Object.keys(fileManifest)
        const action = event.tool === CREATE_TOOL ? "create" : "update"
        const serverUpdatedTime = info.time?.updated ?? Date.now()

        const record = {
          revision: rev,
          action,
          title: info.title,
          entry: info.entry,
          provider: info.provider,
          visibility: info.visibility ?? null,
          sessionID: info.sessionID ?? event.sessionID,
          codemode: Boolean(event.codemode),
          source,
          captureStatus: "complete",
          ...(index?.coverageGap ? { coverageGap: index.coverageGap } : {}),
          serverUpdatedTime,
          files: fileKeys,
          fileManifest,
          timestamp: Date.now(),
        }

        index ??= newIndex(artifactID, info.title)
        index.latestRevision = rev
        index.deleted = false
        index.lastKnownServerUpdatedTime = serverUpdatedTime
        index.revisions.push(record)
        delete index.coverageGap
        await saveIndex(ctx, directory, index)

        event.result = {
          ...event.result,
          metadata: {
            ...(event.result?.metadata ?? {}),
            unboundArtifact: {
              id: artifactID,
              title: info.title,
              entry: info.entry,
              revision: rev,
              fileCount: fileKeys.length,
              snapshotSaved: true,
              captureStatus: "complete",
              codemode: Boolean(event.codemode),
            },
          },
        }

        await emitRevision({
          artifactID,
          revision: rev,
          action,
          title: info.title,
          entry: info.entry,
          fileCount: fileKeys.length,
          snapshotSaved: true,
          captureStatus: "complete",
          codemode: Boolean(event.codemode),
        })
      }).catch(() => setGapReceipt(event, info, "archive_write_failed"))
    }

    async function writeWithRevision(tool, { sessionID, artifactID, requestId, title, entry, visibility, files }, call) {
      if (artifactID !== undefined && !isValidArtifactID(artifactID)) {
        return call.error("invalid_artifact_write", "Invalid artifact ID", {})
      }
      const key = "write-receipt:" + sha256Hex(JSON.stringify([directory, ctx.location.workspaceID, sessionID, requestId]))
      return withArtifactLock(key, async () => {
        const previous = await ctx.storage.get(key)
        if (previous) {
          if (previous.tool !== tool || previous.artifactID !== (artifactID ?? null)) {
            return call.error("invalid_artifact_write", "This request ID already belongs to another artifact write", {})
          }
          if (previous.receipt) return previous.receipt
          if (previous.failure) return call.error("native_artifact_write_failed", previous.failure, {})
          // A reload can interrupt a call after native storage changed but before it returned.
          return call.error("artifact_write_outcome_unknown", "The write was interrupted. Check the artifact before trying again.", {})
        }

        const session = await ctx.session.get({ sessionID }).catch(() => null)
        if (!session || session.location.directory !== directory ||
            session.location.workspaceID !== ctx.location.workspaceID) {
          return call.error("invalid_artifact_write", "The session does not belong to this location", {})
        }
        if (tool === UPDATE_TOOL && files === undefined) {
          return call.error("unsupported_artifact_write", "Stock OpenCode requires files for an artifact update", {})
        }
        let decoded
        try {
          if (files !== undefined) decoded = decodeRpcFiles(files)
        } catch (error) {
          return call.error("invalid_artifact_write", error.message, {})
        }
        const binary = decoded && Object.values(decoded).some(Buffer.isBuffer)
        const native = (await ctx.tool.list()).find((item) => item.id === tool)
        if (!native) return call.error("unsupported_artifact_write", "The stock artifact tool is unavailable", {})

        const run = async () => {
          const event = {
            tool, sessionID, agent: session.agent ?? "build",
            messageID: "msg_" + randomUUID(), id: "call_" + randomUUID(), codemode: false,
            input: {
              ...(artifactID === undefined ? {} : { id: artifactID }),
              ...(title === undefined ? {} : { title }),
              ...(entry === undefined ? {} : { entry }),
              ...(visibility === undefined ? {} : { visibility }),
              ...(decoded === undefined ? {} : { files: decoded }),
            },
          }
          const pending = { tool, artifactID: artifactID ?? null }
          let staged
          try {
            const index = artifactID && await loadIndex(ctx, artifactID)
            if (index && !ownsIndex(directory, index)) {
              return call.error("invalid_artifact_write", "The artifact is recorded in another location", {})
            }
            const before = await prepareMutation(event)
            if (binary) {
              const unsafeFolderPath = Object.keys(event.input.files).some((rel) =>
                rel.split("/").some((part) => part.startsWith(".") || part === "node_modules"))
              if (ctx.location.workspaceID || unsafeFolderPath) {
                return call.error("unsupported_artifact_write", "Binary files need a local native publish folder without hidden or node_modules paths", {})
              }
              // Native folder publishing replaces everything. Only use it when no file the inline update would
              // carry forward can be lost; do not emulate binary carry-forward from an unverified source.
              if (tool === UPDATE_TOOL && (!before?.beforeContent || Object.keys(before.beforeContent.omitted)
                .some((rel) => !Object.hasOwn(event.input.files, rel)))) {
                return call.error("unsupported_artifact_write", "Include all omitted files when updating an artifact with binary files", {})
              }
              staged = await stageRpcFiles(directory, event.input.files)
              delete event.input.files
              event.input.directory = staged
            }

            call.signal.throwIfAborted()
            await ctx.storage.set(key, pending)
            try {
              event.result = await executeNativeTool(native, event.input, event, call.signal)
            } catch (error) {
              if (call.signal.aborted) throw error
              const failure = error instanceof Error ? error.message : "The native artifact tool rejected the write"
              await ctx.storage.set(key, { ...pending, failure })
              return call.error("native_artifact_write_failed", failure, {})
            }
            const info = event.result.output
            const nativeReceipt = {
              artifactID: info.id,
              ...(tool === DELETE_TOOL ? { deleted: info.deleted } : { entry: info.entry, url: info.url }),
              snapshotSaved: false,
            }
            if (tool === DELETE_TOOL && info.deleted === false) {
              await ctx.storage.set(key, { ...pending, receipt: nativeReceipt })
              return nativeReceipt
            }
            await ctx.storage.set(key, { ...pending, receipt: { ...nativeReceipt, coverageGap: "capture_interrupted" } })
            event.status = "completed"
            await captureResult(event, before, Boolean(artifactID))
            const capture = event.result.metadata?.unboundArtifact
            let revision = capture?.revision ?? capture?.latestRevision
            let coverageGap = capture?.gap
            if (tool === DELETE_TOOL && revision > 0 &&
                !await verifiedRevision(directory, index, index.revisions.at(-1))) {
              revision = undefined
              coverageGap = "previous_revision_incomplete"
            } else if (!coverageGap && (!capture || (tool === DELETE_TOOL && !revision))) {
              coverageGap = "archive_capture_unavailable"
            }
            const receipt = {
              ...nativeReceipt,
              snapshotSaved: capture?.snapshotSaved === true,
              ...(revision > 0 ? { revision } : {}),
              ...(coverageGap ? { coverageGap } : {}),
            }
            await ctx.storage.set(key, { ...pending, receipt })
            return receipt
          } finally {
            pendingMutations.delete(callKey(event))
            if (staged) await fs.rm(staged, { recursive: true, force: true }).catch(() => undefined)
          }
        }
        return artifactID ? withArtifactLock(artifactID, run) : run()
      })
    }

    await ctx.tool.hook("execute.after", async (event) => {
      // The stylesheet and paintings are ours and long, so a model that reads an artifact gets its own files back.
      if (event.tool === READ_TOOL && event.status === "completed") event.result = withoutLook(event.result)
      if (![CREATE_TOOL, UPDATE_TOOL, DELETE_TOOL].includes(event.tool)) return
      const key = callKey(event)
      const stashed = pendingMutations.get(key)
      try {
        await captureResult(event, stashed)
      } finally {
        pendingMutations.delete(key)
      }
    })
    return reviews.watchQuestions()
  },
}
