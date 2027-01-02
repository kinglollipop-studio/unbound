import { spawn } from "node:child_process";
import { readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { ensureBloodmotion, binaryPath, environment, removeRuntimeIfUninstalled } from "./install.mjs";

const PLUGIN_ID = "unbound.bloodmotion";
const SKILL_ID = "bloodmotion";
const SKILL_PATH = fileURLToPath(new URL("./skills/bloodmotion/SKILL.md", import.meta.url));

const ALLOWED = new Set(["render", "check", "snapshot", "doctor"]);
const META = new Set(["--version", "-V", "--help", "-h"]);
const PATH_FLAGS = new Set(["-o", "--output", "--out", "--batch", "--variables-file"]);
const VALUE_FLAGS = new Set([
  "-c", "--composition", "-o", "--output", "--out", "-q", "--quality", "-f", "--fps",
  "--format", "--start", "--end", "--resolution", "--crf", "--video-bitrate", "--max-bitrate",
  "--buffer-size", "--keyframe-interval", "--chroma-subsampling", "--prores-profile", "--codec",
  "--variables", "--variables-file", "--batch", "--batch-concurrency", "-w", "--workers",
  "--browser-timeout", "--timeout", "--at", "--range", "--frames", "--samples", "--tolerance",
  "--eval", "--gif-loop", "--log",
]);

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

function inside(root, value, label = "path") {
  if (typeof value !== "string" || !value.trim() || value.includes("\0")) {
    throw new Error("Bloodmotion " + label + " must be a non-empty path inside the project folder.");
  }
  const absolute = path.resolve(root, value);
  if (absolute !== root && !absolute.startsWith(root + path.sep)) {
    throw new Error("Bloodmotion " + label + " must stay inside the project folder: " + value);
  }
  return value;
}

function validateArguments(root, args) {
  if (!Array.isArray(args) || !args.length) throw new Error("Pass Bloodmotion arguments, for example [\"doctor\"] or [\"check\", \"film/\", \"--json\"].");
  if (args.length > 60) throw new Error("Too many arguments for Bloodmotion.");
  if (args.some((arg) => typeof arg !== "string" || !arg || arg.length > 400)) throw new Error("A Bloodmotion argument is too long or empty.");
  const command = args[0];
  if (META.has(command)) {
    if (args.length > 1) throw new Error(command + " takes no extra arguments.");
    return command;
  }
  if (!ALLOWED.has(command)) {
    throw new Error("Unsupported Bloodmotion command \"" + command + "\". Use one of: " + [...ALLOWED].join(", ") + ", --version or --help.");
  }
  if (args.includes("--help") || args.includes("-h")) return command;
  let pageSeen = false;
  for (let index = 1; index < args.length; index++) {
    const arg = args[index];
    if (PATH_FLAGS.has(arg)) {
      if (index + 1 >= args.length) throw new Error(arg + " needs a path inside the project folder.");
      inside(root, args[++index], "path");
      continue;
    }
    if (arg.startsWith("--") && arg.includes("=")) {
      const name = arg.slice(0, arg.indexOf("="));
      const value = arg.slice(arg.indexOf("=") + 1);
      if (PATH_FLAGS.has(name)) inside(root, value, "path");
      continue;
    }
    if (VALUE_FLAGS.has(arg)) {
      if (index + 1 < args.length) index++;
      continue;
    }
    if (!arg.startsWith("-")) {
      if (!pageSeen && ["render", "check", "snapshot"].includes(command)) {
        inside(root, arg, "page");
        pageSeen = true;
      }
    }
  }
  return command;
}

export const __test = { runProcess, validateArguments, inside, stopAll };

export default {
  id: PLUGIN_ID,
  async setup(ctx) {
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
        description: "Run the pinned Bloodmotion 0.6.0 HTML-to-video renderer on this server. It prepares the pinned runtime once, renders without opening a browser window, keeps the page confined to its project folder with keys removed from the environment, and isolates its cache. Write or edit a HyperFrames-style HTML page inside the project folder, then pass arguments relative to the project folder: [\"check\", \"film/\", \"--json\"], [\"snapshot\", \"film/\", \"--review\", \"--json\"], [\"render\", \"film/\", \"-o\", \"out/clip.mp4\", \"--quality\", \"draft\"], or [\"doctor\", \"--json\"]. Never opens a desktop app and never updates itself.",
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
          const args = Array.isArray(input?.arguments) ? input.arguments.map(String) : [];
          const root = ctx.location.directory;
          const command = validateArguments(root, args);
          const signal = call?.signal;
          if (signal?.aborted) throw new Error("Bloodmotion was stopped.");
          await call?.progress?.({ status: "Preparing Bloodmotion" })?.catch?.(() => {});
          const dir = await ensureBloodmotion();
          if (signal?.aborted) throw new Error("Bloodmotion was stopped.");
          const env = await environment(dir, path.resolve(root));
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
        },
      });
    });
    return async () => {
      stopAll();
      await removeRuntimeIfUninstalled();
    };
  },
};
