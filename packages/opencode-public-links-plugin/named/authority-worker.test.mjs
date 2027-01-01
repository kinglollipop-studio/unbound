import assert from "node:assert/strict"
import { mkdtemp, rm } from "node:fs/promises"
import { dirname, join } from "node:path"
import { setTimeout as wait } from "node:timers/promises"
import { fileURLToPath, pathToFileURL } from "node:url"
import { test } from "node:test"

const deps = process.env.PUBLIC_LINK_TEST_DEPS
const here = fileURLToPath(new URL(".", import.meta.url))
const owner = "https://owner.example.org", visitor = "https://view.example.org"
const account = "c".repeat(32), worker = "b".repeat(32), audience = "a".repeat(64)
const app = "11111111-1111-1111-1111-111111111111", policy = "22222222-2222-2222-2222-222222222222"
const otp = "67438ef9-3c73-4338-87f9-667e3810563a"
const id = "8".repeat(64), release = "33333333-3333-3333-3333-333333333333"
const bootstrap = "operator@example.org", recipient = "guest@example.org"
const name = "Local Named", bearer = "local-fixture-only-________________________________"
const module = (filename) => ({ type: "ESModule", path: join(here, filename) })
const json = (method, data) => ({ method, headers: { "Content-Type": "application/json" }, body: JSON.stringify(data) })
const authorization = { Authorization: `Bearer ${bearer}` }
const watch = { ...authorization, Upgrade: "websocket" }

