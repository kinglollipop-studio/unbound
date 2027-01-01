import assert from "node:assert/strict";
import { test } from "node:test";
import { guarded } from "./index.mjs";

test("an error in a hook is logged and never reaches OpenCode", async (t) => {
  const logged = t.mock.method(console, "error", () => {});
  const hooks = [];
  const domain = () => Object.freeze({ hook: async (...args) => void hooks.push(args), get: async () => "session" });
  const ctx = guarded(Object.freeze({ session: domain(), tool: domain(), shell: domain(), permission: domain(), options: { a: 1 } }));
  for (const name of ["session", "tool", "shell", "permission"]) {
    await ctx[name].hook("one", () => { throw new Error("now"); });
    await ctx[name].hook("two", async () => { throw new Error("later"); });
  }
  for (const [, run] of hooks) assert.equal(await run({}), undefined);
  assert.equal(logged.mock.callCount(), 8);
  assert.equal(await ctx.session.get(), "session");
  assert.deepEqual(ctx.options, { a: 1 });
});

test("a hook still changes its event, and keeps its options", async () => {
  let args;
  const ctx = guarded({ session: { hook: async (...all) => void (args = all) } });
  await ctx.session.hook("context", (event) => { event.done = true; }, { providerID: "x" });
  const event = {};
  await args[1](event);
  assert.equal(event.done, true);
  assert.deepEqual(args[2], { providerID: "x" });
});
