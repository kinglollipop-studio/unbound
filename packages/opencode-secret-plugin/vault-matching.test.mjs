import assert from "node:assert/strict"
import test from "node:test"
import { belongs, openVault } from "./vault/onepassword.mjs"

const site = (url, autofillBehavior = "AnywhereOnWebsite") => ({ url, autofillBehavior })

for (const [name, website, origin, expected] of [
  ["matches a saved host with no scheme", site("accounts.example.test"), "https://accounts.example.test", true],
  ["matches a saved root to its child", site("example.test"), "https://accounts.example.test", true],
  ["matches a saved www URL to the root", site("https://www.example.test/login"), "https://example.test", true],
  ["matches a saved www URL to other children of the root", site("https://www.example.test/login"), "https://accounts.example.test", true],
  ["does not match a saved child to its sibling", site("accounts.example.test"), "https://billing.example.test", false],
  ["does not match a host with the saved root as a prefix", site("example.test"), "https://example.test.other.test", false],
  ["requires a dot boundary for child hosts", site("example.test"), "https://otherexample.test", false],
  ["honors Never on the exact host", site("example.test", "Never"), "https://example.test", false],
  ["honors ExactDomain on the exact host", site("www.example.test", "ExactDomain"), "https://www.example.test", true],
  ["honors ExactDomain without stripping www", site("www.example.test", "ExactDomain"), "https://example.test", false],
  ["honors ExactDomain on child hosts", site("example.test", "ExactDomain"), "https://accounts.example.test", false],
  ["matches a saved explicit HTTPS default port on standard HTTPS", site("https://example.test:0443/login"), "https://example.test", true],
  ["normalizes a destination HTTPS default port", site("example.test"), "https://example.test:443", true],
  ["matches an unspecified HTTPS port to a custom destination port", site("example.test"), "https://example.test:8443", true],
  ["does not treat a number in the URL path as a port", site("https://example.test/login:443"), "https://example.test:8443", true],
  ["requires an explicitly saved 443 even on child hosts", site("https://www.example.test:443"), "https://accounts.example.test:8443", false],
  ["requires an explicit 443 in a bare IPv6 host too", site("[::1]:443"), "https://[::1]:8443", false],
  ["does not mistake an IPv6 group for a port", site("https://[::443]"), "https://[::443]:8443", true],
  ["matches the same custom HTTPS port", site("https://example.test:08443"), "https://example.test:8443", true],
  ["does not match a custom saved port to the default port", site("https://example.test:8443"), "https://example.test", false],
  ["does not match two different custom HTTPS ports", site("https://example.test:8443"), "https://example.test:9443", false],
  ["does not fill a saved HTTPS login into HTTP", site("https://example.test"), "http://example.test", false],
  ["does not fill a bare saved host into HTTP", site("example.test"), "http://example.test", false],
  ["matches a saved HTTP login on its exact custom port", site("http://example.test:8443"), "http://example.test:8443", true],
  ["matches a saved HTTP login on its exact default port", site("http://example.test:080/login"), "http://example.test", true],
  ["does not match a saved HTTP login to a different port", site("http://example.test"), "http://example.test:8443", false],
  ["does not match a saved HTTP login to a subdomain", site("http://example.test"), "http://accounts.example.test", false],
  ["does not strip www on an HTTP destination", site("http://www.example.test"), "http://example.test", false],
  ["honors Never on an exact HTTP origin", site("http://example.test", "Never"), "http://example.test", false],
  ["upgrades legacy HTTP metadata to standard HTTPS", site("http://example.test"), "https://example.test", true],
  ["upgrades legacy HTTP metadata without an explicit port to HTTPS on a custom port", site("http://example.test"), "https://example.test:8443", true],
  ["upgrades legacy HTTP metadata on the same custom port", site("http://example.test:8443"), "https://example.test:8443", true],
  ["does not upgrade legacy HTTP metadata to another port", site("http://example.test:8443"), "https://example.test", false],
  ["does not ignore an explicitly saved 80 when upgrading to HTTPS", site("http://example.test:80"), "https://example.test", false],
  ["does not accept an opaque document origin", site("example.test"), "null", false],
]) test(name, () => assert.equal(belongs(website, origin), expected))

