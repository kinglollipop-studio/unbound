import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { constants as fsConstants } from "node:fs";
import { lstat, open, readFile, readdir, stat } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { ensureBloodmotion, binaryPath, environment, runtimeDir } from "./install.mjs";
import { filmLifecycle } from "./film-lifecycle.mjs";
import { projectPath, projectRoot } from "./film-policy.mjs";

const PLUGIN_ID = "unbound.bloodmotion";
const SKILL_ID = "bloodmotion";
const SKILL_PATH = fileURLToPath(new URL("./skills/bloodmotion/SKILL.md", import.meta.url));

// Bloodmotion 0.6.0: app/args.blood parses shared options for several commands;
// only expose public options that the selected command actually uses.
const ALIASES = new Map(Object.entries({
  "-c": "--composition", "-o": "--output", "--out": "--output", "--output-dir": "--output",
  "-q": "--quality", "-f": "--fps", "-w": "--workers", "--strict-all": "--strict",
}));
const META = new Map([
  ["--version", "--version"], ["-V", "--version"], ["--help", "--help"], ["-h", "--help"],
]);
const BOOLEAN_OPTIONS = {
  doctor: ["json"],
  check: ["json", "strict", "contrast", "lint-verbose", "strict-variables", "cache", "browser-gpu", "docker"],
  snapshot: ["json", "strict", "review", "keep", "no-end", "strict-variables", "cache", "browser-gpu", "docker"],
  render: ["json", "strict", "strict-variables", "quiet", "progress", "batch-fail-fast", "keep-sound",
    "cache", "browser-gpu", "docker"],
};
const DECIMAL = /^[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?$/i;
const CONTROL = /[\x00-\x1f\x7f]/;
const number = (value) => DECIMAL.test(value.trim()) ? Number(value) : NaN;
const bounded = (n, min, max) => Number.isFinite(n) && n >= min && n <= max;
const whole = (value, min, max = 999999999) => Number.isInteger(number(value)) && bounded(number(value), min, max);
const oneOf = (...values) => (value) => values.includes(value);
const rate = (value) => {
  const parts = value.split("/").map((part) => part.trim());
  if (parts.length === 1) return whole(parts[0], 1, 240);
  return parts.length === 2 && parts.every((part) => /^\d+$/.test(part) && part.length <= 20 &&
    BigInt(part) > 0n && BigInt(part) <= 18446744073709551615n) &&
    bounded(Number(parts[0]) / Number(parts[1]), 1, 240);
};
const nonnegative = (value) => bounded(number(value), 0, Number.MAX_VALUE);
const positive = (value) => nonnegative(value) && number(value) > 0;
const bitrate = (value) => positive(value.trim().replace(/[kmg]$/i, ""));
const moments = {
  at: [(v) => v.split(",").every(nonnegative), "comma-separated non-negative times in seconds"],
  range: [(v) => {
    const parts = v.split(/[,:]/);
    return parts.length === 2 && parts.every(nonnegative) && number(parts[1]) > number(parts[0]);
  }, "START,END in seconds, with 0 <= START < END"],
};
const VALUE_OPTIONS = {
  doctor: {},
  check: {
    ...moments, composition: null, variables: null, "variables-file": null,
    samples: [(v) => whole(v, 1), "a positive integer"], tolerance: [nonnegative, "non-negative pixels"],
  },
  snapshot: {
    ...moments, output: null, variables: null, "variables-file": null,
    frames: [(v) => whole(v, 1), "a positive integer"],
  },
  render: {
    composition: null, output: null, variables: null, "variables-file": null, batch: null,
    quality: [oneOf("draft", "looks", "standard", "high", "delivery"), "draft, looks, standard, high or delivery"],
    format: [oneOf("mp4", "webm", "mov", "gif", "png-sequence"), "mp4, webm, mov, gif or png-sequence"],
    codec: [oneOf("h264", "h265"), "h264 or h265"],
    fps: [rate, "an integer or exact fraction from 1 to 240"],
    start: [nonnegative, "non-negative seconds"], end: [nonnegative, "non-negative seconds"],
    resolution: [(v) => {
      const words = v.toLowerCase().split("-");
      const shape = ["landscape", "portrait", "square"];
      const size = ["1080p", "hd", "4k", "uhd", "1440p", "qhd", "720p", "480p"];
      return words.length === 1 ? [...shape, ...size].includes(words[0]) :
        words.length === 2 && words.some((word) => shape.includes(word)) && words.some((word) => size.includes(word));
    }, "a named resolution such as 1080p, portrait or square-4k"],
    crf: [(v) => whole(v, 0), "a non-negative integer"],
    "video-bitrate": [bitrate, "a positive bitrate such as 8M"],
    "max-bitrate": [bitrate, "a positive bitrate such as 8M"],
    "buffer-size": [bitrate, "a positive size such as 16M"],
    "keyframe-interval": [positive, "positive seconds"],
    "chroma-subsampling": [oneOf("420", "444"), "420 or 444"],
    "prores-profile": [oneOf("4444", "hq", "422", "lt", "proxy"), "4444, hq, 422, lt or proxy"],
    "batch-concurrency": [(v) => whole(v, 1), "a positive integer"],
    "gif-loop": [(v) => whole(v, 0, 65535), "an integer from 0 to 65535"],
    "vp9-cpu-used": [(v) => whole(v, -8, 8), "an integer from -8 to 8"],
    workers: [(v) => v === "auto" || whole(v, 1), "auto or a positive integer"],
    "page-motion-blur": [oneOf("off"), "off"],
  },
};

const ACTIVE = new Set(); // Child processes to stop when the plugin is unloaded.

function killGroup(child, sig) {
  if (!child?.pid) return;
  try {
    if (process.platform === "win32") child.kill(sig);
    else process.kill(-child.pid, sig);
  } catch {
    try { child.kill(sig); } catch {}
  }
}

function stopAll() {
  for (const child of ACTIVE) killGroup(child, "SIGTERM");
  const timer = setTimeout(() => {
    for (const child of ACTIVE) killGroup(child, "SIGKILL");
  }, 2000);
  timer.unref?.();
}

function clip(text, limit = 14000) {
  if (!text) return "";
  return text.length > limit ? text.slice(0, limit) + "\n… (" + (text.length - limit) + " more characters)" : text;
}

function runProcess(cmd, args, { cwd, env, timeoutMs, signal }) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(new Error("Stopped."));
      return;
    }
    let child;
    try {
      child = spawn(cmd, args, {
        cwd, env,
        detached: process.platform !== "win32",
        stdio: ["ignore", "pipe", "pipe"],
      });
    } catch (error) {
      reject(error);
      return;
    }
    ACTIVE.add(child);
    let stdout = "", stderr = "";
    const limit = 8 * 1024 * 1024;
    child.stdout?.on("data", (chunk) => { if (stdout.length < limit) stdout += chunk.toString(); });
    child.stderr?.on("data", (chunk) => { if (stderr.length < limit) stderr += chunk.toString(); });
    let stopped = null;
    let termTimer = null;
    const stop = (reason) => {
      if (stopped) return;
      stopped = reason;
      killGroup(child, "SIGTERM");
      termTimer = setTimeout(() => killGroup(child, "SIGKILL"), 2000);
      termTimer.unref?.();
    };
    const onAbort = () => stop("aborted");
    if (typeof signal?.addEventListener === "function") signal.addEventListener("abort", onAbort, { once: true });
    const timer = setTimeout(() => stop("timeout"), timeoutMs);
    const cleanup = () => {
      clearTimeout(timer);
      if (termTimer) clearTimeout(termTimer);
      ACTIVE.delete(child);
      if (typeof signal?.removeEventListener === "function") signal.removeEventListener("abort", onAbort);
    };
    child.on("error", (error) => { cleanup(); reject(error); });
    child.on("close", (code, sig) => {
      cleanup();
      resolve({ code: typeof code === "number" ? code : 1, signal: sig, stdout: String(stdout), stderr: String(stderr), stopped });
    });
  });
}

