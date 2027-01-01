import assert from "node:assert/strict"
import test from "node:test"
import { setTimeout as sleep } from "node:timers/promises"
import { codeFor, codeIn, mail, searchCodes, siteOf, texts } from "./codes.mjs"

const site = siteOf("https://sso.godaddy.com")
const at = siteOf
const vendor = at("https://login.vendor.example")
for (const [text, where, expected] of [
  ["Your GoDaddy verification code is 482913. Never share it.", site, "482913"],
  ["482913 is your GoDaddy verification code to update the DNS records on example[.]com.", site, "482913"],
  ["GoDaddy: 482-913 is your code. Questions? Call 5550100", site, "482913"],
  ["Go Daddy code:4829", site, "4829"],
  ["Your Apple Account code is: 482913", at("https://idmsa.apple.com"), "482913"],
  ["Your Twilio code is 482913", at("https://login.twilio.com"), "482913"],
  ["Your code for Twilio is 482913", at("https://login.twilio.com"), "482913"],
  ["Your code is 482913.\n– Twilio", at("https://login.twilio.com"), "482913"],
  ["Your Northwind code is 482913", at("https://login.northwind.example"), "482913"],
  ["Your Northwind Bank code is 482913", at("https://www.northwindbank.github.io"), "482913"],
  ["Your Git Hub code is 482913", at("https://www.northwindbank.github.io"), undefined],
  ["G-482913 is your Google verification code.", at("https://accounts.google.com"), "482913"],
  ["login.bankofexample.co.uk: your one-time passcode is 48291377", at("https://login.bankofexample.co.uk"), "48291377"],
  ["Your code is 482913\n\n@vendor.example #482913", vendor, "482913"],
  ["Use verification code 482913 for Microsoft authentication.", at("https://login.microsoftonline.com", "Microsoft"), "482913"],
  ["Your Acme code is 482913", at("https://acme.okta.com", "Acme", "https://www.acme.com"), undefined],
  // For another site, or one that only looks the same.
  ["Your Example Bank code is 482913", site, undefined],
  ["Your Example Vendor code is 482913\n@vendor.example #482913", at("https://vendor.example.other.example"), undefined],
  ["Your GoDaddy code is 482913", at("https://godaddy.evil.example"), undefined],
  ["Your GoDaddy code is 482913", at("https://evil.example", "GoDaddy"), undefined],
  ["Your Example Vendor code is 482913\n@other.example #482913", vendor, undefined],
  ["Your GoDaddy code is 482913", at("http://sso.godaddy.com"), undefined],
  ["Your code is 482913", at("https://10.0.0.5"), undefined],
  ["Your X code is 482913", at("https://x.com"), "482913"],
  ["Next Bank code is 482913", at("https://x.com"), undefined],
  ["Your Apple Account code is: 482913", at("https://apple.example"), undefined],
  ["Your NotApple Account code is: 482913", at("https://idmsa.apple.com"), undefined],
  ["Your code is: 482913. Visit https://apple.com/help", at("https://idmsa.apple.com"), undefined],
  ["Your Apple Pay code is: 482913", at("https://apple-pay.example", "Apple Pay"), undefined],
]) test(`${JSON.stringify(text)} at ${where.hosts}`, () => assert.equal(codeFor({ text, isNew: true }, where), expected))

const embedded = at("https://login.example.net", "", "https://shop.example.com")
for (const [footer, expected] of [
  ["@login.example.net #482913", "482913"],
  ["@shop.example.com #482913", undefined],
  ["@example.net #482913", "482913"],
  ["@shop.example.com @login.example.net #482913", "482913"],
  ["@shop.example.com #482913 @login.example.net", "482913"],
  ["@shop.example.com #482913 %login.example.net", "482913"],
  ["@shop.example.com #482913 @unrelated.example.net", undefined],
  ["@shop.example.com @unrelated.example.net #482913", undefined],
  ["@unrelated.example.com @login.example.net #482913", undefined],
  ["@login.example.net @shop.example.com #482913", undefined],
  ["@shop.example.com @login.example.net #482913 extra", undefined],
  ["@shop.example.com:443 @login.example.net #482913", undefined],
]) test(`binds ${footer} only to the specified form and top host`, () => {
  assert.equal(codeFor({ text: `Your login.example.net code is 482913\n${footer}` }, embedded), expected)
})

