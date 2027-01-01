import assert from "node:assert/strict"
import test from "node:test"
import { mergeSettings, DEFAULTS, isQuiet } from "./background.mjs"
import { startTexts, TEXTS_INBOX_CODE } from "./texts.mjs"
import { saveSuggestions } from "./suggestions.mjs"

const inbox = { sessionID: "ses_inbox", ownerName: "Drew", includeUnknown: true, excludeDirectChatIDs: [70] }

function fixture(initial = inbox) {
  const at = (min = 15) => new Date(Date.now() - min * 60_000).toISOString()
  const chat = (id, text, more = {}, history = {}) => ({
    row: { id, identifier: `+12025550${String(id).padStart(3, "0")}`, last_message_at: at(), ...more },
    page: { id, messages: [{ id: id * 100, text, created_at: at(), ...history }] },
  })
  const chats = [
    chat(1, "Hi, Drew. It's Kai. Can you pick up the keys tomorrow?"),
    chat(2, "Your verification code is 482913"),
    chat(3, "Liked “Lunch?”"),
    chat(4, "Claim your crypto reward at reward.example!"),
    chat(5, "Drew, can you bring dessert on Friday?", { is_group: true, display_name: "Family" }, { sender_name: "Parent" }),
    chat(6, "Hey everybody, I'm bringing dessert!", { is_group: true }, { sender_name: "Parent" }),
    chat(70, "Can you pick me up?", { contact_name: "Parent" }),
    chat(7, "Text STOP to unsubscribe from delivery updates."),
    chat(8, "Your code is 4219", { identifier: "12345" }),
  ]
  const storage = new Map(), saved = new Map(), pushes = [], prompts = []
  const settings = { ...DEFAULTS, textsOn: true, timeZone: "America/New_York", textsInbox: initial }
  let now = new Date("2026-12-29T19:00:00Z"), afterDraft, answerOverride, inboxAvailable = true, listed = true
  const modelAnswer = (title, why) => JSON.stringify({ needed: true, title, why, project: "Garden",
    steps: ["Reply", "Note Friday if confirmed"], kinds: ["reply", "calendar"], reply: "[Sure! / Sorry, not this time.]" })
  const build = () => startTexts({
    storage: { get: async (key) => structuredClone(storage.get(key)), set: async (key, value) => storage.set(key, structuredClone(value)) },
    experimental: { push: { send: async (note) => pushes.push(note), clear: async () => {} } },
  }, {
    active: async () => !isQuiet(settings, now) ? settings : null,
    models: { choose: async (_, __, options) => {
      assert.equal(Boolean(options?.fallbackOnTimeout), Boolean(settings.textsInbox?.sessionID))
      return { model: "fake/model", local: true }
    }, ask: async (_, prompt, __, options) => {
      assert.equal(Boolean(options?.fallbackOnTimeout), Boolean(settings.textsInbox?.sessionID))
      prompts.push(prompt)
      const result = prompt.includes("pick up the keys") ? modelAnswer("Answer Kai", "Kai asked about tomorrow.")
        : prompt.includes("can you bring dessert") ? modelAnswer("Answer the family group", "Parent asked you to bring dessert on Friday.")
        : '{"needed":false}'
      afterDraft?.()
      return answerOverride === undefined ? result : answerOverride
    } },
    channels: async () => [
      { id: "ses_home", title: "Everything", primary: true },
      ...(inboxAvailable ? [{ id: "ses_inbox", title: "assistant" }] : []),
      { id: "ses_garden", title: "Garden" },
    ],
    suggestions: {
      status: async (id, key) => { const card = saved.get(`${id}:${key}`); return card ? card.status ?? "open" : null },
      save: async (id, [card]) => { saved.set(`${id}:${card.key}`, { id, ...card }); return 1 },
      remove: async (id, key) => saved.delete(`${id}:${key}`),
    },
  })
  async function run(texts) {
    const { go, verify = [] } = await texts.step({ step: "start" })
    if (!go) return
    for (const id of verify) {
      const item = chats.find((item) => item.page.id === id)
      await texts.step({ step: "confirm", chats: [item.page] })
    }
    const { read } = await texts.step({ step: "list", conversations: listed ? chats.map(({ row }) => row) : [] })
    await texts.step({ step: "messages", chats: chats.filter(({ row }) => read.includes(row.id)).map(({ page }) => page) })
    await new Promise(setImmediate)
  }
  return { at, chats, storage, saved, pushes, prompts, settings, build, run, clock: (time) => { now = new Date(time) },
    onDraft: (fn) => { afterDraft = fn }, answer: (answer) => { answerOverride = answer }, inboxAvailable: (available) => { inboxAvailable = available },
    listed: (visible) => { listed = visible },
  }
}

