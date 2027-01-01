import { createHash, randomUUID } from "node:crypto"
import { ARTIFACT_ID, inLocation } from "../public-owner.mjs"
import { bundleDigest } from "../publish-intent.mjs"
import { isUUID } from "./http-boundary.mjs"
import { commentID, commentState, publicComment } from "./comment-wire.mjs"

export class NamedSharingProblem extends Error {}

const maxSource = 12 * 1024 * 1024
const maxPacked = 1_500_000
const verifiedDigest = /^[a-f0-9]{64}$/
const token = /^[A-Za-z0-9_-]{1,128}$/
const emailAddress = /^[^\s@]+@[^\s@]+\.[^\s@]+$/
const hash = (value) => createHash("sha256").update(value).digest("hex")
const safePath = (path) => path.length <= 1024 && !/[\\%?#\x00-\x1f\x7f]/.test(path) &&
  !path.split("/").some((part) => ["", ".", "..", "__proto__", "constructor", "prototype"].includes(part))

// This identifies the project/artifact over the owner connection only. It must
// never become the visitor's link; a new share gets a new visitor address.
const shareKey = (namespace, artifactID) => hash(JSON.stringify([namespace, artifactID]))

function sameFiles(left, right) {
  return Object.keys(left).length === Object.keys(right).length &&
    Object.entries(left).every(([name, value]) => Object.hasOwn(right, name) && right[name] === value)
}

function sameSource(left, right) {
  return left.info.time.updated === right.info.time.updated &&
    left.info.entry === right.info.entry && left.info.sessionID === right.info.sessionID &&
    sameFiles(left.files, right.files) && sameFiles(left.omitted, right.omitted)
}

function validateSource({ info, files, omitted }) {
  const entries = Object.entries(files)
  const external = Object.entries(omitted)
  if (entries.length + external.length > 256 || typeof info.entry !== "string" || !safePath(info.entry) ||
      !/\.(?:html|htm)$/i.test(info.entry) || (!Object.hasOwn(files, info.entry) && !Object.hasOwn(omitted, info.entry)))
    throw new NamedSharingProblem("This page cannot be shared with specific people")
  let total = 0
  for (const [name, text] of entries) {
    if (!safePath(name) || typeof text !== "string" || Object.hasOwn(omitted, name))
      throw new NamedSharingProblem("The page contains a file that cannot be shared")
    total += Buffer.byteLength(text)
  }
  for (const [name, size] of external) {
    if (!safePath(name) || !Number.isSafeInteger(size) || size < 0)
      throw new NamedSharingProblem("The page contains a file that cannot be shared")
    total += size
  }
  if (total > maxSource) throw new NamedSharingProblem("This page is too large to share with specific people")
}

function management(input) {
  const { operation, expectedVersion, email, scope, role, allowComments, retainRecipients } = input
  if (typeof expectedVersion !== "string" || !token.test(expectedVersion))
    throw new NamedSharingProblem("The sharing confirmation is no longer current")
  const result = { operation, expectedVersion }
  if (retainRecipients !== undefined && (operation !== "stop" || typeof retainRecipients !== "boolean"))
    throw new NamedSharingProblem("Invalid named sharing change")
  switch (operation) {
    case "stop":
      if (email !== undefined || scope !== undefined || role !== undefined || allowComments !== undefined) break
      return retainRecipients ? { ...result, retainRecipients } : result
    case "comments":
      if (typeof allowComments !== "boolean" || email !== undefined || scope !== undefined || role !== undefined) break
      return { ...result, allowComments }
    case "invite":
    case "role":
    case "remove":
      if (typeof email !== "string" || email.length > 254 || !emailAddress.test(email.trim()) || allowComments !== undefined) break
      if (operation === "invite" && (scope !== undefined || (role !== undefined && role !== "view"))) break
      if (operation !== "invite" && (typeof scope !== "string" || !token.test(scope)))
        throw new NamedSharingProblem("The recipient confirmation is no longer current")
      if ((operation === "role" && !["view", "comment"].includes(role)) || (operation === "remove" && role !== undefined)) break
      return { ...result, email: email.trim().toLowerCase(), ...(scope === undefined ? {} : { scope }),
        ...(role === undefined ? {} : { role }) }
  }
  throw new NamedSharingProblem("Invalid named sharing change")
}

export function namedMethods({ directory, namespace, native, authority, pack, recordRelease = async () => {},
  receiptFor = async () => undefined, confirmRelease, sourceForRelease, commentDestination = async () => undefined,
  alertDestination = async () => undefined }) {
  const source = async (id) => {
    if (typeof id !== "string" || !ARTIFACT_ID.test(id)) throw new NamedSharingProblem("Invalid artifact identity")
    const answer = await native(id, directory)
    if (!inLocation(answer, id, directory, "local", "local")) throw new NamedSharingProblem("Artifact location is not verified")
    return answer
  }
  const checkedComment = (row, input) => {
    if (row?.id !== input.commentID || row.generation !== input.publicationID || row.release !== input.release)
      throw new NamedSharingProblem("Unbound couldn’t verify this visitor comment.")
    return row
  }
  const commentTarget = (input) => {
    if (!commentID(input.commentID) || !isUUID(input.publicationID) || !isUUID(input.release))
      throw new NamedSharingProblem("Unbound couldn’t verify this visitor comment.")
    return input
  }
  const feedback = async (row, artifactID, key) => {
    const receipt = await receiptFor({ artifactID, shareKey: key, release: row.release, entry: row.entry })
    return publicComment(row, receipt?.generation === row.generation ? receipt : undefined)
  }
  const reviewed = async ({ artifactID, sourceUpdatedAt, sourceDigest, expectedVersion, sourceVersion }) => {
    if (!Number.isSafeInteger(sourceUpdatedAt) || typeof sourceDigest !== "string" || !verifiedDigest.test(sourceDigest) ||
        (sourceVersion !== undefined && (!Number.isSafeInteger(sourceVersion) || sourceVersion < 1)) ||
        (expectedVersion !== undefined && (typeof expectedVersion !== "string" || !token.test(expectedVersion))))
      throw new NamedSharingProblem("Invalid source review")
    const first = await source(artifactID)
    const { data } = first
    validateSource(data)
    if (data.info.time.updated !== sourceUpdatedAt) throw new NamedSharingProblem("Review the current artifact before sharing")
    const files = await native.files(first)
    if (bundleDigest(data.info.entry, files) !== sourceDigest) throw new NamedSharingProblem("The source bytes no longer match the review")
    if (sourceVersion !== undefined) {
      const receipt = await native.revision(directory, artifactID, sourceVersion)
      if (!receipt?.found || receipt.artifactID !== artifactID || receipt.revision !== sourceVersion ||
          receipt.meta?.serverUpdatedTime !== sourceUpdatedAt || receipt.meta?.entry !== data.info.entry ||
          Object.keys(receipt.fileManifest ?? {}).length !== Object.keys(files).length ||
          !Object.entries(files).every(([name, bytes]) => receipt.fileManifest[name]?.sha256 === hash(bytes)))
        throw new NamedSharingProblem("The numbered version is not the verified current artifact revision")
    }
    let html
    try { html = await pack(data.info.entry, files) }
    catch { throw new NamedSharingProblem("This page uses files or interactions that can’t be shared with specific people yet.") }
    if (typeof html !== "string" || !html || Buffer.byteLength(html) > maxPacked)
      throw new NamedSharingProblem("This page is too large to share with specific people")
    if (!sameSource(data, (await source(artifactID)).data)) throw new NamedSharingProblem("The artifact changed during verification")
    const { entry, sessionID } = data.info
    return { html, entry, sourceSessionID: sessionID }
  }
  return {
    async namedLinkCapabilities() { return { available: true } },
    async namedLinkState({ artifactID }) {
      await source(artifactID)
      const key = shareKey(namespace, artifactID)
      if (!sourceForRelease || !confirmRelease) return authority("state", key)
      const { share, stoppedVersion, entry, publishVersion } = await authority("receipt", key)
      if (!share) return stoppedVersion ? { stoppedVersion } : {}
      const input = { artifactID, shareKey: key, release: share.release, generation: share.id, entry, publishVersion }
      let witness
      try {
        if (await confirmRelease(input)) witness = await sourceForRelease(input)
      } catch { /* Without a verified source receipt the link is still known, but pins cannot be placed. */ }
      return { share: { ...share, ...witness } }
    },
    async prepareNamedLink(input) {
      await reviewed(input)
      return authority("canRestore", shareKey(namespace, input.artifactID))
    },
    async publishNamedLink(input) {
      const { artifactID, sourceUpdatedAt, sourceDigest, expectedVersion, sourceVersion, restoreRecipients } = input
      if (restoreRecipients !== undefined && typeof restoreRecipients !== "boolean")
        throw new NamedSharingProblem("Invalid named sharing change")
      const { html, entry, sourceSessionID } = await reviewed(input)
      const key = shareKey(namespace, artifactID), release = randomUUID()
      await recordRelease({ artifactID, shareKey: key, release, entry, sourceSessionID, sourceVersion, sourceUpdatedAt, sourceDigest })
      const upload = () => authority("publish", key, {
        html, entry, release, expectedVersion, ...(sourceVersion !== undefined ? { sourceVersion } : {}),
        ...(restoreRecipients === true ? { restoreRecipients } : {}),
      })
      if (!confirmRelease) return upload()
      // A lost reply is not proof of failure. Only accept a readback for this
      // release; the durable pre-upload receipt also lets replay verify it if
      // another device replaces it before we can read it back.
      const readBack = async () => {
        const { share, entry: activeEntry, publishVersion } = await authority("receipt", key)
        if (share?.release !== release || activeEntry !== entry || publishVersion !== sourceVersion) return
        if (await confirmRelease({ artifactID, shareKey: key, release, entry, generation: share.id, publishVersion }))
          return { share }
      }
      let result
      try { result = await upload() }
      catch (error) {
        const confirmed = await readBack().catch(() => undefined)
        if (confirmed) return confirmed
        throw error
      }
      await readBack().catch(() => undefined)
      return result
    },
    async manageNamedLink(input) {
      const change = management(input)
      await source(input.artifactID)
      return authority("manage", shareKey(namespace, input.artifactID), change)
    },
    async namedLinkComments({ artifactID, before }) {
      await source(artifactID)
      const key = shareKey(namespace, artifactID)
      const { comments, nextBefore } = await authority("comments", key, { before })
      const results = await Promise.all(comments.map(row => feedback(row, artifactID, key)))
      return { comments: results, ...(nextBefore ? { nextBefore } : {}) }
    },
    async setVisitorCommentState(input) {
      const { artifactID, commentID: id, publicationID, release, expectedState, state } = commentTarget(input)
      if (!commentState(expectedState) || !commentState(state)) throw new NamedSharingProblem("Invalid comment state")
      await source(artifactID)
      const key = shareKey(namespace, artifactID)
      const raw = await authority("commentState", key, { id, publicationID, release, expectedState, state })
      if (raw?.state !== state) throw new NamedSharingProblem("Unbound couldn’t confirm this comment changed.")
      return { comment: await feedback(checkedComment(raw, input), artifactID, key) }
    },
    async readVisitorComment(input) {
      const { artifactID, commentID: id, publicationID, release } = commentTarget(input)
      await source(artifactID)
      const key = shareKey(namespace, artifactID)
      const exact = await authority("readVisitorComment", key, { id, publicationID, release })
      if (exact?.status === "deleted") return { status: "deleted", comment: null }
      return { status: "current", comment: await feedback(checkedComment(exact?.status === "current" && exact.comment, input), artifactID, key) }
    },
    async resolveVisitorCommentDestination(input) {
      const { artifactID, commentID: id } = commentTarget(input)
      await source(artifactID)
      const key = shareKey(namespace, artifactID)
      const raw = checkedComment(await authority("comment", key, { id }), input)
      const { sessionID, sourceSessionID } = await commentDestination({ artifactID, shareKey: key, release: raw.release,
        entry: raw.entry, generation: raw.generation, publishVersion: raw.publishVersion }) ?? {}
      return sessionID && sourceSessionID ? { sessionID, sourceSessionID } : {}
    },
    async resolveVisitorAlert(input) {
      const found = await alertDestination(input)
      if (!found) return {}
      const { artifactID, directory, sourceSessionID, release, generation, commentID: id } = found
      const answer = { pushID: input.pushID, sessionID: input.sessionID, artifactID, directory, sourceSessionID }
      const key = shareKey(namespace, artifactID)
      const target = { id, publicationID: generation, release }
      const exact = await authority("readVisitorComment", key, target).catch(() => undefined)
      if (exact?.status === "deleted") return { ...answer, commentDeleted: true, comment: null, problem: null }
      let comment
      try {
        // Visitor text is never stored here. A main chat still opens when it can't be read again.
        const raw = exact ? exact.status === "current" && exact.comment : await authority("comment", key, { id })
        comment = publicComment(checkedComment(raw, { commentID: id, publicationID: generation, release }))
      } catch {}
      return { ...answer, ...(comment && { comment }) }
    },
  }
}

export async function stopAfterNativeDelete({ namespace, native, authority, directory }, id) {
  if (typeof id !== "string" || !ARTIFACT_ID.test(id)) return false
  // Only the typed native lookup result for this exact ID establishes absence.
  if (await native(id, directory) !== undefined) return false
  const key = shareKey(namespace, id)
  const { share } = await authority("state", key)
  if (!share) return false
  const stopped = await authority("manage", key, { operation: "stop", expectedVersion: share.version })
  if (stopped.share) throw new NamedSharingProblem("Private link closure was not confirmed")
  return true
}