function parseArguments(args) {
  if (!Array.isArray(args) || !args.length) throw new Error("Pass Bloodmotion arguments, for example [\"doctor\"] or [\"check\", \"film/\", \"--json\"].");
  if (args.length > 60) throw new Error("Too many arguments for Bloodmotion.");
  if (args.some((arg) => typeof arg !== "string" || !arg.trim() || arg.length > 400 || arg.includes("\0"))) {
    throw new Error("Bloodmotion arguments must be non-empty text, at most 400 characters, without NUL characters.");
  }
  const command = args[0];
  if (META.has(command)) {
    if (args.length !== 1) throw new Error(command + " takes no extra arguments.");
    return { command: META.get(command) };
  }
  if (!Object.hasOwn(VALUE_OPTIONS, command)) {
    throw new Error(`Unsupported Bloodmotion command "${command}". Use one of: ${Object.keys(VALUE_OPTIONS).join(", ")}, --version or --help.`);
  }
  if (args.slice(1).some((arg) => arg === "--help" || arg === "-h")) {
    if (args.length !== 2) throw new Error("Use --help as a standalone option, without a page or other options.");
    // Upstream only handles help at the top level, not inside subcommands.
    return { command: "--help" };
  }
  const options = new Map();
  let page;
  for (let index = 1; index < args.length; index++) {
    const arg = args[index];
    if (!arg.startsWith("-")) {
      if (command === "doctor") throw new Error("Bloodmotion doctor takes no positional path.");
      if (page !== undefined) throw new Error(`Bloodmotion ${command} takes one folder or page.`);
      page = arg;
      continue;
    }
    const equal = arg.indexOf("=");
    const flag = equal < 0 ? arg : arg.slice(0, equal);
    const word = (ALIASES.get(flag) ?? flag).slice(2);
    const booleans = BOOLEAN_OPTIONS[command];
    const negative = word.startsWith("no-") && !booleans.includes(word);
    const name = negative ? word.slice(3) : word;
    const boolean = flag.startsWith("--") && booleans.includes(name);
    const values = VALUE_OPTIONS[command];
    if (!boolean && (!(flag.startsWith("--") || ALIASES.has(flag)) || negative || !Object.hasOwn(values, name))) {
      const supported = [...booleans, ...Object.keys(values)].map((name) => `--${name}`);
      throw new Error(`Unsupported Bloodmotion option ${flag} for ${command}. Use: ${supported.join(", ")}.`);
    }
    if (options.has(name)) throw new Error(`Duplicate Bloodmotion option --${name}.`);
    let value = equal < 0 ? undefined : arg.slice(equal + 1);
    if (boolean) {
      if (value !== undefined && value !== "true" && value !== "false") {
        throw new Error(`${flag} takes only true or false when a value is supplied.`);
      }
      options.set(name, (value !== "false") !== negative);
      continue;
    }
    if (value === undefined) {
      const next = args[index + 1];
      if (next === undefined || (next.startsWith("-") && next !== "-" && !DECIMAL.test(next))) {
        throw new Error(`${flag} needs a value.`);
      }
      value = next;
      index++;
    }
    if (!value.trim()) throw new Error(`${flag} needs a value.`);
    const rule = values[name];
    if (rule && !rule[0](value)) throw new Error(`--${name} requires ${rule[1]}.`);
    options.set(name, value);
  }
  if (options.has("variables") && options.has("variables-file")) {
    throw new Error("Use either --variables or --variables-file, not both.");
  }
  if (options.has("batch") && (options.has("variables") || options.has("variables-file"))) {
    throw new Error("Use either --batch or --variables/--variables-file, not both.");
  }
  for (const flag of ["batch-concurrency", "batch-fail-fast"]) {
    if (options.get(flag) && !options.has("batch")) throw new Error(`--${flag} requires --batch.`);
  }
  if (options.get("review") && options.has("at")) {
    throw new Error("--review picks its own times. Use it without --at.");
  }
  if (options.has("end") && number(options.get("end")) <= number(options.get("start") ?? "0")) {
    throw new Error("--end must be after --start.");
  }
  if (command === "render") {
    const format = options.get("format") ?? "mp4";
    if (options.has("crf") && options.has("video-bitrate")) throw new Error("Use either --crf or --video-bitrate, not both.");
    if (format === "mov" && (options.has("crf") || options.has("video-bitrate"))) {
      throw new Error("For MOV, use --prores-profile instead of --crf or --video-bitrate.");
    }
    if (format !== "mov" && options.has("prores-profile")) throw new Error("--prores-profile requires MOV.");
    if (format !== "mp4") {
      for (const flag of ["keyframe-interval", "max-bitrate", "buffer-size"]) {
        if (options.has(flag)) throw new Error(`--${flag} requires MP4.`);
      }
      if (options.get("codec") === "h265") throw new Error("--codec h265 requires MP4.");
      if (options.get("chroma-subsampling") === "444") throw new Error("--chroma-subsampling 444 requires MP4.");
    }
    if (options.has("buffer-size") && !options.has("max-bitrate")) throw new Error("--buffer-size requires --max-bitrate.");
  }
  return { command, page, options };
}

