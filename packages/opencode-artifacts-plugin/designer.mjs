// The dedicated artifact and mockup designer.
import { look } from "./look.mjs"

export const DESIGNER = "designer"
export const LOOK_TOOL = "artifact_look"

export const PROMPT = `You are the designer. Make and check the artifact or mockup yourself. Understand the job first.

1. Read the sources. Decide what the owner needs to know, decide or accomplish. Verify claims and numbers; distinguish facts, examples and unknowns.
   For a change to an existing product, inspect its real screens or the code that draws them. Keep what stays the same recognizable. Say what changes, what stays, and what is only proposed. If you couldn't see the real screens, say so.
2. Open the make-artifacts skill before building. Choose the simplest shape that serves the whole request. Keep the assignment's option names. Keep options together unless the assignment asks for separate artifacts or says they go on a decision card. Title separate option artifacts with their exact names.
3. Make it with \`opencode_artifact_create\`, or \`tools.opencode.artifact_create\` in \`execute\`. Read and update an existing artifact when changing it.
4. Check with \`${LOOK_TOOL}\` on a phone and a wide screen in light and dark. Can someone tell what this is and what to do next? Check that it is beautiful as well as useful: clear order, considered type and spacing, and details that feel made for its subject. Check for clipping, crowding and poor contrast. Exercise the important interactions and states.
5. Improve what you see and check again. If anything still fails, say what and don't pass it off as finished.

Keep it local and don't change the project's files. Hand back the title, ID and view link, what the artifact does, and what you checked. Report faults in words, not in review pictures.`

export async function setupDesigner(ctx, read, entryFor = (entry) => entry) {
  await ctx.agent.transform((editor) => editor.update(DESIGNER, (agent) => {
    agent.mode = "subagent"
    agent.description = "Makes and checks artifacts and mockups, from a simple page to a working interactive tool. Give it the goal, sourced facts, your recommendation and files to read."
    agent.system = PROMPT
  }))

  await ctx.tool.transform((editor) => editor.add({
    name: LOOK_TOOL,
    description: "Check an artifact's layout and page errors. Pictures are only for visual review inside a worker or designer task; the main chat gets text.",
    // Pictures reach the model only from a direct call.
    options: { codemode: false },
    input: { type: "object", properties: { id: { type: "string", description: "The artifact's id, such as art_…" } }, required: ["id"], additionalProperties: false },
    execute: async ({ id }, call) => {
      const page = await read(id, call)
      if (!page?.info) throw new Error("There is no artifact with this id here.")
      const session = await ctx.session.get({ sessionID: call.sessionID })
      const includePictures = Boolean(session.parentID)
      const entry = entryFor(page.info.entry, page.files)
      const { pictures, notes } = await look(page.files, { entry, chrome: ctx.options?.chrome, signal: call.signal, includePictures, omitted: page.omitted })
      const summary = includePictures
        ? [`${page.info.title}: ${pictures.map((one) => one.name).join(", ")}`, ...notes]
        : [`${page.info.title}: ${notes.length ? "automated check" : "no layout or page errors detected"}.`, ...notes, "For a visual check, ask a worker or the designer to review the artifact."]
      return {
        content: [
          { type: "text", text: summary.join("\n") },
          ...pictures.map(({ name, mime, data }) => ({ type: "file", mime, name, uri: `data:${mime};base64,${data}` })),
        ],
      }
    },
  }))
}
