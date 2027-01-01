import Foundation

struct OCPushRequest: Equatable, Sendable {
    enum Kind: String, Hashable, Sendable { case permission, form }

    struct Anchor: Hashable, Sendable {
        let sessionID: String
        let requestID: String
        let kind: Kind
    }

    let conversationID: String
    let sessionID: String
    let requestID: String
    let kind: Kind

    var anchor: Anchor { Anchor(sessionID: sessionID, requestID: requestID, kind: kind) }

    enum Status: Equatable, Sendable { case pending, absent, unavailable }

    func status(from rows: [OCValue]?) -> Status {
        guard let rows else { return .unavailable }
        return isPending(in: rows) ? .pending : .absent
    }

    func isPending(in rows: [OCValue]) -> Bool {
        rows.contains { $0["sessionID"].string == sessionID && $0["id"].string == requestID }
    }
}

/// Coalesce each stage to one check per reconnect or explicit refresh. A stage
/// can still recover on a future real signal, regardless of previous failures.
struct OCPushRequestAttempts {
    enum Stage: Hashable { case locate, reveal }

    private struct Stamp {
        let connection: UInt64
        let refresh: UInt64
    }
    private var lastCheck: [Stage: Stamp] = [:]

    func canCheck(_ stage: Stage, connection: UInt64, refresh: UInt64) -> Bool {
        guard let last = lastCheck[stage] else { return true }
        return connection > last.connection || (connection == last.connection && refresh > last.refresh)
    }

    mutating func checked(_ stage: Stage, connection: UInt64, refresh: UInt64) {
        guard canCheck(stage, connection: connection, refresh: refresh) else { return }
        lastCheck[stage] = Stamp(connection: connection, refresh: refresh)
    }
}

extension OCPushMessage {
    private var requestKind: OCPushRequest.Kind? {
        guard version == 1, let kind = OCPushRequest.Kind(rawValue: type),
              kind != .form || data["kind"].string == "question" else { return nil }
        return kind
    }

    var requestTarget: OCPushRequest? {
        guard let kind = requestKind, let sessionID, !sessionID.isEmpty,
              let owner = data["replySessionID"].string, !owner.isEmpty, owner != "global",
              let id, !id.isEmpty, data[kind == .permission ? "requestID" : "formID"].string == id
        else { return nil }
        return OCPushRequest(conversationID: sessionID, sessionID: owner, requestID: id, kind: kind)
    }

    var isTimeSensitive: Bool {
        // Other plugins can also use OpenCode's attention level, including for
        // morning summaries. Those must not interrupt Focus as a live request.
        (attention && requestKind != nil) || isOwnerActionFailure
    }

    private var isOwnerActionFailure: Bool {
        version == 1 && attention && type == "turn" && data["outcome"].string == "failed"
    }

    var notificationTitle: String? {
        if isOwnerActionFailure { return String(localized: "Unbound needs you") }
        guard requestKind != nil else { return title }
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? String(localized: "Unbound needs you") : String(localized: "\(name) needs you")
    }

    /// One short preview for a notification. OpenCode's own body says only that a turn
    /// finished or which tool needs permission; `data` carries what the alert is about.
    /// Keep a server plugin's formatting, apart from terminal reply markup.
    var notificationBody: String? {
        guard type != "clear", let body, !body.isEmpty else { return nil }
        if isOwnerActionFailure { return String(localized: "Open Unbound to continue.") }
        switch type {
        case "turn" where body == "Finished":
            guard let text = data["text"].string else { return body }
            let excerpt = text.unicodeScalars.count >= Self.excerptLength
            let clipped = excerpt ? OCReplyMarkup.afterClippedAction(in: text) : nil
            let reply = clipped ?? text
            guard !excerpt || !OCReplyMarkup.isClippedQuietLine(reply) else { return body }
            let words = OCReplyMarkup.quietParts([reply], streaming: false).display[0] ?? ""
            guard !OCReplyMarkup.isEmptyTagPair(words) else { return body }
            let shown = OCReplyMarkup.actions(in: words, streaming: false)?.display ?? words
            return Self.preview(shown, excerpt: excerpt && clipped == nil) ?? body
        case "turn" where body == "Failed":
            guard let reason = data["error"]["message"].string.flatMap({ Self.preview($0) }) else { return body }
            return "Failed: " + reason
        case "turn" where data["outcome"].string == "succeeded":
            let shown = OCReplyMarkup.quietParts([body], streaming: false).display[0] ?? ""
            return shown.isEmpty ? "Finished" : shown
        case "permission":
            let resources = data["resources"].array.compactMap(\.string)
            guard let first = resources.first, first != "*", !first.isEmpty else { return body }
            let others = max(data["resourceCount"].int ?? 0, resources.count) - 1
            return body + "\n" + String(first.prefix(200)) + (others > 0 ? " and \(others) more" : "")
        default:
            return body
        }
    }

    // OpenCode 2.6.6 sends the last 500 characters of a longer reply.
    private static let excerptLength = 500

    /// Plain text from a Markdown excerpt that can start in the middle of a sentence.
    private static func preview(_ markdown: String, excerpt: Bool? = nil) -> String? {
        var text = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        if excerpt ?? (markdown.unicodeScalars.count >= excerptLength) {
            let opening = text.prefix(text.count / 2)
            if let start = opening.firstRange(of: /\n+|[.!?]\s+/) {
                text = String(text[start.upperBound...])
            } else {
                text = "…" + text
            }
        }
        var isCode = false
        let lines = text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            var line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                isCode.toggle()
                return nil
            }
            guard line.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
            if isCode || OCReplyMarkup.isQuiet(line, streaming: false) { return line }
            line.replace(/^(#{1,6}|>)\s+/, with: "")
            line.replace(/^[-*+]\s+/, with: "• ")
            let options = AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
            guard let parsed = try? AttributedString(markdown: line, options: options) else { return line }
            return String(parsed.characters)
        }
        let result = lines.joined(separator: "\n")
        guard !result.isEmpty else { return nil }
        return result.count > 300 ? result.prefix(299).trimmingCharacters(in: .whitespaces) + "…" : result
    }
}
