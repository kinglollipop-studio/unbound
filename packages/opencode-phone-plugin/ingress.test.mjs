import assert from "node:assert/strict"
import { createHmac, randomInt, randomUUID } from "node:crypto"
import { mkdtemp, readFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { test } from "node:test"
import { createIngress, smsReply } from "./ingress.mjs"

const sid = (prefix) => prefix + randomUUID().replaceAll("-", "")
const base = {
  publicOrigin: "https://phone.example.test", accountSid: sid("AC"), signingSecret: randomUUID(),
  from: "+" + (15550100000 + randomInt(1000)), to: "+" + (15550200000 + randomInt(1000)),
  pin: String(randomInt(100000, 1000000)),
}

function request(path, params = {}, { forged = false } = {}) {
  const uri = base.publicOrigin + path
  const signed = uri + Object.keys(params).sort().map(key => key + params[key]).join("")
  const signature = createHmac("sha1", base.signingSecret).update(signed).digest("base64")
  return new Request(uri, {
    headers: { "x-twilio-signature": forged ? "forged" : signature,
      "content-type": "application/x-www-form-urlencoded" },
    ...(path === "/media" ? {} : { method: "POST", body: new URLSearchParams(params) }),
  })
}

const fields = { From: base.from, To: base.to, AccountSid: base.accountSid }
const text = (Body, MessageSid = sid("SM"), extra = {}) => ({ ...fields, Body, MessageSid, ...extra })
const call = (CallSid = sid("CA"), extra = {}) => ({ ...fields, CallSid, ...extra })

test("signed texts run once and in order; a reconstructed listener honors old receipts", async () => {
  const config = { ...base, receiptDirectory: await mkdtemp(join(tmpdir(), "phone-test-")) }
  const work = [], sent = []
  let unblock
  const held = new Promise(resolve => { unblock = resolve })
  let started
  const firstStarted = new Promise(resolve => { started = resolve })
  const deps = {
    ask: async (body) => { work.push(body); if (body === "first") { started(); await held } return body.repeat(120) },
    sendSms: async (reply) => { sent.push(reply) },
  }
  let ingress = createIngress(config, deps)
  const first = text("first"), second = text("second")
  for (const input of [first, first, second]) {
    assert.equal((await ingress.fetch(request("/sms", input))).status, 200)
  }
  await firstStarted
  assert.deepEqual(work, ["first"])
  unblock()
  await ingress.drained()
  assert.deepEqual(work, ["first", "second"])
  assert.deepEqual(sent, ["first", "second"].map(word => smsReply(word.repeat(120))))
  assert.equal(await readFile(join(config.receiptDirectory, first.MessageSid), "utf8"),
    "reply-ready\nsend-accepted\n")
  ingress = createIngress(config, deps)
  await ingress.fetch(request("/sms", second))
  await ingress.drained()
  assert.equal(sent.length, 2)
})

test("unknown sender is silent, and forged or wrong-destination SMS is not dispatched", async () => {
  const config = { ...base, receiptDirectory: await mkdtemp(join(tmpdir(), "phone-test-")) }
  const work = []
  const ingress = createIngress(config, { ask: async (...args) => work.push(args), sendSms: async () => {} })
  const unknown = await ingress.fetch(request("/sms", text("ignored", undefined, { From: base.to })))
  assert.equal(unknown.status, 200)
  assert.match(await unknown.text(), /^<Response\/>$/)
  assert.equal((await ingress.fetch(request("/sms", text("forged"), { forged: true }))).status, 403)
  assert.equal((await ingress.fetch(request("/sms", text("wrong destination", undefined, { To: base.from })))).status, 200)
  await ingress.drained()
  assert.deepEqual(work, [])
})

test("a voice-only installation does not admit SMS until sending is enabled", async () => {
  const config = { ...base, receiptDirectory: await mkdtemp(join(tmpdir(), "phone-test-")) }
  const work = []
  const ingress = createIngress(config, { ask: async (...args) => work.push(args) })
  const result = await ingress.fetch(request("/sms", text("No texting yet")))
  assert.equal(await result.text(), "<Response/>")
  await ingress.drained()
  assert.deepEqual(work, [])
})

test("signed call needs the PIN over Media Streams and a one-use grant bound to its call and account", async () => {
  const config = { ...base, receiptDirectory: await mkdtemp(join(tmpdir(), "phone-test-")) }
  const ingress = createIngress(config, {})
  const denied = await ingress.fetch(request("/call", call(undefined, { From: base.to })))
  assert.match(await denied.text(), /<Reject/)
  const wrong = call()
  const wrongXml = await (await ingress.fetch(request("/call", wrong))).text()
  const wrongGrant = wrongXml.match(/name="grant" value="([^"]+)"/)?.[1]
  const wrongDigit = ingress.startCall({ accountSid: base.accountSid, callSid: wrong.CallSid,
    customParameters: { grant: wrongGrant } })
  assert.equal(wrongDigit("*"), false)
  assert.equal(wrongDigit(base.pin[0]), false)
  assert.equal((await ingress.fetch(request("/pin", {}))).status, 404)
  const right = call()
  const xml = await (await ingress.fetch(request("/call", right))).text()
  assert.equal(await (await ingress.fetch(request("/call", right))).text(), xml)
  const grant = xml.match(/name="grant" value="([^"]+)"/)?.[1]
  assert.ok(grant)
  assert.match(xml, /wss:\/\/phone\.example\.test\/media/)
  assert.equal((await ingress.fetch(request("/media", {}, { forged: true }))).status, 403)
  let upgrade = 0
  assert.equal(await ingress.fetch(request("/media"), () => { upgrade++; return true }), undefined)
  assert.equal(upgrade, 1)
  assert.equal(ingress.startCall({ accountSid: base.accountSid, callSid: wrong.CallSid, customParameters: { grant } }), undefined)
  const started = { accountSid: base.accountSid, callSid: right.CallSid, customParameters: { grant } }
  const digit = ingress.startCall(started)
  assert.equal(ingress.startCall(started), undefined)
  assert.match(await (await ingress.fetch(request("/call", right))).text(), /<Reject/)
  assert.deepEqual(Array.from(base.pin, digit), [undefined, undefined, undefined, undefined, undefined, true])
})