test("the browser passes the form origin as a string and the top origin separately", () => {
  const text = "@shop.example.com @login.example.net #482913"
  const destination = siteOf("https://login.example.net", "", "https://shop.example.com")
  assert.equal(codeFor({ text }, destination), "482913")
})

test("the top host contributes no other sender or body evidence", () => {
  const destination = at("https://login.example.net", "Apple", "https://idmsa.apple.com")
  assert.equal(codeFor({ text: "Your Apple Account code is 482913" }, destination), undefined)
  assert.equal(codeFor({ text: "Your code is 482913", sender: "noreply@apple.com" }, destination), undefined)
})

test("a delegated mail must name both the protected app and the exact hosted sign-in", () => {
  const issuer = "https://tenant.cloudflareaccess.com"
  const app = "private.example.test"
  const path = `/cdn-cgi/access/verify-code/${app}`
  const message = {
    text: `Your Cloudflare Access login code\nUse this code for ${app}.\n\n${"4".repeat(6)}\n\n${issuer}/`,
    sender: "Cloudflare Access <no-reply@notify.cloudflare.com>", fromMail: true,
  }
  const form = at(issuer, "Cloudflare Access", issuer, path)
  assert.equal(codeFor(message, form), "4".repeat(6))
  for (const wrong of [
    { ...message, text: message.text.replace(app, "another.example.test") },
    { ...message, text: message.text.replace(issuer, "https://sibling.cloudflareaccess.com") },
    { ...message, text: message.text.replace(issuer, `${issuer}.example.test`) },
    { ...message, sender: "Cloudflare Access <no-reply@example.test>" },
    { ...message, fromMail: false },
  ]) assert.equal(codeFor(wrong, form), undefined)
  assert.equal(codeFor(message, at(issuer, "", issuer, "/unrelated/" + app)), undefined)
  assert.equal(codeFor(message, at("https://fake.example.test", "", issuer, path)), undefined)
})

test("code lookup recovers after the source fails twice", async () => {
  const started = Date.now()
  let attempts = 0
  const source = () => ({
    pause: 1,
    look: async () => {
      if (++attempts <= 2) throw new Error("temporary source failure")
      return [{ at: started, text: "Your verification code is " + "4".repeat(6) + "." }]
    },
    close() {},
  })
  const search = searchCodes([source], at("https://sms.example.test", "", "https://sms.example.test"), {
    since: started - 1000, started, used: new Map(),
  })
  try {
    assert.equal((await search.next(AbortSignal.timeout(250)))?.code, "4".repeat(6))
  } finally { search.close() }
})

test("a reader that never answers does not block the other source", async (t) => {
  const timeout = AbortSignal.timeout.bind(AbortSignal)
  t.mock.method(AbortSignal, "timeout", (ms) => timeout(ms === 30_000 ? 10 : ms))
  const started = Date.now()
  let closed = false
  const stalled = () => ({ pause: 1000, look: () => new Promise(() => {}), close: () => { closed = true } })
  const ready = () => ({
    pause: 1000,
    look: async () => [{ at: started, text: "Your code is " + "4".repeat(6) + "." }],
    close() {},
  })
  const search = searchCodes([stalled, ready], at("https://sms.example.test", "", "https://sms.example.test"), {
    since: started - 1000, started, used: new Map(),
  })
  const keepAlive = setTimeout(() => {}, 300)
  try {
    assert.ok(await search.next(AbortSignal.timeout(250)))
    assert.equal(closed, true)
  } finally { clearTimeout(keepAlive); search.close() }
})

test("a mail footer cannot use the two-host SMS format", async () => {
  const timestamp = "2026-01-01T12:00:00.000Z"
  const message = {
    messageId: "one", messageTimestamp: timestamp, sender: "no-reply@login.example.net",
    subject: "Your code", preview: { body: "\n@shop.example.com @login.example.net #482913\n" },
    messageText: "Your code\n\n@shop.example.com @login.example.net #482913",
  }
  const source = mail(async () => ({
    output: { data: { results: [{ response: { data: { messages: [message] } } }] } },
  }))()
  try {
    const [found] = await source.look(Date.parse(timestamp) - 1, embedded)
    assert.equal(codeFor(found, embedded), undefined)
  } finally {
    source.close()
  }
})

