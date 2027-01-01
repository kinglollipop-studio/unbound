import assert from "node:assert/strict"
import test from "node:test"
import { codeFor, codeIn, mail, siteOf } from "./codes.mjs"

const site = siteOf(["https://sso.godaddy.com"])
const at = (origin, service) => siteOf([origin].flat(), service)
const vendor = at("https://login.vendor.example")
for (const [text, where, expected] of [
  ["Your GoDaddy verification code is 482913. Never share it.", site, "482913"],
  ["482913 is your GoDaddy verification code to update the DNS records on example[.]com.", site, "482913"],
  ["GoDaddy: 482-913 is your code. Questions? Call 5550100", site, "482913"],
  ["Go Daddy code:4829", site, "4829"],
  ["G-482913 is your Google verification code.", at("https://accounts.google.com"), "482913"],
  ["Bank of Example: your one-time passcode is 48291377", at("https://www.bankofexample.co.uk"), "48291377"],
  ["Your code is 482913\n\n@vendor.example #482913", vendor, "482913"],
  ["Use verification code 482913 for Microsoft authentication.", at("https://login.microsoftonline.com", "Microsoft"), "482913"],
  ["Your Acme code is 482913", at(["https://acme.okta.com", "https://www.acme.com"]), "482913"],
  // For another site, or one that only looks the same.
  ["Your Example Bank code is 482913", site, undefined],
  ["Your Example Vendor code is 482913\n@vendor.example #482913", at("https://vendor.example.other.example"), undefined],
  ["Your GoDaddy code is 482913", at("https://godaddy.evil.example"), undefined],
  ["Your GoDaddy code is 482913", at("https://evil.example", "GoDaddy"), undefined],
  ["Your Example Vendor code is 482913\n@other.example #482913", vendor, undefined],
  ["Your GoDaddy code is 482913", at("http://sso.godaddy.com"), undefined],
  ["Your code is 482913", at("https://10.0.0.5"), "482913"],
  ["Your X code is 482913", at("https://x.com"), "482913"],
  ["Next Bank code is 482913", at("https://x.com"), undefined],
]) test(`${JSON.stringify(text)} at ${where.hosts}`, () => assert.equal(codeFor({ text, isNew: true }, where), expected))

test("a text that names nobody counts only when it is new, and a mail never does", () => {
  const text = "Your verification code is 482913. Don't share it with anyone. It expires in 10 minutes."
  assert.equal(codeFor({ text, isNew: true }, site), "482913")
  assert.equal(codeFor({ text, isNew: false }, site), undefined)
  assert.equal(codeFor({ text, isNew: true, sender: "Example <no-reply@example.com>" }, site), undefined)
  assert.equal(codeFor({ text, isNew: true, sender: "No reply <no-reply@godaddy.com>" }, site), "482913")
})

for (const [text, expected] of [
  ["Sign in to Example\nYour code is\n\n  482 913  \n\nExpires in 10 minutes.\n© 2026 Example Inc, 1455 Market St, San Francisco, CA 94103", "482913"],
  ["Enter this code to continue:\nK7QX-M2PD\nExample, PO Box 12345", "K7QX-M2PD"],
  ["Your code: K7QX-M2PD", "K7QX-M2PD"],
  ["Your login code: 7H2K9Q. Or open https://example.com/verify/91827364", "7H2K9Q"],
  ["Verification code: 482913\nVerification code: 482913", "482913"],
  // Not a code, or not clear which.
  ["Your order 482913 has shipped", undefined],
  ["Use code 482913 or code 771204", undefined],
  ["Call +12025550100 to verify a $1500 payment", undefined],
  ["Your code is expired. Ask for a new code.", undefined],
  ["Verify your email: https://example.com/verify/91827364", undefined],
]) test(`the code in ${JSON.stringify(text)}`, () => assert.equal(codeIn(text), expected))

test("a code that a shortened mail cuts in half isn't used", async () => {
  const at = Math.floor(Date.now() / 1000)
  const mailed = { messageId: "one", sender: "Example <no-reply@example.com>", subject: "Your sign-in", messageTimestamp: new Date(at * 1000).toISOString().replace(".000", "") }
  let large = true
  let empty = 0
  const queries = []
  const execute = async ({ tools }) => {
    const results = tools.map(({ arguments: input }) => {
      queries.push(input.query)
      const messages = [{ ...mailed, messageText: !input.verbose ? "" : large ? "Your verification code is 1234" : "Your verification code is 123456", preview: { body: "Your verification code is 1234" } }]
      return { response: { successful: true, [input.verbose && large ? "data_preview" : "data"]: { messages: input.verbose && empty-- > 0 ? [] : messages } } }
    })
    return { output: { data: { results } } }
  }
  const site = siteOf(["https://example.com"])
  const find = async () => {
    const source = mail(execute)()
    const [found] = await source.look(at * 1000 - 5000, site)
    source.close()
    return codeFor(found, site)
  }
  assert.equal(await find(), undefined)
  assert.equal(queries[1], `in:anywhere after:${at - 2} before:${at + 2}`)
  large = false
  assert.equal(await find(), "123456")

  // Gmail may find nothing at first.
  const source = mail(execute)()
  empty = 1
  const look = async () => codeFor((await source.look(at * 1000 - 5000, site))[0], site)
  assert.equal(await look(), undefined)
  assert.equal(await look(), "123456")
  assert.equal(queries.at(-1), `in:anywhere after:${at - 30} before:${at + 30}`)
  source.close()
})
