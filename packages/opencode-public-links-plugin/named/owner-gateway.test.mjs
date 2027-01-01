import assert from "node:assert/strict"
import { test } from "node:test"
import { ownerRequest } from "./owner-gateway.mjs"

const origin = "https://owner.example.org", visitor = "https://visit.example.org"
const bearer = "local-test-bearer-_________________________________"
const key = "named_" + "0".repeat(64), release = crypto.randomUUID()
const env = { NAMED_OWNER_ORIGIN: origin, NAMED_VISITOR_ORIGIN: visitor, NAMED_OWNER_BEARER: bearer }

function request(path, init = {}, base = origin, secret = bearer) {
  return new Request(base + path, { ...init,
    headers: { Authorization: `Bearer ${secret}`, ...init.headers },
  })
}

test("only the configured HTTPS owner origin and exact Bearer can access owner paths", async () => {
  let calls = 0
  const stub = { async get() { calls++; return { status: 404 } } }
  for (const req of [
    request(`/shares/${key}`, {}, visitor),
    request(`/shares/${key}`, {}, "https://wrong-owner.fixture.example"),
    request(`/shares/${key}`, {}, origin, bearer + "x"),
    request(`/shares/${key}?alias=1`),
    request(`/shares/${key}/document/${release}`),
    request(`/s/${release}/`),
  ]) {
    const r = await ownerRequest(req, env, () => stub)
    assert.equal(r.status, 404)
    assert.equal(r.headers.get("cache-control"), "private, no-store")
  }
  assert.equal(calls, 0)
  assert.equal((await ownerRequest(request(`/shares/${key}`), env, () => stub)).status, 404)
  assert.equal(calls, 1)
})

test("owner upload is raw conditional HTML and the response contains only private metadata", async () => {
  const html = "<!doctype html><p>private</p>"
  const init = { method: "PUT", body: html, headers: {
    "Content-Type": "text/html; charset=utf-8", "If-None-Match": "*", "X-Unbound-Release": release,
    "X-Unbound-Entry": "studio/%C3%B6.html", "X-Unbound-Publish-Version": "23",
  } }
  const stub = { async putRelease(id, input, body) {
    assert.equal(id, key)
    assert.deepEqual(input, { expectedVersion: null, releaseID: release, entry: "studio/ö.html", publishVersion: 23 })
    assert.equal(await new Response(body).text(), html)
    return { status: 201, share: { id, version: release }, accidentalBytes: html }
  } }
  const r = await ownerRequest(request(`/shares/${key}/release`, init), env, () => stub)
  assert.equal(r.status, 201)
  assert.equal(r.headers.get("etag"), `"${release}"`)
  assert.deepEqual(await r.json(), { share: { id: key, version: release } })
  const both = { ...init, headers: { ...init.headers, "If-Match": `"${release}"` } }
  assert.equal((await ownerRequest(request(`/shares/${key}/release`, both), env, () => stub)).status, 400)
  assert.equal((await ownerRequest(request(`/shares/${key}/release`,
    { ...init, headers: { ...init.headers, "Content-Length": "50000000" } }), env, () => stub)).status, 413)
})
test("feedback routes are private, validate comment targets and emit only allowlisted feed metadata", async () => {
  const calls = []
  const stub = {
    fetch: (req) => { calls.push(["watch", req.url]); return new Response(null, { status: 204 }) },
    feedbackFeed: (after) => { calls.push(["feed", after]); return { status: 200, after, events: [], accidentalText: "private" } },
    feedbackAck: (data) => { calls.push(["ack", data]); return { status: 200, after: "5" } },
    feedbackClaim: (data) => { calls.push(["claim", data]); return { status: 200, claimed: false } },
    readComment: (id, comment) => { calls.push(["read", id, comment]); return { status: 200, comment: { id: comment } } },
    updateComment: (id, data) => {
      calls.push(["update", id, data]); return { status: 200, comment: { id: data.id, state: data.state } }
    },
  }
  const fetch = (path, init, base, token) => ownerRequest(request(path, init, base, token), env, () => stub)
  const socket = { headers: { Upgrade: "websocket" } }
  assert.equal((await fetch("/feedback/watch", socket, visitor)).status, 404)
  assert.equal((await fetch("/feedback/watch", socket, origin, "invalid")).status, 404)
  assert.equal((await fetch("/feedback/watch", socket, origin)).status, 204)
  assert.equal((await fetch("/feedback/watch")).status, 426)
  assert.deepEqual(await (await fetch("/feedback/feed?after=4")).json(), { after: "4", events: [] })
  const send = (method, data) => ({ method, headers: { "Content-Type": "application/json" }, body: JSON.stringify(data) })
  assert.deepEqual(await (await fetch("/feedback/ack", send("POST", { id: "5" }))).json(), { after: "5" })
  const claim = { id: "5", release, bucket: "0".repeat(64) }
  assert.deepEqual(await (await fetch("/feedback/claim", send("POST", claim))).json(), { claimed: false })
  assert.equal((await fetch("/feedback/feed?after=04")).status, 404)
  assert.equal((await fetch(`/shares/${key}/comments/not-id`)).status, 404)
  assert.deepEqual(await (await fetch(`/shares/${key}/comments/5`)).json(), { comment: { id: "5" } })
  const change = { id: "5", publicationID: crypto.randomUUID(), release, expectedState: "open", state: "done" }
  assert.deepEqual(await (await fetch(`/shares/${key}/comments`, send("PATCH", change))).json(),
    { comment: { id: "5", state: "done" } })
  assert.deepEqual(calls, [["watch", origin + "/feedback/watch"], ["feed", "4"], ["ack", { id: "5" }], ["claim", claim],
    ["read", key, "5"], ["update", key, change]])
})

test("manual seat release is owner-only and requires the exact address and held-slot token", async () => {
  const seat = { email: "example@example.org", token: release }
  const calls = []
  const stub = {
    pendingSeatReleases: () => ({ status: 200, seats: [{ ...seat, internal: "not exposed" }] }),
    releaseHeldSeat: (input) => { calls.push(input); return { status: 200, released: true } },
  }
  const fetch = (path, init, base, secret) => ownerRequest(request(path, init, base, secret), env, () => stub)
  const releaseRequest = (fields) => ({ method: "POST", headers: { "Content-Type": "application/json" },
    body: JSON.stringify(fields) })
  assert.equal((await fetch("/seats/held", {}, visitor)).status, 404)
  assert.equal((await fetch("/seats/held", {}, origin, "wrong")).status, 404)
  assert.equal((await fetch("/seats/held?email=example")).status, 404)
  const held = await fetch("/seats/held")
  assert.equal(held.headers.get("cache-control"), "private, no-store")
  assert.deepEqual(await held.json(), { seats: [seat] })
  for (const fields of [seat, { ...seat, confirmed: false }, { ...seat, token: "stale?", confirmed: true },
    { ...seat, email: "EXAMPLE@example.org", confirmed: true }, { ...seat, confirmed: true, force: true }])
    assert.equal((await fetch("/seats/release", releaseRequest(fields))).status, 400)
  assert.equal((await fetch("/seats/release", releaseRequest({ ...seat, confirmed: true }), visitor)).status, 404)
  assert.deepEqual(calls, [])
  assert.deepEqual(await (await fetch("/seats/release", releaseRequest({ ...seat, confirmed: true }))).json(), { released: true })
  assert.deepEqual(calls, [{ ...seat, confirmed: true }])
})
