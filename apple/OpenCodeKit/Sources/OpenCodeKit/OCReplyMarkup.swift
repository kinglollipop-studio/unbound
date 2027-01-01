import Foundation
import Synchronization

/// Standalone reply markup is shared by the transcript and the lightweight notification extension.
enum OCReplyMarkup {
    struct Actions: Sendable {
        let display: String
        let tags: [String]
    }

    static func containsActionMarker(_ text: String) -> Bool {
        // Control tags start with a literal '<'. Plain prose needs no case-folded search.
        text.utf8.contains(0x3C) && text.range(of: "<quick_", options: .caseInsensitive) != nil
    }

    private static let settledActions = OCSettledReplyMemo<OCExactReplyText, Actions?>(
        limit: 512, bytes: 4 * 1024 * 1024
    )
    private static let settledActionParts = OCSettledReplyMemo<[OCExactReplyText?], [Actions?]>(
        limit: 128, bytes: 2 * 1024 * 1024
    )

    static func actions(in text: String, streaming: Bool) -> Actions? {
        guard containsActionMarker(text) else { return nil }
        if streaming { return readActions(in: text, streaming: true) }
        // The result can keep a copy of the original words and of the extracted tags.
        return settledActions.value(for: .init(text), bytes: 2 * text.utf8.count) {
            readActions(in: text, streaming: false)
        }
    }

    /// Native text parts are separate blocks, but an open fence or HTML example
    /// can span them. Nil marks a non-text boundary; empty parts don't break it.
    static func actions(in parts: [String?], streaming: Bool) -> [Actions?] {
        if parts.count == 1 { return [parts[0].flatMap { actions(in: $0, streaming: streaming) }] }
        func read() -> [Actions?] {
            var context = Context()
            return parts.map { part in
                guard let part else { context = Context(); return nil }
                guard !part.isEmpty else { return nil }
                let markup = readActions(in: part, streaming: streaming, context: &context)
                _ = context.read("", action: false)
                return markup
            }
        }
        if streaming { return read() }
        let key = parts.map { $0.map(OCExactReplyText.init) }
        let bytes = key.reduce(key.count * MemoryLayout<OCExactReplyText?>.stride) {
            $0 + 2 * ($1?.text.utf8.count ?? 0)
        }
        return settledActionParts.value(for: key, bytes: bytes, make: read)
    }

    private static func readActions(in text: String, streaming: Bool) -> Actions? {
        var context = Context()
        return readActions(in: text, streaming: streaming, context: &context)
    }

    private static func readActions(in text: String, streaming: Bool, context: inout Context) -> Actions? {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard let last = lines.lastIndex(where: { !$0.allSatisfy(\.isWhitespace) }) else { return nil }
        var tags: [String] = []
        var hidden: [Int] = []
        for index in lines.startIndex...last {
            let line = lines[index]
            let content = line.trimmingCharacters(in: .whitespaces)
            let candidate = content.first == "<" && content.lowercased().hasPrefix("<quick_")
            let complete = candidate && content.wholeMatch(of: /(?i)<quick_action(?=[\s>])[^<>]*>(?:(?!<\/quick_action>).)*<\/quick_action>/) != nil
            let unfinished = candidate && streaming && index == last && unfinishedAction(content)
            if context.read(line, action: complete || unfinished), complete || unfinished {
                hidden.append(index)
                if complete { tags.append(content) }
            }
        }
        guard !hidden.isEmpty else { return nil }

        // Remove only the control lines and redundant separators immediately
        // around them; keep the Markdown on either side intact.
        var display = ""
        var cursor = 0
        for index in hidden {
            if cursor < index {
                display += text[lines[cursor].startIndex..<lines[index].startIndex]
            }
            let keepsBlank = index > 0 && lines[index - 1].allSatisfy(\.isWhitespace)
            cursor = index + 1
            let startsHere = display.allSatisfy(\.isWhitespace)
            if startsHere { display = "" }
            if keepsBlank || startsHere {
                while cursor < lines.endIndex, lines[cursor].allSatisfy(\.isWhitespace) { cursor += 1 }
            }
        }
        if cursor < lines.endIndex { display += text[lines[cursor].startIndex...] }
        if let end = display.lastIndex(where: { !$0.isWhitespace }) { display = String(display[...end]) }
        else { display = "" }
        return Actions(display: display, tags: tags)
    }

