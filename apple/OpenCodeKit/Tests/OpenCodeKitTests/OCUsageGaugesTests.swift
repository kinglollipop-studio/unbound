import Foundation
import Testing
@testable import OpenCodeKit

private let now = Date(timeIntervalSince1970: 1_798_054_190)
private let checkedAt: OCValue = 1_798_054_190_000

private func window(_ id: String, _ percent: Double?, reached: Bool = false, after seconds: Int? = 86_400) -> OCValue {
    ["id": .string(id), "percent": percent.map { .number(Decimal($0)) } ?? .null, "reached": .bool(reached),
     "resetAt": seconds.map { .number(Decimal((1_798_054_190 + $0) * 1000)) } ?? .null]
}

private func gauges(_ providers: [OCValue], names: OCClaudeAccountNames? = nil) throws -> [OCUsageGauge] {
    try #require(OCUsageLimits(["providers": .array(providers)])).gauges(accountNames: names, now: now)
}

private func plan(_ name: String, _ windows: [OCValue]) -> OCValue {
    ["provider": .string(name.lowercased()), "name": .string(name), "windows": .array(windows)]
}

private func plain(_ text: String) -> String { text.replacingOccurrences(of: "\u{202F}", with: " ") }

@Test func eachClaudeAccountHasItsOwnRingUnderItsOwnName() throws {
    let claude: OCValue = ["provider": "claude-agent", "name": "Claude", "accounts": [
        ["id": "claude-2", "ordinal": 2, "checkedAt": checkedAt, "windows": [window("week", 3)]],
        ["id": "claude-1", "ordinal": 1, "checkedAt": checkedAt, "windows": [window("5h", 90), window("week", 32)]],
    ], "windows": [window("week", 100, reached: true)]]
    let providers = [claude, plan("ChatGPT", [window("week", 61)]), plan("Grok", [window("week", 100, reached: true)])]
    let four = try gauges(providers)
    #expect(four.map(\.name) == ["Claude 1", "Claude 2", "ChatGPT", "Grok"])
    #expect(four.map(\.left) == [68, 97, 39, 0])
    #expect(four.map { $0.stop != nil } == [false, false, false, true])
    #expect(OCUsageGauge.heading(four) == "Left this week")
    #expect(four.map { $0.caption(under: .week, now: now) }.prefix(3).allSatisfy { $0 == nil })

    let names = OCClaudeAccountNames(["providers": ["claude-agent": ["settings": ["unboundAccountNames": [
        "claude-2": "Studio",
    ]]]]])
    #expect(try gauges(providers, names: names).map(\.name) == ["Claude 1", "Studio", "ChatGPT", "Grok"])
}

@Test func theRingShowsTheGeneralWeeklyLimitAndNeverRoundsRoomAway() throws {
    let rows = try gauges([
        plan("A", [window("5h", 99), window("week", 99.6), window("week:opus", 100, reached: true)]),
        plan("B", [window("month", 10), window("week", 0)]),
    ])
    #expect(rows.map(\.left) == [1, 100])
    #expect(rows.map(\.period) == [.week, .week])
    // A limit for one model doesn't stop the account.
    #expect(rows.allSatisfy { $0.stop == nil })
}

@Test func aPlanWithoutAWeeklyLimitSaysWhichLimitItShows() throws {
    let mixed = try gauges([
        plan("Week", [window("week", 20)]),
        plan("Month", [window("month", 25), window("5h", 10)]),
        plan("Short", [window("5h", 40), window("day", 12)]),
    ])
    #expect(mixed.map(\.period) == [.week, .month, .fiveHours])
    #expect(mixed.map(\.left) == [80, 75, 60])
    #expect(mixed.map { $0.caption(under: OCUsageGauge.headline(mixed), now: now) } == [nil, "Monthly", "5 hours"])

    let monthly = try gauges([plan("Month", [window("month", 25)]), plan("Other", [window("month", 1)])])
    #expect(OCUsageGauge.heading(monthly) == "Left this month")
    #expect(monthly.allSatisfy { $0.caption(under: OCUsageGauge.headline(monthly), now: now) == nil })

    let neither = try gauges([plan("Month", [window("month", 25)]), plan("Short", [window("5h", 40)])])
    #expect(OCUsageGauge.heading(neither) == "Left")
    #expect(neither.map { $0.caption(under: nil, now: now) } == ["Monthly", "5 hours"])
}

@Test func aShorterLimitStopsAnAccountThatStillHasItsWeek() throws {
    let row = try #require(try gauges([plan("A", [window("5h", 100, reached: true, after: 3_600),
                                                  window("week", 40, after: 3 * 86_400)])]).first)
    #expect(row.left == 60 && row.stop?.id == "5h" && row.period == .week)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
    #expect(row.back(now: now, calendar: calendar, locale: Locale(identifier: "en_US")).map(plain) == "3:29 PM")
    // Both times are read: the week's, then the limit that stops it.
    let week = try #require(row.shown?.reset(now: now)), hours = try #require(row.stop?.reset(now: now))
    #expect(row.spoken(now: now) == "A, 60% left this week, \(week), At its 5-hour limit, \(hours)")

    // With both reached, the account is back only when the later one resets.
    let both = try #require(try gauges([plan("A", [window("5h", 100, reached: true, after: 3_600),
                                                   window("week", 100, reached: true, after: 3 * 86_400)])]).first)
    #expect(both.left == 0 && both.stop?.id == "week")

    // A reached limit with no reset time means nobody knows when the account is back.
    let untimed = try #require(try gauges([plan("A", [window("5h", 100, reached: true, after: 3_600),
                                                      window("week", 100, reached: true, after: nil)])]).first)
    #expect(untimed.stop?.id == "week" && untimed.back(now: now) == nil)
}

