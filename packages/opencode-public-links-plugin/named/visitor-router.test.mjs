import assert from "node:assert/strict"
import { test } from "node:test"
import { visitorRequest } from "./visitor-router.mjs"

const origin = "https://visit.example.org", audience = "b".repeat(64), email = "viewer@example.org"
const handle = crypto.randomUUID(), release = crypto.randomUUID(), scope = crypto.randomUUID()
const artifactKey = "private_install-scoped_artifact_key"
const base = `/s/${handle}`, doc = `${base}/document/${release}`
const env = { NAMED_VISITOR_ORIGIN: origin, NAMED_ACCESS_AUDIENCE: audience,
  NAMED_WORKSPACE_KEY: "test-workspace-key________________________________" }
const auth = (address = email, aud = audience) => ({ access: { aud, getIdentity: async () => ({ email: address }) } })
const rendering = { render: (_nonce, url, _release, data) => JSON.stringify({ url, ...data }),
  sandbox: "allow-scripts", packedPolicy: "default-src 'none'" }

function fixture() {
  const state = { denied: false, calls: 0, statusCalls: 0, writeCalls: 0, commentWrites: 2 }
  const binding = {
    async status(h, identity) {
      state.calls++
      state.statusCalls++
      assert.equal(h, handle)
      assert.deepEqual(identity, { email, audience, loginAt: undefined })
      return state.denied ? null : { artifactKey, scope, release, allowComments: state.allowComments !== false,
        ...(state.commentWrites === undefined ? {} : { commentWrites: state.commentWrites }) }
    },
    async document(h, identity, expected, head) {
      state.calls++
      assert.equal(expected, release)
      assert.deepEqual([h, identity], [handle, { email, audience, loginAt: undefined }])
      return state.denied ? null : new Response(head ? null : "<p>private</p>")
    },
    async comment(h, identity, input) {
      state.calls++
      assert.deepEqual([h, identity], [handle, { email, audience, loginAt: undefined }])
      assert.equal(input.scope, scope)
      return state.denied ? 404 : 204
    },
    async commentWrite(h, identity, input) {
      state.calls++
      state.writeCalls++
      assert.deepEqual([h, identity], [handle, { email, audience, loginAt: undefined }])
      assert.equal(input.scope, scope)
      return state.write ?? (state.denied ? { status: 404 } : { status: 200, result: {
        status: "current", commentID: "1", revision: 1, createdAt: "2026-12-30T00:00:00.000Z" } })
    },
  }
  const fetch = (path, context = auth(), init, host = origin) => visitorRequest(
    new Request(host + path, init), { ...env, NAMED_VISITOR_AUTHORITY: binding }, context, rendering)
  return { fetch, state, binding }
}

test("no alternate host, file path, cache alias or forged identity reaches the authority", async () => {
  const { fetch, state } = fixture()
  const header = { headers: { "Cf-Access-Authenticated-User-Email": email, "Cf-Access-Jwt-Assertion": "unverified" } }
  for (const response of await Promise.all([
    fetch(doc, {}, header), fetch(doc, auth(email, "wrong")), fetch(doc, auth(null)),
    fetch(doc, auth(), undefined, "https://wrong-visitor.fixture.example"),
    fetch(`${doc}?cache=1`), fetch(`${base}/index.html`), fetch(`/shares/${artifactKey}`),
  ])) {
    assert.ok([401, 404].includes(response.status))
    assert.match(response.headers.get("cache-control"), /no-store/)
  }
  assert.equal(state.calls, 0)
})

test("shell and status use the same pseudonym without exposing the verified email or private artifact key", async () => {
  const { fetch } = fixture()
  const shell = await fetch(`${base}/`)
  const shellState = await shell.json()
  assert.match(shell.headers.get("content-security-policy"), /frame-ancestors 'none'/)
  assert.match(shell.headers.get("permissions-policy"), /microphone=\(self\)/)
  assert.equal(shellState.url, `${origin}${doc}`)
  assert.notEqual(shellState.share, artifactKey)
  assert.notEqual(shellState.share, handle)
  assert.notEqual(shellState.person, email)
  const status = await (await fetch(`${base}/__unbound/status`)).json()
  assert.deepEqual(status, { release, scope, allowComments: true, viewer: shellState.person, csrf: scope, commentWrites: 2 })
  const document = await fetch(doc)
  assert.equal(await document.text(), "<p>private</p>")
  assert.match(document.headers.get("permissions-policy"), /microphone=\(\)/)
  assert.match(document.headers.get("content-security-policy"), /sandbox allow-scripts/)
})

