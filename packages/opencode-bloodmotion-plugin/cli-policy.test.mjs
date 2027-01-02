import test from "node:test";
import assert from "node:assert/strict";
import { mkdir, mkdtemp, realpath, rm, symlink, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import plugin, { __test } from "./index.mjs";

async function fixture(t) {
  const dir = await mkdtemp(path.join(os.tmpdir(), "bloodmotion-cli-test-"));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const root = path.join(await realpath(dir), "project");
  const outside = path.join(dir, "outside");
  await mkdir(path.join(root, "film"), { recursive: true });
  await mkdir(outside);
  await writeFile(path.join(root, "film/index.html"), "<html></html>");
  await writeFile(path.join(root, "film/alternate.html"), "<html></html>");
  await writeFile(path.join(root, "vars.json"), '{"title":"Cover"}');
  return { root, outside };
}

// This calls only the parser/policy, never the Bloodmotion executable.
async function rejects(root, args, message) {
  await assert.rejects(async () => __test.validateArguments(root, args), message);
}

test("rejects unsupported commands, flags, positionals and malformed values", async (t) => {
  const { root } = await fixture(t);
  const examples = [
    [["piece", "film"], /Unsupported Bloodmotion command/],
    [["doctor", "film"], /doctor.*no.*(path|positional)/i],
    [["check", "film", "film/index.html"], /one.*(folder|page)/i],
    [["check", "--output", "out/x", "film"], /--output.*check/i],
    [["snapshot", "--composition=alternate.html", "film"], /--composition.*snapshot/i],
    [["render", "film", "--work", "out/work"], /--work.*render/i],
    [["render", "film", "--no-unknown"], /--no-unknown.*render/i],
    [["check", "film", "--"], /Unsupported.*--/i],
    [["render", "film", "--quality"], /--quality.*needs a value/i],
    [["render", "film", "-o", "--json"], /-o.*needs a value/i],
    [["render", "film", "--quality=typo"], /--quality.*draft/i],
    [["render", "film", "--batch-concurrency=2"], /--batch-concurrency.*requires --batch/i],
    [["render", "film", "--format=mov", "--codec=h265"], /--codec h265.*MP4/i],
    [["render", "film", "--buffer-size=2M"], /--buffer-size.*requires --max-bitrate/i],
    [["render", "film", "-o=out/x", "--output-dir=out/y"], /duplicate.*--output/i],
    [["check", "film", "--json=maybe"], /--json.*true or false/i],
  ];
  for (const [args, message] of examples) await rejects(root, args, message);
});

test("help cannot skip validation or reach runtime preparation with other arguments", async (t) => {
  const { root } = await fixture(t);
  const tool = {};
  await plugin.setup({
    location: { directory: root },
    skill: { transform: async (fn) => fn({ get: () => true }) },
    tool: { transform: async (fn) => fn({ add: (def) => Object.assign(tool, def) }) },
  });
  const progress = [];
  const assertNoPreparation = async (args, message) => {
    // Throw if preparation is attempted, before any installation or invocation can happen.
    await assert.rejects(() => tool.execute({ arguments: args }, {
      progress(event) {
        progress.push(event);
        throw new Error("inert test stopped before install");
      },
    }), message);
    assert.deepEqual(progress, []);
  };
  await assertNoPreparation(["render", "film", "--help", "-o", "../outside/clip.mp4"], /help.*standalone/i);
  await assertNoPreparation(["--help", "--json"], /help.*no extra arguments/i);
  assert.deepEqual((await __test.validateArguments(root, ["snapshot", "-h"])).args, ["--help"]);
  assert.deepEqual((await __test.validateArguments(root, ["-V"])).args, ["--version"]);
  // doctor only checks the presence of --json, not its value.
  assert.deepEqual((await __test.validateArguments(root, ["doctor", "--json=false"])).args, ["doctor"]);
});

test("checks canonical page and composition files, including directory index.html", async (t) => {
  const { root, outside } = await fixture(t);
  await symlink(path.join(outside, "missing.html"), path.join(root, "film/dangling.html"));
  await symlink(outside, path.join(root, "outside"));
  await symlink(path.join(root, "film"), path.join(root, "alias"));
  await symlink(path.join(root, "film/alternate.html"), path.join(root, "film/inside.html"));
  await rejects(root, ["check", path.join(root, "film")], /page.*relative/i);
  await rejects(root, ["check", "outside"], /page/i);
  await rejects(root, ["check", "film/dangling.html"], /page/i);
  await rejects(root, ["check", "film", "-c=dangling.html"], /composition/i);
  await rejects(root, ["check", "film", "--composition=../../outside/missing.html"], /composition/i);
  await rejects(root, ["check", "film", "--composition=main"], /composition.*file/i);
  const valid = await __test.validateArguments(root, ["check", "alias", "-c=inside.html", "--json"]);
  assert.ok(valid.args.includes(path.join(root, "film")));
  assert.ok(valid.args.includes(`--composition=${path.join(root, "film/alternate.html")}`));

  await mkdir(path.join(root, "another"));
  await symlink(path.join(outside, "missing.html"), path.join(root, "another/index.html"));
  await rejects(root, ["check", "another"], /index\.html/i);
});

test("protects explicit and implicit output locations, including companion files", async (t) => {
  const { root, outside } = await fixture(t);
  await mkdir(path.join(root, "frames"));
  await symlink(path.join(outside, "missing.png"), path.join(root, "frames/frame-00-at-0s.png"));
  await symlink(outside, path.join(root, "unsafe"));
  await symlink(outside, path.join(root, "film/renders"));
  await symlink(outside, path.join(root, "film/.hyperframes"));
  await symlink(path.join(outside, "missing.f32"), path.join(root, "clip.mp4.f32"));
  await rejects(root, ["render", "film", "--output-dir=unsafe/movie.mp4"], /output/i);
  await rejects(root, ["render", "film", "-o=../outside/movie.mp4"], /output/i);
  await rejects(root, ["render", "film", "--keep-sound", "-o=clip.mp4"], /sound output/i);
  await rejects(root, ["snapshot", "film", "--out", "frames"], /snapshot output/i);
  await rejects(root, ["render", "film"], /default render output/i);
  await rejects(root, ["snapshot", "film", "--review"], /default snapshot output/i);
});

test("canonicalizes variable-file forms without opening stdin", async (t) => {
  const { root, outside } = await fixture(t);
  await symlink(path.join(outside, "missing.json"), path.join(root, "outside-vars.json"));
  await symlink(path.join(root, "vars.json"), path.join(root, "alias-vars.json"));
  await rejects(root, ["render", "film", "--variables=outside-vars.json"], /variables/i);
  await rejects(root, ["render", "film", "--variables-file=outside-vars.json"], /variables/i);
  await rejects(root, ["render", "film", "--variables=-"], /stdin/i);
  await rejects(root, ["render", "film", "--variables=[]"], /variables.*JSON object/i);
  await rejects(root, ["render", "film", "--variables={}", "--variables-file=vars.json"], /either --variables or --variables-file/i);
  const valid = await __test.validateArguments(root, ["render", "film", "--variables", "alias-vars.json"]);
  assert.ok(valid.args.includes(`--variables-file=${path.join(root, "vars.json")}`));
});

test("allows simple documented batches and rejects unchecked rows, destinations and manifests", async (t) => {
  const { root, outside } = await fixture(t);
  const rows = path.join(root, "rows.json");
  const args = ["render", "film", "--batch=rows.json", "--out=out/{name}.mp4"];
  const putRows = (value) => writeFile(rows, JSON.stringify(value));
  await putRows({ rows: [{ name: "title" }], config: {} });
  await rejects(root, args, /batch.*rows/i);
  await putRows([{ name: "title", options: { format: "mp4" } }]);
  await rejects(root, args, /batch.*row 0.*scalar/i);
  await putRows([{ name: "../title" }]);
  await rejects(root, args, /placeholder.*filename/i);
  await putRows([{ name: "title" }, { name: "title" }]);
  await rejects(root, args, /batch.*same output/i);
  await putRows([{ name: "title" }]);
  await mkdir(path.join(root, "out"));
  await symlink(path.join(outside, "missing.mp4"), path.join(root, "out/title.mp4"));
  await rejects(root, args, /batch output.*row 0/i);
  await symlink(path.join(outside, "missing.json"), path.join(root, "out/manifest.json.new"));
  await putRows([{ name: "title-2" }]);
  await rejects(root, args, /batch manifest/i);
  const valid = await __test.validateArguments(root, ["render", "film", "--batch=rows.json", "-o", "new/{name}.mp4"]);
  assert.ok(valid.args.includes(`--batch=${rows}`));
  assert.ok(valid.args.includes(`--output=${path.join(root, "new/{name}.mp4")}`));
  await mkdir(path.join(root, "workspace"));
  await writeFile(path.join(root, "workspace/manifest.json"), '[{"name":"title"}]');
  await rejects(root, ["render", "film", "--batch=workspace/manifest.json", "-o", "workspace/{name}.mp4"], /batch manifest.*overwrite.*input/i);
  await rejects(root, ["render", "film", "--batch=rows.json", "--format=png-sequence", "-o", "workspace/deep/.."], /batch output.*filename/i);
});

test("keeps the documented check, review, still and preview workflow", async (t) => {
  const { root } = await fixture(t);
  for (const args of [
    ["doctor", "--json"],
    ["check", "film/", "--json"],
    ["snapshot", "film/", "--review", "--json"],
    ["snapshot", "film/", "--at", "1.5,3", "--json"],
    ["render", "film/", "-o", "out/clip.mp4", "--quality", "draft"],
    ["render", "film/", "-o", "out/clip.mp4", "--quality", "high", "--resolution", "1080p", "--fps", "30", "--start", "0", "--end", "3", "--no-cache"],
  ]) {
    const checked = await __test.validateArguments(root, args);
    assert.equal(checked.args[0], args[0]);
    if (args[0] === "snapshot") {
      assert.ok(checked.args.some((arg) => arg.startsWith(`--output=${path.join(root, "film/.hyperframes/artifacts/snapshots/")}`)));
    }
  }
});
