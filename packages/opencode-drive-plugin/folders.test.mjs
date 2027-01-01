import assert from "node:assert/strict"
import test, { beforeEach } from "node:test"
import { folderType, shared } from "./files.mjs"
import { children, folders, LostFolder, searchAll } from "./folders.mjs"
import { DriveError } from "./google.mjs"

function memory() {
  const data = new Map()
  return {
    get: async (key) => data.get(key),
    set: async (key, value) => { data.set(key, value) },
    remove: async (key) => { data.delete(key) },
    scan: async ({ prefix = "", limit = 1000 }) => ({
      entries: [...data.entries()].filter(([key]) => key.startsWith(prefix)).slice(0, limit).map(([key, value]) => ({ key, value })),
    }),
  }
}

function fakeDrive(delay = 0) {
  const items = new Map()
  const calls = []
  let next = 1
  const wait = () => delay ? new Promise((resolve) => setTimeout(resolve, delay)) : Promise.resolve()
  const google = async (command, flags) => {
    calls.push([command, flags])
    await wait()
    if (command === "create_file") {
      const id = `f${next++}`
      const file = { id, title: flags.title, parentId: flags.parentId, mimeType: flags.contentMimeType, viewUrl: `https://drive/${id}` }
      items.set(id, file)
      return file
    }
    if (command === "get_file_metadata") {
      const file = items.get(flags.fileId)
      if (!file) throw new DriveError("Not found.", "missing")
      return { ...file }
    }
    if (command === "update_file") {
      const file = items.get(flags.fileId)
      if (!file) throw new DriveError("Not found.", "missing")
      file.parentId = flags.parentId
      return { ...file }
    }
    if (command === "search_files") {
      const title = flags.query.match(/title = '((?:\\.|[^'])*)'/)?.[1].replace(/\\([\\'])/g, "$1")
      const parentId = flags.query.match(/parentId = '((?:\\.|[^'])*)'/)?.[1].replace(/\\([\\'])/g, "$1")
      const mimeType = flags.query.match(/mimeType = '((?:\\.|[^'])*)'/)?.[1].replace(/\\([\\'])/g, "$1")
      const found = [...items.values()].filter((file) =>
        (title === undefined || file.title === title) &&
        (parentId === undefined || file.parentId === parentId) &&
        (mimeType === undefined || file.mimeType === mimeType))
      // Like Google: a short page, whatever was asked for, and one entry again on the next.
      const start = Number(flags.pageToken ?? 0)
      return {
        files: found.slice(Math.max(0, start - 1), start + 2),
        ...(start + 2 < found.length || (!start && found.length) ? { nextPageToken: String(start + 2) } : {}),
      }
    }
    throw new Error(`unexpected ${command}`)
  }
  return { items, calls, google }
}

const make = (storage = memory(), drive = fakeDrive(), avoid = ["Server backup"]) =>
  ({ storage, ...drive, drive: folders({ storage, google: drive.google, avoid }) })

beforeEach(() => {
  shared.copies.clear()
  shared.turn = Promise.resolve()
  shared.triedAt = 0
  shared.sending = undefined
  shared.fetching = undefined
})

test("a renamed folder keeps its ID and updates its name", async () => {
  const { storage, items, drive } = make()
  const first = await drive.of("p1", "Plan")
  items.get(first.id).title = "Final plan"
  const found = await drive.current("p1")
  assert.equal(found.id, first.id)
  assert.equal(found.name, "Final plan")
  assert.equal((await storage.get("folder/p1")).name, "Final plan")
})

test("a moved folder keeps its ID and is not replaced", async () => {
  const { items, drive } = make()
  const first = await drive.of("p1", "Plan")
  items.get(first.id).parentId = "elsewhere"
  const found = await drive.of("p1", "Plan")
  assert.equal(found.id, first.id)
  assert.equal(items.size, 2)
})

