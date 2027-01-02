import assert from "node:assert/strict"
import fs from "node:fs/promises"
import os from "node:os"
import path from "node:path"
import test from "node:test"
import { downloadSeconds, exportAs, inlineStaleMs, placeFile, previewExport, previewName, pruneInlineFolder, readableSize, realPath, safeName, shared, typeOf } from "./files.mjs"
import { searchAll } from "./folders.mjs"
import { access, drive, readClient, withinDailyQuota } from "./google.mjs"

const id = "123-abc.apps.googleusercontent.com", secret = "GOCSPX-abcdefghijk"

test("a title chosen by someone else can't leave the folder or hide", () => {
  assert.equal(safeName("../../.ssh/authorized_keys"), "ssh authorized_keys")
  assert.equal(safeName(".bashrc"), "bashrc")
  assert.equal(safeName("/"), "File")
  assert.equal(safeName("Q3 plan: final.pdf"), "Q3 plan  final.pdf")
  assert.ok(safeName("a".repeat(400) + ".mp4").endsWith(".mp4"))
})

test("a copied file never replaces one that is there", async () => {
  const folder = await fs.mkdtemp(path.join(os.tmpdir(), "drive-"))
  await fs.writeFile(path.join(folder, "Plan.pdf"), "mine")
  const files = ["a", "b", "c"].map((name) => path.join(folder, name))
  for (const file of files) await fs.writeFile(file, file)
  const placed = await Promise.all(files.map((file) => placeFile(file, folder, "Plan.pdf")))
  assert.deepEqual([...placed].sort(), [2, 3, 4].map((number) => path.join(folder, `Plan ${number}.pdf`)))
  for (const [index, file] of files.entries()) assert.equal(await fs.readFile(placed[index], "utf8"), file)
  assert.equal(await fs.readFile(path.join(folder, "Plan.pdf"), "utf8"), "mine")
  await fs.rm(folder, { recursive: true })
})

test("a link shows where it really leads, also for a file that doesn't exist yet", async () => {
  const folder = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), "drive-")))
  await fs.mkdir(path.join(folder, "real"))
  await fs.symlink(path.join(folder, "real"), path.join(folder, "link"))
  assert.equal(await realPath(path.join(folder, "link", "new", "a.txt")), path.join(folder, "real", "new", "a.txt"))
  await fs.rm(folder, { recursive: true })
})

test("Google documents become ordinary files", () => {
  assert.equal(exportAs("application/vnd.google-apps.document").extension, "docx")
  assert.equal(exportAs("application/vnd.google-apps.spreadsheet", "csv").mimeType, "text/csv")
  assert.equal(exportAs("video/mp4"), undefined)
  assert.throws(() => exportAs("application/vnd.google-apps.form"))
  assert.throws(() => exportAs("application/vnd.google-apps.document", "png"))
})

test("Google documents open as PDF previews and other Google items are named", () => {
  for (const kind of ["document", "spreadsheet", "presentation"]) {
    assert.deepEqual(previewExport(`application/vnd.google-apps.${kind}`),
      { kind: "export", extension: "pdf", mimeType: "application/pdf" })
  }
  assert.deepEqual(previewExport("application/vnd.google-apps.folder"), { kind: "folder" })
  assert.deepEqual(previewExport("application/vnd.google-apps.form"), { kind: "unsupported" })
  assert.deepEqual(previewExport("application/vnd.google-apps.drawing"), { kind: "unsupported" })
  assert.deepEqual(previewExport("video/mp4"), { kind: "file" })
  assert.deepEqual(previewExport(undefined), { kind: "file" })
})

test("preview file names keep a usable extension without letting a title escape", () => {
  assert.equal(previewName("Q3 plan", "application/vnd.google-apps.document", "pdf"), "Q3 plan.pdf")
  assert.equal(previewName("../../.ssh/key", "image/png"), "ssh key.png")
  assert.equal(previewName("clip.mp4", "video/mp4"), "clip.mp4")
  assert.equal(previewName("Screenshot", "image/png"), "Screenshot.png")
  assert.equal(previewName("notes", "text/plain", "txt"), "notes.txt")
})

test("stale inline previews are cleaned while fresh ones stay", async () => {
  const folder = await fs.mkdtemp(path.join(os.tmpdir(), "drive-inline-"))
  try {
    const fresh = path.join(folder, `inline-${process.pid}-AAAAAA`)
    const stale = path.join(folder, `inline-${process.pid}-BBBBBB`)
    const dead = path.join(folder, "inline-999999-CCCCCC")
    for (const entry of [fresh, stale, dead]) await fs.mkdir(entry)
    const now = Date.now()
    await fs.utimes(stale, new Date(now - inlineStaleMs - 1000), new Date(now - inlineStaleMs - 1000))
    await pruneInlineFolder(folder, now)
    assert.equal(await fs.access(fresh).then(() => true, () => false), true)
    assert.equal(await fs.access(stale).then(() => true, () => false), false)
    assert.equal(await fs.access(dead).then(() => true, () => false), false)
  } finally {
    await fs.rm(folder, { recursive: true, force: true })
  }
})

