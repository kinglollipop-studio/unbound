import Foundation

/// The same owner-facing words as the transcript, without activity disclosures or suggestion buttons.
struct WatchLine: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let mine: Bool
    let text: String
    /// Older snapshots have no record of normalization in native part context.
    let normalized: Bool?
    let edited: Bool?
    /// The delivered correction, when the line sits at an earlier native position.
    let versionID: String?
    let createdAt: Date?
    let versionAt: Date?
    /// Stored only for clipped cache lines, so an edit can still verify the original quote.
    let quoteDigest: String?

    init(id: String, mine: Bool, text: String, normalized: Bool? = nil, edited: Bool? = nil,
         versionID: String? = nil, createdAt: Date? = nil, versionAt: Date? = nil, quoteDigest: String? = nil) {
        (self.id, self.mine, self.text, self.normalized) = (id, mine, text, normalized)
        self.edited = edited
        self.versionID = versionID
        self.createdAt = createdAt
        self.versionAt = versionAt
        self.quoteDigest = quoteDigest
    }

    init?(_ message: OCMessage) { self.init(message, at: message, edited: false) }

    init?(_ message: OCMessage, at anchor: OCMessage, edited: Bool) {
        let words: String?
        switch message.type {
        case "user":
            guard !OCInternalMessages.isInternalInput(message) else { return nil }
            words = OCTaskBrief.suggestion(message.text) ?? message.ownText
        case "assistant":
            let reply = OCNormalizedReply(message)
            words = message.parts.compactMap { reply.words(in: $0) }.joined(separator: "\n\n")
        default: return nil
        }
        guard let text = words?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let mine = message.type == "user"
        self.init(id: anchor.id, mine: mine, text: text, normalized: mine ? nil : true, edited: edited ? true : nil,
                  versionID: anchor.id == message.id ? nil : message.id, createdAt: anchor.createdAt,
                  versionAt: anchor.id == message.id ? nil : message.createdAt)
    }

    var nativeID: String { versionID ?? id }

    func placed(at slot: WatchLine) -> WatchLine {
        .init(id: slot.id, mine: mine, text: text, normalized: normalized, edited: edited,
              versionID: slot.id == nativeID ? nil : nativeID, createdAt: slot.createdAt,
              versionAt: slot.id == nativeID ? nil : versionID == nil ? createdAt : versionAt, quoteDigest: quoteDigest)
    }
}

struct WatchTranscript {
    static let lineLimit = 8
    static let pageLimit = 40
    static let pageBudget = 12
    /// A later poll asks for this much, and walks back only if it no longer joins.
    static let pollLimit = 6

    let rows: [OCMessage]
    let hasEarlier: Bool
    let lines: [WatchLine]
    let ignoredAnswers: Set<String>
    let removedIDs: Set<String>
    private let cacheEdits: [String: OCInternalMessages.EarlierVersion]

    init(rows: [OCMessage], hasEarlier: Bool = false, removedIDs: Set<String> = [], restoredIDs: Set<String> = []) {
        self.rows = rows
        self.removedIDs = removedIDs
        ignoredAnswers = removedIDs.union(restoredIDs)
        self.hasEarlier = hasEarlier
        // The oldest page can start halfway through an agent's turn. Until a
        // real boundary is loaded, those leading words have no proven audience.
        let start = hasEarlier ? rows.firstIndex {
            $0.type == "idle" || (!OCInternalMessages.isInternalInput($0) && OCInternalMessages.ownerInput($0))
        } ?? rows.endIndex : rows.startIndex
        let shown = Set(rows[start...].filter {
            !removedIDs.contains($0.id) && !OCInternalMessages.isInternalInput($0)
                && ($0.hasConversationContent || OCMadeMediaNotice($0) != nil)
        }.map(\.id))
        let quietTurns = OCQuietTurns(in: rows, hasEarlier: hasEarlier)
        let projection = OCInternalMessages.project(in: rows, shown: shown, quietTurns: quietTurns, removed: removedIDs,
                                                   hasEarlier: hasEarlier, liveStep: OCInternalMessages.openAssistant(in: rows)?.id)
        var cacheEdits: [String: OCInternalMessages.EarlierVersion] = [:]
        lines = projection.items.compactMap { item in
            guard let message = item.displayedMessage, !removedIDs.contains(message.id),
                  let line = WatchLine(message, at: item.first, edited: item.edited) else { return nil }
            cacheEdits[line.id] = item.earlierVersion
            return line
        }
        self.cacheEdits = cacheEdits
    }

