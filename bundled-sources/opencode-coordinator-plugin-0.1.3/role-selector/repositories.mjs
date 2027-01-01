// Attaches a GitHub repository to a project or channel from the chat. The owner can name it roughly: the tool finds it
// with their GitHub sign-in, asks on a card, and adds it the way the Unbound app's settings do.
import { readFile, realpath, writeFile } from "node:fs/promises";
import path from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { clone, copyFolder, copyStatus, describe, env, homeFolder, isRepositorySlug, lookup, run } from "./projects.mjs";

const LOOK_EVERY = 500;
const WAIT_FOR_COPY = 60_000;
const NONE = "none";

// MARK: Finding it

const FILLER = new Set(["the", "a", "my", "our", "repo", "repos", "repository", "github", "project", "called", "named"]);
const words = (text) => text.replace(/([a-z\d])([A-Z])/g, "$1 $2").toLowerCase().match(/[\p{L}\d]+/gu) ?? [];
const pairs = (text) => Array.from({ length: Math.max(text.length - 1, 0) }, (_, at) => text.slice(at, at + 2));

/** 0 to 1. Letter pairs forgive a misheard or misspelled name; whole words find a part of a long one. */
function likeness(wanted, name) {
  const [a, b] = [wanted.join(""), name.join("")];
  if (a === b) return 1;
  const left = pairs(b);
  let shared = 0;
  for (const pair of pairs(a)) {
    const at = left.indexOf(pair);
    if (at >= 0) (shared++, left.splice(at, 1));
  }
  const letters = (2 * shared) / Math.max(a.length + b.length - 2, 1);
  const known = wanted.filter((word) => name.includes(word)).length / wanted.length;
  return Math.min(Math.max(letters, known * 0.9), 0.99);
}

/** The repositories the owner may mean, best first, and the closest names when none is near enough to offer. */
export function match(text, slugs) {
  const wanted = words(text).filter((word) => !FILLER.has(word));
  const asked = wanted.length ? wanted : words(text);
  if (!asked.length) return { found: [], closest: [] };
  const rows = slugs.map((slug) => {
    const [owner, name] = slug.split("/");
    return { slug, score: Math.max(likeness(asked, words(name)), likeness(asked, [...words(owner), ...words(name)])) };
  }).sort((a, b) => b.score - a.score);
  const best = rows[0]?.score ?? 0;
  const near = best === 1 ? 1 : Math.max(0.55, best - 0.15);
  return { found: rows.filter(({ score }) => score >= near).slice(0, 4).map(({ slug }) => slug), closest: rows.slice(0, 5).map(({ slug }) => slug) };
}

/** owner/name from a GitHub address, or from text that is nothing else. */
export function slugIn(text) {
  const link = /github\.com[/:]([\w.-]+)\/([\w.-]+)/i.exec(text) ?? /^\s*([\w.-]+)\/([\w.-]+)\s*$/.exec(text);
  return link && `${link[1]}/${link[2].replace(/\.git$/, "").replace(/\.$/, "")}`;
}

async function ownersRepositories() {
  const { stdout } = await run("gh", ["api", "--paginate", "user/repos?per_page=100&sort=pushed", "--jq", ".[].full_name"], { env, timeout: 60_000, maxBuffer: 1 << 24 })
    .catch((error) => { throw new Error(`Couldn't read the owner's repositories on GitHub: ${String(error.stderr || error.message).trim().slice(-200)}`); });
  return stdout.split("\n").filter(Boolean);
}

async function find(text) {
  const slug = slugIn(text);
  // The owner half is often a guess, so a miss still looks through the owner's own.
  const exact = slug && await lookup(slug).catch(() => undefined);
  if (exact) return { found: [exact.slug], closest: [] };
  return match(slug ? slug.split("/")[1] : text, await ownersRepositories());
}

// MARK: The project's file

/** Blank comments without moving any offsets into the source. */
function withoutComments(source) {
  const blank = (part) => part.replace(/[^\r\n]/g, " ");
  return source.replace(/"(?:\\.|[^"\\])*"|\/\/[^\r\n]*|\/\*[\s\S]*?\*\//g, (part) => (part[0] === '"' ? part : blank(part)));
}

function plain(source) {
  return withoutComments(source).replace(/"(?:\\.|[^"\\])*"|,(?=\s*[}\]])/g, (part) => (part === "," ? " " : part));
}

