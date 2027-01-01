import { ARTIFACT_ID } from "./public-owner.mjs"
import { ownFiles, usedFiles } from "./domain.ts"
import { MAX_STABLE_BUNDLE_BYTES, MAX_STABLE_FILES, MAX_STABLE_FILE_BYTES, STABLE_CHUNK_BYTES, stableHosts } from "./stable-hosts.mjs"

const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
const invalidTransport = () => new Error("Public link transport does not match the configured publisher")
const workerFields = ["script", "route", "contentRoute", "shellResource"]
const fileIdentity = ({ publicationID, generation, release }) => ({ publicationID, generation, release })
export const stableResource = (link) => ({ stableFiles: fileIdentity(link) })
export const hasStableResource = (resource) => resource != null && Object.hasOwn(resource, "stableFiles")

export function verifyStableResource(id, resource, guard) {
  const files = resource?.stableFiles
  if (!files || workerFields.some((field) => Object.hasOwn(resource, field)) ||
      files.publicationID !== id || !ARTIFACT_ID.test(id) ||
      !uuid.test(files.generation) || !uuid.test(files.release) ||
      (guard && (guard.publicationID !== id || files.generation !== guard.generation || files.release !== guard.release)))
    throw invalidTransport()
  return fileIdentity(files)
}

export function verifyTransport(stable, domain, guard) {
  if (guard.stable !== (stable ? true : undefined)) throw invalidTransport()
  if (!stable) return
  const { shell, content } = stableHosts(domain, guard.generation, guard.release)
  if (shell !== guard.shell || content !== guard.content) throw invalidTransport()
}

function limit(entries) {
  if (entries.length > MAX_STABLE_FILES) throw new Error("A stable public link supports at most 1000 files")
  let total = 0
  for (const [, file] of entries) {
    if (file.bytes.byteLength > MAX_STABLE_FILE_BYTES) throw new Error("A stable public-link file cannot exceed 25 MiB")
    total += file.bytes.byteLength
  }
  if (total > MAX_STABLE_BUNDLE_BYTES) throw new Error("A stable public-link bundle cannot exceed 64 MiB")
}

export function stableBundle(manifest, approved, content) {
  if (manifest.server || manifest.bindings.length || manifest.crons.length)
    throw new Error("Guarded public links require a static bundle")
  const reachable = usedFiles(approved.assets, approved.entry)
  limit(Object.entries(reachable))
  const assets = Object.entries(ownFiles({ ...approved, assets: reachable }, new URL(content).hostname).assets)
  limit(assets)
  return assets
}

export async function stageStableFiles(authority, guard, assets, signal) {
  const identity = { artifactID: guard.artifactID, ...fileIdentity(guard) }
  await authority("stageFiles", { ...identity, entry: guard.entry, files: assets.map(([path, file]) => ({
    path, type: file.contentType || "application/octet-stream", size: file.bytes.byteLength,
  })) }, signal)

  // Bound in-flight bytes without making a bundle of small files wait a full
  // network round trip per file. Drain a failed batch before discarding it.
  const pending = []
  async function flush() {
    const results = await Promise.allSettled(pending.splice(0))
    const failed = results.find((result) => result.status === "rejected")
    if (failed) throw failed.reason
  }
  for (const [path, { bytes }] of assets) {
    const binary = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength)
    for (let offset = 0, index = 0; offset < binary.length; offset += STABLE_CHUNK_BYTES, index++) {
      const base64 = binary.subarray(offset, offset + STABLE_CHUNK_BYTES).toString("base64")
      pending.push(authority("stageFileChunk", { ...identity, path, index, base64 }, signal))
      if (pending.length === 8) await flush()
    }
  }
  await flush()
  return { url: guard.shell + "/", receipt: stableResource(guard) }
}
