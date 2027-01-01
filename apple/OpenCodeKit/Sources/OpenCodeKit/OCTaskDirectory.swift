import Foundation

enum OCTaskStatus: Int, CaseIterable {
    case needsYou, working, waiting, failed, idle, stopped, done

    var title: String {
        switch self {
        case .needsYou: "Needs you"
        case .working: "Working"
        case .waiting: "Waiting"
        case .failed: "Failed"
        case .idle: "Not running"
        case .stopped: "Stopped early"
        case .done: "Done"
        }
    }

    var symbol: String {
        switch self {
        case .needsYou: "questionmark.circle"
        case .working: "circle.dotted"
        case .waiting: "clock"
        case .failed: "exclamationmark.circle"
        case .idle: "circle"
        case .stopped: "stop.circle"
        case .done: "checkmark.circle"
        }
    }

    var finished: Bool { self == .done }

    func displayTitle(for session: OCSession) -> String {
        switch self {
        case .done: session.needsReview ? "Ready for review" : "Done"
        case .needsYou: "Needs input"
        case .failed: "Needs follow-up"
        case .stopped where session.isSettled: "Stopped"
        default: title
        }
    }

    /// A task works for as long as anything runs for it, and is done when its last run ended by itself.
    /// A list of steps it never ticked off doesn’t make it cut short, and one the coordinator has settled is done,
    /// unless someone stopped it. That one is over too, but it says so and can still go on.
    init(session: OCSession, active: Bool, hasDecision: Bool, work: OCTaskWork = OCTaskWork()) {
        if hasDecision { self = .needsYou }
        else if work.isRunning(active: active) { self = .working }
        else if session.isMarkedDone { self = .done }
        else if work.cutOff { self = .stopped }
        else if session.isSettled { self = session.outcome == "interrupted" ? .stopped : .done }
        else {
            switch session.outcome {
            case "succeeded": self = .done
            case "failed": self = .failed
            case "interrupted": self = .stopped
            default: self = .idle
            }
        }
    }
}

struct OCTaskDecision: Identifiable, Sendable, Equatable {
    enum Kind: String, Sendable { case permission, form }

    let sessionID: String
    let requestID: String
    let kind: Kind
    let raw: OCValue

    init?(sessionID: String, kind: Kind, raw: OCValue) {
        guard raw["sessionID"].string == sessionID, let requestID = raw["id"].string, !requestID.isEmpty else { return nil }
        self.sessionID = sessionID
        self.requestID = requestID
        self.kind = kind
        self.raw = raw
    }

    var id: String { "\(sessionID).\(kind.rawValue).\(requestID)" }
    var title: String {
        switch kind {
        case .permission: "Permission requested"
        case .form: raw["title"].string ?? "Input requested"
        }
    }
    var subtitle: String? {
        switch kind {
        case .permission: raw["action"].string.map { OCPermissionAction($0).summary(resources: raw["resources"]) }
        case .form: nil
        }
    }

    static func read(_ client: OCSessionClient, id: String,
                     canRead: (@MainActor @Sendable () -> Bool)? = nil) async throws -> [Self] {
        async let permissions = decisionRows(canRead) { try await client.permissions(id) }
        async let forms = decisionRows(canRead) { try await client.forms(id) }
        let (asks, questions): ([OCValue], [OCValue])
        do { (asks, questions) = try await (permissions, forms) }
        catch let error as OCError where error.status == 404 { return [] } // Deleted since the list was read.
        return asks.compactMap { Self(sessionID: id, kind: .permission, raw: $0) }
            + questions.compactMap { Self(sessionID: id, kind: .form, raw: $0) }
    }

    private static func decisionRows(_ canRead: (@MainActor @Sendable () -> Bool)?,
                                     load: @Sendable () async throws -> [OCValue]) async throws -> [OCValue] {
        if let canRead, !(await canRead()) { return [] }
        try Task.checkCancellation()
        let rows = try await load()
        if let canRead, !(await canRead()) { return [] }
        return rows
    }
}

struct OCTaskRecord: Identifiable, Equatable, Sendable {
    let session: OCSession
    let channel: OCSession
    let nativeStatus: OCTaskStatus
    /// Keep the visible request and its status in the same directory snapshot.
    let decision: OCTaskDecision?
    var work = OCTaskWork()
    var wait: OCTaskWait?

