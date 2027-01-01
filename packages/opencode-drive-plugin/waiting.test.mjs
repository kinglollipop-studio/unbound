import assert from "node:assert/strict"
import fs from "node:fs/promises"
import os from "node:os"
import path from "node:path"
import test, { after, beforeEach } from "node:test"

const root = await fs.mkdtemp(path.join(os.tmpdir(), "drive-waiting-"))
process.env.XDG_DATA_HOME = root
const { shared } = await import("./files.mjs")
const { LostFolder } = await import("./folders.mjs")
const { DriveError } = await import("./google.mjs")
const { sameAccount, waiting: make } = await import("./waiting.mjs")
const waiting = ({ storage, deliver }) => make({ storage, deliver: failing(deliver) })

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

const sourceFile = async (name, text) => {
  const file = path.join(root, name)
  await fs.writeFile(file, text)
  return file
}
const makeItem = (source, title, extra = {}) => ({ source, size: 2, title, owner: "p1", ownerTitle: "One", ...extra })
const tick = () => new Promise((resolve) => setTimeout(resolve, 2))

/** Keeps a file as if Drive had failed once. */
let fault
const failing = (deliver) => async (...args) => { if (fault) throw fault; return deliver(...args) }
const hold = async (queue, item, error) => {
  fault = error
  try { return (await queue.save(item)).kept } finally { fault = undefined }
}

beforeEach(() => {
  shared.copies.clear()
  shared.turn = Promise.resolve()
  shared.triedAt = 0
  shared.sending = undefined
  shared.places.clear()
})

after(() => fs.rm(root, { recursive: true, force: true }))

test("a waiting file is still sent after its source is deleted", async () => {
  const storage = memory()
  const receipt = { action: "saved", id: "f1", name: "a.txt" }
  let seen
  const queue = waiting({ storage, deliver: async (item) => { seen = await fs.readFile(item.source, "utf8"); return receipt } })
  const source = await sourceFile("a.txt", "kept bytes")
  const kept = await hold(queue, makeItem(source, "a.txt"), new DriveError("offline", "offline"))
  await fs.rm(source)
  await queue.send()
  assert.equal(seen, "kept bytes")
  assert.deepEqual(await queue.outcome(kept.id), { state: "saved", file: receipt })
  assert.equal((await queue.list()).length, 0)
  await assert.rejects(() => fs.access(kept.source))
})

test("a queue write failure keeps the original transfer error and the original file", async (t) => {
  const queue = waiting({ storage: memory(), deliver: async () => { throw new DriveError("Daily allowance used up", "busy") } })
  const source = await sourceFile("not-queued.txt", "unchanged")
  t.mock.method(fs, "statfs", async () => ({ bavail: 0, bsize: 4096 }))
  const saved = await queue.save(makeItem(source, "not-queued.txt"))
  assert.equal(saved.error.message, "Daily allowance used up")
  assert.equal(saved.kept, undefined)
  assert.match(saved.notQueued, /free space/)
  assert.deepEqual(await queue.list(), [])
  assert.equal(await fs.readFile(source, "utf8"), "unchanged")
})