    var recent: [WatchLine] { Array(lines.suffix(Self.lineLimit)) }

    /// Join only a display-safe copy that overlaps this incomplete native window.
    /// A missing overlap can mean stock reverted the transcript, not just that a page is late.
    func lines(over saved: [WatchLine], visibilityConfirmed: Bool) -> [WatchLine] {
        guard visibilityConfirmed, hasEarlier else { return recent }
        let arrived = Set(rows.map(\.id))
        let prefix: [WatchLine]
        if let overlap = saved.firstIndex(where: { arrived.contains($0.id) }) {
            prefix = Array(saved[..<overlap])
        } else if saved.contains(where: { $0.versionID.map(arrived.contains) == true }), let boundary = rows.first?.createdAt {
            // The matching version was drawn in a much earlier slot. Its own
            // arrival proves overlap but does not cut off the saved display there.
            prefix = saved.filter { $0.createdAt.map { $0 < boundary } == true }
        } else { return recent }
        var earlier = prefix.compactMap { line -> WatchLine? in
            guard !removedIDs.contains(line.id) else { return nil }
            if let version = line.versionID, !arrived.contains(version), !removedIDs.contains(version) {
                // A cached version newer than the start of this page must
                // still be in it. A revert cannot make it visible from the cache.
                guard let posted = line.versionAt, let boundary = rows.first?.createdAt, posted < boundary else { return nil }
            }
            guard !line.mine, line.normalized != true else { return line }
            let text = OCReplyMarkup.quietParts([line.text], streaming: false).display[0] ?? ""
            return text.isEmpty ? nil : WatchLine(id: line.id, mine: false, text: text, createdAt: line.createdAt)
        }
        let fresh = lines.filter { line in
            let previousVersions = cacheEdits[line.id]
            guard let slot = earlier.firstIndex(where: { previous in
                guard previous.mine else { return false }
                if previous.versionID != nil && (previous.nativeID == line.nativeID || previous.nativeID == line.id) { return true }
                guard let previousVersions else { return false }
                let edit = previousVersions.edit
                guard !arrived.contains(edit.target) else { return false }
                if previous.id == edit.target, let version = previous.versionID, previousVersions.chain.contains(version) { return true }
                return previous.nativeID == edit.target && OCWatchSnapshot.matches(edit, previous)
            })
            else { return true }
            earlier[slot] = line.placed(at: earlier[slot])
            return false
        }
        return Array((earlier.filter { !removedIDs.contains($0.nativeID) } + fresh).suffix(Self.lineLimit))
    }
}

struct WatchHistoryMask: Equatable, Sendable {
    var removed: Set<String> = []
    var restored: Set<String> = []
    var confirmed = true
}

struct WatchHistoryLocationChanged: Error {
    let session: OCSession
}

/// Keeps the native rows for one open chat. A poll only walks back if its newest page
/// no longer joins what is on screen, or the initial fill was interrupted.
@MainActor
final class WatchHistory {
    private struct Opening {
        let cursor: String
        let remaining: Int
        var seen: Set<String> = []
        var needsNewCursor = false
    }

    private var transcript: WatchTranscript?
    private var mask = WatchHistoryMask()
    private var opening: Opening?
    private var reading = false
    private var refreshRequested = false
    var filling: Bool { opening != nil }

