/// Whether there is a reply below the reader's current position.
struct OCNewReply: Equatable {
    private(set) var seen: String?
    private(set) var waits = false
    private var hidden: Set<String> = []
    private var restored: Set<String> = []

    static func latest(in rows: [OCMessage], marked: Int? = nil, quietTurns: OCQuietTurns? = nil,
                       classify: (ArraySlice<OCMessage>) -> OCQuietTurn? = OCInternalMessages.quietTurn(in:)) -> String? {
        // Turn by turn from the end, because this is asked again while a reply streams.
        var markedReply: String?
        var end = rows.endIndex
        while end > rows.startIndex {
            let previous = rows[..<(end - 1)].lastIndex { $0.type == "idle" }
            let start = previous.map { $0 + 1 } ?? rows.startIndex
            let turn = rows[start..<end]
            let quiet: Set<String>
            if let quietTurns {
                quiet = quietTurns.replyIDs
            } else if turn.last?.type == "idle", turn.last?.outcome == "succeeded", let ending = classify(turn.dropLast()) {
                quiet = Set(ending.rows.lazy.filter(\.assistant).map(\.id))
            } else {
                quiet = []
            }
            if markedReply == nil, let marked { markedReply = reply(marked: marked, in: turn, quiet: quiet) }
            if let last = news(in: turn, marked: markedReply, quiet: quiet, afterIdle: previous != nil).last { return last }
            end = start
        }
        return nil
    }

    /// The replies that count as new, oldest first. `marked` is when the last one that the server counts ended.
    static func news(in rows: [OCMessage], marked: Int?, hasEarlier: Bool = false, gaps: Set<String> = [],
                     quietTurns: OCQuietTurns? = nil) -> [String] {
        let quiet = (quietTurns ?? OCQuietTurns(in: rows, hasEarlier: hasEarlier, gaps: gaps)).replyIDs
        return news(in: rows[...], marked: marked.flatMap { reply(marked: $0, in: rows[...], quiet: quiet) }, quiet: quiet)
    }

    struct Delivery {
        let id: String
        let at: Int
    }

    /// A root transcript can establish an answer to the owner or a terminal failure.
    /// A server mark for this exact idle receipt can also confirm a background delivery.
    /// Wait for the native idle row: even finished assistant messages can be working notes.
    static func delivered(in rows: [OCMessage], marked: Int? = nil, hasEarlier: Bool = false, gaps: Set<String> = [],
                          quietTurns: OCQuietTurns? = nil) -> [Delivery] {
        let quiet = (quietTurns ?? OCQuietTurns(in: rows, hasEarlier: hasEarlier, gaps: gaps)).replyIDs
        var asked = false
        var last: (message: OCMessage, toOwner: Bool)?
        var result: [Delivery] = []
        for row in rows {
            switch row.type {
            case "user", "synthetic":
                if row.isOwnerPrompt {
                    asked = true
                    last = nil
                }
            case "assistant":
                last = (row, asked)
                // The answer to a question belongs to the owner from this point on.
                if row.parts.contains(where: \.isAnsweredQuestion) { asked = true }
            case "idle":
                if let at = row.raw["time"]["created"].int {
                    if row.outcome == "failed" {
                        let error = last.flatMap { $0.message.raw["error"] == .null ? nil : $0.message.id }
                        result.append(Delivery(id: error ?? row.id, at: at))
                    } else if row.outcome == "succeeded", let last, last.toOwner || marked == at,
                              !quiet.contains(last.message.id),
                              last.message.raw["error"] == .null,
                              last.message.finish != "tool-calls", last.message.isWritten {
                        result.append(Delivery(id: last.message.id, at: at))
                    }
                }
                asked = false
                last = nil
            default: break
            }
        }
        return result
    }

    /// The server names the end of a reply, which comes just after it began.
    private static func reply(marked: Int, in rows: ArraySlice<OCMessage>, quiet: Set<String>) -> String? {
        rows.last { ($0.raw["time"]["created"].int ?? .max) <= marked && (quiet.contains($0.id) || $0.isWritten) }?.id
    }

    private static func news(in rows: ArraySlice<OCMessage>, marked: String?, quiet: Set<String>,
                             afterIdle: Bool = false) -> [String] {
        /// Whether the owner started this turn or wrote into it. Unknown where the loaded history begins.
        var asked: Bool? = afterIdle ? false : nil
        var result: [String] = []
        for row in rows {
            switch row.type {
            case "idle": asked = false
            case "user", "synthetic":
                if row.isOwnerPrompt { asked = true } else if asked == nil { asked = false }
            case "assistant":
                if !quiet.contains(row.id), asked != false || row.id == marked, row.isWritten { result.append(row.id) }
                // Whatever follows an answered question is an answer too.
                if row.parts.contains(where: { $0.isAnsweredQuestion }) { asked = true }
            default: break
            }
        }
        return result
    }