test("a partial waiting copy is removed when a write fails", async (t) => {
  const queue = waiting({ storage: memory(), deliver: async () => { throw new DriveError("Daily allowance used up", "busy") } })
  const source = await sourceFile("write-fails.txt", "unchanged")
  let copy
  t.mock.method(fs, "copyFile", async (_, target) => {
    copy = target
    await fs.writeFile(target, "short")
    throw Object.assign(new Error("private path"), { code: "EIO" })
  })
  const saved = await queue.save(makeItem(source, "write-fails.txt"))
  assert.equal(saved.error.kind, "busy")
  assert.match(saved.notQueued, /couldn't make the waiting copy/)
  assert.equal(await fs.readFile(source, "utf8"), "unchanged")
  await assert.rejects(fs.stat(path.dirname(copy)), { code: "ENOENT" })
  assert.deepEqual(await queue.list(), [])
})

test("a held upload notifies its chat, does not block other files, and can be discarded", async () => {
  let sent = 0, attempted = 0, notified = 0
  const queue = make({ storage: memory(), notify: async () => { notified++ }, deliver: failing(async ({ title }) => {
    if (title === "stall") { attempted++; throw new DriveError("May already be in Drive", "held") }
    sent++
    return { id: "received" }
  }) })
  const offline = new DriveError("Waiting", "busy")
  const stalled = await hold(queue, makeItem(await sourceFile("stalled.txt", "a"), "stall", { sessionID: "chat" }), offline)
  await tick()
  await hold(queue, makeItem(await sourceFile("other.txt", "b"), "other"), offline)
  await queue.send()
  assert.equal(sent, 1)
  assert.equal((await queue.outcome(stalled.id)).state, "held")
  assert.equal(notified, 1)
  await queue.send(true)
  assert.equal(attempted, 1)
  assert.deepEqual((await queue.list()).map((item) => item.id), [stalled.id])
  assert.equal((await queue.resolve(stalled.id, "discard")).state, "discarded")
  assert.deepEqual(await queue.list(), [])
})

test("retrying a held upload starts a fresh upload instead of repeating the old lookup", async () => {
  let attempted = 0
  const queue = make({ storage: memory(), deliver: failing(async (item, _, remember) => {
    if (++attempted === 1) {
      item.attempt = { title: "original attempt" }
      await remember()
      throw new DriveError("Check before repeating", "uncertain")
    }
    if (attempted === 2) {
      assert.equal(item.attempt.title, "original attempt")
      throw new DriveError("Could not tell", "held")
    }
    assert.equal(item.attempt, undefined)
    return { action: "saved", id: "fresh upload" }
  }) })
  const item = makeItem(await sourceFile("held.txt", "bytes"), "held")
  const kept = await hold(queue, item, new DriveError("Waiting", "busy"))
  await queue.send(); await queue.send()
  assert.equal((await queue.outcome(kept.id)).state, "held")
  assert.equal((await queue.resolve(kept.id, "retry")).state, "waiting")
  await queue.send()
  assert.equal((await queue.outcome(kept.id)).file.id, "fresh upload")
})

test("a second save of the same unchanged local file doesn't repeat an uncertain upload", async () => {
  let calls = 0
  const queue = make({ storage: memory(), deliver: async () => {
    calls++
    throw new DriveError("No reply", "uncertain")
  } })
  const item = makeItem(await sourceFile("same-pending.txt", "bytes"), "same", { original: "the same file", folderID: "elsewhere" })
  const first = await queue.save({ ...item })
  const second = await queue.save({ ...item })
  assert.equal(calls, 1)
  assert.equal(second.kept.id, first.kept.id)
})

test("a newer copy replaces an older waiting copy", async () => {
  const storage = memory()
  const delivered = {}
  const queue = waiting({
    storage,
    deliver: async (item) => {
      delivered[item.title] = await fs.readFile(item.source, "utf8")
      return { action: "saved", id: item.title, name: item.title }
    },
  })
  const first = await hold(queue, makeItem(await sourceFile("v1.txt", "v1"), "report.txt"), new DriveError("offline", "offline"))
  await tick()
  const second = await hold(queue, makeItem(await sourceFile("v2.txt", "v2"), "report.txt"), new DriveError("offline", "offline"))
  const other = await hold(queue, makeItem(await sourceFile("o.txt", "other"), "other.txt"), new DriveError("offline", "offline"))
  assert.deepEqual((await queue.list()).map((item) => item.id), [second.id, other.id])
  assert.deepEqual(await queue.outcome(first.id), { state: "gone" })
  await assert.rejects(() => fs.access(first.source))
  await queue.send()
  assert.deepEqual(delivered, { "report.txt": "v2", "other.txt": "other" })
})

test("sending stops at the first passing fault", async () => {
  for (const kind of ["signIn", "busy", "full", "offline"]) {
    const storage = memory(), seen = []
    const queue = waiting({ storage, deliver: async (item) => { seen.push(item.title); throw new DriveError(kind, kind) } })
    const first = await hold(queue, makeItem(await sourceFile(`${kind}-1.txt`, "1"), "one.txt"), new DriveError("wait", "offline"))
    await tick()
    await hold(queue, makeItem(await sourceFile(`${kind}-2.txt`, "2"), "two.txt"), new DriveError("wait", "offline"))
    await queue.send()
    assert.deepEqual(seen, ["one.txt"])
    assert.deepEqual(await queue.outcome(first.id), { state: "waiting", reason: kind })
    assert.equal((await queue.list()).length, 2)
  }
})

test("a lost folder does not hold up other projects", async () => {
  const storage = memory(), seen = []
  const queue = waiting({
    storage,
    deliver: async (item) => {
      seen.push(item.title)
      if (item.owner === "p1") throw new LostFolder("p1", "One", false, [])
      return { action: "saved", id: "f2", name: item.title }
    },
  })
  const first = await hold(queue, makeItem(await sourceFile("l1.txt", "1"), "one.txt", { owner: "p1" }), new DriveError("wait", "offline"))
  await tick()
  const second = await hold(queue, makeItem(await sourceFile("l2.txt", "2"), "two.txt", { owner: "p2" }), new DriveError("wait", "offline"))
  await queue.send()
  assert.deepEqual(seen, ["one.txt", "two.txt"])
  assert.equal((await queue.outcome(first.id)).state, "waiting")
  assert.equal((await storage.get("waiting/" + first.id)).kind, "lost")
  assert.equal((await queue.outcome(second.id)).state, "saved")
  assert.deepEqual((await queue.list()).map((item) => item.id), [first.id])
})

test("a second round does not start while one is running", async () => {
  const storage = memory()
  let runs = 0, release, markStarted
  const started = new Promise((resolve) => { markStarted = resolve })
  const gate = new Promise((resolve) => { release = resolve })
  const deliver = async (item) => {
    runs++
    markStarted()
    await gate
    return { action: "saved", id: "f1", name: item.title }
  }
  const one = waiting({ storage, deliver })
  const two = waiting({ storage, deliver })
  await hold(one, makeItem(await sourceFile("r.txt", "1"), "r.txt"), new DriveError("wait", "offline"))
  const round1 = one.send()
  await started
  shared.triedAt = 0
  const round2 = two.send()
  assert.equal(round2, round1)
  assert.equal(two.tick(), undefined)
  assert.equal(runs, 1)
  release()
  await round1
  assert.equal(shared.sending, undefined)
  assert.equal(runs, 1)
})

test("the file is sent as it was when it was saved", async () => {
  const queue = waiting({ storage: memory(), deliver: async (item) => ({ id: "f", name: await fs.readFile(item.source, "utf8") }) })
  const source = await sourceFile("changing.txt", "first")
  const kept = await hold(queue, makeItem(source, "changing.txt"), new DriveError("offline", "offline"))
  await fs.writeFile(source, "later")
  await queue.send()
  assert.equal((await queue.outcome(kept.id)).file.name, "first")
})

test("a newer save lands last, whether the older upload works or fails", async () => {
  for (const fails of [false, true]) {
    const storage = memory(), landed = []
    let release, begin
    const started = new Promise((resolve) => { begin = resolve }), gate = new Promise((resolve) => { release = resolve })
    const queue = waiting({ storage, deliver: async (item) => {
      const text = await fs.readFile(item.source, "utf8")
      if (text === "old") { begin(); await gate; if (fails) throw new DriveError("offline", "offline") }
      landed.push(text)
      return { id: "f", name: item.title }
    } })
    await hold(queue, makeItem(await sourceFile("old.txt", "old"), "plan.txt"), new DriveError("offline", "offline"))
    const round = queue.send()
    await started
    const save = queue.save(makeItem(await sourceFile("new.txt", "new"), "plan.txt"))
    release()
    await Promise.all([round, save])
    assert.equal(landed.at(-1), "new")
    assert.equal((await queue.list()).length, 0)
  }
})

test("a refused file waits for a new choice", async () => {
  let tries = 0, refuse = true
  const queue = waiting({ storage: memory(), deliver: async () => { tries++; if (refuse) throw new DriveError("no"); return { id: "f", name: "a" } } })
  await hold(queue, makeItem(await sourceFile("no.txt", "x"), "no.txt"), new DriveError("offline", "offline"))
  await queue.send(); await queue.send()
  assert.equal(tries, 1)
  refuse = false
  await queue.send(true)
  assert.equal((await queue.list()).length, 0)
})

test("a new choice during a round gets a round of its own", async () => {
  let tries = 0, release
  const gate = new Promise((resolve) => { release = resolve })
  const queue = waiting({ storage: memory(), deliver: async (item) => {
    if (item.title === "slow.txt") await gate
    else if (++tries === 1) throw new DriveError("no")
    return { id: "f", name: item.title }
  } })
  await hold(queue, makeItem(await sourceFile("no.txt", "x"), "no.txt"), new DriveError("offline", "offline"))
  await tick()
  await hold(queue, makeItem(await sourceFile("slow.txt", "x"), "slow.txt"), new DriveError("offline", "offline"))
  const running = queue.send()
  while (!tries) await tick()
  const chosen = queue.send(true)
  assert.notEqual(chosen, running)
  assert.equal(queue.send(true), chosen)
  release()
  await chosen
  assert.equal((await queue.list()).length, 0)
})

test("outside Unbound's folders, files with the same name all wait and all arrive", async () => {
  const arrived = []
  const queue = waiting({ storage: memory(), deliver: async (item) => { arrived.push(await fs.readFile(item.source, "utf8")); return { id: "f", name: item.title } } })
  const elsewhere = async (text) => makeItem(await sourceFile(`${text}.pdf`, text), "report.pdf", { folderID: "other" })
  const offline = new DriveError("offline", "offline")
  await hold(queue, await elsewhere("one"), offline); await tick()
  await hold(queue, await elsewhere("two"), offline)
  assert.equal((await queue.list()).length, 2)
  await queue.save(await elsewhere("three"))
  assert.equal((await queue.list()).length, 2)
  await queue.send()
  assert.deepEqual(arrived, ["three", "one", "two"])
})

test("two files with the same name from different paths both wait and both arrive", async () => {
  const arrived = []
  const queue = waiting({ storage: memory(), deliver: async (item) => { arrived.push([item.from, await fs.readFile(item.source, "utf8")]); return { id: "f", name: item.title } } })
  const from = async (month, text = month) => makeItem(await sourceFile(`${month}.pdf`, text), "report.pdf", { from: `/work/${month}/report.pdf` })
  const offline = new DriveError("offline", "offline")
  await hold(queue, await from("january"), offline); await tick()
  await hold(queue, await from("february", "draft"), offline); await tick()
  await hold(queue, await from("february", "final"), offline)
  await queue.save(await from("march"))
  assert.equal((await queue.list()).length, 2)
  await queue.send()
  assert.deepEqual(arrived, [["/work/march/report.pdf", "march"], ["/work/january/report.pdf", "january"], ["/work/february/report.pdf", "final"]])
})

test("a file that grew before it was kept has its real size", async () => {
  const queue = waiting({ storage: memory(), deliver: async (item) => ({ id: "f", name: item.title }) })
  const kept = await hold(queue, makeItem(await sourceFile("grown.txt", "much longer now"), "grown.txt"), new DriveError("offline", "offline"))
  assert.equal(kept.size, 15)
})

test("accounts are compared by the best that is known of both", () => {
  const a = { connection: "c", signIn: "a1", drive: "A" }
  assert.ok(sameAccount(a, { connection: "d", signIn: "a2", drive: "A" }), "signed in again")
  assert.ok(sameAccount({ connection: "c", signIn: "a1" }, a), "Google told it later")
  assert.ok(!sameAccount({ connection: "c", signIn: "a1" }, { connection: "c", signIn: "b1", drive: "B" }))
  assert.ok(!sameAccount(a, { connection: "c", signIn: "b1", drive: "B" }))
  assert.ok(!sameAccount({ connection: "c" }, { connection: "d", signIn: "b1", drive: "B" }))
  assert.ok(!sameAccount(a, undefined))
  assert.ok(sameAccount(undefined, undefined))
})