    func read(fetch: (String?) async throws -> OCHistoryPage,
              confirmAnchor: (String) async throws -> Bool = { _ in false },
              refreshVisibility: () async throws -> WatchHistoryMask = { .init() },
              confirmLocation: () async throws -> Void = {},
              publish: (WatchTranscript) -> Void) async throws {
        // A send can request a fresh page while a pre-send read is in flight.
        // Finish that read first, but don't make the new request wait for a poll.
        if reading { refreshRequested = true; return }
        reading = true
        defer { reading = false }
        repeat {
            refreshRequested = false
            do {
                let refreshed = try await refreshVisibility()
                try Task.checkCancellation()
                if refreshRequested { continue }
                var visibleBeforeMask: Int?
                if mask != refreshed {
                    mask = refreshed
                    if let cached = transcript {
                        let updated = project(cached.rows, hasEarlier: cached.hasEarlier)
                        visibleBeforeMask = cached.lines.count
                        transcript = updated
                        publish(updated)
                    }
                }
                try await readNewest(fetch: { cursor in
                    let page = try await fetch(cursor)
                    try await confirmLocation()
                    return page
                }, confirmAnchor: { id in
                    let exists = try await confirmAnchor(id)
                    try await confirmLocation()
                    return exists
                }, visibleBeforeMask: visibleBeforeMask, publish: publish)
            } catch let change as WatchHistoryLocationChanged {
                (transcript, opening, mask) = (nil, nil, .init())
                throw change
            } catch {
                guard refreshRequested, !Task.isCancelled else { throw error }
            }
        } while refreshRequested
    }

    private func project(_ rows: [OCMessage], hasEarlier: Bool = false) -> WatchTranscript {
        .init(rows: rows, hasEarlier: hasEarlier, removedIDs: mask.removed, restoredIDs: mask.restored)
    }

    private func readNewest(fetch: (String?) async throws -> OCHistoryPage,
                            confirmAnchor: (String) async throws -> Bool,
                            visibleBeforeMask: Int?,
                            publish: (WatchTranscript) -> Void) async throws {
        let newest = try await fetch(nil)
        try Task.checkCancellation()
        // A queued refresh must resolve its visibility before any newer fragment is shown.
        guard !refreshRequested else { return }
        let tail = OCHistoryPage.prepend(newest.rows, to: [])
        if let prior = transcript, !prior.rows.isEmpty {
            let (updated, cursor, bridged) = try await reconcile(tail, older: newest.next, with: prior,
                                                                 fetch: fetch, confirmAnchor: confirmAnchor)
            guard !refreshRequested else { return }
            if !updated.hasEarlier || updated.lines.count >= WatchTranscript.lineLimit { opening = nil }
            if let pending = opening, pending.needsNewCursor || updated.rows.first?.id != prior.rows.first?.id {
                let remaining = pending.remaining - bridged
                opening = remaining > 0 ? cursor.map { Opening(cursor: $0, remaining: remaining) } : nil
            }
            // A revert may preserve native overlap while taking away the
            // entire visible tail. Refill that lost window once, not on each poll.
            let lostTail = prior.rows.last.map { latest in !updated.rows.contains { $0.id == latest.id } } == true
            if opening == nil, updated.lines.count < min(visibleBeforeMask ?? prior.lines.count, WatchTranscript.lineLimit),
               visibleBeforeMask != nil || lostTail,
               let cursor, bridged < WatchTranscript.pageBudget {
                opening = Opening(cursor: cursor, remaining: WatchTranscript.pageBudget - bridged)
            }
            transcript = updated
            publish(updated)
        } else {
            let first = project(tail, hasEarlier: newest.next != nil)
            if let cursor = newest.next, !tail.isEmpty, first.lines.count < WatchTranscript.lineLimit {
                opening = Opening(cursor: cursor, remaining: WatchTranscript.pageBudget - 1)
            } else { opening = nil }
            transcript = first
            publish(first)
        }

        while !refreshRequested, let pending = opening, let prior = transcript {
            let page = try await fetch(pending.cursor)
            try Task.checkCancellation()
            guard !refreshRequested else { return }
            if page.rows.isEmpty, let anchor = prior.rows.first?.id {
                // Stock can return an empty success for a deleted cursor as
                // well as for an actual beginning. Do not unmask a clipped turn.
                let exists = try await confirmAnchor(anchor)
                try Task.checkCancellation()
                guard !refreshRequested else { return }
                if !exists {
                    opening = pending.remaining > 1
                        ? Opening(cursor: pending.cursor, remaining: pending.remaining - 1, needsNewCursor: true) : nil
                    publish(prior)
                    return
                }
            }
            let updated = project(OCHistoryPage.prepend(page.rows, to: prior.rows), hasEarlier: page.next != nil)
            let seen = pending.seen.union([pending.cursor])
            if let cursor = page.next, pending.remaining > 1, !page.rows.isEmpty,
               !seen.contains(cursor), updated.lines.count < WatchTranscript.lineLimit {
                opening = Opening(cursor: cursor, remaining: pending.remaining - 1, seen: seen)
            } else { opening = nil }
            transcript = updated
            publish(updated)
        }
    }

