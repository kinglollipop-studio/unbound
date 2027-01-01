import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { quietExample, quietSuffix } from "./quiet-suffix.mjs";
import { mixedQuietOrders } from "./quiet-suffix-cases.mjs";

const message = (...chunks) => ({
  type: "assistant", finish: "stop", content: chunks.map((text) => ({ type: "text", text })),
});
const prefix = "The sample matches.";
const marker = "<quiet>No update.</quiet>";

test("Role and On-Screen carry the same quiet-suffix rules", () => {
  const role = readFileSync(new URL("./quiet-suffix.mjs", import.meta.url), "utf8");
  const onscreen = readFileSync(new URL("../opencode-onscreen-plugin/quiet-suffix.mjs", import.meta.url), "utf8");
  assert.equal(onscreen, role);
});

test("recognizes the exact marker across CRLF and split text parts", () => {
  const expected = { prefix, marker, body: `${prefix}\r\n${marker}` };
  for (let split = 1; split < marker.length; split++) {
    const reply = message(prefix, "\r\n", marker.slice(0, split), marker.slice(split), "\r\n");
    assert.deepEqual(quietSuffix(reply), expected);
    assert.equal(quietSuffix({ ...reply, finish: "tool-calls" }), undefined);
  }
});

test("only the exact canonical line can hide the preceding reply", () => {
  for (const closing of ["<quiet>Inventory unchanged.</quiet>", "<quiet>The backup failed; renew the key.</quiet>",
    "<quiet>no update.</quiet>", "<QuIeT>No update.</quiet>", ` ${marker}`, `${marker} `]) {
    assert.equal(quietSuffix(message(prefix + "\n", closing)), undefined, closing);
  }
});

test("a substantive wrapper vetoes folding in every order and part layout", () => {
  for (const { order, layout, parts, folds } of mixedQuietOrders) {
    assert.equal(!!quietSuffix(message(...parts)), folds, `${order}, ${layout}`);
  }
});

test("code, quotation, HTML, and inline mentions are not quiet suffixes", () => {
  for (const literal of [
    `${prefix} ${marker}`, `${prefix}\n${marker}\nMore words.`, `${prefix}\n\x60${marker}\x60`,
    `Use \x60the spelling\n${marker}\n\x60 literally.`, `${prefix}\n## ${marker}`, `${prefix}\n> ${marker}`,
    `> Here is an example.\n${marker}`, `${prefix}\n\\${marker}`, `\x60\x60\x60\x60xml\n${marker}`,
    `~~~xml\n${marker}\n~~~`, `${prefix}\n    ${marker}`, `${prefix}\n\t${marker}`,
    `<pre>\n${marker}`, `<!--\n${marker}`, `For example:\n${marker}`,
  ]) assert.equal(quietSuffix(message(literal)), undefined, literal);
  assert.equal(quietSuffix(message(marker)), undefined, "preserve the existing whole-wrapper behavior");
});

test("a colon introducing the last line makes the tag an example", () => {
  for (const separator of ["\n", "\r\n\r\n"]) {
    assert.equal(quietSuffix(message("Workers now end with this line:  " + separator + marker)), undefined);
  }
  const example = "<quiet>Example words.</quiet>";
  const intro = "Workers now end with this line:";
  assert.equal(quietExample(message(`${intro}\n${example}`)), `${intro}\n${example}`);
  assert.equal(quietExample(message(intro, example)), `${intro}\n${example}`);
});
