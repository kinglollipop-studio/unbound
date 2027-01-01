const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
const authorReceipt = /^[0-9a-f]{64}$/
const commentID = /^[1-9][0-9]{0,14}$/
const common = ["operation", "operationID", "receipt", "release"]

// A precise point is optional on older anchors, but cannot be partially present.
export function preciseGuestAnchor(input) {
  const keys = ["path", "dx", "dy", "signature"]
  const count = keys.filter(key => Object.hasOwn(input, key)).length
  if (!count) return {}
  if (count !== keys.length) return null
  const { path, dx, dy, signature } = input
  if (typeof path !== "string" || path.length > 1024 || !/^(?:\d+(?:\/\d+)*)?:[a-z][a-z0-9-]*$/.test(path) ||
      ![dx, dy].every(n => Number.isFinite(n) && n >= 0 && n <= 1) ||
      typeof signature !== "string" || !/^[0-9a-f]{16}$/.test(signature)) return null
  return { path, dx, dy, signature }
}

export function parseGuestCommentWrite(input, { anchorOf, named = false }) {
  if (!input || typeof input !== "object" || Array.isArray(input)) return null
  const { operation, operationID, receipt, release, scope } = input
  if (typeof operationID !== "string" || !uuid.test(operationID) ||
      typeof release !== "string" || !uuid.test(release) || typeof receipt !== "string" ||
      !authorReceipt.test(receipt) || named && (typeof scope !== "string" || !uuid.test(scope))) return null
  const fields = named ? [...common, "scope"] : common
  const result = { operation, operationID, receipt, release, ...(named && { scope }) }
  if (operation === "create" || operation === "edit") {
    const text = typeof input.text === "string" ? input.text.trim() : ""
    if (!text || text.length > 2_000 || !text.isWellFormed()) return null
    result.text = text
  }
  if (operation === "create") {
    const anchor = anchorOf(input.anchor)
    if (anchor === null || Object.keys(input).some(key => ![...fields, "text", "anchor"].includes(key))) return null
    return { ...result, ...(anchor && { anchor }) }
  }
  if (operation !== "edit" && operation !== "delete") return null
  const { expectedRevision } = input
  if (typeof input.commentID !== "string" || !commentID.test(input.commentID) ||
      !Number.isSafeInteger(expectedRevision) || expectedRevision < 1 || expectedRevision >= Number.MAX_SAFE_INTEGER) return null
  const mutation = [...fields, "commentID", "expectedRevision", ...(operation === "edit" ? ["text"] : [])]
  return Object.keys(input).some(key => !mutation.includes(key)) ? null :
    { ...result, commentID: input.commentID, expectedRevision }
}

const hex = bytes => Array.from(new Uint8Array(bytes), byte => byte.toString(16).padStart(2, "0")).join("")
const hash = async bytes => hex(await crypto.subtle.digest("SHA-256", bytes))

// Fixed-size comparison for 64-character lowercase hex digests.
export function sameDigest(left, right) {
  if (typeof left !== "string" || typeof right !== "string" || left.length !== 64 || right.length !== 64) return false
  let difference = 0
  for (let index = 0; index < 64; index++) difference |= left.charCodeAt(index) ^ right.charCodeAt(index)
  return difference === 0
}

// This runs before the transaction. Persist only the digest and the
// canonical, receipt-free operation fingerprint, never the wire object.
export async function guestCommentProof(parsed) {
  const { receipt, operation, operationID, release, commentID, expectedRevision, text, anchor } = parsed
  const secret = Uint8Array.from(receipt.match(/../g), value => Number.parseInt(value, 16))
  const operationBytes = new TextEncoder().encode(JSON.stringify(
    [operation, operationID, release, commentID, expectedRevision, text, anchor],
  ))
  const [receiptHash, fingerprint] = await Promise.all([hash(secret), hash(operationBytes)])
  return { receiptHash, fingerprint }
}