    private func reconcile(_ newest: [OCMessage], older: String?, with prior: WatchTranscript,
                           fetch: (String?) async throws -> OCHistoryPage,
                           confirmAnchor: (String) async throws -> Bool) async throws -> (WatchTranscript, String?, Int) {
        var tail = newest
        var next = older
        let known = Set(prior.rows.map(\.id))
        var seen = Set<String>()
        while !refreshRequested, let cursor = next, let anchor = tail.first?.id, !tail.contains(where: { known.contains($0.id) }),
              seen.count < WatchTranscript.pageBudget, seen.insert(cursor).inserted {
            let page = try await fetch(cursor)
            try Task.checkCancellation()
            if page.rows.isEmpty {
                next = try await confirmAnchor(anchor) ? nil : cursor
                try Task.checkCancellation()
                break
            }
            tail = OCHistoryPage.prepend(page.rows, to: tail)
            next = page.next
        }
        // A complete response replaces everything. Otherwise only keep a
        // prefix that overlaps: an unbridged gap could also be a revert.
        if next == nil { return (project(tail), nil, seen.count) }
        let joined = OCHistoryPage.merge(previous: prior.rows, recent: tail)
        let keepsStart = joined.first?.id == prior.rows.first?.id
        return (project(joined, hasEarlier: !keepsStart || prior.hasEarlier), next, seen.count)
    }
}

enum WatchTurn {
    struct Response: Equatable {
        let text: String
        let requestID: String?
        let replyID: String?

        init(_ text: String, requestID: String? = nil, replyID: String? = nil) {
            self.text = text
            self.requestID = requestID
            self.replyID = replyID
        }

        var isChatBacked: Bool { replyID != nil }

        func canReplay(in transcript: WatchTranscript?, own: Set<String> = []) -> Bool {
            guard isChatBacked else { return true }
            guard let requestID, let transcript else { return false }
            return WatchTurn.response(to: requestID, in: transcript, own: own) == self
        }
    }

    /// The finished answer to a message, or nil while OpenCode still works on it.
    /// `own` holds the other requests from here. OpenCode can answer several in one run, without an idle row between.
    static func answer(to id: String, in transcript: WatchTranscript, own: Set<String> = []) -> String? {
        response(to: id, in: transcript, own: own)?.text
    }

    static func response(to id: String, in transcript: WatchTranscript, own: Set<String> = []) -> Response? {
        if transcript.removedIDs.contains(id) { return .init("That request was removed from the chat.") }
        let rows = transcript.rows
        guard let start = rows.firstIndex(where: { $0.id == id }) else { return nil }
        let visible = Dictionary(transcript.lines.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
        var said: Response?, finished: Response?
        for row in rows.dropFirst(start + 1) {
            switch row.type {
            case "assistant":
                if transcript.ignoredAnswers.contains(row.id) {
                    said = nil
                    finished = nil
                } else if row.raw["error"] == .null, let words = visible[row.id] {
                    said = .init(words, requestID: id, replyID: row.id)
                    if row.finish == "stop" { finished = said }
                }
            case "synthetic" where row.isReaction: continue
            case "user" where OCInternalMessages.isInternalInput(row),
                 "synthetic" where !OCMessage.sentByOwner(row.raw):
                // Internal context before an answer can help produce it. After
                // a completed answer it cannot claim that answer or replace it.
                if let finished { return finished }
            case "user" where own.contains(row.id): return finished ?? .init("The chat went on to the next request without an answer.")
            case "user", "synthetic": return finished ?? .init("Another message arrived. The answer is in the chat.")
            case "idle": return row.outcome == "succeeded" ? said ?? .init("It’s done.") : .init("It stopped before it finished. The chat shows why.")
            default: continue
            }
        }
        return nil
    }
}

/// Holds the same scoped list state across Watch polls, including a confirmed mask
/// when the server briefly cannot answer. Restores show in history, not as new speech.
@MainActor
final class WatchHistoryVisibility {
    private var state: OCMessageDeletions?
    private var identity: String?
    private var previous: Set<String> = []
    private var restored: Set<String> = []
    private var confirmedDelete = false
    private let deleteFolders: (UUID) -> Set<String>
    private let rememberDelete: (UUID, String) -> Void

