import Foundation

enum OCTaskGrouping: String, CaseIterable {
    case priority = "Priority"
    case status = "Status"
    case date = "Date"
}

struct OCTaskSection: Identifiable, Equatable {
    let id: String
    let title: String
    let rows: [OCTaskRecord]
    var channel: OCSession?
    var showStatus = true

    // Progress navigation needs the section as well as the session. The
    // board's visible row keeps just the session identity across groups.
    struct Entry: Identifiable {
        struct ID: Hashable {
            let section: String
            let session: String
        }
        let id: ID
        let task: OCTaskRecord
    }

    var entries: [Entry] {
        rows.map { Entry(id: .init(section: id, session: $0.id), task: $0) }
    }

    private enum Bucket: String, CaseIterable {
        case input, review, working, waiting, failed, stopped, idle, resolved

        var title: String {
            switch self {
            case .input: "Needs input"
            case .review: "Ready for review"
            case .working: "Working"
            case .waiting: "Waiting"
            case .failed: "Needs follow-up"
            case .stopped: "Stopped early"
            case .idle: "Not running"
            case .resolved: "Done"
            }
        }

        init(_ row: OCTaskRecord) {
            self = switch row.status {
            case .needsYou: .input
            case .working: .working
            case .waiting: .waiting
            case .failed: .failed
            case .idle: .idle
            case .stopped: row.isOpen ? .stopped : .resolved
            case .done: row.session.needsReview ? .review : .resolved
            }
        }
    }

    private enum Period: String, CaseIterable {
        case today = "Today"
        case yesterday = "Yesterday"
        case thisWeek = "This week"
        case lastWeek = "Last week"
        case earlier = "Earlier"

        init(date: Date?, now: Date, calendar: Calendar) {
            guard let date else { self = .earlier; return }
            if calendar.isDate(date, inSameDayAs: now) { self = .today }
            else if let previousDay = calendar.date(byAdding: .day, value: -1, to: now),
                    calendar.isDate(date, inSameDayAs: previousDay) { self = .yesterday }
            else if calendar.isDate(date, equalTo: now, toGranularity: .weekOfYear) { self = .thisWeek }
            else if let previousWeek = calendar.date(byAdding: .weekOfYear, value: -1, to: now),
                    calendar.isDate(date, equalTo: previousWeek, toGranularity: .weekOfYear) { self = .lastWeek }
            else { self = .earlier }
        }
    }

    private static func time(_ record: OCTaskRecord) -> Date {
        record.changedAt ?? record.session.createdAt ?? .distantPast
    }

    static func groupsByChannel(channelID: String?, all: Bool, search: String) -> Bool {
        channelID == nil && !all && search.isEmpty
    }

    static func groups(_ rows: OCTaskRows, mode: OCTaskGrouping, byChannel: Bool, now: Date, calendar: Calendar) -> [Self] {
        // Finished tasks share one group at the end in every grouping, so the list can keep it folded.
        let finished = [Self(id: "resolved", title: "Done", rows: rows.resolved)].filter { !$0.rows.isEmpty }
        if byChannel {
            return Dictionary(grouping: rows.open, by: { $0.channel.id }).compactMap { _, list -> Self? in
                guard let first = list.first else { return nil }
                return Self(id: "channel." + first.channel.id, title: first.channel.sidebarTitle,
                            rows: list, channel: first.channel)
            }.sorted { left, right in
                let a = left.rows.contains { $0.status == .needsYou }
                let b = right.rows.contains { $0.status == .needsYou }
                if a != b { return a }
                let x = left.rows.map(time).max() ?? .distantPast
                let y = right.rows.map(time).max() ?? .distantPast
                return x == y ? left.id < right.id : x > y
            } + finished
        }
        switch mode {
        case .status:
            let sections = Dictionary(grouping: rows.open + rows.resolved, by: Bucket.init)
            return Bucket.allCases.compactMap { bucket in
                guard let entries = sections[bucket] else { return nil }
                return Self(id: bucket.rawValue, title: bucket.title, rows: entries, showStatus: false)
            }
        case .priority:
            return [Self(id: "important", title: "Important", rows: rows.important),
                    Self(id: "canWait", title: "Can wait", rows: rows.canWait)].filter { !$0.rows.isEmpty } + finished
        case .date:
            let sorted = rows.open.sorted { time($0) == time($1) ? $0.id < $1.id : time($0) > time($1) }
            let sections = Dictionary(grouping: sorted) { Period(date: time($0), now: now, calendar: calendar) }
            return Period.allCases.compactMap { period in
                guard let list = sections[period] else { return nil }
                return Self(id: "date." + period.rawValue, title: period.rawValue, rows: list)
            } + finished
        }
    }
}