@Test func anEmptyAccountSaysWhenItIsBack() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
    let english = Locale(identifier: "en_US")
    func back(_ seconds: Int?) throws -> String? {
        try #require(try gauges([plan("A", [window("week", 100, reached: true, after: seconds)])]).first)
            .back(now: now, calendar: calendar, locale: english).map(plain)
    }
    #expect(try back(3_600) == "3:29 PM")
    #expect(try back(3 * 86_400) == "Sat")
    #expect(try back(9 * 86_400) == "Jan 1")
    #expect(try back(nil) == nil)
    let unknownTime = try #require(try gauges([plan("A", [window("week", 100, reached: true, after: nil)])]).first)
    #expect(unknownTime.caption(under: .week, now: now) == "At limit")

    // A refusal gives no number and names no period, and still empties the ring.
    let refused = try #require(try gauges([plan("Google", [window("refused", nil, reached: true)])]).first)
    #expect(refused.left == 0 && refused.period == nil && refused.stop != nil)
    #expect(refused.spoken(now: now).hasPrefix("Google, 0% left, Used up, Resets "))
}

@Test func anAccountWithoutACurrentReadingGetsNoNumber() throws {
    let claude: OCValue = ["provider": "claude-agent", "name": "Claude", "accounts": [
        ["id": "claude-1", "ordinal": 1, "state": "stale", "checkedAt": checkedAt, "windows": [window("week", 10)]],
        ["id": "claude-2", "ordinal": 2, "checkedAt": .null, "windows": [window("week", 10)]],
    ]]
    let rows = try gauges([claude, plan("Meta", []), plan("Old", [window("week", 100, reached: true, after: 0)]),
                           plan("Model", [window("week:opus", 30)])])
    #expect(rows.map(\.name) == ["Claude 1", "Claude 2", "Meta", "Old", "Model"])
    #expect(rows.allSatisfy { $0.left == nil && $0.stop == nil && $0.caption(under: .week, now: now) == nil })
    #expect(rows.first?.spoken(now: now) == "Claude 1, Usage reading is out of date")
    #expect(rows.last?.spoken(now: now) == "Model, Usage unknown")
    #expect(OCUsageGauge.heading(rows) == "Left this week")
}

@Test func anOldReadingGetsNoNumberUnlessItsLimitWasReached() throws {
    func old(_ windows: [OCValue]) -> OCValue {
        var row = plan("ChatGPT", windows).object
        row["checkedAt"] = 1_798_046_000_000
        return .object(row)
    }
    let left = try #require(try gauges([old([window("week", 30)])]).first)
    #expect(left.left == nil && left.spoken(now: now) == "ChatGPT, Usage reading is out of date")
    let reached = try #require(try gauges([old([window("week", 100, reached: true), window("5h", 10)])]).first)
    #expect(reached.left == 0 && reached.stop?.id == "week")
}

@Test func anEmptyAccountOnAnotherPeriodSaysWhichAndWhen() throws {
    let rows = try gauges([plan("Week", [window("week", 20)]),
                           plan("Month", [window("month", 100, reached: true, after: 20 * 86_400)])])
    let caption = try #require(rows.last?.caption(under: OCUsageGauge.headline(rows), now: now))
    let back = try #require(rows.last?.back(now: now))
    #expect(caption == "Monthly\n\(back)")
}

@Test func theCombinedClaudeReadingExpiresHereToo() throws {
    let old: OCValue = ["provider": "claude-agent", "name": "Claude", "checkedAt": 1_798_046_000_000,
                        "windows": [window("week", 30)]]
    var current = old.object
    current["checkedAt"] = checkedAt
    #expect(try gauges([old]).map(\.left) == [nil])
    #expect(try gauges([.object(current)]).map(\.left) == [70])
}

@Test func theRowKeepsRoomForAsManyRingsAsItHadLastTime() throws {
    let suite = "org.unbound.tests.rings." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    #expect(OCUsageRings.expected(in: defaults) == .waiting(4))
    let two = try #require(OCUsageLimits(["providers": [plan("A", []), plan("B", [])]]))
    OCUsageRings.remember(two, in: defaults)
    #expect(OCUsageRings.expected(in: defaults) == .waiting(2))
    // An account with two lines under its name keeps that room too.
    let tall = try #require(OCUsageLimits(["providers": [
        ["provider": "a", "name": "A", "windows": [["id": "week", "percent": 1]]],
        ["provider": "b", "name": "B", "windows": [["id": "month", "percent": 100, "reached": true]]],
    ]]))
    OCUsageRings.remember(tall, in: defaults)
    #expect(OCUsageRings.expected(in: defaults) == .waiting(2, lines: 2))
    // A server without the plugin has nothing to draw, so nothing is held open for it.
    OCUsageRings.remember(nil, in: defaults)
    #expect(OCUsageRings.expected(in: defaults) == nil)
}

@Test func voiceOverReadsEveryAccount() throws {
    let rows = try gauges([plan("ChatGPT", [window("week", 61)]), plan("Kimi", [window("month", 10)])])
    let spoken = OCUsageRings.accounts(rows).spoken(now: now)
    #expect(spoken.contains("ChatGPT, 39% left this week, Resets "))
    #expect(spoken.contains(". Kimi, 90% left this month, Resets "))
}