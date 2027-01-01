import assert from "node:assert/strict"
import { readFile } from "node:fs/promises"
import { test } from "node:test"
import { provider } from "./cloudflare.ts"

test("a legacy guarded viewer uploads every relative module it imports", async () => {
  let form
  const cf = provider({
    accountId: "fixture-account", apiToken: "fixture-token",
    fetch: async (url, request) => {
      const path = new URL(url).pathname
      if (path.endsWith("/workers/subdomain")) return Response.json({ result: { subdomain: "fixture" } })
      if (request.method === "PUT" && path.includes("/workers/scripts/")) form = request.body
      else assert.ok(path.endsWith("/subdomain"))
      return Response.json({ result: {} })
    },
  })
  await cf.create({
    id: "art_fixture", entry: "index.html", controlWorker: "control",
    guard: { shell: "https://shell.example.test", release: crypto.randomUUID() },
    assets: {}, manifest: { bindings: [], crons: [] }, serverFiles: {},
  }, { signal: new AbortController().signal })
  const metadata = JSON.parse(await form.get("metadata").text())
  const entry = form.get(metadata.main_module)
  assert.ok(entry)
  const modules = [entry]
  const seen = new Set()
  while (modules.length) {
    const code = await modules.pop().text()
    for (const [, name] of code.matchAll(/^\s*import .*? from "\.\/([^"]+)"/gm)) {
      if (seen.has(name)) continue
      const part = form.get(name)
      assert.ok(part, `unresolved viewer import: ${name}`)
      assert.equal(await part.text(), await readFile(new URL(name, import.meta.url), "utf8"))
      modules.push(part)
      seen.add(name)
    }
  }
  assert.ok(seen.has("guest-placement.mjs"))
})
