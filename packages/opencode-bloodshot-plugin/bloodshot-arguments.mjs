import { readdir, stat } from "node:fs/promises";
import path from "node:path";
import { projectPath } from "./film-policy.mjs";

const filmEdits = "--set";
const frameValues = "--size --fps --scale --shutter-samples --shutter-deg --shutter-kernel --crop";
const rangeValues = "--from --to --around --pad --beat";
const schema = {
  build: {},
  verify: { flags: "--json --fail-fast", values: filmEdits },
  params: { values: filmEdits },
  inspect: { positions: ["time"], values: filmEdits + " " + frameValues },
  frame: { positions: ["time", "output"], values: filmEdits + " " + frameValues },
  render: {
    positions: ["output"], defaults: ["out/film.mp4"], flags: "--no-audio --draft",
    values: filmEdits + " " + frameValues + " " + rangeValues + " --chunk --crf --preset --backend --timeout",
  },
  scout: { flags: "--json", values: filmEdits + " --beat" },
  strip: {
    positions: ["output"], defaults: ["out/contact.png"],
    values: filmEdits + " " + frameValues + " " + rangeValues + " --frames --cols",
  },
  beats: { positions: ["output directory"], defaults: ["out/beats"], values: filmEdits + " " + frameValues },
  proof: {
    positions: ["output stem"],
    values: "--at --size --samples --degrees --fps --scale --cols --width --replay",
  },
  version: {},
  list: { positions: ["group"], optional: true, flags: "--names" },
  catalog: { query: true, flags: "--json", values: "--limit" },
  probe: { flags: "--json", values: "--section" },
  sheet: {
    flags: "--labels --json",
    values: "--frames --every --count --cols --tile-w --crop --gap --ev --transfer",
    paths: { "--in": "sheet inputs", "--ref": "input", "--out": "output" },
    required: ["--in", "--out"],
  },
  qa: {
    positionalImages: true,
    flags: "--strict-small-patch --strict-health --seam --flicker --chroma --loop --loop-audio --allow-sof-cut --allow-eof-cut --json",
    values: "--fps --max-flashes --small-patch --cues --sections --edge-db --hf-step-db",
    paths: { "--frames": "frame directory", "--audio": "input", "--seam-out": "output", "--spec-out": "output", "--seam-wave-out": "output" },
  },
  doc: { positions: ["guide"], optional: true },
  where: {},
  help: {},
};

export const filmCommands = new Set(["build", "verify", "params", "inspect", "frame", "render", "scout", "strip", "beats", "proof"]);

const helpFlags = new Set(["-h", "--help"]);
const time = /^(?:f\d+|\d+(?:\.\d+)?(?:ms|s)?)$/;

function optionsFor(command, spec) {
  const positions = (spec.positions || []).map((name) => spec.optional ? "[" + name + "]" : "<" + name + ">");
  const options = [spec.flags, spec.values, ...Object.keys(spec.paths || {})].filter(Boolean);
  const args = [command, ...positions, ...(spec.query ? ["[query]"] : []),
    ...(spec.positionalImages ? ["[frame.png …]"] : [])];
  return "Use " + args.join(" ") + (options.length ? " with " + options.join(" ") : "") +
    (filmCommands.has(command) ? " and pass your .blood source in film" : "") + ".";
}

async function checkImageLinks(root, absolute, recursive = false) {
  let info;
  try { info = await stat(absolute); }
  catch (error) {
    if (error.code === "ENOENT") return;
    throw error;
  }
  if (!info.isDirectory()) return;
  for (const entry of await readdir(absolute, { withFileTypes: true })) {
    if (entry.isSymbolicLink() && (recursive || /\.(png|jpe?g|exr)$/i.test(entry.name))) {
      await projectPath(root, path.relative(root, path.join(absolute, entry.name)), { label: "Frame path" });
    } else if (recursive && entry.isDirectory()) {
      await checkImageLinks(root, path.join(absolute, entry.name), true);
    }
  }
}

