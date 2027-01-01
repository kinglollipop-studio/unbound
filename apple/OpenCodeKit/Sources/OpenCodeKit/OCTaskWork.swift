import Foundation

/// Something OpenCode still runs for a chat after its reply has ended, such as a long command.
struct OCTaskJob: Identifiable, Equatable, Sendable {
    let id, sessionID, kind: String
    let childID: String?
    let started: Date?

    /// Nil for finished work, and for a command that is meant to stay up, like a preview server.
    init?(_ raw: OCValue) {
        guard let id = raw["id"].string, let sessionID = raw["sessionID"].string,
              raw["status"].string == "running", raw["persistent"].bool != true else { return nil }
        self.id = id
        self.sessionID = sessionID
        kind = raw["kind"].string ?? ""
        childID = raw["childSessionID"].string
        started = raw["time"]["started"].int.map { Date(timeIntervalSince1970: Double($0) / 1_000) }
    }

    /// Everything that runs on this server, by the chat it belongs to.
    /// A helper counts for its own chat and for the one that started it.
    static func read(_ api: OCAPI) async throws -> (rows: [String: [Self]], complete: Bool) {
        let response = try await api.inventory("/api/experimental/job", query: ["status": "running"])
        guard case .array(let rows) = response.data["data"] else { throw OCError("OpenCode did not return its background work.") }
        let complete = response.complete && rows.allSatisfy {
            $0["id"].string?.isEmpty == false && $0["sessionID"].string?.isEmpty == false && $0["status"] == "running"
        }
        return (grouped(rows.compactMap(Self.init)), complete)
    }

    static func grouped(_ jobs: [Self]) -> [String: [Self]] {
        var result: [String: [Self]] = [:]
        for job in jobs {
            result[job.sessionID, default: []].append(job)
            if let child = job.childID, child != job.sessionID { result[child, default: []].append(job) }
        }
        return result
    }

    /// OpenCode keeps a helper's entry on "running" when the server dies, so an entry alone isn't proof of work.
    /// Returns the entries that still count, and the helpers that were cut off and never picked up again.
    static func settled(_ jobs: [String: [Self]], sessions: [OCSession], active: Set<String>,
                        now: Date = .now) -> (jobs: [String: [Self]], cutOff: Set<String>) {
        let known = Dictionary(sessions.map { ($0.id, $0) }) { first, _ in first }
        var cutOff = Set<String>()

        func counts(_ job: Self) -> Bool {
            guard job.kind == "subagent", let child = job.childID, let started = job.started,
                  let helper = known[child] else { return true }
            // A helper that waits for work of its own is idle, but not finished.
            if jobs[child, default: []].contains(where: { $0.sessionID == child && $0.childID != child && counts($0) }) { return true }
            if let idle = helper.idleAt, idle > started { return false }
            // One that was only just started may not be listed as active yet.
            if active.contains(child) || now.timeIntervalSince(started) < 60 { return true }
            cutOff.insert(child)
            return false
        }

        let left = jobs.mapValues { $0.filter(counts) }.filter { !$0.value.isEmpty }
        return (left, cutOff.subtracting(active).subtracting(left.keys))
    }

    static func runningFor(_ jobs: [Self], now: Date) -> String {
        guard let started = jobs.compactMap(\.started).min(), now.timeIntervalSince(started) >= 60 else {
            return String(localized: "Running in the background")
        }
        let time = Duration.seconds(now.timeIntervalSince(started))
            .formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2))
        return String(localized: "Running in the background for \(time)")
    }
}

/// What a task's own reply doesn't say: which steps are left, and what still runs.
struct OCTaskWork: Equatable, Sendable {
    var steps: [OCSessionTodo] = []
    var jobs: [OCTaskJob] = []
    /// The server stopped while the task ran, and nobody has continued it.
    var cutOff = false

    /// The steps that count. A step that was dropped is neither done nor left.
    var planned: [OCSessionTodo] { steps.filter { $0.status != "cancelled" } }
    var finished: Int { planned.count { $0.status == "completed" } }
    var hasOpenSteps: Bool { planned.contains { $0.status != "completed" } }
    var position: OCStepPosition? { OCStepPosition(steps) }

    func isRunning(active: Bool) -> Bool { active || !jobs.isEmpty }