const login = (account, website, category = "Login") => ({
  id: account,
  category,
  websites: [website],
  fields: [{ id: "username", value: account }, { id: "password", value: `fixture-password-for-${account}` }],
})
const fixtureVault = (items) => openVault("fake-key", async () => ({
  vaults: { list: async () => [{ id: "fake-vault", title: "Fixture" }] },
  items: { list: async () => items, get: async (_, id) => items.find((item) => item.id === id) },
}))

test("a vault lookup returns the saved login on a custom HTTPS port when no port was saved", async () => {
  const vault = await fixtureVault([login("somebody", site("https://example.test"))])

  assert.deepEqual(await vault.find({ origin: "https://accounts.example.test:8443", kind: "password" }), {
    account: "somebody", value: "fixture-password-for-somebody",
  })
})

const appleRequest = { origin: "https://idmsa.apple.com", topOrigin: "https://www.icloud.com", kind: "password" }
const icloud = login("cloud-account", site("https://www.icloud.com"))
const apple = login("apple-account", site("https://idmsa.apple.com"))

test("an iCloud login matches the exact Apple sign-in frame only inside iCloud", async () => {
  const vault = await fixtureVault([icloud])
  const found = { account: "cloud-account", value: "fixture-password-for-cloud-account" }

  assert.deepEqual(await vault.find(appleRequest), found)
  assert.deepEqual(await vault.find({ ...appleRequest, topOrigin: "https://icloud.com" }), found)
  for (const topOrigin of [undefined, "https://elsewhere.test", "https://app.icloud.com", "https://icloud.com:8443", "http://www.icloud.com"]) {
    assert.deepEqual(await vault.find({ ...appleRequest, topOrigin }), { accounts: [] }, String(topOrigin))
  }
  for (const origin of ["https://idmsa.apple.com:8443", "https://other.apple.com", "http://idmsa.apple.com"]) {
    assert.deepEqual(await vault.find({ ...appleRequest, origin }), { accounts: [] }, origin)
  }
})

test("the iCloud alias honors the saved website's autofill behavior and explicit port", async () => {
  for (const website of [site("https://www.icloud.com", "ExactDomain"), site("https://www.icloud.com", "Never"), site("https://www.icloud.com:8443")]) {
    const vault = await fixtureVault([login("cloud-account", website)])

    assert.deepEqual(await vault.find(appleRequest), { accounts: [] })
  }
})

test("a direct Apple Login takes precedence even when an iCloud alias appears first", async () => {
  const vault = await fixtureVault([icloud, apple])

  assert.deepEqual(await vault.find(appleRequest), { account: "apple-account", value: "fixture-password-for-apple-account" })
})

test("an account filter cannot switch from direct Apple matches to an iCloud alias", async () => {
  const vault = await fixtureVault([icloud, apple])

  assert.deepEqual(await vault.find({ ...appleRequest, account: "cloud-account" }), { accounts: ["apple-account"] })
})

test("multiple direct Apple Logins keep their existing account selection without iCloud aliases", async () => {
  const other = login("another-account", site("https://apple.com"))
  const vault = await fixtureVault([icloud, apple, other])

  assert.deepEqual(await vault.find(appleRequest), { accounts: ["apple-account", "another-account"] })
  assert.deepEqual(await vault.find({ ...appleRequest, account: " ANOTHER-account " }), {
    account: "another-account", value: "fixture-password-for-another-account",
  })
})

test("a directly matching non-Login item does not suppress the iCloud alias", async () => {
  const vault = await fixtureVault([icloud, login("not-a-login", site("https://idmsa.apple.com"), "Password")])

  assert.deepEqual(await vault.find(appleRequest), { account: "cloud-account", value: "fixture-password-for-cloud-account" })
})

test("a direct Apple Login without a usable password still suppresses the iCloud alias", async () => {
  const vault = await fixtureVault([icloud, { ...apple, fields: [{ id: "username", value: "apple-account" }] }])

  assert.deepEqual(await vault.find(appleRequest), { accounts: [] })
})