test("local workerd gates HTML and replays private owner feedback after Stop and restart",
  { skip: !deps && "set PUBLIC_LINK_TEST_DEPS to test local workerd" }, async (t) => {
    const { Miniflare, convertV4MiniflareOptions } = await import(pathToFileURL(join(deps, "miniflare/dist/src/index.js")))
    const root = await mkdtemp("/tmp/opencode/named-worker-local.")
    let calls = 0
    let include = [{ email: { email: bootstrap } }]
    const fakeProvider = async (request) => {
      calls++
      const path = new URL(request.url).pathname
      assert.ok(request.url.startsWith(`https://api.cloudflare.com/client/v4/accounts/${account}/access`))
      if (request.method === "PUT") include = (await request.json()).include
      const reusable = { id: policy, name, include, decision: "allow", require: [], exclude: [],
        app_count: 1, reusable: true, account_id: account }
      const appRead = { id: app, aud: audience, type: "self_hosted", allowed_idps: [otp],
        app_launcher_visible: false, http_only_cookie_attribute: true,
        destinations: [{ type: "worker", worker_id: worker }] }
      const list = path.endsWith(`/apps/${app}/policies`)
      const result = list ? [reusable] : path.endsWith(`/apps/${app}`) ? appRead : reusable
      return new Response(JSON.stringify({ success: true, errors: [], result,
        ...(list && { result_info: { page: 1, per_page: 100, count: 1, total_count: 1 } }) }),
      { headers: { "Content-Type": "application/json" } })
    }
    const boot = () => new Miniflare(convertV4MiniflareOptions({
      host: "127.0.0.1", port: 0, cf: false, telemetry: { enabled: false }, resourcePersistencePath: root,
      workers: [{
        name: "authority", compatibilityDate: "2026-12-29", modulesRoot: dirname(here),
        modules: ["authority-worker.mjs", "owner-gateway.mjs", "http-boundary.mjs", "authority.mjs", "feedback.mjs",
          "seat-ledger.mjs", "cloudflare-access.mjs"].map(module).concat(module("../guest-comment-write.mjs")),
        bindings: {
          NAMED_OWNER_ORIGIN: owner, NAMED_VISITOR_ORIGIN: visitor, NAMED_OWNER_BEARER: bearer,
          NAMED_ACCESS_ACCOUNT: account, NAMED_ACCESS_APP: app, NAMED_ACCESS_POLICY: policy, NAMED_ACCESS_POLICY_NAME: name,
          NAMED_ACCESS_AUDIENCE: audience, NAMED_ACCESS_OTP_ID: otp, NAMED_VISITOR_WORKER_ID: worker, NAMED_BOOTSTRAP_EMAIL: bootstrap,
          NAMED_ACCESS_APP_READ_TOKEN: "local-app-read-fixture", NAMED_ACCESS_POLICY_ADMIN_TOKEN: "local-policy-write-fixture",
        },
        durableObjects: { NAMED_SHARES: { className: "NamedShareAuthority", useSQLite: true } },
        outboundService: fakeProvider,
      }, {
        name: "visitor-fixture", compatibilityDate: "2026-12-29",
        routes: ["view.example.org/*"],
        serviceBindings: { NAMED_VISITOR_AUTHORITY: { name: "authority", entrypoint: "NamedVisitorAuthority" } },
        bindings: { NAMED_VISITOR_ORIGIN: visitor, NAMED_ACCESS_AUDIENCE: audience,
          NAMED_WORKSPACE_KEY: "local-fixture-only-________________________________", RECIPIENT: recipient },
        modulesRoot: dirname(here),
        modules: [{ type: "ESModule", path: join(here, "visitor-local-fixture.mjs"), contents: `
          import { visitorRequest } from "./visitor-router.mjs"
          export default { fetch(request, env) {
            const test = request.headers.get("X-Test-Trusted-Iat")
            const at = Number(request.headers.get("X-Test-Invite-Second"))
            const iat = test === "fresh" ? Math.floor(Date.now() / 1000) : test === "equal" ? at :
              test === "invalid" ? "not a date" : test === "missing" || test === null ? undefined : Number(test)
            const context = { access: { aud: env.NAMED_ACCESS_AUDIENCE, getIdentity: () => ({ email: env.RECIPIENT, iat }) } }
            return visitorRequest(request, env, context, { render: () => "<h1>shell</h1>", sandbox: "allow-scripts",
              packedPolicy: "default-src 'none'" })
          } }
        ` }, module("visitor-router.mjs"), module("../guest-placement.mjs"), module("http-boundary.mjs"), module("seat-ledger.mjs")],
      }],
    }))
    let mf = boot()
    t.after(async () => { await mf.dispose(); await rm(root, { recursive: true, force: true }) })
    let ownerWorker = await mf.getWorker("authority")
    let visitorWorker = await mf.getWorker("visitor-fixture")
    const ownerCall = (worker, route, init = {}) => worker.fetch(`${owner}${route}`, {
      ...init, headers: { ...authorization, ...init.headers },
    })
    const control = (route = "", init) => ownerCall(ownerWorker, `/shares/${id}${route}`, init)
    const payload = "<!doctype html><p>" + "é".repeat(600_000) + "</p>"
    const published = await control("/release", { method: "PUT", body: payload,
      headers: { "Content-Type": "text/html", "If-None-Match": "*", "X-Unbound-Release": release,
        "X-Unbound-Allow-Comments": "true", "X-Unbound-Publish-Version": "7" } })
    assert.equal(published.status, 201, await published.clone().text())
    const { share } = await published.json()
    const path = `${share.url}document/${release}`
    assert.equal((await visitorWorker.fetch(path)).status, 404)
    const manage = (expectedVersion, operation, extra = {}) => control("/manage", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ expectedVersion, operation, ...extra }),
    })
    const invite = await manage(share.version, "invite", { email: recipient })
    assert.equal(invite.status, 202, await invite.clone().text())
    const { share: invited } = await invite.json()
    await wait(2400) // Let the real local Durable Object alarm reconcile the fake provider.
    const viewed = await visitorWorker.fetch(path)
    assert.equal(viewed.status, 200, await viewed.clone().text())
    assert.equal(await viewed.text(), payload)
    const callsBeforeRestart = calls
    await mf.dispose()
    mf = boot()
    ownerWorker = await mf.getWorker("authority")
    visitorWorker = await mf.getWorker("visitor-fixture")
    const afterRestart = await visitorWorker.fetch(path)
    assert.equal(afterRestart.status, 200)
    assert.equal(await afterRestart.text(), payload)
    assert.equal(calls, callsBeforeRestart, "no Cloudflare calls between workerd processes and visitor read")
    const scope = invited.recipients[0].scope
    const promoted = (await (await manage(invited.version, "role", { email: recipient, scope, role: "comment" })).json()).share
    const watchPath = "/feedback/watch"
    assert.equal((await ownerWorker.fetch(owner + watchPath, { headers: { Upgrade: "websocket" } })).status, 404)
    assert.equal((await visitorWorker.fetch(visitor + watchPath, { headers: watch })).status, 404)
    const upgrade = await ownerCall(ownerWorker, watchPath, { headers: watch })
    assert.equal(upgrade.status, 101)
    const socket = upgrade.webSocket, messages = []
    socket.addEventListener("message", (event) => messages.push(event.data))
    socket.accept()

    // The dispatch proxy for getWorker().fetch() rejects browser Origin
    // headers before reaching a Worker. Use its normal routed ingress here.
    const post = async () => mf.dispatchFetch(share.url + "__unbound/comment", {
      ...json("POST", { release, scope, idempotencyKey: "once", text: "<img src=x>" }),
      headers: { "Content-Type": "application/json", Origin: visitor, "X-Unbound-CSRF": scope },
    })
    assert.equal((await post()).status, 204)
    assert.equal((await post()).status, 204)
    assert.equal((await visitorWorker.fetch(visitor + `/shares/${id}/comments`)).status, 404)
    const { comments: [comment] } = await (await control("/comments")).json()
    assert.equal(comment.message, "<img src=x>")
    assert.equal(comment.email, recipient)
    assert.equal(comment.publishVersion, 7)
    assert.equal((await control("/comments", json("PATCH", {
      id: comment.id, publicationID: share.generation, release, expectedState: "open", state: "done",
    }))).status, 200)
    const { events } = await (await ownerCall(ownerWorker, "/feedback/feed")).json()
    assert.deepEqual(events.map(({ kind }) => kind), ["created", "status"])
    assert.equal(events[0].commentID, comment.id)
    assert.equal(Object.hasOwn(events[0], "message"), false)
    const claim = json("POST", { id: events[0].id, release, bucket: "7".repeat(64) })
    assert.equal((await (await ownerCall(ownerWorker, "/feedback/claim", claim)).json()).claimed, true)
    assert.equal((await (await ownerCall(ownerWorker, "/feedback/ack", json("POST", { id: events[0].id }))).json()).after, events[0].id)
    assert.deepEqual(messages, ["changed", "changed", "changed"])
    socket.close(1000)

    const removed = await manage(promoted.version, "remove", { email: recipient, scope })
    assert.equal(removed.status, 200)
    const revoked = (await removed.json()).share
    assert.equal((await visitorWorker.fetch(path)).status, 404)
    // A fixed clock test in authority.test.mjs covers exact same-second denial.
    const beforeInvite = Math.floor(Date.now() / 1000)
    const reInvite = await manage(revoked.version, "invite", { email: recipient, role: "comment" })
    assert.equal(reInvite.status, 202)
    const reinvited = (await reInvite.json()).share, newScope = reinvited.recipients[0].scope
    assert.notEqual(newScope, scope)
    assert.equal(reinvited.url, share.url)
    const ask = (url, iat) => visitorWorker.fetch(url, { headers: { "X-Test-Trusted-Iat": String(iat), "X-Test-Invite-Second": String(beforeInvite),
      "Cf-Access-Jwt-Assertion": "new-app-token-does-not-count" } })
    const through = async (until) => {
      for (let tries = 0; tries < 20; tries++) {
        if (await until()) return
        await wait(200)
      }
      assert.fail("alarm did not reconcile")
    }
    await through(async () => !include.some(({ email }) => email.email === recipient))
    assert.equal((await ask(path, 1)).status, 401)
    await through(async () => (await ask(share.url + "__unbound/status", "fresh")).status === 200)
    assert.equal(include.some(({ email }) => email.email === recipient), true)
    for (const iat of [1, "missing", "invalid", "equal"]) {
      for (const url of [share.url, path])
        assert.equal((await ask(url, iat)).status, 401)
      const retired = await ask(share.url + "__unbound/status", iat)
      assert.equal(retired.status, 410)
      assert.equal(await retired.text(), "")
    }
    const signIn = await ask(share.url, 1)
    assert.match(await signIn.text(), /href="\/cdn-cgi\/access\/logout"[\s\S]*private window and request a new code/)
    assert.doesNotMatch(await (await ask(share.url, "missing")).text(), /cdn-cgi/)
    assert.match(signIn.headers.get("cache-control"), /no-store/)
    const fresh = await ask(share.url + "__unbound/status", "fresh")
    assert.equal(fresh.status, 200)
    assert.equal((await fresh.json()).csrf, newScope)
    assert.equal(await (await ask(path, "fresh")).text(), payload)
    const postWith = (token, iat) => mf.dispatchFetch(share.url + "__unbound/comment", {
      ...json("POST", { release, scope: token, idempotencyKey: "reinvited", text: "more" }),
      headers: { "Content-Type": "application/json", Origin: visitor, "X-Unbound-CSRF": token, "X-Test-Trusted-Iat": iat },
    })
    assert.equal((await postWith(newScope, "1")).status, 410)
    assert.equal((await postWith(scope, "fresh")).status, 404)
    assert.equal((await postWith(newScope, "fresh")).status, 204)
    assert.equal((await manage(reinvited.version, "stop")).status, 200)
    assert.equal((await visitorWorker.fetch(path)).status, 404)
    await mf.dispose()
    mf = boot()
    const restartedOwner = await mf.getWorker("authority")
    const reopened = await restartedOwner.fetch(`${owner}/shares/${id}`, { headers: { Authorization: `Bearer ${bearer}` } })
    const saved = (await reopened.json()).share
    assert.equal(saved.stopped, true)
    assert.equal(saved.url, undefined)
    assert.equal((await (await mf.getWorker("visitor-fixture")).fetch(path)).status, 404)
    const replay = (await (await ownerCall(restartedOwner, "/feedback/feed")).json()).events
    assert.deepEqual(replay.map(({ kind }) => kind), ["status", "created"])
    assert.deepEqual(replay[0], events[1])
    assert.equal((await (await ownerCall(restartedOwner, "/feedback/claim", claim)).json()).claimed, false)
    const item = await (await ownerCall(restartedOwner, `/shares/${id}/comments/${comment.id}`)).json()
    assert.deepEqual(item.comment, { ...comment, state: "done" })
    const exact = json("POST", { publicationID: share.generation, release })
    const exactPath = `/shares/${id}/comments/${comment.id}`
    assert.deepEqual(await (await ownerCall(restartedOwner, exactPath, exact)).json(), { status: "current", comment: item.comment })
    assert.equal((await restartedOwner.fetch(owner + exactPath, exact)).status, 404)
    assert.equal((await ownerCall(restartedOwner, exactPath, json("POST", { publicationID: share.generation,
      release: crypto.randomUUID() }))).status, 404)
  })

