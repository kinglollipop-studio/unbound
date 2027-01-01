import test from "node:test";
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { mkdtemp, mkdir, writeFile, readFile, utimes, rm, stat, chmod } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { __test as indexHooks } from "./index.mjs";
import { __test as installHooks } from "./install.mjs";

async function tempDir() {
  return await mkdtemp(path.join(os.tmpdir(), "bloodshot-plugin-test-"));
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
    const lock = path.join(dir, "bloodshot.lock");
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
    const lock = path.join(dir, "bloodshot.lock");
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
    const lock = path.join(dir, "bloodshot.lock");
    await mkdir(lock);
    await writeFile(path.join(lock, "owner.json"), JSON.stringify({
      pid: process.pid, token: "live", host: os.hostname(), start: "", startedAt: Date.now(),
    }));
    await assert.rejects(installHooks.acquireLock(lock, 300), /Another Bloodshot setup is already running/);
    const owner = JSON.parse(await readFile(path.join(lock, "owner.json"), "utf8"));
    assert.equal(owner.token, "live");
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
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

test("repairs execute bits on cached binaries before reporting ready", async () => {
  const dir = await tempDir();
  try {
    const runtime = path.join(dir, "bloodshot", "0.1.1");
    const source = path.join(runtime, "source");
    const files = [
      path.join(runtime, ".ready"),
      path.join(runtime, "bin", "bloodshot"),
      path.join(source, "scripts", "bloodshot"),
      path.join(source, "pkg", "abi", "package.blood"),
      path.join(source, ".toolchain", "blood-0.0.23-f3fc22cb0", "bin", "blood"),
      path.join(source, ".toolchain", "blood-0.0.23-f3fc22cb0", "bin", "std-store", "sysroot.k2"),
    ];
    const linuxOnly = [];
    if (process.platform === "linux") {
      linuxOnly.push(
        path.join(runtime, "ffmpeg", "ffmpeg-n8.1.4-54-gc9f829d653-linux64-gpl-shared-8.1", "bin", "ffmpeg"),
        path.join(runtime, "ffmpeg", "ffmpeg-n8.1.4-54-gc9f829d653-linux64-gpl-shared-8.1", "bin", "ffprobe"),
        path.join(runtime, "ffmpeg", "ffmpeg-n8.1.4-54-gc9f829d653-linux64-gpl-shared-8.1", "bin", "ffplay"),
        path.join(source, "sysroot", "usr", "lib", "llvm-19", "bin", "clang"),
        path.join(source, "unbound-bin", "clang"),
      );
      files.push(
        path.join(source, "sysroot", "usr", "lib", "x86_64-linux-gnu", "libGLU.so.1"),
        path.join(source, "wgpu", "lib", "libwgpu_native.a"),
        path.join(runtime, "debs", "usr", "lib", "x86_64-linux-gnu", "libGLU.so.1"),
        path.join(runtime, "mesa", "usr", "share", "vulkan", "icd.d", "lvp_icd.json"),
      );
      await mkdir(path.join(runtime, "ffmpeg", "ffmpeg-n8.1.4-54-gc9f829d653-linux64-gpl-shared-8.1", "lib"), { recursive: true });
    }
    for (const file of [...files, ...linuxOnly]) {
      await mkdir(path.dirname(file), { recursive: true });
      await writeFile(file, "placeholder\n");
    }
    const executables = [path.join(runtime, "bin", "bloodshot"), path.join(source, ".toolchain", "blood-0.0.23-f3fc22cb0", "bin", "blood"), ...linuxOnly.slice(0, 5)];
    for (const file of executables) await chmod(file, 0o600);
    await chmod(path.join(runtime, ".ready"), 0o600);

    assert.equal(await installHooks.ready(runtime), true);
    for (const file of executables) {
      assert.equal((await stat(file)).mode & 0o777, 0o700, file + " should be executable");
    }

    const plain = path.join(dir, "plain");
    await writeFile(plain, "placeholder\n");
    await chmod(plain, 0o644);
    await installHooks.repairExecutables([plain]);
    assert.equal((await stat(plain)).mode & 0o777, 0o755);

    if (process.platform === "linux") {
      await rm(path.join(source, "unbound-bin", "clang"));
      assert.equal(await installHooks.ready(runtime), false, "missing wrapper is not ready");
    }
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("replaces an incomplete cached runtime with the new one", async () => {
  const dir = await tempDir();
  try {
    const runtime = path.join(dir, "0.1.1");
    const tmp = path.join(dir, "0.1.1.tmp");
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

test("stages a project film under a safe unique name and namespace", async () => {
  const dir = await tempDir();
  try {
    const root = path.join(dir, "project");
    const source = path.join(dir, "source");
    await mkdir(path.join(root, "out"), { recursive: true });
    await mkdir(path.join(source, "src", "examples", "flagship"), { recursive: true });
    const film = path.join(root, "out", "paper boat.blood");
    await writeFile(film, "namespace bloodshot.paper_boat\n/// Test film\nfn main() {}\n");
    const staged = await indexHooks.stageFilm(root, source, "out/paper boat.blood");
    assert.match(staged.name, /^u_[0-9a-f]{8}_paper_boat$/);
    const text = await readFile(path.join(source, "src", "examples", "flagship", staged.name + ".blood"), "utf8");
    assert.match(text, new RegExp("^namespace bloodshot\\." + staged.name + "\\n"));
    const other = path.join(dir, "other-project");
    await mkdir(path.join(other, "out"), { recursive: true });
    await writeFile(path.join(other, "out", "paper boat.blood"), "namespace bloodshot.paper_boat\n/// Other film\nfn main() {}\n");
    const second = await indexHooks.stageFilm(other, source, "out/paper boat.blood");
    assert.notEqual(second.name, staged.name, "same relative path in another project must stage separately");
    assert.equal(await readFile(path.join(source, "src", "examples", "flagship", staged.name + ".blood"), "utf8").then((s) => s.includes("Test film")), true);
    assert.equal(await readFile(path.join(source, "src", "examples", "flagship", second.name + ".blood"), "utf8").then((s) => s.includes("Other film")), true);
    await assert.rejects(indexHooks.stageFilm(root, source, "../outside.blood"), /stay inside the project folder/);
    await assert.rejects(indexHooks.stageFilm(root, source, "out/missing.blood"), /No Blood film source/);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
