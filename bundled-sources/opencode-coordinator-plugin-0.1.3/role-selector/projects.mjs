// Creates a project or channel the way the Unbound app does: a folder with its instructions, an ordinary OpenCode
// conversation that the sidebar shows, and the project's GitHub repositories. Coordinators use it instead of the app.
import { execFile, spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { access, lstat, mkdir, rename, rm, writeFile } from "node:fs/promises";
import path from "node:path";
import { promisify } from "node:util";
import { GENERAL, findPlaces } from "./places.mjs";

export const run = promisify(execFile);
export const env = { ...process.env, GIT_TERMINAL_PROMPT: "0", GH_PROMPT_DISABLED: "1" };
export const exists = (file) => access(file).then(() => true, () => false);

export const describe = (slug, branch) => {
  const start = `origin/${branch}`;
  return `GitHub repository ${slug}. New work starts from ${start}. This folder is a shared copy: read it, but never edit it, commit in it or switch its branch. It can be out of date, so run git pull --ff-only there before you rely on it. Code changes here belong to a worker. The worker moves its own session into this folder, calls worktree_create, and moves into the new worktree. There it runs git fetch origin and makes a branch from ${start}. When the work is done, it pushes the branch and opens a pull request with gh. The coordinator never moves its own conversation; it gives the worker this path. If the folder is missing, it is still being copied. If the folder has no commits, run git pull there first. If ${slug} is empty too, make the first commit straight to ${branch} before worktree_create, which needs one.`;
};

/** Looks the repository up with the owner's GitHub sign-in, so a wrong name stops before anything is created. */
export async function lookup(slug) {
  if (!isRepositorySlug(slug)) throw new Error(`"${slug}" isn't an owner/name.`);
  const { stdout } = await run("gh", ["api", `repos/${slug}`], { env, timeout: 30_000 })
    .catch((error) => { throw new Error(`Couldn't open ${slug} on GitHub: ${String(error.stderr || error.message).trim().slice(-200)}`); });
  const { full_name: name, default_branch: branch } = JSON.parse(stdout);
  return { slug: name, branch: branch || "main" };
}

export const isRepositorySlug = (slug) => typeof slug === "string" && slug === slug.trim() && /^[\w.-]+\/[\w.-]+$/.test(slug) && !/(^|\/)\.{1,2}(\/|$)/.test(slug);

/** Where the shared copy of a repository lives: beside "Projects", where the app puts it too. */
export const copyFolder = (home, slug) => path.join(home, "Repositories/github.com", slug.toLowerCase());

/** Copies a repository in the background, in one step, so a half-made copy never looks finished. Resolves to whether it worked. */
export function clone(slug, folder) {
  const pending = copies.get(folder);
  if (pending) return pending;
  const copy = copyRepository(slug, folder).catch((error) => {
    console.error(`unbound projects: copying ${slug} failed`, error.message);
    return false;
  }).finally(() => copies.delete(folder));
  copies.set(folder, copy);
  return copy;
}

// A project, a chat tool, and an RPC may all request the same shared copy in different plugin instances.
const copies = (globalThis[Symbol.for("unbound.repository-copies")] ??= new Map());
const hasCheckout = (folder) => exists(path.join(folder, ".git"));

export async function copyStatus(folder) {
  const pending = copies.get(folder);
  if (await hasCheckout(folder)) return "ready";
  if (copies.has(folder)) return "copying";
  return pending && await pending ? "ready" : "failed";
}

async function destinationExists(folder) {
  try {
    await lstat(folder);
    return true;
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
    return false;
  }
}

async function copyRepository(slug, folder) {
  if (await destinationExists(folder)) return hasCheckout(folder);
  await mkdir(path.dirname(folder), { recursive: true });
  const part = `${folder}.copy-${randomUUID().slice(0, 8)}`;
  try {
    const child = spawn("git", ["clone", "--quiet", `https://github.com/${slug}.git`, part], { env, stdio: "ignore" });
    child.unref();
    const code = await new Promise((resolve, reject) => {
      child.on("error", reject);
      child.on("exit", resolve);
    });
    if (code !== 0) {
      console.error(`unbound projects: copying ${slug} failed (${code})`);
      return false;
    }
    // Another project or client may have made a checkout while Git was running. Never replace it.
    if (!await destinationExists(folder)) await rename(part, folder);
    return await hasCheckout(folder);
  } finally {
    await rm(part, { recursive: true, force: true }).catch(() => {});
  }
}

/** The folder that holds "Projects". The main conversation is often a project folder in there itself. */
export const projectsParent = (folder) => {
  const holder = folder && path.dirname(folder);
  return holder && path.basename(holder) === "Projects" && path.dirname(holder) !== "/" ? path.dirname(holder) : folder;
};

/** The folder with everything of the owner's, the same one the app uses. OpenCode's own depends on how it was started. */
export const homeFolder = async (ctx) => projectsParent((await findPlaces(ctx)).find(({ kind }) => kind === GENERAL)?.directory) || process.cwd();

export async function createProject(ctx, { name, kind = "project", instructions = "", repositories = [] }, home) {
  const title = name.trim();
  if (!title) throw new Error("Give the project a name.");
  const { data: sessions = [] } = await ctx.session.list({ parentID: null, search: title, limit: 100 });
  const same = sessions.find((session) => session.title?.trim().toLowerCase() === title.toLowerCase() && !session.time?.archived && session.metadata?.["unbound.sidebar"]);
  if (same) throw new Error(`"${same.title}" already exists (${same.id}, ${same.location.directory}). Nothing was created.`);
  const found = [];
  for (const slug of new Set(repositories)) found.push(await lookup(slug));

  const directory = path.join(home, "Projects", randomUUID().replaceAll("-", ""));
  await mkdir(directory, { recursive: true });
  await writeFile(path.join(directory, "AGENTS.md"), instructions, { flag: "wx" });
  const references = {}, copying = [];
  for (const { slug, branch } of found) {
    const folder = copyFolder(home, slug);
    const short = slug.split("/")[1];
    references[references[short] ? slug.replace("/", "-") : short] = { path: folder, description: describe(slug, branch) };
    if (!(await exists(folder))) copying.push([slug, folder]);
  }
  if (found.length) {
    await writeFile(path.join(directory, "opencode.jsonc"), JSON.stringify({ $schema: "https://opencode.ai/config.json", references }, null, 2) + "\n", { flag: "wx" });
  }
  const session = await ctx.session.create({
    title, location: { directory },
    metadata: { "unbound.sidebar": { icon: "number", color: "gray", primary: false, pinned: false, order: 0, project: kind === "project" } },
  });
  for (const [slug, folder] of copying) clone(slug, folder).catch((error) => console.error("unbound projects:", error.message));
  return { sessionID: session.id, directory, repositories: found.map(({ slug }) => slug), copying: copying.map(([slug]) => slug) };
}

export async function setupProjects(ctx) {
  await ctx.tool.transform((editor) => editor.add({
    name: "project_create",
    description: "Create a project or channel in the owner's Unbound sidebar, with its folder, instructions and GitHub repositories. Use it when the owner wants a new project or channel. Don't ask first, and never create one by clicking through the Unbound app. If it has code, attach its repository: the one the owner named, or a clear match by name. If you can't tell which, create it anyway and ask afterwards. Send its first message afterwards with tools.opencode.session.prompt.",
    options: { codemode: false },
    input: {
      type: "object",
      required: ["name"],
      properties: {
        name: { type: "string", description: "The name the owner sees." },
        kind: { enum: ["project", "channel"], description: "Where the sidebar lists it. Default: project." },
        instructions: { type: "string", description: "What every conversation in it should know, saved as its AGENTS.md. Only what the owner said or clearly wants." },
        repositories: { type: "array", items: { type: "string" }, description: "Existing GitHub repositories to attach, as owner/name." },
      },
      additionalProperties: false,
    },
    output: { type: "object" },
    execute: async (input) => {
      const output = await createProject(ctx, input, await homeFolder(ctx));
      return { output, content: `Created "${input.name.trim()}" (${output.sessionID}) in ${output.directory}.${output.repositories.length ? ` Attached ${output.repositories.join(", ")}.` : " No repository attached."}${output.copying.length ? ` Still copying ${output.copying.join(", ")}.` : ""}` };
    },
  }));
}
