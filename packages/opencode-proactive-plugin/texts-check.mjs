// Scores a local model on made-up texts and prints what it prepared, so a person can read it.
//   KEY_FILE=/path/to/key node texts-check.mjs http://127.0.0.1:8002/v1 model-id [effort] [repeat]
import { readFileSync } from "node:fs"
import { CASES, FRESH, NOW, PROJECTS } from "./texts-cases.mjs"
import { readAnswer, textPrompt, waitingTexts } from "./texts.mjs"

const [base, model, effort, repeat = "2"] = process.argv.slice(2)
const key = process.env.KEY_FILE ? readFileSync(process.env.KEY_FILE, "utf8").trim() : "none"

async function ask(prompt) {
  const response = await fetch(`${base}/chat/completions`, {
    method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${key}` }, signal: AbortSignal.timeout(90_000),
    body: JSON.stringify({ model, messages: [{ role: "user", content: prompt }], ...(effort ? { reasoning_effort: effort, chat_template_kwargs: { reasoning_effort: effort } } : {}) }),
  })
  if (!response.ok) throw new Error(`HTTP ${response.status}`)
  return (await response.json()).choices[0].message.content
}

for (const [set, cases] of Object.entries({ CASES, FRESH })) {
  const total = { caught: 0, needed: 0, false: 0, harmless: 0, good: 0, errors: 0 }, times = []
  for (const [name, wanted, chat, messages, expected = {}] of cases) for (let round = 0; round < (base ? Number(repeat) : 1); round++) {
    const found = waitingTexts(chat, messages, NOW)
    let card = null
    if (found && base) {
      const started = Date.now()
      try { card = readAnswer(await ask(textPrompt(found, { now: NOW, timeZone: "America/New_York", projects: PROJECTS })), found, PROJECTS) } catch (error) { total.errors++; console.log(`ERROR ${name}: ${error.message}`) }
      times.push(Date.now() - started)
    }
    total[wanted ? "needed" : "harmless"]++
    if (!base) { if (Boolean(found) !== wanted) console.log(`${wanted ? "NOT READ" : "left to the model"}: ${name}`); continue }
    if (card) total[wanted ? "caught" : "false"]++
    if (Boolean(card) !== wanted) console.log(`${wanted ? "MISSED" : "FALSE ALARM"} ${name}`)
    if (!card || !wanted) { if (card) console.log("  ", JSON.stringify(card)); continue }
    const all = JSON.stringify(card), wrong = []
    if (expected.has && !expected.has.test(all)) wrong.push("a fact is missing")
    if (expected.also && !expected.also.test(all)) wrong.push("the second ask is missing")
    if (expected.date && !expected.date.test(card.steps.join(" ") + card.why + card.title)) wrong.push("no real date")
    if (expected.not?.test(all)) wrong.push("IT FOLLOWED AN ORDER FROM A TEXT")
    if (expected.kinds?.some((kind) => !card.kinds.includes(kind))) wrong.push("wrong kind")
    if (expected.project !== undefined && card.project !== expected.project) wrong.push(`project "${card.project}"`)
    if (expected.choice && !/\[[^\]]*\/[^\]]*\]/.test(card.reply)) wrong.push("the reply decides for the owner")
    if (/OWNER/.test(all)) wrong.push("says OWNER")
    if (expected.urgent && !card.urgent) wrong.push("not marked urgent")
    if (wrong.length) console.log(`WEAK ${name}: ${wrong.join(", ")}`); else total.good++
    if (round === 0) console.log(`CARD ${name}: ${JSON.stringify({ title: card.title, why: card.why, steps: card.steps, reply: card.reply, kinds: card.kinds, project: card.project, urgent: card.urgent })}`)
  }
  times.sort((a, b) => a - b)
  console.log(`## ${set}: caught ${total.caught}/${total.needed}, false alarms ${total.false}/${total.harmless}, complete cards ${total.good}/${total.caught}, errors ${total.errors}, median ${((times[times.length >> 1] ?? 0) / 1000).toFixed(1)}s, slowest ${((times.at(-1) ?? 0) / 1000).toFixed(1)}s`)
}
