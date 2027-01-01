import test from "node:test"
import assert from "node:assert/strict"
import { avoidFolders } from "./index.mjs"

test("the default off-limits list is empty", () => {
  assert.deepEqual(avoidFolders({}), [])
  assert.deepEqual(avoidFolders(), [])
})

test("explicit off-limits folders from options are kept", () => {
  const configured = ["Server backup", "Nightly"]
  const avoid = avoidFolders({ avoid: configured })
  assert.deepEqual(avoid, ["Server backup", "Nightly"])
  assert.notEqual(avoid, configured)
})

test("malformed off-limits options are rejected instead of becoming neutral", () => {
  for (const avoid of ["Server backup", [""], [1]]) {
    assert.throws(() => avoidFolders({ avoid }), /list of folder names/)
  }
})
