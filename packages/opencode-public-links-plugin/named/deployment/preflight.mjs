import { readFileSync } from "node:fs"
import { fileURLToPath } from "node:url"
import { isDeepStrictEqual } from "node:util"
import { isUUID, namedOrigin } from "../http-boundary.mjs"
import { canonicalEmail } from "../seat-ledger.mjs"

class PreflightError extends Error {}

const workerName = (value) => typeof value === "string" && /^[a-z0-9][a-z0-9-]{0,62}$/.test(value)
const hex = (length) => (value) => typeof value === "string" && value.length === length && /^[a-f0-9]+$/.test(value)
const origin = (value) => Boolean(namedOrigin(value)) && new URL(value).hostname.split(".")
  .every((part) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(part))
const object = (value) => value && typeof value === "object" && !Array.isArray(value)
const fields = {
  accountId: hex(32),
  zoneId: hex(32),
  ownerWorker: workerName,
  visitorWorker: workerName,
  publicWorker: workerName,
  ownerOrigin: origin,
  visitorOrigin: origin,
  publicOrigin: origin,
  visitorWorkerId: hex(32),
  accessAppId: isUUID,
  accessPolicyId: isUUID,
  accessOtpId: isUUID,
  accessAudience: hex(64),
  accessPolicyName: (value) => typeof value === "string" && value === value.trim() && value.length > 0 &&
    !/[\u0000-\u001f\u007f]/.test(value),
  bootstrapEmail: (value) => typeof value === "string" && canonicalEmail(value) === value,
}

function render(role, target) {
  if (!object(target) || Object.keys(target).some((key) => !Object.hasOwn(fields, key)))
    throw new PreflightError("Use only the documented non-secret target fields.")
  for (const [field, valid] of Object.entries(fields)) {
    if (!Object.hasOwn(target, field) || !valid(target[field]))
      throw new PreflightError(`Missing or invalid target field: ${field}.`)
  }
  for (const [label, values] of [
    ["Worker names", [target.ownerWorker, target.visitorWorker, target.publicWorker]],
    ["HTTPS origins", [target.ownerOrigin, target.visitorOrigin, target.publicOrigin]],
  ]) {
    if (new Set(values).size !== values.length) throw new PreflightError(`${label} must be distinct.`)
  }

  const config = JSON.parse(readFileSync(new URL(`./wrangler.${role}.template.json`, import.meta.url), "utf8"))
  config.main = fileURLToPath(new URL(config.main, import.meta.url))
  config.name = role === "owner" ? target.ownerWorker : target.visitorWorker
  config.account_id = target.accountId
  config.routes[0].pattern = `${role === "owner" ? target.ownerOrigin : target.visitorOrigin}/*`
  config.routes[0].zone_id = target.zoneId
  config.vars.NAMED_VISITOR_ORIGIN = target.visitorOrigin
  config.vars.NAMED_ACCESS_AUDIENCE = target.accessAudience
  if (role === "owner") {
    Object.assign(config.vars, {
      NAMED_OWNER_ORIGIN: target.ownerOrigin,
      NAMED_ACCESS_ACCOUNT: target.accountId,
      NAMED_ACCESS_APP: target.accessAppId,
      NAMED_ACCESS_POLICY: target.accessPolicyId,
      NAMED_ACCESS_OTP_ID: target.accessOtpId,
      NAMED_ACCESS_POLICY_NAME: target.accessPolicyName,
      NAMED_VISITOR_WORKER_ID: target.visitorWorkerId,
      NAMED_BOOTSTRAP_EMAIL: target.bootstrapEmail,
    })
  } else {
    config.services[0].service = target.ownerWorker
  }
  return config
}

try {
  const [action, role, ...extra] = process.argv.slice(2)
  if (extra.length || !["render", "check"].includes(action) || !["owner", "visitor"].includes(role))
    throw new PreflightError("Usage: node preflight.mjs {render|check} {owner|visitor} < input.json")
  let input
  try { input = JSON.parse(readFileSync(0, "utf8")) }
  catch { throw new PreflightError("Expected JSON on stdin.") }
  if (action === "render") {
    console.log(JSON.stringify(render(role, input), null, 2))
  } else {
    if (!object(input) || Object.keys(input).length !== 2 ||
        !Object.hasOwn(input, "target") || !Object.hasOwn(input, "config"))
      throw new PreflightError("Check expects an object with only target and config.")
    if (!isDeepStrictEqual(input.config, render(role, input.target)))
      throw new PreflightError(`The ${role} config does not match the rendered deployment template.`)
    console.log(`${role} config matches (offline only; ingress and Access readback still required).`)
  }
} catch (error) {
  console.error(`Named deployment: ${error instanceof PreflightError ? error.message : "Preflight failed."}`)
  process.exitCode = 1
}
