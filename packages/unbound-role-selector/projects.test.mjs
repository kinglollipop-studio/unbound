import assert from "node:assert/strict";
import { access, chmod, mkdir, mkdtemp, readFile, readdir, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { test } from "node:test";

// The module reads the environment once, so the stand-ins for gh and git go first.
const root = await mkdtemp(path.join(tmpdir(), "projects-"));
const bin = path.join(root, "bin");
await mkdir(bin);
await writeFile(path.join(bin, "gh"), `#!/bin/sh\ncase "$2" in repos/me/App) echo '{"full_name":"me/App","default_branch":"trunk"}';; *) echo "Not Found" >&2; exit 1;; esac\n`);
await writeFile(path.join(bin, "git"), `#!/bin/sh\nmkdir -p "$4/.git"\n`);
for (const name of ["gh", "git"]) await chmod(path.join(bin, name), 0o755);
process.env.PATH = `${bin}:${process.env.PATH}`;
process.env.HOME = path.join(root, "user");
const { createProject, projectsParent, setupProjects } = await import("./projects.mjs");

const made = [];
const ctx = (sessions = []) => ({ session: { list: async () => ({ data: sessions }), create: async (input) => (made.push(input), { id: "ses_new", ...input }) } });
const home = path.join(root, "files");

test("creates the folder, the conversation and the repository entry, and copies the repository", async () => {
  const result = await createProject(ctx(), { name: " App ", instructions: "Be kind.", repositories: ["me/App"] }, home);
  assert.equal(await readFile(path.join(result.directory, "AGENTS.md"), "utf8"), "Be kind.");
  const { references } = JSON.parse(await readFile(path.join(result.directory, "opencode.jsonc"), "utf8"));
  const folder = path.join(home, "Repositories/github.com/me/app");
  assert.equal(references.App.path, folder);
  assert.match(references.App.description, /origin\/trunk/);
  assert.deepEqual([made[0].title, made[0].location.directory, made[0].metadata["unbound.sidebar"].project], ["App", result.directory, true]);
  assert.deepEqual(result.copying, ["me/App"]);
  for (let n = 0; n < 100 && !(await access(path.join(folder, ".git")).then(() => true, () => false)); n++) await new Promise((resolve) => setTimeout(resolve, 20));
  assert.deepEqual(await readdir(path.dirname(folder)), ["app"]);
  assert.deepEqual((await createProject(ctx(), { name: "App 2", repositories: ["me/App"] }, home)).copying, []);
});

test("creates nothing when the name is taken or a repository can't be opened", async () => {
  const before = [await readdir(path.join(home, "Projects")), made.length];
  const taken = [{ id: "ses_old", title: "app", location: { directory: "/x" }, metadata: { "unbound.sidebar": {} } }];
  await assert.rejects(createProject(ctx(taken), { name: "App" }, home), /already exists/);
  await assert.rejects(createProject(ctx(), { name: "New", repositories: ["me/Missing"] }, home), /Couldn't open me\/Missing/);
  await assert.rejects(createProject(ctx(), { name: "New", repositories: ["me/.."] }, home), /isn't an owner\/name/);
  assert.deepEqual([await readdir(path.join(home, "Projects")), made.length], before);
});

test("a plain channel has no repository file", async () => {
  const result = await createProject(ctx(), { name: "Recipes", kind: "channel" }, home);
  assert.deepEqual(await readdir(result.directory), ["AGENTS.md"]);
  assert.equal(made.at(-1).metadata["unbound.sidebar"].project, false);
});

test("the tool puts a new project beside the main conversation", async () => {
  const main = { id: "ses_main", title: "Everything", time: { created: 1 }, location: { directory: home }, metadata: { "unbound.sidebar": { primary: true } } };
  let tool;
  await setupProjects({ ...ctx([main]), tool: { transform: async (edit) => edit({ add: (added) => (tool = added) }) } });
  const { output } = await tool.execute({ name: "Garden" });
  assert.equal(path.dirname(output.directory), path.join(home, "Projects"));
});

test("a new project never lands inside the main conversation's own project folder", () => {
  assert.equal(projectsParent("/home/user/Files/Projects/ebae5b7a"), "/home/user/Files");
  for (const folder of ["/home/user/Files", "/Projects/a", "/home/user/Projects", "/home/user/Projects/a/b", undefined]) assert.equal(projectsParent(folder), folder);
});
