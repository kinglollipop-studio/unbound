// Reads made-up changes on a real model:  node checks-check.mjs '<command that takes the prompt on stdin and prints the answer>'
import { execSync } from "node:child_process"
import cases from "./checks-cases.mjs"
import { changePrompt, readVerdict } from "./checks.mjs"

let right = 0
for (const item of cases) {
  const answer = execSync(process.argv[2], { input: changePrompt(item), encoding: "utf8" })
  const verdict = readVerdict(answer)
  if (verdict?.matters === item.matters) right++
  else console.log("WRONG", item.source, JSON.stringify(item.change.slice(0, 80)), answer.trim().slice(0, 200))
  if (verdict?.matters) console.log("  ", verdict.summary)
}
console.log(`${right} of ${cases.length} right`)
