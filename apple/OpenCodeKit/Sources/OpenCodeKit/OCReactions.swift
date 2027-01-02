import Foundation

/// The emoji that the owner and the agent put on each other's messages. OpenCode keeps both, always after the message
/// they are about: the agent's in the result of its `react` tool, the owner's as a message the model reads next time it runs.
struct OCReactions: Equatable, Sendable {
    static let key = OCMessage.reactionKey
    static let source = OCMessage.reactionSource
    /// The menu itself has a short row of these, starting with what the owner used last. All of them are behind the plus.
    static let choices = ["👍", "👎", "❤️", "😂", "🎉", "👀", "🙏", "🔥", "👏", "🤔", "😮", "😢",
                          "✅", "❌", "💯", "🚀", "😍", "😅", "🙌", "💡", "👌", "🤯", "😴", "☕️"]
    static let quick = 5

    struct OnMessage: Equatable, Sendable {
        /// By text, because a reply can have several.
        var owner: [String: String] = [:]
        var agent: String?
    }

    private var messages: [String: OnMessage] = [:]

    /// `waiting` is OpenCode's inbox, `choosing` what the owner tapped that OpenCode doesn't have yet.
    init(rows: [OCMessage], waiting: [OCValue] = [], choosing: [OCReactionTarget: String?] = [:]) {
        var delivered = Set<String>()
        for row in rows {
            if row.isReaction {
                delivered.insert(row.id)
                add(row.raw["metadata"][Self.key])
            } else if row.type == "assistant" {
                for part in row.raw["content"].array where part["type"] == "tool" && part["name"] == "react" {
                    let reaction = part["state"]["metadata"][Self.key]
                    guard part["state"]["status"] == "completed", let id = reaction["messageID"].string else { continue }
                    messages[id, default: .init()].agent = reaction["emoji"].string
                }
            }
        }
        for item in waiting where Self.isReaction(item) && !delivered.contains(item["id"].string ?? "") {
            add(item["payload"]["metadata"][Self.key])
        }
        for (target, emoji) in choosing { messages[target.messageID, default: .init()].owner[target.partID] = emoji }
    }

    private mutating func add(_ reaction: OCValue) {
        guard let id = reaction["messageID"].string else { return }
        messages[id, default: .init()].owner[reaction["partID"].string ?? id] =
            reaction["removed"] == true ? nil : reaction["emoji"].string
    }

    subscript(messageID: String) -> OnMessage { messages[messageID] ?? .init() }
    subscript(target: OCReactionTarget) -> String? { messages[target.messageID]?.owner[target.partID] }

    /// A row in the conversation, or an item in the inbox.
    static func isReaction(_ raw: OCValue) -> Bool { OCMessage.isReaction(raw) }

    static func metadata(_ emoji: String, removed: Bool, on target: OCReactionTarget, answer: Bool = false) -> OCValue {
        var reaction: OCValue = ["messageID": .string(target.messageID), "partID": .string(target.partID), "emoji": .string(emoji)]
        if removed { reaction["removed"] = true }
        if answer { reaction["answer"] = true }
        return ["source": .string(source), key: reaction]
    }

    /// The owner's reactions to this text that the model hasn't read.
    static func unread(_ target: OCReactionTarget, in inbox: [OCValue]) -> [String] {
        inbox.filter {
            let reaction = $0["payload"]["metadata"][key]
            return isReaction($0) && reaction["messageID"].string == target.messageID
                && (reaction["partID"].string ?? target.messageID) == target.partID
        }.compactMap { $0["id"].string }
    }

    /// A thumbs up or down on the latest reply, when it ends with a question, is the owner's answer to it.
    static func answers(_ emoji: String, to target: OCReactionTarget, in rows: [OCMessage]) -> Bool {
        guard emoji == "👍" || emoji == "👎",
              let last = rows.last(where: { !($0.type == "idle" && $0.outcome == "succeeded") }),
              last.id == target.messageID, last.type == "assistant", last.finish == "stop", last.raw["error"] == .null,
              let part = last.parts.last(where: { $0.transcriptText != nil }), part.id == target.partID,
              let text = part.transcriptText else { return false }
        return asks(text)
    }

