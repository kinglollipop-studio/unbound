import Foundation
import CryptoKit

struct OCReplyFollowUp: Equatable, Sendable {
    enum Kind: String, Sendable { case chat, task }

    let label: String
    let request: String
    let kind: Kind

    // Two devices accepting the same offer use the same stock prompt ID.
    // Length prefixes keep distinct sessions, messages and labels unambiguous.
    func deliveryID(in channel: String, replyingTo message: String) -> String {
        // Mutually exclusive replies share one receipt. Stock rejects re-use
        // with different text if two devices pick different answers.
        let fields = ["reply-action-v1", channel, message, kind.rawValue]
        let bytes = fields.map { "\($0.utf8.count):\($0)" }.joined().utf8
        return "msg_" + SHA256.hash(data: Data(bytes)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func taskSessionID(in channel: String, replyingTo message: String) -> String {
        "ses_" + deliveryID(in: channel, replyingTo: message).dropFirst(4)
    }
}

struct OCReplyFollowUps: Equatable {
    let messageID: String
    let actions: [OCReplyFollowUp]

    private struct OfferText: Hashable, Sendable {
        let parts: [OCExactReplyText?]
        let lastTool: Int?
        let requiringTask: Bool
    }

    private static let settledOffers = OCSettledReplyMemo<OfferText, [OCReplyFollowUp]>(
        limit: 512, bytes: 4 * 1024 * 1024
    )

    static func latest(in rows: [OCMessage]) -> Self? {
        // Native history may include a successful idle receipt after the reply.
        // Only the last reply may still have an immediately sendable chat action.
        return rows.last(where: { $0.type != "idle" || $0.outcome != "succeeded" }).flatMap { offer(in: $0) }
    }

    static func offer(in message: OCMessage, requiringTask: Bool = false) -> Self? {
        guard message.type == "assistant", message.finish == "stop", message.raw["error"] == .null,
              message.retryAttempt == nil, message.outcome == nil || message.outcome == "succeeded" else { return nil }
        // A historical scan repeats on view updates. Key only the immutable text
        // and native boundaries; eligibility above and task receipts remain live.
        let content = message.raw["content"].array
        let parts = content.map { OCMessagePart.quietSource($0).map(OCExactReplyText.init) }
        let input = OfferText(parts: parts, lastTool: content.lastIndex { $0["type"] == "tool" }, requiringTask: requiringTask)
        let bytes = parts.reduce(parts.count * MemoryLayout<OCExactReplyText?>.stride) { $0 + 2 * ($1?.text.utf8.count ?? 0) }
        let actions = settledOffers.value(for: input, bytes: bytes) {
            guard !requiringTask || parts.contains(where: {
                $0.map { OCReplyMarkup.containsActionMarker($0.text) } == true
            }) else { return [] }
            let parsed = Self.actions(in: message)
            return !requiringTask || parsed.contains(where: { $0.kind == .task }) ? parsed : []
        }
        return actions.isEmpty ? nil : Self(messageID: message.id, actions: actions)
    }

    static func actions(in message: OCMessage) -> [OCReplyFollowUp] {
        // Transcript visibility inspects every loaded reply, but only a
        // request for actions needs to parse the offer.
        guard let final = OCNormalizedReply(message).actionCandidates else { return [] }
        if !final.tags.isEmpty {
            return final.hasWords ? OCReplyFollowUpText.taggedActions(final.tags) : []
        }
        // An ordinary question is still an offer only at the very end.
        return OCReplyFollowUpText.naturalAction(in: final.last).map { [$0] } ?? []
    }
}

struct OCReplyFollowUpText {
    let display: String
    let actions: [OCReplyFollowUp]
    var action: OCReplyFollowUp? { actions.count == 1 ? actions.first : nil }

    init(_ text: String, streaming: Bool = false) {
        let parsed = Self.parse(text, streaming: streaming)
        display = parsed.display
        // A partial tag can be concealed while the server streams. Only a
        // complete, settled turn may expose a button.
        actions = streaming ? [] : parsed.actions
    }

    static func visibleText(_ text: String, streaming: Bool) -> String {
        let shown = OCReplyMarkup.quietParts([text], streaming: streaming).display[0] ?? ""
        return OCReplyMarkup.isEmptyTagPair(shown, streaming: streaming) ? "" : withoutQuickActions(shown, streaming: streaming)
    }

    static func hidesPart(_ text: String, streaming: Bool, hidingEmptyTags: Bool = true) -> Bool {
        OCReplyMarkup.hidesPart(text, streaming: streaming, hidingEmptyTags: hidingEmptyTags)
    }

    static func withoutQuickActions(_ text: String, streaming: Bool) -> String {
        OCReplyMarkup.actions(in: text, streaming: streaming)?.display ?? text
    }

    static func isQuiet(_ text: String, streaming: Bool) -> Bool {
        OCReplyMarkup.isQuiet(text, streaming: streaming)
    }

    private static func parse(_ text: String, streaming: Bool) -> (display: String, actions: [OCReplyFollowUp]) {
        if let markup = OCReplyMarkup.actions(in: text, streaming: streaming) {
            return (markup.display, streaming ? [] : taggedActions(markup.tags))
        }
        return (text, streaming ? [] : naturalAction(in: text).map { [$0] } ?? [])
    }

    fileprivate static func taggedActions(_ tags: [String]) -> [OCReplyFollowUp] {
        guard tags.count <= 3 else { return [] }
        let actions = tags.compactMap(tagged)
        let distinct = Set(actions.map { $0.label.lowercased() })
        return actions.count == tags.count && distinct.count == actions.count ? actions : []
    }

    fileprivate static func naturalAction(in text: String) -> OCReplyFollowUp? {
        guard text.last(where: { !$0.isWhitespace }) == "?" else { return nil }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard let last = lines.lastIndex(where: { !$0.allSatisfy(\.isWhitespace) }) else { return nil }
        let tail = lines[last].trimmingCharacters(in: .whitespaces)
        let offer = /(?i)(?:^|[.!]\s+)(?:want me to|would you like me to|should i)\s+([^!?;]+)\?$/
        let ambiguous = /(?i)\b(?:or|and|then|either|alternatively|otherwise|maybe|perhaps|if|unless)\b|\b(?:anything|something|whatever)(?: else)?\b|\s\/\s/
        guard tail.dropLast().contains("?") == false,
              tail.firstMatch(of: /(?i)(?:^\d+\.|\b(?:e\.g|i\.e|ex)\.)\s+(?:want me to|would you like me to|should i)\b/) == nil,
              let phrase = tail.firstMatch(of: offer)?.1.trimmingCharacters(in: .whitespaces),
              phrase.firstMatch(of: ambiguous) == nil,
              !tail.contains(where: { "`\"“”[]<>".contains($0) }),
              tail.firstMatch(of: /(?i)^(?:for example|example|template)\b/) == nil,
              allowsOffer(lines, at: last, in: text) else { return nil }
        let request = phrase.prefix(1).uppercased() + phrase.dropFirst()
        guard request.count >= 4, request.split(separator: " ").count > 1 else { return nil }
        return makeAction(label: request, request: request, kind: .chat)
    }

    private static func allowsOffer(_ lines: [Substring], at index: Int, in text: String) -> Bool {
        guard !lines[index].hasPrefix("    "), !lines[index].hasPrefix("\t"),
              case .prose? = OCTranscriptBlock.parse(text).last else { return false }
        // Markdown quotes can continue on unmarked lines in the same paragraph.
        // Keep examples, inline code and wrapped links out of the action parser.
        let paragraph = lines[..<index].reversed().prefix { !$0.allSatisfy(\.isWhitespace) }
        guard !paragraph.contains(where: {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.firstMatch(of: /(?i)^(?:for example|example|template)\b/) != nil ||
                line.hasPrefix(">") || line.contains(where: { "[`\"“".contains($0) })
        }) else { return false }
        return !hasOpenMarkup(in: String(text[..<lines[index].startIndex]))
    }

    /// Rejects only HTML container tags or comments left unclosed before the offer,
    /// ignoring fenced code/drawing blocks, inline code spans and plain `-->` arrows.
    private static func hasOpenMarkup(in text: String) -> Bool {
        var context = OCReplyMarkup.HTML()
        for block in OCTranscriptBlock.parse(text) {
            switch block {
            case .prose(let s), .quote(let s), .heading(_, let s), .item(_, _, let s): context.read(s)
            case .table, .rule, .code, .drawing, .pictures: continue
            }
        }
        return context.isOpen
    }

    private static func tagged(_ text: String) -> OCReplyFollowUp? {
        if let match = text.wholeMatch(of: /(?i)<quick_action\s+label\s*=\s*"([^"<>]+)"(?:\s+kind\s*=\s*"(chat|task)")?\s*>([^<>]*)<\/quick_action>/) {
            let kind = match.2.flatMap { OCReplyFollowUp.Kind(rawValue: $0.lowercased()) } ?? .chat
            return makeAction(label: decode(match.1), request: decode(match.3), kind: kind)
        }
        if let match = text.wholeMatch(of: /(?i)<quick_action\s+kind\s*=\s*"(chat|task)"\s+label\s*=\s*"([^"<>]+)"\s*>([^<>]*)<\/quick_action>/),
           let kind = OCReplyFollowUp.Kind(rawValue: match.1.lowercased()) {
            return makeAction(label: decode(match.2), request: decode(match.3), kind: kind)
        }
        return nil
    }

    private static func makeAction(label: String, request: String, kind: OCReplyFollowUp.Kind) -> OCReplyFollowUp? {
        guard (1...64).contains(label.count), (1...1024).contains(request.count),
              label.contains(where: { $0.isLetter || $0.isNumber }),
              !label.hasPrefix("/"), !label.hasPrefix("@"), !request.hasPrefix("@"),
              !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !request.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !label.contains(where: { "<>`".contains($0) }), !request.contains(where: { "<>`".contains($0) }),
              !request.hasPrefix("/"), kind == .task || request == label
        else { return nil }
        return OCReplyFollowUp(label: label, request: request, kind: kind)
    }

    private static func decode(_ value: Substring) -> String {
        value.replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