test("the text inbox is optional and clearing it restores the old settings", () => {
  assert.deepEqual(DEFAULTS.textsInbox, {})
  const on = mergeSettings(DEFAULTS, { textsInbox: inbox })
  assert.deepEqual(on.textsInbox, inbox)
  assert.deepEqual(mergeSettings(on, { textsInbox: {} }).textsInbox, {})
  assert.throws(() => mergeSettings(DEFAULTS, { textsInbox: { ...inbox, excludeDirectChatIDs: [0] } }), /invalid_setting:textsInbox/)
})

test("only personal requests reach the chosen inbox, with draft replies and no project fallback", async () => {
  const f = fixture(), texts = f.build()
  await f.run(texts)
  await f.run(texts)
  const cards = [...f.saved.values()].sort((a, b) => a.title.localeCompare(b.title))
  assert.deepEqual(cards.map(({ id, title }) => [id, title]), [["ses_inbox", "Answer Kai"], ["ses_inbox", "Answer the family group"]])
  assert.ok(cards.every(({ notes }) => notes.some((line) => line === "Draft reply 1: Sure!") && notes.some((line) => line === "Draft reply 2: Sorry, not this time.")))
  assert.deepEqual(f.pushes.map(({ sessionID }) => sessionID), ["ses_inbox", "ses_inbox"])
  assert.ok(f.prompts.some((prompt) => prompt.includes("Claim your crypto reward")))
  assert.ok(f.prompts.some((prompt) => prompt.includes("I'm bringing dessert")))
  assert.ok(f.prompts.some((prompt) => prompt.includes("Parent") && prompt.includes("can you bring dessert")))
  assert.ok(f.prompts.every((prompt) => !/482913|Liked|pick me up|\+1202|unsubscribe|4219/.test(prompt)))
  await f.run(f.build())
  assert.equal(f.saved.size, 2)
  assert.equal(f.pushes.length, 2)
})

test("a reply or resolution during drafting suppresses delivery", async () => {
  const f = fixture(), texts = f.build()
  f.chats.splice(1)
  f.onDraft(() => f.chats[0].page.messages.push({ id: 110, created_at: f.at(0), is_from_me: true, text: "Yes, I'll pick them up." }))
  await f.run(texts)
  await f.run(texts)
  assert.equal(f.saved.size, 0)
  assert.equal(f.pushes.length, 0)
})

test("reading a text without answering it does not invalidate the draft", async () => {
  const f = fixture(), texts = f.build()
  f.chats.splice(1)
  await f.run(texts)
  f.chats[0].page.messages[0] = { ...f.chats[0].page.messages[0], is_read: true }
  await f.run(texts)
  assert.equal(f.saved.size, 1)
})

for (const status of ["snoozed", "dismissed", "started"]) {
  test(`a genuinely new text still gets a card after the earlier card is ${status}`, async () => {
    const f = fixture(), texts = f.build()
    f.chats.splice(1)
    await f.run(texts)
    await f.run(texts)
    const [[key, card]] = f.saved
    const later = f.at(11)
    f.chats[0].row.last_message_at = later
    f.chats[0].page.messages.push({ id: 110, created_at: later, text: "Do you know what time?" })
    await f.run(texts)
    f.saved.set(key, { ...card, status })
    await f.run(texts)
    assert.deepEqual([...f.saved.values()].map(({ key }) => key), ["text-1-100", "text-1-110"])
    assert.equal(f.saved.get(key).status, status)
    assert.equal(f.pushes.length, 2)
  })
}

