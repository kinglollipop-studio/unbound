import assert from "node:assert/strict"
import test from "node:test"
import { pathToFileURL } from "node:url"
import { codeFor, siteOf } from "./codes.mjs"

// All text and codes are invented; URLs are only parsed, never opened. `card` means no automatic fill.
const code = "482913"
const card = undefined
const acme = "https://accounts.acme.test"
const shop = "https://shop.example.com"
const form = "https://login.example.net"
const apple = "https://idmsa.apple.com"
const icloud = "https://www.icloud.com"
const plain = `Your verification code is ${code}.`
const sms = { sender: "74454" }
const email = (sender) => ({ fromMail: true, sender })
const cases = [
  // name, form origin, message, expected value, optional destination/message fields
  ["parent footer on www", "https://www.example.net", `@example.net #${code}`, code],
  ["parent footer on sign-in subdomain", form, `@example.net #${code}`, code],
  ["exact footer on embedded form", form, `@login.example.net #${code}`, code, { top: shop }],
  ["parent footer on embedded form", form, `@example.net #${code}`, code, { top: shop }],
  ["outer-only footer on another site's form", form, `@example.com #${code}`, card, { top: shop }],
  ["sibling footer does not identify the form", form, `@mail.example.net #${code}`, card],
  ["public suffix is not a site", form, `@net #${code}`, card],
  ["country suffix is not a site", "https://login.example.co.uk", `@co.uk #${code}`, card],
  ["host merely begins with footer domain", "https://example.net.invalid", `@example.net #${code}`, card],
  ["two parent domains in Chrome SMS format", form, `@example.com #${code} @example.net`, code, { top: shop }],
  ["two parent domains in Safari SMS format", form, `@example.com #${code} %example.net`, code, { top: shop }],
  ["two parent domains in earlier SMS format", form, `@example.com @example.net #${code}`, code, { top: shop }],
  ["two-host text bound to the wrong frame", form, `@example.com #${code} @wrong.test`, card, { top: shop }],
  ["two-host text bound to the wrong top page", form, `@wrong.test #${code} @example.net`, card, { top: shop }],
  ["Apple HTTPS frame inside iCloud", apple, `@apple.com #${code} %apple.com`, code, { top: icloud }],
  ["Apple HTTPS frame inside Apple", apple, `@apple.com #${code} %apple.com`, code, { top: "https://account.apple.com" }],
  ["Apple footer inside unrelated embedder", apple, `@apple.com #${code} %apple.com`, card, { top: shop }],
  ["Apple footer cannot fill a different iCloud iframe", form, `@apple.com #${code} %apple.com`, card, { top: icloud }],
  ["parent mail sender on www", "https://www.example.net", plain, code, email("Example sign-in <no-reply@example.net>")],
  ["parent mail sender on a sign-in subdomain", form, plain, code, email("no-reply@example.net")],
  ["sibling sender under the same registered domain", "https://www.acme.com", plain, code, email("no-reply@mail.acme.com")],
  ["form mail sender on a subdomain in an embed", form, plain, code, { ...email("login@login.example.net"), top: shop }],
  ["outer mail sender does not identify the form", form, plain, card, { ...email("no-reply@example.com"), top: shop }],
  ["display name identifies the site when it uses an outside mail service", acme, plain, code, email("Acme <codes@elsewhere.test>")],
  ["brand added to the wrong sender's domain", acme, plain, card, email("no-reply@acme.elsewhere.test")],
  ["brand in brackets", acme, `[Acme] ${plain}`, code, sms],
  ["brand in a welcome sentence", acme, `Welcome to Acme! ${plain}`, code, sms],
  ["brand after the sign-in instruction", acme, `Use ${code} to sign in to Acme.`, code, sms],
  ["brand after the code", acme, `${code} is your verification code for your Acme account.`, code, sms],
  ["word added to a brand", "https://secure.chase.com", `Your Chase Online code is ${code}.`, code, sms],
  ["spaced brand inferred from the site with a longer caller label", "https://wellsfargo.com", `Your Wells Fargo code is ${code}.`, code, { ...sms, service: "Wells Fargo Online" }],
  ["punctuation in the brand inferred from the site", "https://wellsfargo.com", `Your Wells-Fargo code is ${code}.`, code, sms],
  ["short brand as a whole word", "https://www.ups.com", `Your UPS verification code is ${code}.`, code, sms],
  ["short brand inside another word", "https://www.ups.com", `Your Upstart code is ${code}.`, card, sms],
  ["Microsoft account domain", "https://account.microsoft.com", `Your Microsoft account code is ${code}.`, code, sms],
  ["Microsoft Online domain when the caller names Microsoft", "https://login.microsoftonline.com", `Use verification code ${code} for Microsoft authentication.`, code, { ...sms, service: "Microsoft" }],
  ["Microsoft Online domain without a useful service label", "https://login.microsoftonline.com", `Use verification code ${code} for Microsoft authentication.`, code, { ...sms, service: "Work account" }],
  ["Microsoft sender for its Online sign-in without a useful service label", "https://login.microsoftonline.com", plain, code, { ...email("no-reply@microsoft.com"), service: "Work account" }],
  ["brand in a link alone is not a match", acme, `${plain} Visit https://acme.test/help`, card, sms],
  ["right brand in an unrelated service's message", acme, `Your Northwind code is ${code}. Read about Acme sign-in.`, card, sms],
  ["single generic fresh text in top document", acme, plain, code, sms],
  ["generic text from a known unrelated mailbox", acme, plain, card, { sender: "codes@elsewhere.test" }],
  ["generic text in a different site's frame", form, plain, card, { ...sms, top: shop }],
  ["generic text in a same-origin frame", acme, `Your code is ${code}.`, code, sms],
  ["generic text outside the fresh window", acme, plain, card, { ...sms, isNew: false }],
  ["different codes in one text", acme, `Use code ${code} or code 839501.`, card, sms],
  ["different action and verification codes in one text", acme, `Your Acme verification code is ${code}. Use 839501 to verify.`, card, sms],
  ["HTTPS form on a custom port, hostname-bound text", `${acme}:8443`, `@acme.test #${code}`, card],
  ["HTTP loopback, but not a vault code", "http://localhost:8090", `@localhost #${code}`, card],
]

for (const [name, origin, text, expected, options = {}] of cases) {
  test(name, () => {
    const { top = origin, isNew = true, fromMail, sender, service = "" } = options
    const site = siteOf(origin, service, top)
    assert.equal(codeFor({ text, isNew, fromMail, sender }, site), expected)
  })
}

// Optional read-only comparison with actual 0.1.13. Its Messages reader discarded sender, and its server
// browser gave the surrounding page's address to the matcher. Don't make regular tests depend on a deployment.
if (process.env.SECRET_BASELINE) {
  test("compare the same cases with installed 0.1.13", async (t) => {
    const legacy = await import(pathToFileURL(process.env.SECRET_BASELINE).href)
    let count = 0
    for (const [name, origin, text, expected, options = {}] of cases) {
      const { top = origin, isNew = true, fromMail, sender, service = "" } = options
      const before = legacy.codeFor({ text, isNew, sender: fromMail ? sender : undefined }, legacy.siteOf([origin, top], service))
      if (before !== expected) {
        count++
        t.diagnostic(`${name}: ${before ? "fill" : "card"} → ${expected ? "fill" : "card"}`)
      }
    }
    t.diagnostic(`${count} differences across ${cases.length} cases`)
  })
}
