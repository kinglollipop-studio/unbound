import assert from "node:assert/strict"
import { mkdtemp, rm } from "node:fs/promises"
import { dirname, join } from "node:path"
import { fileURLToPath, pathToFileURL } from "node:url"
import { test } from "node:test"

const deps = process.env.PUBLIC_LINK_TEST_DEPS
const here = fileURLToPath(new URL(".", import.meta.url))
const domain = "named.local.example.org"
const owner = "https://owner.local.example.org", visitor = `https://${domain}`
const accountId = "c".repeat(32), workerId = "b".repeat(32), audience = "a".repeat(64)
const appId = "11111111-1111-1111-1111-111111111111", policyId = "22222222-2222-2222-2222-222222222222"
const otpId = "44444444-4444-4444-4444-444444444444"
const bootstrapEmail = "operator@example.org", email = "named-guest@example.org", other = "unrelated@example.org"
const policyName = "Local named seat proof", ownerBearer = "local-fixture-only-owner____________________________"
const exactSeat = "55555555-5555-5555-5555-555555555555"
const unrelatedSeat = "66666666-6666-6666-6666-666666666666"
const targetShare = "a".repeat(64), secondShare = "b".repeat(64), fillers = "c".repeat(64)
const contender = "new-recipient@example.org"
const fill = Array.from({ length: 39 }, (_, i) => `filler-${String(i).padStart(2, "0")}@example.org`)
const fakeToken = (scope) => `fixture-only-${scope}`
const fakeEnvelope = (result, result_info) => Response.json({ success: true, errors: [], result, result_info })
const page = (items) => fakeEnvelope(items, { page: 1, per_page: 100, count: items.length, total_count: items.length })
const selector = (address) => ({ email: { email: address } })
const edit = { seat_uid: exactSeat, access_seat: false, gateway_seat: false }
const module = (filename) => ({ type: "ESModule", path: join(here, filename) })
const fixtureModule = (filename, contents) => ({ ...module(filename), contents })
const local = { skip: !deps && "set PUBLIC_LINK_TEST_DEPS to the cached Miniflare dependency root" }