test("a pending text survives quiet hours over the look-back limit and a restart", async (t) => {
  const clock = new Date("2026-12-30T01:55:00Z")
  t.mock.timers.enable({ apis: ["Date"], now: +clock })
  const f = fixture(), texts = f.build()
  f.chats.splice(1)
  const old = f.at(23 * 60 + 30)
  f.chats[0].row.last_message_at = f.chats[0].page.messages[0].created_at = old
  Object.assign(f.settings, { quietOn: true, quietStart: "21:00", quietEnd: "07:00" })
  f.clock(clock)
  await f.run(texts)
  f.clock("2026-12-30T02:00:00Z")
  await f.run(texts)
  assert.equal(f.saved.size, 0)
  const after = new Date("2026-12-30T12:00:00Z")
  t.mock.timers.setTime(+after)
  f.clock(after)
  f.listed(false) // the chat has since fallen out of the bounded list of recent conversations
  const restarted = f.build()
  await f.run(restarted)
  await f.run(restarted)
  assert.equal(f.saved.size, 1)
})

test("an urgent commitment with no reply still appears", async () => {
  const f = fixture(), texts = f.build()
  f.chats.splice(1)
  f.answer('{"needed":true,"title":"Pick up Sam","why":"School closes at noon.","steps":["Pick up Sam by noon"],"urgent":true,"kinds":["task"],"reply":""}')
  await f.run(texts)
  await f.run(texts)
  const [card] = f.saved.values()
  assert.equal(card?.title, "Pick up Sam")
  assert.equal(card.importance, "high")
  assert.ok(card.notes.every((note) => !note.startsWith("Draft reply")))
})

test("invalid model output does not mark an inbox text handled", async () => {
  const f = fixture(), texts = f.build()
  f.chats.splice(1)
  f.answer("not json")
  for (let retry = 0; retry < 4; retry++) await f.run(texts)
  assert.equal(f.saved.size, 0)
  f.answer(undefined)
  await f.run(texts)
  await f.run(texts)
  assert.equal(f.saved.size, 1)
})

test("when the destination goes missing only one generic alert appears, and recovery still shows the text", async () => {
  const f = fixture()
  f.chats.splice(1)
  f.inboxAvailable(false)
  await f.run(f.build())
  await f.run(f.build())
  assert.equal(f.saved.size, 0)
  const [warning] = f.pushes
  assert.equal(f.pushes.length, 1)
  assert.equal(warning.sessionID, "ses_home")
  assert.match(warning.title, /inbox unavailable/i)
  assert.doesNotMatch(warning.title + warning.body, /Kai|keys|\+1202/)
  f.inboxAvailable(true)
  const recovered = f.build()
  await f.run(recovered)
  await f.run(recovered)
  assert.equal([...f.saved.values()][0]?.id, "ses_inbox")
})

test("a gate code in a known person's actionable text reaches the model", async () => {
  const f = fixture(), texts = f.build()
  f.chats.splice(1)
  f.chats[0].row.contact_name = "Tess"
  f.chats[0].page.messages[0].text = "Your code is 4821 for the gate, can you be there at 6?"
  await f.run(texts)
  assert.ok(f.prompts.some((prompt) => prompt.includes("can you be there at 6?")))
})

test("the inbox schedule still scans when the previous plugin does not return scan or verify", async () => {
  const steps = []
  const run = new (Object.getPrototypeOf(async function () {}).constructor)("tools", TEXTS_INBOX_CODE)
  await run({
    unbound_proactive_texts: async ({ step }) => {
      steps.push(step)
      return step === "start" ? { go: true } : step === "list" ? { read: [123] } : {}
    },
    imessage: {
      list_conversations: async () => ({ conversations: [{ id: 123 }] }),
      get_conversation: async () => ({ messages: [] }),
    },
  })
  assert.deepEqual(steps, ["start", "list", "messages"])
})

test("one failed history read does not stop the inbox schedule from reading the next conversation", async () => {
  const run = new (Object.getPrototypeOf(async function () {}).constructor)("tools", TEXTS_INBOX_CODE)
  const read = [], submitted = []
  await run({
    unbound_proactive_texts: async ({ step, chats }) => {
      if (step === "start") return { go: true, scan: true, verify: [41, 42] }
      if (step === "list") return { read: [1, 2] }
      submitted.push([step, ...chats.map(({ id }) => id)])
      return {}
    },
    imessage: {
      list_conversations: async () => ({ conversations: [] }),
      get_conversation: async ({ chat_id }) => {
        read.push(chat_id)
        if (chat_id === 41 || chat_id === 1) throw new Error("fixture conversation unavailable")
        return { messages: [] }
      },
    },
  })
  assert.deepEqual(read, [41, 42, 1, 2])
  assert.deepEqual(submitted, [["confirm", 42], ["messages", 2]])
})

