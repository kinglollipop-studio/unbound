import assert from "node:assert/strict"
import test from "node:test"
import { editableText, editedPrompt, shorten, toCandidate } from "./suggestions.mjs"
import { readAnswer, startTexts, textPrompt, TEXT_LIMITS, toSuggestion } from "./texts.mjs"

const read = (card) => readAnswer(JSON.stringify({ needed: true, title: "Reply to Sam", why: "Sam asked.", steps: ["Reply"], ...card }), { id: "m1", chat: { id: "c1" } })

test("cards speak to the owner", () => {
  const card = read({ title: "OWNER needs to answer Sam", why: "Sam needs OWNER's answer.", steps: ["Check OWNER's calendar", "Ask if OWNER is free"] })
  assert.deepEqual([card.title, card.why, ...card.steps], ["You need to answer Sam", "Sam needs your answer.", "Check your calendar", "Ask if you are free"])
})

test("a card without a title or steps is refused", () => {
  assert.throws(() => read({ title: "" }), /unusable_answer/)
  assert.throws(() => read({ steps: [null] }), /unusable_answer/)
})

const inbox = { sessionID: "ses_fixture", ownerName: "Drew" }
const history = {
  chat: { id: 7, contact_name: "Sam" },
  messages: [{ id: 100, created_at: "2026-12-30T01:05:00Z", text: "Can you bring the keys Friday?" }],
}

test("the inbox prompt gives the local calendar dates today and for seven days, including the year boundary", () => {
  const prompt = textPrompt(history, { timeZone: "America/New_York", now: Date.parse("2026-12-30T01:30:00Z"), inbox })
  const rows = prompt.split("\n").filter((line) => /\b\d{4}-\d{2}-\d{2}\b/.test(line))
  assert.deepEqual(rows, [
    "Today: Tuesday, 2026-12-29",
    "- Wednesday, 2026-12-30",
    "- Thursday, 2026-12-31",
    "- Friday, 2027-01-01",
    "- Saturday, 2027-01-02",
    "- Sunday, 2027-01-03",
    "- Monday, 2027-01-04",
    "- Tuesday, 2027-01-05",
  ])
  assert.match(prompt, /do not calculate dates/i)
  assert.match(prompt, /must act or know something important, even when no reply is requested/)
})

test("the date list does not skip or repeat a day across daylight saving time", () => {
  const found = { ...history, messages: [{ ...history.messages[0], created_at: "2026-03-08T04:00:00Z" }] }
  const prompt = textPrompt(found, { timeZone: "America/New_York", now: Date.parse("2026-03-08T04:30:00Z"), inbox })
  assert.match(prompt, /Today: Saturday, 2026-03-07\nNext seven days:\n- Sunday, 2026-03-08\n- Monday, 2026-03-09/)
})

test("the native card and task prompt show two alternatives on separate lines with one selection required", () => {
  const card = read({ replies: ["Yep, I can bring them!", "Sorry, I can't make it."] })
  const suggestion = toSuggestion(card, history, "America/New_York", inbox)
  const stored = { ...suggestion, ...toCandidate(suggestion, { id: "ses_fixture", title: "assistant" }) }
  assert.ok(editableText(stored).endsWith("Draft reply 1: Yep, I can bring them!\nDraft reply 2: Sorry, I can't make it."))
  assert.match(editedPrompt(stored, "Which can I use?"), /choose one draft reply.*never combine/i)
})

test("a combined legacy reply never renders as one draft in the inbox, but one completed draft stays unchanged", () => {
  assert.deepEqual(toSuggestion(read({ reply: "[Yes, I can. / Sorry, I can't.]" }), history, "America/New_York", inbox).notes,
    ["Messages conversation: 7", "Draft reply 1: Yes, I can.", "Draft reply 2: Sorry, I can't."])
  assert.deepEqual(toSuggestion(read({ replies: ["I got it."] }), history, "America/New_York", inbox).notes,
    ["Messages conversation: 7", "Draft reply: I got it."])
  assert.deepEqual(toSuggestion(read({ replies: [], reply: "Don't use this." }), history, "America/New_York", inbox).notes,
    ["Messages conversation: 7"])
})