    init(deleteFolders: @escaping (UUID) -> Set<String> = { _ in [] },
         rememberDelete: @escaping (UUID, String) -> Void = { _, _ in }) {
        self.deleteFolders = deleteFolders
        self.rememberDelete = rememberDelete
    }

    func reconnect() { state?.invalidate() }

    func requireCurrentLocation(client: OCSessionClient, session: OCSession) async throws {
        guard confirmedDelete || !deleteFolders(client.api.scopeID).isEmpty else { return }
        let current = try await client.session(session.id)
        try Task.checkCancellation()
        guard current.directory == session.directory, current.workspaceID == session.workspaceID else {
            throw WatchHistoryLocationChanged(session: current)
        }
    }

    func snapshot(client: OCSessionClient, session: OCSession, requiresFresh: Bool = false) async throws -> WatchHistoryMask {
        let problem = OCError("Couldn’t check which messages are visible.")
        if session.workspaceID != nil {
            state = nil
            identity = nil
            previous = []
            restored = []
            confirmedDelete = false
            let confirmed = await permitsStockFallback(client: client, session: session)
            try Task.checkCancellation()
            guard !requiresFresh || confirmed else { throw problem }
            return .init(confirmed: confirmed)
        }
        guard let directory = session.directory, !directory.isEmpty else { throw problem }
        let key = "\(client.api.pendingTaskScope)|\(session.id)|\(session.directory ?? "")|\(session.workspaceID ?? "")"
        let scoped: OCMessageDeletions
        if let state, identity == key {
            scoped = state
        } else {
            let fresh = OCMessageDeletions.local(api: client.api, session: session)
            state = fresh
            identity = key
            previous = fresh.removedIDs
            restored = []
            confirmedDelete = false
            scoped = fresh
        }
        let generation = scoped.generation
        let check = await scoped.refresh(api: client.api, session: session)
        guard state === scoped, scoped.generation == generation, !Task.isCancelled else { throw CancellationError() }
        var confirmed = check == .confirmed
        if confirmed {
            // An empty list is still positive evidence that this folder supports Delete.
            confirmedDelete = true
            rememberDelete(client.api.scopeID, directory)
        } else if check == .unavailable {
            if !confirmedDelete { confirmed = await permitsStockFallback(client: client, session: session) }
            guard state === scoped, scoped.generation == generation, !Task.isCancelled else { throw CancellationError() }
            // A later ordinary refresh can recover; keep projecting the last confirmed mask.
            if !confirmed { scoped.invalidate() }
        }
        guard scoped.visibilityKnown, !requiresFresh || confirmed else { throw problem }
        let removed = scoped.removedIDs
        if removed != previous {
            restored.formUnion(previous.subtracting(removed))
            previous = removed
        }
        return .init(removed: removed, restored: restored, confirmed: confirmed)
    }

    private func permitsStockFallback(client: OCSessionClient, session: OCSession) async -> Bool {
        let scope = client.api.scopeID
        let folders = deleteFolders(scope)
        // No claim about plugin readiness on a never-observed pairing.
        guard !folders.isEmpty else { return true }
        guard let directory = session.directory, !folders.contains(directory) else { return false }
        // Native history reads by ID. A cached stock location cannot exempt a
        // session that moved into a known Delete folder.
        do { try await requireCurrentLocation(client: client, session: session) }
        catch { return false }
        return !deleteFolders(scope).contains(directory)
    }
}

/// Reads the chat for every request one live call is waiting on: one inbox and
/// newest history read per round for all of them, and each older prompt is found
/// once and kept in its own row cache. Requests added during a round wait for the
/// next one. Errors are counted per request so a deleted chat or a broken
/// connection stops "Thinking" instead of polling forever.
@MainActor
final class WatchCallPoller {
    private struct Tracked {
        let id: String
        var failures = 0
        var seen = false
        var rows: [OCMessage] = []
        var hasEarlier = false
        var missing = false
        var outOfRange = false

