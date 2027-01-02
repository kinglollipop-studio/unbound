import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, mkdir, writeFile, rm, stat, symlink } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { __test } from "./index.mjs";

async function fixture(t) {
  const dir = await mkdtemp(path.join(os.tmpdir(), "film-cleanup-"));
  const env = { XDG_CONFIG_HOME: path.join(dir, "config"), UNBOUND_FILM_TOOLS: path.join(dir, "tools") };
  const previous = Object.fromEntries(Object.keys(env).map((key) => [key, process.env[key]]));
  Object.assign(process.env, env);
  t.after(async () => {
    for (const [key, value] of Object.entries(previous)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
    await rm(dir, { recursive: true, force: true });
  });
  const global = path.join(env.XDG_CONFIG_HOME, "opencode"), project = path.join(dir, "project");
  const runtime = path.join(env.UNBOUND_FILM_TOOLS, "bloodmotion", "0.6.0");
  for (const folder of [global, project, runtime]) await mkdir(folder, { recursive: true });
  await writeFile(path.join(runtime, ".ready"), "bloodmotion 0.6.0 from fixture\n");
  const pin = { plugins: ["file:/packages/unbound-opencode-bloodmotion-0.1.0.tgz"] };
  const config = (where, file, value) => writeFile(path.join(where, file), JSON.stringify(value));
  const disposing = async (list = async () => ({ data: [], cursor: {} })) => {
    return (await __test.registerRuntimeUse({ location: { directory: project }, session: { list } })).cleanup;
  };
  return { dir, global, project, runtime, pin, config, disposing };
}

test("JSON-only installs clean the owned runtime and interrupted temporary folder on removal", async (t) => {
  const { global, runtime, pin, config, disposing } = await fixture(t);
  const scratch = runtime + ".tmp-2147483000-1700000000000";
  const unrelated = path.join(path.dirname(runtime), "notes");
  await mkdir(scratch);
  await writeFile(path.join(scratch, ".unbound-film-download"), "bloodmotion 0.6.0\n");
  const unmarked = runtime + ".tmp-2147483000-1700000000001";
  await mkdir(unmarked);
  await mkdir(unrelated);
  await config(global, "opencode.json", pin);
  const cleanup = await disposing();
  await config(global, "opencode.json", { plugins: [] });
  assert.equal(await cleanup(), true);
  await assert.rejects(stat(runtime), { code: "ENOENT" });
  await assert.rejects(stat(scratch), { code: "ENOENT" });
  assert.ok((await stat(unrelated)).isDirectory());
  assert.ok((await stat(unmarked)).isDirectory());
});

for (const layer of ["the second global file", "the project settings"]) {
  test("keeps the runtime when still named in " + layer, async (t) => {
    const { global, project, runtime, pin, config, disposing } = await fixture(t);
    await config(global, "opencode.jsonc", pin);
    const cleanup = await disposing();
    await config(global, "opencode.jsonc", { plugins: [] });
    await config(layer === "the second global file" ? global : project, "opencode.json", pin);
    assert.equal(await cleanup(), false);
    assert.ok((await stat(runtime)).isDirectory());
  });
}

test("retains a runtime and lock when a real installer still owns them", async (t) => {
  const { global, runtime, pin, config, disposing } = await fixture(t);
  await config(global, "opencode.jsonc", pin);
  const cleanup = await disposing();
  await config(global, "opencode.jsonc", { plugins: [] });
  const lock = runtime + ".lock";
  await mkdir(lock);
  await writeFile(path.join(lock, "owner.json"), JSON.stringify({
    pid: process.pid, token: "fixture", host: os.hostname(), startedAt: Date.now(),
  }));
  assert.equal(await cleanup(), false);
  assert.ok((await stat(lock)).isDirectory());
});

test("leaves a linked tool directory and its target untouched", async (t) => {
  const { dir, global, runtime, pin, config, disposing } = await fixture(t);
  await config(global, "opencode.jsonc", pin);
  const cleanup = await disposing();
  await config(global, "opencode.jsonc", { plugins: [] });
  const victim = path.join(dir, "unrelated");
  await mkdir(path.join(victim, "0.6.0"), { recursive: true });
  await rm(path.dirname(runtime), { recursive: true });
  await symlink(victim, path.dirname(runtime));
  assert.equal(await cleanup(), false);
  assert.ok((await stat(path.join(victim, "0.6.0"))).isDirectory());
});
test("keeps the runtime for a closed project discovered from native OpenCode sessions", async (t) => {
  const { dir, global, runtime, pin, config, disposing } = await fixture(t);
  const other = path.join(dir, "other-project");
  await mkdir(other);
  await config(global, "opencode.json", pin);
  await config(other, "opencode.jsonc", pin);
  const cleanup = await disposing(async () => ({ data: [{ location: { directory: other } }], cursor: {} }));
  await config(global, "opencode.json", { plugins: [] });
  assert.equal(await cleanup(), false);
  assert.ok((await stat(runtime)).isDirectory());
});

test("keeps the runtime when the native project inventory is unavailable", async (t) => {
  const { global, runtime, pin, config, disposing } = await fixture(t);
  await config(global, "opencode.json", pin);
  const cleanup = await disposing(async () => { throw new Error("inventory unavailable"); });
  await config(global, "opencode.json", { plugins: [] });
  assert.equal(await cleanup(), false);
  assert.ok((await stat(runtime)).isDirectory());
});

test("does not remove the runtime if a dead parent might have left a detached render", async (t) => {
  const { global, runtime, pin, config, disposing } = await fixture(t);
  await config(global, "opencode.json", pin);
  const cleanup = await disposing();
  await writeFile(path.join(path.dirname(runtime), ".using-2147483000-abc"), os.hostname());
  await config(global, "opencode.json", { plugins: [] });
  assert.equal(await cleanup(), false);
  assert.ok((await stat(runtime)).isDirectory());
});
test("a deleted chat folder does not block cleanup, but its surviving parent settings still count", async (t) => {
  const { global, project, runtime, pin, config, disposing } = await fixture(t);
  await config(global, "opencode.json", pin);
  const deleted = path.join(project, "old", "worktree");
  const register = () => disposing(async () => ({ data: [{ location: { directory: deleted } }], cursor: {} }));
  const first = await register();
  const second = await register();
  await config(global, "opencode.json", { plugins: [] });
  await config(project, "opencode.jsonc", pin);
  assert.equal(await first(), false);
  assert.ok((await stat(runtime)).isDirectory());
  await rm(path.join(project, "opencode.jsonc"));
  assert.equal(await second(), true);
  await assert.rejects(stat(runtime), { code: "ENOENT" });
});

test("a dangling project link remains uncertain and keeps the runtime", async (t) => {
  const { global, project, runtime, pin, config, disposing } = await fixture(t);
  await config(global, "opencode.json", pin);
  const link = path.join(project, "unknown");
  await symlink(path.join(project, "missing-target"), link);
  const cleanup = await disposing(async () => ({
    data: [{ location: { directory: path.join(link, "worktree") } }], cursor: {},
  }));
  await config(global, "opencode.json", { plugins: [] });
  assert.equal(await cleanup(), false);
  assert.ok((await stat(runtime)).isDirectory());
});