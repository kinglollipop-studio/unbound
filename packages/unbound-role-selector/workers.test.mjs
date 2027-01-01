import assert from "node:assert/strict";
import { test } from "node:test";

import { hasChild, workerRunning } from "./workers.mjs";

test("a running worker on the first page skips the remaining reads", async () => {
  const queries = [];
  const ctx = { session: { list: async (query) => {
    queries.push(query);
    return { data: [{ time: { busy: 2 } }], cursor: { next: "opaque" } };
  } } };
  assert.equal(await hasChild(ctx, "root", workerRunning), true);
  assert.deepEqual(queries, [{ parentID: "root", archived: false, order: "asc", limit: 200 }]);
});

test("a short page is not proof of inactivity, and only native continuation reaches its child", async () => {
  const queries = [];
  const ctx = { session: { list: async (query) => {
    queries.push(query);
    return !query.cursor ? { data: [], cursor: { next: "opaque" } } :
      { data: [{ time: { busy: 2, idle: 1 } }], cursor: { next: "tail" } };
  } } };
  assert.equal(await hasChild(ctx, "root", workerRunning), true);
  assert.deepEqual(queries.slice(1), [{ cursor: "opaque", limit: 400 }]);
});

test("an unreadable or repeated page cannot certify that all workers stopped", async () => {
  const idle = { data: [{ time: { idle: 3 } }], cursor: { next: "opaque" } };
  for (const next of [undefined, { ...idle }, new Error("second page unavailable")]) {
    const ctx = { session: { list: async ({ cursor }) => {
      if (!cursor) return idle;
      if (next instanceof Error) throw next;
      return next;
    } } };
    await assert.rejects(() => hasChild(ctx, "root", workerRunning), /worker list|page unavailable/);
  }
});

test("the native plugin's null cursor ends a small finished list", async () => {
  const ctx = { session: { list: async () => ({ data: [], cursor: { previous: null, next: null } }) } };
  assert.equal(await hasChild(ctx, "root", workerRunning), false);
});

test("a worker starting behind the cursor is found before a multi-page negative is trusted", async () => {
  const initial = Array.from({ length: 200 }, (_, i) => ({ id: `worker-${i}`, time: { idle: 1 } }));
  const tail = { id: "last", time: { idle: 1 } };
  const queries = [];
  const ctx = { session: { list: async (query) => {
    queries.push(query);
    if (query.cursor === "end") return { data: [], cursor: { next: null } };
    if (query.cursor === "tail") return { data: [tail], cursor: { next: "end" } };
    if (query.limit === 200) return { data: initial, cursor: { next: "tail" } };
    return { data: [{ ...initial[0], time: { idle: 1, busy: 2 } }, ...initial.slice(1), tail] };
  } } };
  assert.equal(await hasChild(ctx, "root", workerRunning), true);
  assert.equal(queries.at(-1).limit, 202);
});