    /// The step under way, or the last one when all are done.
    var current: OCSessionTodo? {
        planned.first { $0.status == "in_progress" } ?? planned.first { $0.status != "completed" } ?? planned.last
    }

    /// A project's helpers are tasks of their own, so they don't count as its own work.
    func own(of session: OCSession) -> Self {
        guard session.parentID == nil else { return self }
        return Self(steps: steps, jobs: jobs.filter { $0.kind != "subagent" })
    }

    /// What runs besides pictures and videos that are being made.
    var withoutMedia: Self {
        Self(steps: steps, jobs: jobs.filter { OCMadeKind(rawValue: $0.kind) == nil }, cutOff: cutOff)
    }

    var stoppedNote: String {
        planned.isEmpty ? String(localized: "Nothing is running")
            : String(localized: "\(finished) of \(planned.count) steps done, nothing is running")
    }

    /// The newest list of steps, from OpenCode's own record of the task. It looks back only as far as the last
    /// read did, because a working task is asked again and again.
    static func steps(_ client: OCSessionClient, session: OCSession, known: OCTaskStepsRead? = nil,
                      canRead: @MainActor @Sendable (String?) -> Bool) async throws -> OCTaskStepsRead? {
        let key = OCTaskStepsRead.Key(session)
        // Which steps still count after a rewind is worked out on the task's page.
        guard session.raw["revert"] == .null else { return OCTaskStepsRead(key: key, steps: []) }
        var seen: String?
        var observedModel: OCTaskObservedModel?
        var readsNewestPage = true
        // A working task keeps its list current, so the newest few messages usually hold it.
        // The whole board reads this often, and fifty messages of every task add up.
        var query = ["type": "assistant", "order": "desc", "limit": "10"]
        for limit in [10, 50, 50] {
            guard await canRead(session.directory) else { return nil }
            try Task.checkCancellation()
            let response = try await client.api.sessionMedia(session.id, .history, query: query, waiting: false)
            let rows = response["data"].array
            let messages = try rows.reversed().map(OCMessage.init(raw:))
            if readsNewestPage {
                observedModel = OCTaskObservedModel.latestAssistant(in: messages)
                readsNewestPage = false
            }
            // The message being written can still get a list, so it is looked at again.
            if seen == nil { seen = rows.first { $0["time"]["completed"] != .null }?["id"].string }
            if let found = OCSessionTodo.latest(messages, boundary: nil) {
                // A list in the message being written can still be rewound without touching the ones before it.
                let unfinished = rows.prefix { $0["time"]["completed"] == .null }.count
                let isOpen = try OCSessionTodo.latest(rows.prefix(unfinished).map(OCMessage.init(raw:)), boundary: nil) != nil
                return OCTaskStepsRead(key: key, steps: found, seen: isOpen ? nil : seen, observedModel: observedModel)
            }
            if let known, let last = known.seen, rows.contains(where: { $0["id"].string == last }) {
                return OCTaskStepsRead(key: key, steps: known.steps, seen: seen ?? last, observedModel: observedModel)
            }
            guard rows.count == limit, let next = response["cursor"]["next"].string else { break }
            query = ["cursor": next, "limit": "50"]
        }
        return OCTaskStepsRead(key: key, steps: [], seen: seen, observedModel: observedModel)
    }
}

/// The checklists that events announce. While events arrive, a task whose steps were read once needs no more reads.
struct OCAnnouncedSteps {
    /// Goes up when events begin or end. A read that spans that moment can have missed a list.
    private(set) var stream: UInt64 = 0
    private var open = false
    private var followed: Set<String> = []
    /// What was announced since a task's steps were last asked for.
    private(set) var lists: [String: [OCSessionTodo]] = [:]
    /// Rewound since their steps were last asked for, so the answer can be from before.
    private(set) var rewound: Set<String> = []
    private var scripts: [String: [OCSessionTodo]] = [:]

    mutating func begin() {
        end()
        open = true
    }

    mutating func end() {
        let next = stream &+ 1
        self = Self()
        stream = next
    }

