import { readFile } from "node:fs/promises"

const STALE_MS = 36 * 60 * 60 * 1000

/** What the morning brief should say about the server's nightly backup, or null when it is fine or not set up. */
export async function backupProblem(path = "/var/lib/unbound-backup/status.json", now = Date.now(), timeZone = "UTC") {
  let status
  try {
    status = JSON.parse(await readFile(path, "utf8"))
  } catch (error) {
    return error.code === "ENOENT" ? null : "The result of the server's nightly backup can't be read."
  }
  const last = Date.parse(status?.last_success ?? "")
  if (status?.ok === true && now - last <= STALE_MS) return null
  const reason = Array.isArray(status?.problems) && typeof status.problems[0] === "string" ? ` Reason: ${status.problems[0].slice(0, 200)}` : ""
  return `${status?.ok === true ? "The server's nightly backup hasn't run on time." : "The server's last nightly backup reported a problem. It may still have saved most files."} ` +
    `Last one without problems: ${Number.isNaN(last) ? "none" : new Intl.DateTimeFormat("en-US", { timeZone, dateStyle: "medium", timeStyle: "short" }).format(last)}.${reason}`
}
