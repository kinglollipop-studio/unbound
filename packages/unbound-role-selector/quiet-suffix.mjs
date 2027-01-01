// Terminal quiet markup in a final, prose-only assistant reply. Keep the same
// grammar in the two standalone server packages.
import { alertLines, fenceLine } from "./alert-preview.mjs";

const canonical = "<quiet>No update.</quiet>";
const wrapper = /^ {0,3}<quiet>(?:(?!<\/?quiet>)[^\r\n])*<\/quiet>[ \t]*$/i;
const quietWrappers = /(?<!\\)<quiet[ \t]*>((?:(?!<\/?quiet[ \t]*>)[\s\S])*)(?:<\/quiet[ \t]*>|(?=<quiet[ \t]*>|$))/gi;
const listItem = /^(?:[-+*]|[0-9]{1,3}[.)])[ \t]/;
const markup = /<!--|-->|<(\/?)(blockquote|pre|code|a)\b(?:[^>"']|"[^"]*"|'[^']*')*>/gi;

// These wakes carry news for the owner; a waiting note for another agent only
// prompts routine work. Keep this rule identical in both packages.
export const protectsReply = ({ type, metadata }) => type === "synthetic" &&
  ((metadata?.source === "unbound-updates" && !metadata?.["unbound.repliesTo"]?.length) ||
    ["unbound-result-return", "unbound-wrap-up", "unbound-earlier"].includes(metadata?.source) ||
    (metadata?.source === "subagent" && ["error", "cancelled"].includes(metadata?.state)));
export const prioritizesReply = (message) => protectsReply(message) &&
  !(message.metadata.source === "unbound-updates" && message.metadata["unbound.repliesTo"]?.length);

export const lookAheadWake = ({ type, metadata } = {}) =>
  type === "synthetic" && metadata?.source === "unbound-look-ahead";

// A ledger look-ahead may end without news. It doesn't grant permission to
// fold prose, or to acknowledge a protected worker result that came with it.
export function routineLookAhead(messages) {
  const wake = messages.findIndex(lookAheadWake);
  return wake >= 0 && wake < messages.findIndex(({ type }) => type === "assistant") && !messages.some(protectsReply) &&
    messages.filter(({ type }) => type === "assistant").every((message) =>
      (message.content ?? []).every(({ type, text }) =>
        type !== "text" || !text?.trim() || text === canonical));
}

function terminalQuietLine(message, canonicalOnly = false) {
  if (message?.type !== "assistant" || message.finish !== "stop" || message.error || message.retry) return;
  if ((message.content ?? []).some(({ type }) => type !== "text" && type !== "reasoning")) return;
  const parts = (message.content ?? []).filter(({ type }) => type === "text");
  const body = parts.map(({ text }) => text).join("");
  if (body.trimEnd().slice(-8).toLowerCase() !== "</quiet>") return;
  const separator = /\r\n|[\r\n\v\f\u0085\u2028\u2029]/u;
  const lines = body.split(separator);
  while (lines.length && !lines.at(-1).trim()) lines.pop();
  const last = lines.at(-1);
  if (lines.length < 2 || (canonicalOnly ? last !== canonical : !wrapper.test(last))) return;
  const introduced = lines.slice(0, -1).findLast((line) => line.trim())?.trimEnd().endsWith(":");
  const marker = last.trim();
  const prefix = body.slice(0, body.lastIndexOf(marker)).trimEnd();
  if (!prefix.trim()) return;
  const suffix = { prefix, marker, body: body.trim() };
  if (introduced) return { introduced, suffix };

  let fence, quote, example, inList, ticks = 0, brackets = 0, comment = false;
  const html = new Map();
  const reset = () => { quote = example = false; ticks = brackets = 0; };
  for (const line of lines.slice(0, -1)) {
    const open = fenceLine.exec(line);
    if (fence) {
      if (open && !open[2] && open[3].startsWith(fence) && !open[4].trim()) fence = undefined;
      continue;
    }
    if (open && (open[1].length <= 3 || inList) && (open[3][0] !== "`" || !open[4].includes("`"))) {
      fence = open[3];
      reset();
      continue;
    }
    const content = line.trimStart();
    if (!content) { reset(); continue; }
    if (/^(?: {4}|[ \t]*\t)/.test(line)) continue;

    for (const [tag, close, name] of content.replace(/(`+)[^`]+\1/g, "").matchAll(markup)) {
      if (comment) { if (tag === "-->") comment = false; continue; }
      if (tag === "<!--") { comment = true; continue; }
      if (!name || tag.endsWith("/>")) continue;
      const key = name.toLowerCase();
      html.set(key, Math.max(0, (html.get(key) ?? 0) + (close ? -1 : 1)));
    }
    const item = listItem.test(content);
    if (content.startsWith(">")) quote = true;
    else if (item || /^#{1,6}[ \t]/.test(content)) reset();
    if (item) inList = true;
    else if (line === content) inList = false;
    example ||= /^(?:for example|example|template)\b/i.test(content);
    for (const [token] of content.matchAll(/\\.|`+|[[\]]/g)) {
      if (token.startsWith("`")) {
        if (!ticks) ticks = token.length;
        else if (ticks === token.length) ticks = 0;
      } else if (!ticks && token === "[") brackets++;
      else if (!ticks && token === "]") brackets = Math.max(0, brackets - 1);
    }
  }
  if (fence || quote || example || ticks || brackets || comment || [...html.values()].some(Boolean) ||
      (inList && lines.at(-1).startsWith("  "))) return;
  return { suffix };
}

export function quietSuffix(message) {
  const line = terminalQuietLine(message, true);
  if (!line || line.introduced) return;
  const { suffix } = line;
  if (/<quiet[ \t]*>/i.test(suffix.prefix)) {
    // Use the preview's literal boundaries to find actual envelopes, while
    // retaining the original words of a complete envelope with literal prose.
    const lines = alertLines(suffix.prefix);
    const source = lines.map(({ line }) => line).join("\n");
    const prose = lines.map(withoutLiterals).join("\n");
    for (const { 0: envelope, 1: words, index } of prose.matchAll(quietWrappers)) {
      const raw = source.slice(index, index + envelope.length);
      if (raw === canonical) continue;
      if (words.trim() || (/<\/quiet[ \t]*>$/i.test(envelope) &&
          raw.slice(raw.indexOf(">") + 1, raw.lastIndexOf("</")).trim())) return;
    }
  }
  return suffix;
}

function withoutLiterals({ line, literal, inline, offset }) {
  if (literal) return " ".repeat(line.length);
  let prose = "", at = 0;
  for (const { start, end } of inline.sort((a, b) => a.start - b.start)) {
    const next = Math.min(line.length, end - offset);
    if (next <= at) continue;
    const from = Math.max(at, start - offset);
    // Spaces preserve offsets without forming tags across a literal span.
    prose += line.slice(at, from) + " ".repeat(next - from);
    at = next;
  }
  return prose + line.slice(at);
}

/** Keep native part boundaries so a separate action line stays recognizable. */
export function quietPrefixParts(message, prefix) {
  let left = prefix.length;
  const parts = [];
  for (const part of message.content ?? []) {
    if (!left) break;
    if (part.type !== "text") { parts.push(part); continue; }
    const text = part.text.slice(0, left);
    left -= text.length;
    if (text) parts.push({ ...part, text });
  }
  return parts;
}

/** Keep a colon-introduced literal intact even when split into separate text parts. */
export function quietExample(message) {
  const line = terminalQuietLine(message);
  if (line?.introduced) return line.suffix.body;
  // Stock joins adjacent text parts with a newline in its push preview.
  // Prove that boundary introduced an example; it cannot create a suffix.
  if (message?.type !== "assistant" || message.finish !== "stop" || message.error || message.retry ||
      (message.content ?? []).some(({ type }) => type !== "text" && type !== "reasoning")) return;
  const parts = (message.content ?? []).filter(({ type }) => type === "text");
  if (parts.length < 2) return;
  const body = parts.map(({ text }) => text).join("");
  if (!body.trimEnd().toLowerCase().endsWith("</quiet>")) return;
  let offset = 0;
  for (const part of parts.slice(0, -1)) {
    offset += part.text.length;
    const lead = body.slice(0, offset).trimEnd(), closing = body.slice(offset).trimEnd();
    if (lead.endsWith(":") && wrapper.test(closing)) return lead + "\n" + closing.trim();
  }
}