    private static func unfinishedAction(_ content: String) -> Bool {
        let lowercase = content.lowercased()
        let name = "<quick_action"
        if name.hasPrefix(lowercase) { return true }
        guard lowercase.hasPrefix(name), let next = lowercase.dropFirst(name.count).first,
              next.isWhitespace || next == ">" else { return false }
        return !lowercase.hasSuffix("</quick_action>")
    }

    /// Stock push only supplies the tail of a long reply. Don't expose a
    /// private button request if the excerpt starts past its opening tag.
    static func afterClippedAction(in excerpt: String) -> String? {
        guard let end = excerpt.firstRange(of: /(?i)<\/quick_action>[ \t]*(?=\n|$)/),
              excerpt[..<end.lowerBound].range(of: "<quick_action", options: .caseInsensitive) == nil else { return nil }
        return String(excerpt[end.upperBound...].drop(while: \.isNewline))
    }

    static func hidesPart(_ text: String, streaming: Bool, hidingEmptyTags: Bool = true) -> Bool {
        isQuiet(text, streaming: streaming) || (hidingEmptyTags && isEmptyTagPair(text, streaming: streaming))
    }

    private static let quietOpen = "<quiet>"
    private static let quietClose = "</quiet>"
    private static let quietReceipt = "<quiet>No update.</quiet>"

    /// Legacy whole-text envelopes, including the multiline form.
    static func isQuiet(_ text: String, streaming: Bool) -> Bool {
        let start = text.drop(while: \.isWhitespace)
        let indent = text[..<start.startIndex].reversed().prefix { !$0.isNewline }
        guard indent.count <= 3, indent.allSatisfy({ $0 == " " }) else { return false }
        return quietEnvelope(start, streaming: streaming)
    }

    private static func quietEnvelope(_ start: Substring, streaming: Bool) -> Bool {
        guard start.first == "<" else { return false }
        let opening = start.prefix(quietOpen.count).lowercased()
        guard opening == quietOpen else { return streaming && quietOpen.hasPrefix(opening) }
        guard let end = start.range(of: quietClose, options: .caseInsensitive) else { return streaming }
        return start[end.upperBound...].allSatisfy(\.isWhitespace)
    }

    private struct QuietLine {
        let prose: Range<String.Index>?
        let canonical: Bool
    }

    private static func quietLine(_ raw: Substring, streaming: Bool, beforeRoutine: Bool) -> QuietLine? {
        let line = raw.drop(while: { $0 == " " })
        guard quietEnvelope(line, streaming: streaming) else { return nil }
        var prose: Range<String.Index>?
        if let close = line.range(of: quietClose, options: .caseInsensitive) {
            let payload = line.dropFirst(quietOpen.count)[..<close.lowerBound]
            guard payload.range(of: quietOpen, options: .caseInsensitive) == nil,
                  line[close.upperBound...].allSatisfy({ $0 == " " || $0 == "\t" }) else { return nil }
            let routine = beforeRoutine ? line[..<close.upperBound].utf8.elementsEqual(quietReceipt.utf8)
                : payload == "No update."
            if !routine {
                let words = payload.trimmingCharacters(in: .whitespacesAndNewlines)
                if !words.isEmpty, beforeRoutine || words != "No update." { prose = payload.startIndex..<payload.endIndex }
            }
        }
        return QuietLine(prose: prose, canonical: raw.utf8.elementsEqual(quietReceipt.utf8))
    }

    /// Preserve native part offsets. Only original whitespace defines a line;
    /// a part seam must not turn an inline example into a quiet control.
    /// Nil separates runs without implying a line break.
    static func quietParts(_ parts: [String?], streaming: Bool) -> (display: [String?], hasSuffix: Bool, canonical: Bool) {
        guard parts.contains(where: { $0?.contains("<") == true }) else { return (parts, false, false) }
        var display = parts
        var hasSuffix = false
        var canonical = false
        var start = parts.startIndex
        while start < parts.endIndex {
            guard parts[start] != nil else { start += 1; continue }
            let end = parts[start...].firstIndex { $0 == nil } ?? parts.endIndex
            let run = parts[start..<end]
            let joined = run.compactMap { $0 }.joined()
            let wholeEnvelope = isQuiet(joined, streaming: streaming)
            if let edits = quietLineEdits(in: joined, streaming: streaming, wholeEnvelope: wholeEnvelope) {
                if end == parts.endIndex {
                    hasSuffix = edits.hasSuffix
                    canonical = edits.canonical
                }
                removeQuietMarkup(edits.cuts, in: joined, parts: run, display: &display)
                // Scrubbing another line must not break a split literal example.
                if run.count > 1, !edits.hasSuffix {
                    let shown = display[start..<end]
                    let text = shown.compactMap { $0 }.joined()
                    if let example = quietExample(in: text, parts: shown, streaming: streaming) {
                        keepLiteralTogether(example, in: text, parts: shown, display: &display)
                    }
                }
            } else if wholeEnvelope {
                // A legacy whole-reply envelope (including multiline) is
                // not the same as a substantive line in a mixed reply.
                for index in start..<end { display[index] = "" }
            } else if run.count > 1, let example = quietExample(in: joined, parts: run, streaming: streaming) {
                keepLiteralTogether(example, in: joined, parts: run, display: &display)
            }
            start = end
        }
        return (display, hasSuffix, canonical)
    }