export async function validateBloodshot(root, args) {
  if (!Array.isArray(args) || !args.length || args.length > 60 ||
      args.some((arg) => typeof arg !== "string" || !arg.trim() || arg.length > 400 || /[\x00-\x1f]/.test(arg))) {
    throw new Error('Pass Bloodshot arguments, for example ["help"] or ["verify"] with film set.');
  }
  const command = args.length === 1 && helpFlags.has(args[0]) ? "help" : args[0];
  const all = "Use one of: " + Object.keys(schema).join(", ") + ".";
  if (!Object.hasOwn(schema, command)) throw new Error("Unsupported Bloodshot command. " + all);
  const spec = schema[command];
  if (command === "help") {
    if (args.length !== 1) throw new Error("Use help alone. " + all);
    return { help: all, runArgs: [], outputs: [] };
  }
  const tail = args.slice(1);
  if (tail.some((arg) => helpFlags.has(arg))) {
    if (tail.length !== 1) throw new Error('Use "--help" alone after the command. ' + optionsFor(command, spec));
    return { help: optionsFor(command, spec), runArgs: [], outputs: [] };
  }
  const bad = (reason) => new Error(reason + " Run this Bloodshot command with --help to see what works. " + optionsFor(command, spec));
  const runArgs = [], values = [], outputs = [];
  const seen = new Set();
  let optionSeen = false;
  const flags = new Set(spec.flags?.split(" "));
  const valueFlags = new Set(spec.values?.split(" "));
  const checkedPath = async (raw, kind) => {
    if (kind === "sheet inputs") {
      const files = [];
      for (const entry of raw.split(",")) {
        const file = await projectPath(root, entry, { label: "Sheet input" });
        await checkImageLinks(root, file);
        if (file.includes(",")) throw bad("Use sheet input paths without commas.");
        files.push(file);
      }
      return files.join(",");
    }
    const canonical = await projectPath(root, raw, { label: kind[0].toUpperCase() + kind.slice(1) });
    if (kind === "frame directory" || kind === "output directory") await checkImageLinks(root, canonical, kind === "output directory");
    if (kind === "output stem") {
      const stem = path.relative(root, canonical);
      if (path.extname(stem) || stem.endsWith(".")) throw bad("Pass a proof filename without an extension.");
      for (const extension of [".jpg", ".json"]) {
        await projectPath(root, stem + extension, { label: "Proof output" });
      }
    }
    if (kind.startsWith("output")) outputs.push({ path: canonical, directory: kind === "output directory" });
    return canonical;
  };
  for (let i = 0; i < tail.length; i++) {
    const arg = tail[i];
    if (!arg.startsWith("-")) {
      if (optionSeen && !spec.query && !spec.positionalImages) {
        // The reviewed positional arguments must come before flags.
        throw bad("Put positional arguments before options.");
      }
      values.push(arg);
      continue;
    }
    optionSeen = true;
    const split = arg.indexOf("=");
    const flag = split < 0 ? arg : arg.slice(0, split);
    const kind = spec.paths?.[flag];
    if (seen.has(flag) && flag !== "--set" && flag !== "--in") throw bad("Pass " + flag + " only once.");
    seen.add(flag);
    if (flags.has(flag) && split < 0) {
      runArgs.push(flag);
      continue;
    }
    if (!kind && !valueFlags.has(flag)) throw bad("Unsupported Bloodshot option " + flag + ".");
    const value = split < 0 ? tail[++i] : arg.slice(split + 1);
    if (!value || (value.startsWith("-") && !/^-\d/.test(value))) throw bad(flag + " needs a value.");
    runArgs.push(flag, kind ? await checkedPath(value, kind) : value);
  }
  const positional = [];
  if (spec.query) positional.push(...values);
  else if (spec.positionalImages) {
    for (const value of values) positional.push(await checkedPath(value, "input"));
  } else {
    const shape = spec.positions || [];
    if (values.length > shape.length || (!spec.optional && !spec.defaults && values.length !== shape.length)) {
      throw bad("Wrong number of Bloodshot arguments.");
    }
    for (const [i, kind] of shape.entries()) {
      const value = values[i] ?? spec.defaults?.[i];
      if (value === undefined) continue;
      if (kind === "time" && !time.test(value)) throw bad("Pass a time like f34, 500ms or 1.5s.");
      if (kind === "group" && !["flagship", "bgrep", "hex", "studies"].includes(value)) throw bad("Unknown film group.");
      positional.push(kind.startsWith("output") ? await checkedPath(value, kind) : value);
    }
  }
  if (spec.required?.some((flag) => !seen.has(flag))) throw bad("Pass both --in and --out.");
  return { runArgs: [command, ...positional, ...runArgs], outputs };
}