test("voice admission can decline a call before Twilio answers; retries do not extend a reservation", async () => {
  const config = { ...base, receiptDirectory: await mkdtemp(join(tmpdir(), "phone-test-")) }
  let admitted = 0
  const ingress = createIngress(config, { admitCall: async () => ++admitted === 1 ? 120 : 0 })
  const first = call()
  const accepted = await (await ingress.fetch(request("/call", first))).text()
  assert.match(accepted, /<Connect>/)
  assert.equal(await (await ingress.fetch(request("/call", first))).text(), accepted)
  const rejected = await (await ingress.fetch(request("/call", call()))).text()
  assert.match(rejected, /^<Response><Reject/)
  assert.equal(admitted, 2)
})

test("the one-use stream grant honors a reservation over five minutes and a longer owner PIN", async () => {
  const pin = base.pin + "0123"
  const ingress = createIngress({ ...base, pin }, { admitCall: async () => 20 * 60 })
  const incoming = call()
  const before = Date.now()
  const xml = await (await ingress.fetch(request("/call", incoming))).text()
  assert.match(xml, /Unbound keypad PIN/)
  const grant = xml.match(/name="grant" value="([^"]+)"/)?.[1]
  const digit = ingress.startCall({ accountSid: base.accountSid, callSid: incoming.CallSid,
    customParameters: { grant } })
  assert.ok(digit.until >= before + 20 * 60_000)
  assert.ok(digit.until <= Date.now() + 20 * 60_000)
  assert.deepEqual(Array.from(pin, digit), [...Array(pin.length - 1).fill(undefined), true])
})

test("text answers fit a single GSM-7 or Unicode segment without splitting graphemes", () => {
  assert.equal(smsReply("Hello\n  there"), "Hello there")
  assert.equal(smsReply("A".repeat(160)).length, 160)
  assert.equal(smsReply("^".repeat(120)), "^".repeat(78) + "...")
  assert.equal(smsReply("😀".repeat(50)), "😀".repeat(33) + "...")
  assert.equal(smsReply("😀".repeat(35)).length, 70)
})


