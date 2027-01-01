import Foundation

struct OCWatchDecisionRows: Sendable {
    var permissions: [OCValue]?
    var forms: [OCValue]?

    var owners: Set<String> { Set(((permissions ?? []) + (forms ?? [])).compactMap { $0["sessionID"].string }) }

    mutating func apply(_ refresh: Self) {
        if let permissions = refresh.permissions { self.permissions = permissions }
        if let forms = refresh.forms { self.forms = forms }
    }

    static func read(in directory: String, api: OCAPI, kinds: Set<OCWatchDecisionBook.Kind>) async -> Self {
        async let permissions = kinds.contains(.permission) ? rows("/api/permission/request", directory, api) : nil
        async let forms = kinds.contains(.form) ? rows("/api/form", directory, api) : nil
        return await Self(permissions: permissions, forms: forms)
    }

    func missing(_ kinds: Set<OCWatchDecisionBook.Kind>) -> Set<OCWatchDecisionBook.Kind> {
        kinds.filter { self[$0] == nil }
    }

    private static func rows(_ endpoint: String, _ directory: String, _ api: OCAPI) async -> [OCValue]? {
        do {
            let read = try await api.inventory(endpoint, query: OCAPI.location(directory))
            guard read.complete, read.data["location"]["directory"].string == directory,
                  case let .array(rows) = read.data["data"] else { return nil }
            return rows
        } catch let error as OCError where error.folderMissing { return [] }
        catch { return nil }
    }
}

/// One queue for session lookups: four at a time, and one request for a session however many ask.
actor OCWatchLookups {
    private let read: @Sendable (String) async -> OCSession?
    private var asked: [String: Task<OCSession?, Never>] = [:]
    private var free = 4
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private nonisolated let admission = OCReadAdmission()

    init(read: @escaping @Sendable (String) async -> OCSession?) { self.read = read }

    func session(_ id: String) async -> OCSession? {
        guard admission.isOpen else { return nil }
        if let pending = asked[id] { return await pending.value }
        let task = Task { () -> OCSession? in
            await take()
            defer { give() }
            guard !Task.isCancelled, admission.isOpen else { return nil }
            return await OCAPI.$readAdmission.withValue(admission) { await read(id) }
        }
        asked[id] = task
        let found = await task.value
        asked[id] = nil
        return found
    }

    nonisolated func invalidate() { admission.close() }

    func cancel() {
        invalidate()
        for task in asked.values { task.cancel() }
    }

    private func take() async {
        if free > 0 { free -= 1 } else { await withCheckedContinuation { waiting.append($0) } }
    }

    private func give() {
        if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
    }
}

/// The same limits as the task board: four session lookups, or two folders
/// with a permission and form request each. Reuse ancestors and never chase a cycle.
enum OCWatchReads {
    static func resolve(_ ids: Set<String>, known: [String: OCSession],
                        read: @escaping @Sendable (String) async -> OCSession?) async -> [String: OCSession] {
        var sessions = known
        var visited = Set<String>()
        var wave = ids
        while !wave.isEmpty, !Task.isCancelled {
            visited.formUnion(wave)
            let missing = wave.filter { sessions[$0] == nil }.sorted()
            for row in await bounded(missing, limit: 4, read).compactMap({ $0 }) {
                sessions[row.id] = row
            }
            wave = Set(wave.compactMap { sessions[$0]?.parentID }).subtracting(visited)
        }
        return sessions
    }

    /// Orders folders for one bounded sweep: the open chat first, then least recently
    /// read so quiet or unknown folders rotate in; folders already waiting for an answer
    /// win ties on a fresh visit.
    static func sweepOrder(_ folders: [String], open: String?, pending: Set<String>,
                           readAt: [String: ContinuousClock.Instant],
                           now: ContinuousClock.Instant) -> [String] {
        let never = now - .seconds(86_400)
        return folders.sorted { lhs, rhs in
            let left = (lhs == open ? 0 : 1, readAt[lhs] ?? never,
                        pending.contains(lhs) ? 0 : 1, lhs)
            let right = (rhs == open ? 0 : 1, readAt[rhs] ?? never,
                         pending.contains(rhs) ? 0 : 1, rhs)
            return left < right
        }
    }

    /// Reads start in the order given. `each` gets a result as soon as it is back.
    static func bounded<Input: Sendable, Output: Sendable>(
        _ values: [Input], limit: Int, _ read: @escaping @Sendable (Input) async -> Output,
        each: @MainActor (Output) async -> Void = { _ in }
    ) async -> [Output] {
        await withTaskGroup(of: Output.self) { group in
            var remaining = values.makeIterator()
            func enqueue() {
                guard !Task.isCancelled, let value = remaining.next() else { return }
                group.addTask { await read(value) }
            }
            for _ in 0..<limit { enqueue() }
            var result: [Output] = []
            for await value in group {
                result.append(value)
                enqueue()
                await each(value)
            }
            return result
        }
    }
}

/// The native pending lists are per folder. While one is loading, newer stream
/// events win over its response, even when the server published a close before
/// updating its pending list.
struct OCWatchDecisionBook {
    enum Kind: Hashable, Sendable { case permission, form }

    static let eventTypes = [
        "permission.asked", "permission.replied", "form.created", "form.replied", "form.cancelled",
        "location.shutdown", "session.deleted", "session.execution.interrupted",
    ]

    private enum Change {
        case open(Kind, String, OCValue)
        case close(Kind, String, String)
        case removeFolder(String)
        case removeOwner(String)
    }

