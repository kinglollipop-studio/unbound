import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtemp, mkdir, writeFile, readFile, utimes, rm, stat, chmod } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { __test as indexHooks } from "./index.mjs";
import { __test as installHooks } from "./install.mjs";

async function tempDir() {
  return await mkdtemp(path.join(os.tmpdir(), "openfilm-plugin-test-"));
}

function deadPid() {
  const result = spawnSync(process.execPath, ["-e", "process.exit(0)"]);
  return result.pid;
}

async function alive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error.code === "EPERM";
  }
}

async function waitGone(pid, ms = 4000) {
  const deadline = Date.now() + ms;
  while (Date.now() < deadline) {
    if (!(await alive(pid))) return true;
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  return !(await alive(pid));
}

test("reclaims a lock whose owner process ended", async () => {
  const dir = await tempDir();
  try {
    const lock = path.join(dir, "openfilm.lock");
    await mkdir(lock);
    await writeFile(path.join(lock, "owner.json"), JSON.stringify({
      pid: deadPid(), token: "dead", host: os.hostname(), start: "", startedAt: Date.now(),
    }));
    const token = await installHooks.acquireLock(lock, 1000);
    const owner = JSON.parse(await readFile(path.join(lock, "owner.json"), "utf8"));
    assert.equal(owner.pid, process.pid);
    assert.equal(owner.token, token);
    await installHooks.releaseLock(lock, token);
    await assert.rejects(stat(lock), { code: "ENOENT" });
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("reclaims an abandoned lock directory without an owner file", async () => {
  const dir = await tempDir();
  try {
    const lock = path.join(dir, "openfilm.lock");
    await mkdir(lock);
    const old = new Date(Date.now() - 120000);
    await utimes(lock, old, old);
    const token = await installHooks.acquireLock(lock, 1000);
    assert.ok(token);
    await installHooks.releaseLock(lock, token);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("does not steal a lock held by a live process", async () => {
  const dir = await tempDir();
  try {
    const lock = path.join(dir, "openfilm.lock");
    await mkdir(lock);
    await writeFile(path.join(lock, "owner.json"), JSON.stringify({
      pid: process.pid, token: "live", host: os.hostname(), start: "", startedAt: Date.now(),
    }));
    await assert.rejects(installHooks.acquireLock(lock, 300), /Another OpenFilm runtime install is already running/);
    const owner = JSON.parse(await readFile(path.join(lock, "owner.json"), "utf8"));
    assert.equal(owner.token, "live");
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("creates a project id for a new film folder and keeps an existing one", async () => {
  const dir = await tempDir();
  try {
    const fresh = path.join(dir, "fresh-film");
    await indexHooks.ensureProject(fresh);
    const idFile = path.join(fresh, ".openfilm", "id");
    const id = (await readFile(idFile, "utf8")).trim();
    assert.match(id, /^[\w-]{6,40}$/);
    assert.equal(await readFile(path.join(fresh, ".openfilm", "opened"), "utf8"), "");
    assert.equal(await readFile(path.join(fresh, ".openfilm", ".gitignore"), "utf8"), "*\n");
    await indexHooks.ensureProject(fresh);
    assert.equal((await readFile(idFile, "utf8")).trim(), id, "second call keeps the project id");

    const existing = path.join(dir, "studio-project");
    await mkdir(path.join(existing, ".openfilm"), { recursive: true });
    await writeFile(path.join(existing, ".openfilm", "id"), "studioId123\n");
    await indexHooks.ensureProject(existing);
    assert.equal((await readFile(path.join(existing, ".openfilm", "id"), "utf8")).trim(), "studioId123");

    const invalid = path.join(dir, "broken-project");
    await mkdir(path.join(invalid, ".openfilm"), { recursive: true });
    await writeFile(path.join(invalid, ".openfilm", "id"), "bad id!\n");
    await indexHooks.ensureProject(invalid);
    assert.match((await readFile(path.join(invalid, ".openfilm", "id"), "utf8")).trim(), /^[\w-]{6,40}$/);
    assert.notEqual((await readFile(path.join(invalid, ".openfilm", "id"), "utf8")).trim(), "bad id!");
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("repairs execute bits on cached browser binaries before reporting ready", async () => {
  const dir = await tempDir();
  try {
    const runtime = path.join(dir, "openfilm", "1.0.0");
    const headless = path.join(runtime, "browsers", "chromium_headless_shell-1248", "chrome-headless-shell-linux64", "chrome-headless-shell");
    const ffmpeg = path.join(runtime, "browsers", "ffmpeg-1013", "ffmpeg-linux");
    await mkdir(path.dirname(headless), { recursive: true });
    await mkdir(path.dirname(ffmpeg), { recursive: true });
    await mkdir(path.join(runtime, "node_modules", "openfilm", "bin"), { recursive: true });
    await writeFile(path.join(runtime, ".ready"), "openfilm 1.0.0\n");
    await writeFile(path.join(runtime, "node_modules", "openfilm", "bin", "openfilm.mjs"), "");
    await writeFile(headless, "#!/bin/sh\n");
    await writeFile(ffmpeg, "#!/bin/sh\n");
    await chmod(headless, 0o600);
    await chmod(ffmpeg, 0o600);

    assert.equal(await installHooks.ready(runtime), true);
    assert.equal((await stat(headless)).mode & 0o777, 0o700);
    assert.equal((await stat(ffmpeg)).mode & 0o777, 0o700);

    await rm(ffmpeg);
    assert.equal(await installHooks.ready(runtime), false, "missing ffmpeg helper is not ready");
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("replaces an incomplete cached runtime with the new one", async () => {
  const dir = await tempDir();
  try {
    const runtime = path.join(dir, "1.0.0");
    const tmp = path.join(dir, "1.0.0.tmp");
    await mkdir(runtime, { recursive: true });
    await mkdir(tmp, { recursive: true });
    await writeFile(path.join(runtime, "old.txt"), "old");
    await writeFile(path.join(tmp, "new.txt"), "new");
    await installHooks.placeRuntime(tmp, runtime);
    assert.equal(await readFile(path.join(runtime, "new.txt"), "utf8"), "new");
    await assert.rejects(stat(path.join(runtime, "old.txt")), { code: "ENOENT" });
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("adds --no-studio to film look and render for OpenFilm 1.0", () => {
  assert.deepEqual(indexHooks.prepareArguments(["film", "look", "0.5"]), ["film", "look", "--no-studio", "0.5"]);
  assert.deepEqual(indexHooks.prepareArguments(["film", "render", "0-5", "--out", "out/a.mp4"]), ["film", "render", "--no-studio", "0-5", "--out", "out/a.mp4"]);
  assert.deepEqual(indexHooks.prepareArguments(["film", "look", "--no-studio", "0.5"]), ["film", "look", "--no-studio", "0.5"]);
  assert.deepEqual(indexHooks.prepareArguments(["film", "look", "--check"]), ["film", "look", "--no-studio", "--check"]);
  assert.deepEqual(indexHooks.prepareArguments(["skills"]), ["skills"]);
});

test("stopping a command kills its whole process group", async () => {
  const dir = await tempDir();
  const controller = new AbortController();
  try {
    const cli = path.join(dir, "fake-cli.mjs");
    const pidFile = path.join(dir, "child.pid");
    await writeFile(cli, [
      "import { spawn } from 'node:child_process';",
      "import { writeFileSync } from 'node:fs';",
      "const child = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], { stdio: 'ignore' });",
      "writeFileSync(process.argv[2], String(child.pid));",
      "setInterval(() => {}, 1000);",
    ].join("\n"));
    const resultPromise = indexHooks.runNode(cli, [pidFile], dir, process.env, 60000, controller.signal);
    let childPid = 0;
    for (let attempt = 0; attempt < 100 && !childPid; attempt++) {
      try {
        childPid = Number(await readFile(pidFile, "utf8"));
      } catch {}
      if (!childPid) await new Promise((resolve) => setTimeout(resolve, 50));
    }
    assert.ok(childPid > 0, "helper child process started");
    controller.abort();
    const result = await resultPromise;
    assert.equal(result.stopped, "aborted");
    assert.ok(await waitGone(childPid), "child process was stopped with the group");
  } finally {
    controller.abort();
    await rm(dir, { recursive: true, force: true });
  }
});
