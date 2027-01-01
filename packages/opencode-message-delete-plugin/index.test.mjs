import assert from "node:assert/strict";
import { createServer } from "node:http";
import test from "node:test";

import plugin from "./index.mjs";
import contract from "./rpc.mjs";

function host(version, options, record = undefined) {
  const hooks = new Map();
  let handlers;
  return {
    hooks, list: (id) => handlers.list({ sessionID: id }),
    ctx: {
      app: { version }, options, location: { directory: "/fixture" },
      storage: { get: async () => record },
      session: {
        hook: async (name, run) => { hooks.set(name, run); },
        get: async () => ({ location: { directory: "/fixture" } }),
      },
      rpc: {
        register: async (definition, callbacks) => {
          assert.equal(definition, contract);
          handlers = callbacks;
          return { events: { emit: async () => {} } };
        },
      },
      event: { subscribe: async function* () {} },
    },
  };
}

test("an unsupported engine does not register hooks even with stored removals", async (t) => {
  const fixture = host("2.6.6", { origin: "http://127.0.0.1:6000" }, {
    revision: 1, removals: [{ root: "msg_hide", ids: ["msg_hide"] }],
  });
  t.after(await plugin.setup(fixture.ctx));
  assert.equal(fixture.hooks.size, 0);
  assert.equal((await fixture.list("ses_fixture")).available, false);
});

test("a message-only snapshot is verified against native or already-isolated recent text", async (t) => {
  const rows = [
    { id: "msg_original", type: "user", text: "keep" },
    { id: "msg_note", type: "synthetic", text: "a preserved note" },
    { id: "msg_hide", type: "user", text: "hide" },
    { id: "msg_checkpoint", type: "compaction", status: "completed" },
  ];
  const wire = createServer((request, response) => {
    assert.ok(request.url.startsWith("/api/session/ses_fixture/message?"));
    response.setHeader("content-type", "application/json");
    response.end(JSON.stringify({ data: [...rows].reverse(), cursor: {} }));
  });
  await new Promise((resolve) => wire.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise((resolve) => wire.close(resolve)));
  const key = "fixture.protected-message-snapshot";
  const symbol = Symbol.for(key);
  const snapshots = new WeakMap();
  globalThis[symbol] = snapshots;
  t.after(() => { delete globalThis[symbol]; });
  const fixture = host("2.6.7", { origin: `http://127.0.0.1:${wire.address().port}`, preservedMessagesKey: key }, {
    revision: 1, removals: [{ root: "msg_hide", ids: ["msg_hide"] }],
  });
  t.after(await plugin.setup(fixture.ctx));
  const block = (recent) => `<conversation-checkpoint>\n\n<summary>\nkeep old summary\n</summary>\n\n<recent-context>\n${recent}\n</recent-context>\n</conversation-checkpoint>`;
  const tools = { keep: { description: "unchanged" } };
  const system = [{ type: "text", text: "unchanged" }];
  const project = (recent) => [{ id: "msg_checkpoint", role: "user", content: [{ type: "text", text: block(recent) }], metadata: { keepID: "msg_original" } }];
  for (const note of ["", "\n\n[Synthetic context]: a preserved note"]) {
    const prefix = `[User]: keep${note}`;
    const full = `${prefix}\n\n[User]: hide`;
    const event = { sessionID: "ses_fixture", messages: project("[User]: keep\n\n[Synthetic context]: a preserved note\n\n[User]: hide"), system, tools };
    const saved = { messages: project(full), tools };
    snapshots.set(event, saved);
    await fixture.hooks.get("context")(event);
    assert.equal(saved.messages[0].content[0].text, block(prefix));
    assert.equal(saved.tools, tools);
    assert.equal(event.system, system);
  }
});