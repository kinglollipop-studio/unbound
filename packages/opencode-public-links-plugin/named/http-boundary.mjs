const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/
export const isUUID = (value) => typeof value === "string" && uuid.test(value)
export const isShareKey = (value) => typeof value === "string" && /^[a-zA-Z0-9_-]{16,128}$/.test(value)
export const isHeldSeat = (value) => typeof value?.email === "string" && value.email.length <= 254 &&
  value.email === value.email.toLowerCase() && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value.email) && isUUID(value.token)
export const isSeatRelease = (value) => isHeldSeat(value) && value.confirmed === true && Object.keys(value).length === 3

export function namedOrigin(value) {
  if (typeof value !== "string") return null
  try {
    const url = new URL(value)
    return url.protocol === "https:" && url.origin === value && !url.port &&
      /^(?:[a-z0-9-]+\.)+[a-z]{2,}$/.test(url.hostname) && !/(?:^|\.)(?:workers|pages)\.dev$/.test(url.hostname) ? value : null
  } catch { return null }
}

export function lengthStatus(request, limit) {
  const declared = request.headers.get("Content-Length")
  if (declared === null) return 0
  if (!/^[0-9]+$/.test(declared)) return 400
  return Number(declared) > limit ? 413 : 0
}

export async function jsonBody(request, limit = 4096) {
  if (!/^application\/json(?:;\s*charset=utf-8)?$/i.test(request.headers.get("Content-Type") ?? "")) return { status: 415 }
  const status = lengthStatus(request, limit)
  if (status) return { status }
  if (!request.body) return { status: 400 }
  const reader = request.body.getReader()
  const bytes = new Uint8Array(limit)
  let length = 0
  try {
    for (;;) {
      const { value, done } = await reader.read()
      if (done) return { data: JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes.subarray(0, length))) }
      if (value.byteLength > limit - length) {
        void reader.cancel().catch(() => {})
        return { status: 413 }
      }
      bytes.set(value, length)
      length += value.byteLength
    }
  } catch { return { status: 400 } }
  finally { reader.releaseLock() }
}
