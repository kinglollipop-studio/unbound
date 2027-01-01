import assert from "node:assert/strict"
import { createHash } from "node:crypto"
import { mkdtemp, rm } from "node:fs/promises"
import { dirname, join } from "node:path"
import { setTimeout as after } from "node:timers/promises"
import { fileURLToPath, pathToFileURL } from "node:url"
import { test } from "node:test"
import { bundleDigest } from "../publish-intent.mjs"
import { namedAuthority } from "./owner-connection.mjs"
import { packNamed } from "./pack.mjs"
import { namedMethods } from "./producer.mjs"
import { injectWorkspace } from "./workspace.mjs"

const deps = process.env.PUBLIC_LINK_TEST_DEPS
const here = fileURLToPath(new URL(".", import.meta.url))
const ownerOrigin = "https://named-owner.example.org", visitorOrigin = "https://named-visitor.example.org"
const account = "a".repeat(32), worker = "b".repeat(32), audience = "c".repeat(64)
const app = "11111111-1111-1111-1111-111111111111", policy = "22222222-2222-2222-2222-222222222222"
const otp = "33333333-3333-3333-3333-333333333333", namespace = "44444444-4444-4444-4444-444444444444"
const ownerToken = "named-only-fixture-test-token-1234567890abcdefgh"
const bootstrap = "owner@example.org", recipient = "invited@example.org"
const artifactID = "art_local_roundtrip", directory = "/tmp/opencode/local-proof", entry = "index.html"
const filename = type => ({ type: "ESModule", path: join(here, type + ".mjs") })
const moduleNames = (...files) => files.map(filename)