        init(_ id: String) { self.id = id }
    }

    private struct Attempt {
        var outcomes: [String: WatchTurn.Response]
        var retry: Bool
    }

    private let client: OCSessionClient
    private let visibility: WatchHistoryVisibility
    private let limit: Int
    private let pageBudget: Int
    private let failureLimit: Int
    private let maskRefreshRounds: Int
    private var requests: [Tracked] = []
    private var mask: WatchHistoryMask?
    private var maskEpoch = 0
    private var lastMaskRound = 0
    private var round = 0
    private var epoch = 0
    private var hasReadNewest = false
    private var lastNewestIDs: Set<String> = []

    init(client: OCSessionClient, visibility: WatchHistoryVisibility, limit: Int = 60,
         pageBudget: Int = 4, failureLimit: Int = 3, maskRefreshRounds: Int = 15) {
        self.client = client
        self.visibility = visibility
        self.limit = limit
        self.pageBudget = pageBudget
        self.failureLimit = failureLimit
        self.maskRefreshRounds = maskRefreshRounds
    }

    var isEmpty: Bool { requests.isEmpty }

    func add(_ requestID: String) {
        guard !requests.contains(where: { $0.id == requestID }) else { return }
        requests.append(Tracked(requestID))
    }

    /// The connection changed, so the next round confirms message visibility again.
    func reconnect() {
        epoch += 1
        mask = nil
        hasReadNewest = false
    }

    /// One read per round for all waiting requests. A queued prompt waits in the
    /// inbox; once a prompt is found its rows are kept, so older pages are walked
    /// only once for it. A round tries at most three times, so a transport that
    /// keeps cancelling its reads cannot hold the caller past its next 2-second round.
    func poll(session: OCSession, own: Set<String>) async -> [String: WatchTurn.Response] {
        guard !requests.isEmpty else { return [:] }
        for _ in 0..<3 {
            guard !Task.isCancelled else { return [:] }
            let attempt = await pollOnce(session: session, own: own)
            guard !Task.isCancelled, attempt.retry else { return attempt.outcomes }
        }
        return [:]
    }

