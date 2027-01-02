import { createHash } from "node:crypto";
import { spawn } from "node:child_process";
import { readFile, writeFile, rename, mkdir, stat, realpath } from "node:fs/promises";
import { existsSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { ensureBloodshot, binaryPath, environment, runtimeDir, sourceDir } from "./install.mjs";

const PLUGIN_ID = "unbound.bloodshot";
const SKILL_ID = "bloodshot";
const SKILL_PATH = fileURLToPath(new URL("./skills/bloodshot/SKILL.md", import.meta.url));

const FILM_COMMANDS = new Set(["build", "verify", "params", "inspect", "frame", "render", "scout", "strip", "beats", "proof"]);
const SOURCE_COMMANDS = new Set([
  ...FILM_COMMANDS,
  "list", "catalog", "probe", "sheet", "image", "qa", "frames", "review", "diff", "lab",
  "state-diff", "project", "track", "daylight", "performance", "help",
]);
const STANDALONE_COMMANDS = new Set(["demo", "version", "measure"]);
const META_COMMANDS = new Set(["doc", "where"]);
const ALLOWED = new Set([...SOURCE_COMMANDS, ...STANDALONE_COMMANDS, ...META_COMMANDS]);

const DOCS = {
  skill: "skills/bloodshot/SKILL.md",
  "first-film": "skills/bloodshot/references/first-film.md",
  iteration: "skills/bloodshot/references/iteration.md",
  rendering: "skills/bloodshot/references/rendering.md",
  qa: "skills/bloodshot/references/qa.md",
  camera: "skills/bloodshot/references/camera.md",
  direction: "skills/bloodshot/references/direction.md",
  lighting: "skills/bloodshot/references/lighting.md",
  materials: "skills/bloodshot/references/materials.md",
  geometry: "skills/bloodshot/references/geometry.md",
  graphics: "skills/bloodshot/references/graphics.md",
  sound: "skills/bloodshot/references/sound.md",
  acting: "skills/bloodshot/references/acting.md",
  simulation: "skills/bloodshot/references/simulation.md",
  liquid: "skills/bloodshot/references/liquid.md",
  footage: "skills/bloodshot/references/footage.md",
  grade: "skills/bloodshot/references/grade.md",
  engine: "skills/bloodshot/references/engine.md",
  setup: "docs/setup.md",
  films: "docs/films.md",
};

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

function sanitizeBase(name) {
  const clean = String(name).replace(/[^A-Za-z0-9_]+/g, "_").replace(/^_+|_+$/g, "").slice(0, 36) || "film";
  return /^[A-Za-z]/.test(clean) ? clean : "f_" + clean;
}

function uniqueFilmName(key, base) {
  const hash = createHash("sha256").update(key).digest("hex").slice(0, 8);
  return "u_" + hash + "_" + sanitizeBase(base);
}

async function prepareOutputs(root, command, args) {
  const outputs = [];
  if (command === "frame" && args.length >= 3 && !args[2].startsWith("-")) outputs.push(args[2]);
  else if (["render", "strip", "proof"].includes(command) && args.length >= 2 && !args[1].startsWith("-")) outputs.push(args[1]);
  else if (command === "beats" && args.length >= 2 && !args[1].startsWith("-")) outputs.push(args[1]);
  for (let index = 1; index < args.length - 1; index++) {
    if (args[index] === "--out" || args[index] === "-o") outputs.push(args[index + 1]);
  }
  for (const output of outputs) {
    if (!output || output.startsWith("-") || output.includes("://") || path.isAbsolute(output)) continue;
    const absolute = path.resolve(root, output);
    if (!absolute.startsWith(root + path.sep)) continue;
    const parent = path.dirname(absolute);
    await mkdir(parent, { recursive: true }).catch(() => {});
    if (command === "beats") await mkdir(absolute, { recursive: true }).catch(() => {});
  }
}

async function stageFilm(root, source, film) {
  if (typeof film !== "string" || !film.trim() || film.length > 400 || film.includes("\0")) {
    throw new Error("Pass film: a path to your .blood film inside the project folder, for example \"out/paper_boat.blood\".");
  }
  let content = null;
  let base = null;
  let key = null;
  if (!film.includes("/") && !film.includes("\\") && !film.endsWith(".blood")) {
    // A short built-in name that already exists in the source checkout.
    for (const folder of ["flagship", "bgrep", "hex", "studies"]) {
      if (existsSync(path.join(source, "src", "examples", folder, film + ".blood"))) {
        return { name: film, builtin: true };
      }
    }
    const example = path.join(source, "skills", "bloodshot", "examples", film + ".blood");
    if (existsSync(example)) {
      content = await readFile(example, "utf8");
      base = path.basename(film, ".blood");
      key = "builtin:" + film;
    }
  }
  if (content === null) {
    if (path.isAbsolute(film)) throw new Error("film must be a relative path inside the project folder.");
    const absolute = path.resolve(root, film);
    if (!absolute.startsWith(root + path.sep)) throw new Error("film must stay inside the project folder.");
    if (!absolute.endsWith(".blood")) throw new Error("film must point to a .blood source file.");
    if (!existsSync(absolute)) {
      throw new Error("No Blood film source at " + film + ". Write the film file inside the project folder first, then pass film: \"" + film + "\".");
    }
    content = await readFile(absolute, "utf8");
    base = path.basename(film, ".blood");
    const projectRoot = await realpath(root).catch(() => path.resolve(root));
    key = "project:" + projectRoot + ":" + path.relative(root, absolute);
  }
  const safe = uniqueFilmName(key, base);
  const namespace = "bloodshot." + safe;
  const rewritten = /^[ \t]*namespace[ \t]+[A-Za-z_][A-Za-z0-9_.]*/m.test(content)
    ? content.replace(/^([ \t]*namespace[ \t]+)[A-Za-z_][A-Za-z0-9_.]*/m, "$1" + namespace)
    : content;
  const destination = path.join(source, "src", "examples", "flagship", safe + ".blood");
  const existing = existsSync(destination) ? await readFile(destination, "utf8") : null;
  if (existing !== rewritten) {
    await mkdir(path.dirname(destination), { recursive: true });
    const temporary = path.join(path.dirname(destination), "." + safe + ".tmp-" + process.pid + "-" + Date.now());
    await writeFile(temporary, rewritten);
    await rename(temporary, destination);
  }
  return { name: safe, builtin: false };
}

export const __test = { runProcess, stageFilm };

export default {
  id: PLUGIN_ID,
  async setup(ctx) {
    const body = await readFile(SKILL_PATH, "utf8");
    await ctx.skill.transform((editor) => {
      if (!editor.get(SKILL_ID)) {
        editor.add({
          id: SKILL_ID,
          name: "bloodshot",
          description: "Write, render and review original short films with Bloodshot (Blood source): 3D or 2D scenes, cameras, lighting, cuts and sound. Use for a film, still frame, contact sheet, or picture and sound quality checks.",
          autoinvoke: true,
          path: SKILL_PATH,
          content: body,
        });
      }
    });
    await ctx.tool.transform((tools) => {
      tools.add({
        name: "bloodshot_run",
        description: "Run the pinned Bloodshot 0.1.2 source tools and Blood 0.0.23 compiler on this server. Read Bloodshot's own film-writing guide with arguments [\"doc\", \"first-film\"] and its engine catalog with [\"catalog\", query]. Write your own .blood film inside the project folder, then pass film (for example \"out/paper_boat.blood\") with arguments like [\"verify\"], [\"frame\", \"f0\", \"out/f0.png\"], [\"render\", \"out/preview.mp4\", \"--from\", \"f0\", \"--to\", \"f150\", \"--size\", \"640x360\", \"--fps\", \"30\"], or [\"params\"]. It prepares the pinned runtime and compiler once, sets up the graphics libraries, runs headless, and keeps paths relative to the project folder. Never opens the desktop viewer and never updates itself.",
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
              description: "Arguments for Bloodshot. For film commands leave out the film name and pass it in the film field: [\"verify\"], [\"frame\", \"f0\", \"out/f0.png\"], [\"render\", \"out/preview.mp4\", \"--from\", \"f0\", \"--to\", \"f150\"], [\"params\"], [\"strip\", \"out/contact.png\"]. Other commands: [\"catalog\", \"Stage\", \"--json\"], [\"sheet\", ...], [\"qa\", ...], [\"doc\", \"first-film\"], [\"where\"].",
            },
            film: {
              type: "string",
              minLength: 1,
              maxLength: 400,
              description: "Your Blood film source relative to the project folder, for example \"out/paper_boat.blood\", or a built-in short name such as \"copper_relay\". Required for build, verify, params, inspect, frame, render, scout, strip, beats and proof.",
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
          const args = Array.isArray(input?.arguments) ? input.arguments.map(String) : [];
          if (!args.length) throw new Error("Pass Bloodshot arguments, for example [\"doc\", \"first-film\"] or [\"verify\"] with film set.");
          if (args.length > 60) throw new Error("Too many arguments for Bloodshot.");
          if (args.some((arg) => arg.length > 400)) throw new Error("A Bloodshot argument is too long.");
          const command = args[0];
          if (!ALLOWED.has(command)) {
            throw new Error("Unsupported Bloodshot command \"" + command + "\". Use one of: " + [...ALLOWED].join(", ") + ".");
          }
          if (args.includes("--preview") || command === "view") {
            throw new Error("The desktop viewer needs a display. Use frame, strip, beats or render instead.");
          }
          if (command === "frames") {
            throw new Error("frames needs ImageMagick, which this runtime does not include. Build contact sheets with [\"sheet\", \"--in\", \"out/preview.mp4\", \"--out\", \"out/contact.png\"] or decode with the shell's ffmpeg, then use qa on the frames.");
          }
          const root = ctx.location.directory;
          const signal = call?.signal;
          if (signal?.aborted) throw new Error("Bloodshot was stopped.");
          if (META_COMMANDS.has(command)) {
            await call?.progress?.({ status: "Preparing Bloodshot" })?.catch?.(() => {});
            const dir = await ensureBloodshot();
            const source = sourceDir();
            if (command === "where") {
              if (args.length > 1) throw new Error("where takes no extra arguments.");
              return { content: [
                "Bloodshot runtime: " + dir,
                "Bloodshot source and upstream guides: " + source,
                "Upstream skill: " + path.join(source, DOCS.skill),
                "Upstream references: " + path.join(source, "skills", "bloodshot", "references"),
                "Read them with the project read tool, or with bloodshot_run arguments [\"doc\", \"first-film\"] (and \"skill\", \"iteration\", \"rendering\", \"qa\").",
                "Write your own film file inside the project folder and pass it in the film field.",
              ].join("\n") };
            }
            if (args.length > 2) throw new Error("doc takes at most one guide name.");
            if (args.length === 1) {
              return { content: "Upstream Bloodshot guides (use [\"doc\", name]):\n" + Object.keys(DOCS).map((name) => "  " + name + "  " + DOCS[name]).join("\n") };
            }
            const name = args[1];
            if (!DOCS[name]) throw new Error("Unknown guide \"" + name + "\". Use one of: " + Object.keys(DOCS).join(", ") + ".");
            const file = path.join(source, DOCS[name]);
            if (!existsSync(file)) throw new Error("The upstream guide " + DOCS[name] + " is missing from the installed source.");
            const text = await readFile(file, "utf8");
            return { content: clip(text, 60000) };
          }
          if (FILM_COMMANDS.has(command) && !input?.film) {
            throw new Error(command + " needs film: a path to your .blood film inside the project folder, for example \"out/paper_boat.blood\".");
          }
          if (command === "where" && args.length > 1) throw new Error("where takes no extra arguments.");
          await call?.progress?.({ status: "Preparing Bloodshot" })?.catch?.(() => {});
          const dir = await ensureBloodshot();
          if (signal?.aborted) throw new Error("Bloodshot was stopped.");
          const source = sourceDir();
          let staged = null;
          if (FILM_COMMANDS.has(command)) {
            staged = await stageFilm(root, source, input?.film);
          }
          const env = await environment(dir);
          await prepareOutputs(root, command, args);
          const timeoutMs = Math.min(3600, Math.max(5, Number(input?.timeout_seconds) || 900)) * 1000;
          let cmd, runArgs;
          if (STANDALONE_COMMANDS.has(command)) {
            cmd = binaryPath();
            runArgs = command === "version" ? ["--version"] : args;
          } else {
            cmd = "bash";
            runArgs = [path.join(source, "scripts", "bloodshot")];
            if (FILM_COMMANDS.has(command)) runArgs.push(command, staged.name, ...args.slice(1));
            else runArgs.push(...args);
          }
          await call?.progress?.({ status: "Running Bloodshot " + args.slice(0, 2).join(" ") })?.catch?.(() => {});
          const result = await runProcess(cmd, runArgs, { cwd: root, env, timeoutMs, signal });
          if (result.stopped === "aborted" || signal?.aborted) throw new Error("Bloodshot was stopped.");
          if (result.stopped === "timeout") throw new Error("Bloodshot ran longer than " + (timeoutMs / 1000) + " seconds and was stopped.\n" + clip(result.stdout + "\n" + result.stderr));
          const parts = [];
          if (result.code !== 0) parts.push("Bloodshot exited with code " + result.code + ".");
          if (result.stdout.trim()) parts.push(clip(result.stdout.trim()));
          if (result.stderr.trim()) parts.push("stderr:\n" + clip(result.stderr.trim(), 4000));
          if (!parts.length) parts.push("Bloodshot finished with no output.");
          return { content: parts.join("\n\n") };
        },
      });
    });
  },
};
