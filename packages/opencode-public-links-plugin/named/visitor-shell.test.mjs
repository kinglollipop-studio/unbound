import assert from "node:assert/strict"
import test from "node:test"
import { namedShell } from "./visitor-shell.mjs"
import { namedSandbox } from "./workspace.mjs"

test("named shell explains local saves and renders only the shared sandbox", () => {
  const document = namedShell("nonce", "/s/notes/document/one", "one",
    { person: "verified-person", scope: "grant", share: "notes", shareBase: "/s/notes" })
  assert.match(document, /Saved in this browser only\. Your browser may delete saved work\./)
  assert.match(document, /Keep this tab open to keep any edits you haven’t saved/)
  assert.match(document, /\/s\/notes\/document\/one/)
  assert.doesNotMatch(namedSandbox, /allow-popups|allow-same-origin/)
  assert.ok(document.includes(JSON.stringify(namedSandbox)))
})

test("all renderer arguments emitted into HTML are escaped", () => {
  const ending = "</script><x>extra"
  const document = namedShell('nonce" test="yes', ending, ending,
    { person: ending, scope: ending, share: ending, shareBase: ending })
  assert.doesNotMatch(document, /<x>extra|nonce" test="yes/)
  assert.equal(document.match(/<\/script>/g).length, 1)
})
