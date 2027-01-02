import { createHash, randomBytes } from "node:crypto";
import { spawn } from "node:child_process";
import fs from "node:fs/promises";
import { createWriteStream, existsSync, readFileSync } from "node:fs";
import { pipeline } from "node:stream/promises";
import path from "node:path";
import os from "node:os";
import { fileURLToPath } from "node:url";
import { downloadEnvironment, filmEnvironment } from "./film-policy.mjs";

export const VERSION = "1.0.0";
const SHELL_DIRECTORY = "chromium_headless_shell-1248";
const FFMPEG_DIRECTORY = "ffmpeg-1013";
const CFT_VERSION = "156.0.8078.4";
// playwright-core@1.64.1: browsers.json and the download/executable maps in
// lib/coreBundle.js. CfT URLs are listed in googlechromelabs.github.io/chrome-for-testing/156.0.8078.4.json.
// SHA-256 of the official ZIPs; checked against GCS object metadata for CfT and
// against both the Playwright storage CDN's metadata and Microsoft's ESRP mirror for FFmpeg.
const BROWSER_PINS = {
  "linux-x64": ["linux64", "c3e50596aef52c58f8fda3c6b3411c33d34c88b177b3ed1c2243359fd3b8ba20",
    "ffmpeg-linux", "ee986434d158f74fb5d9c5ff1092026ceedb63f324fe90b5be89460926b7b679", "ffmpeg-linux"],
  "linux-arm64": ["linux-arm64", "81ab9d4d3c301dc5fdfb6c541b9e6632b16fc819a6a854460f40a76fe2b2c476",
    "ffmpeg-linux-arm64", "457360e803a7d8d5f8f7f5ecf562b2d338f6b4f7f86339d0c31938a451e8878b", "ffmpeg-linux"],
  "darwin-x64": ["mac-x64", "8a9e4a32ba5b1a796f8b16d01896e355cf6662544d9743296394fd999d782331",
    "ffmpeg-mac", "ffdf08ab13def2b63e81ed9782e39debc5bd498220e8e134f9a36e984db6d9db", "ffmpeg-mac"],
  "darwin-arm64": ["mac-arm64", "94e4337b70cbc5638f0935fbc46b9f242bc7416f657e3fbe924baf348404b53d",
    "ffmpeg-mac-arm64", "63e48ce8d4a6d9d496383e5ac557b26466e719fa29126bbbd5f5f7016ac9229c", "ffmpeg-mac"],
  "win32-x64": ["win64", "5af4c82cf4b351ec4bad4c71dcf938af14fccea8a0eb0d5c2a7b49ccc922698c",
    "ffmpeg-win64", "0c4ee6c694e9bffea27128ab543ae573466c5245d7d16c054e40115d7d743874", "ffmpeg-win64.exe"],
};

function readLinuxRelease() {
  try { return readFileSync("/etc/os-release", "utf8"); } catch { return ""; }
}

function browserArchives({
  platform = process.platform,
  // Playwright uses the native hardware for macOS, including under Rosetta.
  arch = platform === "darwin" && os.cpus().some((cpu) => cpu.model.includes("Apple")) ? "arm64" : process.arch,
  release = os.release(),
  osRelease = platform === "linux" ? readLinuxRelease() : "",
} = {}) {
  const key = `${platform}-${arch}`;
  let supported = Object.hasOwn(BROWSER_PINS, key);
  let host = key;
  if (platform === "linux") {
    // Do not accept Playwright's fallback mapping of unknown Linux distros to Ubuntu.
    const id = /^ID=(?:"([^"]+)"|'([^']+)'|([^\s]+))$/m.exec(osRelease)?.slice(1).find(Boolean);
    const version = /^VERSION_ID=(?:"([^"]+)"|'([^']+)'|([^\s]+))$/m.exec(osRelease)?.slice(1).find(Boolean);
    supported &&= (id === "ubuntu" && ["22.04", "24.04", "26.04"].includes(version)) ||
      (id === "debian" && ["12", "13"].includes(version));
    host += ` (${id || "unknown distro"} ${version || "unknown version"})`;
  } else if (platform === "darwin") {
    // Playwright maps later Darwin releases to its latest Mac build.
    const major = release.split(".")[0];
    supported &&= /^\d+$/.test(major) && Number(major) >= 23;
    host += ` (Darwin ${release})`;
  }
  if (!supported) throw new Error(`OpenFilm has no pinned Playwright archives for ${host}.`);

  const [cft, shellHash, ffmpeg, ffmpegHash, ffmpegExecutable] = BROWSER_PINS[key];
  const shell = `chrome-headless-shell-${cft}`;
  return [
    {
      directory: SHELL_DIRECTORY,
      executable: [shell, platform === "win32" ? "chrome-headless-shell.exe" : "chrome-headless-shell"],
      url: `https://storage.googleapis.com/chrome-for-testing-public/${CFT_VERSION}/${cft}/${shell}.zip`,
      sha256: shellHash,
    },
    {
      directory: FFMPEG_DIRECTORY,
      executable: [ffmpegExecutable],
      url: `https://cdn.playwright.dev/builds/ffmpeg/1013/${ffmpeg}.zip`,
      sha256: ffmpegHash,
    },
  ];
}

