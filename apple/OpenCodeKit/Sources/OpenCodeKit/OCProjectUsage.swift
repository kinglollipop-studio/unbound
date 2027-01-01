import Foundation

/// A calendar date in the time zone requested from the usage plugin (`YYYY-MM-DD`).
struct OCUsageDay: Hashable, Comparable, Sendable, CustomStringConvertible {
    let year: Int, month: Int, day: Int

    init?(year: Int, month: Int, day: Int) {
        let calendar = Self.calendar(in: .gmt)
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        guard check.year == year, check.month == month, check.day == day else { return nil }
        (self.year, self.month, self.day) = (year, month, day)
    }

    init?(iso: String) {
        let p = iso.split(separator: "-", omittingEmptySubsequences: false)
        guard p.count == 3, p[0].count == 4, p[1].count == 2, p[2].count == 2,
              let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]) else { return nil }
        self.init(year: y, month: m, day: d)
    }

    init(_ date: Date, in calendar: Calendar) {
        let p = calendar.dateComponents([.year, .month, .day], from: date)
        (year, month, day) = (p.year ?? 1970, p.month ?? 1, p.day ?? 1)
    }

    var iso: String {
        func pad(_ n: Int, _ w: Int) -> String { let s = String(n); return String(repeating: "0", count: max(0, w - s.count)) + s }
        return "\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))"
    }
    var description: String { iso }
    static func < (lhs: Self, rhs: Self) -> Bool { (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day) }

    static func calendar(in timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    func date(in calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day)) ?? Date(timeIntervalSince1970: 0)
    }

    /// Noon avoids midnight clock transitions while keeping the exact calendar date.
    private func noon(in calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12)) ?? date(in: calendar)
    }

    func adding(days: Int, in calendar: Calendar) -> Self {
        Self(calendar.date(byAdding: .day, value: days, to: noon(in: calendar)) ?? date(in: calendar), in: calendar)
    }

    func days(until other: Self, in calendar: Calendar) -> Int {
        calendar.dateComponents([.day], from: noon(in: calendar), to: other.noon(in: calendar)).day ?? 0
    }
}

/// Token and API-cost history returned by `@unbound/opencode-usage`.
struct OCProjectUsage: Equatable, Sendable {
    struct Model: Equatable, Sendable {
        let providerID: String, modelID: String, provider: String?, name: String, priced: Bool
        var providerTitle: String { OCProviderName.title(providerID, reported: provider) }
    }

    struct TokenCounts: Equatable, Sendable {
        var input = 0, output = 0, cacheRead = 0, cacheWrite = 0
        var total: Int { [input, output, cacheRead, cacheWrite].reduce(0, Self.sum) }
        mutating func add(_ other: Self) {
            input = Self.sum(input, other.input)
            output = Self.sum(output, other.output)
            cacheRead = Self.sum(cacheRead, other.cacheRead)
            cacheWrite = Self.sum(cacheWrite, other.cacheWrite)
        }
        static func sum(_ a: Int, _ b: Int) -> Int {
            let (value, overflow) = a.addingReportingOverflow(b)
            return overflow ? .max : value
        }
    }

    struct CostAmounts: Equatable, Sendable {
        var input = 0.0, output = 0.0, cacheRead = 0.0, cacheWrite = 0.0
        var total: Double { input + output + cacheRead + cacheWrite }
        mutating func add(_ other: Self) {
            input += other.input
            output += other.output
            cacheRead += other.cacheRead
            cacheWrite += other.cacheWrite
        }
    }

    struct Entry: Equatable, Sendable {
        let model: Int, steps: Int, tokens: TokenCounts, cost: CostAmounts?, openRouterEstimate: Double?

        init(model: Int, steps: Int, tokens: TokenCounts, cost: CostAmounts?, openRouterEstimate: Double? = nil) {
            (self.model, self.steps, self.tokens, self.cost) = (model, steps, tokens, cost)
            self.openRouterEstimate = cost == nil ? openRouterEstimate : nil
        }
    }
    struct Day: Equatable, Sendable { let date: OCUsageDay, used: [Entry] }
    struct TaskAmount: Equatable, Sendable { let tokens: Int, cost: Double }
    struct TaskRow: Identifiable, Equatable, Sendable { let id: String, title: String, days: [OCUsageDay: TaskAmount] }

    let since: Date?, pricesAt: Date?, models: [Model], days: [Day], tasks: [TaskRow]

    init(since: Date? = nil, pricesAt: Date? = nil, models: [Model] = [], days: [Day] = [], tasks: [TaskRow] = []) {
        (self.since, self.pricesAt, self.models, self.days, self.tasks) = (since, pricesAt, models, days, tasks)
    }
}

