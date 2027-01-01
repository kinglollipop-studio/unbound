import Foundation

enum OCReplySpeechText {
    static func words(_ source: String) -> String {
        spokenMarkdown(OCReplyFollowUpText.visibleText(source, streaming: false))
    }

    static func spokenMarkdown(_ markdown: String) -> String {
        blocks(markdown, quoteDepth: 0).joined(separator: "\n")
    }

    /// Keep the same block boundaries as the transcript. Quotes contain their own Markdown.
    private static func blocks(_ markdown: String, quoteDepth: Int) -> [String] {
        OCTranscriptBlock.parse(markdown).flatMap { block -> [String] in
            switch block {
            case .heading(_, let text), .item(_, _, let text), .prose(let text):
                return lines(text)
            case .quote(let text):
                return quoteDepth < 8 ? blocks(text, quoteDepth: quoteDepth + 1) : []
            case .table, .rule, .code, .drawing, .pictures:
                return []
            }
        }
    }

    private static func lines(_ text: String) -> [String] {
        var inParagraph = false
        let prose = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).filter { line in
            // Only a separate indented block is code. Indentation in an open
            // paragraph can belong to a Markdown link and must reach the parser.
            if line.allSatisfy(\.isWhitespace) { inParagraph = false; return true }
            if !inParagraph, line.hasPrefix("    ") || line.hasPrefix("\t") { return false }
            inParagraph = true
            return true
        }.joined(separator: "\n")
        let styled = String(OCTranscriptBlock.styled(prose).characters)
        return styled.split(whereSeparator: \.isNewline).compactMap { line in
            // Markdown already removed destinations from labelled links. Remove naked URLs and
            // URL-shaped labels too, retaining only punctuation at the end of a bare URL.
            let cleaned = String(line)
                .replacingOccurrences(of: #"(?i)<(?:[a-z][a-z0-9+.-]*://|www\.)[^\s<>]+>"#,
                                      with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(?i)(?:[a-z][a-z0-9+.-]*://|www\.)[^\s<>]+?([.,!?;:]*)(?=\s|[<>]|$)"#,
                                      with: "$1", options: .regularExpression)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: #" +([.,!?;:])"#, with: "$1", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.contains(where: { $0.isLetter || $0.isNumber }) ? cleaned : nil
        }
    }
}

/// Auto-reading follows just one live execution. Snapshots, pagination, and
/// stream reconnects never contribute words to it.
struct OCLiveReplySpeech {
    struct Reply: Equatable {
        let id: String
        let words: String
    }

    private struct Step {
        let id: String
        var text: [Int: String] = [:]
        var finished = false
    }

    private var session: String?
    private var step: Step?
    // The high-water mark from the current workspace, not from transcript history.
    private var latest: [String: Int] = [:]

    mutating func reset() {
        session = nil
        step = nil
    }

    mutating func reset(in id: String) {
        if session == id { reset() }
    }

    mutating func accept(_ event: OCValue, in visibleSession: String?) -> Reply? {
        let data = event["data"]
        let durable = event["durable"]
        guard let id = visibleSession, data["sessionID"].string == id,
              durable["aggregateID"].string == id, let sequence = durable["seq"].int,
              let kind = event["type"].string else { return nil }
        guard sequence > (latest[id] ?? -1) else { return nil }
        switch kind {
        case "session.execution.started":
            reset()
            session = id
        case "session.step.started" where session == id:
            step = data["assistantMessageID"].string.map { Step(id: $0) }
        case "session.text.ended" where session == id:
            if let message = data["assistantMessageID"].string, step?.id == message,
               let ordinal = data["ordinal"].int, let text = data["text"].string {
                step?.text[ordinal] = text
            }
        case "session.step.ended" where session == id:
            if let message = data["assistantMessageID"].string, step?.id == message {
                step?.finished = data["finish"].string == "stop"
            }
        case "session.step.failed" where session == id:
            step = nil
        case "session.execution.succeeded" where session == id:
            let finished = step
            reset()
            latest[id] = sequence
            guard let finished, finished.finished else { return nil }
            let parts = finished.text.sorted { $0.key < $1.key }.map { Optional($0.value) }
            let display = OCReplyMarkup.quietParts(parts, streaming: false).display.compactMap { $0 }
            let words = display.filter { !OCReplyMarkup.isEmptyTagPair($0) }.map {
                OCReplySpeechText.spokenMarkdown(OCReplyFollowUpText.withoutQuickActions($0, streaming: false))
            }.filter { !$0.isEmpty }.joined(separator: "\n")
            return words.isEmpty ? nil : .init(id: finished.id, words: words)
        case "session.execution.failed", "session.execution.interrupted":
            if session == id { reset() }
        default:
            return nil
        }
        latest[id] = sequence
        return nil
    }
}
