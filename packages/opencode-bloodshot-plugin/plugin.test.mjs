import test from "node:test";
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { mkdtemp, mkdir, writeFile, readFile, utimes, rm, stat } from "node:fs/promises";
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