test("only the relevant default-port HTTPS origins establish a binding", () => {
  const text = "Your login.example.net code is 482913"
  const dual = "@shop.example.com @login.example.net #482913"
  assert.equal(codeFor({ text }, at("https://login.example.net:8443")), undefined)
  assert.equal(codeFor({ text }, at("https://login.example.net:443")), "482913")
  assert.equal(codeFor({ text: "@localhost #482913" }, at("http://localhost")), undefined)
  assert.equal(codeFor({ text }, at("https://login.example.net", "", "http://shop.example.com")), "482913")
  assert.equal(codeFor({ text: dual }, at("https://login.example.net", "", "http://shop.example.com")), undefined)
  assert.equal(codeFor({ text: dual }, at("https://login.example.net", "", "https://shop.example.com:8443")), undefined)
})

test("a generic code from a matching sender works, but guesses about the sender don't", () => {
  const text = "Your verification code is 482913. Don't share it with anyone. It expires in 10 minutes."
  assert.equal(codeFor({ text, isNew: true }, site), undefined)
  assert.equal(codeFor({ text, isNew: false }, site), undefined)
  assert.equal(codeFor({ text, sender: "12345" }, site), undefined)
  assert.equal(codeFor({ text, sender: "GoDaddy Support <no-reply@example.com>" }, site), undefined)
  assert.equal(codeFor({ text, sender: "no-reply@godaddy.com.example" }, site), undefined)
  assert.equal(codeFor({ text, sender: "noreply@godaddy.com <support@example.com>" }, site), undefined)
  assert.equal(codeFor({ text, isNew: true, sender: "Example <no-reply@example.com>" }, site), undefined)
  assert.equal(codeFor({ text, isNew: true, sender: "No reply <no-reply@godaddy.com>" }, site), "482913")
  assert.equal(codeFor({ text, sender: "no-reply@mailer.godaddy.com" }, site), "482913")
  assert.equal(codeFor({ text, sender: "no-reply@login.example.net" }, embedded), "482913")
  assert.equal(codeFor({ text, fromMail: true, sender: "no-reply@mail.other.github.io" },
    at("https://www.shop.github.io")), undefined)
  assert.equal(codeFor({ text, fromMail: true, sender: "no-reply@github.io" },
    at("https://www.shop.github.io")), undefined)
  assert.equal(codeFor({ text, fromMail: true, sender: "no-reply@ne.jp" },
    at("https://www.shop.ne.jp")), undefined)
})

test("generic texts are accepted only on the top origin and only while fresh", () => {
  const origin = "https://login.example.net"
  const top = siteOf(origin, "", origin, true)
  const sameOriginFrame = siteOf(origin, "", origin, false)
  const text = "Your verification code is 482913. Don't share it with anyone."
  const code = { text, sender: "+174454", isNew: true }
  assert.equal(codeFor(code, top), "482913")
  assert.equal(codeFor({ ...code, isNew: false }, top), undefined)
  assert.equal(codeFor(code, sameOriginFrame), "482913")
  assert.equal(codeFor(code, embedded), undefined)
  assert.equal(codeFor(code, siteOf(origin, "", `${origin}:8443`)), undefined)
  assert.equal(codeFor(code, siteOf(`${origin}:8443`, "", `${origin}:8443`, true)), "482913")
  assert.equal(codeFor({ ...code, sender: "no-reply@elsewhere.net" }, top), undefined)
  assert.equal(codeFor({ ...code, fromMail: true }, top), undefined)
  assert.equal(codeFor({ ...code, text: "Your Elsewhere code is 482913" }, top), undefined)
  assert.equal(codeFor({ ...code, text: "Your code for example.net is 482913" }, top), "482913")
  assert.equal(codeFor({ ...code, text: "Your code is 482913. If you didn't request this, ignore this message." }, top), "482913")
  assert.equal(codeFor({ ...code, text: "Your login code is 482913" },
    siteOf("https://login.test", "", "https://shop.test")), undefined)
  assert.equal(codeFor({ ...code, text: "Your access code is 482913" },
    siteOf("https://access.test", "", "https://shop.test")), undefined)
})

