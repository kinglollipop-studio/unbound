import { createHash, randomBytes } from "node:crypto";
import { spawn } from "node:child_process";
import fs from "node:fs/promises";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import os from "node:os";

import { downloadEnvironment, filmEnvironment } from "./film-policy.mjs";

export const VERSION = "0.1.2";
export const SOURCE_ROOT = "bloodshot-" + VERSION;
export const SOURCE_SHA256 = "3350e29dd86c7c7e4d391fabbb42e72ea6ca8f00aa669e46ac9803235e03cd3a";
const BLOOD_SHA = "f3fc22cb0beab5bef698feaf274a7d472deb61af";
const BLOOD_REV = "0.0.23-f3fc22cb0";
const BLOOD_PKG_URL = "https://github.com/anomalyco/blood/archive/" + BLOOD_SHA + ".tar.gz";
const BLOOD_PKG_SHA256 = "c60354962c04f70e8a442c07977edf244d5383e2d626469df023f9e4fc55b4f9";
const BLOOD_PKG_DIRS = ["abi", "ui", "audio", "color", "timeline", "noise", "math", "materials", "motion"];

export function toolsRoot() {
  return path.resolve(process.env.UNBOUND_FILM_TOOLS || path.join(
    process.env.XDG_DATA_HOME || path.join(os.homedir(), ".local", "share"),
    "unbound", "film-tools"));
}

export function runtimeDir() { return path.join(toolsRoot(), "bloodshot", VERSION); }
export function sourceDir() { return path.join(runtimeDir(), "source"); }
export function binaryPath() { return path.join(runtimeDir(), "bin", "bloodshot"); }

const LINUX_FFMPEG_DIR = "ffmpeg-n8.1.4-54-gc9f829d653-linux64-gpl-shared-8.1";

const SOURCE = {
  url: "https://github.com/anomalyco/bloodshot/releases/download/v" + VERSION + "/bloodshot-source-" + VERSION + ".tar.gz",
  sha256: SOURCE_SHA256,
};

const LINUX = {
  bloodshot: {
    url: "https://anoma.ly/release/bloodshot/files/37a3842021b63577173ffcdda221608a6ac5f36ffa27f74e648754028fe73e2c/bloodshot-0.1.2-linux-x64.tar.gz",
    sha256: "37a3842021b63577173ffcdda221608a6ac5f36ffa27f74e648754028fe73e2c",
  },
  ffmpeg: {
    url: "https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/autobuild-2026-12-30-12-43/" + LINUX_FFMPEG_DIR + ".tar.xz",
    sha256: "5f7588b1031db32f98703dfe3dadbcbe274f9e793eac88408ecaeb7dddc80a55",
  },
  libglu: {
    url: "http://archive.ubuntu.com/ubuntu/pool/main/libg/libglu/libglu1-mesa_9.0.2-1.1build1_amd64.deb",
    sha256: "4288833eebfbf6b00d1ae98159f429e1f7f6398288c9305edeeb185d9ed048d9",
  },
  libopengl: {
    url: "http://archive.ubuntu.com/ubuntu/pool/main/libg/libglvnd/libopengl0_1.7.0-1build1_amd64.deb",
    sha256: "da36bd4d30c13b40b697fa8b72cc09d309ff36a5bd9750341ef78492bf3f3966",
  },
  mesa: {
    url: "http://archive.ubuntu.com/ubuntu/pool/main/m/mesa/mesa-vulkan-drivers_25.2.8-0ubuntu0.24.04.5_amd64.deb",
    sha256: "899f3708357e1cec871de41f34ab62303ea003f1fff2a41999b792af5e09e065",
  },
  blood: {
    url: "https://github.com/anomalyco/blood/releases/download/v0.0.23/blood-0.0.23-linux-x86_64.tar.gz",
    sha256: "22bc7b4896607dfc0d69dab91db54416b94367b81646e77d12054f682866ec9a",
  },
  wgpu: {
    url: "https://github.com/gfx-rs/wgpu-native/releases/download/v29.0.1.1/wgpu-linux-x86_64-release.zip",
    sha256: "95a4d90c071005a98d03eab348beaa6b07e16eb00d1dcdb9f8348f75eb97ec5a",
  },
};

