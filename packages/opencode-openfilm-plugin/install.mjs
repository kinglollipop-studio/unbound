import { createHash, randomBytes } from "node:crypto";
import { spawn } from "node:child_process";
import fs from "node:fs/promises";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import os from "node:os";
import { fileURLToPath } from "node:url";

export const VERSION = "1.0.0";
// OpenFilm 1.0.0 still depends on playwright-core 1.64.1, whose pinned
// headless shell is revision 1248 and ffmpeg helper is 1013.
const PLAYWRIGHT_REVISION = "chromium_headless_shell-1248";

export function toolsRoot() {
  return path.resolve(process.env.UNBOUND_FILM_TOOLS || path.join(
    process.env.XDG_DATA_HOME || path.join(os.homedir(), ".local", "share"),
    "unbound", "film-tools"));
}

export function runtimeDir() { return path.join(toolsRoot(), "openfilm", VERSION); }
export function cliPath() { return path.join(runtimeDir(), "node_modules", "openfilm", "bin", "openfilm.mjs"); }

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const LOCK_WAIT_MS = Number(process.env.UNBOUND_FILM_LOCK_WAIT_MS) > 0
  ? Number(process.env.UNBOUND_FILM_LOCK_WAIT_MS)
  : 1800000;

function processStartTime(pid) {
  try {
    if (process.platform === "linux") {
      const stat = readFileSync("/proc/" + pid + "/stat", "utf8");
      const close = stat.lastIndexOf(")");
      if (close < 0) return "";
      const fields = stat.slice(close + 2).split(" ");
      return fields[19] || "";
    }
  } catch {}
  return "";
}

function processAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error.code === "EPERM";
  }
}

async function lockOwner(lock) {
  try {
    return JSON.parse(await fs.readFile(path.join(lock, "owner.json"), "utf8"));
  } catch (error) {
    if (error.code === "ENOENT") {
      try {
        const info = await fs.stat(lock);
        return { missingOwner: true, old: Date.now() - info.mtimeMs > 30000 };
      } catch {}
    }
    return { corrupt: true };
  }
}

async function lockIsStale(lock) {
  const owner = await lockOwner(lock);
  if (!owner || owner.missingOwner) return Boolean(owner?.old);
  if (owner.corrupt) {
    try {
      const info = await fs.stat(lock);
      return Date.now() - info.mtimeMs > 30000;
    } catch {
      return false;
    }
  }
  if (owner.host && owner.host !== os.hostname()) return false;
  if (!processAlive(owner.pid)) return true;
  if (owner.start && processStartTime(owner.pid) && owner.start !== processStartTime(owner.pid)) return true;
  return false;
}

async function reclaimLock(lock) {
  const owner = await lockOwner(lock);
  if (!(await lockIsStale(lock))) return false;
  const trash = lock + ".stale-" + process.pid + "-" + randomBytes(4).toString("hex");
  try {
    await fs.rename(lock, trash);
  } catch (error) {
    if (error.code === "ENOENT") return true;
    throw error;
  }
  const moved = await lockOwner(trash);
  if (owner && owner.token && moved && moved.token && moved.token !== owner.token) {
    try { await fs.rename(trash, lock); return false; } catch {}
  }
  await fs.rm(trash, { recursive: true, force: true });
  return true;
}

async function acquireLock(lock, waitMs = LOCK_WAIT_MS) {
  const token = randomBytes(8).toString("hex");
  const deadline = Date.now() + waitMs;
  while (true) {
    try {
      await fs.mkdir(lock);
      await fs.writeFile(path.join(lock, "owner.json"), JSON.stringify({
        pid: process.pid, token, host: os.hostname(), start: processStartTime(process.pid), startedAt: Date.now(),
      }));
      return token;
    } catch (error) {
      if (error.code !== "EEXIST") throw error;
    }
    if (await lockIsStale(lock)) {
      if (await reclaimLock(lock)) continue;
    }
    if (Date.now() >= deadline) {
      const owner = await lockOwner(lock);
      const who = owner && owner.pid ? " (process " + owner.pid + ")" : "";
      throw new Error("Another OpenFilm runtime install is already running" + who + ". Remove " + lock + " if no installer is running.");
    }
    await sleep(250);
  }
}

