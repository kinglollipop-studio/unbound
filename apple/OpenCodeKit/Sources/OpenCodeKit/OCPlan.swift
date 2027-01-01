import Foundation

/// A project's ledgers, read from Unbound's OpenCode plugin: goals, the work that leads to them, small asks and what is finished.
struct OCPlan: Sendable, Equatable {
    static let pluginID = "unbound.role-selector"
    static let changed = "rpc.\(pluginID).ledgerChanged"

    struct Goal: Sendable, Equatable, Identifiable {
        let id: Int
        let title: String
        let long: Bool
        let reached: Bool
        let due: Date?

        init?(_ native: OCValue) {
            guard let id = native["id"].int, let title = native["title"].string else { return nil }
            self.id = id
            self.title = title
            long = native["horizon"].string == "long"
            reached = native["state"].string == "reached"
            due = OCPlan.day(native["due"])
        }
    }

    struct Step: Sendable, Equatable {
        enum State: String, Sendable { case done, working, owner, waiting, open }
        let title: String
        let state: State
        let reason: String?
        let until: Date?
        let due: Date?
        /// The task that does it.
        let sessionID: String?

        init?(_ native: OCValue) {
            guard let title = native["title"].string else { return nil }
            self.title = title
            state = native["state"].string.flatMap(State.init) ?? .open
            reason = OCPlan.words(native["reason"])
            until = OCPlan.day(native["until"])
            due = OCPlan.day(native["due"])
            sessionID = native["sessionID"].string
        }

        var note: String? {
            switch state {
            case .done: nil
            case .owner: reason.map { String(localized: "Waits for you: \($0)") } ?? String(localized: "Waits for you")
            case .waiting:
                [reason.map { String(localized: "Waiting for: \($0)") } ?? String(localized: "Waiting"),
                 until.map { String(localized: "until \(OCPlan.short($0))") }].compactMap { $0 }.joined(separator: ", ")
            case .working: reason ?? String(localized: "Working")
            case .open: due.map { String(localized: "Due \(OCPlan.short($0))") }
            }
        }
    }

    struct Milestone: Sendable, Equatable {
        enum State: String, Sendable { case done, now, ahead }
        /// Nil for the steps that belong to no milestone.
        let title: String?
        let state: State
        let reason: String?
        let due: Date?
        let steps: [Step]

        init(_ native: OCValue) {
            title = OCPlan.words(native["title"])
            state = native["state"].string.flatMap(State.init) ?? .ahead
            reason = OCPlan.words(native["reason"])
            due = OCPlan.day(native["due"])
            steps = native["steps"].array.compactMap(Step.init)
        }

        var note: String {
            let when = due.map(OCPlan.short)
            let line = switch state {
            case .done: String(localized: "Done")
            case .now: when.map { String(localized: "Under way, due \($0)") } ?? String(localized: "Under way")
            case .ahead: when.map { String(localized: "Due \($0)") } ?? String(localized: "Comes later")
            }
            guard state != .done, let reason else { return line }
            return line + "\n" + String(localized: "Waiting for: \(reason)")
        }
    }

    struct Decision: Sendable, Equatable {
        let title: String
        let detail: String?

        init?(_ native: OCValue, detail key: String) {
            guard let title = native["title"].string else { return nil }
            self.title = title
            detail = OCPlan.words(native[key])
        }
    }

    struct Ledger: Sendable, Equatable, Identifiable {
        let id: String
        let title: String
        let goal: String?
        let due: Date?
        let goals: [Int]
        let milestones: [Milestone]
        let decisions: [Decision]
        let risks: [Decision]

        init?(_ native: OCValue) {
            guard let id = native["id"].string, let title = native["title"].string else { return nil }
            self.id = id
            self.title = title
            goal = OCPlan.words(native["goal"])
            due = OCPlan.day(native["due"])
            goals = native["goals"].array.compactMap(\.int)
            milestones = native["milestones"].array.map(Milestone.init)
            decisions = native["decisions"].array.compactMap { Decision($0, detail: "why") }
            risks = native["risks"].array.compactMap { Decision($0, detail: "plan") }
        }

        /// The stops of its path. Steps without a milestone aren't one.
        var stops: [Milestone] { milestones.filter { $0.title != nil } }
        var loose: [Step] { milestones.filter { $0.title == nil }.flatMap(\.steps) }

        /// How far it is, with the milestone under way counted by its steps.
        var progress: Double {
            func share(_ steps: [Step]) -> Double {
                steps.isEmpty ? 0 : Double(steps.count { $0.state == .done }) / Double(steps.count)
            }
            guard !stops.isEmpty else { return share(loose) }
            return stops.reduce(0) { $0 + ($1.state == .done ? 1 : min(share($1.steps), 0.95)) } / Double(stops.count)
        }

        /// The one line under its path. What waits for the owner comes first.
        enum Next: Equatable { case owner(String), now(String), next(String), done }
        var next: Next {
            let steps = milestones.flatMap(\.steps)
            if let step = steps.first(where: { $0.state == .owner }) { return .owner(step.title) }
            if let stop = stops.first(where: { $0.state == .now }) { return .now(stop.title ?? "") }
            if let step = steps.first(where: { $0.state == .working }) { return .now(step.title) }
            if let stop = stops.first(where: { $0.state == .ahead }) { return .next(stop.title ?? "") }
            if let step = steps.first(where: { $0.state != .done }) { return .next(step.title) }
            return .done
        }
    }

    struct Ask: Sendable, Equatable, Identifiable {
        enum State: String, Sendable { case working, owner, open, parked }
        let id: String
        let title: String
        let state: State
        let reason: String?
        let sessionID: String?