test("comment needs the exact origin and current scope token and cannot succeed after permanent denial", async () => {
  const { fetch, state } = fixture()
  const request = (source, csrf) => ({ method: "POST", body: JSON.stringify({ release, scope, idempotencyKey: "once", text: "test" }),
    headers: { Origin: source, "Content-Type": "application/json", "X-Unbound-CSRF": csrf } })
  assert.equal((await fetch(`${base}/__unbound/comment`, auth(), request("null", scope))).status, 403)
  assert.equal((await fetch(`${base}/__unbound/comment`, auth(), request(origin, "wrong"))).status, 403)
  assert.equal(state.calls, 0)
  assert.equal((await fetch(`${base}/__unbound/comment`, auth(), request(origin, scope))).status, 204)
  state.denied = true
  assert.equal((await fetch(`${base}/__unbound/comment`, auth(), request(origin, scope))).status, 404)
  assert.equal((await fetch(`${base}/`, auth())).status, 404)
  assert.equal((await fetch(doc, auth())).status, 404)
})

test("only a superseded signed-in identity sees a fixed same-origin logout link", async () => {
  const state = { stale: true }
  const binding = {
    status: () => state.stale ? { status: 401, signOut: true } : { status: 401 },
    document: () => new Response(null, { status: 401 }),
    comment: () => 401,
  }
  const get = (path, init, context = auth()) => visitorRequest(new Request(origin + path, init),
    { ...env, NAMED_VISITOR_AUTHORITY: binding }, context, rendering)
  const stale = await get(`${base}/`)
  assert.equal(stale.status, 401)
  assert.equal(stale.headers.get("content-type"), "text/html; charset=utf-8")
  assert.equal(stale.headers.get("content-security-policy"), "default-src 'none'; frame-ancestors 'none'")
  assert.match(stale.headers.get("cache-control"), /no-store/)
  assert.equal(stale.headers.has("location"), false)
  assert.equal(stale.headers.has("set-cookie"), false)
  const page = await stale.text()
  assert.match(page, /href="\/cdn-cgi\/access\/logout"/)
  assert.match(page, /private window/)
  for (const value of [email, handle, release, scope, artifactKey])
    assert.equal(page.includes(value), false)
  assert.doesNotMatch(page, /<(?:script|iframe|form|meta[^>]*http-equiv)\b/i)

  for (const result of [
    await get(`${base}/`, { method: "HEAD" }), await get(`${base}/`, {}, {}),
    await get(doc), await get(`${base}/__unbound/status`),
    await get(`${base}/__unbound/comment`, { method: "POST", body: JSON.stringify({ scope }),
      headers: { Origin: origin, "X-Unbound-CSRF": scope, "Content-Type": "application/json" } }),
  ]) assert.equal(await result.text(), "")
  state.stale = false
  assert.doesNotMatch(await (await get(`${base}/`)).text(), /cdn-cgi/)
})

