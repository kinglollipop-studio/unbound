import Foundation
import Testing
@testable import OpenCodeKit

struct OCSnoozeTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    @Test func offersLaterTodayTomorrowAndNextMonday() {
        // 23 December 2026 is a Wednesday.
        let now = date(23, 10, 30)
        #expect(OCSnooze.available(after: now, calendar: calendar) == [.laterToday, .tomorrow, .nextWeek])
        #expect(OCSnooze.laterToday.end(after: now, calendar: calendar) == date(23, 13, 30))
        #expect(OCSnooze.tomorrow.end(after: now, calendar: calendar) == date(24, 9))
        #expect(OCSnooze.nextWeek.end(after: now, calendar: calendar) == date(28, 9))
        #expect(OCSnooze.laterToday.action(at: now, calendar: calendar).snoozeMilliseconds(after: now) == 3 * 60 * 60 * 1_000)
    }

    @Test func leavesOutLaterTodayNearMidnight() {
        let now = date(23, 22)
        #expect(OCSnooze.available(after: now, calendar: calendar) == [.tomorrow, .nextWeek])
        #expect(OCSnooze.tomorrow.action(at: now, calendar: calendar).snoozeMilliseconds(after: now) == 11 * 60 * 60 * 1_000)
    }

    @Test func tomorrowUsesTheDayOfTheTapWhenTheReadCrossesMidnight() {
        let action = OCSnooze.tomorrow.action(at: date(23, 23, 59), calendar: calendar)
        #expect(action.snoozeMilliseconds(after: date(24, 0, 1)) == (8 * 60 + 59) * 60 * 1_000)
        #expect(action.snoozeMilliseconds(after: date(24, 9, 1)) == 1)
    }

    @Test func nextWeekOnAMondayIsAWeekAway() {
        #expect(OCSnooze.nextWeek.end(after: date(21, 12), calendar: calendar) == date(28, 9))
        #expect(OCSnooze.nextWeek.end(after: date(21, 8), calendar: calendar) == date(28, 9))
    }
}