test("a cloud model collects new texts for half an hour, one of the owner's own doesn't", async () => {
  const look = async (local, minutes) => {
    let asked = 0
    const at = new Date(Date.now() - 20 * 60_000).toISOString()
    const chat = { id: 1, contact_name: "Sam", identifier: "+14155550100", is_group: false, last_message_at: at }
    const store = new Map()
    const texts = startTexts({ storage: { get: async (key) => store.get(key), set: async (key, value) => store.set(key, value) } }, {
      active: async () => ({ textsOn: true, timeZone: "America/New_York" }),
      models: { choose: async () => ({ model: "a/b", local }), ask: async () => { asked += 1; return '{"needed":false}' } },
      channels: async () => [{ id: "home", title: "Everything", primary: true }], suggestions: { status: async () => null },
    }, { ...TEXT_LIMITS, cloud: minutes * 60_000 })
    await texts.step({ step: "start" }); await texts.step({ step: "list", conversations: [chat] })
    await texts.step({ step: "messages", chats: [{ id: 1, messages: [{ id: 1, created_at: at, is_from_me: false, text: "Lunch?" }] }] })
    await new Promise((resolve) => setTimeout(resolve, 20))
    assert.equal(asked, 1)
    return (await texts.step({ step: "start" })).go
  }
  assert.deepEqual([await look(true, 30), await look(false, 30), await look(false, 0)], [true, false, true])
})

test("each text goes only to the model chosen at that moment, and none once texts are off", async () => {
  const at = new Date(Date.now() - 20 * 60_000).toISOString()
  const conversations = [1, 2, 3].map((id) => ({ id, contact_name: "Sam", identifier: `+1415555010${id}`, is_group: false, last_message_at: at }))
  const chats = conversations.map(({ id }) => ({ id, messages: [{ id, created_at: at, is_from_me: false, text: "Lunch?" }] }))
  const store = new Map(), asked = []
  let settings = { textsOn: true, timeZone: "America/New_York", model: "cloud/a" }
  const next = [{ ...settings, model: "own/b" }, { ...settings, textsOn: false }]
  const texts = startTexts({ storage: { get: async (key) => store.get(key), set: async (key, value) => store.set(key, value) } }, {
    active: async () => settings,
    models: { ask: async ({ model }) => { asked.push(model); settings = next.shift() ?? settings; return '{"needed":false}' } },
    channels: async () => [{ id: "home", title: "Everything", primary: true }], suggestions: { status: async () => null },
  })
  await texts.step({ step: "list", conversations })
  await texts.step({ step: "messages", chats })
  await new Promise((resolve) => setTimeout(resolve, 20))
  assert.deepEqual(asked, ["cloud/a", "own/b"])
})

test("a card's reason is never cut in the middle of a sentence", () => {
  const card = read({ why: "Alexandra Example proposed a three-page summary for a talk in the first week of January and asked for OWNER's thoughts, so that the slides can be finished before the holidays." })
  const chat = { id: "c1", contact_name: "Alexandra Example", identifier: "+14155550100" }
  const shown = toCandidate(toSuggestion(card, { chat, messages: [{ created_at: "2026-12-23T17:09:00Z" }] }, "America/New_York"), { id: "home", title: "Home" })
  assert.match(shown.detail, /asked for your thoughts, so that the slides can be finished before the holidays\.$/)
  assert.match(shown.actionPrompt, /before the holidays\.\nSource:/)
})

test("text that is still too long ends at a sentence or a word", () => {
  assert.equal(shorten("Sam needs the plan today. Then the slides", 30), "Sam needs the plan today.")
  assert.equal(shorten("Sam asked for the plan, the slides and more", 25), "Sam asked for the plan…")
  assert.equal(shorten("x".repeat(50), 10), `${"x".repeat(9)}…`)
  assert.equal(shorten("Short.", 10), "Short.")
})