test("comment-write needs POST, same origin, current scope, JSON and maps permanent denial", async () => {
  const { fetch, state } = fixture()
  const body = { operation: "create", operationID: crypto.randomUUID(), receipt: "a1".repeat(32),
    release, scope, text: "review this" }
  const post = (value = body, headers = {}, context = auth(), path = `${base}/__unbound/comment-write`) =>
    fetch(path, context, { method: "POST", body: JSON.stringify(value),
      headers: { Origin: origin, "Content-Type": "application/json", "X-Unbound-CSRF": scope, ...headers } })
  const wrongMethod = await fetch(`${base}/__unbound/comment-write`, auth(), { method: "GET" })
  assert.equal(wrongMethod.status, 404)
  assert.equal(wrongMethod.headers.get("X-Unbound-Comment-Write"), null)
  assert.equal((await post(body, {}, auth(), `${base}/__unbound/comment`)).status, 204)
  state.calls = 0
  assert.equal((await post(body, { Origin: "null" })).status, 403)
  assert.equal((await post(body, { "Sec-Fetch-Site": "cross-site" })).status, 403)
  assert.equal((await post(body, { "X-Unbound-CSRF": "wrong" })).status, 403)
  assert.equal((await post(body, { "X-Unbound-CSRF": crypto.randomUUID() })).status, 403)
  assert.equal((await post({ ...body, scope: crypto.randomUUID() })).status, 403)
  assert.equal((await post(body, { "Content-Type": "text/plain" })).status, 415)
  assert.equal((await post(body, {}, auth(null))).status, 401)
  assert.equal((await post(body, {}, auth(email, "wrong"))).status, 401)
  assert.equal((await fetch(`${base}/__unbound/comment-write`, auth(), { method: "POST",
    headers: { Origin: origin, "Content-Type": "application/json", "X-Unbound-CSRF": scope }, body: "{" })).status, 400)
  assert.equal((await post({ ...body, text: "x".repeat(13_000) })).status, 413)
  assert.equal(state.calls, 0)

  const answered = await post()
  assert.equal(answered.status, 200)
  assert.deepEqual(await answered.json(), { status: "current", commentID: "1", revision: 1,
    createdAt: "2026-12-30T00:00:00.000Z" })
  assert.match(answered.headers.get("cache-control"), /no-store/)
  assert.equal(answered.headers.get("content-security-policy"), "default-src 'none'; frame-ancestors 'none'")
  assert.equal(state.statusCalls, 1)
  assert.equal(state.writeCalls, 1)
  for (const [code, expected] of [[401, 410], [403, 403], [404, 404], [409, 409], [429, 429], [400, 400]]) {
    state.write = { status: code }
    const denied = await post()
    assert.equal(denied.status, expected)
    assert.equal(await denied.text(), "")
    assert.match(denied.headers.get("cache-control"), /no-store/)
    assert.equal(denied.headers.get("X-Unbound-Comment-Write"), expected === 404 ? "2" : null)
  }
  state.write = { status: 409, result: { revision: 3 } }
  const stale = await post()
  assert.equal(stale.status, 409)
  assert.equal(stale.headers.get("content-type"), "application/json")
  assert.equal(stale.headers.get("X-Unbound-Comment-Write"), null)
  assert.deepEqual(await stale.json(), { revision: 3 })
  state.write = undefined
  state.allowComments = false
  const status = await (await fetch(`${base}/__unbound/status`)).json()
  assert.equal(status.allowComments, false)
  assert.equal(status.release, release)
  assert.equal(status.scope, scope)
  assert.equal(status.commentWrites, 2)
  assert.match(status.viewer, /^[a-f0-9]{64}$/)
  assert.equal(status.csrf, undefined)
})

test("comment-write capability, marked 404s and grant-status refusals come from the current authority only", async () => {
  const { fetch, state, binding } = fixture()
  const body = { operation: "create", operationID: crypto.randomUUID(), receipt: "a1".repeat(32),
    release, scope, text: "review this" }
  const post = (path = `${base}/__unbound/comment-write`) => fetch(path, auth(), { method: "POST",
    body: JSON.stringify(body), headers: { Origin: origin, "Content-Type": "application/json", "X-Unbound-CSRF": scope } })
  for (const value of [undefined, 0, 1, -2, 3, "2", true]) {
    state.commentWrites = value
    const status = await (await fetch(`${base}/__unbound/status`)).json()
    assert.equal(Object.hasOwn(status, "commentWrites"), false, String(value))
    assert.equal(status.allowComments, true)
  }
  state.commentWrites = 2
  const currentStatus = await (await fetch(`${base}/__unbound/status`)).json()
  assert.equal(currentStatus.commentWrites, 2)

  state.commentWrites = undefined
  const beforeOldWrite = state.writeCalls
  const oldWrite = await post()
  assert.equal(oldWrite.status, 404)
  assert.equal(oldWrite.headers.get("X-Unbound-Comment-Write"), null)
  assert.equal(await oldWrite.text(), "")
  assert.equal(state.writeCalls, beforeOldWrite, "old authority is not asked to write")

  state.commentWrites = 2
  state.denied = true
  const grantError = await post()
  assert.equal(grantError.status, 404)
  assert.equal(grantError.headers.get("X-Unbound-Comment-Write"), null)
  assert.equal(await grantError.text(), "")
  assert.equal(state.writeCalls, beforeOldWrite, "grant status error is not an authoritative 404")
  state.denied = false

  state.write = { status: 404 }
  const authoritative = await post()
  assert.equal(authoritative.status, 404)
  assert.equal(authoritative.headers.get("X-Unbound-Comment-Write"), "2")
  assert.equal(await authoritative.text(), "")
  state.write = undefined

  const missingPath = await post(`${base}/__unbound/comment-writes`)
  assert.equal(missingPath.status, 404)
  assert.equal(missingPath.headers.get("X-Unbound-Comment-Write"), null)

  delete binding.commentWrite
  const beforeNoMethod = state.writeCalls
  const oldWorker = await post()
  assert.equal(oldWorker.status, 404)
  assert.equal(oldWorker.headers.get("X-Unbound-Comment-Write"), null)
  assert.equal(await oldWorker.text(), "")
  assert.equal(state.writeCalls, beforeNoMethod)
})
