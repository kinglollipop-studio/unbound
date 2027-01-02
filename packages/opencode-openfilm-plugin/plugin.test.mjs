import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtemp, mkdir, writeFile, readFile, utimes, rm, stat, chmod } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { __test as indexHooks } from "./index.mjs";
import { __test as installHooks, environment } from "./install.mjs";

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
    const fallback = path.join(runtime, "node_modules", "playwright-core", "cli.js");
    await mkdir(path.dirname(fallback), { recursive: true });
    await writeFile(fallback, "/* fixture: original browser installer */\n");
    await writeFile(path.join(runtime, ".ready"), "openfilm 1.0.0\n");
    await writeFile(path.join(runtime, "node_modules", "openfilm", "bin", "openfilm.mjs"), "");
    await writeFile(headless, "#!/bin/sh\n");
    await writeFile(ffmpeg, "#!/bin/sh\n");
    await chmod(headless, 0o600);
    await chmod(ffmpeg, 0o600);

    assert.equal(await installHooks.ready(runtime, fixtureArchives), false, "legacy marker cannot attest to either download");
    assert.equal((await stat(headless)).mode & 0o777, 0o600, "does not repair an unverified binary");

    await writeFile(path.join(runtime, ".ready"), installHooks.browserCacheMarker(fixtureArchives));
    assert.equal(await installHooks.ready(runtime, fixtureArchives), false, "an enabled fallback downloader is not ready");
    await installHooks.disablePlaywrightInstaller(runtime);
    const blocked = spawnSync(process.execPath, [fallback, "install", "chromium-headless-shell"], { encoding: "utf8" });
    assert.equal(blocked.status, 1, "the stock fallback entrypoint cannot install");
    assert.match(blocked.stderr, /verified browser downloads/);
    assert.equal(await installHooks.ready(runtime, fixtureArchives), true);
    assert.equal((await stat(headless)).mode & 0o777, 0o700);
    assert.equal((await stat(ffmpeg)).mode & 0o777, 0o700);

    await rm(ffmpeg);
    assert.equal(await installHooks.ready(runtime, fixtureArchives), false, "missing ffmpeg helper is not ready");
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("Darwin 27 uses the same pinned browser archives as Darwin 25", () => {
  for (const arch of ["arm64", "x64"]) {
    assert.deepEqual(installHooks.browserArchives({ platform: "darwin", arch, release: "27.0.0" }),
      installHooks.browserArchives({ platform: "darwin", arch, release: "25.0.0" }));
  }
});

test("selects separate archives from the Playwright host map and rejects unknown hosts", () => {
  const cases = [
    [{ platform: "linux", arch: "x64", osRelease: 'ID=ubuntu\nVERSION_ID="24.04"' }, "linux64", "ffmpeg-linux"],
    [{ platform: "linux", arch: "arm64", osRelease: 'ID=debian\nVERSION_ID="13"' }, "linux-arm64", "ffmpeg-linux-arm64"],
    [{ platform: "darwin", arch: "x64", release: "23.6.0" }, "mac-x64", "ffmpeg-mac"],
    [{ platform: "darwin", arch: "arm64", release: "25.2.0" }, "mac-arm64", "ffmpeg-mac-arm64"],
    [{ platform: "win32", arch: "x64" }, "win64", "ffmpeg-win64"],
  ];
  const seen = new Set();
  for (const [host, cft, ffmpeg] of cases) {
    const [shell, helper] = installHooks.browserArchives(host);
    assert.equal(shell.url, `https://storage.googleapis.com/chrome-for-testing-public/156.0.8078.4/${cft}/chrome-headless-shell-${cft}.zip`);
    assert.equal(helper.url, `https://cdn.playwright.dev/builds/ffmpeg/1013/${ffmpeg}.zip`);
    for (const pin of [shell, helper]) {
      assert.match(pin.sha256, /^[0-9a-f]{64}$/);
      assert.ok(!seen.has(pin.sha256), "each platform/archive pair has its own pin");
      seen.add(pin.sha256);
    }
  }

  for (const host of [
    { platform: "linux", arch: "x64", osRelease: 'ID=ubuntu\nVERSION_ID="20.04"' },
    { platform: "linux", arch: "arm64", osRelease: "ID=alpine" },
    { platform: "linux", arch: "x64", osRelease: "ID=unknown" },
    { platform: "darwin", arch: "arm64", release: "22.6.0" },
    { platform: "freebsd", arch: "x64" },
    { platform: "win32", arch: "arm64" },
  ]) {
    assert.throws(() => installHooks.browserArchives(host), /no pinned Playwright archives/i);
  }
});