export const __test = { acquireLock, releaseLock, lockIsStale, ready, browserExecutables, repairExecutables, placeRuntime };

async function releaseLock(lock, token) {
  try {
    const owner = await lockOwner(lock);
    if (owner && owner.token === token) await fs.rm(lock, { recursive: true, force: true });
  } catch {}
}

function command(cmd, args, { cwd, env, timeoutMs = 1800000 } = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(cmd, args, { cwd, env, stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "", stderr = "";
    const limit = 4 * 1024 * 1024;
    child.stdout?.on("data", (chunk) => { if (stdout.length < limit) stdout += chunk; });
    child.stderr?.on("data", (chunk) => { if (stderr.length < limit) stderr += chunk; });
    const timer = setTimeout(() => child.kill("SIGKILL"), timeoutMs);
    child.on("error", (error) => { clearTimeout(timer); reject(error); });
    child.on("close", (code, signal) => {
      clearTimeout(timer);
      resolve({ code, signal, stdout, stderr });
    });
  });
}

async function sha256File(file) {
  const hash = createHash("sha256");
  const handle = await fs.open(file, "r");
  try {
    const buffer = Buffer.allocUnsafe(1024 * 1024);
    while (true) {
      const { bytesRead } = await handle.read(buffer, 0, buffer.length, null);
      if (!bytesRead) break;
      hash.update(buffer.subarray(0, bytesRead));
    }
  } finally {
    await handle.close();
  }
  return hash.digest("hex");
}

async function browserExecutables(dir) {
  const result = { headless: [], ffmpeg: [] };
  let entries = [];
  try {
    entries = await fs.readdir(path.join(dir, "browsers"), { withFileTypes: true });
  } catch {
    return result;
  }
  for (const entry of entries) {
    if (!entry.isDirectory()) continue;
    const folder = path.join(dir, "browsers", entry.name);
    if (entry.name === PLAYWRIGHT_REVISION) {
      let children = [];
      try { children = await fs.readdir(folder, { withFileTypes: true }); } catch { continue; }
      for (const child of children) {
        if (!child.isDirectory()) continue;
        const sub = path.join(folder, child.name);
        let files = [];
        try { files = await fs.readdir(sub, { withFileTypes: true }); } catch { continue; }
        for (const file of files) {
          if (file.isFile() && (file.name === "chrome-headless-shell" || file.name === "chrome-headless-shell.exe")) {
            result.headless.push(path.join(sub, file.name));
          }
        }
      }
    } else if (entry.name.startsWith("ffmpeg-")) {
      let files = [];
      try { files = await fs.readdir(folder, { withFileTypes: true }); } catch { continue; }
      for (const file of files) {
        if (file.isFile() && ["ffmpeg-linux", "ffmpeg-mac", "ffmpeg-win64.exe"].includes(file.name)) {
          result.ffmpeg.push(path.join(folder, file.name));
        }
      }
    }
  }
  return result;
}

async function repairExecutables(files) {
  if (process.platform === "win32") return 0;
  let repaired = 0;
  for (const file of files) {
    let info;
    try { info = await fs.stat(file); } catch (error) { if (error.code === "ENOENT") continue; throw error; }
    if (!info.isFile()) continue;
    const mode = info.mode & 0o777;
    let wanted = mode | ((mode & 0o444) >> 2);
    if ((wanted & 0o500) !== 0o500) wanted |= 0o500;
    if (wanted === mode) continue;
    try {
      await fs.chmod(file, wanted);
    } catch (error) {
      throw new Error("OpenFilm's cached browser file " + file + " is not executable and could not be made executable: " + error.message);
    }
    repaired++;
  }
  return repaired;
}