    init(session: OCSession, channel: OCSession, status: OCTaskStatus, decision: OCTaskDecision?,
         work: OCTaskWork = OCTaskWork(), wait: OCTaskWait? = nil) {
        self.session = session
        self.channel = channel
        nativeStatus = status
        self.decision = decision
        self.work = work
        self.wait = wait
    }

    var status: OCTaskStatus {
        guard wait != nil, nativeStatus != .needsYou, nativeStatus != .working, !session.isMarkedDone else {
            return nativeStatus
        }
        return session.needsReview ? .done : .waiting
    }

    var id: String { session.id }
    var title: String { session.parentID == nil ? session.sidebarTitle : session.displayName }
    /// Whose task a worker's is. A project's own conversation can be a task too, and belongs to no other.
    var project: String? { session.parentID == nil ? nil : String(localized: "Task in \(channel.sidebarTitle)") }

    func viewed(_ id: String, through idle: Int) -> Self {
        .init(session: session.id == id ? session.viewed(through: idle) : session,
              channel: channel.id == id ? channel.viewed(through: idle) : channel,
              status: nativeStatus, decision: decision, work: work, wait: wait)
    }

    var resolvedAt: Date? { session.idleAt ?? session.updatedAt }
    /// When the work itself last moved. Renaming a task or marking it read changes its record, not this.
    var changedAt: Date? {
        switch status {
        case .working, .needsYou: session.updatedAt
        case .done: resolvedAt
        default: session.idleAt ?? session.createdAt ?? session.updatedAt
        }
    }
    // A successful run can still have a reply awaiting its first review.
    // A task stopped on purpose asks for nothing; one that was cut off does.
    var isOpen: Bool {
        if session.needsReview { return true }
        return status == .stopped ? work.cutOff || !session.isSettled : !status.finished
    }

    func matches(_ query: String) -> Bool {
        let agentTitle = session.agent.map { OCModelAgent.displayTitle(for: $0) }
        return query.isEmpty || [title, channel.sidebarTitle, session.agent, agentTitle, session.modelLabel, status.displayTitle(for: session)]
            .compactMap { $0 }.contains { $0.localizedStandardContains(query) }
    }
}

struct OCTaskRows {
    var open: [OCTaskRecord] = []
    var resolved: [OCTaskRecord] = []
    var hasOlderResolved = false
    var now = Date.now

    // These are display groups, not extra task states. An interrupted task
    // still needs follow-up even though the agent is no longer running.
    var important: [OCTaskRecord] { open.filter { !waits($0) } }
    var canWait: [OCTaskRecord] { open.filter(waits) }

    /// Nothing depends on a task that never ran, or on a result that has been ready for a day.
    private func waits(_ task: OCTaskRecord) -> Bool {
        task.status == .waiting || task.status == .idle
            || task.status == .done && (task.resolvedAt ?? .distantPast) < now.addingTimeInterval(-24 * 60 * 60)
    }
}

/// A complete stock location list is evidence that a known path is cold. A missing
/// list (or a session without a path) does not establish that.
struct OCTaskLocationScope: Equatable, Sendable {
    let loaded: Set<String>?
    let loadedLocal: Set<String>?
    let closed: Set<String>
    /// The server has this list but didn't deliver it. Looking everywhere instead would open every folder.
    let unanswered: Bool

    init(loaded: Set<String>?, loadedLocal: Set<String>? = nil, closed: Set<String> = [], unanswered: Bool = false) {
        self.loaded = loaded
        self.loadedLocal = loadedLocal ?? loaded
        self.closed = closed
        self.unanswered = unanswered
    }

    func excluding(_ directories: Set<String>) -> Self {
        Self(loaded: loaded, loadedLocal: loadedLocal, closed: closed.union(directories), unanswered: unanswered)
    }

    static func read(_ api: OCAPI) async -> Self {
        do {
            let found = try await api.loadedLocations()
            return Self(loaded: found.directories, loadedLocal: found.local)
        }
        catch let error as OCError where error.status == 404 { return Self(loaded: nil) }
        catch { return Self(loaded: nil, unanswered: true) }
    }

