import { execFile } from "node:child_process";
import { lstat, realpath, stat } from "node:fs/promises";
import path from "node:path";

import { listen } from "./listen.mjs";

/**
 * The server's permission rules ask before commands that can lose work. This settles the ones that can't: Git or a
 * rebuild brings everything back. It only ever turns "ask" into "allow" for the exact commands below, and anything it
 * can't read or check keeps asking. It also keeps a broad "Always allow" from covering texts sent as the owner.
 */

// Folders only tools write to, and folders that a person may also keep something in.
const CACHES = new Set([
  "node_modules", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".venv", "venv", ".build", "DerivedData",
  ".next", ".turbo", ".cache", ".gradle", ".parcel-cache",
]);
const OUTPUT = new Set(["build", "dist", "out", "target", "coverage"]);
const BY_HAND = [".env*", "*.pem", "*.key", "*.p8", "*.p12", "*.sqlite*"];
// Documents a build only copies. One that differs from every file Git tracks was written there.
const DOCUMENTS = ["*.md", "*.docx", "*.xlsx", "*.pptx", "*.pages", "*.numbers", "*.psd", "*.sketch", "*.fig"];
const ENDS = /^(?:\s*(?:2|&)?>\s*\/dev\/null)?(?:\s+2>&1)?\s*(?:&&|\|\||;|\n|$)\s*/;
const PLAIN = new Set(["command", "workdir", "timeout", "background", "description"]);

const run = (cwd, args) => new Promise((resolve) => {
  execFile("git", ["-C", cwd, ...args], { timeout: 5000, maxBuffer: 1 << 22, env: { ...process.env, GIT_OPTIONAL_LOCKS: "0", GIT_TERMINAL_PROMPT: "0" } },
    (error, stdout) => resolve(error ? undefined : stdout));
});

/** Splits a command into words, or returns nothing when a shell could read it as more than plain words. */
export function words(command) {
  const found = [];
  let rest = command.trim();
  if (/[\r\n]/.test(rest)) return;
  while (rest) {
    const match = /^(?:'([^']*)'|"([^"$`\\!]*)"|([\w@%+:,./-][\w@%+=:,./~^-]*))(?=\s|$)\s*/.exec(rest);
    if (!match) return;
    found.push(match[1] ?? match[2] ?? match[3]);
    rest = rest.slice(match[0].length);
  }
  return found;
}

/** Everything Git doesn't have a copy of under a path, as names relative to its repository. Undefined when that can't be told. */
async function unsaved(cwd, target = ".") {
  const [out, flags] = await Promise.all([
    run(cwd, ["status", "--porcelain", "-z", "--no-renames", "--untracked-files=all", "--ignored=matching", "--ignore-submodules=none", "--", target]),
    run(cwd, ["ls-files", "-v", "--", target]),
  ]);
  // Lower case or S: Git was told not to look at this file, so the status can't be trusted.
  if (out === undefined || flags === undefined || /^[a-zS] /m.test(flags)) return;
  return out.split("\0").filter(Boolean).map((line) => ({ state: line.slice(0, 2), file: line.slice(3).replace(/\/$/, "") }));
}
/** Lists what `find` finds, or nothing when it can't look everywhere in time. */
const find = (...args) => new Promise((resolve) => {
  execFile("find", args, { timeout: 5000, maxBuffer: 1 << 20 }, (error, stdout) => resolve(error ? undefined : stdout.split("\n").filter(Boolean)));
});
const or = (names) => names.flatMap((name, index) => [...(index ? ["-o"] : []), "-name", name]);

