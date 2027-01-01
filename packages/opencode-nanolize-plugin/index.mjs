import { readFile } from "node:fs/promises"
import { fileURLToPath } from "node:url"

const skills = [
  {
    id: "nano-code2video",
    description: "Create procedural video, animation, shaders, or synchronized audiovisual work from code.",
    scope: "Follow existing project instructions and the requested deliverables. Use the browser capture asset only for trusted local scenes in an isolated render environment.",
  },
  {
    id: "nano-coding",
    description: "Build lightweight software or simplify existing code when the user asks for a lean implementation or refactor.",
    scope: "Apply this guidance only to the current lean coding task. Follow the project's architecture, instructions, and verification requirements.",
  },
]

export default {
  id: "unbound.nanolize",
  async setup(ctx) {
    const entries = await Promise.all(skills.map(async ({ id, description, scope }) => {
      const path = fileURLToPath(new URL("./skills/" + id + "/SKILL.md", import.meta.url))
      const source = await readFile(path, "utf8")
      const body = source.replace(/^---\n[\s\S]*?\n---\n/, "").trimStart()
      return { id, name: id, description, path, content: scope + "\n\n" + body }
    }))
    await ctx.skill.transform((editor) => {
      for (const skill of entries) {
        if (!editor.get(skill.id)) editor.add(skill)
      }
    })
  },
}