test("archiving a project with an open text card routes new texts to an active channel and advances the ledger", async () => {
  const firstAt = new Date(Date.now() - 30 * 60_000).toISOString()
  const nextAt = new Date(Date.now() - 15 * 60_000).toISOString()
  const store = new Map()
  const saved = []
  const pushes = []
  let activePlaces = [
    { id: "home", title: "Everything", primary: true },
    { id: "yoga", title: "Harbor Yoga", primary: false },
  ]
  let asked = 0
  const texts = startTexts({
    storage: { get: async (key) => store.get(key), set: async (key, value) => store.set(key, structuredClone(value)) },
    experimental: { push: { send: async (note) => pushes.push(note), clear: async () => {} } },
  }, {
    active: async () => ({ textsOn: true, timeZone: "America/New_York" }),
    models: {
      choose: async () => ({ model: "a/b", local: true }),
      ask: async () => {
        asked += 1
        return JSON.stringify({
          needed: true,
          title: asked === 1 ? "Draft intake form for Theo" : "Answer Theo about coffee",
          why: asked === 1 ? "Theo asked for the intake form." : "Theo asked about coffee Friday.",
          urgent: false,
          kinds: ["reply"],
          project: asked === 1 ? "Harbor Yoga" : "",
          steps: ["Reply to Theo"],
          reply: "[Yes / No]",
        })
      },
    },
    channels: async () => activePlaces,
    suggestions: {
      // Simulate status still reporting "open" even after Harbor Yoga was archived.
      status: async () => "open",
      save: async (placeID, list) => { saved.push({ placeID, key: list[0].key, title: list[0].title }); return 1 },
      remove: async () => {},
    },
  }, TEXT_LIMITS)

  const chat1 = { id: 1, contact_name: "Theo", identifier: "+14155550101", is_group: false, last_message_at: firstAt }
  await texts.step({ step: "start" })
  await texts.step({ step: "list", conversations: [chat1] })
  await texts.step({ step: "messages", chats: [{ id: 1, messages: [{ id: 10, created_at: firstAt, is_from_me: false, text: "Intake form?" }] }] })
  await new Promise((resolve) => setTimeout(resolve, 25))
  assert.equal(saved.length, 1)
  assert.equal(saved[0].placeID, "yoga")

  // Archive Harbor Yoga, then Theo texts again.
  activePlaces = [{ id: "home", title: "Everything", primary: true }]
  const chat2 = { ...chat1, last_message_at: nextAt }
  assert.deepEqual((await texts.step({ step: "list", conversations: [chat2] })).read, [1])
  await texts.step({ step: "messages", chats: [{ id: 1, messages: [
    { id: 10, created_at: firstAt, is_from_me: false, text: "Intake form?" },
    { id: 11, created_at: nextAt, is_from_me: false, text: "Coffee Friday?" },
  ] }] })
  await new Promise((resolve) => setTimeout(resolve, 25))
  assert.equal(asked, 2)
  assert.equal(saved.length, 2)
  assert.equal(saved[1].placeID, "home")
  assert.notEqual(saved[1].key, saved[0].key)
  assert.equal(pushes.length, 2)
  assert.equal(pushes[1].sessionID, "home")
  // Ledger advanced, so the next tick does not re-select the chat or loop model calls.
  assert.deepEqual((await texts.step({ step: "list", conversations: [chat2] })).read, [])
})

test("the brief gets the texts no look has seen, only what is still unanswered, and never a code", async () => {
  const now = Date.now(), at = (minutes) => new Date(now - minutes * 60_000).toISOString()
  const chat = (id, minutes, more = {}) => ({ id, identifier: `+1555000000${id}`, contact_name: `Person ${id}`, is_group: false, last_message_at: at(minutes), ...more })
  const seen = chat(2, 90)
  const texts = startTexts({ storage: { get: async () => ({ chats: { 2: { at: seen.last_message_at } } }) } }, { active: async () => null })
  const conversations = [chat(1, 5), seen, chat(3, 60, { is_group: true }), chat(4, 30 * 60), chat(5, 40), chat(6, 50)]
  assert.deepEqual(await texts.unseen(conversations), [1, 5, 6])
  const message = (id, minutes, text, is_from_me = false) => ({ id, created_at: at(minutes), text, is_from_me })
  assert.deepEqual(await texts.summary([
    { id: 1, messages: [message(3, 5, "And bring\nthe forms?"), message(2, 6, "Can you come at 9?"), message(1, 80, "Thanks", true), message(0, 90, "Old question?")] },
    { id: 5, messages: [message(1, 50, "Dinner?"), message(2, 40, "Yes", true)] },
    { id: 6, messages: [message(1, 50, "Your verification code is 482913")] },
    { id: 9, messages: [message(1, 1, "Not listed")] },
  ]), [{ name: "Person 1", at: at(5), text: "Can you come at 9? / And bring the forms?" }])
  assert.deepEqual(await texts.summary(undefined), [])
  assert.deepEqual(await texts.unseen("odd"), [])
})