test("reviewed stock-shaped snapshot reaches only the invited Worker session and remains retired after Stop",
  { skip: !deps && "set PUBLIC_LINK_TEST_DEPS to run local workerd" }, async (t) => {
    const { Miniflare, convertV4MiniflareOptions } = await import(pathToFileURL(join(deps, "miniflare/dist/src/index.js")))
    const root = await mkdtemp("/tmp/opencode/named-joined.")
    const policyName = "Named local proof"
    let include = [{ email: { email: bootstrap } }]
    const runtime = new Miniflare(convertV4MiniflareOptions({
      host: "127.0.0.1", port: 0, cf: false, telemetry: { enabled: false }, resourcePersistencePath: root,
      workers: [{
        name: "authority", compatibilityDate: "2026-12-29", modulesRoot: dirname(here),
        modules: moduleNames("authority-worker", "owner-gateway", "http-boundary", "authority", "feedback", "seat-ledger", "cloudflare-access")
          .concat(filename("../guest-comment-write")),
        bindings: {
          NAMED_OWNER_ORIGIN: ownerOrigin, NAMED_VISITOR_ORIGIN: visitorOrigin, NAMED_OWNER_BEARER: ownerToken,
          NAMED_ACCESS_ACCOUNT: account, NAMED_ACCESS_APP: app, NAMED_ACCESS_POLICY: policy, NAMED_ACCESS_POLICY_NAME: policyName,
          NAMED_ACCESS_AUDIENCE: audience, NAMED_ACCESS_OTP_ID: otp, NAMED_VISITOR_WORKER_ID: worker, NAMED_BOOTSTRAP_EMAIL: bootstrap,
          NAMED_ACCESS_APP_READ_TOKEN: "app-read-fixture", NAMED_ACCESS_POLICY_ADMIN_TOKEN: "policy-update-fixture",
        },
        durableObjects: { NAMED_SHARES: { className: "NamedShareAuthority", useSQLite: true } },
        outboundService: async (request) => {
          const url = new URL(request.url), path = url.pathname
          assert.equal(url.origin, "https://api.cloudflare.com")
          assert.ok(path.startsWith(`/client/v4/accounts/${account}/access/`))
          if (request.method === "PUT") include = (await request.json()).include
          const reusable = { id: policy, name: policyName, include, decision: "allow", require: [], exclude: [],
            app_count: 1, reusable: true, account_id: account }
          if (path.endsWith(`/apps/${app}`)) return Response.json({ success: true, errors: [], result: {
            id: app, aud: audience, type: "self_hosted", destinations: [{ type: "worker", worker_id: worker }],
            allowed_idps: [otp], app_launcher_visible: false, http_only_cookie_attribute: true,
          } })
          if (path.endsWith(`/apps/${app}/policies`)) return Response.json({ success: true, errors: [],
            result: [reusable], result_info: { page: 1, per_page: 100, count: 1, total_count: 1 } })
          return Response.json({ success: true, errors: [], result: reusable })
        },
      }, {
        name: "visitor-test", compatibilityDate: "2026-12-29", routes: ["named-visitor.example.org/*"],
        serviceBindings: { NAMED_VISITOR_AUTHORITY: { name: "authority", entrypoint: "NamedVisitorAuthority" } },
        bindings: { NAMED_VISITOR_ORIGIN: visitorOrigin, NAMED_ACCESS_AUDIENCE: audience, NAMED_WORKSPACE_KEY: namespace },
        modulesRoot: dirname(here),
        modules: [{ type: "ESModule", path: join(here, "visitor-test-entry.mjs"), contents: `
          import { visitorRequest } from "./visitor-router.mjs"
          import { namedShell } from "./visitor-shell.mjs"
          import { namedSandbox, packedPolicy } from "./workspace.mjs"
          export default { fetch(request, env) {
            const email = request.headers.get("X-Local-Fixture-Identity")
            const context = email ? { access: { aud: env.NAMED_ACCESS_AUDIENCE, getIdentity: () => ({ email }) } } : {}
            return visitorRequest(request, env, context, { render: namedShell, sandbox: namedSandbox, packedPolicy })
          } }
        ` }, ...moduleNames("visitor-router", "visitor-shell", "workspace", "http-boundary", "seat-ledger"), filename("../guest-composer"), filename("../guest-comment-store"), filename("../guest-placement")],
      }],
    }))
    t.after(async () => { await runtime.dispose(); await rm(root, { recursive: true, force: true }) })
    const gateway = await runtime.getWorker("authority"), visitors = await runtime.getWorker("visitor-test")
    const authority = namedAuthority({ ownerOrigin, visitorOrigin, ownerToken, authorityID: namespace },
      (url, init) => gateway.fetch(url, init))
    const data = { info: { id: artifactID, provider: "local", visibility: "local", time: { updated: 10 },
      entry, sessionID: "ses_local_fixture" }, omitted: {},
    files: { [entry]: '<!doctype html><h1>Invented</h1><script src="extra.js"></script>', "extra.js": 'document.title = "Invented file"' } }
    const files = Object.fromEntries(Object.entries(data.files).map(([path, source]) => [path, Buffer.from(source)]))
    const native = Object.assign(async () => ({ data: structuredClone(data), location: { directory } }), {
      files: async () => files,
      revision: async () => ({ artifactID, found: true, revision: 1, meta: { entry, serverUpdatedTime: 10 },
        fileManifest: Object.fromEntries(Object.entries(files).map(([path, bytes]) =>
          [path, { sha256: createHash("sha256").update(bytes).digest("hex") }])) }),
    })
    const receipts = new Map()
    const receiptFor = async ({ release, entry, artifactID, shareKey }) => {
      const row = receipts.get(release)
      if (row?.artifactID === artifactID && row.shareKey === shareKey && row.entry === entry) return row
    }
    const rpc = namedMethods({ directory, namespace, native, authority,
      recordRelease: async (row) => receipts.set(row.release, row),
      confirmRelease: async ({ release, generation }) => {
        const row = receipts.get(release)
        if (!row) return false
        row.generation = generation
        return true
      }, receiptFor,
      alertDestination: async (input) => input.pushID === alerted?.pushID ? alerted.found : undefined,
      commentDestination: async (query) => {
        const author = (await receiptFor(query))?.sourceSessionID
        return author ? { sessionID: author, sourceSessionID: author } : undefined
      },
      pack: async (path, input) => injectWorkspace(await packNamed(path, input)) })
    let alerted
    const read = () => rpc.namedLinkState({ artifactID })
    const source = { artifactID, sourceUpdatedAt: 10, sourceDigest: bundleDigest(entry, files), sourceVersion: 1 }
    const view = (url, email, init) => visitors.fetch(url, {
      ...init, headers: { ...(email ? { "X-Local-Fixture-Identity": email } : {}), ...init?.headers },
    })
    const manage = (share, operation, fields = {}) =>
      rpc.manageNamedLink({ artifactID, expectedVersion: share.version, operation, ...fields })

    assert.deepEqual(await read(), {})
    const { share } = await rpc.publishNamedLink(source)
    const doc = share.url + "document/" + share.release
    assert.equal((await view(doc)).status, 401)
    assert.equal((await view(doc, "other@example.org")).status, 404)
    assert.equal((await view(share.url, bootstrap)).status, 200)
    let { share: current } = await manage(share, "invite", { email: recipient })
    assert.equal(current.recipients[0].state, "pending")
    assert.equal((await view(doc, recipient)).status, 503)
    assert.equal((await view(doc, recipient, { headers: { "Sec-Fetch-Dest": "iframe" } })).status, 503)
    const limit = Date.now() + 10_000
    while (current.recipients[0].state === "pending" && Date.now() < limit) {
      await after(200)
      current = (await read()).share
    }
    assert.equal(current.recipients[0].state, "active")
    const result = await view(doc, recipient)
    assert.equal(result.status, 200)
    assert.match(result.headers.get("Cache-Control"), /\bno-store\b/)
    const sandbox = result.headers.get("Content-Security-Policy")
    assert.match(sandbox, /\bsandbox\b/)
    assert.doesNotMatch(sandbox, /\ballow-same-origin\b|\ballow-popups\b/)
    assert.match(await result.text(), /Invented file/)
    assert.equal((await view(share.url + "extra.js", recipient)).status, 404)

    current = (await manage(current, "role", { email: recipient, role: "comment", scope: current.recipients[0].scope })).share
    current = (await manage(current, "comments", { allowComments: true })).share
    const status = await (await view(share.url + "__unbound/status", recipient)).json()
    const anchor = { x: .25, y: .3, width: 390, height: 844, label: "Intro",
      path: "1/0/2:button", dx: .25, dy: .5, signature: "467c63afad7a5783" }
    assert.equal((await runtime.dispatchFetch(share.url + "__unbound/comment", {
      method: "POST", headers: { Origin: visitorOrigin, "Content-Type": "application/json",
        "X-Local-Fixture-Identity": recipient, "X-Unbound-CSRF": status.csrf },
      body: JSON.stringify({ text: "Pinned from the invited browser", scope: status.scope, release: status.release,
        idempotencyKey: "pin-one", anchor }),
    })).status, 204)
    const listed = (await rpc.namedLinkComments({ artifactID })).comments
    assert.equal(listed.length, 1)
    const [comment] = listed
    assert.equal(comment.verifiedEmail, recipient)
    assert.equal(comment.version, 1)
    assert.equal(comment.release, share.release)
    assert.deepEqual(comment.anchor, anchor)
    assert.equal(comment.state, "open")
    const key = { artifactID, publicationID: comment.publicationID, release: comment.release, commentID: comment.id }
    assert.deepEqual(await rpc.resolveVisitorCommentDestination(key), {
      sessionID: "ses_local_fixture", sourceSessionID: "ses_local_fixture",
    })
    await assert.rejects(rpc.resolveVisitorCommentDestination({ ...key, release: crypto.randomUUID() }), /verify/i)
    const tap = { pushID: "unbound.named-links:fixture:1", sessionID: "ses_local_fixture" }
    const found = { directory, artifactID, sourceSessionID: "ses_local_fixture", release: comment.release,
      generation: comment.publicationID, commentID: comment.id }
    alerted = { pushID: tap.pushID, found }
    const opened = { ...tap, artifactID, directory, sourceSessionID: "ses_local_fixture" }
    const { version, ...retained } = comment
    assert.deepEqual(await rpc.resolveVisitorAlert(tap), { ...opened, comment: retained })
    assert.deepEqual(await rpc.resolveVisitorAlert({ ...tap, pushID: tap.pushID + "0" }), {})
    alerted = { pushID: tap.pushID, found: { ...found, release: crypto.randomUUID() } }
    assert.deepEqual(await rpc.resolveVisitorAlert(tap), opened)
    alerted = { pushID: tap.pushID, found }
    const done = { ...key, expectedState: "open", state: "done" }
    assert.equal((await rpc.setVisitorCommentState(done)).comment.state, "done")
    await assert.rejects(rpc.setVisitorCommentState(done), /changed/i)

    const { share: removed } = await manage(current, "remove", { email: recipient, scope: current.recipients[0].scope })
    assert.equal((await view(doc, recipient)).status, 404)
    const stopped = await manage(removed, "stop")
    assert.equal((await view(doc, bootstrap)).status, 404)
    assert.equal((await rpc.namedLinkComments({ artifactID })).comments[0].state, "done")
    assert.equal((await rpc.resolveVisitorAlert(tap)).comment.text, "Pinned from the invited browser")
    assert.deepEqual(await read(), stopped)
    await assert.rejects(rpc.publishNamedLink(source), /changed/)
    const reopened = (await rpc.publishNamedLink({ ...source, expectedVersion: stopped.stoppedVersion })).share
    assert.notEqual(reopened.url, share.url)
    assert.equal(reopened.allowComments, false)
    assert.deepEqual(reopened.recipients, [])
    assert.equal((await view(share.url, bootstrap)).status, 404)
  })