    private func pollOnce(session: OCSession, own: Set<String>) async -> Attempt {
        // Only requests present when this round begins take part; one added while a read is in flight waits for the next round.
        let active = requests
        let activeIDs = Set(active.map(\.id))
        guard !active.isEmpty else { return Attempt(outcomes: [:], retry: false) }
        round += 1
        let roundEpoch = epoch
        var working = active
        var outcomes: [String: WatchTurn.Response] = [:]
        // Read the queue before history: a prompt promoted between the two reads is still in at least one.
        var queued = Set<String>()
        if working.contains(where: { !$0.seen }) {
            do {
                let ids = Set(try await client.inbox(session.id).compactMap { $0["id"].string })
                queued = Set(working.filter { !$0.seen && ids.contains($0.id) }.map(\.id))
                for index in working.indices where queued.contains(working[index].id) {
                    working[index].failures = 0
                }
            } catch {
                if Task.isCancelled { return Attempt(outcomes: [:], retry: false) }
                if isReconnect(error) { return Attempt(outcomes: [:], retry: true) }
                if isGone(error) {
                    return commit(resolve(active, &outcomes, "This chat is no longer there. Tell the owner to check the conversation."),
                                  outcomes: outcomes, activeIDs: activeIDs)
                }
                return commit(fail(working, &outcomes), outcomes: outcomes, activeIDs: activeIDs)
            }
        }
        guard working.contains(where: { $0.seen || !queued.contains($0.id) }) else {
            return commit(working, outcomes: outcomes, activeIDs: activeIDs)
        }
        let newest: OCHistoryPage
        do {
            newest = try await client.history(session.id, limit: limit)
        } catch {
            if Task.isCancelled { return Attempt(outcomes: [:], retry: false) }
            if isReconnect(error) { return Attempt(outcomes: [:], retry: true) }
            if isGone(error) {
                return commit(resolve(active, &outcomes, "This chat is no longer there. Tell the owner to check the conversation."),
                              outcomes: outcomes, activeIDs: activeIDs)
            }
            return commit(fail(working, &outcomes), outcomes: outcomes, activeIDs: activeIDs)
        }
        let newestIDs = Set(newest.rows.map(\.id))
        let idsChanged = !hasReadNewest || newestIDs != lastNewestIDs
        hasReadNewest = true
        lastNewestIDs = newestIDs
        var maskRefreshed = false
        if mask == nil || maskEpoch != epoch || idsChanged || round - lastMaskRound >= maskRefreshRounds {
            do {
                mask = try await visibility.snapshot(client: client, session: session, requiresFresh: true)
                maskEpoch = epoch
                lastMaskRound = round
                maskRefreshed = true
            } catch {
                if Task.isCancelled { return Attempt(outcomes: [:], retry: false) }
                if isReconnect(error) { return Attempt(outcomes: [:], retry: true) }
                if isGone(error) {
                    return commit(resolve(active, &outcomes, "This chat is no longer there. Tell the owner to check the conversation."),
                                  outcomes: outcomes, activeIDs: activeIDs)
                }
                return commit(fail(working, &outcomes), outcomes: outcomes, activeIDs: activeIDs)
            }
        }
        var olderPages: [String: OCHistoryPage] = [:]
        do {
            for index in working.indices {
                if !working[index].seen, queued.contains(working[index].id) { continue }
                if let current = mask, current.removed.contains(working[index].id) { continue }
                if working[index].seen {
                    let merged = OCHistoryPage.merge(previous: working[index].rows, recent: newest.rows)
                    if merged.contains(where: { $0.id == working[index].id }) {
                        working[index].rows = merged
                        continue
                    }
                    // A large gap or revert lost the prompt; search again from the newest page.
                    working[index].seen = false
                    working[index].rows = []
                    working[index].hasEarlier = false
                    working[index].missing = false
                    working[index].outOfRange = false
                }
                var rows = newest.rows
                var cursor = newest.next
                var pages = 1
                var found = rows.contains(where: { $0.id == working[index].id })
                var seenCursors = Set<String>()
                while !found, let next = cursor, pages < pageBudget, seenCursors.insert(next).inserted {
                    let page: OCHistoryPage
                    if let cached = olderPages[next] {
                        page = cached
                    } else {
                        page = try await client.history(session.id, cursor: next, limit: limit)
                        olderPages[next] = page
                    }
                    rows = OCHistoryPage.prepend(page.rows, to: rows)
                    cursor = page.next
                    pages += 1
                    if rows.contains(where: { $0.id == working[index].id }) { found = true }
                }
                if found {
                    working[index].rows = rows
                    working[index].hasEarlier = cursor != nil
                    working[index].seen = true
                } else {
                    working[index].outOfRange = cursor != nil
                    working[index].missing = cursor == nil
                }
            }
        } catch {
            if Task.isCancelled { return Attempt(outcomes: [:], retry: false) }
            if isReconnect(error) { return Attempt(outcomes: [:], retry: true) }
            if isGone(error) {
                return commit(resolve(active, &outcomes, "This chat is no longer there. Tell the owner to check the conversation."),
                              outcomes: outcomes, activeIDs: activeIDs)
            }
            return commit(fail(working, &outcomes), outcomes: outcomes, activeIDs: activeIDs)
        }
        // A reconnect while this round was reading must not evaluate rows with an empty or stale mask.
        if epoch != roundEpoch || mask == nil || maskEpoch != epoch {
            return Attempt(outcomes: [:], retry: true)
        }
        let currentMask = mask ?? WatchHistoryMask()
        if !maskRefreshed, working.contains(where: { outcome(for: $0, mask: currentMask, own: own) != nil }) {
            do {
                mask = try await visibility.snapshot(client: client, session: session, requiresFresh: true)
                maskEpoch = epoch
                lastMaskRound = round
                maskRefreshed = true
            } catch {
                if Task.isCancelled { return Attempt(outcomes: [:], retry: false) }
                if isReconnect(error) { return Attempt(outcomes: [:], retry: true) }
                if isGone(error) {
                    return commit(resolve(active, &outcomes, "This chat is no longer there. Tell the owner to check the conversation."),
                                  outcomes: outcomes, activeIDs: activeIDs)
                }
                return commit(fail(working, &outcomes), outcomes: outcomes, activeIDs: activeIDs)
            }
            if epoch != roundEpoch || mask == nil || maskEpoch != epoch {
                return Attempt(outcomes: [:], retry: true)
            }
        }
        let finalMask = mask ?? WatchHistoryMask()
        var remaining: [Tracked] = []
        for var request in working {
            if let response = outcome(for: request, mask: finalMask, own: own) {
                outcomes[request.id] = response
            } else {
                request.failures = 0
                remaining.append(request)
            }
        }
        return commit(remaining, outcomes: outcomes, activeIDs: activeIDs)
    }