async function fixture(t, { mode = "safe", review = true, write = true, access = true, gateway = false, refusedRead } = {}) {
  const { Miniflare, convertV4MiniflareOptions } = await import(pathToFileURL(join(deps, "miniflare/dist/src/index.js")))
  const root = await mkdtemp("/tmp/opencode/named-seat-authority-local.")
  const baselineAt = Date.now()
  const config = { accountId, appId, policyId, policyName, otpId, audience, domain, workerId, bootstrapEmail }
  const trace = [], unexpected = []
  let members = [bootstrapEmail], nextPolicyFault
  const lostBefore = new Error("fixture connection lost before application")
  const lostAfter = new Error("fixture connection lost after application")
  const guest = { email, id: "synthetic-user-id-must-not-be-used-as-seat-uid", seat_uid: exactSeat,
    access_seat: access, gateway_seat: gateway }
  const unrelated = { email: other, seat_uid: unrelatedSeat, access_seat: true, gateway_seat: true }

  function strict(label, handler) {
    return async (request) => {
      try { return await handler(request) }
      catch (error) {
        // The production reconciler intentionally catches remote errors;
        // report any fixture contract failures outside that catch.
        if (error !== lostBefore && error !== lostAfter) unexpected.push(`${label}: ${error.message}`)
        throw error
      }
    }
  }

  const http = strict("Cloudflare", async (req) => {
    const url = new URL(req.url)
    const rootPath = `/client/v4/accounts/${accountId}/access`
    assert.equal(url.origin, "https://api.cloudflare.com")
    assert.ok(url.pathname.startsWith(rootPath + "/"))
    const path = url.pathname.slice(rootPath.length)
    const auth = (scope) => assert.equal(req.headers.get("Authorization"), `Bearer ${fakeToken(scope)}`)
    const policy = { name: policyName, decision: "allow", include: members.map(selector),
      exclude: [], require: [], session_duration: "15m" }
    const reusable = { ...policy, id: policyId, reusable: true, app_count: 1, account_id: accountId }
    if (req.method === "GET" && path === `/apps/${appId}`) {
      auth("app")
      assert.equal(url.search, "")
      return fakeEnvelope({ id: appId, aud: audience, type: "self_hosted", allowed_idps: [otpId],
        app_launcher_visible: false, http_only_cookie_attribute: true,
        destinations: [{ type: "worker", worker_id: workerId }] })
    }
    if (req.method === "GET" && path === `/apps/${appId}/policies`) {
      auth("policy")
      assert.equal(url.search, "?page=1&per_page=100")
      trace.push({ kind: "attachment", members: [...members] })
      if (refusedRead === "attachment") return Response.json({ success: false, errors: [{ code: 10000 }] }, { status: 403 })
      return page([reusable])
    }
    if (req.method === "GET" && path === `/policies/${policyId}`) {
      auth("policy")
      assert.equal(url.search, "")
      trace.push({ kind: "reusable", members: [...members] })
      if (refusedRead === "reusable") return Response.json({ success: false, errors: [{ code: 10000 }] }, { status: 403 })
      return fakeEnvelope(reusable)
    }
    if (req.method === "PUT" && path === `/policies/${policyId}`) {
      auth("policy")
      assert.equal(url.search, "")
      const update = await req.json()
      assert.deepEqual({ ...update, include: policy.include }, policy)
      const addresses = update.include.map((item) => {
        assert.deepEqual(item, selector(item.email?.email))
        return item.email.email
      })
      assert.equal(addresses[0], bootstrapEmail)
      assert.deepEqual(addresses.slice(1), [...new Set(addresses.slice(1))].sort())
      assert.ok(addresses.length <= 41)
      trace.push({ kind: "put", removed: members.filter((address) => !addresses.includes(address)),
        added: addresses.filter((address) => !members.includes(address)) })
      const fault = nextPolicyFault
      nextPolicyFault = undefined
      if (fault === "lost-before") throw lostBefore
      if (typeof fault === "number") return new Response(null, { status: fault })
      members = addresses
      if (fault === "lost-after") throw lostAfter
      return fakeEnvelope({ ...reusable, include: update.include })
    }
    if (req.method === "GET" && path === "/users") {
      auth("users")
      assert.deepEqual([...url.searchParams.entries()], [["email", email], ["page", "1"], ["per_page", "100"]])
      assert.equal(members.includes(email), false, "don't look at the account seat before policy removal")
      const seats = mode === "absent" ? [unrelated] : mode === "duplicate"
        ? [guest, unrelated, { ...guest, seat_uid: unrelatedSeat }] : [guest, unrelated]
      trace.push({ kind: "users", exact: seats.filter((x) => x.email === email).map((x) => ({ ...x })) })
      return page(seats)
    }
    if (req.method === "PATCH" && path === "/seats") {
      auth("seats")
      assert.equal(url.search, "")
      const body = await req.json()
      trace.push({ kind: "patch", body })
      assert.deepEqual(body, [edit])
      assert.equal(members.includes(email), false)
      assert.equal(guest.access_seat, true)
      assert.equal(guest.gateway_seat, false)
      assert.ok(["safe", "lost-unconfirmed", "lost-applied", "ack-without-readback"].includes(mode), "unsafe PATCH attempted")
      if (mode === "safe" || mode === "lost-applied") guest.access_seat = false
      if (mode.startsWith("lost-")) return new Response(null, { status: 502 })
      return fakeEnvelope(body)
    }
    assert.fail(`unexpected ${req.method} ${path}`)
  })

  const evidence = strict("synthetic independent review", async (request) => {
    assert.equal(request.method, "POST")
    assert.equal(request.url, "https://named-seat-review.invalid/verify")
    const target = await request.json()
    const { reservedAt, observedAt, state, seatUid } = target
    assert.deepEqual(target, { ...config, email, reservedAt, observedAt, state, seatUid })
    assert.ok(Number.isSafeInteger(reservedAt) && reservedAt >= baselineAt)
    assert.ok(Number.isSafeInteger(observedAt) && observedAt >= reservedAt)
    assert.equal(state, mode === "absent" ? "absent" : guest.access_seat ? "active" : "inactive")
    assert.equal(seatUid, mode === "absent" ? null : exactSeat)
    trace.push({ kind: "review", state })
    return Response.json({ ...target, baselineAt, baselineAccessSeat: mode === "preexisting", baselineGatewaySeat: false,
      soleNamedUse: mode !== "ambiguous", noOtherAccessOrGatewayUse: mode !== "ambiguous",
      noLateAuthentication: mode !== "late", checkedAt: observedAt, expiresAt: observedAt + 30_000 })
  })

  const boot = () => new Miniflare(convertV4MiniflareOptions({
    host: "127.0.0.1", port: 0, cf: false, telemetry: { enabled: false }, resourcePersistencePath: root,
    workers: [{
      name: "authority", compatibilityDate: "2026-12-29", modulesRoot: dirname(here), outboundService: http,
      // Force known alarm boundaries without a clock knob in the shipping code.
      // The real alarm body, journal, tokens and provider HTTP adapter all run.
      modules: [fixtureModule("seat-alarm-fixture.mjs", `
        import { NamedShareAuthority } from "./authority-worker.mjs";
        export { default, NamedVisitorAuthority } from "./authority-worker.mjs";
        export class SeatFixtureAuthority extends NamedShareAuthority {
          alarm() {}
          runReconcile() { return super.alarm() }
          advanceJournal(ms) { this.ctx.storage.sql.exec("UPDATE named_policy_write SET dispatched_at=dispatched_at-?", ms) }
          countSeats() { return this.ctx.storage.sql.exec("SELECT count(*) AS n FROM named_seats").one().n }
        }
      `), ...["authority-worker", "authority", "feedback", "owner-gateway", "http-boundary", "cloudflare-access", "seat-ledger"]
        .map((name) => module(`${name}.mjs`)).concat(module("../guest-comment-write.mjs"))],
      serviceBindings: review ? { NAMED_SEAT_REVIEW: evidence } : {},
      durableObjects: { NAMED_SHARES: { className: "SeatFixtureAuthority", useSQLite: true } },
      bindings: {
        NAMED_OWNER_ORIGIN: owner, NAMED_VISITOR_ORIGIN: visitor, NAMED_OWNER_BEARER: ownerBearer,
        NAMED_ACCESS_ACCOUNT: accountId, NAMED_ACCESS_APP: appId, NAMED_ACCESS_POLICY: policyId,
        NAMED_ACCESS_POLICY_NAME: policyName, NAMED_ACCESS_AUDIENCE: audience, NAMED_ACCESS_OTP_ID: otpId,
        NAMED_VISITOR_WORKER_ID: workerId, NAMED_BOOTSTRAP_EMAIL: bootstrapEmail,
        NAMED_ACCESS_APP_READ_TOKEN: fakeToken("app"), NAMED_ACCESS_POLICY_ADMIN_TOKEN: fakeToken("policy"),
        ...(review && { NAMED_ACCESS_USERS_READ_TOKEN: fakeToken("users") }),
        ...(write && { NAMED_ACCESS_SEATS_WRITE_TOKEN: fakeToken("seats") }),
      },
    }, {
      name: "visitor", compatibilityDate: "2026-12-29", modulesRoot: dirname(here),
      serviceBindings: { NAMED_VISITOR_AUTHORITY: { name: "authority", entrypoint: "NamedVisitorAuthority" } },
      bindings: { EMAIL: email, NAMED_VISITOR_ORIGIN: visitor, NAMED_ACCESS_AUDIENCE: audience,
        NAMED_WORKSPACE_KEY: "fixture-workspace-key-never-used-in-production" },
      modules: [fixtureModule("seat-visitor-fixture.mjs", `
        import worker from "./visitor-worker.mjs";
        export default { fetch(request, env) {
          // Still-authenticated Access context even when app policy is stale.
          return worker.fetch(request, env, { access: {
            aud: env.NAMED_ACCESS_AUDIENCE, getIdentity: async () => ({ email: env.EMAIL })
          } });
        } };
      `), ...["visitor-worker", "visitor-router", "visitor-shell", "workspace", "http-boundary", "seat-ledger"]
        .map((name) => module(`${name}.mjs`)), module("../guest-composer.mjs"), module("../guest-comment-store.mjs"), module("../guest-placement.mjs")],
    }],
  }))
  let mf = boot(), control, viewer, stub
  t.after(async () => {
    await mf.dispose()
    await rm(root, { recursive: true, force: true })
    assert.deepEqual(unexpected, [])
  })
  async function attach() {
    control = await mf.getWorker("authority")
    viewer = await mf.getWorker("visitor")
    stub = (await mf.getDurableObjectNamespace("NAMED_SHARES", "authority")).getByName("named-account-authority")
  }
  await attach()
  const call = (path, init = {}) => control.fetch(owner + path, {
    ...init, headers: { Authorization: `Bearer ${ownerBearer}`, ...init.headers },
  })
  const open = async (shareID) => {
    const res = await call(`/shares/${shareID}/release`, { method: "PUT", body: "<h1>Named seat test</h1>",
      headers: { "Content-Type": "text/html", "If-None-Match": "*", "X-Unbound-Release": crypto.randomUUID() } })
    assert.equal(res.status, 201, await res.clone().text())
    return (await res.json()).share
  }
  const manage = async (share, operation, extra = {}) => {
    const res = await call(`/shares/${share.id}/manage`, { method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ expectedVersion: share.version, operation, ...extra }) })
    return { status: res.status, ...await res.json() }
  }
  const reserve = async (share, address, status = 202) => {
    const result = await manage(share, "invite", { email: address })
    assert.equal(result.status, status, JSON.stringify(result))
    return result.share
  }
  const visit = (share, suffix = "") => viewer.fetch(share.url + suffix)
  return {
    trace, get members() { return [...members] }, guest, unrelated, call, open, manage, reserve, visit,
    reconcile: () => stub.runReconcile(), count: () => stub.countSeats(),
    advanceJournal: (ms) => stub.advanceJournal(ms),
    failNextPolicyWrite: (fault) => { nextPolicyFault = fault }, replacePolicy: (next) => { members = next },
    async restart() { await mf.dispose(); mf = boot(); await attach() },
  }
}