async function ready(dir) {
  if (!existsSync(path.join(dir, ".ready")) ||
      !existsSync(path.join(dir, "node_modules", "openfilm", "bin", "openfilm.mjs")) ||
      !existsSync(path.join(dir, "browsers", PLAYWRIGHT_REVISION))) return false;
  const { headless, ffmpeg } = await browserExecutables(dir);
  if (!headless.length || !ffmpeg.length) return false;
  await repairExecutables([...headless, ...ffmpeg]);
  return true;
}

async function placeRuntime(tmp, dir) {
  try {
    await fs.rename(tmp, dir);
    return;
  } catch {}
  if (await ready(dir)) return;
  const stale = dir + ".stale-" + process.pid + "-" + Date.now();
  try {
    await fs.rename(dir, stale);
  } catch (error) {
    if (error.code === "ENOENT") {
      await fs.rename(tmp, dir);
      return;
    }
    throw error;
  }
  try {
    await fs.rename(tmp, dir);
  } catch (error) {
    await fs.rename(stale, dir).catch(() => {});
    throw error;
  }
  await fs.rm(stale, { recursive: true, force: true }).catch(() => {});
}

function checkNode(output) {
  const match = /^v?(\d+)\.(\d+)/.exec(output.trim());
  if (!match) return false;
  const major = Number(match[1]), minor = Number(match[2]);
  return major > 22 || (major === 22 && minor >= 2);
}

async function installInto(tmp) {
  const pluginDir = path.dirname(fileURLToPath(import.meta.url));
  const tmpHome = path.join(tmp, "home");
  await fs.mkdir(tmpHome, { recursive: true });
  const binPath = process.platform === "darwin"
    ? ["/opt/homebrew/bin", "/usr/local/bin"].filter((dir) => existsSync(dir))
    : [];
  const env = {
    ...process.env,
    PATH: [...binPath, process.env.PATH].filter(Boolean).join(":"),
    HOME: tmpHome,
    XDG_CONFIG_HOME: path.join(tmpHome, ".config"),
    XDG_CACHE_HOME: path.join(tmpHome, ".cache"),
    XDG_DATA_HOME: path.join(tmpHome, ".local", "share"),
    TMPDIR: process.env.TMPDIR || os.tmpdir(),
    NPM_CONFIG_CACHE: path.join(tmp, "npm-cache"),
    NPM_CONFIG_USERCONFIG: path.join(tmp, "npmrc"),
    NPM_CONFIG_UPDATE_NOTIFIER: "false",
    NPM_CONFIG_FUND: "false",
    PLAYWRIGHT_BROWSERS_PATH: path.join(tmp, "browsers"),
  };
  await fs.writeFile(path.join(tmp, "npmrc"), "");
  await fs.copyFile(path.join(pluginDir, "install", "package.json"), path.join(tmp, "package.json"));
  await fs.copyFile(path.join(pluginDir, "install", "package-lock.json"), path.join(tmp, "package-lock.json"));

  const nodeVersion = await command("node", ["--version"], { env, timeoutMs: 15000 });
  if (nodeVersion.error?.code === "ENOENT") {
    throw new Error("OpenFilm needs Node.js 22.2 or newer on this server, but node was not found on PATH.");
  }
  if (nodeVersion.code !== 0 || !checkNode(nodeVersion.stdout)) {
    throw new Error("OpenFilm needs Node.js 22.2 or newer on this server; found " + (nodeVersion.stdout.trim() || "no version") + ".");
  }
  const npm = await command("npm", ["--version"], { env, timeoutMs: 15000 });
  if (npm.code !== 0) throw new Error("OpenFilm needs npm on this server to install its pinned package.");
  for (const tool of ["ffmpeg", "ffprobe"]) {
    const found = await command("sh", ["-c", "command -v " + tool], { env, timeoutMs: 10000 });
    if (found.code !== 0) throw new Error("OpenFilm needs " + tool + " on PATH on this server.");
  }

  const npmInstall = await command("npm", ["ci", "--ignore-scripts", "--no-audit", "--no-fund"], { cwd: tmp, env, timeoutMs: 1800000 });
  if (npmInstall.code !== 0) {
    throw new Error("Installing OpenFilm 1.0.0 failed: " + (npmInstall.stderr || npmInstall.stdout).trim().slice(0, 2000));
  }
  const browser = await command("node", [path.join(tmp, "node_modules", "playwright-core", "cli.js"), "install", "chromium-headless-shell"], { cwd: tmp, env, timeoutMs: 1800000 });
  if (browser.code !== 0) {
    throw new Error("Staging OpenFilm's headless browser failed: " + (browser.stderr || browser.stdout).trim().slice(0, 2000));
  }
  if (!existsSync(path.join(tmp, "browsers", PLAYWRIGHT_REVISION))) {
    throw new Error("OpenFilm's headless browser was not staged at the pinned revision " + PLAYWRIGHT_REVISION + ".");
  }
  const staged = await browserExecutables(tmp);
  if (!staged.headless.length || !staged.ffmpeg.length) {
    throw new Error("OpenFilm's headless browser was not staged completely at the pinned revision " + PLAYWRIGHT_REVISION + ".");
  }
  await repairExecutables([...staged.headless, ...staged.ffmpeg]);
  for (const name of ["home", "npm-cache", "npmrc"]) {
    await fs.rm(path.join(tmp, name), { recursive: true, force: true });
  }
  await fs.writeFile(path.join(tmp, ".ready"), "openfilm " + VERSION + "\n");
}

