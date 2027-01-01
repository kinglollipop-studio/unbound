import { isUUID } from "./http-boundary.mjs"
import { canonicalEmail, RejectedWrite } from "./seat-ledger.mjs"

const selector = (email) => ({ email: { email } })
const policyFields = [
  "name", "decision", "include", "exclude", "require", "session_duration",
  "approval_groups", "approval_required", "connection_rules", "isolation_required", "mfa_config",
  "purpose_justification_prompt", "purpose_justification_required", "policy_resolution_account_id",
]
const readFields = ["id", "uid", "account_id", "app_count", "reusable", "created_at", "updated_at", "precedence"]
const same = (a, b) => a.length === b.length && JSON.stringify([...a].sort()) === JSON.stringify([...b].sort())
const orderKeys = (value) => Array.isArray(value) ? value.map(orderKeys) : value && typeof value === "object"
  ? Object.fromEntries(Object.keys(value).sort().map((key) => [key, orderKeys(value[key])])) : value ?? null
const constraints = (policy) => JSON.stringify(policyFields.filter((field) => field !== "include")
  .map((field) => orderKeys(policy[field])))

async function boundedJSON(response, limit) {
  const reader = response.body?.getReader()
  if (!reader) throw new Error("No provider response")
  const bytes = new Uint8Array(limit)
  let size = 0
  try {
    for (;;) {
      const { value, done } = await reader.read()
      if (done) return JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes.subarray(0, size)))
      if (value.byteLength > limit - size) {
        void reader.cancel().catch(() => {})
        throw new Error("Oversized provider response")
      }
      bytes.set(value, size)
      size += value.byteLength
    }
  } finally { reader.releaseLock() }
}

function selectors(list) {
  if (!Array.isArray(list) || list.length > 41) throw new Error("Unexpected Access selector count")
  const emailList = list.map((rule) => {
    const email = canonicalEmail(rule?.email?.email)
    if (!email || Object.keys(rule).length !== 1 || Object.keys(rule.email).length !== 1)
      throw new Error("Expected exact email selectors")
    return email
  })
  if (new Set(emailList).size !== emailList.length) throw new Error("Duplicated Access selector")
  return emailList
}

function completedPage(result, meta, page, perPage, total = meta?.total_count) {
  return Array.isArray(result) && meta?.page === page && meta?.per_page === perPage &&
    meta.count === result.length && meta.total_count === total && Number.isSafeInteger(total) && total >= 0 &&
    result.length === Math.min(perPage, Math.max(0, total - (page - 1) * perPage))
}

export class CloudflareNamedAccess {
  #target
  #root
  #tokens
  #review
  #fetch

  constructor({ accountId, appId, policyId, policyName, otpId, audience, domain, workerId, bootstrapEmail,
    appToken, policyToken, usersToken, seatToken,
    review, fetch: transport = (url, init) => globalThis.fetch(url, init) }) {
    if (typeof accountId !== "string" || !/^[a-f0-9]{32}$/.test(accountId) || !isUUID(appId) || !isUUID(policyId) || !isUUID(otpId) ||
        typeof domain !== "string" || !/^(?:[a-z0-9-]+\.)+[a-z]{2,}$/.test(domain) ||
        typeof workerId !== "string" || !/^[a-f0-9]{32}$/.test(workerId) ||
        !bootstrapEmail || canonicalEmail(bootstrapEmail) !== bootstrapEmail ||
        typeof audience !== "string" || !/^[a-f0-9]{64}$/.test(audience) ||
        typeof policyName !== "string" || !policyName)
      throw new TypeError("Dedicated Access application and policy must be configured")
    this.#target = { accountId, appId, policyId, policyName, otpId, audience, domain, workerId, bootstrapEmail }
    this.#root = `https://api.cloudflare.com/client/v4/accounts/${accountId}/access`
    this.#tokens = { appToken, policyToken, usersToken, seatToken }
    this.#review = review
    this.#fetch = transport
  }