const MAC = {
  bloodshot: {
    url: "https://anoma.ly/release/bloodshot/files/9a9b5a9eac22d4604675dcdb46731542e06eed8762abd054b1802463f34bf0cb/bloodshot-0.1.2-macos-arm64.tar.gz",
    sha256: "9a9b5a9eac22d4604675dcdb46731542e06eed8762abd054b1802463f34bf0cb",
  },
  blood: {
    url: "https://github.com/anomalyco/blood/releases/download/v0.0.23/blood-0.0.23-macos-arm64.tar.gz",
    sha256: "f211878a859e2c230a952092a10b07979783afc18d68ab321f4ea927c3e34355",
  },
};

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const LOCK_WAIT_MS = Number(process.env.UNBOUND_FILM_LOCK_WAIT_MS) > 0
  ? Number(process.env.UNBOUND_FILM_LOCK_WAIT_MS)
  : 1800000;

function command(cmd, args, { cwd, env = filmEnvironment(), timeoutMs = 600000 } = {}) {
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

async function download(url, dest, expected) {
  await fs.rm(dest, { force: true });
  try {
    const result = await command("curl", ["-q", "-fsSL", "--retry", "3", "--connect-timeout", "30", "-o", dest, url], { env: downloadEnvironment(), timeoutMs: 1800000 });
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

async function mapLimit(items, limit, fn) {
  let next = 0;
  const workers = Array.from({ length: Math.min(limit, items.length) }, async () => {
    while (true) {
      const index = next++;
      if (index >= items.length) return;
      await fn(items[index], index);
    }
  });
  await Promise.all(workers);
}

async function runTool(cmd, args, cwd) {
  const result = await command(cmd, args, { cwd, timeoutMs: 1800000 });
  if (result.code !== 0) {
    throw new Error(cmd + " " + args.join(" ") + " exited " + result.code + ": " + (result.stderr || result.stdout).trim().slice(0, 2000));
  }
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
  // If another live installer replaced the lock in the meantime, put it back.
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
      throw new Error("Another Bloodshot setup is already running" + who + ". Remove " + lock + " if no installer is running.");
    }
    await sleep(250);
  }
}

export const __test = { acquireLock, releaseLock, lockIsStale, ready, executablePaths, repairExecutables, placeRuntime };

async function releaseLock(lock, token) {
  try {
    const owner = await lockOwner(lock);
    if (owner && owner.token === token) await fs.rm(lock, { recursive: true, force: true });
  } catch {}
}

function executablePaths(dir) {
  const source = path.join(dir, "source");
  const files = [
    path.join(dir, "bin", "bloodshot"),
    path.join(source, ".toolchain", "blood-" + BLOOD_REV, "bin", "blood"),
  ];
  if (process.platform === "linux") {
    const ffmpegBin = path.join(dir, "ffmpeg", LINUX_FFMPEG_DIR, "bin");
    files.push(path.join(ffmpegBin, "ffmpeg"), path.join(ffmpegBin, "ffprobe"), path.join(ffmpegBin, "ffplay"));
    files.push(path.join(source, "sysroot", "usr", "lib", "llvm-19", "bin", "clang"));
    files.push(path.join(source, "unbound-bin", "clang"));
  }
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
      throw new Error("Bloodshot's cached file " + file + " is not executable and could not be made executable: " + error.message);
    }
    repaired++;
  }
  return repaired;
}