test("undo discards drafts still waiting for a reread", async () => {
  const f = fixture(), texts = f.build()
  f.chats.splice(1)
  await f.run(texts)
  f.settings.textsInbox = {}
  f.chats[0].row.contact_name = "Kai"
  await f.run(texts)
  assert.deepEqual([...f.saved.values()].map(({ id }) => id), ["ses_garden"])
})

test("a pre-existing general card for the newly excluded direct thread is withdrawn", async () => {
  const f = fixture(), texts = f.build()
  const place = "ses_home", key = "text-70-7000", id = `${place}:${key}`
  f.saved.set(id, { id, key, title: "Answer Parent" })
  f.storage.set("unbound.proactive.texts", { chats: { 70: { at: f.at(), place, key, title: "Answer Parent" } } })
  await f.run(texts)
  assert.ok(!f.saved.has(id))
  assert.equal(f.pushes.length, 0)
})

test("the brief keeps known direct texts except the excluded thread; card coverage still includes its sender in a group", async () => {
  const f = fixture(), texts = f.build()
  f.chats[0].row.contact_name = "Kai"
  const rows = f.chats.map(({ row }) => row)
  const pages = f.chats.map(({ page }) => page)
  const ids = await texts.unseen(rows, inbox)
  assert.ok(ids.includes(1))
  assert.ok(!ids.includes(70) && !ids.includes(5))
  const summary = await texts.summary(pages)
  assert.ok(summary.some(({ name }) => name === "Kai"))
  assert.ok(!JSON.stringify(summary).includes("Can you pick me up?"))
  await f.run(texts)
  await f.run(texts)
  assert.ok([...f.saved.values()].some(({ title }) => title === "Answer the family group"))
  assert.deepEqual(await texts.summary(pages), [], "no text that got a card during the read remains in the brief")
})

test("quiet hours stop even an already drafted card until the window opens", async () => {
  const f = fixture(), texts = f.build()
  f.chats.splice(1)
  Object.assign(f.settings, { quietOn: true, quietStart: "21:00", quietEnd: "07:00" })
  await f.run(texts)
  f.clock("2026-12-30T02:00:00Z")
  await f.run(texts)
  assert.equal(f.saved.size, 0)
  f.clock("2026-12-30T12:00:00Z")
  await f.run(texts)
  assert.equal(f.saved.size, 1)
})

test("an account with no destination keeps known-direct project routing", async () => {
  const f = fixture({}), texts = f.build()
  f.chats[0].row.contact_name = "Kai"
  await f.run(texts)
  assert.deepEqual([...f.saved.values()].map(({ id, title }) => [id, title]), [["ses_garden", "Answer Kai"]])
})

test("five actionable text threads keep their drafts in one inbox without changing the ordinary card cap", async () => {
  const f = fixture(), texts = f.build()
  f.chats.splice(1, f.chats.length, ...[2, 3, 4, 5].map((id) => ({
    row: { id, identifier: "+12025550123", last_message_at: f.at() },
    page: { id, messages: [{ id: id * 100, text: "Can you pick up the keys?", created_at: f.at() }] },
  })))
  await f.run(texts)
  await f.run(texts)
  assert.equal(f.saved.size, 5)
  const home = { id: "ses_inbox", title: "assistant" }
  const map = {}
  const upsert = (candidate) => ({ card: map[candidate.dedupKey] ??= { ...candidate, id: candidate.dedupKey, status: "open" } })
  const drafts = [...f.saved.values()]
  saveSuggestions(map, home, drafts, upsert)
  saveSuggestions(map, home, drafts.map((draft, index) => ({ ...draft, key: `ordinary-${index}`, textInbox: false })), upsert)
  assert.equal(Object.keys(map).length, 9)
  assert.ok(drafts.every(({ key }) => map[`background:${key}`]))
})
