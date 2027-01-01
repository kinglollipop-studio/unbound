import { alertTail, cleanAlertParts, failedWorkerWake, glanceReplies, isPreviewRule, noWrittenAnswer } from "./alert-preview.mjs"

// Which replies are worth an alert: an answer to the owner, or the end of a whole piece of work. The rest is work going on.
import { lookAheadWake, prioritizesReply, protectsReply, quietExample, quietPrefixParts, quietSuffix, routineLookAhead } from "./quiet-suffix.mjs"

const FROM = "unbound.from"
const REACTION = "unbound.reaction"
const SKIPPED_QUESTION = "The user skipped this question. Carry on without an answer where you can, and don't take it as a yes."
const REPEAT_MS = 12 * 60 * 60_000

const at = (message) => message.time?.created ?? 0
const source = (message) => message.metadata?.source
const answered = (message) => source(message) === "unbound-reaction" && message.metadata[REACTION]?.answer === true
const markedOwner = (message) => message.metadata?.["unbound.owner"] === true || message.metadata?.["unbound.quickAction"] === true
const owner = (message) => (message.type === "user" && (markedOwner(message) ||
  (!message.metadata?.[FROM] && !message.metadata?.sessionOrigin))) ||
  (message.type === "synthetic" && markedOwner(message)) || answered(message)
const agent = (message) => message.type === "user" && !owner(message)
const cause = (message) => message.type === "user" || message.type === "synthetic"
// Answering a question card doesn't start a turn. The reply after it is still an answer.
const resolvedQuestion = (part) => part?.type === "tool" && part.name === "question" && (part.state?.status === "completed" ||
  (part.state?.status === "error" && part.state.error?.message === SKIPPED_QUESTION))
const card = (message) => message.type === "assistant" && (message.content ?? []).some(resolvedQuestion)
// Notes that come along with a message and say nothing about why the turn ran.
const aside = (message) => message.type === "synthetic" && [undefined, "unbound-notes", "unbound-reaction"].includes(source(message))

// What a coordinator writes when a turn only moved work along. The app shows nothing for it.
const QUIET = "<quiet>No update.</quiet>"
const WRAPPED = /^<quiet>((?:(?!<\/?quiet>)[\s\S])*)<\/quiet>$/i
export const unavailableReply = noWrittenAnswer
export const questionReply = "The conversation asked a question."
export const legacyMissing = (text) => text === "No visible reply" ||
  text === "Open the conversation to check for a visible reply."
export const canonicalBody = (text) => text?.trim() === QUIET
const wrapped = (text) => typeof text === "string" ? WRAPPED.exec(text.trim())?.[1] : undefined
const textParts = (message) => message.type === "assistant"
  ? (message.content ?? []).filter((part) => part.type === "text").map((part) => part.text)
  : []
const thought = (message) => message.model?.providerID === "claude-agent" && message.content?.some(({ type }) => type === "tool")