const fixtureArchives = [
  {
    directory: "chromium_headless_shell-1248",
    executable: ["chrome-headless-shell-linux64", "chrome-headless-shell"],
    url: "https://example.invalid/shell.zip",
    sha256: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", // hello
  },
  {
    directory: "ffmpeg-1013",
    executable: ["ffmpeg-linux"],
    url: "https://example.invalid/helper.zip",
    sha256: "486ea46224d1bb4fb680f34f7c9ad96a8f24ec88be73ea8e5a6c65260e9cb8a7", // world
  },
];

for (const changed of fixtureArchives) {
  test(`rejects mismatched ${changed.directory} bytes before extracting either archive`, async () => {
    const dir = await tempDir();
    try {
      const extract = () => assert.fail("no archive may reach the extractor on a digest mismatch");
      const fetchFixture = async (url) => new Response(
        url === changed.url ? "changed" : url === fixtureArchives[0].url ? "hello" : "world",
      );
      await assert.rejects(
        async () => installHooks.stageBrowserArchives(dir, fixtureArchives, extract, fetchFixture),
        new RegExp(`${changed.directory}.*SHA-256`),
      );
      await assert.rejects(stat(path.join(dir, "browsers")), { code: "ENOENT" });
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });
}

test("stages both matching archives at the exact Playwright browser paths", async () => {
  const dir = await tempDir();
  try {
    const bins = new Map(fixtureArchives.map((archive, i) =>
      [path.join(dir, "browsers", archive.directory), { archive, text: i === 0 ? "hello" : "world" }]));
    const extract = async (archiveFile, { dir: destination }) => {
      const { archive, text } = bins.get(destination);
      assert.equal(await readFile(archiveFile, "utf8"), text);
      const executable = path.join(destination, ...archive.executable);
      await mkdir(path.dirname(executable), { recursive: true });
      await writeFile(executable, text, { mode: 0o600 });
      bins.delete(destination);
    };
    const fetchFixture = async (url) => new Response(url === fixtureArchives[0].url ? "hello" : "world");
    await installHooks.stageBrowserArchives(dir, fixtureArchives, extract, fetchFixture);
    assert.equal(bins.size, 0);
    for (const archive of fixtureArchives) {
      const browserDir = path.join(dir, "browsers", archive.directory);
      assert.equal(await readFile(path.join(browserDir, "INSTALLATION_COMPLETE"), "utf8"), "");
      if (process.platform !== "win32") {
        assert.equal((await stat(path.join(browserDir, ...archive.executable))).mode & 0o100, 0o100);
      }
    }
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

test("replacing an unverified browser cache preserves local OpenFilm state", async (t) => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "openfilm-keep-state-"));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const runtime = path.join(dir, "live"), stage = path.join(dir, "stage");
  await mkdir(path.join(runtime, "state"), { recursive: true });
  await mkdir(stage);
  await writeFile(path.join(runtime, ".ready"), "openfilm 1.0.0\n");
  await writeFile(path.join(runtime, "state", "saved.txt"), "local state\n");
  await writeFile(path.join(stage, ".ready"), "replacement fixture\n");
  await installHooks.placeRuntime(stage, runtime, []);
  assert.equal(await readFile(path.join(runtime, "state", "saved.txt"), "utf8"), "local state\n");
  assert.equal(await readFile(path.join(runtime, ".ready"), "utf8"), "replacement fixture\n");
});
test("OpenFilm does not pass server or loader environment variables to its renderer", async (t) => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "openfilm-env-test-"));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const stripped = ["OPENCODE_PASSWORD", "DEMO_API_KEY", "NODE_OPTIONS", "BASH_ENV", "LD_PRELOAD", "PLAYWRIGHT_DOWNLOAD_HOST"];
  const previous = stripped.map((name) => process.env[name]);
  t.after(() => stripped.forEach((name, i) => {
    if (previous[i] === undefined) delete process.env[name];
    else process.env[name] = previous[i];
  }));
  for (const name of stripped) process.env[name] = "fixture-value";
  const env = await environment(dir);
  for (const name of stripped) assert.equal(Object.hasOwn(env, name), false, name);
  assert.equal(env.HOME, path.join(dir, "state", "home"));
  assert.equal(env.PLAYWRIGHT_BROWSERS_PATH, path.join(dir, "browsers"));
  assert.ok(env.PATH);
});