    /// Rows and steps can wait for the next refresh.
    func mayPreview(_ directory: String?) -> Bool { !unanswered && mayRead(directory) }

    func mayRead(_ directory: String?) -> Bool {
        guard let directory, !directory.isEmpty else { return true }
        return !closed.contains(directory) && (loaded?.contains(directory) ?? true)
    }
}

struct OCWaitingTask: Equatable, Sendable {
    let task: OCTaskRecord
    let decisions: [OCTaskDecision]
    /// The conversations it works for, up to the channel.
    let parents: Set<String>
}

struct OCTaskDirectory: Equatable, Sendable {
    private(set) var channels: [OCSession]
    private(set) var tasks: [OCTaskRecord]
    let decisions: [String: [OCTaskDecision]]
    let decisionsUnavailable: Bool

    init(sessions: [OCSession], active: Set<String>, decisions: [String: [OCTaskDecision]] = [:],
         work: [String: OCTaskWork] = [:], decisionsUnavailable: Bool = false) {
        self.init(base: .init(sessions), active: active, decisions: decisions, work: work,
                  decisionsUnavailable: decisionsUnavailable, reusing: nil, views: [:])
    }

    /// Both board stages use the same session and ancestor index.
    struct Base: Sendable {
        let sessions: [String: OCSession]
        let ids: Set<String>
        fileprivate let channels: [String]
        fileprivate let roots: [String: String]
        fileprivate let order: [String]

        fileprivate init(_ sessions: [OCSession]) {
            var byID: [String: OCSession] = [:]
            var order: [String] = []
            for row in sessions where byID[row.id] == nil {
                byID[row.id] = row
                order.append(row.id)
            }
            self.sessions = byID
            self.order = order
            let roots = byID.compactMapValues { OCTaskDirectory.channel(for: $0, in: byID)?.id }
            self.roots = roots
            ids = Set(roots.keys)
            channels = order.filter { roots[$0] == $0 }
        }

        @concurrent
        func project(active: Set<String>, decisions: [String: [OCTaskDecision]], work: [String: OCTaskWork],
                     decisionsUnavailable: Bool, reusing previous: OCTaskDirectory?,
                     views: [String: Int] = [:]) async -> OCTaskDirectory {
            OCTaskDirectory(base: self, active: active, decisions: decisions, work: work,
                            decisionsUnavailable: decisionsUnavailable, reusing: previous, views: views)
        }
    }

    @concurrent
    static func prepare(_ sessions: [OCSession]) async -> Base { Base(sessions) }