/** Whether all unsaved files are output that a rebuild brings back. `cwd` is anywhere in their repository. */
async function rebuildable(cwd, rows) {
  if (!rows) return false;
  const kept = rows.filter(({ state, file }) => state !== "!!" || !file.split("/").some((part) => CACHES.has(part)));
  if (!kept.length) return true;
  // Output counts only when Git ignores the whole folder and nothing in it looks like it was put there by hand.
  if (!kept.every(({ state, file }) => state === "!!" && OUTPUT.has(path.basename(file)))) return false;
  const top = await toplevel(cwd);
  const found = top && (await find(...kept.map(({ file }) => path.join(top, file)), "(", ...or([...CACHES]), ")", "-prune", "-o", "(", ...or([...BY_HAND, ...DOCUMENTS]), ")", "-print"));
  if (!found?.length) return !!found;
  if (found.length > 200 || !found.every((file) => DOCUMENTS.some((ending) => file.endsWith(ending.slice(1))))) return false;
  const [tracked, copies] = await Promise.all([run(top, ["ls-files", "-s", "-z"]), run(top, ["hash-object", "--", ...found])]);
  if (!tracked || !copies) return false;
  const known = new Set(tracked.split("\0").map((row) => row.split(" ")[1]));
  return copies.trim().split("\n").every((id) => known.has(id));
}

const exists = (file) => lstat(file).then(() => true, (error) => error.code !== "ENOENT");

/** Whether every commit, tag and stash of a repository, dropped ones too, is on a remote right now, and nothing in its folder is unsaved. */
async function spent(real) {
  const [rows, trees, dir, remotes] = await Promise.all([
    unsaved(real, ":/"), run(real, ["worktree", "list", "--porcelain"]), run(real, ["rev-parse", "--absolute-git-dir"]), run(real, ["remote"]),
  ]);
  const names = remotes?.split("\n").filter(Boolean);
  if (!dir || !names?.length || trees?.match(/^worktree /gm)?.length !== 1 || !(await rebuildable(real, rows))) return false;
  // Large files that may not be uploaded, and removed submodules with commits of their own.
  if ((await Promise.all(["lfs/objects", "modules"].map((name) => exists(path.join(dir.trim(), name))))).some(Boolean)) return false;
  // A branch deleted on the remote still looks saved here, so ask the remote itself.
  const there = await Promise.all(names.map((name) => run(real, ["ls-remote", "--heads", "--tags", name])));
  const listed = [...new Set(there.join("\n").match(/^[0-9a-f]{40,64}(?=\t)/gm) ?? [])];
  const known = await Promise.all(listed.slice(0, 500).map((id) => run(real, ["cat-file", "-e", `${id}^{commit}`]).then((out) => out !== undefined && id)));
  return (await run(real, ["log", "--format=%H", "-1", "--all", "--reflog", "HEAD", "--not", ...known.filter(Boolean)])) === "";
}