for (const refusedRead of [undefined, "attachment", "reusable"]) {
  test(`owner launch check verifies both policy reads: ${refusedRead ?? "allowed"}`, local, async (t) => {
    const f = await fixture(t, { review: false, write: false, refusedRead })
    assert.equal((await f.call("/access/preflight", { headers: { Authorization: "invalid" } })).status, 404)
    assert.equal((await f.call("/access/preflight?app=untrusted")).status, 404)
    assert.deepEqual(f.trace, [])
    const result = await f.call("/access/preflight")
    assert.equal(result.status, refusedRead ? 503 : 200)
    assert.equal(result.headers.get("cache-control"), "private, no-store")
    assert.deepEqual(await result.json(), refusedRead ? {} : { ready: true })
    const reads = f.trace.map(({ kind }) => kind).sort()
    // The adapter starts these reads concurrently. A refusal can finish
    // the Worker request before Miniflare dispatches its sibling read.
    if (refusedRead) assert.ok(reads.includes(refusedRead))
    else assert.deepEqual(reads, ["attachment", "reusable"])
    if (!refusedRead) {
      f.replacePolicy([bootstrapEmail, email])
      assert.equal((await f.call("/access/preflight")).status, 409)
    }
    assert.ok(!f.trace.some(({ kind }) => ["put", "users", "patch", "review"].includes(kind)))
    assert.equal(await f.count(), 0)
  })
}

