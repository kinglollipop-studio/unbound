import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, mkdir, symlink, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import plugin, { __test } from "./index.mjs";
import { environment } from "./install.mjs";

async function fixture(t) {
  const dir = await mkdtemp(path.join(os.tmpdir(), "bloodshot-policy-"));
  t.after(async () => (await import("node:fs/promises")).rm(dir, { recursive: true, force: true }));
  const root = path.join(dir, "project");
  const source = path.join(dir, "source");
  await mkdir(root);
  await mkdir(source);
  await symlink(dir, path.join(root, "outside"));
  await mkdir(path.join(root, "out"));
  await symlink(path.join(root, "out"), path.join(root, "inside"));
  await writeFile(path.join(dir, "notes.blood"), "namespace bloodshot.notes\n");
  return { root, source, dir };
}

async function tool(root) {
  let entry;
  await plugin.setup({
    location: { directory: root },
    skill: { transform: (f) => f({ get: () => true }) },
    tool: { transform: (f) => f({ add: (value) => { entry = value; } }) },
  });
  return entry;
}

test("a render subprocess gets only allowed environment variables", async (t) => {
  const { dir } = await fixture(t);
  const names = ["OPENCODE_PASSWORD", "DEMO_API_KEY", "NODE_OPTIONS", "BASH_ENV", "EXTRA_FILM_SETTING"];
  const old = names.map((name) => process.env[name]);
  t.after(() => names.forEach((name, i) => old[i] === undefined ? delete process.env[name] : process.env[name] = old[i]));
  for (const name of names) process.env[name] = "example-value";
  const env = await environment(dir);
  for (const name of names) assert.equal(Object.hasOwn(env, name), false, name);
  assert.ok(env.PATH);
  assert.equal(env.HOME, path.join(dir, "state", "home"));
});

test("staging refuses a source link leading out of the project", async (t) => {
  const { root, source } = await fixture(t);
  await assert.rejects(__test.stageFilm(root, source, "outside/notes.blood"), /inside the project/);
});

for (const [summary, args, expected] of [
  ["absolute output paths", (dir) => ["render", path.join(dir, "absolute.mp4")], /relative path/],
  ["output links leading out of the project", () => ["render", "outside/clip.mp4"], /inside the project/],
  ["unknown options", () => ["render", "out/clip.mp4", "--unknown-option"], /Run .*help/],
  ["help mixed with render options", () => ["render", "out/clip.mp4", "--help"], /help.*alone/],
]) {
  test("rejects " + summary + " before setup", async (t) => {
    const { root, dir } = await fixture(t);
    const entry = await tool(root);
    const result = entry.execute({ arguments: args(dir), film: "out/film.blood" }, { signal: AbortSignal.abort() });
    await assert.rejects(result, expected);
  });
}