    mutating func arrived(_ visible: [String], in rows: [OCMessage], atEnd: Bool, removed: Set<String> = []) {
        if hidden != removed {
            restored.formUnion(hidden.subtracting(removed))
            hidden = removed
        }
        guard !atEnd, let seen, let before = rows.firstIndex(where: { $0.id == seen }) else {
            reachedEnd(visible.last { !removed.contains($0) }, in: rows)
            return
        }
        // A restored row isn't a delivery or an acknowledgement of the rows
        // before it. Find the newest real delivery that's still visible.
        let newest = visible.last { !removed.contains($0) && !restored.contains($0) }
        waits = newest.map { id in id != seen && rows[(before + 1)...].contains { $0.id == id } } == true
    }

    mutating func reachedEnd(_ latest: String?, in rows: [OCMessage] = [], removed: Set<String>? = nil) {
        let mask = removed ?? hidden
        let latest = latest.flatMap { mask.contains($0) ? nil : $0 }
        // A scroll callback can run before the delivery callback in the same
        // update. Never move the seen position backwards within native history.
        let retainsSeen = seen.map { id in
            let stillLoaded = rows.isEmpty ? mask.contains(id) : rows.contains { $0.id == id }
            return id != latest && stillLoaded && !followsSeen(latest, in: rows)
        } == true
        if !retainsSeen {
            seen = latest
        }
        waits = false
    }

    private func followsSeen(_ latest: String?, in rows: [OCMessage]) -> Bool {
        guard let seen, let latest, seen != latest,
              let before = rows.firstIndex(where: { $0.id == seen }),
              let now = rows.firstIndex(where: { $0.id == latest }) else { return false }
        return now > before
    }
}

private extension OCMessage {
    var isOwnerPrompt: Bool {
        let metadata = Self.metadata(raw)
        if type == "synthetic" {
            return Self.sentByOwner(raw) || (isReaction && metadata[OCReactions.key]["answer"].bool == true)
        }
        return type == "user" && metadata["source"] != "unbound-check"
            && OCMessageSender.of(raw, text: text, parentID: nil, directions: []) == nil
    }

    /// A finished reply that says something, or one that failed for good. Words before a step are part of the work.
    var isWritten: Bool {
        guard type == "assistant", retryAttempt == nil else { return false }
        if raw["error"] != .null { return true }
        guard finish != nil else { return false }
        if let plainReplyText { return plainReplyText.words != nil }
        let parts = parts
        guard let last = parts.last(where: { $0.transcriptText != nil || $0.tool != nil }) else { return false }
        let reply = OCNormalizedReply(self)
        if reply.hasQuietSuffix {
            // A split-off control line isn't the final visible part of the answer.
            let start = parts.lastIndex(where: { $0.type == "tool" }).map { $0 + 1 } ?? 0
            return parts[start...].contains { reply.words(in: $0) != nil }
        }
        return reply.words(in: last) != nil
    }
}

extension OCSession {
    /// Legacy delivery stamp for the in-chat jump and divider, not proof of sidebar visibility.
    var newsAt: Int? { raw["metadata"]["unbound.news"].int }
}

extension OCWorkspace {
    /// New root content is about what is unfolded, not who started the turn.
    func isNew(_ session: OCSession) -> Bool {
        if session.isMarkedUnread { return true }
        guard session.archivedAt == nil else { return false }
        guard session.parentID == nil else { return session.hasNewReply }
        let remote = rootUnread.evidence(for: session)
        if remote == .visible || hasOpenRootDecision(session) { return true }
        let local = unreadThread(session.id).flatMap { OCRootUnread.inHistory($0, session: session) }
        if local == .visible { return true }
        if local == .quiet || remote == .quiet { return false }
        // A gap, missing plugin or stale result cannot prove a reply is folded.
        return session.hasNewReply
    }

    func hasOpenRootDecision(_ session: OCSession) -> Bool {
        guard session.parentID == nil, session.archivedAt == nil else { return false }
        if let chat = unreadThread(session.id), chat.connected, chat.waitingForUser { return true }
        if requestOwners.values.contains(where: { $0.sessionID == session.id }) { return true }
        if verifiedTaskDecisionOwners.contains(session.id), taskDirectory?.decisions[session.id]?.isEmpty == false { return true }
        // A positive result on an already viewed boundary can only be an open request.
        return !session.hasNewReply && rootUnread.evidence(for: session) == .visible
    }
}
