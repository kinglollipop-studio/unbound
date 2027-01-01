import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import { EDITS, OWN, editBase } from "./base.mjs";

const [delegation, helpers, reading] = EDITS;

test("changes the lines that work against the roles and keeps the rest", () => {
  const system = [{ type: "text", text: `Before\n${delegation.from}\n${reading.from}\nAfter`, cache: true }, { type: "text", text: delegation.from }];
  editBase(system, "coordinator");
  assert.deepEqual(system, [{ type: "text", text: `Before\n${delegation.to}\n${reading.to}\nAfter`, cache: true }, { type: "text", text: delegation.from }]);
});

test("leaves a worker's own reading alone", () => {
  const system = [{ type: "text", text: `${delegation.from} ${reading.from}` }];
  editBase(system, "worker");
  assert.equal(system[0].text, `${helpers.to} ${reading.from}`);
});

test("does nothing when OpenCode's wording is different or missing", () => {
  const system = [{ type: "text", text: "Something else" }];
  const same = system[0];
  editBase(system, "coordinator");
  assert.equal(system[0], same);
  editBase([], "coordinator");
});

test("says once that a reworded line is no longer corrected", (t) => {
  const log = t.mock.method(console, "error", () => {});
  for (let n = 0; n < 2; n++) editBase([{ type: "text", text: "# Delegation\n\nNew wording" }], "worker");
  assert.equal(log.mock.callCount(), 1);
});

// Before an OpenCode update:  OPENCODE=<the new program file> node --test base.test.mjs
test("the OpenCode version in use still has every line", { skip: !process.env.OPENCODE && "set OPENCODE to the program file" }, async () => {
  const program = await readFile(process.env.OPENCODE);
  for (const edit of EDITS) assert.ok(program.includes(edit.from), edit.from);
});

test("Unbound's own prompt keeps the harness section and the role's part, and nothing else", () => {
  const stock = "You are an AI agent running in OpenCode.\n\n# Harness\n- Background work\n- Use the edit tool\n\n# Personality\n\nCurious.";
  for (const role of ["coordinator", "worker"]) {
    const system = [{ type: "text", text: stock }];
    editBase(system, role, "own");
    assert.match(system[0].text, /^You are an AI agent in Unbound.*\n\n# Harness\n- Background work\n- Use the edit tool\n\n# Who you are\n/);
    assert.doesNotMatch(system[0].text, /Personality|Curious/);
    assert.ok(system[0].text.endsWith(OWN[role]));
  }
});

test("an agent with a prompt of its own keeps it", () => {
  const system = [{ type: "text", text: "You search files." }];
  editBase(system, "worker", "own");
  assert.equal(system[0].text, "You search files.");
});