    /// Find standalone controls in the original line order, so text after a
    /// routine line cannot make the control reappear as the reply streams.
    private static func quietLineEdits(in text: String, streaming: Bool, wholeEnvelope: Bool)
        -> (cuts: [Range<String.Index>], hasSuffix: Bool, canonical: Bool)? {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard let last = lines.lastIndex(where: { !$0.allSatisfy(\.isWhitespace) }) else { return nil }
        // An unclosed substantive opening can make the routine footer's
        // closing delimiter look like the end of one legacy envelope.
        let routineFooter = lines[last].utf8.elementsEqual(quietReceipt.utf8)
        guard !wholeEnvelope || routineFooter else { return nil }
        let candidates = lines[...last].indices.compactMap { index in
            quietLine(lines[index], streaming: streaming && index == last, beforeRoutine: routineFooter && index < last)
                .map { (index: index, marker: $0) }
        }
        guard let lastCandidate = candidates.last else { return nil }
        var context = Context()
        var colon = false
        var keptEnd = text.startIndex
        var cuts: [Range<String.Index>] = []
        var prefixCuts: [Range<String.Index>] = []
        var preservedProse = false
        var hasSuffix = false
        var canonical = false

        func cut(_ range: Range<String.Index>) {
            var range = range
            while let prior = cuts.last, prior.upperBound >= range.lowerBound {
                range = min(prior.lowerBound, range.lowerBound)..<max(prior.upperBound, range.upperBound)
                cuts.removeLast()
            }
            cuts.append(range)
        }

        var candidate = candidates.makeIterator()
        var next = candidate.next()
        for index in lines.startIndex...lastCandidate.index {
            let line = lines[index]
            let previousColon = colon
            let end = line.lastIndex(where: { !$0.isWhitespace })
            if let end { colon = line[end] == ":" }
            let marker = next?.index == index ? next?.marker : nil
            if marker != nil { next = candidate.next() }
            guard !previousColon, let marker, context.read(line, action: true) else {
                _ = context.read(line, action: false)
                if let end { keptEnd = text.index(after: end) }
                continue
            }
            if index == last {
                if marker.canonical { prefixCuts = substantiveQuietDelimiters(in: text[..<line.startIndex]) }
                hasSuffix = !streaming
                canonical = hasSuffix && keptEnd != text.startIndex && marker.canonical &&
                    !preservedProse && prefixCuts.isEmpty
            }
            if let prose = marker.prose {
                preservedProse = true
                cut(line.startIndex..<prose.lowerBound)
                cut(prose.upperBound..<(index == last ? text.endIndex : line.endIndex))
                keptEnd = prose.upperBound
            } else {
                cut(index == last ? keptEnd..<text.endIndex : line.startIndex..<lines[index + 1].startIndex)
            }
        }
        if wholeEnvelope, prefixCuts.isEmpty { return nil }
        if !prefixCuts.isEmpty {
            let ordered = (cuts + prefixCuts).sorted { $0.lowerBound < $1.lowerBound }
            cuts.removeAll(keepingCapacity: true)
            for range in ordered { cut(range) }
        }
        return cuts.isEmpty ? nil : (cuts, hasSuffix, canonical)
    }

