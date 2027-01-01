import assert from "node:assert/strict"
import { execFileSync, spawnSync } from "node:child_process"
import { readFileSync } from "node:fs"
import { test } from "node:test"
import { fileURLToPath } from "node:url"

const cli = fileURLToPath(new URL("./preflight.mjs", import.meta.url))
const target = {
  accountId: "1".repeat(32),
  zoneId: "7".repeat(32),
  ownerWorker: "fixture-named-owner",
  visitorWorker: "fixture-named-visitor",
  publicWorker: "fixture-public-worker",
  ownerOrigin: "https://owner.example.test",
  visitorOrigin: "https://named.example.test",
  publicOrigin: "https://public.example.test",
  visitorWorkerId: "2".repeat(32),
  accessAppId: "33333333-1111-4111-8111-111111111111",
  accessPolicyId: "44444444-1111-4111-8111-111111111111",
  accessPolicyName: "Named fixture invite policy",
  accessOtpId: "55555555-1111-4111-8111-111111111111",
  accessAudience: "6".repeat(64),
  bootstrapEmail: "bootstrap@example.test",
}

function run(action, role, input) {
  return spawnSync(process.execPath, [cli, action, role], {
    input: JSON.stringify(input),
    encoding: "utf8",
  })
}

function render(role) {
  return JSON.parse(execFileSync(process.execPath, [cli, "render", role], {
    input: JSON.stringify(target), encoding: "utf8",
  }))
}

test("checked-in templates are not deployable configs", () => {
  for (const role of ["owner", "visitor"]) {
    const config = JSON.parse(readFileSync(new URL(`./wrangler.${role}.template.json`, import.meta.url), "utf8"))
    assert.equal(config.name, null)
    assert.equal(config.account_id, null)
    assert.equal(config.routes[0].pattern, null)
    assert.equal(config.workers_dev, false)
    assert.equal(config.preview_urls, false)
  }
})

test("render requires explicit separate origins, names and pinned resources", () => {
  for (const [key, bad] of [
    ["ownerOrigin", undefined], ["ownerOrigin", "http://owner.example.test"],
    ["ownerOrigin", `${target.ownerOrigin}/feedback`], ["ownerOrigin", target.visitorOrigin],
    ["visitorOrigin", target.publicOrigin], ["visitorOrigin", "https://named.example.workers.dev"],
    ["visitorOrigin", "https://*.example.test"], ["visitorWorker", target.publicWorker],
    ["ownerWorker", target.visitorWorker], ["accountId", ""], ["zoneId", undefined], ["zoneId", "example.test"],
    ["visitorWorkerId", "not-a-worker-id"],
    ["accessAppId", undefined], ["accessOtpId", ""], ["accessAudience", undefined],
    ["bootstrapEmail", "everyone"], ["NAMED_ACCESS_APP_READ_TOKEN", "must-not-be-echoed"],
  ]) {
    const rejected = run("render", "visitor", { ...target, [key]: bad })
    assert.equal(rejected.status, 1, key)
    assert.equal(rejected.stdout, "", key)
    assert.match(rejected.stderr, /^Named deployment:/)
    assert.doesNotMatch(rejected.stderr, /must-not-be-echoed/)
  }
})

