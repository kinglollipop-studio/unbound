import { randomUUID, createHash } from "node:crypto";
import { lstat, mkdir, readFile, readdir, realpath, rm, rmdir, stat, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const activatedLocations = new Map();
const configNames = ["opencode.json", "opencode.jsonc"];
const absent = (error) => error.code === "ENOENT";
const readdirIfPresent = (directory) => readdir(directory, { withFileTypes: true }).catch((error) => {
  if (absent(error)) return [];
  throw error;
});

function parseConfig(text) {
  // Preserve quoted strings while stripping JSONC comments and trailing commas.
  const string = /"(?:[^"\\]|\\[\s\S])*"/.source;
  const withoutComments = text.replace(new RegExp(`${string}|//[^\\n]*|/\\*[\\s\\S]*?\\*/`, "g"),
    (part) => part.startsWith('"') ? part : " ");
  return JSON.parse(withoutComments.replace(new RegExp(`${string}|,(?=\\s*[}\\]])`, "g"),
    (part) => part === "," ? "" : part).replace(/^\uFEFF/, ""));
}

function configMatch(config, slug) {
  if (!config || typeof config !== "object" || Array.isArray(config)) throw new Error("Unknown settings");
  let found = false;
  for (const entries of [config.plugin, config.plugins]) {
    if (entries === undefined) continue;
    if (!Array.isArray(entries)) throw new Error("Unknown plugin list");
    for (const entry of entries) {
      const source = typeof entry === "string" ? entry : Array.isArray(entry) ? entry[0] : entry?.package;
      if (typeof source !== "string" || !source || /\{(?:file|env):/i.test(source)) throw new Error("Unknown plugin source");
      let target = decodeURIComponent(source);
      if (target.startsWith("@unbound/opencode-" + slug + "@") || target === "@unbound/opencode-" + slug ||
          target === "unbound." + slug || target.includes("unbound-opencode-" + slug + "-")) {
        found = true;
        continue;
      }
      // A renamed local script/archive can register any ID. Only recognize
      // other app-managed packages by their exact content-addressed layout.
      if (/^(?:file:|[.~\/]|[a-z]+:)/i.test(target) &&
          !/^file:\/\/?\/?.*\/\d+\.\d+\.\d+(?:[-+][\w.]+)?-[a-f0-9]{64}\/unbound-opencode-[\w.-]+\.tgz$/.test(target)) {
        throw new Error("Unrecognized local or remote plugin source");
      }
    }
  }
  return found;
}

async function existingProjectParent(directory) {
  for (let candidate = directory; ; candidate = path.dirname(candidate)) {
    // ENOENT for an old worktree is ordinary. An existing dangling link,
    // non-directory or unreadable path is still uncertainty, not absence.
    if (await present(candidate)) {
      const resolved = await realpath(candidate);
      if (!(await stat(resolved)).isDirectory()) throw new Error("Invalid project folder");
      return resolved;
    }
    if (candidate === path.dirname(candidate)) throw new Error("Missing project parent");
  }
}

async function inspectSettings(slug, directories) {
  const home = process.env.HOME || os.homedir();
  const global = path.resolve(process.env.XDG_CONFIG_HOME || path.join(home, ".config"), "opencode");
  const system = process.platform === "darwin" ? "/Library/Application Support/opencode" : "/etc/opencode";
  const pluginRoots = new Set([global, system]);
  if (process.env.OPENCODE_CONFIG_DIR) pluginRoots.add(path.resolve(process.env.OPENCODE_CONFIG_DIR));
  const files = new Set();
  for (const directory of directories) {
    for (let parent = await existingProjectParent(directory); ; parent = path.dirname(parent)) {
      for (const name of configNames) files.add(path.join(parent, name));
      pluginRoots.add(path.join(parent, ".opencode"));
      if (parent === path.dirname(parent)) break;
    }
  }
  for (const item of await readdirIfPresent(path.join(global, "project"))) {
    if (item.isDirectory() || item.isSymbolicLink()) pluginRoots.add(path.join(global, "project", item.name));
  }
  for (const directory of pluginRoots) {
    for (const name of configNames) files.add(path.join(directory, name));
    // Native discovery can register arbitrary code from either folder.
    for (const name of ["plugin", "plugins"]) {
      if ((await readdirIfPresent(path.join(directory, name))).length) throw new Error("Auto-discovered plugins");
    }
  }
  if (process.env.OPENCODE_CONFIG) files.add(path.resolve(process.env.OPENCODE_CONFIG));
  if (process.platform === "darwin") {
    for (const directory of ["/Library/Managed Preferences", path.join("/Library/Managed Preferences", os.userInfo().username)]) {
      if (await lstat(path.join(directory, "ai.opencode.managed.plist")).catch((error) => {
        if (!absent(error)) throw error;
      })) throw new Error("Managed settings");
    }
  }
  let found = false, anyDocument = false;
  for (const file of files) {
    const text = await readFile(file, "utf8").catch((error) => {
      if (!absent(error)) throw error;
      return undefined;
    });
    if (text === undefined) continue;
    anyDocument = true;
    found = configMatch(parseConfig(text), slug) || found;
  }
  if (process.env.OPENCODE_CONFIG_CONTENT !== undefined) {
    anyDocument = true;
    found = configMatch(parseConfig(process.env.OPENCODE_CONFIG_CONTENT), slug) || found;
  }
  return { found, anyDocument };
}

function isDead(pid) {
  if (!Number.isSafeInteger(pid) || pid < 1) return false;
  try { process.kill(pid, 0); }
  catch (error) { return error.code === "ESRCH"; }
  return false;
}

async function present(file) {
  return lstat(file).catch((error) => {
    if (!absent(error)) throw error;
  });
}

async function knownDirectories(ctx) {
  if (typeof ctx.session?.list !== "function") throw new Error("OpenCode's project inventory is unavailable");
  const directories = new Set();
  let cursor;
  const limit = 100;
  for (let page = 0; page < 60; page++) {
    const result = await ctx.session.list({ limit, cursor });
    if (!Array.isArray(result?.data) || result.data.length > limit || !result.cursor) throw new Error("Unknown project inventory");
    for (const session of result.data) {
      const location = session.location;
      if (!location || location.workspaceID || !path.isAbsolute(location.directory ?? "")) throw new Error("Unknown project location");
      directories.add(location.directory);
    }
    const next = result.cursor.next;
    if (!next || result.data.length < limit) return directories;
    if (next === cursor) break;
    cursor = next;
  }
  throw new Error("Incomplete project inventory");
}

async function ownsDirectory(directory, files, pin) {
  for (const name of files) {
    const marker = path.join(directory, name);
    if (!(await present(marker))?.isFile()) continue;
    const value = await readFile(marker, "utf8");
    if (value.startsWith(pin + "\n") || value.startsWith(pin + " ")) return true;
  }
  return false;
}

export async function filmLifecycle(ctx, dir, slug) {
  const directory = ctx.location.directory;
  const tool = path.dirname(dir);
  const version = path.basename(dir);
  const pin = slug + " " + version;
  const mayRemove = !ctx.location.workspaceID && Boolean(directory);
  if (!activatedLocations.has(tool)) activatedLocations.set(tool, new Set());
  const locations = activatedLocations.get(tool);
  if (directory) locations.add(directory);
  const candidates = new Set([directory]);
  // Setup and disposal happen for reloads too. Only a seen declaration that
  // subsequently disappeared is an uninstall candidate.
  const installed = mayRemove && await inspectSettings(slug, candidates).then((s) => s.found, () => false);

  const ownedByDeadProcess = async (entry) => {
    const match = /^\.(?:using|cleaning)-(\d+)-[a-f0-9-]+$/.exec(entry.name);
    return entry.isFile() && isDead(Number(match?.[1])) &&
      await readFile(path.join(tool, entry.name), "utf8") === os.hostname();
  };

  async function run(callback) {
    await mkdir(tool, { recursive: true });
    if (!(await lstat(tool)).isDirectory()) throw new Error("Choose a normal film-tools folder, not a linked one.");
    const lease = path.join(tool, ".using-" + process.pid + "-" + randomUUID());
    await writeFile(lease, os.hostname(), { mode: 0o600, flag: "wx" });
    try {
      for (const entry of await readdirIfPresent(tool)) {
        if (entry.name.startsWith(".cleaning-") && !(await ownedByDeadProcess(entry))) {
          throw new Error("Film tool cleanup is in progress; try again in a moment.");
        }
      }
      const name = createHash("sha256").update(directory).digest("hex");
      await writeFile(path.join(tool, ".location-" + name), directory, { mode: 0o600 });
      return await callback();
    } finally {
      await rm(lease, { force: true });
    }
  }

  async function cleanup() {
    if (!installed) return false;
    if (!(await present(tool))?.isDirectory()) return false;
    // Each operation publishes its marker before checking for the other.
    // Unique markers also let a later operation ignore a dead owner safely.
    const guard = path.join(tool, ".cleaning-" + process.pid + "-" + randomUUID());
    try { await writeFile(guard, os.hostname(), { mode: 0o600, flag: "wx" }); } catch { return false; }
    try {
      const staleUses = [];
      for (const entry of await readdirIfPresent(tool)) {
        const marker = path.join(tool, entry.name);
        if (marker === guard) continue;
        if (entry.name.startsWith(".using-")) {
          // The parent can die before its detached render exits. A stale
          // renderer lease isn't proof that the runtime is safe to remove.
          return false;
        } else if (entry.name.startsWith(".cleaning-")) {
          if (!(await ownedByDeadProcess(entry))) return false;
          staleUses.push(marker);
        } else if (entry.name.startsWith(".location-")) {
          if (!entry.isFile()) return false;
          const location = await readFile(marker, "utf8");
          if (!path.isAbsolute(location) || entry.name !== ".location-" + createHash("sha256").update(location).digest("hex")) return false;
          candidates.add(location);
        }
      }
      const known = await knownDirectories(ctx);
      const { found, anyDocument } = await inspectSettings(slug, new Set([...candidates, ...locations, ...known]));
      if (found || !anyDocument) return false;
      const lock = dir + ".lock";
      const lockInfo = await present(lock);
      if (lockInfo) {
        if (!lockInfo.isDirectory()) return false;
        const owner = JSON.parse(await readFile(path.join(lock, "owner.json"), "utf8"));
        if (owner.host !== os.hostname() || !isDead(owner.pid)) return false;
      }
      const runtime = await present(dir);
      if (runtime && (!runtime.isDirectory() || !(await ownsDirectory(dir, [".ready"], pin)))) return false;
      const entries = await readdirIfPresent(tool);
      for (const entry of entries) {
        const match = /^(.*)\.(?:tmp|stale)-(\d+)-\d+$/.exec(entry.name);
        const candidate = path.join(tool, entry.name);
        if (match?.[1] === version && entry.isDirectory() && isDead(Number(match[2])) &&
            await ownsDirectory(candidate, [".unbound-film-download", ".ready"], pin)) {
          await rm(candidate, { recursive: true, force: true });
        }
      }
      if (runtime) await rm(dir, { recursive: true, force: true });
      if (lockInfo) await rm(lock, { recursive: true, force: true });
      for (const marker of staleUses) await rm(marker, { force: true });
      // Location data is shared across versions. Older versions can still
      // need it, so discard it only when no other version is present.
      if (!entries.some((entry) => entry.name !== version && /^\d+\.\d+\.\d+(?:$|[.+-])/.test(entry.name))) {
        for (const entry of entries) {
          if (/^\.location-[a-f0-9]{64}$/.test(entry.name) && entry.isFile()) {
            await rm(path.join(tool, entry.name), { force: true });
          }
        }
      }
      return true;
    } catch {
      // A missing project, unknown settings source or unreadable marker is
      // not proof of uninstall. Keep the downloaded runtime.
      return false;
    } finally {
      await rm(guard, { force: true }).catch(() => {});
      await rmdir(tool).catch(() => {});
    }
  }
  return { run, cleanup };
}