    /// A proved routine footer gives an otherwise ambiguous inline or
    /// unclosed wrapper a control context. Never count or clean examples.
    private static func substantiveQuietDelimiters(in prefix: Substring) -> [Range<String.Index>] {
        guard prefix.utf8.contains(0x3C) else { return [] }
        var context = Context()
        var colon = false
        var pending: Range<String.Index>?
        var cuts: [Range<String.Index>] = []

        func finish(at end: String.Index, close: Range<String.Index>? = nil) {
            guard let opening = pending else { return }
            pending = nil
            let payload = prefix[opening.upperBound..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !payload.isEmpty else { return }
            if let close, prefix[opening.lowerBound..<close.upperBound].utf8.elementsEqual(quietReceipt.utf8) { return }
            cuts.append(opening)
            if let close { cuts.append(close) }
        }

        for line in prefix.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            for token in line.matches(of: /(?i)<\/?quiet[ \t]*>/) {
                let leading = line[..<token.range.lowerBound]
                let close = token.output.hasPrefix("</")
                let last = leading.last(where: { !$0.isWhitespace })
                if !close, last == ":" || (last == nil && colon) { continue }
                guard leading.reversed().prefix(while: { $0 == "\\" }).count.isMultiple(of: 2) else { continue }
                var atToken = context
                if last != nil { _ = atToken.read(leading, action: false) }
                guard atToken.read(line, action: true) else { continue }

                finish(at: token.range.lowerBound, close: close ? token.range : nil)
                if !close { pending = token.range }
            }
            _ = context.read(line, action: false)
            if let last = line.last(where: { !$0.isWhitespace }) { colon = last == ":" }
        }
        finish(at: prefix.endIndex)
        return cuts
    }

    private static func removeQuietMarkup(_ cuts: [Range<String.Index>], in text: String, parts: ArraySlice<String?>,
                                          display: inout [String?]) {
        // Map the removals to the native byte offsets, even when an opening
        // or closing tag crosses a text-part seam.
        let bytes = text.utf8
        let offsets = cuts.map {
            bytes.distance(from: bytes.startIndex, to: $0.lowerBound)..<bytes.distance(from: bytes.startIndex, to: $0.upperBound)
        }
        var partStart = 0
        var cut = offsets.startIndex
        for index in parts.indices {
            let part = (parts[index] ?? "").utf8
            let partEnd = partStart + part.count
            defer { partStart = partEnd }
            guard cut < offsets.endIndex, offsets[cut].lowerBound < partEnd else { continue }
            let first = offsets[cut]
            if first.upperBound >= partEnd {
                display[index] = String(decoding: part.prefix(max(0, first.lowerBound - partStart)), as: UTF8.self)
                if first.upperBound == partEnd { cut += 1 }
                continue
            }
            var words: [UInt8] = []
            var position = partStart
            while cut < offsets.endIndex, offsets[cut].lowerBound < partEnd {
                let range = offsets[cut]
                if position < range.lowerBound {
                    words.append(contentsOf: part.dropFirst(position - partStart).prefix(range.lowerBound - position))
                }
                position = min(range.upperBound, partEnd)
                if range.upperBound > partEnd { break }
                cut += 1
            }
            words.append(contentsOf: part.dropFirst(position - partStart))
            display[index] = String(decoding: words, as: UTF8.self)
        }
    }

    /// A native text seam can introduce an example without adding a line
    /// break to the actual reply. Never use that seam to invent a suffix.
    private static func quietExample(in text: String, parts: ArraySlice<String?>, streaming: Bool) -> Range<String.Index>? {
        guard let last = text.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        let end = text.index(after: last)
        guard streaming || text[..<end].suffix(quietClose.count).lowercased() == quietClose,
              let open = text.range(of: quietOpen, options: [.backwards, .caseInsensitive]),
              let colon = text[..<open.lowerBound].lastIndex(where: { !$0.isWhitespace }),
              text[colon] == ":" else { return nil }
        let marker = open.lowerBound..<end
        guard !text[marker].contains(where: \.isNewline), quietEnvelope(text[marker], streaming: streaming),
              text[end...].prefix(while: { !$0.isNewline }).allSatisfy({ $0 == " " || $0 == "\t" }) else { return nil }

        let afterColon = text.index(after: colon)
        let gap = text[afterColon..<open.lowerBound]
        if let newline = gap.lastIndex(where: \.isNewline) {
            let indent = gap[gap.index(after: newline)...]
            return indent.count <= 3 && indent.allSatisfy { $0 == " " } ? marker : nil
        }
        let earliest = text[..<afterColon].utf8.count
        let start = text[..<open.lowerBound].utf8.count
        var boundary = 0
        for part in parts.dropLast() {
            boundary += (part ?? "").utf8.count
            guard boundary >= earliest else { continue }
            guard boundary <= start else { break }
            let indent = start - boundary
            if indent <= 3 && gap.utf8.suffix(indent).allSatisfy({ $0 == 32 }) { return marker }
        }
        return nil
    }