function browserCacheMarker(archives) {
  return `openfilm ${VERSION} verified browsers v1\n` +
    archives.map(({ directory, sha256 }) => `${directory} ${sha256}\n`).join("");
}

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

export const __test = {
  acquireLock, releaseLock, lockIsStale, ready, repairExecutables, placeRuntime,
  browserArchives, browserCacheMarker, stageBrowserArchives, disablePlaywrightInstaller,
};

async function releaseLock(lock, token) {
  try {
    const owner = await lockOwner(lock);
    if (owner && owner.token === token) await fs.rm(lock, { recursive: true, force: true });
  } catch {}
}

function command(cmd, args, { cwd, env = filmEnvironment(), timeoutMs = 1800000 } = {}) {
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

async function stageBrowserArchives(tmp, archives, extractZip, fetchArchive = fetch) {
  const downloads = await fs.mkdtemp(path.join(tmp, ".browser-download-"));
  try {
    for (const archive of archives) {
      const zip = path.join(downloads, `${archive.directory}.zip`);
      const response = await fetchArchive(archive.url, {
        redirect: "error",
        signal: AbortSignal.timeout(600000),
      });
      if (response.status !== 200 || !response.body) {
        await response.body?.cancel();
        throw new Error(`Downloading OpenFilm's ${archive.directory} failed (HTTP ${response.status}).`);
      }
      await pipeline(response.body, createWriteStream(zip, { flags: "wx", mode: 0o600 }));
      if (await sha256File(zip) !== archive.sha256) {
        throw new Error(`OpenFilm's ${archive.directory} archive failed SHA-256 verification.`);
      }
    }

    // The pinned npm package supplies Playwright's extractor but never downloads these archives.
    for (const archive of archives) {
      const destination = path.join(tmp, "browsers", archive.directory);
      await extractZip(path.join(downloads, `${archive.directory}.zip`), { dir: destination });
      const executable = path.join(destination, ...archive.executable);
      if (!(await fs.lstat(executable)).isFile()) {
        throw new Error(`OpenFilm's ${archive.directory} archive did not contain its expected executable.`);
      }
      await repairExecutables([executable]);
      await fs.writeFile(path.join(destination, "INSTALLATION_COMPLETE"), "");
    }
  } finally {
    await fs.rm(downloads, { recursive: true, force: true });
  }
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

const BLOCKED_BROWSER_INSTALL = "console.error('OpenFilm only uses the verified browser downloads. Run the Unbound film command again to repair them.'); process.exitCode = 1;\\n";
const playwrightCLI = (dir) => path.join(dir, "node_modules", "playwright-core", "cli.js");

// OpenFilm retries a missing executable by launching Playwright's CLI
// installer. Keep that fallback off: only this plugin can stage the browser.
async function disablePlaywrightInstaller(dir) {
  const entry = playwrightCLI(dir);
  if (!(await fs.lstat(entry)).isFile()) throw new Error("OpenFilm’s pinned Playwright install is incomplete.");
  await fs.writeFile(entry, BLOCKED_BROWSER_INSTALL);
}

async function ready(dir, archives = browserArchives()) {
  const executables = archives.map(({ directory, executable }) => path.join(dir, "browsers", directory, ...executable));
  try {
    // Old .ready files predate archive verification; a repair must not make those binaries runnable.
    if (await fs.readFile(path.join(dir, ".ready"), "utf8") !== browserCacheMarker(archives) ||
        !(await fs.lstat(playwrightCLI(dir))).isFile() ||
        await fs.readFile(playwrightCLI(dir), "utf8") !== BLOCKED_BROWSER_INSTALL ||
        !existsSync(path.join(dir, "node_modules", "openfilm", "bin", "openfilm.mjs"))) return false;
    for (const executable of executables) {
      if (!(await fs.lstat(executable)).isFile()) return false;
    }
  } catch (error) {
    if (error.code === "ENOENT" || error.code === "ENOTDIR") return false;
    throw error;
  }
  await repairExecutables(executables);
  return true;
}

async function placeRuntime(tmp, dir, archives) {
  try {
    await fs.rename(tmp, dir);
    return;
  } catch {}
  if (await ready(dir, archives)) return;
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
    const state = path.join(stale, "state");
    const info = await fs.lstat(state).catch((error) => {
      if (error.code !== "ENOENT") throw error;
    });
    if (info) {
      if (!info.isDirectory()) throw new Error("OpenFilm’s saved state needs a normal directory.");
      await fs.cp(state, path.join(tmp, "state"), { recursive: true, verbatimSymlinks: true, errorOnExist: true, force: false });
    }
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

async function installInto(tmp, archives) {
  const pluginDir = path.dirname(fileURLToPath(import.meta.url));
  const tmpHome = path.join(tmp, "home");
  await fs.mkdir(tmpHome, { recursive: true });
  const binPath = process.platform === "darwin"
    ? ["/opt/homebrew/bin", "/usr/local/bin"].filter((dir) => existsSync(dir))
    : [];
  const env = {
    ...filmEnvironment(),
    PATH: [...binPath, filmEnvironment().PATH].filter(Boolean).join(":"),
    HOME: tmpHome,
    XDG_CONFIG_HOME: path.join(tmpHome, ".config"),
    XDG_CACHE_HOME: path.join(tmpHome, ".cache"),
    XDG_DATA_HOME: path.join(tmpHome, ".local", "share"),
    TMPDIR: tmpHome,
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

  const npmInstall = await command("npm", ["ci", "--ignore-scripts", "--no-audit", "--no-fund"], {
    cwd: tmp, env: { ...downloadEnvironment(), ...env }, timeoutMs: 1800000,
  });
  if (npmInstall.code !== 0) {
    throw new Error("Installing OpenFilm 1.0.0 failed: " + (npmInstall.stderr || npmInstall.stdout).trim().slice(0, 2000));
  }
  const extractor = path.join(tmp, "node_modules", "playwright-core", "lib", "coreBundle.js");
  const extractZip = async (archive, { dir }) => {
    const script = "require(process.argv[1]).utils.extractZip(process.argv[2], { dir: process.argv[3] }).catch((error) => { console.error(error); process.exitCode = 1; });";
    const unpack = await command("node", ["--eval", script, extractor, archive, dir], { cwd: tmp, env });
    if (unpack.code !== 0) throw new Error("Could not unpack OpenFilm's verified browser download: " + unpack.stderr.trim().slice(0, 1000));
  };
  await stageBrowserArchives(tmp, archives, extractZip);
  await disablePlaywrightInstaller(tmp);
  for (const name of ["home", "npm-cache", "npmrc"]) {
    await fs.rm(path.join(tmp, name), { recursive: true, force: true });
  }
  await fs.writeFile(path.join(tmp, ".ready"), browserCacheMarker(archives));
}

let installing;

export function ensureOpenFilm() {
  if (!installing) installing = installIfNeeded().finally(() => { installing = undefined; });
  return installing;
}

async function installIfNeeded() {
  const archives = browserArchives();
  const dir = runtimeDir();
  if (await ready(dir, archives)) return dir;
  await fs.mkdir(path.dirname(dir), { recursive: true });
  const lock = dir + ".lock";
  const token = await acquireLock(lock);
  const tmp = dir + ".tmp-" + process.pid + "-" + Date.now();
  try {
    if (await ready(dir, archives)) return dir;
    await fs.rm(tmp, { recursive: true, force: true });
    await fs.mkdir(tmp, { recursive: true });
    try {
      await fs.writeFile(path.join(tmp, ".unbound-film-download"), "openfilm " + VERSION + "\n", { mode: 0o600, flag: "wx" });
      await installInto(tmp, archives);
    } catch (error) {
      await fs.rm(tmp, { recursive: true, force: true });
      throw error;
    }
    await placeRuntime(tmp, dir, archives);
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
    ...filmEnvironment(),
    PATH: [...binPath, filmEnvironment().PATH].filter(Boolean).join(":"),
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
