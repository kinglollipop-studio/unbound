import { createHash } from "node:crypto";
import { spawn } from "node:child_process";
import { readFile, writeFile, rename, mkdir } from "node:fs/promises";
import { existsSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { ensureBloodshot, binaryPath, environment, runtimeDir, sourceDir } from "./install.mjs";
import { filmLifecycle } from "./film-lifecycle.mjs";

import { projectPath, projectRoot } from "./film-policy.mjs";
import { filmCommands, validateBloodshot } from "./bloodshot-arguments.mjs";

const PLUGIN_ID = "unbound.bloodshot";
const SKILL_ID = "bloodshot";
const SKILL_PATH = fileURLToPath(new URL("./skills/bloodshot/SKILL.md", import.meta.url));

const META_COMMANDS = new Set(["doc", "where"]);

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

function isBuiltIn(film) {
  return /^[a-zA-Z][a-zA-Z0-9_-]*$/.test(film);
}

async function stageFilm(root, source, film) {
  root = await projectRoot(root);
  if (typeof film !== "string" || !film.trim() || film.length > 400 || film.includes("\0")) {
    throw new Error("Pass film: a path to your .blood film inside the project folder, for example \"out/paper_boat.blood\".");
  }
  let content = null;
  let base = null;
  let key = null;
  if (isBuiltIn(film)) {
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
    const absolute = await projectPath(root, film, { label: "Bloodshot film" });
    if (!absolute.endsWith(".blood")) throw new Error("film must point to a .blood source file.");
    if (!existsSync(absolute)) {
      throw new Error("No Blood film source at " + film + ". Write the film file inside the project folder first, then pass film: \"" + film + "\".");
    }
    content = await readFile(absolute, "utf8");
    base = path.basename(film, ".blood");
    key = "project:" + root + ":" + path.relative(root, absolute);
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

function registerRuntimeUse(ctx) {
  return filmLifecycle(ctx, runtimeDir(), "bloodshot");
}

export const __test = { registerRuntimeUse, runProcess, stageFilm, validateBloodshot };

export default {
  id: PLUGIN_ID,
  async setup(ctx) {
    const lifecycle = await registerRuntimeUse(ctx);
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
        description: "Run the pinned Bloodshot 0.1.2 source tools and Blood 0.0.23 compiler on this server. Read Bloodshot's own film-writing guide with arguments [\"doc\", \"first-film\"] and its engine catalog with [\"catalog\", query]. Write your own .blood film inside the project folder, then pass film (for example \"out/paper_boat.blood\") with arguments like [\"verify\"], [\"frame\", \"f0\", \"out/f0.png\"], [\"render\", \"out/preview.mp4\", \"--from\", \"f0\", \"--to\", \"f150\", \"--size\", \"640x360\", \"--fps\", \"30\"], or [\"params\"]. It prepares the pinned runtime and compiler once, sets up the graphics libraries, runs headless, and keeps paths relative to the project folder. A film runs with OpenCode’s rights. Only run films you made or read first.",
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
          const root = await projectRoot(ctx.location.directory);
          const { runArgs: args, help } = await validateBloodshot(root, input?.arguments);
          if (help) return { content: help };
          const command = args[0];
          if (filmCommands.has(command)) {
            if (typeof input.film !== "string" || input.film.length > 400 || !input.film.trim()) {
              throw new Error(command + " needs film: a relative path to your .blood film inside the project folder.");
            }
            if (!isBuiltIn(input.film)) await projectPath(root, input.film, { label: "Bloodshot film" });
          } else if (input.film !== undefined) {
            throw new Error("Pass film only for a film command; use help to see the commands.");
          }
          const signal = call?.signal;
          if (signal?.aborted) throw new Error("Bloodshot was stopped.");
          return lifecycle.run(async () => {
            await call?.progress?.({ status: "Preparing Bloodshot" })?.catch?.(() => {});
            const dir = await ensureBloodshot();
            if (signal?.aborted) throw new Error("Bloodshot was stopped.");
            const source = sourceDir();
            if (META_COMMANDS.has(command)) {
              if (command === "where") {
                return { content: [
                  "Bloodshot runtime: " + dir,
                  "Bloodshot source and upstream guides: " + source,
                  "Upstream skill: " + path.join(source, DOCS.skill),
                  "Upstream references: " + path.join(source, "skills", "bloodshot", "references"),
                  "Read them with the project read tool, or with bloodshot_run arguments [\"doc\", \"first-film\"] (and \"skill\", \"iteration\", \"rendering\", \"qa\").",
                  "Write your own film file inside the project folder and pass it in the film field.",
                ].join("\n") };
              }
              if (args.length === 1) {
                return { content: "Upstream Bloodshot guides (use [\"doc\", name]):\n" + Object.keys(DOCS).map((name) => "  " + name + "  " + DOCS[name]).join("\n") };
              }
              const name = args[1];
              if (!Object.hasOwn(DOCS, name)) throw new Error("Unknown guide \"" + name + "\". Use one of: " + Object.keys(DOCS).join(", ") + ".");
              const file = path.join(source, DOCS[name]);
              if (!existsSync(file)) throw new Error("The upstream guide " + DOCS[name] + " is missing from the installed source.");
              const text = await readFile(file, "utf8");
              return { content: clip(text, 60000) };
            }
            let staged = null;
            if (filmCommands.has(command)) {
              staged = await stageFilm(root, source, input?.film);
            }
            const env = await environment(dir);
            const checked = await validateBloodshot(root, input.arguments);
            for (const output of checked.outputs) {
              await mkdir(output.directory ? output.path : path.dirname(output.path), { recursive: true });
            }
            const timeoutMs = Math.min(3600, Math.max(5, Number(input?.timeout_seconds) || 900)) * 1000;
            let cmd, runArgs;
            if (command === "version") {
              cmd = binaryPath();
              runArgs = ["--version"];
            } else {
              cmd = "bash";
              runArgs = [path.join(source, "scripts", "bloodshot")];
              if (filmCommands.has(command)) runArgs.push(command, staged.name, ...checked.runArgs.slice(1));
              else runArgs.push(...checked.runArgs);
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
          });
        },
      });
    });
    return lifecycle.cleanup;
  },
};
