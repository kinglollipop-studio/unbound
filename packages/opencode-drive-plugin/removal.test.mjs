import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { createHash } from "node:crypto"
import fs from "node:fs/promises"
import os from "node:os"
import path from "node:path"
import test, { after, before as start } from "node:test"

let root, removal, files
start(async () => {
  root = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), "removal-")))
  process.env.XDG_DATA_HOME = path.join(root, "data")
  removal = await import("./removal.mjs")
  files = await import("./files.mjs")
})
after(() => fs.rm(root, { recursive: true, force: true }))

const make = async (name, content = "content") => { const file = path.join(root, name); await fs.mkdir(path.dirname(file), { recursive: true }); await fs.writeFile(file, content); return file }
const there = (file) => fs.access(file).then(() => true, () => false)
// Linux stamps files from a clock that moves every few milliseconds, so tests set the time rather than race it.
const past = new Date("2026-01-01T00:00:00Z")
const age = (file) => fs.utimes(file, past, past)
const sha = (content) => createHash("sha256").update(content).digest("hex")

test("download cleanup does not delete a replacement directory", async () => {
  const target = path.join(root, "open-target")
  await fs.mkdir(target)
  const stage = await files.stageOpen(target)
  await fs.rename(stage.folder, path.join(target, "moved-staging"))
  await fs.mkdir(stage.folder)
  const original = path.join(stage.folder, "file")
  await fs.writeFile(original, "not the download")
  await stage.close()
  assert.equal(await fs.readFile(original, "utf8"), "not the download")
})

test("only an identical copy in Drive lets the file go", async () => {
  const source = await make("a.txt")
  const before = await removal.fingerprint(source)
  assert.match(await removal.removeSaved({ asked: source, source, before, download: (to) => fs.writeFile(to, "CONTENT") }), /isn't the same/)
  assert.match(await removal.removeSaved({ asked: source, source, before, download: (to) => fs.writeFile(to, "cont") }), /download was incomplete/)
  await assert.rejects(removal.removeSaved({ asked: source, source, before, download: async () => { throw new Error("offline") } }), /offline/)
  await assert.rejects(removal.removeSaved({ asked: source, source, before, download: async () => {} }))
  assert.ok(await there(source))
  assert.equal(await removal.removeSaved({ asked: source, source, before, download: (to) => fs.writeFile(to, "content") }), undefined)
  assert.ok(!await there(source))
  assert.deepEqual(await fs.readdir(path.join(root, "data/unbound/drive-check")), [])
})

test("a file that was touched since stays, even with the same contents", async () => {
  const source = await make("b.txt")
  await age(source)
  const before = await removal.fingerprint(source)
  const download = async (to) => { await fs.writeFile(to, "content"); await fs.writeFile(source, "content") }
  assert.match(await removal.removeSaved({ asked: source, source, before, download }), /changed/)
  assert.match(await removal.removeSaved({ asked: source, source, before, download }), /changed/)
  assert.ok(await there(source))
})

test("a file that replaces it in the last moment is put back, never over another", async () => {
  const source = await make("c.txt")
  await age(source)
  const before = await removal.fingerprint(source)
  const original = await fs.open(source, "r")
  try {
    // Same contents, size and time: only the file itself is another one.
    await fs.rm(source); await age(await make("c.txt"))
    await fs.chmod(source, 0o600)
    assert.match(await removal.take(source, before, original, sha("content")), /changed while it was being saved$/)
  } finally { await original.close() }
  assert.equal((await fs.stat(source)).mode & 0o777, 0o600)
  assert.equal(await fs.readFile(source, "utf8"), "content")
  assert.deepEqual((await fs.readdir(root)).filter((name) => name.startsWith(".drive-")), [])
})

test("a rewrite in the last moment that keeps size and time is put back, not deleted", async () => {
  const source = await make("e.txt")
  await age(source)
  const before = await removal.fingerprint(source)
  const original = await fs.open(source, "r")
  // Between the last look and the move: written in place, then given its old time back, as `cp -p` does.
  const racing = { stat: async (options) => {
    const info = await original.stat(options)
    await fs.writeFile(source, "newer!!"); await age(source)
    return info
  } }
  try {
    assert.match(await removal.take(source, before, racing, sha("content")), /changed while it was being saved$/)
  } finally { await original.close() }
  assert.equal(await fs.readFile(source, "utf8"), "newer!!")
  assert.deepEqual((await fs.readdir(root)).filter((name) => name.startsWith(".drive-")), [])
})

test("the comparison keeps the inode open even when the original name is replaced during download", async () => {
  const source = await make("renamed-while-checking.txt")
  const before = await removal.fingerprint(source)
  const ino = (await fs.stat(source)).ino
  const download = async (to) => {
    await fs.writeFile(to, "content")
    await fs.rm(source)
    await fs.writeFile(source, "newer!!")
    assert.notEqual((await fs.stat(source)).ino, ino)
  }
  assert.match(await removal.removeSaved({ asked: source, source, before, download }), /changed/)
  assert.equal(await fs.readFile(source, "utf8"), "newer!!")
})

test("a file that Git takes in while it is saved stays", async () => {
  const source = await make("late/d.txt"), folder = path.dirname(source)
  const git = (...args) => execFileSync("git", ["-C", folder, ...args])
  git("init", "-q")
  assert.equal(await removal.mustStay(source, source), undefined)
  const before = await removal.fingerprint(source)
  const download = async (to) => { await fs.writeFile(to, "content"); git("add", "d.txt") }
  assert.match(await removal.removeSaved({ asked: source, source, before, download }), /Git/)
  assert.ok(await there(source))
})

test("what Git keeps, or might keep, stays", async () => {
  const repo = path.join(root, "repo")
  const git = (...args) => execFileSync("git", ["-C", repo, ...args])
  const kept = await make("repo/src/[a]*.txt"), loose = await make("repo/src/a.txt")
  assert.equal(await removal.mustStay(kept, kept), undefined)
  git("init", "-q"); git("--literal-pathspecs", "add", "src/[a]*.txt")
  assert.match(await removal.mustStay(kept, kept), /Git/)
  assert.equal(await removal.mustStay(loose, loose), undefined)
  assert.match(await removal.mustStay(path.join(repo, ".git/HEAD"), path.join(repo, ".git/HEAD")), /Git/)
  await fs.writeFile(path.join(repo, ".git/index"), "broken")
  assert.match(await removal.mustStay(loose, loose), /Git/)
  await fs.symlink(kept, path.join(root, "link"))
  assert.match(await removal.mustStay(path.join(root, "link"), kept), /link/)
  await fs.symlink(path.join(repo, "src"), path.join(root, "folder"))
  assert.match(await removal.mustStay(path.join(root, "folder/a.txt"), loose), /link/)
})
