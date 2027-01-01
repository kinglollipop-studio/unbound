import assert from "node:assert/strict"
import { chmod, mkdtemp, rm, symlink, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { test } from "node:test"
import * as control from "./owner-connection.mjs"

const settings = {
  ownerOrigin: "https://owner.example.invalid",
  visitorOrigin: "https://share.example.invalid",
  ownerToken: "op".repeat(32),
  authorityID: "f2cfa57a-6410-4da7-aa2e-e90d36faff01",
}
const id = "a".repeat(64)
const release = "3ad42978-ee84-40dd-9dba-fe635d24d11a"
const url = settings.visitorOrigin + "/s/" + release + "/"

test("only the fixed owner origin gets the owner token and exact expiry precondition", async () => {
  const calls = []
  const api = control.namedAuthority(settings, async (requestURL, req) => {
    calls.push([requestURL.href, req])
    return Response.json({share: {id, generation: release, stopped: false, url,
      version: release, release, allowComments: false, recipients: []}})
  })
  await api("publish", id, { entry: "index.html", release, html: "<h1>Test</h1>" })
  await api("publish", id, { entry: "index.html", release, html: "<h1>Update</h1>", expectedVersion: release })
  assert.equal(calls[0][0], settings.ownerOrigin + "/shares/" + id + "/release")
  const [, request] = calls[0]
  assert.equal(request.redirect, "error")
  assert.equal(request.method, "PUT")
  assert.equal(request.headers.Authorization, "Bearer " + settings.ownerToken)
  assert.equal(request.headers["If-None-Match"], "*")
  assert.equal(request.headers["X-Unbound-Release"], release)
  assert.equal(request.body, "<h1>Test</h1>")
  assert.equal(calls[1][1].headers["If-Match"], '"' + release + '"')
  assert.equal(calls[1][1].headers["If-None-Match"], undefined)
})

test("never forwards an unverified address or names from a failed owner response", async () => {
  const share = { id: release, url, version: release, release, allowComments: false, recipients: [] }
  const wire = { ...share, id, generation: release, stopped: false }
  const clean = control.namedAuthority(settings, async () => Response.json({ share: wire }))
  assert.deepEqual(await clean("state", id), { share })
  const otherHost = control.namedAuthority(settings, async () => Response.json({ share: { ...wire, url: "https://other.example.invalid/s/a/" } }))
  await assert.rejects(otherHost("state", id), /verify/i)
  const ambiguous = control.namedAuthority(settings, async () => Response.json({ missing: true }))
  await assert.rejects(ambiguous("state", id), /verify/i)
  const denied = control.namedAuthority(settings, async () => new Response("operator secret in error body", { status: 503 }))
  await assert.rejects(denied("state", id), (error) => /verify/i.test(error.message) && !error.message.includes("secret"))
})

test("a 404 is absence only with a structured readback, and a retired link never has a URL", async () => {
  const missing = control.namedAuthority(settings, async () => Response.json({}, { status: 404 }))
  assert.deepEqual(await missing("state", id), {})
  assert.deepEqual(await missing("comments", id), { comments: [] })
  await assert.rejects(missing("manage", id, { operation: "stop" }), /verify/i)
  const unreachable = control.namedAuthority(settings, async () => new Response(null, { status: 404 }))
  await assert.rejects(unreachable("state", id), /verify/i)
  const share = { id, generation: release, version: release, release, stopped: true, allowComments: false, recipients: [] }
  const retired = control.namedAuthority(settings, async () => Response.json({ share }))
  assert.deepEqual(await retired("state", id), { stoppedVersion: release })
  const leakedURL = control.namedAuthority(settings, async () => Response.json({ share: { ...share, url } }))
  await assert.rejects(leakedURL("state", id), /verify/i)
})

test("only an exact seat-cap refusal explains why removing a person does not free a place", async () => {
  const manage = { operation: "invite", email: "person@example.org", expectedVersion: release }
  const capped = control.namedAuthority(settings, async () => Response.json({ error: "cap" }, { status: 429 }))
  await assert.rejects(capped("manage", id, manage), { message:
    "You’ve reached the 40-person limit across all artifacts. Removing someone ends their access, but doesn’t free a place right now." })
  const limited = control.namedAuthority(settings, async () => new Response("Rate limit", { status: 429 }))
  await assert.rejects(limited("manage", id, manage), /verify/i)
})

test("only an explicit exact owner response proves deletion", async () => {
  const target = { id: "7", publicationID: crypto.randomUUID(), release }
  for (const response of [new Response(null, { status: 404 }),
    Response.json({ status: "deleted" }, { status: 503 }),
    Response.json({ status: "deleted", comment: null }),
    Response.json({ status: "current", comment: { id: target.id, generation: target.publicationID, release: target.publicationID } })]) {
    const read = control.namedAuthority(settings, async () => response)
    await assert.rejects(read("readVisitorComment", id, target), /verify/i)
  }
})

test("manual seat administration uses only the private owner origin and never retries an unconfirmed release", async () => {
  const seat = { email: "person@example.org", token: release }
  const calls = []
  const admin = control.namedOwnerAdministration(settings, async (url, request) => {
    calls.push({ url: url.href, request })
    return request.method === "GET" ? Response.json({ seats: [seat] }) : new Response("private error", { status: 503 })
  })
  assert.deepEqual(await admin.held(), [seat])
  await assert.rejects(admin.release({ ...seat, confirmed: false }), /verify/i)
  await assert.rejects(admin.release({ ...seat, confirmed: true }), /verify/i)
  assert.deepEqual(calls.map(({ url, request }) => [url, request.method, request.redirect, request.headers.Authorization]), [
    [settings.ownerOrigin + "/seats/held", "GET", "error", "Bearer " + settings.ownerToken],
    [settings.ownerOrigin + "/seats/release", "POST", "error", "Bearer " + settings.ownerToken],
  ])
  assert.deepEqual(JSON.parse(calls[1].request.body), { ...seat, confirmed: true })
})

test("only an absolute private, owned regular file can configure named sharing", async (t) => {
  const dir = await mkdtemp(join(tmpdir(), "named-connection-"))
  t.after(() => rm(dir, { recursive: true, force: true }))
  const good = join(dir, "owner.json")
  await writeFile(good, JSON.stringify(settings), { mode: 0o600 })
  assert.deepEqual(await control.readNamedFile(good), settings)
  const redirect = join(dir, "redirect.json")
  await symlink(good, redirect)
  assert.equal(await control.readNamedFile(redirect), undefined)
  assert.equal(await control.readNamedFile("owner.json"), undefined)
  const world = join(dir, "world.json")
  await writeFile(world, JSON.stringify(settings), { mode: 0o644 })
  await chmod(world, 0o644)
  assert.equal(await control.readNamedFile(world), undefined)
  const wrong = join(dir, "wrong.json")
  await writeFile(wrong, JSON.stringify({ ...settings, visitorOrigin: settings.ownerOrigin }), { mode: 0o600 })
  assert.equal(await control.readNamedFile(wrong), undefined)
})