test("local workerd author comment writes require the live grant and keep only creation alerts",
  { skip: !deps && "set PUBLIC_LINK_TEST_DEPS to test local workerd" }, async (t) => {
    const { Miniflare, convertV4MiniflareOptions } = await import(pathToFileURL(join(deps, "miniflare/dist/src/index.js")))
    const root = await mkdtemp("/tmp/opencode/named-worker-write.")
    let include = [{ email: { email: bootstrap } }]
    const fakeProvider = async (request) => {
      const path = new URL(request.url).pathname
      if (request.method === "PUT") include = (await request.json()).include
      const reusable = { id: policy, name, include, decision: "allow", require: [], exclude: [],
        app_count: 1, reusable: true, account_id: account }
      const appRead = { id: app, aud: audience, type: "self_hosted", allowed_idps: [otp],
        app_launcher_visible: false, http_only_cookie_attribute: true,
        destinations: [{ type: "worker", worker_id: worker }] }
      const list = path.endsWith(`/apps/${app}/policies`)
      const result = list ? [reusable] : path.endsWith(`/apps/${app}`) ? appRead : reusable
      return new Response(JSON.stringify({ success: true, errors: [], result,
        ...(list && { result_info: { page: 1, per_page: 100, count: 1, total_count: 1 } }) }),
      { headers: { "Content-Type": "application/json" } })
    }
    const boot = () => new Miniflare(convertV4MiniflareOptions({
      host: "127.0.0.1", port: 0, cf: false, telemetry: { enabled: false }, resourcePersistencePath: root,
      workers: [{
        name: "authority", compatibilityDate: "2026-12-29", modulesRoot: dirname(here),
        modules: [module("authority-worker.mjs"), module("owner-gateway.mjs"), module("http-boundary.mjs"),
          module("authority.mjs"), module("feedback.mjs"), module("seat-ledger.mjs"),
          module("cloudflare-access.mjs"), module("../guest-comment-write.mjs")],
        bindings: {
          NAMED_OWNER_ORIGIN: owner, NAMED_VISITOR_ORIGIN: visitor, NAMED_OWNER_BEARER: bearer,
          NAMED_ACCESS_ACCOUNT: account, NAMED_ACCESS_APP: app, NAMED_ACCESS_POLICY: policy, NAMED_ACCESS_POLICY_NAME: name,
          NAMED_ACCESS_AUDIENCE: audience, NAMED_ACCESS_OTP_ID: otp, NAMED_VISITOR_WORKER_ID: worker, NAMED_BOOTSTRAP_EMAIL: bootstrap,
          NAMED_ACCESS_APP_READ_TOKEN: "local-app-read-fixture", NAMED_ACCESS_POLICY_ADMIN_TOKEN: "local-policy-write-fixture",
        },
        durableObjects: { NAMED_SHARES: { className: "NamedShareAuthority", useSQLite: true } },
        outboundService: fakeProvider,
      }, {
        name: "visitor-fixture", compatibilityDate: "2026-12-29",
        routes: ["view.example.org/*"],
        serviceBindings: { NAMED_VISITOR_AUTHORITY: { name: "authority", entrypoint: "NamedVisitorAuthority" } },
        bindings: { NAMED_VISITOR_ORIGIN: visitor, NAMED_ACCESS_AUDIENCE: audience,
          NAMED_WORKSPACE_KEY: "local-fixture-only-________________________________", RECIPIENT: recipient },
        modulesRoot: dirname(here),
        modules: [{ type: "ESModule", path: join(here, "visitor-local-fixture.mjs"), contents: `
          import { visitorRequest } from "./visitor-router.mjs"
          export default { fetch(request, env) {
            const context = { access: { aud: env.NAMED_ACCESS_AUDIENCE,
              getIdentity: () => ({ email: env.RECIPIENT }) } }
            return visitorRequest(request, env, context, { render: () => "<h1>shell</h1>", sandbox: "allow-scripts",
              packedPolicy: "default-src 'none'" })
          } }
        ` }, module("visitor-router.mjs"), module("../guest-placement.mjs"), module("http-boundary.mjs"), module("seat-ledger.mjs")],
      }],
    }))
    const mf = boot()
    t.after(async () => { await mf.dispose(); await rm(root, { recursive: true, force: true }) })
    const ownerWorker = await mf.getWorker("authority"), visitorWorker = await mf.getWorker("visitor-fixture")
    const ownerCall = (route, init = {}) => ownerWorker.fetch(`${owner}${route}`, {
      ...init, headers: { ...authorization, ...init.headers },
    })
    const control = (route = "", init) => ownerCall(`/shares/${id}${route}`, init)
    const shareRelease = crypto.randomUUID()
    const published = await control("/release", { method: "PUT", body: "<!doctype html><p>author</p>",
      headers: { "Content-Type": "text/html", "If-None-Match": "*", "X-Unbound-Release": shareRelease,
        "X-Unbound-Allow-Comments": "true" } })
    assert.equal(published.status, 201)
    const { share } = await published.json()
    const manage = (expectedVersion, operation, extra = {}) => control("/manage", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ expectedVersion, operation, ...extra }),
    })
    const invite = await manage(share.version, "invite", { email: recipient, role: "comment" })
    assert.equal(invite.status, 202)
    let status
    for (let tries = 0; tries < 30; tries++) {
      const response = await visitorWorker.fetch(share.url + "__unbound/status")
      if (response.status === 200) { status = await response.json(); break }
      await wait(200)
    }
    assert.equal(status.commentWrites, 2)
    assert.equal(status.allowComments, true)
    const write = (body) => mf.dispatchFetch(share.url + "__unbound/comment-write", {
      method: "POST", headers: { "Content-Type": "application/json", Origin: visitor, "X-Unbound-CSRF": status.csrf },
      body: JSON.stringify(body),
    })
    const create = { operation: "create", operationID: crypto.randomUUID(), receipt: "ab".repeat(32),
      release: shareRelease, scope: status.scope, text: "first words" }
    const created = await write(create)
    assert.equal(created.status, 200, await created.clone().text())
    const createdBody = await created.json()
    assert.equal(createdBody.status, "current")
    assert.equal(createdBody.commentID, "1")
    assert.equal(createdBody.revision, 1)
    assert.equal(new Date(createdBody.createdAt).toISOString(), createdBody.createdAt)
    const listed = (await (await control("/comments")).json()).comments
    assert.equal(listed.length, 1)
    assert.equal(listed[0].message, "first words")
    const currentVersion = (await (await control()).json()).share.version
    const nextRelease = crypto.randomUUID()
    const republished = await control("/release", { method: "PUT", body: "<!doctype html><p>second</p>",
      headers: { "Content-Type": "text/html", "If-Match": `"${currentVersion}"`, "X-Unbound-Release": nextRelease } })
    assert.equal(republished.status, 200)
    const { share: updatedShare } = await republished.json()
    assert.notEqual(updatedShare.release, shareRelease)
    assert.equal(updatedShare.generation, share.generation)
    const oldCreate = await write({ ...create, operationID: crypto.randomUUID(), text: "old release create" })
    assert.equal(oldCreate.status, 409)
    assert.equal(oldCreate.headers.get("X-Unbound-Comment-Write"), null)
    assert.equal(await oldCreate.text(), "")
    const edit = { operation: "edit", operationID: crypto.randomUUID(), receipt: create.receipt,
      release: nextRelease, scope: status.scope, commentID: "1", expectedRevision: 1, text: "rewritten words" }
    const wrong = await write({ ...edit, receipt: "cd".repeat(32) })
    assert.equal(wrong.status, 404)
    assert.equal(wrong.headers.get("X-Unbound-Comment-Write"), "2")
    assert.equal(await wrong.text(), "")
    const missing = await write({ ...edit, commentID: "99" })
    assert.equal(missing.status, 404)
    assert.equal(missing.headers.get("X-Unbound-Comment-Write"), "2")
    assert.equal(await missing.text(), "")
    const edited = await write(edit)
    assert.equal(edited.status, 200)
    const editedBody = await edited.json()
    assert.deepEqual(editedBody, { status: "current", commentID: "1", revision: 2, createdAt: createdBody.createdAt })
    const afterEdit = (await (await control("/comments")).json()).comments
    assert.equal(afterEdit[0].message, "rewritten words")
    assert.equal(afterEdit[0].release, shareRelease)
    const replay = await write(edit)
    assert.equal(replay.status, 200)
    assert.deepEqual(await replay.json(), editedBody)
    const staleDelete = await write({ operation: "delete", operationID: crypto.randomUUID(), receipt: create.receipt,
      release: nextRelease, scope: status.scope, commentID: "1", expectedRevision: 1 })
    assert.equal(staleDelete.status, 409)
    assert.equal(staleDelete.headers.get("content-type"), "application/json")
    assert.equal(staleDelete.headers.get("X-Unbound-Comment-Write"), null)
    assert.deepEqual(await staleDelete.json(), { revision: 2 })
    const del = { operation: "delete", operationID: crypto.randomUUID(), receipt: create.receipt,
      release: shareRelease, scope: status.scope, commentID: "1", expectedRevision: 2 }
    const deleted = await write(del)
    assert.equal(deleted.status, 200)
    assert.deepEqual(await deleted.json(), { status: "deleted", commentID: "1", revision: 3 })
    assert.deepEqual((await (await control("/comments")).json()).comments, [])
    const exact = await ownerCall(`/shares/${id}/comments/1`,
      { method: "POST", headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ publicationID: share.generation, release: shareRelease }) })
    assert.deepEqual(await exact.json(), { status: "deleted" })
    const { events } = await (await ownerCall("/feedback/feed")).json()
    assert.deepEqual(events.map(({ kind }) => kind), ["created", "status", "status"])
    assert.equal((await manage((await (await control()).json()).share.version, "stop")).status, 200)
    const stopped = await write({ ...edit, operationID: crypto.randomUUID(), expectedRevision: 2 })
    assert.equal(stopped.status, 404)
    assert.equal(stopped.headers.get("X-Unbound-Comment-Write"), null)
    assert.equal(await stopped.text(), "")
  })
