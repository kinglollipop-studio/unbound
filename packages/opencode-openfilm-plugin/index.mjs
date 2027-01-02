import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { lstat, mkdir, opendir, readFile, writeFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { ensureOpenFilm, cliPath, environment, runtimeDir } from "./install.mjs";
import { filmLifecycle } from "./film-lifecycle.mjs";
import { projectPath, projectRoot } from "./film-policy.mjs";

const PLUGIN_ID = "unbound.openfilm";
const SKILL_ID = "openfilm";
const SKILL_PATH = fileURLToPath(new URL("./skills/openfilm/SKILL.md", import.meta.url));
const HELP = new Set(["--help", "-h"]);
const SKILL_NAME = /^(?:[a-z0-9][a-z0-9-]{0,63}\/)?[a-z0-9][a-z0-9-]{0,63}$/;
const SKILL_TOPIC = /^[a-z][a-z0-9-]{0,63}$/;
const YES = /^(?:true|yes|on|1)$/i;
const NO = /^(?:false|no|off|0)$/i;
const TIME = /^\d+(?:\.\d+)?$/;
const RANGE = /^\d+(?:\.\d+)?-\d+(?:\.\d+)?$/;
const LOOK_MEDIA = /\.(?:mp4|mov|m4v|webm|mkv|avi|png|jpe?g|webp|gif|mp3|wav|m4a|qta|aac|ogg|flac|aiff?|caf)$/i;
const SOUND_MEDIA = /\.(?:mp4|m4v|mov|webm|mkv|avi|ogv|mp3|m4a|qta|wav|aac|ogg|oga|opus|flac|aif|aiff|aifc|caf|weba)$/i;
const CUT_STILL = /\.(?:png|jpe?g|webp|avif|gif|bmp|svg)$/i;
const HTML = /\.html?$/i;
const VIDEO_OUTPUT = /\.(?:mp4|webm|mov)$/i;
const CUT_PART = /#t=\d+(?:\.\d+)?,\d+(?:\.\d+)?$/;
const PROJECT_PARTS = new Set(["parts", "covers", "timelines"]);
const numeric = (min, max = Infinity, integer = false) => (word) => {
  const n = Number(word);
  return Boolean(word?.trim()) && Number.isFinite(n) && n >= min && n <= max && (!integer || Number.isInteger(n));
};
const loudness = numeric(-70, -5);

// A deliberately small subset of the OpenFilm 1.0.0 action schemas. Do not forward the
// upstream parser's generic JSON/file/stdin inputs or any option not listed for this action.
const ACTIONS = new Map([
  ["film look", {
    check: "boolean", frames: "boolean", full: "boolean", count: numeric(1, 200, true),
    loudness, "no-studio": "headless",
  }],
  ["film render", {
    out: "output", fps: numeric(1, 240), hdr: (word) => word === "hlg",
    "4k": "boolean", scale: numeric(0.1, 8), blur: "boolean", samples: numeric(1, 64, true),
    shutter: numeric(0, 1), alpha: "boolean", workers: numeric(1, 64, true),
    loudness, review: "boolean", "no-studio": "headless",
  }],
  ["cut add", { end: "boolean" }],
  ["sound analyze", { stream: numeric(1, 64, true), from: numeric(0), to: numeric(0) }],
]);
const COMMANDS = [...ACTIONS.keys(), "skills", "skill <name>", "actions"].join(", ");

function policyError(message) {
  return new Error("openfilm_run: " + message);
}

function parseCommand(args) {
  const [command, action, ...rest] = args;
  const isHelp = (words) => words.length === 1 && HELP.has(words[0]);
  if ((command === "actions" && args.length === 1) ||
      (command === "skills" && (args.length === 1 || isHelp(args.slice(1))))) {
    return { runArgs: args, targets: [], options: {} };
  }
  if (command === "skill") {
    const words = args.slice(1);
    const read = words.length > 0 && !["add", "remove"].includes(words[0]) &&
      (words.every((word) => SKILL_NAME.test(word)) ||
       (SKILL_NAME.test(words[0]) && words[1] === "--reference" && words.length > 2 &&
        words.slice(2).every((word) => SKILL_TOPIC.test(word))));
    if (read || isHelp(words)) return { runArgs: args, targets: [], options: {} };
    throw policyError("Use skill <name> to read a skill, or skill <name> --reference <topic> to read a reference.");
  }

  const key = `${command} ${action}`;
  const spec = ACTIONS.get(key);
  if (!spec) throw policyError(`Unsupported OpenFilm command. Use: ${COMMANDS}.`);
  if (isHelp(rest)) return { runArgs: args, targets: [], options: {} };

  const runArgs = [command, action];
  const options = Object.create(null);
  const targets = [];
  for (let i = 0; i < rest.length; i++) {
    const word = rest[i];
    if (!word.startsWith("-")) {
      targets.push(word);
      runArgs.push(word);
      continue;
    }
    const [flag, inline] = word.split(/=(.*)/s);
    const name = flag === "--noStudio" ? "no-studio" : flag.slice(2);
    if (!flag.startsWith("--") || !Object.hasOwn(spec, name)) {
      const supported = Object.keys(spec).map((option) => `--${option}`);
      throw policyError(`Unsupported OpenFilm option for ${key}: ${flag}. Use: ${supported.join(", ")}.`);
    }
    if (Object.hasOwn(options, name)) throw policyError(`Pass ${flag} only once.`);

    const type = spec[name];
    if (type === "boolean" || type === "headless") {
      let value = inline;
      const next = rest[i + 1];
      // OpenFilm treats 0 and 1 after --no-studio as time targets, not switch values.
      if (value === undefined && !(type === "headless" && (next === "0" || next === "1")) &&
          (YES.test(next) || NO.test(next))) value = rest[++i];
      if (value !== undefined && !YES.test(value) && !(type === "boolean" && NO.test(value))) {
        throw policyError(type === "headless" ? "OpenFilm must run with --no-studio enabled." : `${flag} must be true or false.`);
      }
      options[name] = value === undefined || YES.test(value);
      if (type === "boolean") runArgs.push(`${flag}=${options[name]}`);
      continue;
    }

    const value = inline ?? rest[++i];
    if (!value || value.startsWith("--") || (type === "output" ? value.startsWith("-") : !type(value))) {
      throw policyError(`Invalid value for ${flag}.`);
    }
    options[name] = value;
    runArgs.push(`${flag}=${value}`);
  }

  if (key === "film look") {
    const files = targets.filter((word) => !TIME.test(word) && !RANGE.test(word));
    if (targets.length > 48 || files.some((word) => !HTML.test(word) && !LOOK_MEDIA.test(word)) ||
        (files.length > 1 && (files.length !== targets.length || !files.every((word) => LOOK_MEDIA.test(word))))) {
      throw policyError("Use OpenFilm look with times or ranges, a local HTML or media file, or a list of local media files.");
    }
    if (options.check && (targets.length || Object.keys(options).some((key) => key !== "check" && key !== "no-studio"))) {
      throw policyError("Run OpenFilm film look --check without targets or other rendering options.");
    }
    return { key, runArgs: prepareArguments(runArgs), targets: files, options };
  }
  if (key === "film render" && (targets.length > 1 || (targets.length && !RANGE.test(targets[0])))) {
    throw policyError("Use OpenFilm film render with a time range (such as 0-1), or no target to render the full film.");
  }
  if (key === "sound analyze" && (targets.length !== 1 || !SOUND_MEDIA.test(targets[0]))) {
    throw policyError("Name one local media file for OpenFilm sound analyze.");
  }
  if (key === "cut add" && (!targets.length || targets.some((word) => {
    const source = word.replace(CUT_PART, "");
    return /^\s*\[/.test(word) || (!SOUND_MEDIA.test(source) && !CUT_STILL.test(source));
  }))) {
    throw policyError("Name local media files for OpenFilm cut add.");
  }
  return { key, runArgs: prepareArguments(runArgs), targets, options };
}

async function entryAt(file) {
  try {
    return await lstat(file);
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
    return undefined;
  }
}

// These trees are implicit inputs and outputs: upstream can read or replace arbitrary
// nested cache entries, discover project skills, or migrate an older .film directory.
async function checkToolTree(dir) {
  const info = await entryAt(dir);
  if (!info) return;
  if (info.isSymbolicLink()) throw policyError(`OpenFilm storage cannot be a symlink: ${dir}`);
  if (!info.isDirectory()) throw policyError(`OpenFilm storage must be a directory: ${dir}`);
  const entries = await opendir(dir);
  for await (const entry of entries) {
    const child = path.join(dir, entry.name);
    if (entry.isSymbolicLink()) throw policyError(`OpenFilm storage cannot contain a symlink: ${child}`);
    if (entry.isDirectory()) await checkToolTree(child);
    else if (!entry.isFile()) throw policyError(`OpenFilm storage must contain ordinary files: ${child}`);
  }
}

async function checkedPath(root, value, options) {
  const checked = await projectPath(root, value, options);
  // The CLI uses path.resolve before filesystem access. Check that spelling too,
  // since normalizing ".." before following a symlink can select a different file.
  const normalized = path.relative(root, path.resolve(root, value)) || ".";
  return normalized === value ? checked : projectPath(root, normalized, options);
}

async function localFile(cwd, value, { label, optional = false } = {}) {
  const checked = await checkedPath(cwd, value, { label: `OpenFilm ${label}` });
  const info = await entryAt(checked);
  if (info ? !info.isFile() : !optional) throw policyError(`${label} must name a regular local file: ${value}`);
  return info;
}

async function prepareInvocation(directory, input, args) {
  const command = parseCommand(args);
  const { key, targets, options } = command;
  const root = await projectRoot(directory);
  const cwd = input?.folder === undefined ? root : await checkedPath(root, input.folder, {
    label: "OpenFilm folder", allowRoot: true,
  });
  const cwdInfo = await entryAt(cwd);
  if (cwdInfo && !cwdInfo.isDirectory()) throw policyError("OpenFilm folder must be a directory.");

  const projectFolders = new Set([cwd]);
  const checkFile = (value, label = "input path", optional = false) => localFile(cwd, value, { label, optional });
  if (key === "film look" || key === "film render" || key === "cut add") {
    const hasFilm = await checkFile("film.html", "film.html path", true);
    const hasIndex = await checkFile("index.html", "index.html path", true);
    // Without an entry, upstream's default target can search above the selected film folder.
    const needsEntry = key === "film render" || (key === "film look" && !targets.length);
    if (needsEntry && !(options.check ? hasFilm : hasFilm || hasIndex)) {
      throw policyError(`No ${options.check ? "film.html" : "film.html or index.html"} in the OpenFilm folder.`);
    }
  }

  if (key !== "film render") {
    for (const target of targets) {
      if (key === "cut add") {
        const source = target.replace(CUT_PART, "");
        const literal = await checkFile(target, "input path", source !== target);
        if (!literal) await checkFile(source);
      } else {
        await checkFile(target);
        if (key === "sound analyze" && Number(options.stream ?? 1) === 1) {
          await checkFile(target.replace(/\.[^./]+$/, ".vtt"), "transcript path", true);
        }
      }
      // A named page can have its own nested film folder and implicit cache.
      if (key === "film look" && HTML.test(target)) {
        for (let dir = path.dirname(path.resolve(cwd, target)); dir !== cwd; dir = path.dirname(dir)) {
          projectFolders.add(dir);
          await checkFile(path.relative(cwd, path.join(dir, "film.html")), "film.html path", true);
          if (options.full) {
            await checkFile(path.relative(cwd, path.join(dir, "index.html")), "index.html path", true);
          }
        }
      }
    }
  }

  if (key === "film render" && options.out !== undefined) {
    if (!VIDEO_OUTPUT.test(options.out)) throw policyError("OpenFilm output path must end in .mp4, .mov, or .webm.");
    await checkFile(options.out, "output path", true);
    // OpenFilm also stages some encodes in a .openfilm directory beside the requested output.
    await checkToolTree(path.join(path.dirname(path.resolve(cwd, options.out)), ".openfilm"));
  }
  // A full render without --out writes beside the timeline; look --full reads
  // the newest default output for that timeline unless it was given a media file.
  if ((key === "film render" && !options.out && !targets.length) ||
      (key === "film look" && options.full && (!targets.length || HTML.test(targets[0])))) {
    const target = targets[0] && key === "film look" ? path.resolve(cwd, targets[0]) : path.join(cwd, "film.html");
    const parent = path.dirname(target);
    const base = ["film.html", "index.html"].includes(path.basename(target))
      ? path.basename(parent) : path.parse(target).name;
    if (key === "film look") {
      for (const ext of [".mp4", ".mov", ".webm"]) {
        await checkFile(path.relative(cwd, path.join(parent, base + ext)), "default output path", true);
      }
    } else {
      const ext = options.alpha ? ".webm" : ".mp4";
      await checkFile(path.relative(cwd, path.join(parent, base + ext)), "default output path", true);
    }
  }

  for (const dir of projectFolders) {
    // OpenFilm's outerProject can use the containing film for compound clips,
    // covers and timelines. Validate that ancestor's implicit state as well.
    if (PROJECT_PARTS.has(path.basename(path.dirname(dir)))) {
      const parent = path.dirname(path.dirname(dir));
      if (dir === root || path.relative(root, parent).split(path.sep)[0] === "..") {
        throw policyError("OpenFilm cannot use a containing film outside the workspace.");
      }
      await localFile(root, path.relative(root, path.join(parent, "film.html")), {
        label: "containing film.html path", optional: true,
      });
      projectFolders.add(parent);
    }
    for (const name of [".openfilm", ".film", "skills"]) {
      await checkToolTree(path.join(dir, name));
    }
    for (const tree of [".openfilm", ".film"]) {
      for (const name of ["id", ".gitignore", "opened"]) {
        const info = await entryAt(path.join(dir, tree, name));
        if (info && !info.isFile()) throw policyError(`OpenFilm ${tree}/${name} must be a regular file.`);
      }
    }
  }
  return { cwd, runArgs: command.runArgs };
}

function prepareArguments(args) {
  // OpenFilm 1.0 opens Studio by default for film look/render; the tool stays headless.
  if (args[0] === "film" && (args[1] === "look" || args[1] === "render") &&
      !args.includes("--no-studio") && !args.includes("--noStudio")) {
    return [...args.slice(0, 2), "--no-studio", ...args.slice(2)];
  }
  return args;
}

function clip(text, limit = 14000) {
  if (!text) return "";
  return text.length > limit ? text.slice(0, limit) + "\n… (" + (text.length - limit) + " more characters)" : text;
}

function runNode(cli, args, cwd, env, timeoutMs, signal) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(new Error("Stopped."));
      return;
    }
    let child;
    try {
      child = spawn("node", [cli, ...args], {
        cwd, env,
        detached: process.platform !== "win32",
        stdio: ["ignore", "pipe", "pipe"],
      });
    } catch (error) {
      reject(error);
      return;
    }
    let stdout = "", stderr = "";
    const limit = 8 * 1024 * 1024;
    child.stdout?.on("data", (chunk) => { if (stdout.length < limit) stdout += chunk.toString(); });
    child.stderr?.on("data", (chunk) => { if (stderr.length < limit) stderr += chunk.toString(); });
    let stopped = null;
    let termTimer = null;
    const killGroup = (sig) => {
      if (!child.pid) return;
      try {
        if (process.platform === "win32") child.kill(sig);
        else process.kill(-child.pid, sig);
      } catch {
        try { child.kill(sig); } catch {}
      }
    };
    const stop = (reason) => {
      if (stopped) return;
      stopped = reason;
      killGroup("SIGTERM");
      termTimer = setTimeout(() => killGroup("SIGKILL"), 2000);
      termTimer.unref?.();
    };
    const onAbort = () => stop("aborted");
    if (typeof signal?.addEventListener === "function") signal.addEventListener("abort", onAbort, { once: true });
    const timer = setTimeout(() => stop("timeout"), timeoutMs);
    const cleanup = () => {
      clearTimeout(timer);
      if (termTimer) clearTimeout(termTimer);
      if (typeof signal?.removeEventListener === "function") signal.removeEventListener("abort", onAbort);
    };
    child.on("error", (error) => { cleanup(); reject(error); });
    child.on("close", (code, sig) => {
      cleanup();
      resolve({ code: typeof code === "number" ? code : 1, signal: sig, stdout: String(stdout), stderr: String(stderr), stopped });
    });
  });
}