test("a stuck page token stops listing without claiming the list is complete", async () => {
  const tokens = []
  await assert.rejects(searchAll(async (_, flags) => {
    tokens.push(flags.pageToken)
    return { files: [], nextPageToken: "repeated" }
  }, "test", undefined), /same page token/)
  assert.deepEqual(tokens, [undefined, "repeated"])
})

test("types and sizes", () => {
  assert.equal(typeOf("A.MP4"), "video/mp4")
  assert.equal(typeOf("thing"), "application/octet-stream")
  assert.equal(readableSize(214_000_000), "214 MB")
  assert.equal(readableSize(8_400_000), "8.4 MB")
})

test("an estimated 60-second download limit uses fresh measured speeds only", () => {
  const now = Date.now(), sample = { rate: 50_000_000, at: now }
  assert.equal(downloadSeconds(3_000_000_000, sample, now), undefined)
  assert.equal(downloadSeconds(4_200_000_000, sample, now), 84)
  assert.equal(downloadSeconds(4_200_000_000, { ...sample, at: now - 90_000_000 }, now), undefined)
  assert.equal(downloadSeconds(4_200_000_000, undefined, now), undefined)
})

test("the key is read from Google's file or its two values", () => {
  assert.deepEqual(readClient({ file: JSON.stringify({ installed: { client_id: id, client_secret: secret } }) }), { id, secret })
  assert.deepEqual(readClient({ client_id: ` ${id}\n`, client_secret: secret }), { id, secret })
  assert.throws(() => readClient({ file: "no" }), /ends in .json/)
  assert.throws(() => readClient({ file: JSON.stringify({ web: { client_id: id } }) }), /desktop/)
  assert.throws(() => readClient({ client_id: "wrong", client_secret: secret }), /client ID/)
  assert.throws(() => readClient({ client_id: id }), /client secret/)
})

