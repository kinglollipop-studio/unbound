import assert from "node:assert/strict"
import { mkdtemp, readFile, rm, stat, symlink, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { test } from "node:test"
import { ownerEnrollment, parseOwner, readOwner, saveOwner } from "./pin-setup.mjs"

const origin = "http://127.0.0.1:1234"
const path = "/fixture"
const from = "+12025550123"
const pin = "01357924"

function page(fields, headers = {}) {
  return new Request(origin + path, fields && {
    method: "POST",
    headers: { origin, ...headers },
    body: new URLSearchParams(fields),
  })
}

test("private enrollment collects the mobile first and saves both only after the PIN", async (t) => {
  const dir = await mkdtemp(join(tmpdir(), "phone-owner-test-"))
  t.after(() => rm(dir, { recursive: true }))
  let saved = 0
  const view = ownerEnrollment({ path, origin, async save(owner) {
    await saveOwner(dir, owner)
    saved++
  } })
  const form = await view(page())
  assert.equal(form.headers.get("cache-control"), "no-store")
  assert.equal(form.headers.get("referrer-policy"), "same-origin")
  assert.match(await form.text(), /type="password" name="mobile"/)
  assert.equal((await view(page({ pin, confirm: pin }))).status, 400)
  assert.equal((await view(page({ mobile: from }, { origin: "http://foreign.invalid" }))).status, 403)
  const next = await view(page({ mobile: from }))
  assert.equal(next.status, 200)
  const pinForm = await next.text()
  assert.match(pinForm, /type="password" name="pin"/)
  assert.ok(!pinForm.includes(from))
  assert.equal(saved, 0)
  assert.equal((await view(page({ pin, confirm: "short" }))).status, 400)
  const done = await view(page({ pin, confirm: pin }))
  assert.equal(done.status, 200)
  const result = await done.text()
  assert.ok(!result.includes(from) && !result.includes(pin))
  assert.equal(saved, 1)
  assert.equal((await stat(join(dir, "owner.json"))).mode & 0o777, 0o600)
  assert.deepEqual(await readOwner(dir), { from, pin })
  await assert.rejects(saveOwner(dir, { from, pin }), /EEXIST/)
  assert.equal((await view(page())).status, 404)
})

test("only mobile and PIN fields are read from the private service credential", () => {
  assert.deepEqual(parseOwner(JSON.stringify({ from, pin })), { from, pin })
  for (const value of ["not json", "null", JSON.stringify({ from, pin: "short" }), JSON.stringify({ from, pin, providerKey: "dummy" })]) {
    assert.throws(() => parseOwner(value), { message: "Invalid owner configuration." })
  }
})

test("an invalid, missing or linked owner record is never treated as enrolled", async (t) => {
  const dir = await mkdtemp(join(tmpdir(), "phone-owner-test-"))
  t.after(() => rm(dir, { recursive: true }))
  await assert.rejects(readOwner(dir), /ENOENT/)
  await assert.rejects(saveOwner(dir, { from, pin: "12345" }), /Invalid/)
  await assert.rejects(saveOwner(dir, { from: "not-a-number", pin }), /Invalid/)
  await assert.rejects(readFile(join(dir, "owner.json")), /ENOENT/)
  await writeFile(join(dir, "other"), JSON.stringify({ from, pin }), { mode: 0o600 })
  await symlink("other", join(dir, "owner.json"))
  await assert.rejects(readOwner(dir), /ELOOP/)
})