/** Whether every repository below a folder is spent. One that can't be read, or more than fit in the time, counts as not. */
async function repositoriesSpent(real, itself) {
  const found = await find(real, "(", "-name", ".git", "-prune", "-print", ")", "-o", "(", ...or([".hg", ".jj", "HEAD"]), ")", "-print");
  if (!found || found.length > 40) return false;
  for (const entry of found) {
    const folder = path.dirname(entry), name = path.basename(entry);
    if (folder === itself) continue;
    // HEAD beside objects is a bare repository. Swift's package mirrors are downloads.
    if (name === "HEAD" ? (await stat(path.join(folder, "objects")).catch(() => undefined)) && !/\/(\.build|SourcePackages)\/repositories\//.test(entry) : name !== ".git" || !(await spent(folder))) return false;
  }
  return true;
}

/** Whether no ignored folder that is about to go holds a repository of its own. */
async function noRepositories(cwd, rows) {
  const top = await toplevel(cwd);
  return !!top && (await Promise.all(rows.map(({ file }) => repositoriesSpent(path.join(top, file))))).every(Boolean);
}

const toplevel = async (cwd) => (await run(cwd, ["rev-parse", "--show-toplevel"]))?.trim();

async function removable(target) {
  const info = await lstat(target).catch((error) => (error.code === "ENOENT" ? null : undefined));
  if (info === null) return true; // Nothing there to lose.
  if (!info || info.isSymbolicLink()) return false;
  const real = await realpath(target), parent = path.dirname(real), top = await toplevel(parent);
  // The insides of a repository, bare ones too, hold its only copy of what isn't pushed.
  if (real.split(path.sep).includes(".git") || (!top && (await run(parent, ["rev-parse", "--git-dir"])) !== undefined)) return false;
  // A temporary folder is free to go unless it holds a repository with work that exists nowhere else.
  if (!top) return /^\/(?:private\/)?(?:var\/)?tmp\/[^/]/.test(real) && (!info.isDirectory() || repositoriesSpent(real));
  if (real === top || !real.startsWith(top + path.sep)) return false;
  if (info.isDirectory() && (await toplevel(real)) !== top) return false;
  const rows = await unsaved(parent, real);
  return (await rebuildable(parent, rows)) && (!info.isDirectory() || repositoriesSpent(real));
}

/** Whether moving to a commit would write over a file Git doesn't track now. */
async function overwrites(cwd, commit, rows) {
  const [out, insensitive] = await Promise.all([
    run(cwd, ["ls-tree", "-r", "--full-tree", "--name-only", "-z", commit]),
    run(cwd, ["config", "--bool", "core.ignorecase"]),
  ]);
  if (out === undefined) return true;
  const fold = insensitive?.trim() === "true" ? (file) => file.toLowerCase() : (file) => file;
  const files = new Set(out.split("\0").filter(Boolean).map(fold)), above = (file) => file.split("/").slice(0, -1).map((_, n, parts) => parts.slice(0, n + 1).join("/"));
  const folders = new Set([...files].flatMap(above));
  return rows.some(({ state, file }) => {
    const name = fold(file);
    return /[?!]/.test(state) && (files.has(name) || folders.has(name) || above(name).some((one) => files.has(one)));
  });
}

const CHECKS = {
  async rm([, ...args], at) {
    const end = args.indexOf("--");
    const isFlag = (arg, index) => arg.startsWith("-") && arg !== "-" && (end < 0 || index < end);
    const targets = args.filter((arg, index) => !isFlag(arg, index) && index !== end);
    if (!args.every((arg, index) => !isFlag(arg, index) || /^(-[rRfvid]+|--recursive|--force|--verbose|--dir)$/.test(arg))) return false;
    // After a name, some systems read a flag as another name.
    if (!targets.length || args.some((arg, index) => isFlag(arg, index) && index > args.indexOf(targets[0]))) return false;
    for (const target of targets) {
      if (target.split("/").includes("..") || target.includes("^") || !(path.isAbsolute(target) || at)) return false;
      if (!(await removable(path.resolve(at ?? "/", target)))) return false;
    }
    return true;
  },
  async git([, ...args], at) {
    let cwd = at;
    if (args[0] === "-C") {
      if ((!path.isAbsolute(args[1] ?? "") && !at) || args[1]?.split("/").includes("..")) return false;
      cwd = path.resolve(at ?? "/", args[1] ?? "."); args = args.slice(2);
    }
    cwd = cwd && (await realpath(cwd));
    if (!cwd) return false;
    const [name, ...rest] = args;
    if (name === "reset") {
      if (!rest.includes("--hard")) return false;
      const other = rest.filter((arg) => arg !== "--hard" && arg !== "-q" && arg !== "--quiet");
      if (other.length > 1 || other[0]?.startsWith("-")) return false;
      const rows = await unsaved(cwd, ":/");
      if ((await run(cwd, ["config", "--bool", "submodule.recurse"]))?.trim() === "true") return false;
      // A deleted file comes back. Anything Git doesn't track must not be in the way.
      return !!rows && rows.every((row) => /^(!!|\?\?|[ D]{2})$/.test(row.state)) && !(await overwrites(cwd, other[0] ?? "HEAD", rows));
    }
    if (name === "clean") {
      const flags = rest.filter((arg) => arg.startsWith("-"));
      if (flags.length !== rest.length || !flags.every((arg) => /^-[fdxXq]+$/.test(arg)) || /f.*f/.test(flags.join(""))) return false;
      const rows = await unsaved(cwd, ".");
      const ignored = rows?.filter((row) => row.state === "!!") ?? [];
      return !!rows && !rows.some((row) => row.state === "??") && (!/[xX]/.test(flags.join("")) || ((await rebuildable(cwd, ignored)) && noRepositories(cwd, ignored)));
    }
    if (name === "worktree" && rest[0] === "remove") {
      const targets = rest.slice(1).filter((arg) => arg !== "--force" && arg !== "-f");
      if (targets.length !== 1 || targets[0].startsWith("-") || rest.length !== 3) return false;
      const real = await realpath(path.resolve(cwd, targets[0])).catch(() => undefined);
      const [main, ...trees] = ((await run(cwd, ["worktree", "list", "--porcelain", "-z"])) ?? "").split("\0").filter((line) => line.startsWith("worktree ")).map((line) => line.slice(9));
      // Git also takes the end of a worktree's path as its name, before it looks at folders.
      const meant = [main, ...trees].filter((tree) => tree === real || tree?.endsWith(`/${targets[0].replace(/\/+$/, "")}`));
      if (!real || meant.length !== 1 || meant[0] !== real || real === main || !(await repositoriesSpent(real, real))) return false;
      const rows = await unsaved(real, ":/");
      const kept = await run(real, ["for-each-ref", "--contains", "HEAD", "--count=1", "refs/heads", "refs/remotes", "refs/tags"]);
      // Its own history goes with it: a commit made without a branch and left behind is only listed there.
      const [visited, branches] = await Promise.all([run(real, ["reflog", "show", "--format=%H", "HEAD"]), run(real, ["log", "-g", "--branches", "--format=%H"])]);
      const ids = (text) => [...new Set(text?.split("\n").filter(Boolean))].slice(0, 500);
      if (!visited || (await run(real, ["rev-list", "-1", ...ids(visited), "--not", "--branches", "--remotes", "--tags", ...ids(branches)])) !== "") return false;
      return !!kept?.trim() && rebuildable(real, rows);
    }
    if (name === "push") {
      // The lease means this copy already holds the commits being replaced.
      if (!rest.includes("--force-with-lease")) return false;
      const other = rest.filter((arg) => arg !== "--force-with-lease");
      const flags = other.filter((arg) => arg.startsWith("-"));
      const [remote = "origin", ref, ...more] = other.filter((arg) => !arg.startsWith("-"));
      if (more.length || !flags.every((arg) => /^(-u|--set-upstream|-q|--quiet|--no-verify)$/.test(arg)) || /[+:]/.test(ref ?? "")) return false;
      const branch = !ref || ref === "HEAD" ? (await run(cwd, ["symbolic-ref", "--short", "HEAD"]))?.trim() : ref.replace(/^refs\/heads\//, "");
      const main = (await run(cwd, ["symbolic-ref", "--short", `refs/remotes/${remote}/HEAD`]))?.trim().slice(remote.length + 1);
      if (!ref && (await run(cwd, ["rev-parse", "--abbrev-ref", "@{push}"]))?.trim() !== `${remote}/${branch}`) return false;
      // Settings can make one push cover other branches.
      const wide = await run(cwd, ["config", "--get-regexp", "^(push\\.(default|followtags|recursesubmodules)$|remote\\..*\\.(push|mirror)$)"]);
      if (wide?.split("\n").some((row) => row && !/^push\.default (simple|current|upstream|nothing)$/i.test(row))) return false;
      // With "upstream", a branch pushed by name goes to the one it follows, which can be main.
      if (ref && ref !== "HEAD" && /^push\.default upstream$/im.test(wide ?? "")) return false;
      // After a fetch the lease alone would replace someone else's commits, so this copy must have had them on its branch.
      const [there, had] = await Promise.all([run(cwd, ["rev-parse", "--verify", "-q", `refs/remotes/${remote}/${branch}`]), run(cwd, ["reflog", "show", "--format=%H", `refs/heads/${branch}`])]);
      if (!there || !had?.trim() || (await run(cwd, ["rev-list", "-1", there.trim(), "--not", ...new Set(had.trim().split("\n").slice(0, 200))])) !== "") return false;
      const [dropped, me] = await Promise.all([run(cwd, ["log", "--format=%ce", there.trim(), "--not", `refs/heads/${branch}`]), run(cwd, ["config", "user.email"])]);
      if (dropped === undefined || dropped.split("\n").some((email) => email && email !== me?.trim())) return false;
      return !!branch && !/^(main|master|trunk|develop|production|release([/-].*)?|gh-pages)$/.test(branch) && branch !== main;
    }
    return false;
  },
};

/** Whether a command's results can all be brought back. `at` is its folder, when known. */
export async function recoverable(command, at) {
  // Set for the whole server, these would make Git look somewhere else.
  if (process.env.GIT_DIR || process.env.GIT_WORK_TREE) return false;
  const parts = words(command);
  const check = parts && Object.hasOwn(CHECKS, path.basename(parts[0] ?? "")) ? CHECKS[path.basename(parts[0])] : undefined;
  if (!check || !/^(\/usr)?(\/bin\/)?\w+$/.test(parts[0])) return false;
  let timer;
  const late = new Promise((resolve) => (timer = setTimeout(() => resolve(false), 15_000)));
  return Promise.race([check(parts, at).catch(() => false), late]).finally(() => clearTimeout(timer));
}

/** The folder a shell call starts in, or nothing when it runs elsewhere. */
export function folder(input, base) {
  if (!input || typeof input.command !== "string" || Object.keys(input).some((key) => !PLAIN.has(key))) return;
  const at = input.workdir ?? base;
  return at && (path.isAbsolute(at) || base) ? path.resolve(base ?? "/", at) : undefined;
}

/**
 * The folder the risky commands run in, when they come first in the script. Anything else before them could change what
 * the checks below saw, or stop halfway. One `cd folder &&` to a folder that exists is fine.
 */
export async function leading(input, base, risky) {
  let at = folder(input, base), rest = input?.command?.trim();
  if (!at) return;
  const move = /^cd[ \t]+(\S+)[ \t]*&&\s*/.exec(rest);
  if (move) {
    const [to] = words(move[1]) ?? [];
    if (!to || to.startsWith("-") || process.env.CDPATH) return;
    at = path.resolve(at, to); rest = rest.slice(move[0].length);
    if (!(await stat(at).catch(() => undefined))?.isDirectory()) return;
  }
  const left = [...risky];
  while (left.length) {
    const index = left.findIndex((command) => rest.startsWith(command) && ENDS.test(rest.slice(command.length)));
    if (index < 0) return;
    rest = rest.slice(left[index].length).replace(ENDS, ""); left.splice(index, 1);
  }
  return at;
}

const bare = (text) => text.replace(/[\s'"\\]/g, "");
const pattern = (text) => {
  const source = text.replace(/[.+^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*").replace(/\?/g, ".");
  return new RegExp(`^${source.endsWith(" .*") ? `${source.slice(0, -3)}( .*)?` : source}$`, "s");
};
/** OpenCode's own rule order: the last match decides, and no match asks. */
export const ruling = (rules, action, resource) =>
  rules.findLast((rule) => pattern(rule.action).test(action) && pattern(rule.resource).test(resource));
export const effect = (rules, action, resource) => ruling(rules, action, resource)?.effect ?? "ask";

const PREFIX = "approved:";
/** The rules about sending a text as the owner (see `deploy/opencode/hub/opencode.jsonc.example`). */
const SENDS = new Set(["*imsg send*", "*osascript*Messages*send*"]);
/**
 * The sending rules these commands fall under. OpenCode saves "Always allow" for a program, such as "ssh *", so a yes to
 * tidying up on another computer would also let a chat send texts from it.
 */
export const sending = (rules, resources) => [...new Set(resources.map((resource) => ruling(rules, "shell", resource))
  .filter((rule) => rule?.effect === "ask" && SENDS.has(rule.resource)).map((rule) => rule.resource))];

export async function setupApprovals(ctx) {
  const calls = new Map();
  await ctx.tool.hook("execute.before", (event) => {
    if (event.tool !== "shell") return;
    calls.set(event.id, event);
    if (calls.size > 200) calls.delete(calls.keys().next().value);
  });
  /** The shell calls a request can come from. One made inside a Code Mode script only names the script, so its command has to match, whatever its spaces and quotes. */
  function origins(event) {
    const call = calls.get(event.source?.id);
    if (call) return [call.input];
    return [...calls.values()].filter(({ codemode, messageID, input }) => codemode && messageID === event.source?.messageID
      && typeof input?.command === "string" && event.resources.every((resource) => bare(input.command).includes(bare(resource)))).map((call) => call.input);
  }
  async function look(sessionID, agentID) {
    const session = await ctx.session.get({ sessionID });
    const agent = await ctx.agent.get({ agentID: agentID ?? session.agent ?? "build" });
    return { session, rules: [...((agent.data ?? agent).permissions ?? []), ...(session.permissions ?? [])] };
  }
  const remembered = (session, rule) => ctx.storage.get(`${PREFIX}${session.projectID}:${rule}`);

  await ctx.permission.hook("evaluate", async (event) => {
    if (event.effect === "deny" || event.action !== "shell" || !event.resources.length) return;
    try {
      const { session, rules } = await look(event.sessionID, event.agent);
      if (event.effect === "allow") {
        const asking = sending(rules, event.resources);
        if (!asking.length || (await Promise.all(asking.map((rule) => remembered(session, rule)))).every(Boolean)) return;
        event.effect = "ask";
        event.message ??= "An earlier Always allow didn't cover sending texts.";
      }
      const inputs = origins(event);
      if (!inputs.length) return;
      const effects = event.resources.map((resource) => effect(rules, "shell", resource));
      const risky = event.resources.filter((_, index) => effects[index] === "ask");
      if (effects.includes("deny") || !risky.length) return;
      // A Git command can change what the next one would find: what is ignored, or where a link leads.
      if (risky.length > 1 && !risky.every((command) => /^rm\s/.test(command))) return;
      for (const input of inputs) {
        const at = await leading(input, session.location?.directory, risky);
        if (!at) return;
        for (const command of risky) if (!(await recoverable(command, at))) return;
      }
      event.effect = "allow";
    } catch (error) {
      console.error("unbound approvals:", error?.message ?? error);
    }
  });
  // "Always allow" on a text counts from then on, for that way of sending in that project.
  // The copy that hears the answer may not be the one that heard the question.
  const asked = (globalThis[Symbol.for("unbound.asked")] ??= new Map());
  const listener = listen(ctx, "approvals", ["permission.asked", "permission.replied"], async ({ type, data }) => {
    try {
      if (type === "permission.asked") {
        if (data.action === "shell") asked.set(data.id, data);
        if (asked.size > 500) asked.delete(asked.keys().next().value);
        return;
      }
      const request = asked.get(data.requestID);
      if (request && data.reply === "always") {
        const { session, rules } = await look(request.sessionID);
        for (const rule of sending(rules, request.resources)) await ctx.storage.set(`${PREFIX}${session.projectID}:${rule}`, true);
      }
      asked.delete(data.requestID);
    } catch (error) {
      console.error("unbound approvals:", error?.message ?? error);
    }
  });
  return () => listener.stop();
}