/** Where the object under a key of the outermost object begins. */
function opening(text, key) {
  let depth = 0;
  for (const token of text.matchAll(/"((?:\\.|[^"\\])*)"(\s*:\s*\{)?|[{}[\]]/g)) {
    const [whole, name, object] = token;
    if (object && depth === 1 && JSON.parse(`"${name}"`) === key) return token.index + whole.length;
    if (object || whole === "{" || whole === "[") depth++;
    else if (whole === "}" || whole === "]") depth--;
  }
}

const isObject = (value) => !!value && typeof value === "object" && !Array.isArray(value);

/** Adds one reference and leaves everything else in the file, comments included, as it was. */
export function withReference(source, alias, reference) {
  if (!source.trim()) return `${JSON.stringify({ $schema: "https://opencode.ai/config.json", references: { [alias]: reference } }, null, 2)}\n`;
  const text = plain(source);
  const config = JSON.parse(text);
  if (!isObject(config) || (config.references !== undefined && !isObject(config.references))) throw new Error("its references aren't a list of names");
  const entry = (indent) => `${JSON.stringify(alias)}: ${JSON.stringify(reference, null, 2).replaceAll("\n", `\n${indent}`)}`;
  const at = config.references ? opening(text, "references") : text.indexOf("{") + 1;
  const more = Object.keys(config.references ?? config).length ? "," : "\n";
  const added = config.references ? `\n    ${entry("    ")}${more}` : `\n  "references": {\n    ${entry("    ")}\n  }${more}`;
  const result = source.slice(0, at) + added + source.slice(at);
  const check = JSON.parse(plain(result));
  if (check.references?.[alias]?.path !== reference.path) throw new Error("it couldn't be changed safely");
  return result;
}

/** Removes a property and one separator without rewriting comments or neighboring properties. */
function withoutReference(source, alias) {
  const text = withoutComments(source);
  const start = opening(text, "references");
  let member = start, depth = 0, previousComma;
  for (const { 0: token, index } of text.slice(start).matchAll(/"(?:\\.|[^"\\])*"|[{}[\],]/g)) {
    const at = start + index;
    if (!depth && (token === "," || token === "}")) {
      const segment = text.slice(member, at);
      const key = /^\s*("(?:\\.|[^"\\])*")\s*:/.exec(segment);
      if (key && JSON.parse(key[1]) === alias) {
        const begin = member + segment.length - segment.trimStart().length;
        const end = member + segment.trimEnd().length;
        const comma = token === "," ? at : previousComma;
        let result = source.slice(0, begin) + source.slice(end);
        if (comma !== undefined) {
          const position = comma < begin ? comma : comma - (end - begin);
          result = result.slice(0, position) + result.slice(position + 1);
        }
        const expected = JSON.parse(plain(source));
        delete expected.references[alias];
        if (JSON.stringify(JSON.parse(plain(result))) !== JSON.stringify(expected)) break;
        return result;
      }
      if (token === "}") break;
      previousComma = at;
      member = at + 1;
    } else if (token === "{" || token === "[") depth++;
    else if (token === "}" || token === "]") depth--;
  }
  throw new Error("The reference couldn't be removed safely.");
}

async function readProject(directory) {
  const documents = [];
  let malformed;
  // The project can have both documents. JSONC takes precedence over JSON for the same alias.
  for (const name of ["opencode.json", "opencode.jsonc"]) {
    const file = path.join(directory, name);
    const source = await readFile(file, "utf8").catch((error) => { if (error.code !== "ENOENT") throw error; });
    if (source === undefined) continue;
    try {
      const references = (source.trim() ? JSON.parse(plain(source)) : {})?.references ?? {};
      documents.push({ file, source, references });
    } catch (error) {
      if (!(error instanceof SyntaxError)) throw error;
      malformed = error;
    }
  }
  // As in OpenCode, a malformed sibling must not hide a usable document.
  if (!documents.length && malformed) throw malformed;
  const { file, source } = documents.at(-1) ?? { file: path.join(directory, "opencode.jsonc"), source: "" };
  return { file, source, documents, references: Object.assign(Object.create(null), ...documents.map((one) => one.references)) };
}

function repositoryReference(alias, reference) {
  if (typeof reference?.path !== "string" || !path.isAbsolute(reference.path)) return;
  // The app and chat tool both mark references this way, including copies kept outside the shared directory.
  const description = typeof reference.description === "string" ? reference.description : "";
  const repository = /^GitHub repository ([\w.-]+\/[\w.-]+)\. /i.exec(description)?.[1];
  if (isRepositorySlug(repository)) return { alias, repository, path: reference.path };
}

const repositoryReferences = (references) => Object.entries(references)
  .flatMap(([alias, reference]) => repositoryReference(alias, reference) ?? []);

