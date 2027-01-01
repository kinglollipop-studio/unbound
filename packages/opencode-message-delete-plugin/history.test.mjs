import assert from "node:assert/strict";
import test from "node:test";

import { filterMessages, hideGroup, recentText, rewriteRecent, rewriteTitle } from "./history.mjs";

const user = (id, text) => ({ id, type: "user", text });
const reply = (id, content = [], completed = 100) => ({ id, type: "assistant", content, time: { completed } });
const text = (text) => ({ type: "text", text });
const checkpoint = (recent) => `<conversation-checkpoint>\n\n<summary>\nold summary\n</summary>\n\n<recent-context>\n${recent}\n</recent-context>\n</conversation-checkpoint>`;

test("only the selected settled exchange or the selected reply is hidden", () => {
  const rows = [user("u", "one"), reply("a"), reply("b"), { type: "idle" }, reply("background"), user("v", "two"), reply("c")];
  assert.deepEqual(hideGroup(rows, "u"), ["u", "a", "b"]);
  assert.deepEqual(hideGroup(rows, "a"), ["a"]);
  assert.deepEqual(hideGroup(rows, "v"), ["v", "c"]);
  assert.equal(hideGroup(rows, "background-absent"), undefined);
  assert.equal(hideGroup([user("u", "one"), { ...reply("a"), time: {} }], "u"), undefined);
  assert.equal(hideGroup([reply("a", [{ type: "tool", state: { status: "running" } }])], "a"), undefined);
});

test("filters exactly the results of hidden assistant calls, without rewriting other messages", () => {
  const later = { id: "next", role: "user", content: [text("keep")] };
  const keep = { id: "keep", role: "assistant", content: [{ type: "tool-call", id: "keep-call" }] };
  const result = { role: "tool", content: [{ type: "tool-result", id: "hide-call" }, { type: "tool-result", id: "keep-call" }] };
  const rows = [keep, { id: "hide", role: "assistant", content: [{ type: "tool-call", id: "hide-call" }] }, result, later];
  const output = filterMessages(rows, new Set(["hide"]));
  assert.equal(output[0], keep);
  assert.deepEqual(output[1].content, [result.content[1]]);
  assert.equal(output[2], later);
  assert.equal(filterMessages(rows, new Set(["not there"])), rows);
});

test("recent text is matched as a whole ordered projection, so identical messages stay distinct", () => {
  const rows = [user("first", "same\n\n[User]: misleading"), user("keep", "unrelated"), user("last", "same\n\n[User]: misleading")];
  const original = checkpoint(rows.map(recentText).join("\n\n"));
  assert.equal(rewriteRecent(original, rows, new Set(["last"])), checkpoint(rows.slice(0,2).map(recentText).join("\n\n")));
  assert.equal(rewriteRecent(original, rows, new Set(["first"])), checkpoint(rows.slice(1).map(recentText).join("\n\n")));
  assert.equal(rewriteRecent(original, rows.slice(1), new Set(["last"])), undefined);
  assert.equal(rewriteRecent(original, rows, new Set(["no change"])), original);
  assert.equal(rewriteRecent(checkpoint("[User]: only"), [user("first","only")], new Set(["first"])), "<conversation-checkpoint>\n\n<summary>\nold summary\n</summary>\n</conversation-checkpoint>");
});

test("stock tool truncation counts code points, and deleting the reply takes its tool result", () => {
  const long = "x".repeat(1249) + "🙂" + "discard this";
  const tool = { type: "tool", name: "read", state: { status: "completed", input: { path: "a" }, content: [text(long)] } };
  const rendered = recentText(reply("tool", [tool]));
  assert.equal(rendered, `[Assistant tool call]: read({"path":"a"})\n[Tool result]: ${"x".repeat(1249)}🙂\n[truncated]`);
  const rows = [user("keep","keep"), reply("tool", [tool])];
  assert.equal(rewriteRecent(checkpoint(rows.map(recentText).join("\n\n")), rows, new Set(["tool"])), checkpoint("[User]: keep"));
});

test("retitle removes a verified first message and preserves a matching recent message", () => {
  const rows = [user("first", "same"), user("second", "same"), reply("reply", [text("keep")])];
  const wrap = (body) => `Here is the conversation so far:\n\n<conversation>\n${body}\n</conversation>\n\nCurrent title: Working chat\nReply with only a different title.`;
  const raw = wrap("Original request:\nsame\n\nRecent conversation:\nUser: same\n\nAssistant: keep");
  assert.equal(rewriteTitle(raw, rows[0], rows, "Working chat", new Set(["first"])), wrap("Recent conversation:\nUser: same\n\nAssistant: keep"));
  assert.equal(rewriteTitle(raw, rows[0], rows, "Working chat", new Set(["second"])), wrap("Original request:\nsame\n\nRecent conversation:\nAssistant: keep"));
  assert.equal(rewriteTitle(raw+"?", rows[0], rows, "Working chat", new Set(["first"])), undefined);
});

test.skip("stock 2.6.7 second-compaction overflow retry uses raw previous checkpoint text after hooks (known limit; see stock test)");
test("reused provider tool IDs don't remove another reply's result", () => {
  const assistant = (id) => ({ id, role: "assistant", content: [{ type: "tool-call", id: "reused" }] });
  const result = { role: "tool", content: [{ type: "tool-result", id: "reused" }] };
  const keep = assistant("keep");
  assert.deepEqual(filterMessages([keep, result, assistant("hidden"), result], new Set(["hidden"])), [keep, result]);
});