    /// Keep the marker in its first native part for readers that insert a
    /// paragraph break between parts. Don't change the text or part indices.
    private static func keepLiteralTogether(_ marker: Range<String.Index>, in text: String,
                                            parts: ArraySlice<String?>, display: inout [String?]) {
        let start = text[..<marker.lowerBound].utf8.count
        let end = start + text[marker].utf8.count
        var offset = 0
        for index in parts.indices {
            let bytes = (parts[index] ?? "").utf8
            let next = offset + bytes.count
            if offset <= start, start < next {
                if next >= end { return }
                display[index] = String(decoding: bytes.prefix(start - offset), as: UTF8.self) + String(text[marker])
            } else if offset > start, offset < end {
                display[index] = String(decoding: bytes.dropFirst(end - offset), as: UTF8.self)
            }
            if next >= end { return }
            offset = next
        }
    }

    /// A stock push excerpt can start inside a long one-line control. Without
    /// its opening or any block context, fall back to the native "Finished".
    static func isClippedQuietLine(_ excerpt: String) -> Bool {
        let line = excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
        return !line.contains(where: \.isNewline) && !line.hasPrefix(">") &&
            !line.contains("`") && !line.contains("\"") &&
            line.lowercased().hasSuffix(quietClose) &&
            line.range(of: quietOpen, options: .caseInsensitive) == nil
    }

    /// Suppress an empty pair, or a prefix that could still become one. Once it has
    /// real content or stops matching, show it unchanged.
    static func isEmptyTagPair(_ text: String, streaming: Bool = false) -> Bool {
        let start = text.drop(while: \.isWhitespace)
        guard start.first == "<" else { return false }
        let indent = text[..<start.startIndex].reversed().prefix { $0 == " " || $0 == "\t" }
        guard indent.count < 4, !indent.contains("\t") else { return false }

        let opening = start.dropFirst()
        guard let first = opening.first else { return streaming }
        guard first.isLetter || first == "_" || first == ":" else { return false }
        let name = opening.prefix { $0.isLetter || $0.isNumber || "_.:-".contains($0) }
        let afterName = opening[name.endIndex...]
        guard let next = afterName.first else { return streaming }
        guard next == ">" else { return false }

        let close = "</\(name)>"
        let rest = afterName.dropFirst().drop(while: \.isWhitespace)
        if rest.hasPrefix(close) { return rest.dropFirst(close.count).allSatisfy(\.isWhitespace) }
        return streaming && close.hasPrefix(rest)
    }

    private struct Context {
        var fence: OCMarkdownFence?
        var quote = false
        var example = false
        var inList = false
        var codeTicks: Int?
        var brackets = 0
        var html = HTML()

        private mutating func endParagraph() {
            quote = false
            example = false
            codeTicks = nil
            brackets = 0
        }

        mutating func read(_ line: Substring, action: Bool) -> Bool {
            if let open = fence {
                if open.closes(line) { fence = nil }
                return false
            }
            let content = line.drop(while: \.isWhitespace)
            if content.isEmpty {
                endParagraph()
                return false
            }
            if let open = OCMarkdownFence(line, inList: inList), open.marker != "`" || !open.info.contains("`") {
                fence = open
                endParagraph()
                return false
            }
            let indentation = line.prefix(while: { $0 == " " || $0 == "\t" })
            if indentation.count >= 4 || indentation.contains("\t") { return false }
            if action {
                // Attribute quotes in another control line are not prose examples.
                return !quote && !example && codeTicks == nil && brackets == 0 && !html.isOpen && !(inList && indentation.count >= 2)
            }
            if content.contains("<") || html.isOpen { html.read(String(content)) }
            let listItem = content.prefixMatch(of: /(?:[-+*]|[0-9]{1,3}[.)])\s/) != nil
            if content.hasPrefix(">") {
                quote = true
            } else if listItem || content.prefixMatch(of: /#{1,6}\s/) != nil {
                // Headings and list items break an unmarked quote continuation.
                endParagraph()
            }
            if listItem { inList = true }
            else if indentation.isEmpty { inList = false }
            example = example || content.prefixMatch(of: /(?i)(?:for example|example|template)\b/) != nil
            if content.contains(where: { "`[]".contains($0) }) { readInline(content) }
            return false
        }

