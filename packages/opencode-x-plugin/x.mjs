// X's API with an app's own key, which can read what is public and can't act as anyone.

const day = 24 * 3_600_000
/** Recent search reaches seven days back. */
export const reach = 7 * day - 3_600_000
/** X can list a post a little after it was written. */
const late = 10 * 60_000
const epoch = 1288834974657n

/** X's IDs hold the time, so an ID can stand for a moment. */
export const idAt = (time) => String((BigInt(time) - epoch) << 22n)
export const timeOf = (id) => Number((BigInt(id) >> 22n) + epoch)
/** Where to continue after nothing new was found, so that a quiet search never falls out of reach. */
export const caughtUp = (now, since = "0") => String([BigInt(idAt(now - late)), BigInt(since)].reduce((left, right) => left > right ? left : right))

/** `kind` is "key", "query", or "later" for what passes by itself. */
export class XError extends Error {
  constructor(message, kind) { super(message); this.kind = kind }
}

export const keyPlace = "Only the user can enter the key, in Unbound under Settings, Connections, Add a connection or skill, X. Never ask for it in a message."
/** The request never left, so X can't have charged for it. */
const unsent = /ENOTFOUND|EAI_AGAIN|ECONNREFUSED|ConnectionRefused|FailedToOpenSocket|CONNECT_TIMEOUT/
const refused = `X didn't accept the key. ${keyPlace}`

async function ask(url, init, signal) {
  const response = await fetch(url, { ...init, redirect: "error", signal: AbortSignal.any([AbortSignal.timeout(20_000), ...signal ? [signal] : []]) })
    .catch((error) => { signal?.throwIfAborted(); throw Object.assign(new XError(`X can't be reached right now (${error.name}).`, "later"), { unanswered: !unsent.test(error.code ?? error.cause?.code) }) })
  const body = await response.json().catch(() => undefined)
  if (response.ok && body) return body
  const reason = [body?.detail, ...(body?.errors ?? []).map((item) => item.message)].filter((item) => typeof item === "string").join(" ").slice(0, 500)
  if (response.status === 401) throw new XError(refused, "key")
  if (response.status === 400) throw new XError(`X didn't understand this: ${reason || "no reason given"}`, "query")
  if (response.ok || response.status === 429 || response.status >= 500) throw Object.assign(new XError("X is busy right now.", "later"), { unanswered: response.ok })
  throw new XError(`X refused this (${response.status}): ${reason || "no reason given"}`, response.status === 402 ? "later" : "key")
}

/** Takes a Bearer token, or an app's key and secret with a colon, space or line break between, which X turns into one. */
export async function bearer(key, address) {
  const pair = key.trim().match(/^([\w-]+)[\s:]+([\w-]+)$/)
  if (!pair) return key.trim()
  const reply = await ask(`${address}/oauth2/token`, {
    method: "POST", body: "grant_type=client_credentials",
    headers: { authorization: `Basic ${Buffer.from(`${pair[1]}:${pair[2]}`).toString("base64")}`, "content-type": "application/x-www-form-urlencoded;charset=UTF-8" },
  })
  if (!reply.access_token) throw new XError(refused, "key")
  return reply.access_token
}

export const get = (path, query, { address, token, signal }) =>
  ask(`${address}/2/${path}?${new URLSearchParams(query)}`, { headers: { authorization: `Bearer ${token}` } }, signal)
