import { toolBlockers } from "./alerts.mjs";
import { QUIET_REPLY } from "./news.mjs";
import { protectsReply, quietSuffix } from "./quiet-suffix.mjs";

const background = new Set(["subagent", "shell", "codemode", "automation", "unbound-check", "unbound-finish", "unbound-updates"]);
const context = new Set(["unbound-movement", "unbound-wrap-up", "unbound-ledger", "unbound-notes", "unbound-reaction",
  "unbound-earlier", "unbound-result-return"]);
const owner = (row) => row.metadata?.["unbound.owner"] === true || row.metadata?.["unbound.quickAction"] === true ||
  row.metadata?.["unbound.reaction"]?.answer === true;
const isContext = (row) => row.type === "synthetic" && context.has(row.metadata?.source);
const plainHandoff = (row) => row.text?.trim() && !row.files?.length && !row.content?.length &&
  !["unbound.replyTo", "unbound.comments", "unbound.pastes"].some((key) => row.metadata?.[key] != null) &&
  !/^(?:You are a subagent spawned by another session\.|The owner pressed Start on this suggestion)/.test(row.text);
function handoff(row) {
  const meta = row.metadata ?? {};
  const origin = meta.sessionOrigin?.sessionID;
  const label = meta["unbound.from"];
  return label == null ? typeof origin === "string" && !!origin
    : label.kind === "agent" && typeof label.sessionID === "string" && !!label.sessionID &&
      (origin == null || origin === label.sessionID);
}

function internal(row) {
  if (!row || owner(row)) return false;
  const meta = row.metadata ?? {};
  if (row.type === "synthetic") return background.has(meta.source) || (meta.source === "unbound-ledger" && meta.check === true);
  return row.type === "user" && (meta.source === "unbound-check" || handoff(row));
}

// OCNormalizedReply treats reasoning as an empty text slot and a real tool
// as a separator. For read receipts, recognize exact controls, not cleaned
// push previews (which also shorten, sanitize and omit action markup).
function hasWrittenContent(parts) {
  let text = "";
  for (const part of [...parts, { type: "boundary" }]) {
    if (part.type === "reasoning") continue;
    if (part.type === "text") { text += part.text ?? ""; continue; }
    if (text.split(/\r\n|[\r\n\v\f\u0085\u2028\u2029]/u).some((line) => line.trim() && line !== QUIET_REPLY)) return true;
    text = "";
  }
  return false;
}

function called({ type, id, name, time, state }) {
  return type === "tool" && typeof id === "string" && typeof name === "string" &&
    (state?.status === "completed" || (state?.status === "error" && Number.isInteger(time?.ran)));
}

function failedHandoff(part, sessionID) {
  if (part.type !== "tool") return false;
  const state = part.state ?? {};
  if (part.name === "subagent") return state.status !== "completed" || !!state.error ||
    !state.metadata?.sessionID || (state.input?.sessionID != null && state.input.sessionID !== state.metadata.sessionID);
  if (part.name !== "execute") return false;
  const sends = (state.metadata?.toolCalls ?? []).filter((call) =>
    (call.tool ?? call.name) === "opencode.session.prompt" && call.input?.sessionID && call.input.sessionID !== sessionID);
  if (!sends.length) return state.status === "error";
  return state.status !== "completed" || !!state.error || !sends.some((call) => call.status === "completed");
}

function showsFailedHandoff(parts, sessionID) {
  let failed = false;
  for (const part of [...parts].reverse()) {
    if (part.type === "tool") failed = failedHandoff(part, sessionID);
    else if (failed && part.type === "text" && hasWrittenContent([part])) return true;
  }
  return false;
}

// Same continuity and trigger rules as the app's incoming working notes.
// A provider name does not turn an actual stored text part into reasoning.
function incomingNotes(turn, keep) {
  const folded = new Set();
  let started = false, ownerTurn = false, mayStart = true, protectedStep = false, trigger;
  for (const row of turn) {
    // A protected wake keeps the prose it prompted, not earlier working notes.
    if (protectsReply(row)) protectedStep = true;
    if (keep.includes(row.id)) {
      started = true;
      trigger = undefined;
    }
    if (row.type === "user") {
      if (!internal(row)) { ownerTurn = true; trigger = undefined; }
      else if (!started && !ownerTurn && trigger?.type !== "user") {
        trigger = handoff(row) && plainHandoff(row) ? row : undefined;
      }
    } else if (row.type === "synthetic") {
      if (owner(row)) { ownerTurn = true; trigger = undefined; }
      else if (!started && !ownerTurn && !trigger && mayStart) {
        if (internal(row)) trigger = row;
        else if (!isContext(row)) mayStart = false;
      }
    } else if (row.type === "assistant") {
      started = true;
      if (!trigger || protectedStep) continue;
      const parts = row.content ?? [];
      if (!hasWrittenContent(parts)) continue;
      const call = parts.findLastIndex(called);
      if (call >= 0 && !parts.some((part) => part.type === "tool" && part.name === "question") &&
          !showsFailedHandoff(parts.slice(0, call + 1), row.sessionID) &&
          !hasWrittenContent(parts.slice(call + 1))) folded.add(row);
      else trigger = undefined;
    }
  }
  return folded;
}

function canFoldSuffix(rows, last) {
  const opener = rows.find((row) => row.type === "assistant" || row.type === "user" ||
    (row.type === "synthetic" && !isContext(row)));
  return !!quietSuffix(last) && internal(opener) && !rows.some((row) =>
    owner(row) || protectsReply(row) || row.type === "compaction" ||
    (row.type === "user" && !internal(row)) ||
    (row.type === "synthetic" && !isContext(row) && !internal(row)) ||
    (row.content ?? []).some((part) => part.type === "tool" && part.state?.status !== "completed"));
}

/** Visibility for the default settled transcript, not push policy or audience.
 * A protected wake prevents folding its prose; it cannot turn a control into a bubble. */
export function unreadTurn(rows, { knownFirst = false, openRequest = false, keep = [] } = {}) {
  if (openRequest) return "visible";
  const idle = rows.at(-1);
  if (idle?.type !== "idle") return;
  if (idle.outcome === "failed" || idle.outcome === "interrupted") return "visible";
  if (idle.outcome !== "succeeded" || (rows[0]?.type !== "idle" && !knownFirst)) return;
  const start = rows[0]?.type === "idle" ? 0 : -1;
  const turn = rows.slice(start + 1, -1);
  const blockers = toolBlockers(turn, rows, start);
  if (blockers.size) return "visible";

  const end = turn.findLastIndex((row) => row.type === "assistant");
  const last = turn[end];
  if (last && !last.finish) return;
  const fold = canFoldSuffix(turn, last) && !keep.includes(last?.id);
  const earlier = fold ? turn.slice(0, end).findLastIndex((row) => row.type === "assistant" &&
    (row.finish !== "tool-calls" || keep.includes(row.id))) : end;
  const foldedNotes = incomingNotes(turn, keep);
  for (const [i, row] of turn.entries()) {
    if (row.type !== "assistant") continue;
    if (!row.finish) return;
    if (!hasWrittenContent(row.content ?? [])) continue;
    if (row === last && fold) continue;
    if (foldedNotes.has(row)) continue;
    if (i > earlier && row.finish === "tool-calls") {
      const parts = row.content ?? [];
      const tool = parts.findLastIndex(called);
      if (tool !== -1 && !showsFailedHandoff(parts.slice(0, tool + 1), row.sessionID) &&
          !hasWrittenContent(parts.slice(tool + 1))) continue;
    }
    return "visible";
  }
  return "quiet";
}
