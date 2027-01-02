import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtemp, mkdir, writeFile, readFile, utimes, rm, stat, chmod } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { __test as indexHooks } from "./index.mjs";
import { __test as installHooks, environment } from "./install.mjs";

async function tempDir() {
  return await mkdtemp(path.join(os.tmpdir(), "bloodmotion-plugin-test-"));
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
    const lock = path.join(dir, "bloodmotion.lock");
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
    const lock = path.join(dir, "bloodmotion.lock");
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
    const lock = path.join(dir, "bloodmotion.lock");
    await mkdir(lock);
    await writeFile(path.join(lock, "owner.json"), JSON.stringify({
      pid: process.pid, token: "live", host: os.hostname(), start: "", startedAt: Date.now(),
    }));
    await assert.rejects(installHooks.acquireLock(lock, 300), /Another Bloodmotion setup is already running/);
    const owner = JSON.parse(await readFile(path.join(lock, "owner.json"), "utf8"));
    assert.equal(owner.token, "live");
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("repairs the execute bit on the cached program before reporting ready", async () => {
  const dir = await tempDir();
  try {
    const runtime = path.join(dir, "bloodmotion", "0.6.0");
    const binary = path.join(runtime, "bloodmotion");
    await mkdir(path.join(runtime, "fonts"), { recursive: true });
    await mkdir(path.join(runtime, "licences"), { recursive: true });
    if (process.platform === "linux") await mkdir(path.join(runtime, "lib"), { recursive: true });
    await writeFile(path.join(runtime, ".ready"), "bloodmotion 0.6.0\n");
    await writeFile(binary, "#!/bin/sh\n");
    await writeFile(path.join(runtime, "fonts", "names.json"), "{}\n");
    await writeFile(path.join(runtime, "licences", "Apache-2.0.txt"), "terms\n");
    if (process.platform === "linux") await writeFile(path.join(runtime, "lib", "libjavascriptcoregtk-4.1.so.0"), "");
    await chmod(binary, 0o600);

    assert.equal(await installHooks.ready(runtime), true);
    assert.equal((await stat(binary)).mode & 0o777, 0o700);

    await rm(path.join(runtime, "fonts", "names.json"));
    assert.equal(await installHooks.ready(runtime), false, "missing fonts are not ready");
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("replaces an incomplete cached runtime with the new one", async () => {
  const dir = await tempDir();
  try {
    const runtime = path.join(dir, "0.6.0");
    const tmp = path.join(dir, "0.6.0.tmp");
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

test("chooses the pinned archive for the platform", () => {
  assert.equal(installHooks.archiveFor("linux", "x64", [2, 39], true).name, "bloodmotion-0.6.0-linux-x86_64.tar.gz");
  assert.equal(installHooks.archiveFor("linux", "x64", [2, 39], false).name, "bloodmotion-0.6.0-linux-x86_64-older.tar.gz");
  assert.equal(installHooks.archiveFor("linux", "x64", [2, 35], true).name, "bloodmotion-0.6.0-linux-x86_64-older.tar.gz");
  assert.equal(installHooks.archiveFor("linux", "arm64", [2, 39], false).name, "bloodmotion-0.6.0-linux-arm64.tar.gz");
  assert.equal(installHooks.archiveFor("darwin", "arm64", null, false, 24).name, "bloodmotion-0.6.0-macos-arm64.tar.gz");
  assert.throws(() => installHooks.archiveFor("linux", "x64", [2, 34], true), /glibc 2.35/);
  assert.throws(() => installHooks.archiveFor("linux", "arm64", [2, 38], false), /glibc 2.39/);
  assert.throws(() => installHooks.archiveFor("darwin", "x64", null, false, 25), /Intel Macs/);
  assert.throws(() => installHooks.archiveFor("darwin", "arm64", null, false, 23), /macOS 15/);
  assert.throws(() => installHooks.archiveFor("linux", "x64", null, true), /glibc/);
});

test("strips secrets from the render environment and confines pages to the project", async () => {
  const dir = await tempDir();
  const previous = process.env.OPENAI_API_KEY;
  try {
    process.env.OPENAI_API_KEY = "fixture-secret";
    const runtime = path.join(dir, "0.6.0");
    const env = await environment(runtime, "/project/root");
    assert.equal(env.OPENAI_API_KEY, undefined);
    assert.equal(env.BM_INSIDE, "/project/root");
    assert.equal(env.HOME, path.join(runtime, "state", "home"));
    assert.equal(env.XDG_CACHE_HOME, path.join(runtime, "state", "cache"));
    assert.equal(env.BLOODMOTION_CACHE, path.join(runtime, "state", "cache", "bloodmotion"));
    assert.equal(env.TMPDIR, path.join(runtime, "state", "tmp"));
    assert.equal((await stat(path.join(runtime, "state", "xdg-runtime"))).mode & 0o777, 0o700);
    assert.equal(env.PATH.includes("fixture-secret"), false);
  } finally {
    if (previous === undefined) delete process.env.OPENAI_API_KEY;
    else process.env.OPENAI_API_KEY = previous;
    await rm(dir, { recursive: true, force: true });
  }
});

test("removes its runtime only when the plugin is no longer in settings", async () => {
  const dir = await tempDir();
  const previous = { XDG_CONFIG_HOME: process.env.XDG_CONFIG_HOME, UNBOUND_FILM_TOOLS: process.env.UNBOUND_FILM_TOOLS };
  try {
    const configRoot = path.join(dir, "config");
    await mkdir(path.join(configRoot, "opencode"), { recursive: true });
    const config = path.join(configRoot, "opencode", "opencode.jsonc");
    const runtimeRoot = path.join(dir, "film-tools");
    const runtime = path.join(runtimeRoot, "bloodmotion", "0.6.0");
    await mkdir(runtime, { recursive: true });
    await writeFile(path.join(runtime, ".ready"), "ready\n");
    process.env.XDG_CONFIG_HOME = configRoot;
    process.env.UNBOUND_FILM_TOOLS = runtimeRoot;

    await writeFile(config, '{"plugins":["file:/x/unbound-opencode-bloodmotion-0.1.0.tgz"]}\n');
    assert.equal(await installHooks.removeRuntimeIfUninstalled(), false);
    assert.ok((await stat(runtime)).isDirectory());

    await writeFile(config, '{"plugins":[]}\n');
    assert.equal(await installHooks.removeRuntimeIfUninstalled(), true);
    await assert.rejects(stat(runtime), { code: "ENOENT" });
    await assert.rejects(stat(path.join(runtimeRoot, "bloodmotion")), { code: "ENOENT" });

    await mkdir(runtime, { recursive: true });
    await rm(config);
    assert.equal(await installHooks.removeRuntimeIfUninstalled(), false, "unreadable settings keep the runtime");
    assert.ok((await stat(runtime)).isDirectory());
  } finally {
    for (const [name, value] of Object.entries(previous)) {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    }
    await rm(dir, { recursive: true, force: true });
  }
});

test("validates commands and keeps page and output paths inside the project", () => {
  const root = "/tmp/fixture-project";
  assert.equal(indexHooks.validateArguments(root, ["doctor", "--json"]), "doctor");
  assert.equal(indexHooks.validateArguments(root, ["check", "film/", "--json"]), "check");
  assert.equal(indexHooks.validateArguments(root, ["render", "film/", "-o", "out/clip.mp4", "--quality", "draft"]), "render");
  assert.equal(indexHooks.validateArguments(root, ["render", "--quality", "high", "film/", "-o", "out/{name}.mp4", "--batch", "rows.json"]), "render");
  assert.equal(indexHooks.validateArguments(root, ["render", "film/", "--help"]), "render");
  assert.equal(indexHooks.validateArguments(root, ["--version"]), "--version");
  assert.throws(() => indexHooks.validateArguments(root, ["hold"]), /Unsupported Bloodmotion command/);
  assert.throws(() => indexHooks.validateArguments(root, ["render", "../outside/", "-o", "out/clip.mp4"]), /stay inside/);
  assert.throws(() => indexHooks.validateArguments(root, ["render", "film/", "-o", "/etc/clip.mp4"]), /stay inside/);
  assert.throws(() => indexHooks.validateArguments(root, ["render", "film/", "-o", "../clip.mp4"]), /stay inside/);
  assert.throws(() => indexHooks.validateArguments(root, ["render", "film/", "--variables-file", "/tmp/vars.json"]), /stay inside/);
  assert.throws(() => indexHooks.validateArguments(root, []), /Pass Bloodmotion arguments/);
});

test("stopping a command kills its whole process group", async () => {
  const dir = await tempDir();
  const controller = new AbortController();
  try {
    const script = [
      "const { spawn } = require('child_process');",
      "const { writeFileSync } = require('fs');",
      "const child = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], { stdio: 'ignore' });",
      "writeFileSync(process.argv[1], String(child.pid));",
      "setInterval(() => {}, 1000);",
    ].join(" ");
    const pidFile = path.join(dir, "child.pid");
    const resultPromise = indexHooks.runProcess(process.execPath, ["-e", script, pidFile], {
      cwd: dir, env: process.env, timeoutMs: 60000, signal: controller.signal,
    });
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
