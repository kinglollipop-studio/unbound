// How a reply shows a next step as a button. When to offer one is the coordinator plugin's rule.
const OFTEN = 'When your reply finishes something or gives your view of something the owner sent, close with the one step you would take next and can take with what you have, asked so that a "yes" is enough.'
const RARELY = "The owner wants few suggestions. End without offering a next step. The only exception is a step that they have asked for several times in this chat after the same kind of work."
const HOW = [
  'Add it after a blank line as one <quick_action kind="chat" label="…">…</quick_action> with identical plain text the owner could send now.',
  'Use kind="task" with a short title and full task text for review. When asking the owner to choose between real alternatives, put the options on separate quick_action lines (maximum three).',
  "A button is never filler, never something only the owner can supply and never a text with a gap to fill in. No offer after a goodnight, a refusal or a small job that is complete in itself. Never act on an offer without acceptance.",
].join(" ")

const rows = (value) => Array.isArray(value) ? value : Array.isArray(value?.data) ? value.data : []

function isChannel(session) {
  const sidebar = session?.metadata?.["unbound.sidebar"]
  return Boolean(sidebar) && session.parentID == null && session.fork == null && session.time?.archived == null &&
    ((typeof sidebar.icon === "string" && sidebar.icon.length > 0) || (typeof sidebar.color === "string" && sidebar.color.length > 0) ||
      typeof sidebar.primary === "boolean" || typeof sidebar.pinned === "boolean" || Number.isInteger(sidebar.order))
}

/** What the app sent with the owner's newest message, or null without one. Messages from other agents carry their sender. */
const ownerInput = (history) => history.findLast((message) => message.type === "user" && !message.metadata?.["unbound.from"])
export const ownerMarks = (history) => ownerInput(history)?.metadata ?? null

export async function registerQuickActionContext(ctx) {
  // A settings save recreates this plugin. After compaction there may be
  // no owner message in context, so remember only the preference, not metadata.
  const latest = new Map()

  async function preference(sessionID, history) {
    const key = `quick-action:${sessionID}`
    const owner = ownerInput(history)
    const previous = latest.get(sessionID)
    if (!owner && !previous) {
      const saved = await ctx.storage?.get(key).catch(() => undefined)
      if (saved === "often" || saved === "few" || saved === "off") latest.set(sessionID, { mode: saved })
      return latest.get(sessionID)?.mode
    }
    const marks = owner?.metadata
    const mode = !owner ? previous.mode : marks?.["unbound.quickAction"] !== true ? "off"
      : marks["unbound.moreProactive"] === true ? "often" : "few"
    if (previous?.mode !== mode || previous.pending) {
      const entry = { mode, pending: true }
      latest.set(sessionID, entry)
      try {
        await ctx.storage?.set(key, mode)
        entry.pending = false
      } catch { /* Keep applying the preference and retry the save next step. */ }
    }
    return mode
  }

  async function apply(event, summarizing) {
    // Design references and late memory use the user role without a native
    // message ID. They supplement the input; they don't replace it.
    const input = event.messages.findLast((message) => message.role === "user" && (summarizing || message.id))
    if (!input) return
    const session = await ctx.session.get({ sessionID: event.sessionID }).catch(() => undefined)
    if (session?.id !== event.sessionID || !isChannel(session)) return

    // The model context maps native synthetic input, such as a worker's report, to the user role.
    const history = rows(await ctx.session.context({ sessionID: event.sessionID }).catch(() => undefined))
    // Immediately after compaction, the checkpoint can be the only input.
    // Keep the owner's preference there too, or the next worker return changes the system prefix.
    if (!summarizing && !history.some((message) => message.id === input.id && (["user", "synthetic"].includes(message.type)
      || (message.type === "compaction" && message.status === "completed")))) return
    const mode = await preference(event.sessionID, history)
    if (mode !== "often" && mode !== "few") return
    const text = `${mode === "often" ? OFTEN : RARELY} ${HOW}`
    event.system.push({ type: "text", text })
    // OpenCode's Claude provider copies the instructions before plugins run, so its copy needs the text too.
    if (typeof event.options?.claudeCodeInstructions === "string") event.options.claudeCodeInstructions += `\n\n${text}`
  }

  // Summary requests end in OpenCode's own prompt, not a native input ID.
  await ctx.session.hook("compaction", (event) => apply(event, true))
  await ctx.session.hook("context", (event) => apply(event, false))
}