test("a trashed folder asks instead of being replaced", async () => {
  const { storage, items, drive } = make()
  const first = await drive.of("p1", "Plan")
  items.get(first.id).trashed = true
  const alt = { id: "alt", title: "Plan", parentId: "elsewhere", mimeType: items.get(first.id).mimeType }
  items.set(alt.id, alt)
  await assert.rejects(() => drive.of("p1", "Plan"), (error) => {
    assert.ok(error instanceof LostFolder)
    assert.equal(error.kind, "lost")
    assert.equal(error.owner, "p1")
    assert.equal(error.name, "Plan")
    assert.equal(error.inTrash, true)
    assert.deepEqual(error.candidates.map((folder) => folder.id), ["alt"])
    return true
  })
  assert.equal((await storage.get("folder/p1")).id, first.id)
})

test("a deleted folder asks instead of being replaced", async () => {
  const { storage, items, drive } = make()
  const first = await drive.of("p1", "Plan")
  items.delete(first.id)
  await assert.rejects(() => drive.of("p1", "Plan"), (error) => {
    assert.ok(error instanceof LostFolder)
    assert.equal(error.kind, "lost")
    assert.equal(error.owner, "p1")
    assert.equal(error.name, "Plan")
    assert.equal(error.inTrash, false)
    assert.deepEqual(error.candidates, [])
    return true
  })
  assert.equal((await storage.get("folder/p1")).id, first.id)
  assert.equal(items.size, 1)
})

test("two projects with the same name get separate folders", async () => {
  const { drive } = make()
  const a = await drive.of("p1", "Website")
  const b = await drive.of("p2", "Website")
  assert.notEqual(a.id, b.id)
  assert.equal(a.name, "Website")
  assert.equal(b.name, "Website 2")
})

test("two saves at once create each folder once", async () => {
  const storage = memory()
  const fake = fakeDrive(5)
  const first = folders({ storage, google: fake.google, avoid: [] })
  const second = folders({ storage, google: fake.google, avoid: [] })
  const [a, b] = await Promise.all([first.of("p1", "Website"), second.of("p1", "Website")])
  assert.equal(a.id, b.id)
  assert.equal(fake.calls.filter(([command]) => command === "create_file").length, 2)
})

test("gather moves active project folders into the main folder", async () => {
  const { items, calls, drive } = make()
  const main = await drive.main()
  const moved = await drive.of("p1", "One")
  items.get(moved.id).parentId = "elsewhere"
  const stayed = await drive.of("p2", "Two")
  const trashed = await drive.of("p3", "Three")
  items.get(trashed.id).parentId = "elsewhere"
  items.get(trashed.id).trashed = true
  const gone = await drive.of("p4", "Four")
  items.delete(gone.id)
  assert.equal(await drive.gather(), 1)
  assert.equal(items.get(moved.id).parentId, main.id)
  assert.equal(items.get(stayed.id).parentId, main.id)
  assert.equal(items.get(trashed.id).parentId, "elsewhere")
  assert.equal(calls.filter(([command]) => command === "update_file").length, 1)
})