async function ready(f, { anotherPage = false } = {}) {
  const target = await f.reserve(await f.open(targetShare), email)
  const otherTarget = anotherPage ? await f.reserve(await f.open(secondShare), email) : null
  let remaining = await f.open(fillers)
  for (const address of fill) remaining = await f.reserve(remaining, address)
  assert.equal(await f.count(), 40)
  const denied = await f.manage(remaining, "invite", { email: contender })
  assert.equal(denied.status, 429)
  assert.equal(denied.error, "cap")
  await f.reconcile()
  assert.deepEqual(f.members, [bootstrapEmail, ...[...fill, email].sort()])
  assert.equal((await f.visit(target, `document/${target.release}`)).status, 200)
  return { target, otherTarget, remaining }
}

async function revoke(f, target, operation) {
  const start = f.trace.length
  const extra = operation === "remove" ? { email, scope: target.recipients[0].scope } : {}
  const done = await f.manage(target, operation, extra)
  assert.equal(done.status, 200)
  // Cloudflare hasn't seen any removal yet; the local grant must already close.
  assert.deepEqual(f.trace.slice(start), [])
  assert.equal(f.members.includes(email), true)
  for (const suffix of ["", `document/${target.release}`, "__unbound/status"])
    assert.equal((await f.visit(target, suffix)).status, 404)
  return start
}