    private(set) var rows: [String: OCWatchDecisionRows] = [:]
    private var duringSnapshot: [Change]?
    private var sequence: UInt64 = 0
    private var itemChangedAt: [String: UInt64] = [:]
    private var ownerChangedAt: [String: UInt64] = [:]
    private var folderChangedAt: [String: UInt64] = [:]
    var readingSnapshot: Bool { duringSnapshot != nil }
    /// A point in the decision stream before a lookup starts; it lets a fetched
    /// row yield to any newer event for that request while the lookup was in flight.
    var revision: UInt64 { sequence }

    mutating func beginSnapshot() { duringSnapshot = [] }
    mutating func endSnapshot() { duringSnapshot = nil }

    mutating func retain(folders: Set<String>) {
        // A request opened from an alert before its folder is known stays until it is placed.
        rows = rows.filter { $0.key.isEmpty || folders.contains($0.key) }
        replay()
    }

    mutating func merge(_ reply: OCWatchDecisionRows, in folder: String) {
        rows[folder, default: .init()].apply(reply)
        replay()
    }

    @discardableResult
    mutating func accept(_ event: OCValue) -> Bool {
        let data = event["data"]
        let folder = event["location"]["directory"].string
        let change: Change
        switch event["type"].string {
        case "permission.asked", "form.created":
            let form = event["type"] == "form.created"
            let item = form ? data["form"] : data
            guard let folder, !folder.isEmpty, item["id"].string != nil, item["sessionID"].string != nil else { return false }
            change = .open(form ? .form : .permission, folder, item)
        case "permission.replied", "form.replied", "form.cancelled":
            let permission = event["type"] == "permission.replied"
            guard let id = data[permission ? "requestID" : "id"].string, let owner = data["sessionID"].string else { return false }
            change = .close(permission ? .permission : .form, id, owner)
        case "location.shutdown":
            guard let folder, !folder.isEmpty else { return false }
            change = .removeFolder(folder)
        case "session.deleted":
            guard let owner = data["sessionID"].string else { return false }
            change = .removeOwner(owner)
        default: return false
        }
        record(change)
        return true
    }

    mutating func close(_ kind: Kind, id: String, owner: String) { record(.close(kind, id, owner)) }

    /// An interrupted tool can drop its request without a reply event, so a row read before this
    /// has to be read again.
    mutating func interrupt(owner: String) {
        sequence &+= 1
        ownerChangedAt[owner] = sequence
    }

    /// Shows one exact request immediately, before a folder snapshot arrives.
    /// Recorded like a stream event so a snapshot merging older rows cannot drop it.
    mutating func open(_ kind: Kind, in folder: String, item: OCValue) {
        record(.open(kind, folder, item))
    }

    func permissionIDs(for owner: String) -> Set<String> {
        Set(rows.values.flatMap { row in
            (row.permissions ?? []).filter { $0["sessionID"].string == owner }.compactMap { $0["id"].string }
        })
    }

    /// Shows a fetched row only when no decision event for that request, its owner
    /// or its folder arrived after `revision`. A newer close or open wins over the fetch.
    @discardableResult
    mutating func open(_ kind: Kind, in folder: String, item: OCValue,
                       since revision: UInt64) -> Bool {
        guard let id = item["id"].string, let owner = item["sessionID"].string else { return false }
        let key = Self.itemKey(kind, id, owner)
        if let changed = itemChangedAt[key], changed > revision { return false }
        if let changed = ownerChangedAt[owner], changed > revision { return false }
        if let changed = folderChangedAt[folder], changed > revision { return false }
        record(.open(kind, folder, item))
        return true
    }

    private static func itemKey(_ kind: Kind, _ id: String, _ owner: String) -> String {
        (kind == .permission ? "p" : "f") + "\n" + owner + "\n" + id
    }

    private mutating func record(_ change: Change) {
        sequence &+= 1
        switch change {
        case .open(let kind, _, let item):
            if let id = item["id"].string, let owner = item["sessionID"].string {
                itemChangedAt[Self.itemKey(kind, id, owner)] = sequence
            }
        case .close(let kind, let id, let owner):
            itemChangedAt[Self.itemKey(kind, id, owner)] = sequence
        case .removeFolder(let folder):
            folderChangedAt[folder] = sequence
        case .removeOwner(let owner):
            ownerChangedAt[owner] = sequence
        }
        duringSnapshot?.append(change)
        apply(change)
    }

    private mutating func replay() {
        for change in duringSnapshot ?? [] { apply(change) }
    }

    private mutating func apply(_ change: Change) {
        switch change {
        case .open(let kind, let folder, let item):
            for other in Array(rows.keys) where other != folder {
                rows[other]?[kind]?.removeAll { $0["id"] == item["id"] && $0["sessionID"] == item["sessionID"] }
            }
            var pending = rows[folder, default: .init()][kind] ?? []
            pending.removeAll { $0["id"] == item["id"] && $0["sessionID"] == item["sessionID"] }
            pending.append(item)
            rows[folder, default: .init()][kind] = pending
        case .close(let kind, let id, let owner):
            for folder in Array(rows.keys) {
                rows[folder]?[kind]?.removeAll { $0["id"].string == id && $0["sessionID"].string == owner }
            }
        case .removeFolder(let folder):
            rows[folder] = nil
        case .removeOwner(let owner):
            for folder in Array(rows.keys) {
                rows[folder]?.permissions?.removeAll { $0["sessionID"].string == owner }
                rows[folder]?.forms?.removeAll { $0["sessionID"].string == owner }
            }
        }
    }
}

extension OCWatchDecisionRows {
    fileprivate subscript(kind: OCWatchDecisionBook.Kind) -> [OCValue]? {
        get { kind == .permission ? permissions : forms }
        set {
            if kind == .permission { permissions = newValue } else { forms = newValue }
        }
    }
}
