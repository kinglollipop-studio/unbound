// Keep this file identical in both standalone alert packages.
export const noWrittenAnswer = "The turn finished without a written answer."

const controlName = (name) => name.length >= 3 &&
  ["quiet", "quick_action"].some((tag) => tag.startsWith(name.toLowerCase()))
const tagToken = /(?<!\\)<(\/?)([a-z_]+)(?:\s+[a-z_][\w-]*\s*=\s*(?:"[^"]*"|'[^']*'))*\s*\/?>/gi
const partialToken = /(?<!\\)<(\/?)([a-z_]+)(?=[ \t…]|$)/gi
const actionAttributes = /^(?:…?[ \t]*)(?:(?:kind|label)[ \t]*=[ \t]*(?:"[^"]*"|'[^']*')[ \t]*)+>/i
const inlineCode = /(?<!`)(`+)(?!`)[\s\S]*?(?<!`)\1(?!`)/g
export const fenceLine = /^([ \t]*)((?:[-+*]|[0-9]{1,3}[.)])[ \t]+)?(`{3,}|~{3,})(.*)$/
const listItem = /^ {0,3}(?:[-+*]|[0-9]{1,3}[.)])[ \t]/

function joinParts(parts, joined) {
  const tags = []
  let quiet
  const finishQuiet = (stop, close) => {
    if (!quiet) return
    const payload = joined.slice(quiet[1], stop)
    const boundary = payload.search(close === undefined ? /[\r\n\v\f\u0085\u2028\u2029`]/u : /[\r\n\v\f\u0085\u2028\u2029]/u)
    quiet[1] = boundary < 0 ? close ?? stop : quiet[1] + boundary
  }
  for (const match of joined.matchAll(tagToken)) {
    const [token, close, raw] = match, name = raw.toLowerCase()
    if (!controlName(name)) continue
    const range = [match.index, match.index + token.length]
    tags.push(range)
    if (name !== "quiet") continue
    // Keep native seams out of a quiet payload. A missing closer may run
    // to the line end, but cannot claim the next control or an inline quote.
    finishQuiet(range[0], close && /^<\/quiet[ \t]*>$/i.test(token) ? range[1] : undefined)
    quiet = !close && /^<quiet[ \t]*>$/i.test(token) ? range : undefined
  }
  finishQuiet(joined.length)
  let offset = 0, tag = 0
  return parts.map((part, index) => {
    while (tags[tag] && tags[tag][1] <= offset) tag++
    // Keep normal display line breaks outside a control token or payload.
    const splitTag = tags[tag] && tags[tag][0] < offset
    offset += part.length
    return (index && !splitTag ? "\n" : "") + part
  }).join("")
}

/** Identify literal blocks before clipping can remove the Markdown that introduces them. */
export function alertLines(text) {
  let fence, quote = false, inList = false, offset = 0
  const lines = text.split(/\r\n|[\r\n\v\f\u0085\u2028\u2029]/u).map((line) => {
    const mark = fenceLine.exec(line)
    const boundary = mark && (fence ? !mark[2] && mark[3].startsWith(fence) && !mark[4].trim() :
      (mark[1].length <= 3 || inList) && (!mark[3].startsWith("`") || !mark[4].includes("`")))
    const quoted = /^ {0,3}>/.test(line)
    if (quoted) quote = true
    else if (!line.trim() || boundary || listItem.test(line) || /^ {0,3}#{1,6}[ \t]/.test(line)) quote = false
    const literal = !!fence || !!boundary || quote || /^(?: {4}|\t)/.test(line)
    if (boundary) fence = fence ? undefined : mark[3]
    if (listItem.test(line)) inList = true
    else if (/^\S/.test(line)) inList = false
    const entry = { line, literal, boundary, offset, inline: [] }
    offset += line.length + 1
    return entry
  })
  // A Markdown code span can cross a soft line break, but not a paragraph or block.
  const paragraph = []
  const flush = () => {
    if (!paragraph.length) return
    const start = paragraph[0].offset
    const prose = paragraph.map(({ line }) => line).join("\n")
    let at = 0
    for (const { 0: code, index } of prose.matchAll(inlineCode)) {
      const head = start + index, tail = head + code.length
      while (at < paragraph.length && paragraph[at].offset + paragraph[at].line.length <= head) at++
      for (let i = at; i < paragraph.length && paragraph[i].offset < tail; i++) {
        paragraph[i].inline.push({ start: head, end: tail, control: mentionsControl(code) })
      }
    }
    paragraph.length = 0
  }
  for (const entry of lines) {
    if (entry.literal || !entry.line.trim()) flush()
    else paragraph.push(entry)
  }
  flush()
  // Preserve matched HTML examples as literal too; a stray opening tag in an
  // ordinary paragraph must not make the rest of the reply exempt from cleaning.
  const literalTags = new Map(), literalRanges = []
  const normalized = lines.map(({ line }) => line).join("\n")
  for (const { line, literal, inline, offset } of lines) {
    if (literal) continue
    for (const match of line.matchAll(tagToken)) {
      const [token, close, raw] = match, name = raw.toLowerCase(), index = offset + match.index
      if (!["pre", "code", "blockquote"].includes(name) || token.endsWith("/>") ||
          inline.some(({ start, end }) => start <= index && index < end)) continue
      if (!literalTags.has(name)) literalTags.set(name, [])
      const starts = literalTags.get(name)
      if (!close) starts.push(index)
      else if (starts.length) {
        const start = starts.pop(), end = index + token.length
        literalRanges.push({ start, end, control: mentionsControl(normalized.slice(start, end)) })
      }
    }
  }
  let first = 0
  for (const span of literalRanges.sort((a, b) => a.start - b.start)) {
    while (first < lines.length && lines[first].offset + lines[first].line.length <= span.start) first++
    for (let i = first; i < lines.length && lines[i].offset < span.end; i++) lines[i].inline.push(span)
  }
  return lines
}

export const mentionsControl = (line) => /<\/?(?:quick_|qui)/i.test(line)
export const isPreviewRule = (line) => /^([-*_])(?:[ \t]*\1){2,}$/.test(line.trim())

/** An adjacent text-part boundary isn't a file, tool or reasoning boundary. */
export function cleanAlertParts(parts, options) {
  const completeQuiet = /^<quiet>(?:(?!<\/?quiet>)[\s\S])*<\/quiet>$/i
  const kept = [], run = []
  const flush = () => {
    if (!run.length) return
    const joined = run.join("")
    const source = run.length > 1 && completeQuiet.test(joined.trim()) && run.every((part) => !completeQuiet.test(part.trim()))
      ? joined.trim() : joinParts(run, joined)
    const clean = cleanAlertText(source, options)
    if (clean) kept.push(clean)
    run.length = 0
  }
  for (const part of parts ?? []) {
    if (part.type === "text") run.push(part.text ?? "")
    else flush()
  }
  flush()
  return kept.join("\n")
}

/** Remove proved controls, not the prose that happens to share a line with them. */
export function cleanAlertText(text, { hideCanonical = false, clipped = false } = {}) {
  const lines = alertLines(text)
  const source = lines.map(({ line }) => line).join("\n")
  const tokens = [...source.matchAll(tagToken)].filter(([, , name]) => controlName(name))
  const edits = [], quiet = []
  let at = 0, lastTokenEnd = 0, action, previous = "", quietExample = false
  for (const { line, literal, inline, offset } of lines) {
    const words = line.trim()
    const example = previous.endsWith(":") && /^<quiet>/i.test(words)
    if (example) quietExample = true
    const beforeTokens = lastTokenEnd, complete = []
    while (tokens[at] && tokens[at].index < offset + line.length) {
      const match = tokens[at++]
      lastTokenEnd = match.index + match[0].length
      complete.push(match)
    }
    const outsideTag = offset >= beforeTokens
    if (literal && outsideTag) action = undefined
    const clippedCode = /^\s*`…/.test(line) && !inline.some(({ start }) => start === offset + line.search(/\S/))
    if ((!literal || !outsideTag) && !clippedCode) {
      const quoted = (at) => inline.some((span) => span.start <= at && at < span.end)
      for (const match of complete) {
        const [token, close, raw] = match, name = raw.toLowerCase()
        const start = match.index, end = start + token.length
        if (quoted(start) || (quietExample && "quiet".startsWith(name))) continue
        const lead = line.slice(0, start - offset).trimEnd()
        const actionTag = "quick_action".startsWith(name)
        if (actionTag && !close) {
          action = name === "quick_action" && !token.endsWith("/>") ? { start, end } : undefined
          edits.push([start, end])
        } else if (actionTag && close) {
          // Only a matching one-line action proves its payload. An orphan or malformed
          // delimiter is never allowed to claim intervening paragraphs or reply parts.
          const paired = action && /^<\/quick_action[ \t]*>$/i.test(token) && !source.slice(action.end, start).includes("\n")
          edits.push([paired ? action.start : start, end])
          action = undefined
          const attrs = actionAttributes.exec(line)
          if (!paired && attrs && attrs[0].length <= start - offset) edits.push([offset, offset + attrs[0].length])
        } else if (name === "quiet" && !close && /^<quiet[ \t]*>$/i.test(token) && (!lead || /[.!?]$/.test(lead))) {
          quiet.push(start)
          edits.push([start, end])
        } else if (name === "quiet" && close && quiet.length) {
          const opening = quiet.pop()
          const canonical = hideCanonical && source.slice(opening, end) === "<quiet>No update.</quiet>"
          edits.push([canonical ? opening : start, end])
        } else if (close && (clipped || !lead)) {
          edits.push([start, end])
        }
      }
      // Recover only the recognizable part of a tag where clipping left it unterminated.
      for (const match of line.matchAll(partialToken)) {
        const [token, close, raw] = match, name = raw.toLowerCase()
        const start = offset + match.index
        if (start < beforeTokens || complete.some(({ 0: full, index }) => index <= start && start < index + full.length) ||
            quoted(start) || !controlName(name) ||
            (quietExample && "quiet".startsWith(name))) continue
        const lead = line.slice(0, match.index), isClippedStart = /^…[ \t]*$/.test(lead.trimStart())
        if (!isClippedStart && lead.trim() && "quiet".startsWith(name) && !clipped) continue
        const tail = line.slice(match.index + token.length)
        const isAction = "quick_action".startsWith(name)
        const attrs = isAction && !close
          ? /^[ \t]*(?:(?:kind|label)[ \t]*=[ \t]*(?:"[^"]*"|'[^']*')[ \t]*)*(?:(?:kind|label)[ \t]*=[ \t]*(?:"[^"]*|'[^']*))?/i.exec(tail)?.[0] ?? ""
          : ""
        const end = match.index + token.length + attrs.length
        edits.push([offset + (isClippedStart ? 0 : match.index), offset + (/^[ \t]*…[ \t]*$/.test(line.slice(end)) ? line.length : end)])
        if (isAction && close) {
          const prefix = actionAttributes.exec(line)
          if (prefix && prefix[0].length <= match.index) edits.push([offset, offset + prefix[0].length])
        }
      }
    }
    if (quietExample && /<\/quiet>/i.test(line)) quietExample = false
    if (words) previous = words
  }

  const spans = []
  for (const [start, end] of edits.sort((a, b) => a[0] - b[0])) {
    const last = spans.at(-1)
    if (last && (start <= last[1] || /^[ \t]*$/.test(source.slice(last[1], start))))
      last[1] = Math.max(last[1], end)
    else spans.push([start, end])
  }
  let kept = "", from = 0
  for (let [start, end] of spans) {
    const lineStart = source.lastIndexOf("\n", start - 1) + 1
    const nextBreak = source.indexOf("\n", end)
    const before = source.slice(lineStart, start), after = source.slice(end, nextBreak < 0 ? source.length : nextBreak)
    // Drop the separator or bullet only when the control was the whole line.
    if (/^[ \t]*(?:(?:[-*+•]|\d+[.)])[ \t]*)?$/.test(before) && !after.trim()) {
      start = lineStart
      end = nextBreak < 0 ? source.length : nextBreak + 1
    } else if (!before || /[ \t]$/.test(before)) {
      end += /^[ \t]*/.exec(after)[0].length
    }
    kept += source.slice(from, Math.max(from, start))
    from = Math.max(from, end)
  }
  return (kept + source.slice(from)).replace(/^(?:[ \t]*\n)+/, "").trimEnd()
}

export function alertTail(text, limit, ellipsis = false) {
  const chars = Array.from(text)
  if (chars.length <= limit) return text
  return ellipsis ? `…${chars.slice(1 - limit).join("").trimStart()}` : chars.slice(-limit).join("")
}

// Shape the alert only after its audience and visibility have been decided.
// Stock's tail is still used upstream to match the notification to its source.
const noticeLimit = 150
const sentenceBreaks = new Intl.Segmenter(undefined, { granularity: "sentence" })
const warning = /\b(?:fail(?:ed|ure|s)?|corrupt(?:ed)?|interrupted|cancelled|canceled|could not|couldn['’]t|timed out|do not deploy|no result)\b/i
export const failedWorkerWake = ({ type, metadata }) => type === "synthetic" && metadata?.source === "subagent" &&
  ["error", "cancelled"].includes(metadata.state)
const sentenceAction = /^(?:needs? (?:you|your (?:approval|input|decision|help))\b|(?:action|decision|approval) (?:needed|required)\b|(?:please|you (?:need to|must|will need to)|i need you to)\b)|[;.]\s*(?:approve|confirm|choose|renew|sign|reconnect)\b/i
const ownerQuestion = /^(?:can|could|would|will|do|did|are|is|have) you\b|^want me to\b|^(?:should|can|may) (?:i|we)\b|^(?:which|what|when|where|how)\b.*\b(?:you|should (?:i|we))\b/i
const tableRule = /^\s*\|?\s*:?-{2,}:?\s*(?:\|\s*:?-{2,}:?\s*)+\|?\s*$/u
const exampleIntro = /^\s*(?:an? )?(?:quiet |code |literal )?example(?: follows| below)?\s*:\s*$/i
const boilerplate = /^(?:here(?:['’]s| is) (?:a |the )?(?:quick )?(?:summary|update|status|recap)|(?:status|summary|update|results?|details|next steps)|(?:thanks|thank you)[.!]?)\s*[:.!]?$/i

function noticeLines(clean) {
  const withoutHTML = clean.replace(/<(blockquote|pre)\b[^>]*>[\s\S]*?<\/\1\s*>/gi, "\n")
  const lines = alertLines(withoutHTML)
  const table = new Set()
  for (const [i, { line }] of lines.entries()) {
    if (!tableRule.test(line)) continue
    table.add(i)
    if (lines[i - 1]?.line.includes("|")) table.add(i - 1)
    for (let j = i + 1; lines[j]?.line.includes("|"); j++) table.add(j)
  }
  let example = false, actionHeading
  return lines.flatMap(({ line, literal, boundary }, i) => {
    if (exampleIntro.test(line)) { example = true; return [] }
    if (literal || boundary || isPreviewRule(line) || table.has(i) || /^\s*\|/.test(line) ||
        /^\s*\[[^\]]+\]:\s/.test(line)) return []
    if (example && /^\s*<quiet>/i.test(line)) { example = false; return [] }
    if (line.trim()) example = false
    if (/^\s*\x60+<\/?quick_action\b.*\x60+\s*$/i.test(line)) return []
    const plain = line.trim()
      .replace(/\x60+[^\x60]*<\/?quick_action\b[^\x60]*\x60+/gi, "the code example")
      .replace(/^(?:you (?:asked|wrote|said)|your (?:message|question))\s*:\s*["“][^"”]*["”]\s*/i, "")
      .replace(/\x60+<quiet>([^<>]+)<\/quiet>\x60+|<quiet>([^<>]+)<\/quiet>\./gi, (_, inline, plain) => `“${inline ?? plain}”`)
      .replace(/^(?:#{1,6}|[-*+]|[0-9]{1,3}[.)])\s+/, "")
      // Keep meaningful link labels, never destinations.
      .replace(/!?\[([^\]]*)\]\((?:[^()\n]|\([^()\n]*\))*\)/g, "$1")
      .replace(/\[([^\]]+)\]\[[^\]]*\]/g, "$1")
      .replace(/<?\b(?:https?|mailto|file):[^\s<>]+>?/gi, (url) => url.match(/[.!?,;:]$/)?.[0] ?? "")
      .replace(/`+([^`<>]*)`+/g, "$1")
      .replace(/`+<\s*\/?\s*(?:quiet|quick_action)\b[^`]*`+/gi, "")
      .replace(/<\s*\/?\s*(?:quiet|quick_action)\b[^>]*(?:>|$)/gi, "")
      .replace(/<\/?[a-z][^>]*>/gi, "")
      .replace(/[*~`]|(?<![\p{L}\p{N}])_|_(?![\p{L}\p{N}])/gu, "")
      .replace(/[\s\u200B]+/gu, " ").replace(/^(?:…|\.\.\.)+\s*/u, "").trim()
    if (!plain || boilerplate.test(plain)) return []
    if (/^(?:needs? you|(?:action|decision|approval) (?:required|needed))(?:, [^:]+)?\s*:?$/i.test(plain)) {
      actionHeading = plain.replace(/:$/, "")
      return []
    }
    if (plain.endsWith(":")) {
      actionHeading = undefined
      return Array.from(sentenceBreaks.segment(plain), ({ segment }) => segment.trim())
        .filter((sentence) => !sentence.endsWith(":") || sentenceAction.test(sentence) || warning.test(sentence))
    }
    const heading = actionHeading
    actionHeading = undefined
    if (!heading && !/[.!?]$/.test(plain) && /^\s*(?:#{1,6}\s|\*\*[^*]+\*\*\s*$)/.test(line) &&
        listItem.test(lines[i + 1]?.line ?? "") && !sentenceAction.test(plain) && !warning.test(plain)) return []
    return [heading && actionVerb.test(plain) ? `${heading}: ${plain}` : plain]
  })
}

function noticeSentences(clean) {
  return noticeLines(clean).flatMap((line) => Array.from(sentenceBreaks.segment(line), ({ segment }) => segment.trim()))
    .filter((words, index, lines) => words && words !== lines[index - 1])
}

function noticeBody(first, next, limit) {
  if (!first) return ""
  if (Array.from(first).length > limit) {
    const chars = Array.from(first)
    const prefix = chars.slice(0, limit).join("")
    const word = /\s/u.test(chars[limit] ?? "") ? prefix : prefix.replace(/\S+$/u, "")
    return word.trim().replace(/(?:[,;:–—]|\s+(?:and|or|but|with|by|for|the|an?|that|to|of|in|on))+$/iu, "").trim() ||
      "Open the conversation to read the full reply."
  }
  return next && Array.from(`${first} ${next}`).length <= limit ? `${first} ${next}` : first
}

const vagueQuestion = /^(?:do|can|could) you (?:remember|tell me) (?:what|the name|which).*\b(?:it|that) (?:said|showed|displayed)\??$/i
const screenQuestion = /^(?:can|could|would|will) you (?:please )?(?:look|check) at .*\bscreen\b/i
const fullQuestion = "Open the question card to read the full request."
const fullAction = "Open the conversation to see what needs you."
const multiAction = /\b(?:two|three|four|several|\d+) (?:things|checks|steps|actions)\s*:/i
const bookkeeping = /^(?:i (?:sent|forwarded|handed|shared) (?:the |that |a )?(?:log|link|report|result|update|outcome).* (?:other agent|worker|coordinator)[.!]?|(?:noted|understood|will do)[.!]?)$/i
const openingFiller = /^(?:(?:yes|no|right|correct|agreed)[.!,:]?|(?:good|nice) catch[.!]?|(?:yes[, —]+)?(?:you're|you’re) right[^.!?]*[.!]?|(?:good morning|morning|hi|hello)(?:,?\s+[\p{L}\p{M}]+)?[.!]?)$/iu
const actionVerb = /^(?:please|approve|confirm|choose|renew|sign|reconnect|upload|open|tap|unlock|review|try|check|turn|send|reply|allow|pick|tell|let me know|would you|can you|could you)\b/i

function selectNotice(replies, { limit = noticeLimit, question = false, protectedFailure = false } = {}) {
  const words = replies.findLast((sentences) => sentences.some((text) => !bookkeeping.test(text))) ?? replies.at(-1) ?? []
  if (!words.length) return ""
  const fits = (text) => Array.from(text).length <= limit
  if (protectedFailure) {
    const report = replies.findLast((sentences) => sentences.some((text) => warning.test(text)))
    const at = report?.findIndex((text) => warning.test(text)) ?? -1
    return at < 0 ? "" : noticeBody(report[at], report[at + 1], limit)
  }
  if (question) {
    const at = words.findIndex((text) => text.endsWith("?"))
    if (at < 0) return fits(words[0]) ? words[0] : fullQuestion
    const ask = words[at]
    if (!fits(ask)) return fullQuestion
    if (at > 0 && /\b(?:it|this|that|these|those|there|they)\b/i.test(ask)) {
      const withSubject = `${words[at - 1]} ${ask}`
      return fits(withSubject) ? withSubject : fullQuestion
    }
    if (screenQuestion.test(ask) && words[at + 1] && fits(`${ask} ${words[at + 1]}`)) {
      return `${ask} ${words[at + 1]}`
    }
    return ask
  }
  const take = words.filter((text, index) => !bookkeeping.test(text) ||
    (index === 0 && words.length > 1 && /^understood[.!]?$/i.test(text) && fits(`${text} ${words[1]}`)))
  const action = take.findIndex((text) => sentenceAction.test(text) ||
    (text.endsWith("?") && ownerQuestion.test(text) && !vagueQuestion.test(text)))
  if (action >= 0) {
    const needs = take[action]
    if (multiAction.test(needs)) {
      const together = take.slice(action, action + 2).join(" ")
      return /\b(?:two|2)\b/i.test(needs) && /^(?:then|second|next|also)\b/i.test(take[action + 1] ?? "") && fits(together)
        ? together : fullAction
    }
    // Do not truncate consent or splice an unrelated update onto a promoted instruction.
    if (!fits(needs)) return fullAction
    return noticeBody(needs, action === 0 && !/[:?]$/.test(needs) ? take[1] : "", limit)
  }
  const news = take.filter((text) => !/^(?:nothing needs you right now|no action is needed|done)[.!]?$/i.test(text))
  const start = news.findIndex((text) => !openingFiller.test(text))
  if (start < 0) return noticeBody(words[0], words[1], limit)
  const original = take.indexOf(news[start])
  const next = take[original + 1]
  return noticeBody(news[start], /^done[.!]?$/i.test(next ?? "") ? "" : next, limit)
}
export function glancePreview(clean, options) {
  return selectNotice([noticeSentences(clean)], options) ||
    (/^\s*(?:\x60{3}|~{3})/m.test(clean) ? "The reply includes a code example." : "")
}

export function glanceReplies(messages, options) {
  const replies = messages.filter(({ type, model, content }) => type === "assistant" &&
    !(model?.providerID === "claude-agent" && content?.some((part) => part.type === "tool"))).map((row) => ({
    words: noticeSentences(cleanAlertParts(row.content, { ...options, hideCanonical: true })),
    settled: row.finish === "stop" || !row.finish && !row.content?.some(({ type }) => type === "tool"),
  })).filter(({ words }) => words.length)
  const settled = replies.filter((reply) => reply.settled)
  return selectNotice((options?.protectedFailure || !settled.length ? replies : settled).map(({ words }) => words), options)
}