test("one fresh text fills before or after the request; two different fresh texts do not", async () => {
  const started = Date.now()
  const origin = "https://login.example.net"
  const top = siteOf(origin, "", origin, true)
  const sms = (code, ms) => ({ text: `Your code is ${code}`, at: started + ms, sender: "74454" })
  const lookup = async (messages) => {
    const search = searchCodes([() => ({ look: async () => messages, pause: 5, close() {} })],
      top, { since: started - 180_000, started, used: new Map() })
    try {
      return await search.next(AbortSignal.timeout(60))
    } finally {
      search.close()
    }
  }
  assert.deepEqual(await lookup([sms("482913", 1000)]), { at: started + 1000, code: "482913" })
  assert.deepEqual(await lookup([sms("482913", -59_000)]), { at: started - 59_000, code: "482913" })
  assert.equal(await lookup([sms("482913", -61_000)]), undefined)
  assert.deepEqual(await lookup([sms("482913", -1000), sms("821349", 1000)]), { ambiguous: true })
  assert.deepEqual(await lookup([sms("482913", -1000), sms("482913", 1000)]), { at: started + 1000, code: "482913" })
  assert.deepEqual(await lookup([sms("482913", -1000), {
    ...sms("482913", 1000), text: "Your code is 482913 or code 821349.",
  }]), { ambiguous: true })
})

test("selects the newest site-identified message across mail and texts", async () => {
  const started = Date.now()
  const origin = "https://login.example.net"
  const site = siteOf(origin, "", origin)
  const previous = { at: started - 550_000, text: "Your example.net login code is 482913", sender: "74454" }
  const newest = { at: started - 1000, text: "Your code is 821349", sender: "login@login.example.net", fromMail: true }
  const recent = { ...previous, at: started - 2000 }
  const other = { ...newest, at: started, text: "Your elsewhere.test code is 437625" }
  const source = (...messages) => () => ({ look: async () => messages, pause: 30, close() {} })
  const search = searchCodes([source(recent, previous), source(other, newest)], site,
    { since: started - 600_000, started, used: new Map() })
  try {
    const found = await search.next(AbortSignal.timeout(80))
    assert.ok(found?.at === newest.at && !found.ambiguous, "selected the newest message for this site")
  } finally {
    search.close()
  }
})

test("an identified text before the upper age limit can fill; an expired mail cannot", async () => {
  const started = Date.now()
  const origin = "https://login.example.net"
  const site = siteOf(origin, "", origin)
  const previous = { at: started - 590_000, text: "Your example.net login code is 482913", sender: "74454" }
  const expired = { at: started - 600_001, text: "Your code is 821349", sender: "login@login.example.net", fromMail: true }
  const lookup = async (...messages) => {
    const source = () => ({ look: async () => messages, pause: 5, close() {} })
    const search = searchCodes([source], site, { since: started - 601_000, started, used: new Map() })
    try {
      return await search.next(AbortSignal.timeout(40))
    } finally {
      search.close()
    }
  }
  assert.ok((await lookup(previous, expired))?.at === previous.at, "a service-identified older text was eligible")
  assert.ok(!(await lookup(expired)), "expired mail was not eligible")
})

test("a text and an email with different fresh codes are not decided by which source answers first", async () => {
  const started = Date.now()
  const origin = "https://login.example.net"
  const top = siteOf(origin, "", origin, true)
  const source = (message) => () => ({ look: async () => [message], pause: 5, close() {} })
  const text = source({ at: started, text: "Your code is 482913", sender: "74454" })
  const email = source({ at: started, text: "Your code is 821349", sender: "login@login.example.net", fromMail: true })
  const search = searchCodes([text, email], top, { since: started - 180_000, started, used: new Map() })
  try {
    assert.deepEqual(await search.next(AbortSignal.timeout(60)), { ambiguous: true })
  } finally {
    search.close()
  }
})

test("a slower mail read does not let a stale SMS snapshot miss a second code", async () => {
  const started = Date.now()
  const origin = "https://login.example.net"
  const top = siteOf(origin, "", origin, true)
  const first = { at: started, text: "Your code is 482913", sender: "74454" }
  const second = { at: started + 10, text: "Your code is 821349", sender: "74454" }
  let reads = 0
  const text = () => ({ look: async () => ++reads === 1 ? [first] : [first, second], pause: 5, close() {} })
  const mail = () => ({ look: async () => { await sleep(20); return [] }, pause: 5, close() {} })
  const search = searchCodes([text, mail], top, { since: started - 180_000, started, used: new Map() })
  try {
    assert.deepEqual(await search.next(AbortSignal.timeout(100)), { ambiguous: true })
  } finally {
    search.close()
  }
})

