import assert from "node:assert/strict";
import { test } from "node:test";

import { amended, asking, quote, setupAmend } from "./amend.mjs";

const reply = (id, text) => ({ type: "assistant", id, content: [{ type: "text", text }] });
async function tool(messages, earlier) {
  let added;
  await setupAmend({ session: { context: async () => messages }, tool: { transform: async (run) => run({ add: (one) => (added = one) }) } }, earlier && (async () => earlier));
  return async (input) => (await added.execute(input, { sessionID: "s" })).metadata["unbound.update"];
}

test("it finds the newest own message with the words, not the owner's", async () => {
  const use = await tool([reply("a1", "Pick a blue."), { type: "user", id: "u", text: "Pick a blue" }, reply("a2", "Please **pick\na blue**, thanks.")]);
  assert.deepEqual(await use({ words: "pick a blue", now: "Sky blue" }), [{ messageID: "a2", words: "pick\na blue", all: false, now: "Sky blue", by: "agent" }]);
  await assert.rejects(use({ words: "pick a red", now: "x" }), /holds these words/);
});

test("it finds a message from before a compaction", async () => {
  const use = await tool([reply("a2", "Later.")], [{ id: "a1", text: "I need your approval." }, { text: "I need your approval." }]);
  assert.equal((await use({ words: "need your approval", now: "Approved", all: true }))[0].messageID, "a1");
});

test("only the sentence that asked is crossed out, and none when it isn't clear", () => {
  const text = "The shed stands. Which blue should the walls get? The bench comes Friday.";
  assert.equal(asking(text, "Pick a blue for the walls"), "Which blue should the walls get?");
  assert.equal(asking(text, "Sign the permit application"), undefined);
  assert.equal(quote("a.b", "a+b"), "a.b");
  assert.equal(amended({ id: "a", text: "Old" }, [{ messageID: "b", words: "Old", now: "New" }]), "Old");
});