  async #request(method, path, token, body) {
    if (typeof token !== "string" || !token) throw new Error("Required Cloudflare capability unavailable")
    const response = await this.#fetch(`${this.#root}${path}`, {
      method, redirect: "error", signal: AbortSignal.timeout(5000), headers: {
        Authorization: `Bearer ${token}`, Accept: "application/json",
        ...(body !== undefined && { "Content-Type": "application/json" }),
      },
      ...(body !== undefined && { body: JSON.stringify(body) }),
    })
    const envelope = await boundedJSON(response, 512 * 1024)
    if (method !== "GET" && [401, 403].includes(response.status) && envelope?.success === false &&
        Array.isArray(envelope.errors) && envelope.errors.length) throw new RejectedWrite("Cloudflare rejected the mutation")
    if (!response.ok || envelope?.success !== true || !Array.isArray(envelope.errors) || envelope.errors.length ||
        !Object.hasOwn(envelope, "result")) throw new Error("Cloudflare state unconfirmed")
    return envelope
  }

  get #policyPath() { return `/policies/${this.#target.policyId}` }

  #policyMembers(policy) {
    const { accountId, policyId, policyName, bootstrapEmail } = this.#target
    if (policy?.id !== policyId || policy.name !== policyName || policy.decision !== "allow" ||
        (Object.hasOwn(policy, "account_id") && policy.account_id !== accountId) ||
        (Object.hasOwn(policy, "uid") && policy.uid !== policyId) ||
        (policy.policy_resolution_account_id != null && policy.policy_resolution_account_id !== accountId) ||
        !Array.isArray(policy.require) || !same(selectors(policy.exclude), [])) throw new Error("Unexpected named policy")
    const include = selectors(policy.include)
    if (!include.includes(bootstrapEmail)) throw new Error("Named policy is missing its bootstrap owner")
    return include.filter((address) => address !== bootstrapEmail)
  }

  async #inspectPolicy() {
    const { accountId, appId, otpId, audience, domain, workerId } = this.#target
    const { appToken, policyToken } = this.#tokens
    const appPath = `/apps/${appId}`
    const [{ result: app }, { result: policy }, { result: attached, result_info: meta }] = await Promise.all([
      this.#request("GET", appPath, appToken),
      this.#request("GET", this.#policyPath, policyToken),
      this.#request("GET", `${appPath}/policies?page=1&per_page=100`, policyToken),
    ])
    if (app?.id !== appId || app.aud !== audience || app.type !== "self_hosted" ||
        !Array.isArray(app.allowed_idps) || !same(app.allowed_idps, [otpId]) ||
        app.app_launcher_visible !== false || app.http_only_cookie_attribute !== true ||
        (app.domain && app.domain !== domain) ||
        !Array.isArray(app.destinations) || app.destinations.length !== 1 ||
        app.destinations[0]?.type !== "worker" || app.destinations[0]?.worker_id !== workerId ||
        (app.destinations[0]?.overrides != null && (!Array.isArray(app.destinations[0].overrides) || app.destinations[0].overrides.length)) ||
        (app.self_hosted_domains != null && (!Array.isArray(app.self_hosted_domains) ||
          app.self_hosted_domains.some((alias) => alias !== domain)))) throw new Error("Access does not protect the exact whole host")
    const members = this.#policyMembers(policy)
    // The account-scoped endpoint can omit account_id and return its legacy
    // uid alias. Accept only the exact pinned policy ID in that response.
    if ((policy.account_id !== accountId && policy.uid !== this.#target.policyId) ||
        policy.reusable !== true || policy.app_count !== 1 ||
        Object.keys(policy).some((key) => !policyFields.includes(key) && !readFields.includes(key)) ||
        !completedPage(attached, meta, 1, 100, 1) || !same(this.#policyMembers(attached[0]), members) ||
        constraints(attached[0]) !== constraints(policy))
      throw new Error("Named policy is not the only dedicated attachment")
    return { members, policy }
  }

  async readPolicy() { return (await this.#inspectPolicy()).members }

  async writePolicy(next, expected) {
    let policy
    try {
      const observed = await this.#inspectPolicy()
      if (!same(observed.members, expected) || next.length > 40 || new Set(next).size !== next.length ||
          next.some((email) => !email || email === this.#target.bootstrapEmail || canonicalEmail(email) !== email))
        throw new Error("Policy update no longer matches")
      policy = observed.policy
    } catch {
      // No PUT has been attempted, so only this preflight failure is definitively safe to clear.
      throw new RejectedWrite("Dedicated policy write did not pass its preflight")
    }
    const body = Object.fromEntries(policyFields.filter((key) => Object.hasOwn(policy, key)).map((key) => [key, policy[key]]))
    body.include = [selector(this.#target.bootstrapEmail), ...[...next].sort().map(selector)]
    await this.#request("PUT", this.#policyPath, this.#tokens.policyToken, body)
  }

  async #observeSeat(email) {
    let total, exact
    for (let page = 1; page <= 3; page++) {
      const query = new URLSearchParams({ email, page: String(page), per_page: "100" })
      const { result, result_info: meta } = await this.#request("GET", `/users?${query}`, this.#tokens.usersToken)
      if (!completedPage(result, meta, page, 100, total)) throw new Error("Incomplete users read")
      total = meta.total_count
      for (const user of result) {
        const address = canonicalEmail(user?.email)
        if (!address) throw new Error("Unexpected user record")
        if (address !== email) continue
        if (exact) return { state: "unsafe" }
        exact = user
      }
      if (page * 100 < total) continue
      if (!exact) return { state: "absent", seatUid: null }
      if (exact.gateway_seat !== false || typeof exact.access_seat !== "boolean" ||
          (exact.seat_uid != null && !isUUID(exact.seat_uid)) || (exact.access_seat && !exact.seat_uid))
        return { state: "unsafe" }
      return { state: exact.access_seat ? "active" : "inactive", seatUid: exact.seat_uid ?? null }
    }
    throw new Error("Users read exceeded its page budget")
  }

  #fresh(proof, target) {
    const now = Date.now()
    return proof && Object.entries(target).every(([key, value]) => proof[key] === value) &&
      proof.baselineAccessSeat === false && proof.baselineGatewaySeat === false && Number.isSafeInteger(proof.baselineAt) &&
      proof.baselineAt <= target.reservedAt && proof.soleNamedUse === true && proof.noOtherAccessOrGatewayUse === true &&
      proof.noLateAuthentication === true && Number.isSafeInteger(proof.checkedAt) && Number.isSafeInteger(proof.expiresAt) &&
      target.observedAt <= proof.checkedAt && proof.checkedAt <= now && now - proof.checkedAt <= 60_000 && now < proof.expiresAt
  }

  async #absent(email, expected) {
    const members = await this.readPolicy()
    if (!same(members, expected) || members.includes(email)) throw new Error("Policy removal is not confirmed")
  }

  async releaseSeat(email, { expected, reservedAt, dispatchedSeat, beforeWrite }) {
    if (!email || email === this.#target.bootstrapEmail || canonicalEmail(email) !== email ||
        !this.#tokens.usersToken || !this.#review) return false
    await this.#absent(email, expected)
    const first = await this.#observeSeat(email)
    if (first.state === "unsafe" || (dispatchedSeat && first.seatUid !== dispatchedSeat)) return false
    const target = { ...this.#target, email, reservedAt, ...first, observedAt: Date.now() }
    const proof = await this.#review(target)
    if (!this.#fresh(proof, target)) return false
    const current = await this.#observeSeat(email)
    await this.#absent(email, expected)
    if (current.state !== first.state || current.seatUid !== first.seatUid || !this.#fresh(proof, target)) return false
    if (current.state !== "active") return true
    if (dispatchedSeat || !this.#tokens.seatToken) return false

    beforeWrite(current.seatUid)
    const edit = { seat_uid: current.seatUid, access_seat: false, gateway_seat: false }
    const { result } = await this.#request("PATCH", "/seats", this.#tokens.seatToken, [edit])
    if (!Array.isArray(result) || result.length !== 1 ||
        !Object.entries(edit).every(([key, value]) => result[0]?.[key] === value)) return false
    const confirmed = await this.#observeSeat(email)
    await this.#absent(email, expected)
    return confirmed.state === "inactive" && confirmed.seatUid === current.seatUid && this.#fresh(proof, target)
  }
}

// No public proof ingress. Without a separately operated review binding and
// provider users-read rights, policy removal succeeds but account seats stay held.
export function namedAccess(env) {
  return new CloudflareNamedAccess({
    accountId: env.NAMED_ACCESS_ACCOUNT, appId: env.NAMED_ACCESS_APP, policyId: env.NAMED_ACCESS_POLICY,
    otpId: env.NAMED_ACCESS_OTP_ID,
    policyName: env.NAMED_ACCESS_POLICY_NAME, domain: new URL(env.NAMED_VISITOR_ORIGIN).hostname,
    audience: env.NAMED_ACCESS_AUDIENCE, workerId: env.NAMED_VISITOR_WORKER_ID, bootstrapEmail: env.NAMED_BOOTSTRAP_EMAIL,
    appToken: env.NAMED_ACCESS_APP_READ_TOKEN, policyToken: env.NAMED_ACCESS_POLICY_ADMIN_TOKEN,
    usersToken: env.NAMED_ACCESS_USERS_READ_TOKEN, seatToken: env.NAMED_ACCESS_SEATS_WRITE_TOKEN,
    review: env.NAMED_SEAT_REVIEW && (async (target) => {
      const response = await env.NAMED_SEAT_REVIEW.fetch("https://named-seat-review.invalid/verify", {
        method: "POST", redirect: "error", signal: AbortSignal.timeout(5000),
        headers: { "Content-Type": "application/json" }, body: JSON.stringify(target),
      })
      return response.ok ? boundedJSON(response, 8192) : null
    }),
  })
}