function attached(home, references, slug) {
  // Keep the old duplicate check for a reference already pointing at the shared copy,
  // but don't present or remove an unmarked reference as if it belongs to Unbound.
  const folder = copyFolder(home, slug);
  for (const [alias, reference] of Object.entries(references)) {
    const row = repositoryReference(alias, reference);
    if (row?.repository.toLowerCase() === slug.toLowerCase()) return row;
    if (reference?.path === folder) return row ?? { alias, repository: slug, path: folder };
  }
}

function aliasFor(slug, references) {
  const taken = new Set(Object.keys(references).map((name) => name.toLowerCase()));
  const [owner, name] = slug.split("/");
  const long = `${owner}-${name}`;
  for (const alias of [name, long]) if (!taken.has(alias.toLowerCase())) return alias;
  for (let n = 2; ; n++) if (!taken.has(`${long}-${n}`.toLowerCase())) return `${long}-${n}`;
}

// OpenCode runs one copy of this plugin per folder, so the queues are shared. Two additions at once would lose one.
const queues = (globalThis[Symbol.for("unbound.repositories")] ??= new Map());

async function editProject(directory, edit) {
  const key = await realpath(directory).catch(() => path.resolve(directory));
  const next = (queues.get(key) ?? Promise.resolve()).catch(() => {}).then(async () => edit(await readProject(key)));
  queues.set(key, next);
  return next.finally(() => queues.get(key) === next && queues.delete(key));
}

/** Both the owner's chat answer and the direct RPC commit the same reference and shared copy. */
async function attach(home, directory, repository, signal) {
  if (!isRepositorySlug(repository)) throw new Error(`"${repository}" isn't an owner/name.`);
  const existing = await editProject(directory, ({ references }) => attached(home, references, repository));
  if (existing) return { row: existing, alreadyAttached: true };
  const { slug, branch } = await lookup(repository);
  return editProject(directory, async ({ file, source, references }) => {
    const already = attached(home, references, repository) ?? attached(home, references, slug);
    if (already) return { row: already, alreadyAttached: true };
    signal?.throwIfAborted();
    const alias = aliasFor(slug, references), folder = copyFolder(home, slug);
    await writeFile(file, withReference(source, alias, { path: folder, description: describe(slug, branch) }));
    return { row: { alias, repository: slug, path: folder }, branch, alreadyAttached: false, copy: clone(slug, folder) };
  });
}

async function requireCoordinator(ctx, sessionID) {
  const session = await ctx.session.get({ sessionID });
  if (session.parentID) throw new Error("Only the coordinator can attach or detach a repository. Tell it which one you need and why.");
  return session;
}

async function listAttached(ctx, { sessionID }) {
  const { location: { directory } } = await ctx.session.get({ sessionID });
  const rows = await editProject(directory, ({ references }) => repositoryReferences(references));
  return { repositories: await Promise.all(rows.map(async (row) => ({ ...row, copyStatus: await copyStatus(row.path) }))) };
}

async function detach(ctx, { sessionID, alias }, call) {
  const { location: { directory } } = await requireCoordinator(ctx, sessionID);
  return editProject(directory, async ({ documents, references }) => {
    if (!repositoryReference(alias, references[alias])) return { alias, removed: false };
    const matches = documents.filter(({ references }) => Object.hasOwn(references, alias) && repositoryReference(alias, references[alias]));
    if (matches.length > 1) {
      return call.error("ambiguous_alias", "More than one project configuration defines this GitHub alias. Nothing was removed.", { alias });
    }
    const { file, source } = matches[0];
    call.signal?.throwIfAborted();
    await writeFile(file, withoutReference(source, alias));
    return { alias, removed: true };
  });
}

const object = (properties) => ({ type: "object", properties, required: Object.keys(properties), additionalProperties: false });
const text = { type: "string", minLength: 1 };
const boolean = { type: "boolean" };
const sessionID = text, alias = text;
const repository = { ...text, description: "An exact GitHub owner/name." };
const row = { alias, repository, path: text, copyStatus: { enum: ["ready", "copying", "failed"] } };
const repositoriesRpc = {
  id: "unbound.repositories",
  events: {},
  methods: {
    listAttached: {
      input: object({ sessionID }),
      output: object({ repositories: { type: "array", items: object(row) } }),
    },
    attach: {
      input: object({ sessionID, repository }),
      output: object({ ...row, alreadyAttached: boolean }),
    },
    detach: {
      input: object({ sessionID, alias }),
      output: object({ alias, removed: boolean }),
      errors: { ambiguous_alias: object({ alias }) },
    },
  },
};

