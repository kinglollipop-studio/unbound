import { createHash, randomBytes } from "node:crypto";
import { spawn } from "node:child_process";
import fs from "node:fs/promises";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import os from "node:os";

export const VERSION = "0.6.0";
export const SOURCE_COMMIT = "6b0a691a2642b27ee34f1d291793a596b765de76";

export function toolsRoot() {
  return path.resolve(process.env.UNBOUND_FILM_TOOLS || path.join(
    process.env.XDG_DATA_HOME || path.join(os.homedir(), ".local", "share"),
    "unbound", "film-tools"));
}

export function runtimeDir() { return path.join(toolsRoot(), "bloodmotion", VERSION); }
export function binaryPath() { return path.join(runtimeDir(), "bloodmotion"); }

// All downloaded files are pinned release assets from v0.6.0. The archive is
// checked against its own SHA-256 before it is unpacked; no installer script
// from the release is run.
export const RELEASE = "https://github.com/bikinmotion/bloodmotion/releases/download/v" + VERSION + "/";
export const ASSETS = {
  "linux-x64": {
    name: "bloodmotion-" + VERSION + "-linux-x86_64.tar.gz",
    sha256: "b53384ba34f5608b7f9ac8f810e98317010bdd412004ef8ddec8d87e029864c4",
    bytes: 63366523,
  },
  "linux-x64-older": {
    name: "bloodmotion-" + VERSION + "-linux-x86_64-older.tar.gz",
    sha256: "18305936e0e2eb501d867b53621b341660f1e049b482d9e8dcb7a12f517e73a0",
    bytes: 64306706,
  },
  "linux-arm64": {
    name: "bloodmotion-" + VERSION + "-linux-arm64.tar.gz",
    sha256: "1ec37daaea7bb09434bd6709947eb3efdd9c3131c835601e3049005f5355005e",
    bytes: 46254603,
  },
  "macos-arm64": {
    name: "bloodmotion-" + VERSION + "-macos-arm64.tar.gz",
    sha256: "e8e396043404db65a0a099479e866fb3d70d5a2a70bcbe01f4a5e7f442eb1e07",
    bytes: 19629101,
  },
};

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const LOCK_WAIT_MS = Number(process.env.UNBOUND_FILM_LOCK_WAIT_MS) > 0
  ? Number(process.env.UNBOUND_FILM_LOCK_WAIT_MS)
  : 1800000;

