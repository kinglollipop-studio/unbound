import Foundation
import Observation

/// Presentation evidence for sidebar roots. It is not a read acknowledgement.
@MainActor @Observable
final class OCRootUnread {
    enum Evidence: String { case visible, quiet }

    private struct Boundary: Equatable {
        let sessionID: String
        let idle: Int
        let viewed: Int

        init(_ session: OCSession) {
            sessionID = session.id
            idle = session.raw["time"]["idle"].int ?? 0
            viewed = session.raw["time"]["viewed"].int ?? 0
        }

        var wire: OCValue { ["id": .string(sessionID), "idle": .number(Decimal(idle)), "viewed": .number(Decimal(viewed))] }
    }

    private struct Entry {
        let boundary: Boundary
        let generation = UUID()
    }

    @ObservationIgnored private var entries: [String: Entry] = [:]
    @ObservationIgnored private var pending = Set<String>()
    @ObservationIgnored private var read: Task<Void, Never>?
    @ObservationIgnored private var unavailable = false
    private var evidence: [String: (boundary: Boundary, value: Evidence)] = [:]

    func evidence(for session: OCSession) -> Evidence? {
        guard let result = evidence[session.id], result.boundary == Boundary(session) else { return nil }
        return result.value
    }

    func reset() {
        entries = [:]
        pending = []
        evidence = [:]
        unavailable = false
        read?.cancel()
    }

    /// Each boundary is read once unless the owner refreshes or an event changes what can be seen.
    /// Omitted results and errors are unknown, not quiet.
    @discardableResult
    func refresh(_ sessions: [OCSession], api: OCAPI, invalidating ids: Set<String>? = []) -> Task<Void, Never>? {
        let present = Set(sessions.map(\.id))
        for id in Set(entries.keys).subtracting(present) {
            entries[id] = nil
            if evidence[id] != nil { evidence[id] = nil }
        }
        pending.formIntersection(present)
        for session in sessions {
            let boundary = Boundary(session)
            guard entries[session.id]?.boundary != boundary || ids?.contains(session.id) != false else { continue }
            entries[session.id] = Entry(boundary: boundary)
            if evidence[session.id] != nil { evidence[session.id] = nil }
            pending.insert(session.id)
        }
        start(api)
        return read
    }

    private func start(_ api: OCAPI) {
        guard read == nil, !pending.isEmpty, !unavailable else { return }
        read = Task { [weak self] in
            await self?.drain(api)
        }
    }

    private func drain(_ api: OCAPI) async {
        defer {
            read = nil
            start(api)
        }
        // Rows laid out together share one request. A change during a read is
        // queued behind it, not sent in parallel or hidden by the stale result.
        await Task.yield()
        while !Task.isCancelled, !pending.isEmpty, !unavailable {
            let ids = pending.sorted().prefix(32)
            let batch = ids.compactMap { entries[$0] }
            pending.subtract(ids)
            do {
                let result = try await api.send("POST", "/api/rpc/unbound.quiet-view/unread",
                                                body: ["input": ["sessions": .array(batch.map(\.boundary.wire))]])
                guard !Task.isCancelled else { return }
                let output = result["output"]
                for item in batch {
                    let id = item.boundary.sessionID
                    guard entries[id]?.generation == item.generation,
                          let word = output[id].string, let value = Evidence(rawValue: word) else { continue }
                    evidence[id] = (item.boundary, value)
                }
            } catch {
                guard !Task.isCancelled else { return }
                if let error = error as? OCError, error.rpcMethodMissing || error.rpcUnavailable {
                    unavailable = true
                }
            }
        }
    }

    /// A loaded root can independently prove what its normal transcript unfolds.
    /// A negative answer needs the whole interval from the view to the same idle.
    static func inHistory(_ chat: OCThread, session: OCSession) -> Evidence? {
        guard chat.loaded, chat.connected, !chat.snapshotTimedOut, chat.historyVisibilityReady,
              chat.session.idleAt == session.idleAt else { return nil }
        let boundary = Boundary(session)
        guard boundary.idle > boundary.viewed else { return nil }
        let native = chat.transcriptRows
        guard let end = native.lastIndex(where: {
            $0.type == "idle" && ($0.raw["time"]["created"].int ?? .max) <= boundary.idle
        }) else { return nil }
        let seen = native[..<end].lastIndex {
            $0.type == "idle" && ($0.raw["time"]["created"].int ?? .max) <= boundary.viewed
        }
        let unread = native[(seen ?? native.startIndex)...end]
        let removed = chat.messageDeletions.removedIDs
        let rows = unread.filter { !removed.contains($0.id) }
        let gaps = chat.projectedHistoryGaps(in: rows)
        let links = OCTranscriptChildIndex(messages: rows, children: chat.transcriptChildren, parentID: session.id,
                                           projectID: session.projectID, gaps: Set(gaps.keys))
        let shown = OCConversationRows.visible(rows, links: links, gaps: Set(gaps.keys))
        let updates = OCMessageUpdate.read(chat.timelineRows)
        let reactions = chat.reactions
        let cards = chat.transcriptArtifacts
        let keeping = Set(shown.filter { row in
            cards[row.id] != nil || OCInternalMessages.keepsMetadata(on: row, updated: updates[row.id] != nil,
                reacted: reactions[row.id].agent != nil, linked: !links[row.id].isEmpty, coordinator: true)
        }.map(\.id))
        let folded = OCInternalMessages.project(in: rows, shown: Set(shown.map(\.id)), keeping: keeping,
                                               preserving: Set(shown.filter { links.showsTasks(for: $0) }.map(\.id)),
                                               quietTurns: chat.quietTurns, removed: removed,
                                               hasEarlier: seen == nil && chat.transcriptStartMayBeMissing,
                                               releasedParts: chat.releasedBackgroundParts, gaps: gaps)
        let unfolded = Set(folded.items.compactMap { item -> String? in
            let row = item.first
            guard item.showsMessage, row.type == "assistant", row.retryAttempt == nil,
                  row.isSettled, row.hasConversationContent else { return nil }
            return row.id
        })

        let missing = Set(chat.historyGaps.map(\.before))
        var complete = seen != nil || !chat.transcriptStartMayBeMissing
        var hasReply = false
        for row in unread {
            if missing.contains(row.id) { complete = false }
            if row.type == "idle" {
                guard let at = row.raw["time"]["created"].int else {
                    complete = false
                    hasReply = false
                    continue
                }
                if at <= boundary.viewed {
                    complete = true
                } else if hasReply || (!removed.contains(row.id) && row.hasConversationContent) {
                    return .visible
                }
                hasReply = false
            } else if unfolded.contains(row.id) {
                hasReply = true
            } else if row.type == "assistant", row.retryAttempt == nil, !row.isSettled, !removed.contains(row.id) {
                complete = false
            }
        }
        return complete && native[end].raw["time"]["created"].int == boundary.idle ? .quiet : nil
    }
}