function assertPolicyRemoval(f, start) {
  assert.deepEqual(f.members, [bootstrapEmail, ...fill])
  assert.deepEqual(f.trace.slice(start).filter(({ kind }) => kind === "put"), [
    { kind: "put", removed: [email], added: [] },
  ])
}

for (const operation of ["remove", "stop"]) {
  test(`last grant ${operation} closes immediately, then verified cleanup frees the 41st reservation`, local, async (t) => {
    const f = await fixture(t)
    const { target, remaining } = await ready(f)
    const start = await revoke(f, target, operation)
    assert.equal((await f.manage(remaining, "invite", { email: contender })).status, 429)
    await f.reconcile()
    assertPolicyRemoval(f, start)
    const steps = f.trace.slice(start)
    const patch = steps.findIndex(({ kind }) => kind === "patch")
    const proof = steps.findIndex(({ kind, state }) => kind === "review" && state === "active")
    const verified = steps.findIndex((step) => step.kind === "users" && step.exact[0]?.access_seat === false)
    const updated = steps.findIndex(({ kind }) => kind === "put")
    for (const kind of ["attachment", "reusable"]) {
      assert.ok(steps.slice(updated + 1, proof).some((step) => step.kind === kind && !step.members.includes(email)))
    }
    assert.ok(proof >= 0 && proof < patch)
    assert.ok(steps.slice(proof + 1, patch).some((step) => step.kind === "users" && step.exact[0]?.access_seat === true))
    assert.deepEqual(steps.filter(({ kind }) => kind === "patch").map(({ body }) => body), [[edit]])
    assert.ok(verified > patch)
    assert.equal(steps[verified].exact[0].seat_uid, exactSeat)
    assert.equal(f.unrelated.access_seat, true)
    assert.equal(await f.count(), 39)
    await f.reserve(remaining, contender)
    await f.reconcile()
    assert.equal(f.members.includes(contender), true)
    assert.equal(await f.count(), 40)
  })
}