function command(cmd, args, { cwd, env, timeoutMs = 600000 } = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(cmd, args, { cwd, env, stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "", stderr = "";
    const limit = 2 * 1024 * 1024;
    child.stdout?.on("data", (chunk) => { if (stdout.length < limit) stdout += chunk; });
    child.stderr?.on("data", (chunk) => { if (stderr.length < limit) stderr += chunk; });
    const timer = setTimeout(() => {
      try { child.kill("SIGKILL"); } catch {}
    }, timeoutMs);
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

async function fetchToFile(url, dest) {
  const response = await fetch(url, { redirect: "follow" });
  if (!response.ok || !response.body) throw new Error("Download failed (" + response.status + "): " + url);
  const handle = await fs.open(dest, "w");
  try {
    for await (const chunk of response.body) await handle.write(chunk);
  } finally {
    await handle.close();
  }
}

export async function download(url, dest, expected) {
  await fs.rm(dest, { force: true });
  try {
    const result = await command("curl", ["-fsSL", "--retry", "3", "--connect-timeout", "30", "-o", dest, url], { timeoutMs: 1800000 });
    if (result.code !== 0) throw Object.assign(new Error("curl exited " + result.code + ": " + result.stderr.trim()), { code: "CURL_FAILED" });
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
    await fetchToFile(url, dest);
  }
  const got = await sha256File(dest);
  if (got !== expected) {
    await fs.rm(dest, { force: true });
    throw new Error("Checksum mismatch for " + url + ": expected " + expected + ", got " + got);
  }
}

function glibcVersion() {
  try {
    const value = process.report?.getReport?.().header?.glibcVersionRuntime;
    if (typeof value === "string" && value) return value.split(".").map((part) => Number(part));
  } catch {}
  return null;
}

function hasAvx2() {
  try {
    return /\bavx2\b/.test(readFileSync("/proc/cpuinfo", "utf8"));
  } catch {
    return false;
  }
}

function versionAtLeast(parts, wanted) {
  if (!parts || parts.some((part) => !Number.isFinite(part))) return false;
  for (let index = 0; index < wanted.length; index++) {
    const have = parts[index] || 0;
    if (have > wanted[index]) return true;
    if (have < wanted[index]) return false;
  }
  return true;
}

export function archiveFor(platform = process.platform, arch = process.arch,
  glibc = platform === "linux" ? glibcVersion() : null,
  avx2 = platform === "linux" && arch === "x64" ? hasAvx2() : false,
  darwinMajor = platform === "darwin" ? Number(os.release().split(".")[0]) : null) {
  if (platform === "darwin") {
    if (arch !== "arm64") throw new Error("Bloodmotion has no build for Intel Macs. This server is macOS " + arch + ".");
    if (Number.isFinite(darwinMajor) && darwinMajor < 24) throw new Error("Bloodmotion needs macOS 15 or newer on Apple silicon.");
    return ASSETS["macos-arm64"];
  }
  if (platform === "linux") {
    if (!glibc) throw new Error("Bloodmotion needs a Linux system with glibc (Ubuntu 22.04, Debian 12 or newer).");
    if (arch === "x64") {
      if (!versionAtLeast(glibc, [2, 35])) throw new Error("Bloodmotion needs glibc 2.35 or newer on x86-64.");
      return versionAtLeast(glibc, [2, 39]) && avx2 ? ASSETS["linux-x64"] : ASSETS["linux-x64-older"];
    }
    if (arch === "arm64") {
      if (!versionAtLeast(glibc, [2, 39])) throw new Error("Bloodmotion needs glibc 2.39 or newer on arm64.");
      return ASSETS["linux-arm64"];
    }
  }
  throw new Error("Bloodmotion has builds for Linux x86-64, Linux arm64 and Apple silicon Macs. This server is " + platform + "/" + arch + ".");
}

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
      throw new Error("Another Bloodmotion setup is already running" + who + ". Remove " + lock + " if no installer is running.");
    }
    await sleep(250);
  }
}

async function releaseLock(lock, token) {
  try {
    const owner = await lockOwner(lock);
    if (owner && owner.token === token) await fs.rm(lock, { recursive: true, force: true });
  } catch {}
}

function executablePaths(dir) {
  const files = [path.join(dir, "bloodmotion")];
  return files;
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
      throw new Error("Bloodmotion's cached file " + file + " is not executable and could not be made executable: " + error.message);
    }
    repaired++;
  }
  return repaired;
}

