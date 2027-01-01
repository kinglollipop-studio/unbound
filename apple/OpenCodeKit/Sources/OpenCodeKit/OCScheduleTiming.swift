import Foundation

/// The timings the editor offers. OpenCode stores a time, an interval or a cron line, and this reads them back.
enum OCScheduleTiming: Equatable {
    case days(Set<Int>, hour: Int, minute: Int)
    case every(Int, Unit)
    case cron(String)

    enum Unit: String, CaseIterable {
        case minute, hour, day, week

        func title(_ count: Int) -> String { count == 1 ? rawValue : rawValue + "s" }
    }

    static let everyDay = Set(0...6)
    static let weekdays = Set(1...5)

    init(cron: String) {
        let parts = cron.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count == 5, let minute = Int(parts[0]), (0..<60).contains(minute),
              let hour = Int(parts[1]), (0..<24).contains(hour), parts[2] == "*", parts[3] == "*",
              let days = Self.days(parts[4]) else {
            self = .cron(cron)
            return
        }
        self = .days(days, hour: hour, minute: minute)
    }

    init?(every: String) {
        let parts = every.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count == 2, let count = Int(parts[0]), count > 0,
              let unit = Unit.allCases.first(where: { $0.rawValue == parts[1] || $0.rawValue + "s" == parts[1] })
        else { return nil }
        self = .every(count, unit)
    }

    /// The value OpenCode stores for this timing.
    var stored: String {
        switch self {
        case .days(let days, let hour, let minute):
            let list = switch days {
            case Self.everyDay: "*"
            case Self.weekdays: "1-5"
            default: days.sorted().map(String.init).joined(separator: ",")
            }
            return "\(minute) \(hour) * * \(list)"
        case .every(let count, let unit): return "\(count) \(unit.title(count))"
        case .cron(let line): return line
        }
    }

    var summary: String {
        switch self {
        case .days(let days, let hour, let minute): Self.dayNames(days) + " at " + Self.clock(hour, minute)
        case .every(let count, let unit): count == 1 ? "Every \(unit.rawValue)" : "Every \(count) \(unit.title(count))"
        case .cron(let line): Self.words(for: line) ?? "Custom timing"
        }
    }

    /// Common cron lines that the editor has no controls for. The line itself is under Advanced.
    private static func words(for line: String) -> String? {
        let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count == 5 else { return nil }
        if parts.dropFirst().allSatisfy({ $0 == "*" }) {
            if parts[0] == "*" || parts[0] == "*/1" { return "Every minute" }
            if parts[0].hasPrefix("*/"), let count = Int(parts[0].dropFirst(2)), count > 1, 60 % count == 0 {
                return "Every \(count) minutes"
            }
            guard let minute = Int(parts[0]), (0..<60).contains(minute) else { return nil }
            return minute == 0 ? "Every hour" : "Every hour, \(minute) \(Unit.minute.title(minute)) past"
        }
        if parts[2...].allSatisfy({ $0 == "*" }), let minute = Int(parts[0]), (0..<60).contains(minute) {
            let hours = parts[1].split(separator: ",", omittingEmptySubsequences: false).map { Int($0) }
            guard hours.count > 1, hours.allSatisfy({ $0.map((0..<24).contains) == true }) else { return nil }
            return clocks(Set(hours.compactMap { $0 }).sorted().map { $0 * 60 + minute })
        }
        guard parts[3] == "*", parts[4] == "*", let day = Int(parts[2]), (1...31).contains(day),
              let minute = Int(parts[0]), (0..<60).contains(minute),
              let hour = Int(parts[1]), (0..<24).contains(hour) else { return nil }
        return "Monthly on day \(day) at " + clock(hour, minute)
    }

    static func clock(_ hour: Int, _ minute: Int) -> String {
        date(hour, minute).formatted(date: .omitted, time: .shortened)
    }

    /// Several times in one line. AM or PM shows once for neighbors that share it.
    static func clocks(_ times: [Int]) -> String {
        let shown = times.map { clock($0 / 60, $0 % 60) }
        let marks = [Calendar.current.amSymbol, Calendar.current.pmSymbol].filter { !$0.isEmpty }
        func mark(_ index: Int) -> String? { marks.first { shown[index].hasSuffix($0) } }
        return shown.indices.map { index in
            guard index + 1 < shown.count, let own = mark(index), own == mark(index + 1) else { return shown[index] }
            return shown[index].dropLast(own.count).trimmingCharacters(in: .whitespaces)
        }.formatted(.list(type: .and))
    }

    /// Any day will do. Only the hour and minute are shown or kept.
    static func date(_ hour: Int, _ minute: Int, calendar: Calendar = .current) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 1, day: 15, hour: hour, minute: minute)) ?? .now
    }

    static func minutes(from date: Date, calendar: Calendar) -> Int {
        calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
    }

    private static func dayNames(_ days: Set<Int>) -> String {
        if days == everyDay { return "Every day" }
        if days == weekdays { return "Weekdays" }
        if days == [0, 6] { return "Weekends" }
        let names = Calendar.current.weekdaySymbols
        let chosen = days.sorted().compactMap { names.indices.contains($0) ? names[$0] : nil }
        if let only = chosen.first, chosen.count == 1 { return only + "s" }
        return chosen.formatted(.list(type: .and))
    }

    private static func days(_ field: String) -> Set<Int>? {
        if field == "*" { return everyDay }
        var found = Set<Int>()
        for part in field.split(separator: ",", omittingEmptySubsequences: false) {
            let ends = part.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
            // Cron counts Sunday as both 0 and 7.
            guard (1...2).contains(ends.count), let first = ends[0], let last = ends[ends.count - 1],
                  (0...7).contains(first), (first...7).contains(last) else { return nil }
            for day in first...last { found.insert(day % 7) }
        }
        return found.isEmpty ? nil : found
    }
}
