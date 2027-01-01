import Foundation

extension OCMessagePart {
    var transcriptText: String? {
        guard type == "text", let text, text.contains(where: { !$0.isWhitespace }) else { return nil }
        return text
    }

    /// Reasoning isn't part of reply prose. Tools and other native records
    /// delimit it; whitespace-only text still contributes its own line breaks.
    static func quietSource(_ raw: OCValue) -> String? {
        if raw["type"] == "text" { return raw["text"].string ?? "" }
        return raw["type"] == "reasoning" ? "" : nil
    }
}

extension OCMessagePart {
    var isAnsweredQuestion: Bool {
        guard type == "tool", raw["name"] == "question" else { return false }
        let state = raw["state"]
        return state["status"] == "completed" ||
            (state["status"] == "error" && state["error"]["message"] == .string(OCSessionClient.skippedQuestion))
    }

    /// Native question history carries the tool input rather than the form fields.
    var isNativeMockupQuestion: Bool {
        guard type == "tool", raw["name"] == "question" else { return false }
        let questions = raw["state"]["input"]["questions"].array
        guard questions.count == 1, let question = questions.first, question["header"] == "Mockup review",
              let description = question["question"].string else { return false }
        return OCArtifactViewLink.mockupReviewReader(in: description) != nil
    }
}

extension OCMessage {
    struct PlainReplyText {
        let words: String?
    }

    /// A single native text part without a `<` byte cannot contain reply
    /// controls. Keep blank text distinct from a reply that needs parsing.
    var plainReplyText: PlainReplyText? {
        guard type == "assistant" else { return nil }
        let content = raw["content"].array
        guard content.count == 1, let part = content.first, part["type"] == "text",
              let text = part["text"].string, !text.utf8.contains(0x3C) else { return nil }
        return PlainReplyText(words: text.contains(where: { !$0.isWhitespace }) ? text : nil)
    }

    /// What a part of a reply says to the owner. Nil for a quiet reply and for buttons without text.
    func words(in part: OCMessagePart, keepingEmptyTagAnchor: Bool = false) -> String? {
        guard type == "assistant" else { return part.transcriptText }
        guard part.type == "text", part.text != nil else { return nil }
        if let plainReplyText { return part.id == "\(id)-0" ? plainReplyText.words : nil }
        return OCNormalizedReply(self, hidingEmptyTags: !keepingEmptyTagAnchor).words(in: part)
    }

    var hasConversationContent: Bool {
        switch type {
        case "user":
            return text?.contains(where: { !$0.isWhitespace }) == true || !raw["files"].array.isEmpty
        case "assistant":
            if retryAttempt != nil || raw["error"] != .null || hasConversationToolFiles { return true }
            return parts.contains { $0.transcriptText != nil && words(in: $0) != nil }
        case "idle": return outcome == "failed" || outcome == "interrupted"
        default: return false
        }
    }
}

/// Keeps the same text source for bubbles, quick actions, and the final
/// payload used by New. Parts keep their native IDs and tool boundaries.
struct OCNormalizedReply {
    private let parts: [OCMessagePart]
    /// Nil is a native boundary; an empty part contributes no visible words.
    private let text: [String?]
    private let streaming: Bool
    let hasQuietSuffix: Bool
    let hasCanonicalQuietSuffix: Bool

    init(_ message: OCMessage, hidingEmptyTags: Bool = true) {
        let parts = message.parts
        let streaming = message.finish == nil
        let quiet = OCReplyMarkup.quietParts(parts.map { OCMessagePart.quietSource($0.raw) }, streaming: streaming)
        let text: [String?] = quiet.display.map { part in
            part.flatMap { words in
                guard words.contains(where: { !$0.isWhitespace }) else { return "" }
                // A quiet-looking part that survived the context check is
                // literal, even if it is empty and split out from a code block.
                if hidingEmptyTags, !OCReplyMarkup.isQuiet(words, streaming: streaming),
                   OCReplyMarkup.isEmptyTagPair(words, streaming: streaming) { return "" }
                return words
            }
        }
        self.parts = parts
        self.text = text
        self.streaming = streaming
        self.hasQuietSuffix = quiet.hasSuffix
        self.hasCanonicalQuietSuffix = quiet.canonical
    }

    var actionCandidates: (last: String, tags: [String], hasWords: Bool)? {
        guard !streaming else { return nil }
        let start = parts.lastIndex(where: { $0.type == "tool" }).map { $0 + 1 } ?? 0
        let final = text[start...]
        guard let last = final.reversed().compactMap({ $0 }).first(where: { !$0.isEmpty }) else { return nil }
        guard final.contains(where: { $0.map(OCReplyMarkup.containsActionMarker) == true }) else {
            return (last, [], true)
        }
        let markup = OCReplyMarkup.actions(in: text, streaming: false)
        let tags = final.indices.flatMap { markup[$0]?.tags ?? [] }
        let hasWords = final.indices.contains { !(markup[$0]?.display ?? text[$0] ?? "").isEmpty }
        return (last, tags, hasWords)
    }

    func words(in part: OCMessagePart) -> String? {
        guard let index = parts.firstIndex(where: { $0.id == part.id }), let raw = text[index] else { return nil }
        let shown = OCReplyMarkup.containsActionMarker(raw)
            ? OCReplyMarkup.actions(in: text, streaming: streaming)[index]?.display ?? raw : raw
        return shown.isEmpty ? nil : shown
    }
}

/// OpenCode opens a child session with its own framing line. Present the work
/// as a brief so it never reads as something the owner typed.
enum OCTaskBrief {
    private static let framing = "You are a subagent spawned by another session."

    /// Only a task's own conversation starts with OpenCode's line. Anywhere else the owner typed it.
    static func text(_ message: String?, inTask: Bool) -> String? {
        guard inTask, let message, message.hasPrefix(framing) else { return nil }
        let brief = message.dropFirst(framing.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return brief.isEmpty ? nil : brief
    }

    /// A suggestion the owner started, without the rules Proactive puts around it for the agent.
    static func suggestion(_ message: String?) -> String? {
        guard let message, message.hasPrefix("The owner pressed Start on this suggestion"),
              let start = message.range(of: "<suggestion>\n"),
              let end = message.range(of: "\n</suggestion>\n", options: .backwards),
              start.upperBound <= end.lowerBound else { return nil }
        // Each line stands on its own, and a single break would join them.
        let lines = message[start.upperBound..<end.lowerBound].split(whereSeparator: \.isNewline)
        return lines.isEmpty ? nil : lines.joined(separator: "\n\n")
    }
}