        private mutating func readInline(_ line: Substring) {
            var unread = line
            while let character = unread.first {
                if character == "\\", codeTicks == nil {
                    unread = unread.dropFirst(2)
                } else if character == "`" {
                    let run = unread.prefix(while: { $0 == "`" }).count
                    if codeTicks == nil { codeTicks = run }
                    else if codeTicks == run { codeTicks = nil }
                    unread = unread.dropFirst(run)
                } else {
                    if codeTicks == nil {
                        if character == "[" { brackets += 1 }
                        if character == "]" { brackets = max(0, brackets - 1) }
                    }
                    unread = unread.dropFirst()
                }
            }
        }
    }

    /// HTML examples can cross blank lines. As with Markdown fences, text inside them is literal.
    struct HTML {
        private var comment = false
        private var depth: [String: Int] = [:]
        private var pending: String?
        var isOpen: Bool { comment || pending != nil || depth.values.contains { $0 > 0 } }

        mutating func read(_ text: String) {
            guard pending != nil || text.contains("<") || comment && text.contains(">") else { return }
            let combined = pending.map { $0 + "\n" + text } ?? text
            let content = combined.replacing(/(`+)[^`]+\1/, with: "")
            var end = content.startIndex
            let tokens = /(?is)<!--|-->|<(\/?)(blockquote|pre|code|a)\b(?:[^>"']|"[^"]*"|'[^']*')*>/
            for match in content.matches(of: tokens) {
                end = match.range.upperBound
                let token = match.output.0
                if comment { if token == "-->" { comment = false }; continue }
                if token == "<!--" { comment = true; continue }
                guard token != "-->", let tag = match.output.2?.lowercased() else { continue }
                if match.output.1?.isEmpty == false {
                    depth[tag] = max(0, (depth[tag] ?? 0) - 1)
                } else if !token.hasSuffix("/>") {
                    depth[tag, default: 0] += 1
                }
            }
            let tail = content[end...]
            pending = comment ? nil : tail.firstMatch(of: /(?is)<\/?(?:blockquote|pre|code|a)(?=\s|$)[^<>]*$/)
                .map { String($0.output) }
        }
    }
}

/// String equality folds canonically equivalent spellings, but the transcript
/// must preserve the exact bytes supplied by OpenCode.
struct OCExactReplyText: Hashable, Sendable {
    let text: String

    init(_ text: String) { self.text = text }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }

    func hash(into hasher: inout Hasher) { hasher.combine(text) }
}

/// An in-memory FIFO for pure results, including a parse that found nothing.
/// Parsing never holds the lock; two simultaneous cold lookups may both compute.
final class OCSettledReplyMemo<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private struct Store {
        var entries: [Key: (value: Value, bytes: Int)] = [:]
        var order: [Key] = []
        var bytes = 0
    }

    private let store = Mutex(Store())
    private let limit: Int
    private let budget: Int

    init(limit: Int, bytes: Int) {
        self.limit = limit
        budget = bytes
    }

    func value(for key: Key, bytes: Int, make: () -> Value) -> Value {
        guard limit > 0, bytes <= budget else { return make() }
        // Look up the entry wrapper so a cached Optional.none is also a hit.
        if let entry = store.withLock({ $0.entries[key] }) { return entry.value }
        let value = make()
        return store.withLock { store in
            if let entry = store.entries[key] { return entry.value }
            while store.order.count >= limit || store.bytes > budget - bytes {
                let old = store.order.removeFirst()
                store.bytes -= store.entries.removeValue(forKey: old)?.bytes ?? 0
            }
            store.entries[key] = (value, bytes)
            store.order.append(key)
            store.bytes += bytes
            return value
        }
    }
}

/// A fence closes only on the same marker with at least as many characters.
struct OCMarkdownFence {
    let marker: Character
    let length: Int
    let indent: Int
    let info: Substring
    let listContentIndent: Int?

    init?(_ line: Substring, inList: Bool = false, listContentIndent: Int? = nil) {
        let spaces = line.prefix { $0 == " " }.count
        guard spaces <= 3 || inList else { return nil }
        indent = listContentIndent ?? spaces
        self.listContentIndent = listContentIndent
        let body = line.dropFirst(spaces)
        guard let marker = body.first, marker == "`" || marker == "~" else { return nil }
        let length = body.prefix { $0 == marker }.count
        guard length >= 3 else { return nil }
        self.marker = marker
        self.length = length
        info = body.dropFirst(length)
    }

    func closes(_ line: Substring) -> Bool {
        guard let end = Self(line, inList: indent > 3) else { return false }
        return end.marker == marker && end.length >= length && end.info.allSatisfy(\.isWhitespace)
    }
}
