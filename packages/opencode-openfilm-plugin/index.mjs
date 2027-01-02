import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { ensureOpenFilm, cliPath, environment } from "./install.mjs";

const PLUGIN_ID = "unbound.openfilm";
const SKILL_ID = "openfilm";
const SKILL_PATH = fileURLToPath(new URL("./skills/openfilm/SKILL.md", import.meta.url));
const ALLOWED = new Set(["film", "cut", "media", "canvas", "sound", "skill", "skills", "doctor", "actions", "publish"]);
const NEEDS_PROJECT = new Set(["film", "cut", "media", "canvas", "sound"]);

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

export const __test = { runNode, ensureProject, prepareArguments };

export default {
  id: PLUGIN_ID,
  async setup(ctx) {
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
        description: "Run the pinned OpenFilm 1.0.0 film tool on this server. It prepares the pinned runtime once, keeps the project headless (no Studio window or service) and isolates caches. Use it to read OpenFilm's skills, check film.html, draw still frames or a contact sheet, and render a short video. All paths are relative to the project folder.",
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
          const args = Array.isArray(input?.arguments) ? input.arguments.map(String) : [];
          if (!args.length) throw new Error("Pass OpenFilm arguments, such as [\"skills\"] or [\"film\", \"look\", \"1.5\"].");
          if (args.length > 60) throw new Error("Too many arguments for OpenFilm.");
          if (args.some((arg) => arg.length > 400)) throw new Error("An OpenFilm argument is too long.");
          if (["open", "update", "mcp", "get", "cloud"].includes(args[0])) {
            throw new Error("openfilm_run does not run \"" + args[0] + "\" on a server. Use film, cut, media, canvas, sound, skill, skills, doctor or actions.");
          }
          if (!ALLOWED.has(args[0])) {
            throw new Error("Unsupported OpenFilm command \"" + args[0] + "\". Use one of: " + [...ALLOWED].join(", ") + ".");
          }
          if (input?.folder !== undefined && (typeof input.folder !== "string" || !input.folder.trim() || input.folder.length > 400)) {
            throw new Error("folder must be a relative folder path inside the project.");
          }
          const root = ctx.location.directory;
          const cwd = input?.folder ? path.resolve(root, input.folder) : root;
          if (input?.folder && !cwd.startsWith(root + path.sep)) {
            throw new Error("folder must stay inside the project folder.");
          }
          const signal = call?.signal;
          if (signal?.aborted) throw new Error("OpenFilm was stopped.");
          await call?.progress?.({ status: "Preparing OpenFilm" })?.catch?.(() => {});
          const dir = await ensureOpenFilm();
          if (signal?.aborted) throw new Error("OpenFilm was stopped.");
          const env = await environment(dir);
          if (NEEDS_PROJECT.has(args[0]) && !args.includes("--help") && !args.includes("-h")) {
            await ensureProject(cwd);
          }
          const timeoutMs = Math.min(1800, Math.max(5, Number(input?.timeout_seconds) || 600)) * 1000;
          await call?.progress?.({ status: "Running OpenFilm " + args.slice(0, 2).join(" ") })?.catch?.(() => {});
          const runArgs = prepareArguments(args);
          const result = await runNode(cliPath(), runArgs, cwd, env, timeoutMs, signal);
          if (result.stopped === "aborted" || signal?.aborted) throw new Error("OpenFilm was stopped.");
          if (result.stopped === "timeout") throw new Error("OpenFilm ran longer than " + (timeoutMs / 1000) + " seconds and was stopped.\n" + clip(result.stdout + "\n" + result.stderr));
          const parts = [];
          if (result.code !== 0) parts.push("OpenFilm exited with code " + result.code + ".");
          if (result.stdout.trim()) parts.push(clip(result.stdout.trim()));
          if (result.stderr.trim()) parts.push("stderr:\n" + clip(result.stderr.trim(), 4000));
          if (!parts.length) parts.push("OpenFilm finished with no output.");
          return { content: parts.join("\n\n") };
        },
      });
    });
  },
};
