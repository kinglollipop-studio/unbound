import assert from "node:assert/strict";
import { test } from "node:test";

import { emojiOf, setupReactions } from "./reactions.mjs";

async function tool(messages) {
  let added;
  await setupReactions({ tool: { transform: async (run) => run({ add: (one) => (added = one) }) }, session: { context: async () => messages } });
  return (input) => added.execute(input, { sessionID: "s" });
}
const user = (id, text, metadata) => ({ type: "user", id, text, metadata });

test("reacts to the owner's latest message, never another agent's", async () => {
  const react = await tool([
    user("m1", "Fix the login page"), user("m2", "Fix the menu"), user("m3", "Fix it", { "unbound.from": { kind: "agent" } }),
    user("m4", "Passing on", { sessionOrigin: { sessionID: "x" } }), { type: "synthetic", id: "m5", text: "Fix the login page" }, { type: "assistant", id: "m6", content: [] },
  ]);
  assert.deepEqual((await react({ emoji: "👀" })).metadata, { "unbound.reaction": { emoji: "👀", messageID: "m2" } });
  assert.equal((await react({ emoji: "👍", words: "login page" })).output.messageID, "m1");
  assert.equal((await react({ emoji: "👍", words: "Fix the" })).output.messageID, "m2", "the newest match wins");
  await assert.rejects(react({ emoji: "👍", words: "sign-up" }), /Copy them exactly/);
  await assert.rejects((await tool([]))({ emoji: "👍" }), /no message from the owner/);
});

test("takes one emoji and nothing else", async () => {
  for (const emoji of ["👍", "👍🏽", "❤️", "👩‍💻", "🇺🇸"]) assert.equal(emojiOf(emoji), emoji);
  assert.equal(emojiOf(" ❤ "), "❤️");
  for (const text of ["", "ok", "👍👍", "👍 nice", ":+1:", "1"]) assert.equal(emojiOf(text), undefined, text);
});