test("Remove on one page still holds the shared person's seat; Stop on their last page can release it", local, async (t) => {
  const f = await fixture(t)
  const { target, otherTarget, remaining } = await ready(f, { anotherPage: true })
  const start = await revoke(f, target, "remove")
  await f.reconcile()
  assert.equal((await f.visit(otherTarget, `document/${otherTarget.release}`)).status, 200)
  assert.equal(f.members.includes(email), true)
  assert.equal((await f.manage(remaining, "invite", { email: contender })).status, 429)
  assert.deepEqual(f.trace.slice(start).filter(({ kind }) => ["put", "users", "review", "patch"].includes(kind)), [])
  const last = await revoke(f, otherTarget, "stop")
  await f.reconcile()
  assertPolicyRemoval(f, last)
  assert.deepEqual(f.trace.slice(last).filter(({ kind }) => kind === "patch").map(({ body }) => body), [[edit]])
  await f.reserve(remaining, contender)
})

for (const [label, options] of [
  ["preexisting seat", { mode: "preexisting" }],
  ["ambiguous use", { mode: "ambiguous" }],
  ["possible late authentication", { mode: "late" }],
  ["ambiguous exact-email records", { mode: "duplicate" }],
  ["Gateway seat", { gateway: true }],
  ["missing independent review", { review: false }],
  ["unproved absence", { mode: "absent", review: false }],
]) {
  test(`${label} holds the reservation without a seat edit`, local, async (t) => {
    const f = await fixture(t, options)
    const { target, remaining } = await ready(f)
    const start = await revoke(f, target, "remove")
    await f.reconcile()
    assertPolicyRemoval(f, start)
    assert.equal(await f.count(), 40)
    assert.equal((await f.manage(remaining, "invite", { email: contender })).status, 429)
    const same = await f.manage(remaining, "invite", { email })
    assert.equal(same.status, 202)
    assert.equal(await f.count(), 40)
    assert.equal(same.share.recipients.find((row) => row.email === email)?.state, "pending")
    const steps = f.trace.slice(start)
    assert.equal(steps.some(({ kind }) => kind === "patch"), false)
    assert.equal(steps.some(({ kind }) => kind === "review"), options.review !== false && !options.gateway && options.mode !== "duplicate")
  })
}

test("complete and independently verified absence frees a slot without a seat write token or PATCH", local, async (t) => {
  const f = await fixture(t, { mode: "absent", write: false })
  const { target, remaining } = await ready(f)
  const start = await revoke(f, target, "stop")
  await f.reconcile()
  assertPolicyRemoval(f, start)
  assert.deepEqual(f.trace.slice(start).filter(({ kind }) => ["users", "review", "patch"].includes(kind)),
    [{ kind: "users", exact: [] }, { kind: "review", state: "absent" }, { kind: "users", exact: [] }])
  assert.equal(await f.count(), 39)
  await f.reserve(remaining, contender)
})

for (const mode of ["lost-unconfirmed", "lost-applied", "ack-without-readback"]) {
  test(`${mode} holds until independent inactive readback and never blindly retries PATCH after restart`, local, async (t) => {
    const f = await fixture(t, { mode })
    const { target, remaining } = await ready(f)
    const start = await revoke(f, target, "remove")
    await f.reconcile()
    assertPolicyRemoval(f, start)
    assert.equal(await f.count(), 40)
    assert.equal((await f.manage(remaining, "invite", { email: contender })).status, 429)
    await f.restart()
    const resume = f.trace.length
    await f.reconcile()
    assert.deepEqual(f.trace.slice(start).filter(({ kind }) => kind === "patch").map(({ body }) => body), [[edit]])
    const recovered = mode === "lost-applied"
    assert.equal(await f.count(), recovered ? 39 : 40)
    assert.equal((await f.manage(remaining, "invite", { email: contender })).status, recovered ? 202 : 429)
    const afterRestart = f.trace.slice(resume).filter(({ kind }) => kind === "users")
    assert.equal(afterRestart.length, 2)
    assert.ok(afterRestart.every(({ exact }) => exact[0]?.seat_uid === exactSeat && exact[0].access_seat === !recovered))
  })
}