// MARK: Asking

export function question(found, place) {
  const one = found.length === 1;
  const title = one ? `Add ${found[0]} to this ${place}?` : `Which repository should I add to this ${place}?`;
  return {
    title,
    // "question" makes OpenCode alert the owner's phone.
    metadata: { kind: "question", plugin: "unbound.repositories" },
    fields: [{
      key: "q0", type: "string", required: true, custom: false, title,
      options: [
        ...found.map((slug) => (one ? { value: slug, label: "Add", description: "New work here can use it." } : { value: slug, label: slug })),
        { value: NONE, label: one ? "Don't add" : "None of these", description: "Nothing changes." },
      ],
    }],
  };
}

/** The owner's choice, or why there is none. */
async function ask(ctx, sessionID, form, signal) {
  const { id: formID } = await ctx.session.form.create({ sessionID, ...form });
  for (;;) {
    if (signal.aborted) {
      await ctx.session.form.cancel({ sessionID, formID }).catch(() => {});
      throw new Error("This was stopped before the owner answered. Nothing was added.");
    }
    const { state } = await ctx.session.form.get({ sessionID, formID });
    if (state.status === "answered") return { answer: state.answer.q0 };
    if (state.status !== "pending") return { message: state.message };
    await sleep(LOOK_EVERY, undefined, { signal }).catch(() => {});
  }
}

const declined = "Nothing was added. Carry on without it, and don't ask again unless the owner brings it up.";

export async function addRepository(ctx, { repository }, { sessionID, signal }) {
  const session = await requireCoordinator(ctx, sessionID);
  const { directory } = session.location;
  const place = session.metadata?.["unbound.sidebar"]?.project ? "project" : "channel";

  const { found, closest } = await find(repository);
  if (!found.length) {
    return `No repository matches "${repository}".${closest.length ? ` The closest names are ${closest.join(", ")}. Ask the owner whether it is one of these.` : " The owner's GitHub account shows none."}`;
  }
  const home = await homeFolder(ctx);
  const already = await editProject(directory, ({ references }) => attached(home, references, found[0]));
  if (found.length === 1 && already) return `${found[0]} is already attached to this ${place}, at ${already.path}.`;

  const { answer, message } = await ask(ctx, sessionID, question(found, place), signal);
  if (message) return `The owner didn't choose, and wrote: ${message}\nNothing was added.`;
  if (!found.includes(answer)) return declined;

  const { row: { repository: slug, path: folder }, branch, alreadyAttached, copy } = await attach(home, directory, answer, signal);
  if (alreadyAttached) return `${slug} is already attached to this ${place}, at ${folder}.`;
  const added = `Attached ${slug} to this ${place}, at ${folder}. This doesn't approve new work in it. ${describe(slug, branch)}`;
  const waited = new AbortController();
  const copied = await Promise.race([copy, sleep(WAIT_FOR_COPY, "later", { signal: AbortSignal.any([waited.signal, signal]) }).catch(() => "later")]);
  waited.abort();
  if (copied === "later") return `${added} It is still being copied.`;
  return copied ? added : `${added} Copying it to the server failed, so the folder is missing. Try git clone there, and tell the owner if that fails too.`;
}

export async function setupRepositories(ctx) {
  await ctx.tool.transform((editor) => editor.add({
    name: "repository_add",
    description: "Attach one of the owner's existing GitHub repositories to this project or channel. Use it when the owner names a repository, however roughly, that isn't attached here and the work needs, instead of asking for its exact name or address. It finds the match and asks the owner itself, so don't ask first. If the owner declines, carry on without it and don't ask again unless they bring it up.",
    options: { codemode: false },
    input: {
      type: "object",
      required: ["repository"],
      properties: { repository: { type: "string", minLength: 1, maxLength: 300, description: "The owner's own words for it, a GitHub link, or owner/name." } },
      additionalProperties: false,
    },
    execute: async (input, call) => ({ content: await addRepository(ctx, input, call) }),
  }));
  await ctx.rpc.register(repositoriesRpc, {
    listAttached: (input) => listAttached(ctx, input),
    attach: async ({ sessionID, repository }, { signal }) => {
      const { location: { directory } } = await requireCoordinator(ctx, sessionID);
      const { row, alreadyAttached } = await attach(await homeFolder(ctx), directory, repository, signal);
      return { ...row, copyStatus: await copyStatus(row.path), alreadyAttached };
    },
    detach: (input, call) => detach(ctx, input, call),
  });
}
