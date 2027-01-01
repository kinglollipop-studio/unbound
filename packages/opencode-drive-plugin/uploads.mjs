// What can be recovered from one bounded lookup when a file transfer lost its receipt.
import { folderType } from "./files.mjs"
import { quote } from "./folders.mjs"
import { DriveError } from "./google.mjs"
import { heldReason } from "./waiting.mjs"

export const holdUpload = () => new DriveError(heldReason, "held")
const sizeMatches = (file, size) => /^\d+$/.test(file?.fileSize) && Number(file.fileSize) === size

/** Only an acknowledged receipt can be recovered. A negative check can allow a fresh upload. */
export async function checkUpload(google, attempt, signal) {
  let reply
  try {
    if (attempt.fileID || attempt.revisionID) {
      reply = await google("get_file_metadata", { fileId: attempt.fileID ?? attempt.revisionID, excludeContentSnippets: true }, signal)
    } else {
      const query = `title = ${quote(attempt.title)} and parentId = ${quote(attempt.parentID)} and mimeType != ${quote(folderType)} and createdTime >= ${quote(attempt.started)}`
      reply = await google("search_files", { query, pageSize: 10, excludeContentSnippets: true }, signal)
    }
  } catch (error) {
    if (error.kind === "busy") throw error
    throw holdUpload()
  }
  if (attempt.fileID || attempt.revisionID) {
    if (reply?.id !== (attempt.fileID ?? attempt.revisionID) || reply.trashed) throw holdUpload()
    if (attempt.fileID) {
      if (!sizeMatches(reply, attempt.size)) throw holdUpload()
      return reply
    }
    if (attempt.etag && reply.etag === attempt.etag) return undefined
    throw holdUpload()
  }
  if (!Array.isArray(reply?.files) || reply.nextPageToken || reply.incompleteSearch) throw holdUpload()
  if (reply.files.length) throw holdUpload()
}