async function ready(dir) {
  if (!existsSync(path.join(dir, "bin", "bloodshot")) || !existsSync(path.join(dir, ".ready"))) return false;
  if (process.platform === "linux") {
    if (!existsSync(path.join(dir, "ffmpeg", LINUX_FFMPEG_DIR, "lib")) ||
        !existsSync(path.join(dir, "ffmpeg", LINUX_FFMPEG_DIR, "bin", "ffmpeg")) ||
        !existsSync(path.join(dir, "ffmpeg", LINUX_FFMPEG_DIR, "bin", "ffprobe")) ||
        !existsSync(path.join(dir, "debs", "usr", "lib", "x86_64-linux-gnu", "libGLU.so.1")) ||
        !existsSync(path.join(dir, "mesa", "usr", "share", "vulkan", "icd.d", "lvp_icd.json"))) return false;
  }
  const source = path.join(dir, "source");
  if (!existsSync(path.join(source, "scripts", "bloodshot")) ||
      !existsSync(path.join(source, "pkg", "abi", "package.blood")) ||
      !existsSync(path.join(source, ".toolchain", "blood-" + BLOOD_REV, "bin", "blood")) ||
      !existsSync(path.join(source, ".toolchain", "blood-" + BLOOD_REV, "bin", "std-store", "sysroot.k2"))) return false;
  if (process.platform === "linux") {
    if (!existsSync(path.join(source, "sysroot", "usr", "lib", "llvm-19", "bin", "clang")) ||
        !existsSync(path.join(source, "sysroot", "usr", "lib", "x86_64-linux-gnu", "libGLU.so.1")) ||
        !existsSync(path.join(source, "wgpu", "lib", "libwgpu_native.a")) ||
        !existsSync(path.join(source, "unbound-bin", "clang"))) return false;
  }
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

async function installSource(tmp) {
  const downloads = path.join(tmp, "downloads");
  const extract = path.join(tmp, "extract");
  await fs.mkdir(downloads, { recursive: true });
  await fs.mkdir(extract, { recursive: true });

  const sourceArchive = path.join(downloads, "bloodshot-source.tar.gz");
  await download(SOURCE.url, sourceArchive, SOURCE.sha256);
  await runTool("tar", ["-xzf", sourceArchive, "-C", extract], tmp);
  await fs.rename(path.join(extract, SOURCE_ROOT), path.join(tmp, "source"));
  await fs.rm(sourceArchive, { force: true });

  const source = path.join(tmp, "source");
  const toolchainBin = path.join(source, ".toolchain", "blood-" + BLOOD_REV, "bin");
  await fs.mkdir(toolchainBin, { recursive: true });
  const bloodArchive = path.join(downloads, "blood-toolchain.tar.gz");
  const bloodSpec = process.platform === "darwin" ? MAC.blood : LINUX.blood;
  await download(bloodSpec.url, bloodArchive, bloodSpec.sha256);
  await runTool("tar", ["-xzf", bloodArchive, "-C", toolchainBin], tmp);
  await fs.chmod(path.join(toolchainBin, "blood"), 0o755);
  await fs.rm(bloodArchive, { force: true });

  const pkgArchive = path.join(downloads, "blood-pkg-src.tar.gz");
  await download(BLOOD_PKG_URL, pkgArchive, BLOOD_PKG_SHA256);
  await fs.mkdir(extract, { recursive: true });
  const pkgExtract = path.join(extract, "pkg");
  await fs.mkdir(pkgExtract, { recursive: true });
  const paths = BLOOD_PKG_DIRS.map((name) => "blood-" + BLOOD_SHA + "/pkg/" + name);
  await runTool("tar", ["-xzf", pkgArchive, "-C", pkgExtract, "--strip-components=1", ...paths], tmp);
  await fs.rename(path.join(pkgExtract, "pkg"), path.join(source, "pkg"));
  await fs.rm(pkgArchive, { force: true });

  if (!existsSync(path.join(source, "pkg", "abi", "package.blood")) ||
      !existsSync(path.join(source, "pkg", "ui", "ui_host_table.h"))) {
    throw new Error("Bloodshot's workspace packages were not staged completely.");
  }

  if (process.platform === "linux") {
    const sysroot = path.join(source, "sysroot");
    await fs.mkdir(sysroot, { recursive: true });
    const specs = JSON.parse(readFileSync(new URL("./linux-sysroot.json", import.meta.url), "utf8"));
    const downloaded = path.join(tmp, "sysroot-debs");
    await fs.mkdir(downloaded, { recursive: true });
    await mapLimit(specs, 4, async (spec) => {
      const file = path.join(downloaded, spec.name + ".deb");
      await download(spec.url, file, spec.sha256);
    });
    for (const spec of specs) {
      const file = path.join(downloaded, spec.name + ".deb");
      await runTool("dpkg-deb", ["-x", file, sysroot], tmp);
      await fs.rm(file, { force: true });
    }
    await fs.rm(downloaded, { recursive: true, force: true });

    const wgpuArchive = path.join(downloads, "wgpu.zip");
    await download(LINUX.wgpu.url, wgpuArchive, LINUX.wgpu.sha256);
    const wgpuDir = path.join(source, "wgpu");
    await fs.mkdir(wgpuDir, { recursive: true });
    await runTool("unzip", ["-q", wgpuArchive, "-d", wgpuDir], tmp);
    await fs.rm(wgpuArchive, { force: true });

    const wrapperDir = path.join(source, "unbound-bin");
    await fs.mkdir(wrapperDir, { recursive: true });
    const wrapper = "#!/bin/sh\n" +
      'HERE="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"\n' +
      'RUNTIME="$(dirname -- "$HERE")"\n' +
      'FF="$RUNTIME/ffmpeg/' + LINUX_FFMPEG_DIR + '"\n' +
      'S="$HERE/sysroot"\n' +
      'W="$HERE/wgpu"\n' +
      'INC="-I$W/include -I$FF/include -I$S/usr/include -I$S/usr/include/x86_64-linux-gnu -I$S/usr/include/freetype2 -I$S/usr/include/harfbuzz"\n' +
      'LIB="-L$W/lib -L$FF/lib -L$S/usr/lib/x86_64-linux-gnu -Wl,-rpath-link,$FF/lib -Wl,-rpath-link,$S/usr/lib/x86_64-linux-gnu"\n' +
      'case " $* " in\n' +
      '  *" -c "*) exec "$S/usr/lib/llvm-19/bin/clang" $INC "$@" ;;\n' +
      '  *) exec "$S/usr/lib/llvm-19/bin/clang" $INC $LIB "$@" ;;\n' +
      'esac\n';
    const wrapperPath = path.join(wrapperDir, "clang");
    await fs.writeFile(wrapperPath, wrapper, { mode: 0o755 });
    await fs.chmod(wrapperPath, 0o755);
  }
}

async function installInto(tmp) {
  const downloads = path.join(tmp, "downloads");
  const extract = path.join(tmp, "extract");
  await fs.mkdir(downloads, { recursive: true });
  await fs.mkdir(extract, { recursive: true });
  await fs.mkdir(path.join(tmp, "bin"), { recursive: true });

  if (process.platform === "darwin" && process.arch === "arm64") {
    const archive = path.join(downloads, "bloodshot.tar.gz");
    await download(MAC.bloodshot.url, archive, MAC.bloodshot.sha256);
    await runTool("tar", ["-xzf", archive, "-C", extract], tmp);
    const binary = path.join(extract, "bloodshot");
    await fs.copyFile(binary, path.join(tmp, "bin", "bloodshot"), 1);
    await fs.chmod(path.join(tmp, "bin", "bloodshot"), 0o755);
    const signed = await command("codesign", ["--verify", "--strict", path.join(tmp, "bin", "bloodshot")], { timeoutMs: 60000 });
    if (signed.code === 0) {
      // Apple Silicon builds are signed by Anomaly Releases.
    } else if (signed.error?.code === "ENOENT") {
      // codesign is optional on minimal macOS hosts.
    } else {
      throw new Error("The Bloodshot binary's code signature did not verify: " + signed.stderr.trim());
    }
  } else if (process.platform === "linux" && process.arch === "x64") {
    const deb = await command("sh", ["-c", "command -v dpkg-deb"], { timeoutMs: 10000 });
    if (deb.code !== 0) throw new Error("Installing the Linux Bloodshot runtime needs dpkg-deb from the system package manager.");
    const unzip = await command("sh", ["-c", "command -v unzip"], { timeoutMs: 10000 });
    if (unzip.code !== 0) throw new Error("Installing Bloodshot's film compiler on Linux needs unzip.");
    const archive = path.join(downloads, "bloodshot.tar.gz");
    await download(LINUX.bloodshot.url, archive, LINUX.bloodshot.sha256);
    await runTool("tar", ["-xzf", archive, "-C", extract], tmp);
    await fs.copyFile(path.join(extract, "bloodshot"), path.join(tmp, "bin", "bloodshot"), 1);
    await fs.chmod(path.join(tmp, "bin", "bloodshot"), 0o755);

    const ffmpegArchive = path.join(downloads, "ffmpeg.tar.xz");
    await download(LINUX.ffmpeg.url, ffmpegArchive, LINUX.ffmpeg.sha256);
    await runTool("tar", ["-xJf", ffmpegArchive, "-C", extract], tmp);
    await fs.rename(path.join(extract, LINUX_FFMPEG_DIR), path.join(tmp, "ffmpeg-tmp"));
    await fs.rm(ffmpegArchive, { force: true });

    for (const [name, spec] of [["libglu", LINUX.libglu], ["libopengl", LINUX.libopengl], ["mesa", LINUX.mesa]]) {
      const file = path.join(downloads, name + ".deb");
      await download(spec.url, file, spec.sha256);
      await runTool("dpkg-deb", ["-x", file, name === "mesa" ? path.join(tmp, "mesa") : path.join(tmp, "debs")], tmp);
    }
    await fs.rm(path.join(tmp, "mesa", "usr", "lib", "x86_64-linux-gnu", "libvulkan_asahi.so"), { force: true });
  } else {
    throw new Error("Bloodshot has pinned builds for macOS arm64 and Linux x86_64 only. This server is " + process.platform + "/" + process.arch + ".");
  }
  await fs.rm(downloads, { recursive: true, force: true });
  await fs.rm(extract, { recursive: true, force: true });
  if (process.platform === "linux") {
    await fs.mkdir(path.join(tmp, "ffmpeg"), { recursive: true });
    await fs.rename(path.join(tmp, "ffmpeg-tmp"), path.join(tmp, "ffmpeg", LINUX_FFMPEG_DIR));
  }
  await installSource(tmp);
  await repairExecutables(executablePaths(tmp));
  await fs.writeFile(path.join(tmp, ".ready"), "bloodshot " + VERSION + " + blood 0.0.23 + source " + VERSION + "\n");
}

let installing;

export function ensureBloodshot() {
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
      await fs.writeFile(path.join(tmp, ".unbound-film-download"), "bloodshot " + VERSION + "\n", { mode: 0o600, flag: "wx" });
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
  for (const name of ["home", "cache", "tmp", "xdg-runtime"]) {
    await fs.mkdir(path.join(state, name), { recursive: true });
  }
  await fs.chmod(path.join(state, "xdg-runtime"), 0o700).catch(() => {});
  const env = {
    ...filmEnvironment(),
    HOME: path.join(state, "home"),
    XDG_CACHE_HOME: path.join(state, "cache"),
    XDG_RUNTIME_DIR: path.join(state, "xdg-runtime"),
    BLOOD_CACHE_DIR: path.join(state, "cache", "bloodshot"),
    TMPDIR: path.join(state, "tmp"),
  };
  if (process.platform === "linux") {
    const ffmpeg = path.join(dir, "ffmpeg", LINUX_FFMPEG_DIR);
    const source = path.join(dir, "source");
    const sysroot = path.join(source, "sysroot");
    const wgpu = path.join(source, "wgpu");
    const toolchain = path.join(source, ".toolchain", "blood-" + BLOOD_REV, "bin");
    const libs = [
      path.join(sysroot, "usr", "lib", "llvm-19", "lib"),
      path.join(sysroot, "usr", "lib", "x86_64-linux-gnu"),
      path.join(ffmpeg, "lib"),
      path.join(dir, "debs", "usr", "lib", "x86_64-linux-gnu"),
      path.join(dir, "mesa", "usr", "lib", "x86_64-linux-gnu"),
    ];
    env.LD_LIBRARY_PATH = libs.join(":");
    env.LIBRARY_PATH = [path.join(wgpu, "lib"), path.join(ffmpeg, "lib"), path.join(sysroot, "usr", "lib", "x86_64-linux-gnu")].join(":");
    env.PATH = [
      path.join(source, "unbound-bin"),
      path.join(sysroot, "usr", "lib", "llvm-19", "bin"),
      toolchain,
      path.join(ffmpeg, "bin"),
      env.PATH,
    ].filter(Boolean).join(":");
    env.WGPU_HOME = wgpu;
    env.BLOOD_CC = path.join(source, "unbound-bin", "clang");
    env.PKG_CONFIG_SYSROOT_DIR = sysroot;
    env.PKG_CONFIG_PATH = [
      path.join(sysroot, "usr", "lib", "x86_64-linux-gnu", "pkgconfig"),
      path.join(sysroot, "usr", "share", "pkgconfig"),
      path.join(ffmpeg, "lib", "pkgconfig"),
    ].join(":");
    env.FONTCONFIG_FILE = path.join(source, "scripts", "fonts-linux.conf");
    const icd = path.join(dir, "mesa", "usr", "share", "vulkan", "icd.d", "lvp_icd.json");
    if (existsSync(icd)) {
      env.VK_DRIVER_FILES = icd;
      env.VK_ICD_FILENAMES = icd;
    }
  } else if (process.platform === "darwin") {
    const bins = ["/opt/homebrew/bin", "/usr/local/bin"].filter((dir) => existsSync(dir));
    env.PATH = [...bins, env.PATH].filter(Boolean).join(":");
  }
  return env;
}
