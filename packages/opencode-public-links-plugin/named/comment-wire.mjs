import { preciseGuestAnchor } from "../guest-comment-write.mjs"
import { isUUID } from "./http-boundary.mjs"
import { NamedSharingProblem } from "./producer.mjs"
import { canonicalEmail } from "./seat-ledger.mjs"

export const commentID = (id) => typeof id === "string" && /^[A-Za-z0-9_-]{1,128}$/.test(id)
export const commentState = (value) => value === "open" || value === "done"

const invalid = () => new NamedSharingProblem("Unbound couldn’t verify this visitor comment.")

function location(input) {
  if (input === undefined) return
  const { x, y, width, height, label } = input ?? {}
  if (![x, y].every(n => Number.isFinite(n) && n >= 0 && n <= 1) ||
      ![width, height].every(n => Number.isSafeInteger(n) && n > 0 && n <= 100_000) ||
      (label !== undefined && (typeof label !== "string" || label.length > 160 || !label.isWellFormed()))) throw invalid()
  const precise = preciseGuestAnchor(input)
  if (!precise) throw invalid()
  return { x, y, width, height, ...(label !== undefined ? { label } : {}), ...precise }
}

export function publicComment(row, receipt) {
  const { id, generation, email, at, message, release, entry, state } = row ?? {}
  if (!commentID(id) || !isUUID(generation) || !isUUID(release) || !email || canonicalEmail(email) !== email ||
      !Number.isSafeInteger(at) || at < 0 || at > 8.64e15 || typeof entry !== "string" || !entry || entry.length > 1024 ||
      typeof message !== "string" || !message || message.length > 2000 || !message.isWellFormed() || !commentState(state))
    throw invalid()
  const anchor = location(row.anchor)
  return { id, publicationID: generation, author: email, verifiedEmail: email, text: message,
    createdAt: new Date(at).toISOString(), release, entry, state, ...(anchor && { anchor }),
    ...(Number.isSafeInteger(receipt?.sourceVersion) && receipt.sourceVersion > 0 ? { version: receipt.sourceVersion } : {}),
  }
}