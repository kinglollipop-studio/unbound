import Foundation

/// The open conversations as the task list last read them, so a change costs one page instead of the whole list.
///
/// OpenCode lists the conversations that changed last first. A new, renamed, archived or marked conversation, or one
/// with a new message, is therefore on the first page. Starting, ending and being read leave the order alone, so those
/// conversations are read by the name in their event.
struct OCTaskInventory: Sendable {
    /// A change whose event never came is found by then.
    static let completeEvery: Duration = .seconds(600)

    struct Read: Sendable {
        let rows: [OCSession]
        /// The whole list was read, so nothing in it is older than this read.
        let complete: Bool
        /// Every page was read and can prove an exact count.
        let verified: Bool
        /// The old cache had expired, rather than simply fitting on one page.
        let reconciled: Bool
        /// The conversations that events named, with the event that did.
        let named: [String: UInt64]
        /// Those that could not be read, to be tried again.
        let failed: Set<String>
        fileprivate let byID: [String: OCSession]
        fileprivate let expirations: UInt64

        fileprivate init(rows: [OCSession], complete: Bool, verified: Bool, reconciled: Bool = false, named: [String: UInt64],
                         failed: Set<String>, expirations: UInt64) {
            self.rows = rows
            self.complete = complete
            self.verified = verified
            self.reconciled = reconciled
            self.named = named
            self.failed = failed
            self.expirations = expirations
            byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }

    private(set) var rows: [OCSession] = []
    private var byID: [String: OCSession] = [:]
    private var epoch: UInt64?
    private var completeAt: ContinuousClock.Instant?
    private var named: [String: UInt64] = [:]
    private var events: UInt64 = 0
    private var expirations: UInt64 = 0
    /// How many reads in a row failed or left a conversation out. No other change may come to ask again.
    private(set) var misses = 0

    mutating func changed(_ ids: some Sequence<String>) {
        events &+= 1
        for id in ids { named[id] = events }
    }

    mutating func missed() { misses += 1 }

    func row(_ id: String) -> OCSession? { byID[id] }

    func currentRow(_ id: String, epoch: UInt64) -> OCSession? {
        guard self.epoch == epoch, completeAt != nil, named[id] == nil else { return nil }
        return byID[id]
    }

    /// Waits longer each time, up to a minute.
    func retryWait(_ pause: Duration) -> Duration? {
        misses == 0 ? nil : min(pause * (1 << min(misses - 1, 5)), .seconds(60))
    }

    /// The next read goes through the whole list again.
    mutating func expire() {
        completeAt = nil
        expirations &+= 1
    }

    @concurrent
    func read(_ client: OCSessionClient, epoch: UInt64, now: ContinuousClock.Instant = .now,
              verifiesTotals: Bool = false) async throws -> Read {
        let known = self.epoch == epoch && completeAt.map { now - $0 < Self.completeEvery } == true ? rows : nil
        let newest = known?.compactMap(\.updatedAt).max()
        // A page can only be asked for once the one before it arrived, so the whole list comes in one.
        let limit = known == nil ? OCSessionClient.wholeList : 100
        var page = try await client.list(limit: limit, archived: false, waiting: false)
        var listed = page.rows
        var verified = page.verified
        var fullBoardSweep = true
        var seen = Set<String>()
        while let cursor = page.next {
            // From here on the list is as it was.
            if let known, let newest, let last = page.rows.last?.updatedAt, last < newest {
                if !verifiesTotals { return try await merged(listed, into: known, client: client) }
                // The widget needs the remaining pages, not another board preview/decision sweep.
                fullBoardSweep = false
            }
            guard seen.insert(cursor).inserted else { throw OCError("OpenCode repeated a page of task sessions.") }
            try Task.checkCancellation()
            page = try await client.list(cursor: cursor, limit: OCSessionClient.wholeList, archived: false, waiting: false)
            listed += page.rows
            verified = verified && page.verified
        }
        return Read(rows: listed, complete: fullBoardSweep, verified: verified && Set(listed.map(\.id)).count == listed.count,
                    reconciled: known == nil,
                    named: named, failed: [], expirations: expirations)
    }

    mutating func accept(_ read: Read, epoch: UInt64, now: ContinuousClock.Instant = .now) {
        rows = read.rows
        byID = read.byID
        self.epoch = epoch
        // A read that began before the list expired doesn't count as the new one.
        if read.complete, read.expirations == expirations { completeAt = now }
        misses = read.failed.isEmpty ? 0 : misses + 1
        // An event that came during the read may be newer than what it found.
        for (id, event) in read.named where named[id] == event && !read.failed.contains(id) { named[id] = nil }
    }

    private enum Named: Sendable { case row(OCSession), gone, failed }

    private func merged(_ listed: [OCSession], into known: [OCSession], client: OCSessionClient) async throws -> Read {
        let ids = Set(listed.map(\.id))
        let found = await withTaskGroup(of: (String, Named).self) { group in
            var waiting = named.keys.filter { !ids.contains($0) }.makeIterator()
            var found: [String: Named] = [:]
            func next() {
                guard !Task.isCancelled, let id = waiting.next() else { return }
                group.addTask {
                    do {
                        let row = try await client.session(id)
                        return (id, row.archivedAt == nil ? .row(row) : .gone)
                    } catch let error as OCError where error.status == 404 { return (id, .gone) }
                    catch { return (id, .failed) }
                }
            }
            for _ in 0..<4 { next() }
            while let (id, result) = await group.next() {
                found[id] = result
                next()
            }
            return found
        }
        try Task.checkCancellation()
        var rows = listed
        var kept = ids
        for old in known where kept.insert(old.id).inserted {
            switch found[old.id] {
            case .row(let row): rows.append(row)
            case .gone: break
            case .failed, nil: rows.append(old)
            }
        }
        for case (let id, .row(let row)) in found where kept.insert(id).inserted { rows.append(row) }
        return Read(rows: rows, complete: false, verified: false, named: named,
                    failed: Set(found.compactMap { if case .failed = $0.value { $0.key } else { nil } }),
                    expirations: expirations)
    }
}
