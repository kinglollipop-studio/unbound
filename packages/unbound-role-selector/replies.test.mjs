import assert from "node:assert/strict";
import { test } from "node:test";

import { owes, unanswered } from "./replies.mjs";

const asks = (sessionID, name) => ({ type: "user", text: "Why did it stop?", metadata: { sessionOrigin: { sessionID }, "unbound.from": { kind: "agent", sessionID, name } } });
const owner = { type: "user", text: "Thanks", metadata: {} };
const report = { type: "synthetic", text: "Done", metadata: { source: "subagent", childID: "task" } };
const says = (...content) => ({ type: "assistant", content });
const sends = (sessionID, status = "completed") => says({ type: "tool", name: "execute", state: { status, input: { code: `await tools.opencode.session.prompt({ sessionID: "${sessionID}", text: "Found it" })` } } });
const looks = (sessionID) => says({ type: "tool", name: "execute", state: { status: "completed", input: { code: `await tools.opencode.session.read({ sessionID: "${sessionID}" })` } } });

test("the turn after a question brings back who asked, once", () => {
  const note = owes([asks("ses_a", "Harness RSI"), says(), looks("ses_a"), owner, says()]);
  assert.match(note.text, /"Harness RSI" \(session ses_a\)/);
  assert.equal(owes([asks("ses_a"), { type: "synthetic", ...note }, report, says()]), undefined, "said once");
  assert.ok(owes([asks("ses_a"), { type: "synthetic", ...note }, report, says(), asks("ses_a")]), "a new question counts again");
});

test("nothing is said once it has been answered", () => {
  assert.equal(owes([owner, report]), undefined);
  assert.equal(owes([asks("ses_a"), sends("ses_a")]), undefined);
  assert.ok(owes([asks("ses_a"), sends("ses_a", "error")]), "a message that failed is no answer");
  assert.ok(owes([asks("ses_a"), sends("ses_b")]));
});

test("an outcome that was asked for isn't answered again", () => {
  assert.deepEqual(unanswered([owner, sends("ses_b"), asks("ses_b")]), []);
});

test("a new question after an answer counts, in both directions", () => {
  assert.equal(unanswered([asks("ses_a"), sends("ses_a"), asks("ses_a")]).length, 1);
  assert.equal(unanswered([owner, sends("ses_b"), asks("ses_b"), asks("ses_b")]).length, 1);
  assert.equal(unanswered([asks("ses_a"), asks("ses_a"), sends("ses_a")]).length, 0);
});

test("an old message is left alone", () => {
  assert.deepEqual(unanswered([{ ...asks("ses_a"), time: { created: Date.now() - 2 * 86_400_000 } }]), []);
});
