import assert from "node:assert/strict";
import { test } from "node:test";
import { repairInputBlocks } from "./codemode-end.mjs";
import roleSelector from "./index.mjs";

test("repairs one closing comment and keeps every other byte", () => {
  const code = "\r\n  // @input: draft << 'END'\r\n café  \r\nEND \nEND\r\r\n\t// END \r\nreturn inputs.draft\n";
  assert.equal(repairInputBlocks(code), code.replace("\t// END \r\n", "END\r\n"));
  assert.equal(repairInputBlocks("//@input:$x<<$END\n//$END"), "//@input:$x<<$END\n$END");
  assert.equal(repairInputBlocks('// @input: note <<"DONE_2"\n// DONE_2\n'), '// @input: note <<"DONE_2"\nDONE_2\n');
});

test("follows several blocks and treats directives inside a closed block as text", () => {
  const code = [
    "// @input: first <<FIRST", "// @input: example <<END", "// END", "FIRST", "",
    "// @input: draft <<END", "text", "// END", "// @input: extra <<MORE", "// MORE",
    "return [inputs.first, inputs.draft, inputs.extra]",
  ].join("\n");
  const repaired = code.replace("text\n// END\n", "text\nEND\n").replace("\n// MORE\n", "\nMORE\n");
  assert.equal(repairInputBlocks(code), repaired);
  assert.equal(repairInputBlocks(repaired), repaired);
});

test("preserves exact closers, even after a comment or after code has started", () => {
  const code = "// @input: first <<END\r\n// END\r\nreturn 1\r\nEND\r\n"
    + "return inputs.first\n// @input: later <<END\n// END\nEND\n";
  assert.equal(repairInputBlocks(code), code);
});

test("leaves plain comments, inexact matches and ambiguous endings alone", () => {
  for (const code of [
    "// Intro\n// @input: draft <<END\n// END\nreturn 1",
    "return 1\n// @input: draft <<END\n// END",
    "// @input: draft <<'END\"\n// END\nreturn 1",
    "// @input: bad-name <<END\n// END\nreturn 1",
    "// @input: draft <<END\n// END now\n// end\n// END2\n// 'END'\nEND \n END",
    "// @input: draft <<END\n// END\nplain text\n// END\nreturn inputs.draft",
    "// @input: draft <<END\n// END\n// @input: other <<MISSING\ntext",
    "// @input: draft <<END\n// END\n// @input: draft <<OTHER\nOTHER",
  ]) assert.equal(repairInputBlocks(code), code);
});

test("registers a guarded execute hook and preserves the rest of the input", async (t) => {
  const logged = t.mock.method(console, "error", () => {});
  const hooks = [];
  await roleSelector.setup({
    options: {
      ledger: false, dialogue: false, approvals: false, memory: false, senders: false, places: false,
      projects: false, repositories: false, pictures: false, overview: false, finish: false, alerts: false,
      updates: { enabled: false },
    },
    session: { hook: async () => {} },
    tool: { hook: async (name, run) => { assert.equal(name, "execute.before"); hooks.push(run); } },
  });
  const before = async (event) => { for (const run of hooks) await run(event); };
  const original = Object.freeze({ code: "// @input: x <<END\n// END", timeout: 5000, background: false });
  const event = { tool: "execute", input: original };
  await before(event);
  assert.deepEqual(event.input, { ...original, code: "// @input: x <<END\nEND" });

  for (const [tool, input] of [["write", original], ["execute", event.input], ["execute", { code: 1 }]]) {
    const other = { tool, input };
    await before(other);
    assert.equal(other.input, input);
  }
  const fixed = Object.freeze({ tool: "execute", input: original });
  await before(fixed);
  assert.equal(fixed.input, original);
  assert.equal(logged.mock.callCount(), 1);
});