    private init(base: Base, active: Set<String>, decisions: [String: [OCTaskDecision]],
                 work: [String: OCTaskWork], decisionsUnavailable: Bool, reusing previous: Self?,
                 views: [String: Int]) {
        func row(_ id: String) -> OCSession? {
            guard let row = base.sessions[id] else { return nil }
            return views[id].map { row.viewed(through: $0) } ?? row
        }
        channels = base.channels.compactMap(row)
        let prior = Dictionary((previous?.tasks ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func record(_ id: String) -> OCTaskRecord? {
            guard let session = row(id) else { return nil }
            let request = decisions[id]?.first
            guard session.parentID != nil || request != nil,
                  let root = base.roots[id], let channel = row(root) else { return nil }
            let own = (work[id] ?? OCTaskWork()).own(of: session)
            let status = OCTaskStatus(session: session, active: active.contains(id), hasDecision: request != nil, work: own)
            if let old = prior[id], old.session == session, old.channel == channel,
               old.nativeStatus == status, old.decision == request, old.work == own { return old }
            return OCTaskRecord(session: session, channel: channel, status: status, decision: request, work: own)
        }
        // An unchanged board (including a step or counter update without a
        // move) keeps its order instead of sorting the entire history again.
        let ordered = (previous?.tasks.compactMap { record($0.id) } ?? [])
            + base.order.filter { prior[$0] == nil }.compactMap(record)
        tasks = zip(ordered.dropFirst(), ordered).contains { Self.precedes($0.0, $0.1) }
            ? ordered.sorted(by: Self.precedes) : ordered
        self.decisions = decisions.filter { base.ids.contains($0.key) }
        self.decisionsUnavailable = decisionsUnavailable
    }

    private static func precedes(_ left: OCTaskRecord, _ right: OCTaskRecord) -> Bool {
        if left.status != right.status { return left.status.rawValue < right.status.rawValue }
        let lhs = left.changedAt ?? .distantPast
        let rhs = right.changedAt ?? .distantPast
        return lhs == rhs ? left.id < right.id : lhs > rhs
    }

    func applying(_ waits: [String: OCTaskWait]) -> Self {
        guard !waits.isEmpty || tasks.contains(where: { $0.wait != nil }) else { return self }
        var result = self
        var moved = false
        for index in result.tasks.indices {
            let item = result.tasks[index]
            let evidence = item.session.parentID == nil ? nil : waits[item.id]
            if item.wait != evidence {
                result.tasks[index].wait = evidence
                if result.tasks[index].status != item.status { moved = true }
            }
        }
        if moved { result.tasks.sort(by: Self.precedes) }
        return result
    }

    func channel(for sessionID: String) -> OCSession? {
        channels.first { $0.id == sessionID } ?? tasks.first { $0.id == sessionID }?.channel
    }

    func viewed(_ id: String, through idle: Int) -> Self? {
        var updated = self
        if let index = channels.firstIndex(where: { $0.id == id }) {
            updated.channels[index] = channels[index].viewed(through: idle)
        }
        var moved = false
        for index in tasks.indices {
            let task = tasks[index]
            guard task.id == id || task.channel.id == id else { continue }
            updated.tasks[index] = task.viewed(id, through: idle)
            if updated.tasks[index].status != task.status { moved = true }
        }
        if moved { updated.tasks.sort(by: Self.precedes) }
        return updated == self ? nil : updated
    }

    func following(_ id: String, steps: [OCSessionTodo]) -> Self? {
        guard let index = tasks.firstIndex(where: { $0.id == id }), tasks[index].work.steps != steps else { return nil }
        var updated = self
        updated.tasks[index].work.steps = steps
        return updated
    }

    func sidebarMatches(_ query: String) -> [OCTaskRecord] {
        guard !query.isEmpty else { return [] }
        return tasks.filter { $0.session.parentID != nil && $0.matches(query) }
    }

    /// OpenCode keeps a worker's question on the worker's own session. Find the
    /// ones below a conversation, so its chat can offer the answers too.
    func waiting(under sessionID: String) -> [(task: OCTaskRecord, decision: OCTaskDecision)] {
        waiting.filter { $0.parents.contains(sessionID) }.flatMap { row in row.decisions.map { (row.task, $0) } }
    }

    /// Every task that waits for an answer, in the order of the list.
    var waiting: [OCWaitingTask] {
        guard !decisions.isEmpty else { return [] }
        let parents = Dictionary(tasks.map { ($0.id, $0.session.parentID) }, uniquingKeysWith: { first, _ in first })
        return tasks.compactMap { task in
            guard let asks = decisions[task.id], !asks.isEmpty else { return nil }
            var parent = task.session.parentID
            var visited = Set<String>()
            while let id = parent, visited.insert(id).inserted { parent = parents[id] ?? nil }
            return OCWaitingTask(task: task, decisions: asks, parents: visited)
        }
    }

    func visibleRows(channelID: String?, all: Bool, query: String, now: Date, calendar: Calendar) -> OCTaskRows {
        let includeAllDates = all || !query.isEmpty
        var rows = OCTaskRows(now: now)
        for task in tasks where channelID == nil || task.channel.id == channelID {
            let matches = task.matches(query) || decisions[task.id]?.contains(where: {
                $0.title.localizedStandardContains(query) || $0.subtitle?.localizedStandardContains(query) == true
            }) == true
            guard matches else { continue }
            if task.isOpen {
                rows.open.append(task)
            } else if includeAllDates || task.resolvedAt.map({ calendar.isDate($0, inSameDayAs: now) }) == true {
                rows.resolved.append(task)
            } else {
                rows.hasOlderResolved = true
            }
        }
        rows.resolved.sort {
            let lhs = $0.resolvedAt ?? .distantPast
            let rhs = $1.resolvedAt ?? .distantPast
            return lhs == rhs ? $0.id < $1.id : lhs > rhs
        }
        return rows
    }

    private static func channel(for session: OCSession, in records: [String: OCSession]) -> OCSession? {
        var current = session
        var visited = Set<String>()
        while let parent = current.parentID {
            guard current.archivedAt == nil, visited.insert(current.id).inserted,
                  let ancestor = records[parent] else { return nil }
            current = ancestor
        }
        return current.archivedAt == nil ? current : nil
    }

    static func sessions(_ client: OCSessionClient, archived: Bool? = false, requireComplete: Bool = false) async throws -> [OCSession] {
        var rows: [OCSession] = []
        var cursor: String?
        var seen = Set<String>()
        repeat {
            try Task.checkCancellation()
            let page = try await client.list(cursor: cursor, limit: 100, archived: archived, requireComplete: requireComplete)
            rows += page.rows
            cursor = page.next
            if let cursor, !seen.insert(cursor).inserted {
                throw OCError("OpenCode repeated a page of task sessions.")
            }
        } while cursor != nil
        if requireComplete, Set(rows.map(\.id)).count != rows.count {
            throw OCError("OpenCode repeated sessions in the task inventory.")
        }
        return rows
    }

    /// OpenCode has location-scoped pending lists. Include only sessions in
    /// the viewed channel, or in marked sidebar channels for Everything.
    func decisionLocations(channelID: String?, since: Date? = nil) -> [String: Set<String>] {
        let roots: [OCSession]
        if since != nil {
            roots = channels
        } else if let channelID {
            roots = channels.filter { $0.id == channelID }
        } else {
            let explicit = channels.filter(\.isSidebarChannel)
            roots = explicit.isEmpty ? channels : explicit
        }
        let rootsByID = Set(roots.map(\.id))
        let sessions = roots + tasks.filter { $0.session.parentID != nil && rootsByID.contains($0.channel.id) }.map(\.session)
        var locations: [String: Set<String>] = [:]
        for session in sessions {
            guard let path = session.directory, !path.isEmpty else { continue }
            locations[path, default: []].insert(session.id)
        }
        if let since {
            // Asking about a folder makes OpenCode open it. Leave quiet projects alone.
            let recent = Set(sessions.filter { ($0.updatedAt ?? .distantPast) >= since }.compactMap(\.directory))
            locations = locations.filter { recent.contains($0.key) }
        }
        return locations
    }

    ///
    /// A busy server or a dropped connection can fail one read, so those folders
    /// are asked again before the result counts as incomplete.
    struct LocationDecisions: Sendable {
        let owners: Set<String>
        let verified: [String: [OCTaskDecision]]?
        let incomplete: Bool
    }

    static func scanDecisionLocations(
        _ api: OCAPI, locations: [String: Set<String>], retries: [Duration],
        inventoryRevision: @MainActor @Sendable () -> UInt64,
        canRead: @escaping @MainActor @Sendable (String, UInt64) -> Bool,
        onRead: @MainActor @Sendable (String, UInt64, Set<String>, LocationDecisions) -> Void
    ) async -> Set<String> {
        func scan(_ candidates: [String: Set<String>]) async -> Set<String> {
            guard !Task.isCancelled, !candidates.isEmpty else { return [] }
            // A location-scoped read opens a closed folder. Native pending requests
            // live in loaded folders only: OpenCode drops them when a folder closes.
            let revision = await inventoryRevision()
            let scope = await OCTaskLocationScope.read(api)
            if scope.unanswered { return Set(candidates.keys) }
            return await scanOnce(api, locations: candidates.filter { scope.mayRead($0.key) },
                                  inventoryRevision: revision, canRead: canRead, onRead: onRead)
        }
        var failed = await scan(locations)
        for wait in retries where !failed.isEmpty {
            do { try await Task.sleep(for: wait) } catch { return failed }
            failed = await scan(locations.filter { failed.contains($0.key) })
        }
        return failed
    }

    private static func scanOnce(
        _ api: OCAPI, locations: [String: Set<String>], inventoryRevision: UInt64,
        canRead: @escaping @MainActor @Sendable (String, UInt64) -> Bool,
        onRead: @MainActor @Sendable (String, UInt64, Set<String>, LocationDecisions) -> Void
    ) async -> Set<String> {
        await withTaskGroup(of: (String, Set<String>, LocationDecisions).self) { group in
            var directories = locations.keys.sorted().makeIterator()
            var unanswered = Set<String>()
            func enqueue() {
                guard !Task.isCancelled, let directory = directories.next(), let allowed = locations[directory] else { return }
                group.addTask {
                    let result = await locationDecisions(api, directory: directory, allowed: allowed) {
                        canRead(directory, inventoryRevision)
                    }
                    return (directory, allowed, result)
                }
            }
            // Each location has two native reads. Keep at most four in flight
            // and let the board verify a result as soon as that location answers.
            enqueue()
            enqueue()
            while let (directory, allowed, result) = await group.next(), !Task.isCancelled {
                enqueue()
                if result.incomplete { unanswered.insert(directory) }
                await onRead(directory, inventoryRevision, allowed, result)
            }
            return unanswered
        }
    }

    private static func locationDecisions(_ api: OCAPI, directory: String, allowed: Set<String>,
                                          canRead: @MainActor @Sendable () -> Bool) async -> LocationDecisions {
        async let permissions = locationDecisionRows(api, endpoint: "/api/permission/request", directory: directory, canRead: canRead)
        async let forms = locationDecisionRows(api, endpoint: "/api/form", directory: directory, canRead: canRead)
        let (asks, questions) = await (permissions, forms)
        let owners = Set(((asks?.response["data"].array ?? []) + (questions?.response["data"].array ?? []))
            .compactMap { $0["sessionID"].string }).intersection(allowed)
        var verified: [String: [OCTaskDecision]]?
        if let asks, let questions, asks.complete, questions.complete,
           let permissions = OCHomeWidgetEvidence.requests(in: asks.response, folder: directory, owners: allowed, kind: .permission),
           let forms = OCHomeWidgetEvidence.requests(in: questions.response, folder: directory, owners: allowed, kind: .form) {
            verified = Dictionary(grouping: permissions + forms, by: \.sessionID)
        }
        return LocationDecisions(owners: owners, verified: verified, incomplete: asks?.complete != true || questions?.complete != true)
    }

    private static func locationDecisionRows(_ api: OCAPI, endpoint: String, directory: String,
                                             canRead: @MainActor @Sendable () -> Bool) async -> (response: OCValue, complete: Bool)? {
        do {
            guard await canRead() else { return ([:], true) }
            try Task.checkCancellation()
            let (response, complete) = try await api.inventory(endpoint, query: OCAPI.location(directory))
            guard await canRead() else { return ([:], true) }
            guard response["location"]["directory"].string == directory, case .array = response["data"] else { return nil }
            return (response, complete)
        } catch let error as OCError where error.folderMissing {
            // The folder is gone, usually a finished task's worktree. Nothing runs there, so nothing is waiting.
            return ([:], true)
        } catch {
            if !(await canRead()) { return ([:], true) }
            return nil
        }
    }

    static func readDecisions(
        _ client: OCSessionClient, sessionIDs: Set<String>, prior: [String: [OCTaskDecision]],
        canRead: @escaping @MainActor @Sendable (String) -> Bool
    ) async throws -> (decisions: [String: [OCTaskDecision]], verified: Set<String>) {
        let decisionIDs = sessionIDs.sorted()
        var decisions: [String: [OCTaskDecision]] = [:]
        var verified = Set<String>()
        for offset in stride(from: 0, to: decisionIDs.count, by: 4) {
            try Task.checkCancellation()
            let batch = decisionIDs[offset..<min(offset + 4, decisionIDs.count)]
            await withTaskGroup(of: (String, [OCTaskDecision]?).self) { group in
                for id in batch {
                    group.addTask { (id, try? await OCTaskDecision.read(client, id: id) { canRead(id) }) }
                }
                for await (id, items) in group {
                    if items != nil { verified.insert(id) }
                    if let values = items ?? prior[id], !values.isEmpty { decisions[id] = values }
                }
            }
        }
        try Task.checkCancellation()
        return (decisions, verified)
    }
}
