import assert from "node:assert/strict"
import test from "node:test"
import { withoutKeys } from "./background.mjs"
import { choose, describeFamily, families, isChannel } from "./recent.mjs"

const HOUR = 60 * 60_000, NOW = Date.parse("2026-12-26T13:00:00Z"), SINCE = NOW - 24 * HOUR
const channel = (id, hours, more = {}) => ({ id, title: id, metadata: { "unbound.sidebar": { icon: "star", primary: false, project: true } }, time: { updated: NOW - hours * HOUR, idle: NOW - hours * HOUR, viewed: 0 }, ...more })
const loose = (id, hours, more = {}) => ({ ...channel(id, hours), metadata: { "unbound.sidebar": { icon: "flask" } }, ...more })
const task = (id, parentID, hours, more = {}) => ({ id, parentID, title: id, time: { updated: NOW - hours * HOUR, busy: NOW - hours * HOUR - 1000, idle: NOW - hours * HOUR }, ...more })
const said = (text) => [{ type: "user", text: "Go", time: {} }, { type: "assistant", content: [{ type: "text", text }], time: {} }]

test("a busy test with many tasks counts once and comes after the owner's channels", () => {
  const sessions = [loose("test", 0.1), ...Array.from({ length: 40 }, (_, index) => task(`t${index}`, "test", 0.1)), channel("unbound", 7), channel("paperclip", 9)]
  assert.deepEqual(choose(families(sessions)).map(({ root }) => root.id), ["unbound", "paperclip", "test"])
  assert.equal(isChannel({ metadata: { "unbound.sidebar": { icon: "flask" } } }), false)
  assert.equal(isChannel({ metadata: { "unbound.sidebar": { primary: false } } }), true, "older channels have no project key")
})

test("a marked test never shows, and other loose conversations are few", () => {
  const sessions = [loose("test", 0.1, { metadata: { "unbound.test": true } }), task("inner", "test", 0.1), ...["a", "b", "c", "d"].map((id, index) => loose(id, index + 1))]
  assert.deepEqual(choose(families(sessions)).map(({ root }) => root.id), ["a", "b", "c"])
})

test("a conversation whose task worked overnight is found through that task, also a nested one", () => {
  const old = channel("old", 200), roots = new Map([["old", old], ["middle", task("middle", "old", 100)]])
  const [family] = families([task("deep", "middle", 2)], roots)
  assert.equal(family.root.id, "old")
  assert.equal(family.updated, NOW - 2 * HOUR)
  assert.deepEqual(families([task("orphan", "gone", 1)]), [])
})

test("decisions listed at the end of an unread reply are marked and kept", async () => {
  const text = `Done with the review.\n${"Details. ".repeat(200)}\n1. Turn quiet hours on\n2. Approve the Listen mockup\nI change nothing more until you decide.`
  const entry = await describeFamily({ root: channel("unbound", 7), tasks: [] }, SINCE, async () => said(text))
  assert.equal(entry.asksOwner, true)
  assert.equal(entry.seen, false)
  assert.match(entry.lastReply, /^Done with the review.*Turn quiet hours on.*Listen mockup.*until you decide\.$/s)
  assert.ok(entry.lastReply.length < 1010)
  const opened = channel("unbound", 7)
  opened.time.viewed = NOW
  assert.equal((await describeFamily({ root: opened, tasks: [] }, SINCE, async () => said(text))).asksOwner, undefined)
})

test("a task's result is named only until its conversation has spoken since", async () => {
  const read = async (id) => said(id === "unbound" ? "All merged." : `Result of ${id}.`)
  const before = await describeFamily({ root: channel("unbound", 7), tasks: [task("late", "unbound", 2), task("early", "unbound", 9), task("explore", "unbound", 1, { agent: "explore" }), task("running", "unbound", 1, { time: { busy: NOW, idle: NOW - HOUR } })] }, SINCE, read)
  assert.deepEqual(before.newTaskResults, [{ title: "late", lastReply: "Result of late." }])
  assert.deepEqual(await describeFamily({ root: channel("everything", 1), tasks: [task("export", "everything", 5)] }, SINCE, read, true), { title: "everything", newTaskResults: [{ title: "export", lastReply: "Result of export." }] })
  const many = await describeFamily({ root: channel("unbound", 7), tasks: ["a", "b", "c"].map((id) => task(id, "unbound", 2)) }, SINCE, read)
  assert.deepEqual([many.newTaskResults.length, many.moreTaskResults], [2, 1])
  assert.equal(await describeFamily({ root: channel("everything", 1), tasks: [] }, SINCE, read, true), null)
  assert.equal(await describeFamily({ root: channel("unbound", 30), tasks: [] }, SINCE, read), null)
})

test("keys that a model copies into its message are taken out", () => {
  assert.equal(withoutKeys("Harness waits for your yes (open:frm_01AbC) since 2 AM."), "Harness waits for your yes since 2 AM.")
  assert.equal(withoutKeys("Harness [open:ask:ses_1:1798265460000](open:ask:ses_1) waits."), "Harness waits.")
  assert.equal(withoutKeys("Tax form `update:Up1` is done."), "Tax form is done.")
  assert.equal(withoutKeys("The shop is open: 9 to 5. Software update: ready."), "The shop is open: 9 to 5. Software update: ready.")
})
