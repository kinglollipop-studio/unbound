import { createHash, randomUUID } from "node:crypto"
import { inLocation } from "./public-owner.mjs"

export const copyMarker = "0-unbound-copy.json"
export const validProof = (value) => typeof value === "string" && /^[0-9a-f-]{36}$/.test(value)
const validDigest = (value) => typeof value === "string" && /^[a-f0-9]{64}$/.test(value)
const hash = (bytes) => createHash("sha256").update(bytes).digest("hex")
const filename = (path) => Buffer.from(path, "utf8").toString("hex")
const prefix = (intent) => `__unbound_release/${intent}/`
export const releaseEntry = (intent, entry) => prefix(intent) + entry
const safePath = (path) => typeof path === "string" && path.length > 0 && !path.includes("\\") &&
  !path.split("/").some((part) => !part || part === "." || part === "..")
const used = new Set()

export function bundleDigest(entry, files) {
  const lines = Object.entries(files).map(([path, bytes]) => `${filename(path)}:${hash(bytes)}\n`).sort()
  return hash(`${hash(entry)}\n${lines.join("")}`)
}

const manifest = (files) => Object.fromEntries(Object.entries(files).map(([name, bytes]) =>
  [name, { bytes: bytes.byteLength, sha256: hash(bytes) }]))

export async function proveNativeRelease(guard, record, scope, url) {
  if (!inLocation(record, guard.publicationID, scope, "cloudflare", "public") ||
      record.data.info.url !== url || record.data.info.entry !== releaseEntry(guard.proof, guard.entry)) return false
  const pathPrefix = prefix(guard.proof)
  const inline = Object.entries(record.data.files ?? {}).filter(([name]) => name.startsWith(pathPrefix))
  const omitted = Object.entries(record.data.omitted ?? {}).filter(([name]) => name.startsWith(pathPrefix))
  const files = Object.fromEntries(inline.map(([name, text]) => [name.slice(pathPrefix.length), Buffer.from(text)]))
  if (!omitted.length) return bundleDigest(guard.entry, files) === guard.bundleDigest
  // Stock public artifacts do not expose omitted bytes through the local view API.
  // The unique native entry is committed beside the provider receipt in the same
  // row, and the provider hashed all bytes before accepting it; verify the extra
  // observable sizes and inline hashes rather than asserting we re-read omitted bytes.
  if (!guard.manifest || inline.length + omitted.length !== Object.keys(guard.manifest).length) return false
  return Object.entries(files).every(([name, bytes]) => guard.manifest[name]?.sha256 === hash(bytes)) &&
    omitted.every(([name, bytes]) => guard.manifest[name.slice(pathPrefix.length)]?.bytes === bytes)
}

