import test from "node:test";
import assert from "node:assert/strict";
import { lstat, mkdir, mkdtemp, rm, symlink, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import plugin, { __test } from "./index.mjs";

const runtimeBoundary = new Error("inert fixture: stop before preparing the runtime");

async function fixture(t) {
  const base = await mkdtemp(path.join(os.tmpdir(), "openfilm-policy-"));
  t.after(() => rm(base, { recursive: true, force: true }));
  const root = path.join(base, "project");
  const other = path.join(base, "other");
  await mkdir(root);
  await mkdir(other);
  await writeFile(path.join(root, "film.html"), "<!doctype html>");
  await writeFile(path.join(root, "preview.mp4"), "");
  let run;
  await plugin.setup({
    location: { directory: root },
    skill: { transform: (fn) => fn({ get: () => true }) },
    tool: { transform: (fn) => fn({ add: (tool) => { run = tool.execute; } }) },
  });
  return {
    root,
    other,
    // Synchronous progress interruption: even a policy regression cannot start an installer or CLI.
    call: (arguments_, extra) => run({ arguments: arguments_, ...extra }, {
      progress: () => { throw runtimeBoundary; },
    }),
  };
}

const disallowed = (err) => err !== runtimeBoundary && /OpenFilm|openfilm_run/.test(err.message);

for (const args of [
  ["publish"],
  ["doctor"],
  ["canvas", "read"],
  ["film", "export"],
  ["film", "history", "save", "snapshot"],
  ["media", "get", "asr"],
  ["skill", "add", "some-skill"],
  ["skill", "remove", "some-skill"],
  ["film", "look", "--no-studio=false", "0.5"],
  ["film", "render", "--noStudio", "false", "0-1"],
  ["film", "look", "--no-studio", "--noStudio=0", "0.5"],
  ["film", "look", "--json", "{}"],
  ["film", "look", "targets.json"],
  ["film", "look", "--", "0.5"],
  ["film", "render", "--workers", "--out", "preview.mp4"],
  ["film", "render", "--out=preview.mp4", "--out=other.mp4", "0-1"],
  ["film", "look", "--confirm"],
]) {
  test(`stops ${args.join(" ")} at the wrapper`, async (t) => {
    const { call } = await fixture(t);
    await assert.rejects(call(args), disallowed);
  });
}

test("validates the folder against the workspace including in-root absolute paths and outside aliases", async (t) => {
  const { root, other, call } = await fixture(t);
  await mkdir(path.join(root, "take"));
  await writeFile(path.join(root, "take", "film.html"), "<!doctype html>");
  await symlink(other, path.join(root, "alias"), "dir");
  for (const folder of [path.join(root, "take"), "../other", "alias"]) {
    await assert.rejects(call(["film", "look", "--check"], { folder }), /folder/i);
  }
  await assert.rejects(call(["film", "look", "--check"], { folder: "take" }), (err) => err === runtimeBoundary);
});

test("validates every look input and both render output spellings", async (t) => {
  const { root, other, call } = await fixture(t);
  await symlink(path.join(other, "not-created.mp4"), path.join(root, "alias.mp4"));
  for (const args of [
    ["film", "look", "preview.mp4", "../other/movie.mp4"],
    ["film", "look", path.join(root, "preview.mp4")],
    ["film", "look", "alias.mp4", "0.5"],
    ["film", "look", "https://example.invalid/movie.mp4"],
    ["film", "render", "0-1", "--out", "../other/movie.mp4"],
    ["film", "render", "0-1", "--out=alias.mp4"],
  ]) {
    await assert.rejects(call(args), /path|relative|symlink|inside/i);
  }
  await assert.rejects(lstat(path.join(other, "not-created.mp4")), { code: "ENOENT" });
});

for (const link of [".openfilm", ".openfilm/id", ".openfilm/opened", ".openfilm/.gitignore", ".openfilm/cache/look", ".openfilm/cache/render", "out/.openfilm"]) {
  test(`rejects implicit OpenFilm storage symlink: ${link}`, async (t) => {
    const { root, other, call } = await fixture(t);
    await mkdir(path.dirname(path.join(root, link)), { recursive: true });
    await symlink(path.join(other, "not-created"), path.join(root, link));
    const args = link.startsWith("out/")
      ? ["film", "render", "0-1", "--out", "out/preview.mp4"]
      : ["film", "look", "0.5"];
    await assert.rejects(call(args), /symlink|symbolic link/i);
    await assert.rejects(lstat(path.join(other, "not-created")), { code: "ENOENT" });
  });
}

test("rejects implicit input and default render output that are symlinks outside the film folder", async (t) => {
  const { root, other, call } = await fixture(t);
  const film = path.join(root, "film.html");
  const destination = path.join(other, "never-written");
  await rm(film);
  await symlink(destination, film);
  await assert.rejects(call(["film", "look", "--check"]), /path|symlink|inside/i);
  await rm(film);
  await writeFile(film, "<!doctype html>");
  await symlink(destination, path.join(root, "project.mp4"));
  await assert.rejects(call(["film", "render"]), /path|symlink|inside/i);
  await assert.rejects(lstat(destination), { code: "ENOENT" });
});

test("retains the documented headless proof and local inspection workflows", async (t) => {
  const { root, call } = await fixture(t);
  for (const args of [
    ["skills"],
    ["actions"],
    ["skill", "openfilm/film", "--reference", "pages", "motion"],
    ["film", "look", "--check"],
    ["film", "look", "0", "0.5", "1-2", "--frames"],
    ["film", "look", "preview.mp4", "--full"],
    ["film", "look", "--noStudio", "1"],
    ["film", "render", "0-1", "--workers", "1", "--fps=30", "--out", "out/preview.mp4", "--review"],
    ["film", "render", "--no-studio=true", "0-1", "--out=out/alpha.webm", "--alpha"],
    ["sound", "analyze", "preview.mp4", "--from", "0", "--to", "1"],
    ["cut", "add", "preview.mp4#t=0,1", "--end"],
  ]) {
    await assert.rejects(call(args), (err) => err === runtimeBoundary);
  }
  const { runArgs } = await __test.prepareInvocation(root, {}, ["film", "render",
    "0-1", "--noStudio", "true", "--workers", "1", "--out=out/clip.mp4"]);
  assert.deepEqual(runArgs, ["film", "render", "--no-studio", "0-1", "--workers=1", "--out=out/clip.mp4"]);
});