test("a folder that is off limits stays so, with everything in it", async () => {
  const { drive, items } = make()
  const folder = (id, title, parentId) => items.set(id, { id, title, parentId, mimeType: folderType })
  folder("backup", "Server backup", "mine"); folder("deep", "Nightly", "backup"); folder("deeper", "Friday", "deep"); folder("fine", "Fine", "mine")
  for (const id of ["backup", "deep", "deeper"]) {
    await assert.rejects(drive.permit(id), /off limits/)
    await assert.rejects(drive.choose("p1", id), /off limits/)
    await assert.rejects(drive.list(id), /off limits/)
  }
  await assert.rejects(drive.create("p1", "Server backup"), /isn't for conversations/)
  await drive.permit("fine")
  assert.equal((await drive.choose("p1", "fine")).name, "Fine")
})

test("a choice and a save at the same moment keep the choice", async () => {
  const { drive, items } = make(memory(), fakeDrive(2))
  items.set("fine", { id: "fine", title: "Fine", parentId: "mine", mimeType: folderType })
  await Promise.all([drive.of("p1", "Website"), drive.choose("p1", "fine")])
  assert.equal((await drive.current("p1")).id, "fine")
})

test("a kept folder that was moved into one that is off limits isn't used", async () => {
  const { drive, items } = make()
  const web = await drive.of("p1", "Website"), top = await drive.main()
  items.set("backup", { id: "backup", title: "SERVER backup ", parentId: "mine", mimeType: folderType })
  items.get(web.id).parentId = "backup"
  await assert.rejects(drive.of("p1", "Website"), /off limits/)
  items.get(web.id).parentId = top.id; items.get(top.id).parentId = "backup"
  for (const work of [() => drive.of("p1", "Website"), () => drive.main(), () => drive.list("main"), () => drive.create("p2", "New"), () => drive.gather()]) await assert.rejects(work, /off limits/)
  items.get(top.id).parentId = "root"
  assert.equal((await drive.of("p1", "Website")).id, web.id)
})

test("an answer without an ID lets nothing through", async () => {
  const drive = folders({ storage: memory(), google: async () => ({}), avoid: ["Backup"] })
  await assert.rejects(drive.permit("any"), (error) => error.kind === "offline")
})

test("a new folder can go into the main folder, My Drive or any other", async () => {
  const { drive, items } = make()
  const first = await drive.makeIn("main", "First")
  assert.equal(items.get(first.id).parentId, (await drive.main()).id)
  assert.equal(items.get((await drive.makeIn("root", "Second")).id).parentId, "root")
  assert.equal(items.get((await drive.makeIn(first.id, "Third")).id).parentId, first.id)
})

test("gather takes nothing out of a folder that is off limits, at any depth", async () => {
  const { drive, items, calls } = make()
  const owners = ["p1", "p2", "p3", "p4"]
  const kept = []
  for (const owner of owners) kept.push((await drive.of(owner, owner)).id)
  const old = (await drive.main()).id
  const folder = (id, title, parentId) => items.set(id, { id, title, parentId, mimeType: folderType })
  folder("new", "New main", "root"); folder("backup", "Server backup", "root"); folder("a", "A", "backup"); folder("b", "B", "a"); folder("c", "C", "b")
  items.get(kept[0]).parentId = "backup"
  items.get(kept[1]).parentId = "c"
  items.get(kept[2]).title = "Server backup"
  await drive.choose("main", "new")
  assert.equal(await drive.gather(), 1)
  assert.deepEqual(kept.map((id) => items.get(id).parentId), ["backup", "c", old, "new"])
  assert.equal(calls.filter(([command]) => command === "update_file").length, 1)
})

test("Google's short pages: every folder is listed once, and the last one is found by name", async () => {
  const { drive, items, calls } = make()
  const names = Array.from({ length: 11 }, (_, index) => `Folder ${String(index).padStart(2, "0")}`)
  for (const [index, title] of [...names, "Unbound"].entries()) items.set(`f${index}`, { id: `f${index}`, title, parentId: "root", mimeType: folderType })
  const listed = (await drive.list("root")).folders ?? await drive.list("root")
  assert.deepEqual(listed.map((folder) => folder.name).sort(), [...names, "Unbound"].sort())
  assert.equal((await drive.main()).id, "f11")
  assert.equal(calls.filter(([command]) => command === "create_file").length, 0)
})

test("a list that never ends stops with an error, not with part of it", async () => {
  let page = 0
  await assert.rejects(searchAll(async () => ({ files: [], nextPageToken: String(++page) }), "x"), /too much/)
  assert.equal(page, 100)
})

test("a list that stopped after Google's first page is read once more", async () => {
  const files = Array.from({ length: 8 }, (_, index) => ({ id: `f${index}`, title: "x" }))
  const whole = [{ files: files.slice(0, 5), nextPageToken: "2" }, { files: files.slice(5) }]
  const read = async (...answers) => {
    const left = [...answers]
    const found = await searchAll(async () => left.shift(), "x", undefined, 0)
    return [found.length, left.length]
  }
  assert.deepEqual(await read({ files: files.slice(0, 5) }, ...whole), [8, 0], "no next page named")
  assert.deepEqual(await read({ files: files.slice(0, 5), nextPageToken: "2" }, {}, ...whole), [8, 0], "an empty next page")
  assert.deepEqual(await read(...whole, "unread"), [8, 1])
  assert.deepEqual(await read({ files: files.slice(0, 2), nextPageToken: "2" }, {}, "unread"), [2, 1])
  assert.deepEqual(await read({}, "unread"), [0, 1])
  assert.deepEqual(await read({ files: files.slice(0, 5) }, {}), [5, 0], "never less than what was seen")
})

test("a drain remembers its project folder and a subfolder across its files", async () => {
  const { drive, calls } = make()
  const drain = { folders: new Map(), subfolders: new Map(), meta: new Map(), verified: new Set(), children: new Map() }
  const first = await drive.of("p1", "Website", undefined, drain)
  const story = await drive.inside(first.id, "Evidence", undefined, drain)
  const before = calls.length
  const again = await drive.of("p1", "Website", undefined, drain)
  const storyAgain = await drive.inside(first.id, "Evidence", undefined, drain)
  assert.equal(again.id, first.id)
  assert.equal(storyAgain.id, story.id)
  assert.equal(calls.length, before)
  const fresh = { folders: new Map(), subfolders: new Map(), meta: new Map(), verified: new Set(), children: new Map() }
  const metaBefore = calls.filter(([command]) => command === "get_file_metadata").length
  await drive.of("p1", "Website", undefined, fresh)
  assert.equal(calls.filter(([command]) => command === "get_file_metadata").length, metaBefore + 2)
  const freshCalls = calls.length
  await drive.of("p1", "Website", undefined, fresh)
  assert.equal(calls.length, freshCalls)
})

test("listing a folder finds every ordinary file once and skips folders and trashed files", async () => {
  const storage = memory(), items = new Map()
  items.set("folder", { id: "folder", title: "Evidence", mimeType: folderType, parentId: "root" })
  for (let index = 0; index < 5; index++) items.set(`f${index}`, { id: `f${index}`, title: `file ${index}.txt`, mimeType: "text/plain", parentId: "folder" })
  items.set("gone", { id: "gone", title: "gone.txt", mimeType: "text/plain", parentId: "folder", trashed: true })
  const fake = fakeDrive()
  for (const item of items.values()) fake.items.set(item.id, item)
  const names = await children(fake.google, "folder")
  assert.deepEqual([...names.keys()].sort(), ["file 0.txt", "file 1.txt", "file 2.txt", "file 3.txt", "file 4.txt"])
  assert.equal(names.get("file 0.txt"), "f0")
})

test("a new drain rechecks an unchanged parent that moved into an off-limits folder", async () => {
  const { drive, items } = make()
  await drive.of("p1", "Website")
  const top = await drive.main()
  items.set("backup", { id: "backup", title: "Server backup", parentId: "root", mimeType: folderType })
  items.get(top.id).parentId = "backup"
  const drain = { folders: new Map(), subfolders: new Map(), meta: new Map(), verified: new Set() }
  await assert.rejects(drive.of("p1", "Website", undefined, drain), { kind: "closed" })
})

test("a failed deny-list check cannot authorize another file with the same ancestor", async () => {
  const { drive, items } = make()
  items.set("backup", { id: "backup", title: "Server backup", parentId: "root", mimeType: folderType })
  items.set("child", { id: "child", title: "Inner", parentId: "backup", mimeType: folderType })
  for (const id of ["one", "two"]) items.set(id, { id, title: "Fixture", parentId: "child" })
  const drain = { meta: new Map(), verified: new Set() }
  await assert.rejects(drive.permit("one", undefined, drain), { kind: "closed" })
  await assert.rejects(drive.permit("two", undefined, drain), { kind: "closed" })
})

test("an oversized bulk listing returns no partial name map and stops after six requests", async () => {
  let pages = 0
  const names = await children(async () => ({ files: [{ id: "partial", title: "partial.txt" }], nextPageToken: String(++pages) }), "large")
  assert.equal(names, undefined)
  assert.equal(pages, 6)
})

test("an active drain honors each new project folder choice", async (t) => {
  const { drive, items } = make()
  const drain = { folders: new Map(), subfolders: new Map(), meta: new Map(), verified: new Set(), children: new Map() }
  shared.driveDrain = drain
  t.after(() => { shared.driveDrain = undefined })
  const old = await drive.of("p1", "Website", undefined, drain)
  assert.equal((await drive.of("p1", "Website", undefined, drain)).id, old.id)

  items.set("new", { id: "new", title: "New", parentId: "root", mimeType: folderType })
  await drive.choose("p1", "new")
  assert.equal((await drive.of("p1", "Website", undefined, drain)).id, "new")

  const created = await drive.create("p1", "Another")
  assert.equal((await drive.of("p1", "Website", undefined, drain)).id, created.id)
})