let installing;

export function ensureOpenFilm() {
  if (!installing) installing = installIfNeeded().finally(() => { installing = undefined; });
  return installing;
}

async function installIfNeeded() {
  const dir = runtimeDir();
  if (await ready(dir)) return dir;
  await fs.mkdir(path.dirname(dir), { recursive: true });
  const lock = dir + ".lock";
  const token = await acquireLock(lock);
  const tmp = dir + ".tmp-" + process.pid + "-" + Date.now();
  try {
    if (await ready(dir)) return dir;
    await fs.rm(tmp, { recursive: true, force: true });
    await fs.mkdir(tmp, { recursive: true });
    try {
      await installInto(tmp);
    } catch (error) {
      await fs.rm(tmp, { recursive: true, force: true });
      throw error;
    }
    await placeRuntime(tmp, dir);
  } finally {
    await fs.rm(tmp, { recursive: true, force: true }).catch(() => {});
    await releaseLock(lock, token);
  }
  return dir;
}

export async function environment(dir) {
  const state = path.join(dir, "state");
  for (const name of ["home", "openfilm-home", "shared-home", "cache", "tmp"]) {
    await fs.mkdir(path.join(state, name), { recursive: true });
  }
  const binPath = process.platform === "darwin"
    ? ["/opt/homebrew/bin", "/usr/local/bin"].filter((entry) => existsSync(entry))
    : [];
  return {
    ...process.env,
    PATH: [...binPath, process.env.PATH].filter(Boolean).join(":"),
    HOME: path.join(state, "home"),
    XDG_CACHE_HOME: path.join(state, "cache"),
    TMPDIR: path.join(state, "tmp"),
    OPENFILM_HOME: path.join(state, "openfilm-home"),
    OPENFILM_SHARED_HOME: path.join(state, "shared-home"),
    OPENFILM_SCRATCH: path.join(state, "tmp"),
    OPENFILM_NO_BROWSER: "1",
    OPENFILM_NO_UPDATE_CHECK: "1",
    PLAYWRIGHT_BROWSERS_PATH: path.join(dir, "browsers"),
  };
}
