import Foundation

/// A long paste, shown as a small block instead of filling the message box.
struct OCPastedText: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let text: String
    let lines: Int

    init(_ text: String, id: UUID = UUID()) {
        self.id = id
        self.text = text
        lines = Self.lineCount(text)
    }

    static func isLong(_ text: String) -> Bool {
        text.utf8.count > 1_000 && text.count > 1_000 || lineCount(text) > 15
    }

    private static func lineCount(_ text: String) -> Int {
        let bytes = text.utf8
        let breaks = bytes.count { $0 == UInt8(ascii: "\n") }
        return bytes.last == UInt8(ascii: "\n") ? max(1, breaks) : breaks + 1
    }

    /// The first words, enough to fill a block.
    var opening: String {
        text.drop(while: \.isWhitespace).prefix(160).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    var size: String {
        lines > 1 ? String(localized: "\(lines) lines") : String(localized: "\(text.count) characters")
    }
}

/// What the owner sent, taken apart again: the quoted message, the long pastes and the typed words.
/// OpenCode never shows a message's metadata to the model, so all of it travels in the text.
/// The metadata only lets the app draw it.
struct OCSentText: Equatable, Sendable {
    static let pastesKey = "unbound.pastes"
    private static let start = "<pasted_text>\n"
    private static let end = "\n</pasted_text>"

    var reply: OCReplyTo?
    var pastes: [String] = []
    var words: String
    /// Set when the words are comments on an artifact, which show as a list.
    var comments: OCSentComments?

    /// Everything the owner wrote or pasted, without the message they quote.
    var own: String { Self.joined(pastes, words) }

    /// The words as a bubble shows them, without the line breaks left after them.
    var shown: String {
        var text = words[...]
        while text.last?.isWhitespace == true { text.removeLast() }
        return String(text)
    }

    static func joined(_ pastes: [String], _ words: String) -> String {
        (pastes + (words.isEmpty ? [] : [words])).joined(separator: "\n\n")
    }

    static func prompt(_ words: String, pastes: [OCPastedText], replyTo: OCReplyTo?, correction: OCCorrection? = nil) -> String {
        var text = pastes.isEmpty ? words : joined(pastes.map { start + $0.text + end }, words)
        text = replyTo?.prompt(text) ?? text
        return correction?.prompt(text) ?? text
    }

    /// The lengths find each paste again, whatever the pasted text itself contains.
    static func metadata(_ pastes: [OCPastedText]) -> OCValue {
        .array(pastes.map { .number(Decimal($0.text.utf8.count)) })
    }

    static func read(_ row: OCValue, text: String) -> Self {
        let text = OCCorrection.words(in: row, text: text) ?? text
        let answer = OCReplyTo.read(row, text: text)
        var sent = Self(reply: answer?.reply, words: answer?.words ?? text)
        let lengths = OCMessage.metadata(row)[pastesKey].array.compactMap(\.int)
        if !lengths.isEmpty, let parts = split(sent.words, lengths) { (sent.pastes, sent.words) = parts }
        sent.comments = OCSentComments.read(row, text: text)
        return sent
    }

    /// Nil when the text isn't what the lengths describe, so the whole message shows instead.
    private static func split(_ text: String, _ lengths: [Int]) -> ([String], String)? {
        var rest = text.utf8[...]
        var pastes: [String] = []
        for length in lengths {
            guard length >= 0, rest.starts(with: start.utf8) else { return nil }
            rest = rest.dropFirst(start.utf8.count)
            let paste = rest.prefix(length)
            rest = rest.dropFirst(length)
            guard paste.count == length, rest.starts(with: end.utf8) else { return nil }
            rest = rest.dropFirst(end.utf8.count).drop { $0 == UInt8(ascii: "\n") }
            pastes.append(String(decoding: paste, as: UTF8.self))
        }
        return (pastes, String(decoding: rest, as: UTF8.self))
    }
}

extension OCMessage {
    /// The owner's words and pastes, without the message they quote.
    var ownText: String? { text.map { OCSentText.read(raw, text: $0).own } }
}