/** A wrapper may span adjacent text parts, but never a tool, reasoning or a visible code example. */
function replyParts(message) {
  if (!message || message.type !== "assistant" || thought(message)) return []
  const example = quietExample(message)
  if (example) return [example]
  const parts = [], run = []
  const finish = () => {
    const joined = run.join("").trim()
    if (run.length > 1 && wrapped(joined) !== undefined && run.every((text) => wrapped(text) === undefined)) {
      parts.push(joined)
    } else {
      let fence, code = []
      for (const text of run) {
        const inside = !!fence
        for (const line of text.split("\n")) {
          const mark = /^ {0,3}(`{3,}|~{3,})(.*)$/.exec(line)
          if (!mark) continue
          if (!fence) fence = mark[1]
          else if (mark[1].startsWith(fence) && !mark[2].trim()) fence = undefined
        }
        if (inside || fence) code.push(text)
        else if (text.trim()) parts.push(text.trim())
        if (!fence && code.length) {
          parts.push(code.join("\n").trim())
          code = []
        }
      }
      if (code.length) parts.push(code.join("\n").trim())
    }
    run.length = 0
  }
  for (const part of message.content ?? []) {
    if (part.type === "text") run.push(part.text)
    else finish()
  }
  finish()
  return parts
}
export const plainQuiet = (text) => wrapped(text)?.trim()
const visibleText = (message) => replyParts(message).filter((text) => !canonicalBody(text)).map((text) => plainQuiet(text) ?? text).filter(Boolean).join("\n")
const literalText = (message) => thought(message) ? "" : textParts(message).join("\n").trim()
const hasQuiet = (turn) => turn.messages.some((message) => replyParts(message).some((text) => wrapped(text) !== undefined))
export const canonicalOnly = (messages) => {
  const parts = messages.flatMap(replyParts)
  return parts.length > 0 && parts.every(canonicalBody)
}
export function wrappedBody(messages, body) {
  if (typeof body !== "string" || wrapped(body) === undefined) return
  const text = body.trim()
  // A formatter can turn a visible code example into the exact spelling of a quiet part.
  const message = messages.findLast((message) => replyParts(message).some((part) => part.includes(text)))
  const matches = replyParts(message).filter((part) => part.includes(text))
  if (matches.includes(text) && matches.every((part) => wrapped(part) !== undefined)) return "wrapped"
  if (matches.length) return "literal"
}

const nativeTail = (text) => alertTail(text, 500)
// Older clients treat 500 characters as an unexamined stock excerpt and may discard
// everything through a literal closing tag. Our preview has already been repaired.
export const repairedTail = (text) => alertTail(text, 499)
const alertWords = (message, quietLines) => {
  const text = cleanAlertParts(message?.content, { hideCanonical: quietLines }).trim()
  return isPreviewRule(text) ? "" : text
}
const afterOwner = (messages) => messages.slice(messages.findLastIndex(owner) + 1)

/** Stock clips the combined text from the end. Rebuild a matching excerpt only from complete, visible parts. */
export function nativeVisiblePreview(message, preview, closing, quietLines) {
  const raw = message && textParts(message).join("\n").trim()
  if (!message || preview !== nativeTail(raw)) return
  const hasWrapper = quietLines && replyParts(closing).some((text) => wrapped(text) !== undefined)
  const safe = closing && (!thought(closing) || closing === message && !hasWrapper) ? alertWords(closing, quietLines) : ""
  // Only the transcript's projection can prove an empty reply. A repaired preview with
  // no printable words must still take the same delivery path as the native preview.
  const empty = !closing || ((closing !== message || hasWrapper) &&
    !(quietLines ? visibleText(closing) : literalText(closing)))
  const text = repairedTail(safe || (empty ? "" : noWrittenAnswer))
  return { text, changed: closing !== message || hasWrapper || text !== preview, empty }
}

/** The visible reply in a turn that also contains hidden text. */
export function mixedReply(turn) {
  // Anything before the latest owner input answers an earlier request, not this quiet ending.
  const scoped = { ...turn, original: turn.messages, messages: afterOwner(closingMessages(turn, true)) }
  return hasQuiet(scoped) ? replyOf(scoped, visibleText) : undefined
}

export const visibleReply = (turn) => replyOf({ ...turn, original: turn.messages, messages: afterOwner(closingMessages(turn, true)) }, visibleText)
export const askedQuestion = (turn) => turn.messages.some(card)

export function openingReply(turn, quietLines) {
  return previewOf(closingMessages(turn, quietLines), quietLines, turn.messages)
}

function previewOf(messages, quietLines, original = messages) {
  const hidden = new Set(original.filter(thought).map(({ id }) => id))
  const scoped = afterOwner(messages).filter((message) => !hidden.has(message.id))
  const news = scoped.slice(scoped.findLastIndex(prioritizesReply) + 1)
  const options = { hideCanonical: quietLines, protectedFailure: scoped.some(failedWorkerWake) }
  return glanceReplies(news, options) || glanceReplies(scoped, options)
}

/** A chat's turns, oldest first. Each ends with OpenCode's "idle" message. A turn still running isn't one yet. */
export function turnsOf(messages) {
  const turns = []
  let current = []
  let priorIdleID
  for (const message of messages) {
    if (message.type !== "idle") { current.push(message); continue }
    if (current.length) turns.push({ messages: current, idle: at(message), idleID: message.id, priorIdleID, outcome: message.outcome })
    priorIdleID = message.id
    current = []
  }
  return turns
}

const background = (message) => message.type === "synthetic" && ["subagent", "shell", "codemode", "automation"].includes(source(message))
const ledgerCheck = (message) => source(message) === "unbound-ledger" && message.metadata?.check === true
const workingSource = (message) => background(message) || (message.type === "synthetic" &&
  (["unbound-check", "unbound-finish", "unbound-updates"].includes(source(message)) || ledgerCheck(message)))
const workingAside = (message) => message.type === "synthetic" && (["unbound-movement", "unbound-wrap-up",
  "unbound-notes", "unbound-reaction", "unbound-earlier", "unbound-result-return"].includes(source(message)) ||
  (source(message) === "unbound-ledger" && !ledgerCheck(message)))
const nativeTool = (part) => part?.type === "tool" && typeof part.id === "string" && typeof part.name === "string"
const executedTool = (part) => nativeTool(part) && (["running", "completed"].includes(part.state?.status) ||
  (part.state?.status === "error" && Number.isInteger(part.time?.ran)))

function handoff(message) {
  if (!agent(message)) return false
  const from = message.metadata?.[FROM]
  const nativeID = message.metadata?.sessionOrigin?.sessionID
  if (from == null) return typeof nativeID === "string" && nativeID.length > 0
  return from.kind === "agent" && typeof from.sessionID === "string" && from.sessionID.length > 0 &&
    (typeof nativeID !== "string" || nativeID === from.sessionID)
}

// Keep prose belonging to a handoff the app presents as its own message.
// Attachments, quoted/pasted material and task briefs aren't plain handoffs.
function plainHandoff({ text, files, content, metadata }) {
  return typeof text === "string" && !!text.trim() && !files?.length && !content?.length &&
    !metadata?.["unbound.pastes"]?.length && !metadata?.["unbound.replyTo"] && !metadata?.["unbound.comments"] &&
    !text.startsWith("You are a subagent spawned by another session.") &&
    !text.startsWith("The owner pressed Start on this suggestion")
}

const handoffAside = (message) => aside(message) ||
  (message.type === "synthetic" && ["unbound-updates", "unbound-movement"].includes(source(message)))
function handoffOnly({ messages }) {
  const inputs = messages.filter((message) => cause(message) && !handoffAside(message))
  return inputs.length > 0 && inputs.every((message) => {
    if (!handoff(message)) return false
    const id = message.metadata.sessionOrigin?.sessionID ?? message.metadata[FROM]?.sessionID
    return typeof id === "string" && /^ses_[A-Za-z0-9_-]+$/.test(id)
  })
}

/** Only stand-alone chats whose retained history proves an agent opened them, without owner participation. */
export function agentOnlyChat(session, messages) {
  // Match the app's sidebar placement, not its title or directory. The
  // project flag also covers project metadata saved before other styling.
  const sidebar = session.metadata?.["unbound.sidebar"]
  if (session.parentID != null || session.fork != null ||
      [sidebar?.primary, sidebar?.project, sidebar?.pinned].some((value) => typeof value === "boolean") ||
      [sidebar?.icon, sidebar?.color].some((value) => typeof value === "string" && value.length > 0) ||
      Number.isInteger(sidebar?.order)) return false
  const first = messages.find((message) => !handoffAside(message) && !workingAside(message))
  return !!first && handoffOnly({ messages: [first] }) && !messages.some((message) =>
    message.type === "compaction" || owner(message) || card(message) ||
    (message.type === "synthetic" && source(message) === "unbound-reaction"))
}

export function ordinarySuccess(turn) {
  return turn.outcome === "succeeded" && !turn.messages.some((message) =>
    source(message) === "automation" || protectsReply(message) || (message.type === "assistant" && message.error))
}

const settledTool = (state) => ["completed", "error", "interrupted"].includes(state?.status)
function needsOwnerAttention(part) {
  if (part.type === "text" || part.type === "reasoning") return false
  if (part.type !== "tool" || !settledTool(part.state)) return true
  const { state } = part
  const visible = (name, call) => {
    name = name?.replace(/^opencode[._]/, "")
    return ["question", "fill_password", "connect_1password"].includes(name) ||
      (["artifact_create", "artifact_update"].includes(name) && call.status === "completed")
  }
  const calls = part.name === "execute" && Array.isArray(state.metadata?.toolCalls) ? state.metadata.toolCalls : []
  return visible(part.name, state) || calls.some((call) => !settledTool(call) || visible(call.tool, call)) ||
    (state.content ?? []).some(({ type, mime }) => type === "file" &&
      !(part.name === "artifact_look" && state.status === "completed" && /^image\//.test(mime ?? "")))
}

const noOwnerWork = (message) => message.type !== "compaction" && !owner(message) && !card(message) &&
  (message.type !== "assistant" || (!message.error && !message.retry && !(message.content ?? []).some(needsOwnerAttention)))

export function terminalQuietSuffix(turn) {
  if (!turn) return
  const reply = turn.messages.findLast((message) => message.type === "assistant")
  const suffix = quietSuffix(reply)
  if (!suffix) return
  const protect = turn.messages.some(protectsReply)
  const inputs = turn.messages.filter((message) => cause(message) && !handoffAside(message) &&
    !workingAside(message) && !ledgerCheck(message))
  const fold = !protect && turn.outcome === "succeeded" && !!turn.priorIdleID &&
    inputs.length > 0 && turn.messages.indexOf(inputs[0]) < turn.messages.findIndex((message) => message.type === "assistant") &&
    inputs.every((message) => background(message) || (handoff(message) &&
      /^ses_[A-Za-z0-9_-]+$/.test(message.metadata.sessionOrigin?.sessionID ?? message.metadata[FROM]?.sessionID))) &&
    turn.messages.every(noOwnerWork)
  return { ...suffix, reply, fold }
}

export function silentHandoff(turn) {
  return turn.outcome === "succeeded" && handoffOnly(turn) && turn.messages.every(noOwnerWork) && !visibleReply(turn)
}

/** A proved tool only folds earlier prose in its own step. Steering cannot undo a fold already made. */
export function closingMessages(turn, suffixes = false) {
  const { messages, priorIdleID, idleID } = turn
  const suffix = suffixes && terminalQuietSuffix(turn)
  const finish = (visible) => {
    if (!suffix) return visible
    return visible.map((message) => message === suffix.reply
      ? { ...message, content: suffix.fold ? [{ type: "text", text: QUIET }] : quietPrefixParts(message, suffix.prefix) }
      : message)
  }
  if (!priorIdleID || !idleID) return finish(messages)
  let origin, projected, protectedStep, ownerNote
  for (const [i, message] of messages.entries()) {
    if (message.type === "compaction" || answered(message)) break
    if (suffixes) {
      if (protectsReply(message)) {
        protectedStep = true
        ownerNote ||= message.metadata.source !== "subagent"
      } else if (background(message) || message.type === "user") protectedStep = ownerNote
    }
    if (message.type === "user") {
      if (handoff(message) && plainHandoff(message)) origin = "internal"
      else if (source(message) === "unbound-check" && !markedOwner(message)) origin ??= "internal"
      else break
    } else if (message.type === "synthetic" && !origin) {
      // Ambiguous preliminary input cannot be turned into proof by a later synthetic wake.
      if (workingSource(message)) origin = "internal"
      else if (!workingAside(message)) origin = "ambiguous"
    } else if (message.type === "assistant") {
      // A wake arriving after the reply began cannot establish the turn's origin.
      if (origin !== "internal") break
      const parts = message.content ?? []
      const question = parts.findIndex(resolvedQuestion)
      const tool = question >= 0 ? question : parts.findLastIndex(executedTool)
      if (!protectedStep && tool > 0 && parts.slice(0, tool).some((part) => part.type === "text" && part.text.trim())) {
        projected ??= messages.slice()
        projected[i] = { ...message, content: parts.slice(tool + 1) }
      }
      if (ownerNote && message.finish === "stop" && visibleText(message)) ownerNote = false
      if (question >= 0) break
    }
  }
  return finish(projected ?? messages)
}

export function confirmedQuiet(turn) {
  if (!turn.priorIdleID || !turn.idleID || turn.outcome !== "succeeded") return false
  const suffix = terminalQuietSuffix(turn)
  const first = turn.messages.find(cause)
  const messages = closingMessages(turn, true)
  const folded = messages !== turn.messages
  const crossSession = handoffOnly(turn)
  const lookAhead = routineLookAhead(turn.messages)
  const internalCause = folded
    ? (message) => handoff(message) || workingSource(message) || workingAside(message)
    : (message) => crossSession || background(message) || aside(message)
  // Folding can precede steering or a card answer; neither is a quiet background turn.
  // Inspect the original tool results so the projection cannot hide an owner-facing action.
  return (suffix?.fold || folded || crossSession || (first !== undefined && background(first)) || lookAhead) &&
    turn.messages.every((message) => noOwnerWork(message) && (!cause(message) || internalCause(message)
      || (lookAhead && (lookAheadWake(message) || workingAside(message))))) &&
    canonicalOnly(messages) &&
    messages.findLast((message) => message.type === "assistant")?.finish === "stop"
}

/** A schedule that already ran in the last hours is a routine check. A reminder, or something once a day, isn't. */
function routine(message, earlier) {
  const id = message.metadata.automation?.id
  return id !== undefined && earlier.some((one) => source(one) === "automation" && one.metadata.automation?.id === id && at(one) > at(message) - REPEAT_MS)
}

/**
 * "answer": tell the owner now. "end": tell them if this was the end of the work.
 * "silent": nothing for the owner. undefined: can't tell.
 */
export function kindOf(turns, index, quietLines = false) {
  const turn = turns[index], { messages } = turn
  if (quietLines && confirmedQuiet(turn)) return "silent"
  if (messages.some(owner) || messages.some(card)) return "answer"
  // A reminder to reply to another agent still uses the ordinary end-of-work grouping.
  if (quietLines && messages.some(prioritizesReply) && visibleReply(turn)) return "answer"
  const causes = messages.filter(cause)
  // Compaction can cut the start of a turn away, and with it what the owner wrote.
  if (!causes.length || messages[0].type === "compaction") return undefined
  if (quietLines && handoffOnly(turn) && replyOf({ ...turn, messages: closingMessages(turn, true) }, visibleText)) return "end"
  const earlier = turns.slice(0, index).flatMap((turn) => turn.messages)
  const scheduled = causes.filter((one) => source(one) === "automation")
  if (scheduled.some((one) => !routine(one, earlier))) return "answer"
  const real = causes.filter((one) => !aside(one))
  return real.length && real.every((one) => agent(one) || scheduled.includes(one)) ? "silent" : "end"
}

const worthTelling = (turns, index) => ["answer", "end"].includes(kindOf(turns, index))

/** A late coordinator push has no message ID. Quiet-only successes don't replace the last reply. */
export function beforeQuiet(turns, body) {
  let index = turns.length - 1
  while (index >= 0 && confirmedQuiet(turns[index])) index--
  if (index < 0 || index === turns.length - 1 || turns[index].outcome !== "succeeded" || !worthTelling(turns, index)) return
  const turn = turns[index]
  // Older coordinators send the quiet text from the mixed turn, not the visible reply.
  if (canonicalBody(body) && wrappedBody(turn.messages, body) !== "wrapped") return
  const reply = replyOf({ ...turn, original: turn.messages, messages: afterOwner(closingMessages(turn, true)) }, visibleText)
  if (reply) return { ...reply, idle: turn.idle }
}

/**
 * The reply the owner hasn't seen, if another agent's message has since taken its alert off the phone.
 * Without this, that answer would never be announced again.
 */
export function wiped(turns, index, seen, quietLines = false) {
  let removed = turns[index].messages.some(agent)
  for (let i = index - 1; i >= 0 && turns[i].idle > seen; i--) {
    if (turns[i].outcome !== "interrupted" && kindOf(turns, i, quietLines) !== "silent") {
      return removed ? replyOf({ ...turns[i], original: turns[i].messages, messages: closingMessages(turns[i], quietLines) }, quietLines ? visibleText : literalText) : undefined
    }
    removed ||= turns[i].messages.some(agent)
  }
}

function replyOf(turn, words) {
  const said = turn.messages.findLast((message) => words(message))
  return said && {
    text: repairedTail(alertWords(said, words === visibleText) || noWrittenAnswer),
    messageID: said.id, idleMessageID: turn.idleID,
    get opening() { return previewOf(turn.messages, words === visibleText, turn.original) },
  }
}