test("owner can clear a confirmed held place through Workerd with no seat credentials", local, async (t) => {
  const f = await fixture(t, { review: false, write: false })
  const { target, remaining } = await ready(f)
  await revoke(f, target, "remove")
  const list = async () => {
    const res = await f.call("/seats/held")
    assert.equal(res.status, 200)
    return (await res.json()).seats
  }
  assert.deepEqual(await list(), [])
  await f.reconcile()
  const seats = await list()
  assert.equal(seats.length, 1)
  const [seat] = seats
  assert.equal(seat.email, email)
  assert.equal(await f.count(), 40)
  const release = (token) => f.call("/seats/release", {
    method: "POST", headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ ...seat, token, confirmed: true }),
  })
  assert.equal((await release(crypto.randomUUID())).status, 409)
  assert.deepEqual(await (await release(seat.token)).json(), { released: true })
  assert.equal((await release(seat.token)).status, 409)
  assert.deepEqual(await list(), [])
  assert.equal(await f.count(), 39)
  await f.reserve(remaining, contender)
  assert.equal(await f.count(), 40)
  assert.equal((await f.visit(target)).status, 404)
  assert.ok(!f.trace.some(({ kind }) => ["users", "patch", "review"].includes(kind)))
})

for (const fault of ["lost-before", "lost-after", 429, 502]) {
  test(`policy ${fault}: workerd wake recovers only an exact prior or dispatched target`, local, async (t) => {
    const f = await fixture(t, { review: false })
    const page = await f.reserve(await f.open(targetShare), email)
    await f.reconcile()
    const doc = `document/${page.release}`
    assert.equal((await f.visit(page, doc)).status, 200)
    const sibling = await f.reserve(await f.open(secondShare), email, 200)
    let changed = await f.reserve(page, contender)
    const from = f.trace.length
    f.failNextPolicyWrite(fault)
    await f.reconcile()
    assert.equal((await f.visit(page, doc)).status, 503)
    await f.restart()
    assert.equal((await f.visit(page, doc)).status, 503)
    await f.reconcile()
    const writes = () => f.trace.slice(from).filter(({ kind }) => kind === "put")
    assert.equal(writes().length, 1)
    if (fault === "lost-after") {
      assert.deepEqual(f.members, [bootstrapEmail, ...[email, contender].sort()])
    } else {
      assert.equal((await f.visit(page, doc)).status, 200, "exact prior readback renews the lease")
      assert.equal((await f.manage(sibling, "remove", { email, scope: sibling.recipients[0].scope })).status, 200)
      assert.equal((await f.visit(sibling, `document/${sibling.release}`)).status, 404)
      assert.equal((await f.visit(page, doc)).status, 200)
      const grant = changed.recipients.find((grant) => grant.email === contender)
      changed = (await f.manage(changed, "remove", { email: contender, scope: grant.scope })).share
      await f.reserve(changed, other)
      await f.advanceJournal(300_001)
      f.replacePolicy([bootstrapEmail, email, "drift@example.org"])
      await f.reconcile()
      assert.equal(writes().length, 1, "even an old journal cannot overwrite unknown drift")
      assert.equal((await f.visit(page, doc)).status, 503)
      f.replacePolicy([bootstrapEmail, email])
      await f.reconcile()
      assert.deepEqual(writes()[1], { kind: "put", removed: [], added: [other] })
      assert.equal(writes().length, 2)
      assert.deepEqual(f.members, [bootstrapEmail, ...[email, other].sort()])
      if (fault === "lost-before") {
        const loadHeld = async () => (await (await f.call("/seats/held")).json()).seats
        assert.deepEqual(await loadHeld(), [], "a possible late PUT still fences the removed seat")
        await f.restart()
        f.replacePolicy([bootstrapEmail, email, contender])
        await f.reconcile()
        assert.deepEqual(writes()[2], { kind: "put", removed: [contender], added: [other] })
        assert.deepEqual(f.members, [bootstrapEmail, ...[email, other].sort()])
        assert.equal((await loadHeld())[0]?.email, contender)
      }
    }
    assert.equal((await f.visit(page, doc)).status, 200)
  })
}