extension OCProjectUsage {
    init?(_ native: OCValue) {
        guard case .array(let modelRows) = native["models"],
              case .array(let dayRows) = native["days"],
              case .array(let taskRows) = native["tasks"] else { return nil }
        let models = modelRows.compactMap(Self.parseModel)
        // `days` refers to models by index, so any malformed model would shift them.
        guard models.count == modelRows.count else { return nil }
        self.init(
            since: Self.date(native["since"]),
            pricesAt: Self.date(native["pricesAt"]),
            models: models,
            days: dayRows.compactMap { Self.parseDay($0, modelCount: models.count) },
            tasks: taskRows.compactMap(Self.parseTask)
        )
    }

    private static func parseModel(_ raw: OCValue) -> Model? {
        guard let providerID = raw["providerID"].string, !providerID.isEmpty,
              let modelID = raw["modelID"].string, !modelID.isEmpty else { return nil }
        let name = raw["name"].string ?? ""
        return Model(providerID: providerID, modelID: modelID, provider: raw["provider"].string,
                     name: name.isEmpty ? modelID : name, priced: raw["priced"].bool ?? false)
    }

    private static func parseDay(_ raw: OCValue, modelCount: Int) -> Day? {
        guard let rawDate = raw["date"].string, let date = OCUsageDay(iso: rawDate),
              case .array(let rows) = raw["used"] else { return nil }
        let used = rows.compactMap { entry -> Entry? in
            let t = entry["tokens"].array
            guard let model = entry["model"].int, (0..<modelCount).contains(model), t.count == 4,
                  let ti = t[0].int, let to = t[1].int, let tr = t[2].int, let tw = t[3].int else { return nil }
            let cost: CostAmounts?
            if entry["cost"] == .null {
                cost = nil
            } else if case .array(let c) = entry["cost"], c.count == 4,
                      let ci = number(c[0]), let co = number(c[1]), let cr = number(c[2]), let cw = number(c[3]) {
                cost = CostAmounts(input: max(ci, 0), output: max(co, 0), cacheRead: max(cr, 0), cacheWrite: max(cw, 0))
            } else { return nil }
            let estimate = number(entry["openRouterEstimate"]).flatMap { $0 >= 0 ? $0 : nil }
            return Entry(model: model, steps: max(entry["steps"].int ?? 0, 0),
                         tokens: TokenCounts(input: max(ti, 0), output: max(to, 0), cacheRead: max(tr, 0), cacheWrite: max(tw, 0)),
                         cost: cost, openRouterEstimate: estimate)
        }
        return Day(date: date, used: used)
    }

    private static func parseTask(_ raw: OCValue) -> TaskRow? {
        guard let id = raw["id"].string, !id.isEmpty, case .object(let rawDays) = raw["days"] else { return nil }
        var days: [OCUsageDay: TaskAmount] = [:]
        for (key, value) in rawDays {
            let items = value.array
            guard let day = OCUsageDay(iso: key), items.count == 2, let tokens = items[0].int,
                  let cost = items[1] == .null ? 0.0 : number(items[1]) else { continue }
            days[day] = TaskAmount(tokens: max(tokens, 0), cost: max(cost, 0))
        }
        return TaskRow(id: id, title: raw["title"].string ?? "", days: days)
    }

    private static func number(_ native: OCValue) -> Double? {
        native.decimal.map { Double(truncating: $0 as NSDecimalNumber) }.flatMap { $0.isFinite ? $0 : nil }
    }

    private static func date(_ native: OCValue) -> Date? {
        number(native).map { Date(timeIntervalSince1970: $0 / 1000) }
    }
}

struct OCProjectUsageClient: Sendable {
    static let pluginID = "unbound.usage"
    let api: OCAPI

    /// Nil when the server doesn't have the plugin.
    func usage(sessionID: String? = nil, directory: String, timeZone: TimeZone = .current) async throws -> OCProjectUsage? {
        do {
            return try await read(sessionID: sessionID, directory: directory, timeZone: timeZone)
        } catch let error as OCError where error.rpcUnavailable {
            // A folder's first request can arrive before its plugins have started.
            let inventory = try await api.get("/api/plugin", query: Self.query(directory))
            guard inventory["data"].array.contains(where: { $0["id"].string == Self.pluginID }) else { return nil }
            return try await read(sessionID: sessionID, directory: directory, timeZone: timeZone)
        }
    }

    private func read(sessionID: String?, directory: String, timeZone: TimeZone) async throws -> OCProjectUsage {
        var input: [String: OCValue] = ["timeZone": .string(timeZone.identifier)]
        if let sessionID { input["sessionID"] = .string(sessionID) }
        guard let usage = OCProjectUsage(try await call("getUsage", .object(input), directory)) else {
            throw OCError(String(localized: "Your usage couldn’t be read."))
        }
        return usage
    }

    private func call(_ method: String, _ input: OCValue, _ directory: String) async throws -> OCValue {
        try await api.send("POST", "/api/rpc/\(Self.pluginID)/\(method)", body: ["input": input],
                           query: Self.query(directory))["output"]
    }

    private static func query(_ directory: String) -> [String: String] {
        directory.isEmpty ? [:] : OCAPI.location(directory)
    }
}
