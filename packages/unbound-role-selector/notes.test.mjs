import assert from "node:assert/strict";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { test } from "node:test";

import { notesEntries } from "./notes.mjs";

/** What a project's conversation is given, apart from the list of names, when these notes are saved. */
async function given(t, project, notes) {
  const files = await mkdtemp(path.join(tmpdir(), "notes-"));
  t.after(() => rm(files, { recursive: true, force: true }));
  for (const [name, text] of Object.entries(notes)) {
    const file = path.join(files, "memory", name);
    await mkdir(path.dirname(file), { recursive: true });
    await writeFile(file, text);
  }
  const ctx = { reference: { list: async () => ({ data: [{ name: "files", source: { type: "local" }, path: files }] }) } };
  const { "unbound-notes-general": general, "unbound-notes-project": own } = await notesEntries(ctx, project);
  return { general, own };
}

test("a project gets the general notes and its own", async (t) => {
  const { general, own } = await given(t, "My Garden", { "owner.md": "Likes tea", "projects/my-garden/soil.md": "Clay", "projects/kitchen/tiles.md": "Tiles" });
  assert.match(general, /Likes tea/); assert.match(own, /Clay/); assert.doesNotMatch(general + own, /Tiles/);
});

test("projects whose names have no letters or digits never share notes", async (t) => {
  assert.equal((await given(t, "!!!", { "projects/---/secret.md": "Secret" })).own, undefined);
});

test("a capitalized Projects folder still keeps other projects' notes apart", async (t) => {
  const { general, own } = await given(t, "Garden", { "Projects/garden/soil.md": "Clay", "Projects/kitchen/tiles.md": "Tiles" });
  assert.equal(general, undefined); assert.match(own, /Clay/); assert.doesNotMatch(own, /Tiles/);
});