const PROJECT_ID = /^[\w-]{6,40}$/;

async function ensureProject(cwd) {
  const dir = path.join(cwd, ".openfilm");
  await mkdir(dir, { recursive: true });
  const idPath = path.join(dir, "id");
  let id = "";
  try {
    id = (await readFile(idPath, "utf8")).trim();
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
  }
  if (!PROJECT_ID.test(id)) {
    await writeFile(idPath, randomBytes(9).toString("base64url") + "\n");
  }
  for (const [name, body] of [[".gitignore", "*\n"], ["opened", ""]]) {
    await writeFile(path.join(dir, name), body, { flag: "wx" }).catch((error) => {
      if (error.code !== "EEXIST") throw error;
    });
  }
}

function registerRuntimeUse(ctx) {
  return filmLifecycle(ctx, runtimeDir(), "openfilm");
}

export const __test = { registerRuntimeUse, runNode, ensureProject, prepareArguments, prepareInvocation };

export default {
  id: PLUGIN_ID,
  async setup(ctx) {
    const lifecycle = await registerRuntimeUse(ctx);
    const body = await readFile(SKILL_PATH, "utf8");
    await ctx.skill.transform((editor) => {
      if (!editor.get(SKILL_ID)) {
        editor.add({
          id: SKILL_ID,
          name: "openfilm",
          description: "Make, edit, look at and render videos or motion graphics with OpenFilm (film.html and window.film). Use for a short film, launch video, explainer, animation or captioning.",
          autoinvoke: true,
          path: SKILL_PATH,
          content: body,
        });
      }
    });
    await ctx.tool.transform((tools) => {
      tools.add({
        name: "openfilm_run",
        description: "Run the pinned OpenFilm 1.0.0 film tool on this server. It prepares the pinned runtime once, keeps the project headless (no Studio window or service) and isolates caches. Use skills, skill, or actions for guidance; film look or film render for previews; cut add or sound analyze for local media. All paths must stay inside the selected film folder. Studio, publishing, and media downloads are not supported. Only run films you made or read first: they run with OpenCode’s rights.",
        options: { codemode: false },
        input: {
          type: "object",
          additionalProperties: false,
          required: ["arguments"],
          properties: {
            arguments: {
              type: "array",
              minItems: 1,
              maxItems: 60,
              items: { type: "string", minLength: 1, maxLength: 400 },
              description: "Arguments for OpenFilm, such as [\"film\", \"look\", \"1.5\"] or [\"film\", \"render\", \"0.5-1.5\", \"--workers\", \"1\", \"--fps\", \"30\", \"--out\", \"out/clip.mp4\"].",
            },
            folder: {
              type: "string",
              minLength: 1,
              maxLength: 400,
              description: "A project folder inside this project that holds film.html, such as \"films/launch\". Leave it out to use the project folder itself.",
            },
            timeout_seconds: {
              type: "integer",
              minimum: 5,
              maximum: 1800,
              description: "How long the command may run, up to 30 minutes. Default 600 seconds.",
            },
          },
        },
        execute: async (input, call) => {
          const args = input?.arguments;
          if (!Array.isArray(args) || !args.length) throw new Error("Pass OpenFilm arguments, such as [\"skills\"] or [\"film\", \"look\", \"1.5\"].");
          if (args.length > 60) throw new Error("Too many arguments for OpenFilm.");
          if (args.some((arg) => typeof arg !== "string" || !arg.trim() || arg.length > 400 || arg.includes("\0"))) {
            throw new Error("OpenFilm arguments must be nonempty strings of at most 400 characters.");
          }
          if (input?.folder !== undefined && (typeof input.folder !== "string" || !input.folder.trim() || input.folder.length > 400)) {
            throw new Error("folder must be a relative folder path inside the project.");
          }
          const signal = call?.signal;
          if (signal?.aborted) throw new Error("OpenFilm was stopped.");
          await prepareInvocation(ctx.location.directory, input, args);
          return lifecycle.run(async () => {
            await call?.progress?.({ status: "Preparing OpenFilm" })?.catch?.(() => {});
            const dir = await ensureOpenFilm();
            if (signal?.aborted) throw new Error("OpenFilm was stopped.");
            const env = await environment(dir);
            const timeoutMs = Math.min(1800, Math.max(5, Number(input?.timeout_seconds) || 600)) * 1000;
            await call?.progress?.({ status: "Running OpenFilm " + args.slice(0, 2).join(" ") })?.catch?.(() => {});
            // Runtime setup can take time. Check paths again before local writes or spawn.
            const { cwd, runArgs } = await prepareInvocation(ctx.location.directory, input, args);
            // An id anchors upstream's nearest-project search in this workspace, even for skill help.
            await ensureProject(cwd);
            const result = await runNode(cliPath(), runArgs, cwd, env, timeoutMs, signal);
            if (result.stopped === "aborted" || signal?.aborted) throw new Error("OpenFilm was stopped.");
            if (result.stopped === "timeout") throw new Error("OpenFilm ran longer than " + (timeoutMs / 1000) + " seconds and was stopped.\n" + clip(result.stdout + "\n" + result.stderr));
            const parts = [];
            if (result.code !== 0) parts.push("OpenFilm exited with code " + result.code + ".");
            if (result.stdout.trim()) parts.push(clip(result.stdout.trim()));
            if (result.stderr.trim()) parts.push("stderr:\n" + clip(result.stderr.trim(), 4000));
            if (!parts.length) parts.push("OpenFilm finished with no output.");
            return { content: parts.join("\n\n") };
          });
        },
      });
    });
    return lifecycle.cleanup;
  },
};
