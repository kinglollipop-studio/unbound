import { namedOwnerAdministration, readNamedFile } from "./owner-connection.mjs"

const [path, operation, ...args] = process.argv.slice(2)
const list = operation === "held" && args.length === 0
const preflight = operation === "check-access" && args.length === 0
const release = operation === "release" && args.length === 3 && args[2] === "--confirmed-seat-freed"

if (!list && !release && !preflight) {
  console.error("Usage: node seat-admin.mjs ABSOLUTE_OWNER_FILE check-access | held | release EMAIL TOKEN --confirmed-seat-freed")
  process.exitCode = 2
} else {
  try {
    const admin = namedOwnerAdministration(await readNamedFile(path))
    if (preflight) {
      await admin.checkAccess()
      console.log("Access app and both policy reads verified; no invited addresses are configured.")
    } else if (list) {
      console.log(JSON.stringify(await admin.held(), null, 2))
    } else {
      await admin.release({ email: args[0], token: args[1], confirmed: true })
      console.log("Unbound cleared the held place.")
    }
  } catch {
    console.error(preflight ? "Unbound couldn’t verify the Access app and both policy reads on an empty policy."
      : release
      ? "Unbound couldn’t confirm the release. Read the held places again before taking another action."
      : "Unbound couldn’t verify the held places.")
    process.exitCode = 1
  }
}
