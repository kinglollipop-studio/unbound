import assert from "node:assert/strict"
import { mkdtemp, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test from "node:test"
import { backupProblem } from "./backup.mjs"

test("only a failed, late or unreadable backup is mentioned", async () => {
  const path = join(await mkdtemp(join(tmpdir(), "backup-")), "status.json")
  const now = Date.parse("2026-12-23T13:00:00+00:00")
  const say = async (status) => (await writeFile(path, typeof status === "string" ? status : JSON.stringify(status)), backupProblem(path, now, "America/New_York"))
  assert.equal(await backupProblem(path, now), null)
  assert.equal(await say({ ok: true, last_success: "2026-12-23T08:31:00+00:00", problems: [] }), null)
  assert.match(await say({ ok: false, last_success: "2026-12-22T08:31:00+00:00", problems: ["missing folder: /x"] }), /reported a problem.*without problems: Dec 22, 2026, 3:31.AM.*missing folder/)
  assert.match(await say({ ok: false, last_success: null, problems: [] }), /without problems: none/)
  assert.match(await say({ ok: true, last_success: "2026-12-21T08:31:00+00:00", problems: [] }), /on time/)
  assert.match(await say("{"), /can't be read/)
})
