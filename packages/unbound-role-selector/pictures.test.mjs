import assert from "node:assert/strict";
import test from "node:test";
import { nameFor, setupPictures } from "./pictures.mjs";

async function run(tool, input) {
  let hook;
  await setupPictures({ tool: { hook: async (_, fn) => { hook = fn; } } });
  const event = { tool, input: Object.freeze(input) };
  await hook(event);
  return event.input;
}

test("a picture and a video without a path go into the project", async () => {
  assert.match((await run("generate_image", { prompt: "A lighthouse at dusk" })).path, /^Pictures\/a-lighthouse-at-dusk-[0-9a-f]{6}$/);
  assert.match((await run("generate_video", { prompt: "Waves" })).path, /^Videos\/waves-[0-9a-f]{6}\.mp4$/);
});
test("a chosen path and other tools stay as they are", async () => {
  assert.equal((await run("generate_image", { prompt: "x", path: "a.png" })).path, "a.png");
  assert.deepEqual(await run("write", { content: "x" }), { content: "x" });
});
test("a prompt can't leave the folder or make an endless name", () => {
  assert.equal(nameFor("../../etc/passwd"), "etc-passwd");
  assert.equal(nameFor("!!!"), "untitled");
  assert.equal(nameFor("Été à Paris"), "ete-a-paris");
  assert.equal(nameFor("x".repeat(400)), "untitled");
});