    mutating func accept(_ kind: String, _ data: OCValue) -> (id: String, steps: [OCSessionTodo])? {
        guard open, let id = data["sessionID"].string, let steps = OCSessionTodo.announced(kind, data) else { return nil }
        // A script repeats its list with everything else it reports. By then a newer one can exist.
        if let call = data["id"].string {
            let said = scripts[call]
            scripts[call] = kind == "session.tool.progress" ? steps : nil
            if said == steps { return nil }
        }
        lists[id] = steps
        return (id, steps)
    }

    func follows(_ id: String) -> Bool { open && followed.contains(id) }

    mutating func reading(_ ids: some Sequence<String>) -> UInt64 {
        for id in ids {
            lists[id] = nil
            rewound.remove(id)
        }
        return stream
    }

    mutating func read(_ ids: some Sequence<String>, during started: UInt64) {
        if open, started == stream { followed.formUnion(ids) }
    }

    /// A rewind can take the newest list with it.
    mutating func forget(_ id: String) {
        followed.remove(id)
        lists[id] = nil
        rewound.insert(id)
    }
}

struct OCTaskStepsRead: Equatable, Sendable {
    struct Key: Equatable, Sendable {
        let updated, idle: Date?
        let revert: OCValue

        init(_ session: OCSession) {
            updated = session.updatedAt
            idle = session.idleAt
            revert = session.raw["revert"]
        }
    }

    var key: Key
    var steps: [OCSessionTodo]
    /// The newest finished message that was searched. Nothing before it can change the steps.
    var seen: String?
    /// The model on the newest assistant step, when that step names one.
    var observedModel: OCTaskObservedModel? = nil

    /// The tasks whose steps decide what the list says about them. Older finished work stays as it was left.
    static func wanted(_ sessions: [OCSession], running: Set<String>, known: [String: Self], now: Date = .now) -> [OCSession] {
        let recent = now.addingTimeInterval(-3 * 24 * 60 * 60)
        return Array(sessions.filter { session in
            session.parentID != nil && session.archivedAt == nil &&
                (running.contains(session.id) || (session.updatedAt ?? .distantPast) >= recent)
        }
        .sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        .prefix(40)
        .filter { known[$0.id]?.key != Key($0) })
    }

    static func read(_ client: OCSessionClient, sessions: [OCSession], known: [String: Self] = [:],
                     canRead: @escaping @MainActor @Sendable (String?) -> Bool) async -> [String: Self] {
        await withTaskGroup(of: (String, Self?).self) { group in
            var waiting = sessions.makeIterator()
            var found: [String: Self] = [:]
            func next() {
                guard !Task.isCancelled, let session = waiting.next() else { return }
                group.addTask {
                    (session.id, try? await OCTaskWork.steps(client, session: session, known: known[session.id], canRead: canRead))
                }
            }
            for _ in 0..<4 { next() }
            while let (id, value) = await group.next() {
                if let value { found[id] = value }
                next()
            }
            return found
        }
    }
}

extension OCSession {
    /// One plain sentence that the coordinator plugin keeps about a task.
    var summary: String? {
        guard let text = raw["metadata"]["unbound.summary"]["text"].string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }
}

extension OCTaskStatus {
    func label(for session: OCSession, work: OCTaskWork) -> String {
        let title = displayTitle(for: session)
        guard self == .working, let step = work.position else { return title }
        return String(localized: "\(title), step \(step.current) of \(step.total)")
    }
}

extension OCTaskRecord {
    /// What the list says after the state: the question, the step under way, or how it ended.
    func line(reply: String?) -> String? {
        if let decision { return OCTaskRowEvidence.decisionExcerpt(decision) }
        switch status {
        case .waiting:
            return wait?.label()
        case .working:
            return work.planned.first { $0.status == "in_progress" }?.content ?? session.summary ?? Self.firstSentence(reply)
        case .stopped:
            return work.planned.isEmpty ? session.summary ?? Self.firstSentence(reply) : work.stoppedNote
        default:
            return session.summary ?? Self.firstSentence(reply)
        }
    }

    /// "Working, step 4 of 5"
    var stateLabel: String { status.label(for: session, work: work) }

    static func firstSentence(_ text: String?) -> String? {
        guard let text else { return nil }
        var first: String?
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, _, _, stop in
            first = sentence?.trimmingCharacters(in: .whitespacesAndNewlines)
            stop = first?.isEmpty == false
        }
        return first?.isEmpty == false ? first : text
    }
}