test("Messages retains the sender identity from the inbound message", async () => {
  const created = "2026-01-01T12:00:00.000Z"
  const text = "Your verification code is 482913"
  const fixture = `
    const { createInterface } = require("node:readline");
    createInterface({ input: process.stdin }).on("line", (line) => {
      const { id, params } = JSON.parse(line);
      const payload = params.name === "list_conversations"
        ? { conversations: [{ id: "one", last_message_at: ${JSON.stringify(created)} }] }
        : { messages: [
          { is_from_me: true, text: "not inbound", created_at: ${JSON.stringify(created)} },
          { sender: "no-reply@login.example.net", sender_name: "Example", text: ${JSON.stringify(text)}, created_at: ${JSON.stringify(created)} }
        ] };
      console.log(JSON.stringify({ id, result: { content: [{ text: JSON.stringify(payload) }] } }));
    });
  `
  const source = texts({ command: [process.execPath, "-e", fixture] })()
  try {
    const found = await source.look(Date.parse(created) - 1, embedded)
    assert.deepEqual(found, [{ at: Date.parse(created), text, sender: "no-reply@login.example.net" }])
    assert.equal(codeFor(found[0], embedded), "482913")
  } finally {
    source.close()
  }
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
  ["Your verification code is 482913. Use 771204 to verify.", undefined],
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
  const site = siteOf("https://example.com")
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

test("a preview code is not used when the full mail binds it to another site", async () => {
  const time = Date.now()
  const message = {
    messageId: "one", sender: "Fixture <no-reply@login.example.test>", subject: "Your sign-in",
    messageTimestamp: new Date(time).toISOString(), preview: { body: "Your code is 482913. Keep it safe." },
    messageText: "Your code is 482913. Keep it safe.\n\n@elsewhere.test #482913",
  }
  let full = 0
  const source = mail(async ({ tools }) => ({
    output: { data: { results: tools.map(({ arguments: input }) => {
      if (input.verbose) ++full
      return { response: { data: { messages: [message] } } }
    }) } },
  }))()
  const site = siteOf("https://login.example.test")
  try {
    const [candidate] = await source.look(time - 10_000, site)
    assert.equal(codeFor(candidate, site), undefined)
    assert.equal(full, 1)
  } finally {
    source.close()
  }
})

test("uses a complete code in a preview from the right sender if full mail is unavailable", async () => {
  const time = Date.now()
  const site = siteOf("https://login.example.net")
  const look = async (sender, body) => {
    const source = mail(async ({ tools }) => ({
      output: { data: { results: tools.map(({ arguments: { verbose } }) => ({
        response: verbose ? { successful: false } : { data: { messages: [{
          messageId: "one", sender, messageTimestamp: new Date(time).toISOString(),
          subject: "Your sign-in", preview: { body },
        }] } },
      })) } },
    }))()
    try {
      return codeFor((await source.look(time - 10_000, site))[0], site)
    } finally {
      source.close()
    }
  }
  assert.equal(await look("Fixture <no-reply@login.example.net>", "Your code is 482913."), "482913")
  assert.equal(await look("Fixture <no-reply@elsewhere.net>", "Your code is 482913."), undefined)
  assert.equal(await look("Fixture <no-reply@login.example.net>", "Your code is 4829"), undefined)
  assert.equal(await look("Fixture <no-reply@login.example.net>", "Your code is 482913 or code 987654."), undefined)
  assert.equal(await look("Fixture <no-reply@login.example.net>", "Your Elsewhere verification code is 482913."), undefined)
  assert.equal(await look("Fixture <no-reply@login.example.net>", "Elsewhere: Your verification code is 482913."), undefined)
  assert.equal(await look("Fixture <no-reply@login.example.net>", "Your code for Elsewhere is 482913."), undefined)
  assert.equal(await look("Fixture <no-reply@login.example.net>", "Your verification code is 482913. Use this code for Northwind Bank."), undefined)
  assert.equal(await look("Fixture <no-reply@login.example.net>", "Your code for elsewhere.test is 482913."), undefined)
  assert.equal(await look("Fixture <no-reply@login.example.net>", "Your code for elsewhere.test. Use code 482913."), undefined)
  assert.equal(await look("Fixture <no-reply@login.example.net>", "Your code for https://elsewhere.test/sign-in is 482913."), undefined)
  assert.equal(await look("Fixture <no-reply@login.example.net>", "Your code is 4829..."), undefined)
})