        init?(_ native: OCValue) {
            guard let id = native["id"].string, let title = native["title"].string else { return nil }
            self.id = id
            self.title = title
            state = native["state"].string.flatMap(State.init) ?? .open
            reason = OCPlan.words(native["reason"])
            sessionID = native["sessionID"].string
        }

        var label: String {
            switch state {
            case .working: String(localized: "Working")
            case .owner: String(localized: "Waits for you")
            case .open: String(localized: "Not started")
            case .parked: String(localized: "Parked")
            }
        }
    }

    struct Finished: Sendable, Equatable, Identifiable {
        let id: String
        let title: String
        let dropped: Bool
        let outcome: String?
        let goals: [Int]

        init?(_ native: OCValue) {
            guard let id = native["id"].string, let title = native["title"].string else { return nil }
            self.id = id
            self.title = title
            dropped = native["state"].string == "dropped"
            outcome = OCPlan.words(native["outcome"])
            goals = native["goals"].array.compactMap(\.int)
        }
    }

    let goals: [Goal]
    let ledgers: [Ledger]
    let asks: [Ask]
    let archive: [Finished]
    let archived: Int
    let taskWaits: [String: OCTaskWait]

    init(_ native: OCValue) {
        goals = native["goals"].array.compactMap(Goal.init)
        ledgers = native["ledgers"].array.compactMap(Ledger.init)
        asks = native["requests"].array.compactMap(Ask.init)
        archive = native["archive"].array.compactMap(Finished.init)
        archived = max(native["archived"].int ?? 0, archive.count)
        var waits: [String: OCTaskWait] = [:]
        if case .array(let rows) = native["taskWaits"] {
            for row in rows {
                guard let task = row["sessionID"].string, waits[task] == nil else { continue }
                let reason = Self.words(row["reason"])
                let until = Self.day(row["until"])
                if reason != nil || until != nil { waits[task] = .ledger(reason: reason, until: until) }
            }
        } else {
            // Earlier Role Selector projections leave actual dependencies and
            // their two inferred writer states in the same field.
            let inferred = ["Its task stopped early.", "confirmation that the assigned task stopped"]
            for ledger in ledgers {
                for group in ledger.milestones where group.state != .done {
                    for step in group.steps where step.state == .waiting {
                        guard let task = step.sessionID, waits[task] == nil,
                              step.until != nil || step.reason.map({ !inferred.contains($0) }) == true else { continue }
                        waits[task] = .ledger(reason: step.reason, until: step.until)
                    }
                }
            }
        }
        taskWaits = waits
    }

    var isEmpty: Bool { goals.isEmpty && ledgers.isEmpty && asks.isEmpty && archive.isEmpty }

    /// Everything that leads to a goal, finished pieces included, so its ring never goes back when one ends.
    func progress(of goal: Goal) -> Double {
        if goal.reached { return 1 }
        let open = ledgers.filter { $0.goals.contains(goal.id) }.map(\.progress)
        let ended = archive.count { !$0.dropped && $0.goals.contains(goal.id) }
        guard !open.isEmpty || ended > 0 else { return 0 }
        return min((open.reduce(0, +) + Double(ended)) / Double(open.count + ended), 0.97)
    }

    private static let colors = ["orange", "teal", "purple", "blue", "yellow", "pink"]

    /// A color that stays with its piece of work, and isn't used twice while others are free.
    var tints: [String: String] {
        var result: [String: String] = [:]
        var used: Set<String> = []
        for ledger in ledgers.sorted(by: { $0.id < $1.id }) {
            if used.count == Self.colors.count { used = [] }
            let start = ledger.id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF } % Self.colors.count
            let order = Self.colors[start...] + Self.colors[..<start]
            let color = order.first { !used.contains($0) } ?? Self.colors[start]
            used.insert(color)
            result[ledger.id] = color
        }
        return result
    }

    /// The ring of each goal keeps its color, also once the goal is reached.
    static func goalTint(_ place: Int) -> String { colors[place % colors.count] }

    static func words(_ value: OCValue) -> String? {
        guard let text = value.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// A day written as text belongs to the calendar on the wall, whatever the time zone.
    static func day(_ value: OCValue, calendar: Calendar = .current) -> Date? {
        guard let text = value.string else { return nil }
        let parts = text.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar(identifier: .gregorian).date(from: DateComponents(
            timeZone: calendar.timeZone, year: parts[0], month: parts[1], day: parts[2], hour: 12
        ))
    }

    static func short(_ date: Date) -> String {
        let style = Date.FormatStyle.dateTime.month(.abbreviated).day()
        return Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
            || abs(date.timeIntervalSinceNow) < 180 * 86_400 ? date.formatted(style) : date.formatted(style.year())
    }

    /// Nil when the server doesn't keep ledgers.
    static func read(_ api: OCAPI, directory: String, waitForPlugin: Bool = true) async throws -> OCPlan? {
        let retries: [Duration?] = waitForPlugin ? [.milliseconds(700), .seconds(2), nil] : [nil]
        for wait in retries {
            do {
                return OCPlan(try await api.send("POST", "/api/rpc/\(pluginID)/getLedgers",
                                                 body: ["input": ["directory": .string(directory)]],
                                                 query: OCAPI.location(directory))["output"])
            } catch let error as OCError where error.rpcUnavailable {
                // A folder's first request can arrive before its plugins have started.
                guard let wait else { return nil }
                try await Task.sleep(for: wait)
            } catch let error as OCError where error.status.map({ 400..<500 ~= $0 }) == true {
                return nil
            }
        }
        return nil
    }
}
