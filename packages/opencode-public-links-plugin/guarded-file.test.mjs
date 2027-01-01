import assert from "node:assert/strict"
import fs from "node:fs/promises"
import os from "node:os"
import path from "node:path"
import { test } from "node:test"
import plugin from "./index.ts"

test("an unreadable sidecar disables the provider without leaking its path", async (t) => {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "public-links-config."))
  try {
    const keyFile = path.join(directory, "key.json")
    const guardedFile = path.join(directory, "protected-authority-fixture.json")
    await fs.writeFile(keyFile, JSON.stringify({ accountId: "fixture", apiToken: "fixture", zoneId: "fixture", domain: "example.test" }), { mode: 0o600 })
    let registered = false
    const context = {
      options: { keyFile, guardedFile, openCodeOrigin: "http://127.0.0.1:4096" },
      location: { directory },
      experimental: { artifact: { transform: () => { registered = true } } },
      tool: { hook: () => {} },
    }
    const logged = t.mock.method(console, "error", () => {})
    await plugin.setup(context)
    assert.equal(logged.mock.callCount(), 1)
    const message = logged.mock.calls[0].arguments.join(" ")
    assert.match(message, /guarded authority file/i)
    assert.ok(!message.includes(guardedFile))
    assert.equal(registered, false)

    // An explicit guard must also suppress the provider in workspace locations.
    await plugin.setup({ ...context, location: { ...context.location, workspaceID: "fixture-workspace" } })
    assert.equal(registered, false)

    // Adjacent unchanged behavior: disabling the guard still registers legacy.
    await plugin.setup({ ...context, options: { keyFile } })
    assert.equal(registered, true)
  } finally {
    await fs.rm(directory, { recursive: true })
  }
})
