import assert from "node:assert/strict"
import test from "node:test"
import { kindOf, turnsOf, wiped } from "./news.mjs"

let clock = 1_000
const message = (type, rest = {}) => ({ id: `m${++clock}`, type, time: { created: clock }, ...rest })
const owner = () => message("user", { metadata: { "unbound.owner": true } })
const agent = () => message("user", { metadata: { "unbound.from": { kind: "agent" } } })
const note = (source, rest) => message("synthetic", { metadata: { source, ...rest } })
const says = (text, ...parts) => message("assistant", { content: [...parts, { type: "text", text }] })
const idle = (outcome = "succeeded") => message("idle", { outcome })
const kind = (...messages) => { const turns = turnsOf([...messages, idle()]); return kindOf(turns, turns.length - 1) }
const run = (id) => note("automation", { automation: { id } })

test("an answer to the owner counts, whatever else the turn did", () => {
  assert.equal(kind(owner(), says("a")), "answer")
  assert.equal(kind(note("subagent"), says("a"), owner(), says("b")), "answer")
  assert.equal(kind(note("unbound-reaction", { "unbound.reaction": { emoji: "👍", answer: true } }), says("a")), "answer")
  assert.equal(kind(note("subagent"), says("", { type: "tool", name: "question", state: { status: "completed" } }), says("b")), "answer")
})

test("reports may end the work; agents and routine checks bring nothing", () => {
  for (const source of ["subagent", "shell", "codemode", "unbound-updates", "unbound-finish", "unbound-check", "something-new"]) assert.equal(kind(note(source), says("a")), "end", source)
  assert.equal(kind(agent(), says("a")), "silent")
  assert.equal(kind(agent(), note("subagent"), says("a")), "end")
  assert.equal(kind(agent(), message("synthetic"), note("unbound-notes"), says("a")), "silent", "notes along with it")
  assert.equal(kind(message("synthetic"), says("a")), "end", "nothing else to go by")
  assert.equal(kind(run("x"), says("a")), "answer", "a reminder")
  assert.equal(kind(run("x"), says("a"), idle(), run("x"), says("b")), "silent", "a check every few minutes")
  assert.equal(kind(run("x"), says("a"), idle(), run("y"), says("b")), "answer", "another reminder")
})

test("a quiet reply counts for nothing, and an unknown turn isn't judged", () => {
  const routine = { ...says("<quiet>No update.</quiet>"), finish: "stop" }
  const proven = turnsOf([idle(), note("subagent"), routine, idle()])
  assert.equal(kindOf(proven, 0, true), "silent")
  assert.equal(kindOf(proven, 0), "end", "default mode treats the marker as ordinary text")
  const unproven = turnsOf([note("subagent"), routine, idle()])
  assert.equal(kindOf(unproven, 0, true), "end", "no prior boundary")
  assert.equal(kind(idle(), note("subagent"), says("<quiet>still working</quiet>")), "end")
  assert.equal(kind(note("subagent"), says("<quiet>a</quiet> Done.")), "end")
  assert.equal(kind(says("a")), undefined)
  assert.equal(kind(message("compaction"), note("subagent"), says("a")), undefined)
})

test("another agent's message brings an unseen answer back, once and only if unseen", () => {
  const turns = turnsOf([owner(), says("the answer"), idle(), agent(), says("noted"), idle()])
  assert.equal(wiped(turns, 1, 0).text, "the answer")
  assert.equal(wiped(turns, 1, turns[0].idle), undefined, "seen")
  const later = turnsOf([owner(), says("the answer"), idle(), run("x"), says("a"), idle(), run("x"), says("b"), idle()])
  assert.equal(wiped(later, 2, 0), undefined, "its alert is still there")
  const twice = turnsOf([owner(), says("the answer"), idle(), agent(), says("one"), idle(), agent(), says("two"), idle()])
  assert.equal(wiped(twice, 2, 0).text, "the answer")
})

test("when quietLines is off, restoring an older answer keeps the prose inside a wrapper", () => {
  const wrapped = "<quiet>Upload the certificate.</quiet>"
  const turns = turnsOf([owner(), says(wrapped), idle(), agent(), says("noted"), idle()])
  assert.equal(wiped(turns, 1, 0).text, "Upload the certificate.")
  assert.equal(wiped(turns, 1, 0, true).text, "Upload the certificate.")
})
