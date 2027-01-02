import Foundation

/// The message an answer is about. OpenCode never shows a message's metadata to the model, so the
/// quote travels in the message itself. The metadata only lets the app draw it and find the original.
struct OCReplyTo: Codable, Equatable, Sendable {
    static let key = "unbound.replyTo"
    private static let opening = "In reply to "

    let messageID: String
    /// The text within a reply that has several.
    let partID: String
    let mine: Bool
    /// Another agent's message names its sender, so a reply does not claim the chat wrote it.
    let sender: String?
    let quote: String
    let date: Date?

    init(messageID: String, partID: String, mine: Bool, sender: String? = nil, text: String, date: Date?) {
        self.messageID = messageID
        self.partID = partID
        self.mine = mine
        self.sender = sender?.isEmpty == false ? sender : nil
        quote = Self.shortened(text)
        self.date = date
    }

    private static let planPrefix = "plan:"

    #if !os(watchOS)
    /// A piece of the project's plan, quoted by its name. The model finds the rest in its ledger.
    init(plan: OCPlan.Ledger) {
        self.init(messageID: Self.planPrefix + plan.id, partID: Self.planPrefix + plan.id, mine: false, text: plan.title, date: nil)
    }
    #endif

    private var ledger: String? {
        messageID.hasPrefix(Self.planPrefix) ? String(messageID.dropFirst(Self.planPrefix.count)) : nil
    }

    /// A plan quote points at the plan ledger, not at a message in the chat.
    var isPlan: Bool { ledger != nil }

    /// A long message keeps its beginning and its end, where the point and the question usually are.
    static func shortened(_ text: String, start: Int = 800, end: Int = 400) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > start + end else { return text }
        return "\(text.prefix(start))\n…\n\(text.suffix(end))"
    }

    private var senderName: String? {
        sender.map { $0.hasPrefix("From ") ? String($0.dropFirst(5)) : $0 }
    }

    var name: String {
        if ledger != nil { return String(localized: "Plan") }
        if let sender { return sender }
        return mine ? String(localized: "You") : "Unbound"
    }

    var announcement: String {
        if ledger != nil { return String(localized: "About this plan") }
        if let senderName { return String(localized: "Replying to a message from \(senderName)") }
        return mine ? String(localized: "Replying to your message") : String(localized: "Replying to Unbound")
    }

    /// What the model reads: whose message this answers, its words, then the owner's.
    func prompt(_ words: String) -> String {
        let whose: String
        if let ledger { whose = "the plan in ledger \(ledger)" }
        else if let senderName { whose = "a message from " + senderName }
        else { whose = (mine ? "my" : "your") + " message" }
        return Self.quoting(quote, after: Self.opening + whose + Self.when(date) + ":", words)
    }

    static func when(_ date: Date?) -> String {
        date.map { " from " + $0.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: Locale(identifier: "en_US"))) } ?? ""
    }

    static func quoting(_ quote: String, after opening: String, _ words: String) -> String {
        let lines = quote.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }
        return ([opening] + lines + ["", words]).joined(separator: "\n")
    }

    /// Takes `quoting` apart again.
    static func quoted(_ text: String) -> (quote: String, words: String)? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst()
        let quoted = lines.prefix { $0.hasPrefix(">") }
        guard !quoted.isEmpty else { return nil }
        return (quoted.map { $0.dropFirst($0.hasPrefix("> ") ? 2 : 1) }.joined(separator: "\n"),
                lines.dropFirst(quoted.count + 1).joined(separator: "\n"))
    }

    var metadata: OCValue {
        var fields: OCValue = ["messageID": .string(messageID), "partID": .string(partID),
                               "from": .string(ledger != nil ? "plan" : mine ? "user" : "assistant")]
        if let sender { fields["sender"] = .string(sender) }
        return fields
    }

    /// The quote and the owner's own words in a message that carries both.
    static func read(_ row: OCValue, text: String?) -> (reply: OCReplyTo, words: String)? {
        let details = OCMessage.metadata(row)[key]
        guard let messageID = details["messageID"].string, let text, text.hasPrefix(opening),
              let (quote, words) = quoted(text) else { return nil }
        return (.init(messageID: messageID, partID: details["partID"].string ?? messageID,
                      mine: details["from"].string == "user", sender: details["sender"].string, text: quote, date: nil),
                words.trimmingCharacters(in: .newlines))
    }
}