    private func commit(_ remaining: [Tracked], outcomes: [String: WatchTurn.Response],
                        activeIDs: Set<String>) -> Attempt {
        let added = requests.filter { !activeIDs.contains($0.id) }
        requests = remaining + added
        return Attempt(outcomes: outcomes, retry: false)
    }

    private func resolve(_ active: [Tracked], _ outcomes: inout [String: WatchTurn.Response],
                         _ words: String) -> [Tracked] {
        for request in active { outcomes[request.id] = .init(words) }
        return []
    }

    private func fail(_ active: [Tracked], _ outcomes: inout [String: WatchTurn.Response]) -> [Tracked] {
        var remaining: [Tracked] = []
        for var request in active {
            request.failures += 1
            if request.failures >= failureLimit {
                outcomes[request.id] = .init("I couldn’t check the chat for the answer. Tell the owner to look in the conversation.")
            } else {
                remaining.append(request)
            }
        }
        return remaining
    }

    private func outcome(for request: Tracked, mask: WatchHistoryMask, own: Set<String>) -> WatchTurn.Response? {
        if mask.removed.contains(request.id) { return .init("That request was removed from the chat.") }
        if request.seen {
            let transcript = WatchTranscript(rows: request.rows, hasEarlier: request.hasEarlier,
                                             removedIDs: mask.removed, restoredIDs: mask.restored)
            return WatchTurn.response(to: request.id, in: transcript, own: own)
        }
        if request.outOfRange { return .init("I couldn’t find that result in the recent conversation. Check it there.") }
        if request.missing { return .init("That request was removed from the chat.") }
        return nil
    }

    private func isGone(_ error: any Error) -> Bool {
        (error as? OCError)?.status == 404
    }

    private func isReconnect(_ error: any Error) -> Bool {
        !Task.isCancelled && error is CancellationError
    }
}

extension OCSessionClient {
    /// Voice keeps the last native page: a queued prompt has no history to
    /// backfill until OpenCode admits it into the transcript.
    /// Giving IDs loads older pages, up to a bounded count, until those IDs are in the rows.
    func recentWatchTranscript(_ session: OCSession, visibility: WatchHistoryVisibility, limit: Int,
                               containing ids: Set<String> = [], pages: Int = 4) async throws -> WatchTranscript {
        let page = try await history(session.id, limit: limit)
        var rows = page.rows
        var next = page.next
        var loaded = Set(rows.map(\.id))
        var seen = Set<String>()
        var count = 1
        while !ids.isSubset(of: loaded), let cursor = next, count < pages, seen.insert(cursor).inserted {
            let older = try await history(session.id, cursor: cursor, limit: limit)
            rows = OCHistoryPage.prepend(older.rows, to: rows)
            loaded.formUnion(older.rows.map(\.id))
            next = older.next
            count += 1
        }
        let mask = try await visibility.snapshot(client: self, session: session, requiresFresh: true)
        return WatchTranscript(rows: rows, hasEarlier: next != nil, removedIDs: mask.removed, restoredIDs: mask.restored)
    }

    func visibleWatchTranscript(_ page: OCHistoryPage, session: OCSession, visibility: WatchHistoryVisibility) async throws -> WatchTranscript {
        let mask = try await visibility.snapshot(client: self, session: session, requiresFresh: true)
        return WatchTranscript(rows: page.rows, hasEarlier: page.next != nil, removedIDs: mask.removed, restoredIDs: mask.restored)
    }
}