async function ready(dir) {
  if (!existsSync(path.join(dir, "bloodmotion")) || !existsSync(path.join(dir, ".ready"))) return false;
  if (!existsSync(path.join(dir, "lib", "libjavascriptcoregtk-4.1.so.0")) && process.platform === "linux") return false;
  if (!existsSync(path.join(dir, "fonts", "names.json"))) return false;
  if (!existsSync(path.join(dir, "licences", "Apache-2.0.txt"))) return false;
  await repairExecutables(executablePaths(dir));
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

async function installInto(tmp) {
  const asset = archiveFor();
  const downloads = path.join(tmp, "downloads");
  const extract = path.join(tmp, "extract");
  await fs.mkdir(downloads, { recursive: true });
  await fs.mkdir(extract, { recursive: true });
  const archive = path.join(downloads, asset.name);
  await download(RELEASE + asset.name, archive, asset.sha256);
  const tar = await command("tar", ["-xzf", archive, "-C", extract], { timeoutMs: 600000 });
  if (tar.code !== 0) throw new Error("Could not unpack Bloodmotion: " + (tar.stderr || tar.stdout).trim().slice(0, 1000));
  await fs.rm(archive, { force: true });
  const unpacked = path.join(extract, "bloodmotion");
  if (!existsSync(path.join(unpacked, "bloodmotion"))) throw new Error("The Bloodmotion archive did not contain its program.");
  const version = await command(path.join(unpacked, "bloodmotion"), ["--version"], { timeoutMs: 60000 });
  if (version.code !== 0 || !version.stdout.includes("bloodmotion " + VERSION)) {
    throw new Error("The Bloodmotion program did not start on this machine: " + (version.stderr || version.stdout).trim().slice(0, 500));
  }
  await repairExecutables([path.join(unpacked, "bloodmotion")]);
  await fs.writeFile(path.join(unpacked, ".ready"), "bloodmotion " + VERSION + " from " + SOURCE_COMMIT + "\n");
  await fs.rename(unpacked, path.join(tmp, "stage"));
}

let installing;

export function ensureBloodmotion() {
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
      await placeRuntime(path.join(tmp, "stage"), dir);
    } finally {
      await fs.rm(tmp, { recursive: true, force: true }).catch(() => {});
    }
  } finally {
    await releaseLock(lock, token);
  }
  return dir;
}

export async function environment(dir, inside) {
  const state = path.join(dir, "state");
  for (const name of ["home", "cache", "tmp", "xdg-runtime"]) {
    await fs.mkdir(path.join(state, name), { recursive: true });
  }
  await fs.chmod(path.join(state, "xdg-runtime"), 0o700).catch(() => {});
  const prefix = process.platform === "darwin" ? ["/opt/homebrew/bin", "/usr/local/bin"].filter((folder) => existsSync(folder)) : [];
  const env = {
    PATH: [...prefix, process.env.PATH || "/usr/local/bin:/usr/bin:/bin"].filter(Boolean).join(":"),
    HOME: path.join(state, "home"),
    TMPDIR: path.join(state, "tmp"),
    XDG_CACHE_HOME: path.join(state, "cache"),
    XDG_CONFIG_HOME: path.join(state, "home", ".config"),
    XDG_DATA_HOME: path.join(state, "data"),
    XDG_RUNTIME_DIR: path.join(state, "xdg-runtime"),
    BLOODMOTION_CACHE: path.join(state, "cache", "bloodmotion"),
    BM_INSIDE: inside,
  };
  if (process.env.LANG) env.LANG = process.env.LANG;
  if (process.env.LC_CTYPE) env.LC_CTYPE = process.env.LC_CTYPE;
  return env;
}

// Called when OpenCode unloads the plugin. Delete the plugin's own runtime
// only when the global settings no longer mention it; a server shutdown (with
// the plugin still installed) keeps the downloaded runtime for next time.
export async function removeRuntimeIfUninstalled() {
  let text = "";
  try {
    const configRoot = process.env.XDG_CONFIG_HOME || path.join(process.env.HOME || os.homedir(), ".config");
    text = await fs.readFile(path.join(configRoot, "opencode", "opencode.jsonc"), "utf8");
  } catch {
    return false;
  }
  if (text.includes("opencode-bloodmotion") || text.includes("unbound.bloodmotion")) return false;
  const dir = runtimeDir();
  await fs.rm(dir, { recursive: true, force: true });
  await fs.rm(dir + ".lock", { recursive: true, force: true });
  await fs.rmdir(path.dirname(dir)).catch(() => {});
  return true;
}

export const __test = { acquireLock, releaseLock, lockIsStale, ready, executablePaths, repairExecutables, placeRuntime, archiveFor, glibcVersion, hasAvx2, removeRuntimeIfUninstalled };
