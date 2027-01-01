import Foundation

/// The owner's new version of a message already sent. OpenCode keeps both. The model never sees a message's metadata,
/// so which message this replaces is said in the message itself. The app uses the link to show the new version in place.
struct OCCorrection: Codable, Equatable, Sendable {
    static let key = "unbound.correction"
    private static let opening = "Edited message. This replaces my "
    private static let instructions = ", so follow this version and not the old one. The old one said:"

    let messageID: String
    let quote: String
    let date: Date?

    init(messageID: String, text: String, date: Date?) {
        self.messageID = messageID
        quote = OCReplyTo.shortened(text)
        self.date = date
    }

    /// What the model reads: which message no longer counts, then the owner's new words.
    func prompt(_ words: String) -> String {
        let which = date == nil ? "earlier message" : "message" + OCReplyTo.when(date)
        return OCReplyTo.quoting(quote, after: Self.opening + which + Self.instructions, words)
    }

    var metadata: OCValue { ["messageID": .string(messageID)] }

    static func replaced(by row: OCValue) -> String? { OCMessage.metadata(row)[key]["messageID"].string }

    /// The owner's own words, without what is there for the model.
    static func words(in row: OCValue, text: String) -> String? {
        guard replaced(by: row) != nil, text.hasPrefix(opening) else { return nil }
        return OCReplyTo.quoted(text)?.words
    }

    struct DisplayEdit {
        let target: String
        let quote: String

        func matches(_ words: String) -> Bool { quote == OCReplyTo.shortened(words) }
    }

    /// A link alone can't suppress an existing message. Require an owner edit with readable replacement words.
    static func displayEdit(_ row: OCMessage) -> DisplayEdit? {
        guard row.type == "user", let target = replaced(by: row.raw), !target.isEmpty, target != row.id,
              OCMessage.sentByOwner(row.raw), OCMessage.agentOrigin(row.raw) == nil,
              let text = row.text, text.hasPrefix(opening),
              let end = text.firstIndex(of: "\n"), text[..<end].hasSuffix(instructions),
              let quoted = OCReplyTo.quoted(text),
              !quoted.quote.isEmpty, row.ownText?.contains(where: { !$0.isWhitespace }) == true else { return nil }
        return DisplayEdit(target: target, quote: quoted.quote)
    }
}

/// A file of the original that goes with its correction. OpenCode has it already, so it is passed on, not sent again.
struct OCKeptFile: Codable, Equatable, Sendable {
    let uri: String
    let mime: String
    let name: String?

    init?(_ file: OCMessageAttachment) {
        guard let uri = file.raw["uri"].string ?? file.raw["data"].string.map({ "data:\(file.mimeType);base64,\($0)" }) else { return nil }
        self.uri = uri
        mime = file.mimeType
        name = file.name
    }

    var raw: OCValue {
        var raw: OCValue = ["uri": .string(uri), "mime": .string(mime)]
        if let name { raw["name"] = .string(name) }
        return raw
    }
}

#if !os(watchOS)
/// An edit in the message box, with the draft that it moved aside.
struct OCEditing: Codable, Equatable, Sendable {
    let correction: OCCorrection
    let kept: [OCKeptFile]
    /// What the message said. Nil when a correction that wasn't sent is edited again, which always goes.
    let words: String?
    let pastes: [String]
    var draft: OCDraftFile.Written

    func isUnchanged(in composer: OCDraftFile) -> Bool {
        composer.files.isEmpty && (composer.pastes ?? []).map(\.text) == pastes
            && composer.text.trimmingCharacters(in: .whitespacesAndNewlines) == words?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension OCMessage {
    /// Whether the owner wrote these words here. In a task, an unsigned message can be the coordinator's.
    func isEditable(sender: String?, inTask: Bool) -> Bool {
        guard type == "user", sender == nil, !inTask || OCMessage.sentByOwner(raw), let text else { return false }
        return Self.metadata(raw)[OCSentComments.key] == .null && Self.metadata(raw)[OCVisitorFeedbackBatch.key] == .null
            && OCMessageView.hasActionText(OCSentText.read(raw, text: text).own)
    }
}
#endif