test("render yields exactly two dedicated Worker boundaries and only the intended secret names", () => {
  const owner = render("owner")
  const visitor = render("visitor")
  assert.match(owner.main, /\/authority-worker\.mjs$/)
  assert.match(visitor.main, /\/visitor-worker\.mjs$/)
  for (const [cfg, role] of [[owner, "owner"], [visitor, "visitor"]]) {
    assert.equal(cfg.name, target[`${role}Worker`])
    assert.equal(cfg.account_id, target.accountId)
    assert.deepEqual(cfg.routes, [{
      pattern: `${target[`${role}Origin`]}/*`,
      zone_id: target.zoneId,
    }])
    assert.equal(cfg.workers_dev, false)
    assert.equal(cfg.preview_urls, false)
    assert.equal(cfg.assets, undefined)
    assert.equal(run("check", role, { target, config: cfg }).status, 0)
  }
  assert.equal(owner.logpush, false)
  assert.deepEqual(owner.observability, {
    enabled: false,
    logs: { enabled: false, invocation_logs: false, persist: false },
    traces: { enabled: false, persist: false },
    issues: { enabled: false },
  })
  assert.deepEqual(owner.durable_objects, { bindings: [{ name: "NAMED_SHARES", class_name: "NamedShareAuthority" }] })
  assert.deepEqual(owner.migrations, [{ tag: "v1", new_sqlite_classes: ["NamedShareAuthority"] }])
  assert.deepEqual(owner.vars, {
    NAMED_OWNER_ORIGIN: target.ownerOrigin, NAMED_VISITOR_ORIGIN: target.visitorOrigin,
    NAMED_ACCESS_ACCOUNT: target.accountId, NAMED_ACCESS_APP: target.accessAppId,
    NAMED_ACCESS_POLICY: target.accessPolicyId, NAMED_ACCESS_POLICY_NAME: target.accessPolicyName,
    NAMED_VISITOR_WORKER_ID: target.visitorWorkerId, NAMED_ACCESS_OTP_ID: target.accessOtpId,
    NAMED_ACCESS_AUDIENCE: target.accessAudience, NAMED_BOOTSTRAP_EMAIL: target.bootstrapEmail,
  })
  assert.deepEqual(owner.secrets.required, [
    "NAMED_OWNER_BEARER", "NAMED_ACCESS_APP_READ_TOKEN", "NAMED_ACCESS_POLICY_ADMIN_TOKEN",
  ])
  assert.equal(owner.services, undefined)
  assert.deepEqual(visitor.services, [{
    binding: "NAMED_VISITOR_AUTHORITY", service: target.ownerWorker, entrypoint: "NamedVisitorAuthority",
  }])
  assert.deepEqual(visitor.vars, {
    NAMED_VISITOR_ORIGIN: target.visitorOrigin, NAMED_ACCESS_AUDIENCE: target.accessAudience,
  })
  assert.deepEqual(visitor.secrets.required, ["NAMED_WORKSPACE_KEY"])
  assert.equal(visitor.durable_objects, undefined)
})

test("check rejects unsafe request logging, credentials, alternate entrypoints and routes", () => {
  const owner = render("owner"), visitor = render("visitor")
  for (const [role, original, edit] of [
    ["owner", owner, (c) => { c.observability.enabled = true }],
    ["owner", owner, (c) => { c.observability.logs.enabled = true }],
    ["owner", owner, (c) => { c.observability.logs.invocation_logs = true }],
    ["owner", owner, (c) => { c.observability.traces.enabled = true }],
    ["owner", owner, (c) => { delete c.observability }],
    ["owner", owner, (c) => { c.logpush = true }],
    ["owner", owner, (c) => { c.tail_consumers = [{ service: "some-tail" }] }],
    ["owner", owner, (c) => { c.vars.NAMED_OWNER_BEARER = "must-not-be-echoed" }],
    ["owner", owner, (c) => { c.secrets.required.push("NAMED_ACCESS_USERS_READ_TOKEN") }],
    ["owner", owner, (c) => { c.secrets.required.push("NAMED_ACCESS_SEATS_WRITE_TOKEN") }],
    ["owner", owner, (c) => { c.services = [{ binding: "NAMED_SEAT_REVIEW", service: "attestor" }] }],
    ["visitor", visitor, (c) => { c.secrets.required.push("NAMED_ACCESS_POLICY_ADMIN_TOKEN") }],
    ["visitor", visitor, (c) => { c.vars.NAMED_WORKSPACE_KEY = "must-not-be-echoed" }],
    ["visitor", visitor, (c) => { c.services[0].entrypoint = "default" }],
    ["visitor", visitor, (c) => { c.workers_dev = true }],
    ["visitor", visitor, (c) => { delete c.preview_urls }],
    ["visitor", visitor, (c) => { c.preview_urls = true }],
    ["visitor", visitor, (c) => { c.routes[0].previews_enabled = true }],
    ["visitor", visitor, (c) => { c.routes[0].custom_domain = true }],
    ["visitor", visitor, (c) => { c.routes.push("*.example.test/*") }],
    ["visitor", visitor, (c) => { c.assets = { directory: "public" } }],
    ["visitor", visitor, (c) => { c.access = { dev: { aud: target.accessAudience } } }],
  ]) {
    const config = structuredClone(original)
    edit(config)
    const rejected = run("check", role, { target, config })
    assert.equal(rejected.status, 1, edit.toString())
    assert.equal(rejected.stdout, "")
    assert.match(rejected.stderr, /does not match the rendered/)
    assert.doesNotMatch(rejected.stderr, /must-not-be-echoed/)
  }
})

test("commands fail closed on invalid input without claiming live verification", () => {
  assert.equal(run("deploy", "visitor", target).status, 1)
  assert.equal(run("render", "public", target).status, 1)
  const malformed = spawnSync(process.execPath, [cli, "render", "owner"], {
    input: "do not echo this", encoding: "utf8",
  })
  assert.equal(malformed.status, 1)
  assert.equal(malformed.stdout, "")
  assert.doesNotMatch(malformed.stderr, /do not echo this/)
  const accepted = run("check", "owner", { target, config: render("owner") })
  assert.match(accepted.stdout, /offline only/)
})
