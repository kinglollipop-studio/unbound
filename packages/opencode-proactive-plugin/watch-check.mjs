// Scores a local model on the made-up cases. Asks nothing about real conversations.
//   KEY_FILE=/path/to/key node watch-check.mjs http://127.0.0.1:8002/v1 model-id [effort] [repeat]
import { readFileSync } from "node:fs"
import { decide, inspect, judgePrompt } from "./watch.mjs"
import { CASES, FRESH, NOW } from "./watch-cases.mjs"

const [base, model, effort, repeat = "3"] = process.argv.slice(2)
const key = process.env.KEY_FILE ? readFileSync(process.env.KEY_FILE, "utf8").trim() : "none"

async function ask(prompt) {
  const response = await fetch(`${base}/chat/completions`, {
    method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${key}` }, signal: AbortSignal.timeout(60_000),
    body: JSON.stringify({ model, messages: [{ role: "user", content: prompt }], ...(effort ? { reasoning_effort: effort, chat_template_kwargs: { reasoning_effort: effort } } : {}) }),
  })
  if (!response.ok) throw new Error(`HTTP ${response.status}`)
  return (await response.json()).choices[0].message.content
}

for (const [set, cases] of Object.entries({ CASES, FRESH })) {
  const total = { caught: 0, problems: 0, wakes: 0, harmless: 0, asked: 0, errors: 0 }, times = []
  for (const item of cases) for (let round = 0; round < (base ? Number(repeat) : 1); round++) {
    const finding = inspect(item.session, item.state, NOW)
    let answer = null
    if (finding && !finding.certain && base) {
      const started = Date.now()
      answer = await ask(judgePrompt(finding)).catch((error) => (total.errors++, console.log(error.message), null))
      times.push(Date.now() - started); total.asked++
    }
    const passed = Boolean(finding) && (finding.certain || ["problem", "passed"].includes(decide(finding, answer)))
    total[item.want ? "problems" : "harmless"]++
    if (passed) total[item.want ? "caught" : "wakes"]++
    if (passed !== item.want) console.log(`${item.want ? "MISSED" : "FALSE ALARM"} ${item.name}: ${finding ? String(answer ?? "no answer").slice(-40) : "not noticed"}`)
  }
  times.sort((a, b) => a - b)
  console.log(`## ${set}: caught ${total.caught}/${total.problems}, false alarms ${total.wakes}/${total.harmless}, asked ${total.asked}, errors ${total.errors}, median ${((times[times.length >> 1] ?? 0) / 1000).toFixed(1)}s, slowest ${((times.at(-1) ?? 0) / 1000).toFixed(1)}s`)
}