export function reviewedPublish({ native, storage, scope, authority, namespace, channel, revision, publishedReceipt }) {
  const key = (intent) => `${namespace}intent:${intent}`
  const source = async (input) => {
    const record = await native(input.artifactID, scope)
    if (!inLocation(record, input.artifactID, scope, "local", "local") ||
        record.data.info.time.updated !== input.sourceUpdatedAt) throw new Error("Review the current artifact before sharing")
    const files = await native.files(record)
    if (bundleDigest(record.data.info.entry, files) !== input.sourceDigest) throw new Error("The source bytes no longer match the review")
    const current = await native(input.artifactID, scope)
    if (current?.data.info.time.updated !== input.sourceUpdatedAt || current.data.info.entry !== record.data.info.entry ||
        current.data.info.sessionID !== record.data.info.sessionID || current.location.directory !== scope)
      throw new Error("The artifact changed during verification")
    if (input.version !== undefined) {
      const verified = await revision(input.artifactID, input.version)
      if (!verified?.found || verified.revision !== input.version || verified.artifactID !== input.artifactID ||
          verified.meta?.serverUpdatedTime !== input.sourceUpdatedAt || verified.meta?.entry !== record.data.info.entry ||
          Object.keys(verified.fileManifest ?? {}).length !== Object.keys(files).length ||
          !Object.entries(files).every(([name, bytes]) => verified.fileManifest[name]?.sha256 === hash(bytes)))
        throw new Error("The numbered version is not the verified current artifact revision")
    }
    return record
  }
  return {
    async prepare(input) {
      if (!safePath(input.entry) || !validDigest(input.sourceDigest) || !validDigest(input.bundleDigest) ||
          !Number.isSafeInteger(input.sourceUpdatedAt) || input.sourceUpdatedAt < 0 ||
          (input.version !== undefined && (!Number.isSafeInteger(input.version) || input.version < 1))) throw new Error("Invalid publish review")
      const record = await source(input)
      let expectedActiveRelease
      if (input.publicationID) {
        const publication = await native(input.publicationID, scope)
        const associated = await authority("record", { artifactID: input.artifactID, publicationID: input.publicationID })
        if (!inLocation(publication, input.publicationID, scope, "cloudflare", "public") ||
            associated?.artifactID !== input.artifactID || associated?.state !== "active")
          throw new Error("Publication does not belong to this artifact")
        const receipt = await publishedReceipt(associated.release)
        const active = receipt?.guard
        if (!active || active.artifactID !== input.artifactID ||
            input.expectedPublicationEntry !== releaseEntry(active.proof, active.entry) ||
            publication.data.info.entry !== input.expectedPublicationEntry)
          throw new Error("The published release changed. Review it before updating the link")
        expectedActiveRelease = associated.release
      } else if (input.expectedPublicationEntry !== undefined) throw new Error("A prior entry requires a guarded publication ID")
      const sourceSessionID = record.data.info.sessionID ?? null
      const mainChat = await channel(sourceSessionID)
      const intents = (await storage.scan({ prefix: key(""), limit: 64 })).entries
      const expired = intents.filter(({ value }) => value.expires < Date.now())
      for (const { key } of expired) await storage.remove(key)
      if (intents.length >= 64 && !expired.length) throw new Error("Too many pending publish reviews")
      const intent = randomUUID()
      await storage.set(key(intent), { ...input, scope, sourceSessionID, owner: mainChat?.sessionID ?? null,
        expires: Date.now() + 300_000,
        ...(expectedActiveRelease ? { expectedActiveRelease } : {}) })
      return { intent }
    },
    async use(input, prior) {
      let mark
      try { mark = JSON.parse(new TextDecoder().decode(input.assets[copyMarker].bytes)) } catch {}
      const intent = mark?.intent
      if (!validProof(intent) || input.visibility !== "public" || used.has(intent))
        throw new Error("A guarded link requires a one-use owner publish intent")
      used.add(intent)
      try {
        const review = await storage.get(key(intent))
        if (!review || review.expires < Date.now() || review.scope !== scope || review.artifactID !== mark.of ||
            review.version !== (mark.version ?? undefined) || review.publicationID !== (prior ? input.id : undefined) ||
            (prior && prior.artifactID !== review.artifactID) || input.entry !== releaseEntry(intent, review.entry))
          throw new Error("The publication does not match the reviewed artifact and version")
        if (prior && (review.expectedPublicationEntry !== releaseEntry(prior.proof, prior.entry) ||
            review.expectedActiveRelease !== prior.release))
          throw new Error("The published release changed. Review it before updating the link")
        const assets = Object.fromEntries(Object.entries(input.assets).filter(([path]) => path.startsWith(prefix(intent)))
          .map(([path, value]) => [path.slice(prefix(intent).length), value]))
        if (Object.keys(input.assets).some((name) => name !== copyMarker && !name.startsWith(prefix(intent)) && input.assets[name].bytes.byteLength) ||
            Object.keys(assets).some((path) => !safePath(path) || [copyMarker, "_headers", "_redirects", "artifact.json"].includes(path)) ||
            !Object.hasOwn(assets, review.entry)) throw new Error("Invalid reviewed public bundle")
        const files = Object.fromEntries(Object.entries(assets).map(([path, value]) => [path, value.bytes]))
        if (bundleDigest(review.entry, files) !== review.bundleDigest) throw new Error("Public bytes changed after review")
        const current = await source(review)
        const mainChat = await channel(current.data.info.sessionID)
        if ((review.sourceSessionID !== undefined && (current.data.info.sessionID ?? null) !== review.sourceSessionID) ||
            (mainChat?.sessionID ?? null) !== review.owner)
          throw new Error("The owning session changed during review")
        await storage.remove(key(intent))
        return { ...review, intent, assets, manifest: manifest(files) }
      } finally { used.delete(intent) }
    },
  }
}