test("only an exact signed A attestation for the owner mints a PIN-free one-use grant", async () => {
  const verified = "TN-Validation-Passed-A"
  const admissions = [], logs = []
  const ingress = createIngress(base, { admitCall: async (_id, trusted) => {
    admissions.push(trusted)
    return 120
  }, logger: record => logs.push(record) })
  async function issue(fields, opts) {
    const response = await ingress.fetch(request("/call", fields, opts))
    assert.equal(response.status, opts?.forged ? 403 : 200)
    const xml = await response.text()
    return { xml, grant: xml.match(/name="grant" value="([^"]+)"/)?.[1] }
  }
  const owner = call(undefined, { StirVerstat: verified })
  const { xml, grant } = await issue(owner)
  assert.match(xml, /<Connect>/)
  assert.doesNotMatch(xml, /<Say>|StirVerstat|trusted|skipPin/i)
  const start = { accountSid: base.accountSid, callSid: owner.CallSid, customParameters: { grant } }
  assert.equal(ingress.startCall({ ...start, callSid: sid("CA") }), undefined)
  assert.equal(ingress.startCall(start).skipPin, true)
  assert.equal(ingress.startCall(start), undefined)
  assert.match((await issue(owner)).xml, /<Reject/)
  assert.match((await issue(call(undefined, { From: base.to, StirVerstat: verified }))).xml, /<Reject/)
  const logged = logs.length
  for (let i = 0; i < 10; i++) await issue(owner, { forged: true })
  const lower = call(undefined, { StirVerstat: "TN-Validation-Passed-B" })
  const original = request("/call", lower)
  const tampered = new Request(original.url, { method: "POST", headers: original.headers,
    body: new URLSearchParams({ ...lower, StirVerstat: verified }) })
  assert.equal((await ingress.fetch(tampered)).status, 403, "the attestation is covered by the signature")
  assert.equal(logs.length, logged, "unsigned requests never log")
  assert.match((await issue({ ...owner, StirVerstat: lower.StirVerstat })).xml, /<Reject/)
  assert.equal(logs.at(-1).reason, "changed-attestation")

  const unverified = ["TN-Validation-Passed-B", "TN-Validation-Passed-C", "TN-Validation-Failed",
    verified.toLowerCase(), verified.toUpperCase(), verified + "-Diverted", ` ${verified}`, undefined]
  for (const status of unverified) {
    const fields = call(undefined, status === undefined ? {} : { StirVerstat: status })
    const { xml, grant } = await issue(fields)
    assert.match(xml, /Unbound keypad PIN/)
    const digit = ingress.startCall({ accountSid: base.accountSid, callSid: fields.CallSid,
      customParameters: { grant, trusted: "true", skipPin: "true", StirVerstat: verified } })
    assert.equal(digit.skipPin, false)
    assert.equal(Array.from(base.pin, digit).at(-1), true)
  }
  assert.deepEqual(admissions, [true, ...unverified.map(() => false)])
  assert.match(logs[0].callId, /^[a-f0-9]{12}$/)
  assert.equal(logs[0].event, "call-accepted")
  assert.equal(logs[1].event, "call-refused")
  assert.equal(logs[0].callId, logs[1].callId)
  assert.equal(logs[2].reason, "identity")
  for (const entry of logs) assert.ok(["callId", "event", "reason"].every(key => Object.hasOwn(entry, key)))
  for (const privateValue of [owner.CallSid, base.from, base.to, base.accountSid, base.signingSecret,
    base.publicOrigin, grant, verified]) assert.ok(!JSON.stringify(logs).includes(privateValue))
})

test("the ingress PIN lock rejects unverified grants, including ones issued before the lock", async () => {
  const ingress = createIngress(base)
  async function open(fields) {
    const xml = await (await ingress.fetch(request("/call", fields))).text()
    return [xml, () => ingress.startCall({ accountSid: base.accountSid, callSid: fields.CallSid,
      customParameters: { grant: xml.match(/name="grant" value="([^"]+)"/)?.[1] } })]
  }
  const [, beforeLock] = await open(call())
  const [, trustedBefore] = await open(call(undefined, { StirVerstat: "TN-Validation-Passed-A" }))
  for (let i = 0; i < 5; i++) {
    const [, start] = await open(call())
    assert.equal(start()("*"), false)
  }
  assert.equal(beforeLock(), undefined)
  assert.match((await open(call()))[0], /<Reject/)
  const [xml, startTrusted] = await open(call(undefined, { StirVerstat: "TN-Validation-Passed-A" }))
  assert.match(xml, /<Connect>/)
  assert.doesNotMatch(xml, /<Say>/)
  assert.equal(startTrusted().skipPin, true)
  assert.equal(trustedBefore().skipPin, true)
})