    static func asks(_ text: String) -> Bool {
        let ending = OCReplyFollowUpText.visibleText(text, streaming: false)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "*_`\"”’)")))
        return ending.hasSuffix("?")
    }
}

/// When the owner last used each emoji. Every device keeps its own list, and learns what was used on the others from
/// the conversations it opens.
struct OCRecentReactions: Equatable, RawRepresentable, Sendable {
    static let key = "unbound.recentReactions"
    private(set) var used: [String: Date] = [:]

    init() {}

    init?(rawValue: String) {
        guard let used = try? JSONDecoder().decode([String: Date].self, from: Data(rawValue.utf8)) else { return nil }
        self.used = used
    }

    var rawValue: String {
        // Sorted, so the same list always reads the same and is never saved again for nothing.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(used)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    mutating func use(_ emoji: String, at date: Date) {
        used[emoji] = max(date, used[emoji] ?? date)
    }

    mutating func learn(from rows: [OCMessage]) {
        for row in rows where row.isReaction {
            let reaction = row.raw["metadata"][OCReactions.key]
            guard reaction["removed"] != true, let emoji = reaction["emoji"].string, let date = row.createdAt else { continue }
            use(emoji, at: date)
        }
    }

    /// The newest first, then the usual ones. Below a question, both thumbs are always there, because they answer it.
    func row(_ count: Int, question: Bool) -> [String] {
        let recent = used.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
        var row = Array((recent + OCReactions.choices.filter { used[$0] == nil }).prefix(count))
        let thumbs = ["👍", "👎"]
        if question {
            let missing = thumbs.filter { !row.contains($0) }
            for _ in missing { row.lastIndex { !thumbs.contains($0) }.map { _ = row.remove(at: $0) } }
            row += missing
        }
        return row
    }

    static func update(in defaults: UserDefaults = .standard, _ change: (inout Self) -> Void) {
        let old = defaults.string(forKey: key).flatMap(Self.init) ?? .init()
        var new = old
        change(&new)
        if new != old { defaults.set(new.rawValue, forKey: key) }
    }
}

/// One text in one message.
struct OCReactionTarget: Hashable, Sendable {
    let messageID: String
    let partID: String
}

extension OCSessionClient {
    /// `emoji` with `removed` takes back one that the model has already read. Only an answer makes the model run.
    /// Returns false for a rejected write missing from OpenCode, and throws when its outcome is unknown.
    func react(_ sessionID: String, id: String = OCSessionClient.newMessageID(), emoji: String, removed: Bool,
               to target: OCReactionTarget, text: String, answer: Bool) async throws -> Bool {
        // Top-level input and context have no assistant part. They need not have been written by this agent.
        let reference = target.messageID == target.partID ? "this message" : "your message"
        let about = removed ? "The owner took back their \(emoji) on \(reference):"
            : answer ? "The owner answered your question with \(emoji):" : "The owner reacted \(emoji) to \(reference):"
        let quote = OCReplyTo.shortened(text, start: 200, end: 200)
            .split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }
        let failure: Error
        do {
            let receipt = try await api.send("POST", Self.path(sessionID) + "/synthetic", body: [
                "id": .string(id), "text": .string(([about] + quote).joined(separator: "\n")), "resume": .bool(answer),
                "metadata": OCReactions.metadata(emoji, removed: removed, on: target, answer: answer),
            ])
            if receipt["data"]["id"].string == id { return true }
            failure = OCError("OpenCode didn’t confirm the reaction.")
        } catch { failure = error }
        // Read the inbox first so an item moving into history can't be missed in both.
        if try await inbox(sessionID).contains(where: { $0["id"].string == id }) { return true }
        do {
            _ = try await message(sessionID, messageID: id)
            return true
        } catch let error as OCError where error.status == 404 {
            // A timeout or lost connection can leave the request running on OpenCode.
            if let status = (failure as? OCError)?.status, ![408, 502, 504].contains(status) { return false }
            throw failure
        }
    }

    /// OpenCode answers the same whether the item was still waiting or not.
    func withdraw(_ sessionID: String, inboxID: String) async throws {
        try await api.send("DELETE", Self.path(sessionID) + "/inbox/" + OCAPI.segment(inboxID))
    }
}
