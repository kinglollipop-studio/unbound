export const STABLE_CHUNK_BYTES = 512 * 1024
export const MAX_STABLE_FILE_BYTES = 25 * 1024 * 1024
export const MAX_STABLE_BUNDLE_BYTES = 64 * 1024 * 1024
export const MAX_STABLE_FILES = 1000

const suffix = "unbound-share"
const zoneName = /^(?:[a-z\d](?:[a-z\d-]*[a-z\d])?\.)+[a-z]{2,}$/
const token = /^[0-9a-f]{32}$/
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/

export function stableHosts(domain, generation, release) {
  if (!zoneName.test(domain ?? "") || !uuid.test(generation ?? "") || !uuid.test(release ?? ""))
    throw new Error("Invalid stable public-link hostname")
  return {
    owner: `https://owner-${suffix}.${domain}`,
    shell: `https://page-${generation.replaceAll("-", "")}-${suffix}.${domain}`,
    content: `https://content-${release.replaceAll("-", "")}-${suffix}.${domain}`,
  }
}

export function stableRole(url, domain) {
  if (!zoneName.test(domain ?? "") || url.protocol !== "https:" || url.port || url.username || url.password) return
  const tail = `-${suffix}.${domain}`
  if (!url.hostname.endsWith(tail)) return
  const label = url.hostname.slice(0, -tail.length)
  if (label === "owner") return { role: "owner" }
  const [kind, id] = label.split("-")
  if ((kind !== "page" && kind !== "content") || !token.test(id ?? "") || label !== `${kind}-${id}`) return
  return { role: kind === "page" ? "shell" : "content", id: id.replace(/^(.{8})(.{4})(.{4})(.{4})(.{12})$/, "$1-$2-$3-$4-$5") }
}