test("a failed Google transfer reports the cause without logging private details", async (t) => {
  const folder = await fs.mkdtemp(path.join(os.tmpdir(), "drive-errors-"))
  t.after(() => fs.rm(folder, { recursive: true, force: true }))
  const cli = path.join(folder, "gwscli")
  const log = t.mock.method(console, "warn", () => {})
  const transfer = () => drive("download_file_content", { fileId: "private-id", destinationPath: "/private/archive" }, { cli, token: "secret-token" })
  for (const [reply, message, reason, status, kind] of [
    ['Error: Drive MCP request failed (status 429): {"content":[{"text":"Quota exceeded for quota metric \'Daily Free Requests\' and limit \'Requests per day\' of service \'drivemcp.googleapis.com\' for consumer \'private-project\'."}],"isError":true}', /daily free requests/, "Daily Free Requests", 429, "busy"],
    ["Error: transfer (status 429): Too Many Requests", /temporarily limiting requests/, "Too Many Requests", 429, "busy"],
    ["Error: request (status 503): Service Unavailable", /Google Drive's server is unavailable/, "Service Unavailable", 503, "offline"],
    ["Error: downloading /private/archive: context deadline exceeded", /timed out/, "context deadline exceeded", undefined, "offline"],
    ["Error: downloading /private/archive: unexpected EOF", /ended before the file arrived/, "unexpected EOF", undefined, "offline"],
    ["Error: HTTP download: write /private/archive: no space left on device", /enough space on this computer/, "no space left on device", undefined, "disk"],
    ['{"content":[{"text":"File not found: private-id"}],"isError":true}', /not found/, "File not found", undefined, "missing"],
    ["Error: (status 418) /private/archive was refused", /HTTP 418/, undefined, 418, "refused"],
    ["Error: (status 403) Permission denied", /doesn't have permission/, "Permission denied", 403, "refused"],
    ["Error: (status 403) This file is too large to be exported.", /too large to export/, "Export too large", 403, "refused"],
    ["Error: (status 403) The file owner has disabled downloading.", /owner has blocked downloads/, "Download blocked", 403, "refused"],
    ["Error: opening /private/archive: permission denied", /couldn't read or write.*this computer/, "Local I\/O failed", undefined, "disk"],
    ["Error: (status 403) Access to this API is not enabled", /HTTP 403/, "Unrecognized error", 403, "refused"],
  ]) {
    await fs.writeFile(cli, `#!/usr/bin/env node\nconsole.error(${JSON.stringify(reply)}); process.exitCode = 1\n`, { mode: 0o700 })
    await assert.rejects(transfer(), (error) => error.kind === kind && message.test(error.message) &&
      Boolean(error.dailyQuota) === (reason === "Daily Free Requests") && !/private|secret|try again/i.test(error.message))
    const line = log.mock.calls.at(-1)?.arguments.join(" ") ?? ""
    assert.ok(!/private|secret/.test(line), line)
    assert.match(line, /download_file_content/)
    if (reason) assert.ok(line.includes(reason), line)
    if (status) assert.match(line, new RegExp(`\\b${status}\\b`))
  }
  await fs.writeFile(cli, '#!/usr/bin/env node\nconsole.error("Error: unable to access /quota/timeout/connection.txt"); process.exitCode = 1\n')
  await assert.rejects(
    drive("create_file", { filePath: "/quota/timeout/connection.txt" }, { cli, token: "secret-token" }),
    (error) => error.kind === "refused",
  )
})

test("a confirmed daily quota pause ends at Pacific midnight without blocking other clients", async () => {
  const before = Date.parse("2026-12-31T07:59:59Z"), after = before + 1000
  const refuse = () => { throw Object.assign(new Error("Google's daily requests ran out"), { dailyQuota: true }) }
  const send = () => "sent"
  await assert.rejects(withinDailyQuota("client-a", refuse, before), /daily requests ran out/)
  await assert.rejects(withinDailyQuota("client-a", send, before), { kind: "busy" })
  assert.equal(await withinDailyQuota("client-b", send, before), "sent")
  assert.equal(await withinDailyQuota("client-a", send, after), "sent")
})

test("a streamed download stops when the disk reserve runs low", async (t) => {
  const folder = await fs.mkdtemp(path.join(os.tmpdir(), "drive-disk-"))
  t.after(() => fs.rm(folder, { recursive: true, force: true }))
  const cli = path.join(folder, "gwscli")
  await fs.writeFile(cli, "#!/usr/bin/env node\nsetInterval(() => {}, 100)\n", { mode: 0o700 })
  t.mock.method(fs, "statfs", async () => ({ bavail: 0, bsize: 4096 }))
  const file = path.join(folder, "download")
  await assert.rejects(drive("download_file_content", { destinationPath: file }, { cli, idleMs: 500, signal: AbortSignal.timeout(2500) }),
    (error) => error.kind === "disk" && /free space/.test(error.message))
})

test("an upload stops on inactivity, not on total time", { skip: process.platform !== "linux" }, async (t) => {
  const folder = await fs.mkdtemp(path.join(os.tmpdir(), "drive-stall-"))
  t.after(() => fs.rm(folder, { recursive: true, force: true }))
  const cli = path.join(folder, "gwscli")
  const run = () => drive("create_file", { filePath: "invented.bin" }, { cli, idleMs: 500, signal: AbortSignal.timeout(3500) })
  await fs.writeFile(cli, "#!/usr/bin/env node\nsetInterval(() => {}, 100)\n", { mode: 0o700 })
  await assert.rejects(run(), (error) => error.kind === "stalled" && /stopped making progress/.test(error.message))
  await fs.writeFile(cli, `#!/usr/bin/env node
let remaining = 8
const work = setInterval(() => {
  require("node:fs").readFileSync(process.argv[1])
  if (!--remaining) { clearInterval(work); console.log('{"id":"file"}') }
}, 120)
`)
  assert.deepEqual(await run(), { id: "file" })
})

test("Google's access is renewed when it has run out or is refused, once for everyone", async (t) => {
  const client = { id, secret }, hour = Date.now() + 3_600_000
  const old = { access: "old", refresh: "keep", expires: Date.now() - 1 }
  let answer = { access_token: "new", expires_in: 3600 }, ok = true
  const asked = t.mock.method(globalThis, "fetch", async () => ({ ok, json: async () => answer }))
  t.after(() => { shared.renewed = undefined })
  assert.equal(await access({ ...old, expires: hour }, client), "old")
  assert.equal(asked.mock.callCount(), 0)
  assert.deepEqual(await Promise.all([access(old, client), access(old, client)]), ["new", "new"])
  assert.equal(await access(old, client), "new")
  assert.equal(asked.mock.callCount(), 1)
  assert.equal(asked.mock.calls[0].arguments[1].body.get("refresh_token"), "keep")
  answer = { access_token: "newer", expires_in: 3600 }
  assert.equal(await access({ ...old, expires: hour }, client, { refused: "old" }), "new")
  assert.equal(await access(old, client, { refused: "new" }), "newer")

  shared.renewed = undefined; ok = false; answer = { error: "invalid_grant" }
  await assert.rejects(access(old, client), (error) => error.kind === "signIn")
  answer = { error: "internal_failure" }
  await assert.rejects(access(old, client), (error) => error.kind === "offline")
  await assert.rejects(access({ ...old, refresh: "" }, client), (error) => error.kind === "signIn")
  asked.mock.mockImplementation(async () => { throw new Error("no network") })
  await assert.rejects(access(old, client), (error) => error.kind === "offline")
})
