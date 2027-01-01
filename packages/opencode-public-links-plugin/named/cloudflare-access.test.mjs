import assert from "node:assert/strict"
import { test } from "node:test"
import { CloudflareNamedAccess } from "./cloudflare-access.mjs"

const accountId = "0".repeat(32), audience = "a".repeat(64), domain = "visit.example.org"
const appId = "11111111-1111-1111-1111-111111111111", policyId = "22222222-2222-2222-2222-222222222222"
const uid = "33333333-3333-3333-3333-333333333333", name = "Dedicated named policy"
const otpId = "67438ef9-3c73-4338-87f9-667e3810563a"
const email = "invited@example.org", unknown = "unknown@example.org", bootstrapEmail = "owner@example.org"
const workerId = "44444444444444444444444444444444"
const selector = (email) => ({ email: { email } })
const reservedAt = Date.now() - 50_000

function fixture() {
  const policy = { id: policyId, account_id: accountId, reusable: true, app_count: 1,
    name, decision: "allow", include: [selector(bootstrapEmail)], exclude: [], require: [],
    session_duration: "10m" }
  const app = { id: appId, aud: audience, domain, type: "self_hosted", allowed_idps: [otpId],
    app_launcher_visible: false, http_only_cookie_attribute: true,
    destinations: [{ type: "worker", worker_id: workerId }] }
  const state = { policy, app, users: [{ email, seat_uid: uid, access_seat: true, gateway_seat: false }],
    writes: [], reviewed: true, losePatch: false }
  const fetch = async (url, req) => {
    const path = new URL(url).pathname.split("/access")[1]
    const response = (result, meta) => Response.json({ success: true, errors: [], result, result_info: meta })
    const page = (result, per_page) => response(result, { page: 1, per_page, count: result.length, total_count: result.length })
    if (req.method === "PUT") {
      assert.equal(path, `/policies/${policyId}`)
      assert.equal(req.headers.Authorization, "Bearer policy-fixture")
      const changes = JSON.parse(req.body)
      state.writes.push(changes)
      Object.assign(policy, changes)
      return response(policy)
    }
    if (req.method === "PATCH") {
      assert.equal(path, "/seats")
      assert.equal(req.headers.Authorization, "Bearer seat-fixture")
      const changes = JSON.parse(req.body)
      state.writes.push(changes)
      Object.assign(state.users[0], changes[0])
      if (state.losePatch) throw new Error("lost ACK")
      return response(changes)
    }
    if (path === `/policies/${policyId}`) return response(policy)
    if (path === `/apps/${appId}`) {
      assert.equal(req.headers.Authorization, "Bearer app-fixture")
      return response(app)
    }
    if (path === `/apps/${appId}/policies`) {
      const applied = state.attachedRequire ? { ...policy, require: state.attachedRequire } : policy
      return page(state.additionalPolicy ? [applied, { id: uid, decision: "bypass" }] : [applied], 100)
    }
    if (path === "/users") {
      assert.equal(req.headers.Authorization, "Bearer users-fixture")
      return page(state.users, 100)
    }
    throw new Error("unexpected fake provider call")
  }
  const review = async (target) => state.reviewed && ({ ...target,
    baselineAt: reservedAt - 1, baselineAccessSeat: false, baselineGatewaySeat: false,
    checkedAt: Date.now(), expiresAt: Date.now() + 10_000,
    soleNamedUse: true, noOtherAccessOrGatewayUse: true, noLateAuthentication: !state.ambiguous,
  })
  const adapter = new CloudflareNamedAccess({ accountId, appId, policyId, otpId, audience, domain, workerId, bootstrapEmail, policyName: name, fetch,
    appToken: "app-fixture", policyToken: "policy-fixture", usersToken: "users-fixture", seatToken: "seat-fixture", review })
  return { state, adapter }
}

test("Access policy must cover the entire exact host and admit only the expected attached policy and complete email set", async () => {
  const { state, adapter } = fixture()
  assert.deepEqual(await adapter.readPolicy(), [])
  state.app.destinations[0] = { type: "public", uri: domain }
  await assert.rejects(adapter.readPolicy())
  state.app.destinations[0] = { type: "worker", worker_id: workerId }
  state.additionalPolicy = true
  await assert.rejects(adapter.readPolicy())
  state.additionalPolicy = false
  state.attachedRequire = [{ email_domain: { domain: "other.example" } }]
  await assert.rejects(adapter.readPolicy())
  state.attachedRequire = null
  state.policy.include.push(selector(unknown))
  await assert.rejects(adapter.writePolicy([email], []))
  assert.equal(state.writes.length, 0)
  await adapter.writePolicy([email], [unknown])
  assert.deepEqual(await adapter.readPolicy(), [email])
  await adapter.writePolicy([], [email])
  assert.deepEqual(state.policy.include, [selector(bootstrapEmail)])
  assert.equal(await adapter.releaseSeat(bootstrapEmail, { expected: [] }), false)
  assert.deepEqual(state.writes[0].require, [])
  assert.equal(state.writes[0].session_duration, "10m")
})

test("the exact email-code provider, hidden app launcher and HTTP-only cookie cannot silently drift", async () => {
  const { state, adapter } = fixture()
  assert.deepEqual(await adapter.readPolicy(), [])
  state.app.allowed_idps.push(uid)
  await assert.rejects(adapter.readPolicy())
  state.app.allowed_idps.pop()
  state.app.app_launcher_visible = true
  await assert.rejects(adapter.readPolicy())
  state.app.app_launcher_visible = false
  state.app.http_only_cookie_attribute = false
  await assert.rejects(adapter.readPolicy())
})

test("the account-scoped Access API may return the exact policy UID instead of an account field", async () => {
  const { state, adapter } = fixture()
  delete state.policy.account_id
  state.policy.uid = policyId
  assert.deepEqual(await adapter.readPolicy(), [])
  await adapter.writePolicy([email], [])
  assert.deepEqual(await adapter.readPolicy(), [email])
  assert.deepEqual(state.writes[0].include, [selector(bootstrapEmail), selector(email)])
  assert.equal(Object.hasOwn(state.writes[0], "uid"), false)
  state.policy.account_id = "1".repeat(32)
  await assert.rejects(adapter.readPolicy())
  state.policy.account_id = null
  await assert.rejects(adapter.readPolicy())
  delete state.policy.account_id
  state.policy.uid = appId
  await assert.rejects(adapter.readPolicy())
  delete state.policy.uid
  await assert.rejects(adapter.readPolicy())
  state.policy.uid = policyId
  state.policy.app_count = 2
  await assert.rejects(adapter.readPolicy())
})

test("account-wide seat change needs fresh evidence, no Gateway use, exact seat UID, and readback", async () => {
  const { state, adapter } = fixture()
  let dispatchedSeat = null
  const release = () => adapter.releaseSeat(email, { expected: [], reservedAt, dispatchedSeat, beforeWrite: (seat) => { dispatchedSeat = seat } })
  state.ambiguous = true
  assert.equal(await release(), false)
  state.ambiguous = false
  state.users[0].gateway_seat = true
  assert.equal(await release(), false)
  state.users[0].gateway_seat = false
  state.losePatch = true
  await assert.rejects(release(), /lost ACK/)
  assert.equal(dispatchedSeat, uid)
  state.users[0].seat_uid = appId
  assert.equal(await release(), false)
  state.users[0].seat_uid = uid
  assert.equal(await release(), true)
  assert.deepEqual(state.writes, [[{ seat_uid: uid, access_seat: false, gateway_seat: false }]])
})