function object(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

async function pathInfo(filename, label) {
  try {
    return await stat(filename);
  } catch (error) {
    if (error.code === "ENOENT") return undefined;
    throw new Error(`${label} could not be checked: ${error.code ?? error.message}.`);
  }
}

async function checkedPath(root, value, label, { cwd, allowRoot, type, required = false } = {}) {
  if (CONTROL.test(value)) throw new Error(`${label} cannot contain control characters.`);
  const filename = await projectPath(root, value, { cwd, label, allowRoot });
  if (CONTROL.test(filename)) throw new Error(`${label} cannot resolve to a path with control characters.`);
  const info = await pathInfo(filename, label);
  if ((required && !info) || (info && type === "file" && !info.isFile())) {
    throw new Error(`${label} must name ${required ? "an existing regular file" : "a regular file"}: ${value}`);
  }
  if (info && type === "directory" && !info.isDirectory()) {
    throw new Error(`${label} must name a directory: ${value}`);
  }
  return filename;
}

async function checkGeneratedFiles(dir, label, namePattern) {
  let entries;
  try {
    entries = await readdir(dir, { withFileTypes: true });
  } catch (error) {
    if (error.code === "ENOENT") return;
    throw new Error(`${label} could not be listed: ${error.code ?? error.message}.`);
  }
  for (const entry of entries) {
    if (!namePattern.test(entry.name)) continue;
    const info = await lstat(path.join(dir, entry.name));
    if (!info.isFile() || info.nlink > 1) {
      throw new Error(`${label} cannot write ${entry.name}: expected a regular, non-linked file.`);
    }
  }
}

async function checkRenderOutput(root, output, options, label, cwd) {
  const sequence = options.get("format") === "png-sequence";
  const filename = await checkedPath(root, output, label, { cwd, type: sequence ? "directory" : "file" });
  if (sequence) {
    await checkGeneratedFiles(filename, label, /^(?:audio\.m4a|.*\.png)$/i);
  }
  if (options.get("keep-sound")) {
    await checkFileWrittenInPlace(root, path.basename(filename) + ".f32", "Bloodmotion sound output", path.dirname(filename));
  }
  return filename;
}

async function checkFileWrittenInPlace(root, relative, label, cwd) {
  const filename = await checkedPath(root, relative, label, { cwd, type: "file" });
  if (filename !== path.resolve(cwd, relative) || (await pathInfo(filename, label))?.nlink > 1) {
    throw new Error(`${label} cannot be a linked file.`);
  }
  return filename;
}

async function readBatchRows(filename) {
  // Bound the size of this preflight read, regardless of the file's reported size.
  const limit = 1024 * 1024;
  let handle;
  let raw;
  try {
    handle = await open(filename, fsConstants.O_RDONLY | fsConstants.O_NOFOLLOW | fsConstants.O_NONBLOCK);
    const info = await handle.stat();
    if (!info.isFile() || info.size > limit) throw new Error("Bloodmotion --batch needs a JSON file no larger than 1 MiB.");
    raw = Buffer.alloc(info.size + 1);
    let size = 0;
    while (size < raw.length) {
      const { bytesRead } = await handle.read(raw, size, raw.length - size);
      if (!bytesRead) break;
      size += bytesRead;
    }
    if (size !== info.size) throw new Error("Bloodmotion --batch file changed during validation. Try again.");
  } catch (error) {
    if (!error.code) throw error;
    throw new Error(`Bloodmotion --batch file could not be read: ${error.code}.`);
  } finally {
    await handle?.close();
  }
  let config;
  try {
    config = JSON.parse(raw.subarray(0, -1).toString("utf8"));
  } catch {
    throw new Error("Bloodmotion --batch needs valid JSON: an array of rows, or an object with only a rows array.");
  }
  const rows = Array.isArray(config) ? config :
    object(config) && Object.keys(config).length === 1 && Object.hasOwn(config, "rows") ? config.rows : null;
  if (!Array.isArray(rows) || !rows.length) throw new Error("Bloodmotion --batch needs a non-empty array of rows, or an object with only a rows array.");
  for (const [index, row] of rows.entries()) {
    if (!object(row) || !Object.values(row).every((value) =>
      typeof value === "string" || typeof value === "boolean" || Number.isFinite(value))) {
      throw new Error(`Bloodmotion --batch row ${index} must be an object of scalar variables (strings, numbers, booleans); nested data and configuration are not supported.`);
    }
  }
  return rows;
}

async function checkBatchOutput(root, batch, template, options, cwd) {
  const label = "Bloodmotion batch output";
  if (CONTROL.test(template)) throw new Error(`${label} cannot contain control characters.`);
  // Upstream expands {keys}, then writes a manifest and manifest.json.new next
  // to the outputs. Restrict templates to filenames so there is one checked
  // directory; do not allow values that have path or record separators.
  const parent = await checkedPath(root, path.dirname(template), label, { cwd, allowRoot: true, type: "directory" });
  const name = path.basename(template);
  const placeholder = /\{([A-Za-z0-9_.-]+)\}/g;
  if (!name || name === "." || name === ".." || /[{}]/.test(parent) || /[{}]/.test(name.replace(placeholder, ""))) {
    throw new Error(`${label} requires placeholders such as {name} or {index} only in the filename.`);
  }
  const rows = await readBatchRows(batch);
  const manifest = await checkFileWrittenInPlace(root, "manifest.json", "Bloodmotion batch manifest", parent);
  const staging = await checkFileWrittenInPlace(root, "manifest.json.new", "Bloodmotion batch manifest", parent);
  if (batch === manifest || batch === staging) throw new Error("Bloodmotion batch manifest would overwrite the batch input.");
  const taken = new Set([manifest, staging, batch]);
  for (const [index, row] of rows.entries()) {
    const target = name.replace(placeholder, (_, key) => {
      const part = key === "index" ? String(index) : Object.hasOwn(row, key) ? String(row[key]) : "";
      if (!/^[A-Za-z0-9_.-]+$/.test(part) || part === "." || part === "..") {
        throw new Error(`${label} placeholder {${key}} in row ${index} needs a safe filename component.`);
      }
      return part;
    });
    const output = await checkRenderOutput(root, target, options, `${label} for row ${index}`, parent);
    if (output !== path.resolve(parent, target)) throw new Error(`${label} for row ${index} cannot be a symbolic link.`);
    if (taken.has(output)) throw new Error(`${label} for row ${index} resolves to the same output as another row, manifest, or input.`);
    taken.add(output);
    if (options.get("keep-sound")) {
      if (taken.has(output + ".f32")) throw new Error(`${label} for row ${index} resolves to the same output as another row.`);
      taken.add(output + ".f32");
    }
  }
  return path.join(parent, name);
}

const argvPath = (filename) => process.platform === "win32" ? filename.replaceAll("\\", "/") : filename;

async function validateArguments(directory, args) {
  const { command, page, options } = parseArguments(args);
  const root = await projectRoot(directory);
  if (!options) return { command, root, args: [command] };
  const checked = [command];
  if (command !== "doctor") {
    const place = await checkedPath(root, page ?? ".", "Bloodmotion page", { allowRoot: true });
    // The pinned parser classifies the resolved positional path by extension.
    // --composition is a file relative to that page's directory, not an ID.
    const isPageFile = /\.html?$/.test(place);
    const pageDir = isPageFile ? path.dirname(place) : place;
    const info = await pathInfo(place, "Bloodmotion page");
    if (!(isPageFile ? info?.isFile() : info?.isDirectory())) {
      throw new Error(`Bloodmotion page must name an existing .html/.htm file or folder: ${page ?? "."}`);
    }
    checked.push(argvPath(place));
    const entry = options.get("composition");
    if (entry !== undefined && entry !== ".") {
      const composition = await checkedPath(root, entry, "Bloodmotion --composition file", { cwd: pageDir, type: "file", required: true });
      options.set("composition", argvPath(composition));
    } else if (!isPageFile) {
      await checkedPath(root, "index.html", "Bloodmotion page index.html", { cwd: pageDir, type: "file", required: true });
    }

    if (options.has("variables")) {
      const value = options.get("variables").trim();
      if (value === "-") throw new Error("Bloodmotion --variables cannot read stdin. Use a JSON object or --variables-file.");
      if (/^[{["]/.test(value)) {
        let parsed;
        try { parsed = JSON.parse(value); } catch {}
        if (!object(parsed)) throw new Error("Bloodmotion --variables needs a valid JSON object.");
        options.set("variables", value);
      } else {
        // The pinned CLI otherwise reads --variables as a filename.
        options.delete("variables");
        options.set("variables-file", value);
      }
    }
    if (options.has("variables-file")) {
      const filename = await checkedPath(root, options.get("variables-file"), "Bloodmotion --variables-file", { type: "file", required: true });
      options.set("variables-file", argvPath(filename));
    }
    if (command === "snapshot") {
      const explicit = options.get("output");
      const base = explicit ? null : await checkedPath(root, ".hyperframes/artifacts/snapshots",
        "Bloodmotion default snapshot output directory", { cwd: pageDir, type: "directory" });
      const output = await checkedPath(root, explicit ?? `snapshot-${randomUUID()}`,
        "Bloodmotion snapshot output", { cwd: base ?? root, type: "directory" });
      await checkGeneratedFiles(output, "Bloodmotion snapshot output", /^(?:(?:frame|beat|seam|at)-.*\.png|(?:contact-sheet|review).*\.jpg)$/i);
      options.set("output", argvPath(output));
    }
    if (command === "render") {
      const explicit = options.get("output");
      const defaultDir = explicit ? null : await checkedPath(root, "renders", "Bloodmotion default render output directory",
        { cwd: pageDir, type: "directory" });
      const format = options.get("format") ?? "mp4";
      const ext = format === "png-sequence" ? "" : `.${format}`;
      const output = explicit ?? `render-${randomUUID()}${options.has("batch") ? "-{index}" : ""}${ext}`;
      let filename;
      if (options.has("batch")) {
        const batch = await checkedPath(root, options.get("batch").trim(), "Bloodmotion --batch file", { type: "file", required: true });
        options.set("batch", argvPath(batch));
        filename = await checkBatchOutput(root, batch, output, options, defaultDir ?? root);
      } else {
        filename = await checkRenderOutput(root, output, options, "Bloodmotion render output", defaultDir ?? root);
      }
      options.set("output", argvPath(filename));
    }
  }
  // Canonical long forms match the pinned CLI's worker/batch option stripping;
  // e.g. --out parses at the top level, but only --output is stripped by batch.
  for (const [name, value] of options) {
    if (command === "doctor" && value === false) continue;
    checked.push(value === true ? `--${name}` : `--${name}=${value}`);
  }
  return { command, root, args: checked };
}

function registerRuntimeUse(ctx) {
  return filmLifecycle(ctx, runtimeDir(), "bloodmotion");
}

export const __test = { registerRuntimeUse, runProcess, validateArguments, stopAll };

export default {
  id: PLUGIN_ID,
  async setup(ctx) {
    const lifecycle = await registerRuntimeUse(ctx);
    const body = await readFile(SKILL_PATH, "utf8");
    await ctx.skill.transform((editor) => {
      if (!editor.get(SKILL_ID)) {
        editor.add({
          id: SKILL_ID,
          name: "bloodmotion",
          description: "Make, look at and render short videos and motion graphics from HTML pages with Bloodmotion (no browser needed). Use for titles, launch videos, product clips, explainers and motion graphics; HTML, CSS, SVG, GSAP, canvas, and WebGL on Linux.",
          autoinvoke: true,
          path: SKILL_PATH,
          content: body,
        });
      }
    });
    await ctx.tool.transform((tools) => {
      tools.add({
        name: "bloodmotion_run",
        description: "Run the pinned Bloodmotion 0.6.0 HTML-to-video renderer on this server. It prepares the pinned runtime once, renders without opening a browser window, checks command paths, removes keys from the environment, and isolates its cache. It is not a sandbox: only render films you made or read first. Write or edit a HyperFrames-style HTML page inside the project folder, then pass arguments relative to the project folder: [\"check\", \"film/\", \"--json\"], [\"snapshot\", \"film/\", \"--review\", \"--json\"], [\"render\", \"film/\", \"-o\", \"out/clip.mp4\", \"--quality\", \"draft\"], or [\"doctor\", \"--json\"]. Never opens a desktop app and never updates itself.",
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
              description: "Arguments for Bloodmotion, with paths relative to the project folder, such as [\"check\", \"film/\", \"--json\"], [\"snapshot\", \"film/\", \"--review\", \"--json\"], [\"render\", \"film/\", \"-o\", \"out/clip.mp4\", \"--quality\", \"draft\"] or [\"doctor\", \"--json\"]. Commands: render, check, snapshot, doctor, --version, --help.",
            },
            timeout_seconds: {
              type: "integer",
              minimum: 5,
              maximum: 3600,
              description: "How long the command may run, up to 60 minutes. Default 900 seconds.",
            },
          },
        },
        execute: async (input, call) => {
          const signal = call?.signal;
          if (signal?.aborted) throw new Error("Bloodmotion was stopped.");
          await validateArguments(ctx.location.directory, input?.arguments);
          return lifecycle.run(async () => {
            await call?.progress?.({ status: "Preparing Bloodmotion" })?.catch?.(() => {});
            const dir = await ensureBloodmotion();
            if (signal?.aborted) throw new Error("Bloodmotion was stopped.");
            // Installation can take a while; recheck paths before handing them to the CLI.
            const { root, args } = await validateArguments(ctx.location.directory, input?.arguments);
            const env = await environment(dir, root);
            const timeoutMs = Math.min(3600, Math.max(5, Number(input?.timeout_seconds) || 900)) * 1000;
            await call?.progress?.({ status: "Running Bloodmotion " + args.slice(0, 2).join(" ") })?.catch?.(() => {});
            const result = await runProcess(binaryPath(), args, { cwd: root, env, timeoutMs, signal });
            if (result.stopped === "aborted" || signal?.aborted) throw new Error("Bloodmotion was stopped.");
            if (result.stopped === "timeout") throw new Error("Bloodmotion ran longer than " + (timeoutMs / 1000) + " seconds and was stopped.\n" + clip(result.stdout + "\n" + result.stderr));
            const parts = [];
            if (result.code !== 0) parts.push("Bloodmotion exited with code " + result.code + ".");
            if (result.stdout.trim()) parts.push(clip(result.stdout.trim()));
            if (result.stderr.trim()) parts.push("stderr:\n" + clip(result.stderr.trim(), 4000));
            if (!parts.length) parts.push("Bloodmotion finished with no output.");
            return { content: parts.join("\n\n") };
          });
        },
      });
    });
    return async () => {
      stopAll();
      return lifecycle.cleanup();
    };
  },
};
