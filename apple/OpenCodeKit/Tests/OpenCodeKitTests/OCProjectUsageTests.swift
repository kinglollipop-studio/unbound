import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

struct OCProjectUsageTests {
    private static let us = Locale(identifier: "en_US")
    private static let newYork = TimeZone(identifier: "America/New_York")!
    private static let utc = TimeZone(identifier: "UTC")!

    private func day(_ iso: String) throws -> OCUsageDay { try #require(OCUsageDay(iso: iso)) }

    private func date(_ iso: String, in timeZone: TimeZone = utc) throws -> Date {
        let cal = OCUsageDay.calendar(in: timeZone)
        let parsed = try day(iso)
        return try #require(cal.date(from: DateComponents(year: parsed.year, month: parsed.month, day: parsed.day, hour: 12)))
    }

    // MARK: Decoding

    @Test func decodesReadmeExample() throws {
        let raw: OCValue = [
            "since": 1_794_268_800_000,
            "pricesAt": 1_798_070_400_000,
            "models": [
                ["providerID": "openai", "modelID": "gpt-5", "provider": "OpenAI", "name": "GPT-5", "priced": true],
                ["providerID": "omlx", "modelID": "muse", "provider": "omlx", "name": "Muse", "priced": false],
            ],
            "days": [
                [
                    "date": "2026-12-24",
                    "used": [
                        ["model": 0, "steps": 12, "tokens": [100, 50, 2000, 300], "cost": [.number(0.1), .number(0.25), .number(0.05), .number(0.15)]],
                        ["model": 1, "steps": 3, "tokens": [400, 200, 1000, 100], "cost": .null],
                        // An out-of-range model index is ignored rather than crashing.
                        ["model": 99, "steps": 1, "tokens": [1, 1, 1, 1], "cost": .null],
                    ],
                ],
            ],
            "tasks": [
                ["id": "ses_main", "title": "Unbound", "days": ["2026-12-24": [2450, .number(0.55)]]],
                ["id": "ses_task", "title": "Check the backup", "days": ["2026-12-24": [1700, 0]]],
            ],
        ]
        let usage = try #require(OCProjectUsage(raw))
        #expect(usage.since == Date(timeIntervalSince1970: 1_794_268_800))
        #expect(usage.pricesAt == Date(timeIntervalSince1970: 1_798_070_400))
        #expect(usage.models.count == 2)
        #expect(usage.models[0].providerTitle == "OpenAI" && usage.models[0].name == "GPT-5" && usage.models[0].priced)
        #expect(usage.models[1].providerTitle == "oMLX" && !usage.models[1].priced)
        let firstDay = try #require(usage.days.first)
        #expect(firstDay.date == (try day("2026-12-24")))
        #expect(firstDay.used.count == 2)
        #expect(firstDay.used[0].steps == 12)
        #expect(firstDay.used[0].tokens == .init(input: 100, output: 50, cacheRead: 2000, cacheWrite: 300))
        #expect(firstDay.used[0].cost == .init(input: 0.1, output: 0.25, cacheRead: 0.05, cacheWrite: 0.15))
        #expect(firstDay.used[1].cost == nil)
        #expect(usage.tasks.count == 2)
        #expect(usage.tasks[0].days[try day("2026-12-24")] == .init(tokens: 2450, cost: 0.55))
        #expect(usage.tasks[1].days[try day("2026-12-24")] == .init(tokens: 1700, cost: 0))

        #expect(OCProjectUsage(["error": "bad"]) == nil)
        // A malformed model entry rejects the payload rather than shifting indices.
        #expect(OCProjectUsage(["models": [["providerID": ""]], "days": [], "tasks": []]) == nil)
    }

    // MARK: Period edges, arrows and weekly buckets

    @Test func openRouterEstimateNeverEntersMakerTotalsAndFollowsTheSelectedDays() throws {
        let raw: OCValue = [
            "models": [
                ["providerID": "openai", "modelID": "cloud", "priced": true],
                ["providerID": "local", "modelID": "matched", "priced": false],
                ["providerID": "local", "modelID": "unmatched", "priced": false],
            ],
            "days": [
                ["date": "2026-12-23", "used": [
                    ["model": 0, "tokens": [1, 1, 0, 0], "cost": [2, 1, 0, 0], "openRouterEstimate": 97],
                    ["model": 1, "tokens": [2, 2, 2, 0], "cost": .null, "openRouterEstimate": 4],
                    ["model": 2, "tokens": [3, 3, 3, 0], "cost": .null, "openRouterEstimate": "invalid"],
                ]],
                ["date": "2026-12-24", "used": [
                    ["model": 1, "tokens": [1, 1, 0, 0], "cost": .null, "openRouterEstimate": 5],
                    ["model": 2, "tokens": [1, 1, 0, 0], "cost": .null],
                ]],
            ],
            "tasks": [["id": "s", "days": ["2026-12-23": [17, 3], "2026-12-24": [4, 0]]]],
        ]
        let usage = try #require(OCProjectUsage(raw))
        let now = try date("2026-12-24")
        let all = OCUsageSnapshot(usage: usage, sessionID: "s", period: .week, unit: .cost, now: now, timeZone: Self.utc)
        #expect(all.totalTokens == 21)
        #expect(all.totalCost == 3 && all.breakdown.total == 3 && all.tasks.map(\.cost) == [3])
        #expect(all.buckets.map(\.total).reduce(0, +) == 3)
        #expect(all.openRouterEstimate == 9)
        let models = all.providers.flatMap(\.models)
        #expect(models.first { $0.name == "matched" }?.openRouterEstimate == 9)
        #expect(models.first { $0.name == "unmatched" }?.openRouterEstimate == nil)
        #expect(models.first { $0.name == "cloud" }?.openRouterEstimate == nil)
        let selected = OCUsageSnapshot(usage: usage, sessionID: "s", period: .week, selectedDays: [try day("2026-12-24")],
                                       unit: .tokens, now: now, timeZone: Self.utc)
        #expect(selected.totalTokens == 4 && selected.totalCost == 0 && selected.openRouterEstimate == 5)
    }

    @Test func periodEdgesAndArrows() throws {
        let now = try date("2026-12-24")
        let since = try date("2026-11-10")
        let usage = OCProjectUsage(
            since: since, pricesAt: nil,
            models: [.init(providerID: "openai", modelID: "m", provider: nil, name: "M", priced: true)],
            days: [
                .init(date: try day("2026-11-10"), used: [.init(model: 0, steps: 1, tokens: .init(input: 10), cost: .init(input: 1))]),
                .init(date: try day("2026-12-24"), used: [.init(model: 0, steps: 1, tokens: .init(input: 20), cost: .init(input: 2))]),
            ],
            tasks: []
        )

        let week0 = OCUsageSnapshot(usage: usage, sessionID: "s", period: .week, offset: 0, now: now, timeZone: Self.utc)
        #expect(try week0.buckets.count == 7 && week0.activeDays.first == day("2026-12-18") && week0.activeDays.last == day("2026-12-24"))
        #expect(week0.canGoEarlier && !week0.canGoLater)

        let week5 = OCUsageSnapshot(usage: usage, sessionID: "s", period: .week, offset: 5, now: now, timeZone: Self.utc)
        #expect(try week5.activeDays.first == day("2026-11-13") && week5.activeDays.last == day("2026-11-19"))
        #expect(week5.canGoEarlier && week5.canGoLater)

        let week6 = OCUsageSnapshot(usage: usage, sessionID: "s", period: .week, offset: 6, now: now, timeZone: Self.utc)
        #expect(try week6.buckets.count == 3 && week6.activeDays.first == day("2026-11-10") && week6.activeDays.last == day("2026-11-12"))
        #expect(!week6.canGoEarlier && week6.canGoLater && week6.offset == 6)

        // Stepping past the start clamps cleanly to the earliest window.
        let clamped = OCUsageSnapshot(usage: usage, sessionID: "s", period: .week, offset: 20, now: now, timeZone: Self.utc)
        #expect(clamped.offset == 6 && !clamped.canGoEarlier && clamped.canGoLater)

        let month0 = OCUsageSnapshot(usage: usage, sessionID: "s", period: .month, offset: 0, now: now, timeZone: Self.utc)
        #expect(try month0.buckets.count == 30 && month0.activeDays.first == day("2026-11-25") && month0.canGoEarlier && !month0.canGoLater)
        let month1 = OCUsageSnapshot(usage: usage, sessionID: "s", period: .month, offset: 1, now: now, timeZone: Self.utc)
        #expect(try month1.buckets.count == 15 && month1.activeDays.first == day("2026-11-10") && !month1.canGoEarlier && month1.canGoLater)

        let all = OCUsageSnapshot(usage: usage, sessionID: "s", period: .all, now: now, timeZone: Self.utc)
        #expect(all.buckets.count == 45 && !OCUsagePeriod.all.hasArrows && !all.canGoEarlier && !all.canGoLater)
        #expect(all.sinceLabel(now: now, locale: Self.us) == "November 10")

        let custom = OCUsageSnapshot(
            usage: usage, sessionID: "s", period: .dates,
            customRange: (try day("2026-11-15"), try day("2026-11-20")), now: now, timeZone: Self.utc
        )
        #expect(custom.buckets.count == 6 && !OCUsagePeriod.dates.hasArrows && !custom.canGoEarlier && !custom.canGoLater)

        let inverted = OCUsageSnapshot(
            usage: usage, sessionID: "s", period: .dates,
            customRange: (try day("2026-11-20"), try day("2026-11-15")), now: now, timeZone: Self.utc
        )
        #expect(inverted.activeDays.map(\.iso) == ["2026-11-20"])

        // A short history disables both arrows immediately.
        let brief = OCProjectUsage(since: try date("2026-12-22"), pricesAt: nil, models: usage.models, days: [usage.days[1]], tasks: [])
        let briefWeek = OCUsageSnapshot(usage: brief, sessionID: "s", period: .week, now: now, timeZone: Self.utc)
        #expect(briefWeek.buckets.count == 3 && !briefWeek.canGoEarlier && !briefWeek.canGoLater)

        // Spans longer than 45 days group into 7-day buckets anchored from the end.
        let long = OCProjectUsage(since: try date("2026-11-01"), pricesAt: nil, models: usage.models, days: [usage.days[1]], tasks: [])
        let longAll = OCUsageSnapshot(usage: long, sessionID: "s", period: .all, now: now, timeZone: Self.utc)
        #expect(longAll.activeDays.count == 54 && longAll.buckets.count == 8 && longAll.buckets.last?.days.count == 7 && longAll.buckets.first?.days.count == 5)
    }

    @Test func savedDatesFollowTheFirstDayAfterAChangeOfTimeZone() throws {
        let now = try date("2026-12-27")
        let since = try date("2026-12-24").addingTimeInterval(-11 * 3600)
        let originalDay = try day("2026-12-23"), newDay = try day("2026-12-24")
        func report(on day: OCUsageDay) -> OCProjectUsage {
            OCProjectUsage(
                since: since, pricesAt: nil,
                models: [.init(providerID: "openai", modelID: "m", provider: nil, name: "M", priced: true)],
                days: [.init(date: day, used: [.init(model: 0, steps: 1, tokens: .init(input: 80), cost: nil)])],
                tasks: []
            )
        }

        let saved = (from: originalDay, to: originalDay)
        let before = OCUsageSnapshot(usage: report(on: originalDay), sessionID: "s", period: .dates,
                                     customRange: saved, now: now, timeZone: Self.newYork)
        #expect(before.firstDay == originalDay && before.totalTokens == 80)

        let after = OCUsageSnapshot(usage: report(on: newDay), sessionID: "s", period: .dates,
                                    customRange: saved, now: now, timeZone: Self.utc)
        #expect(after.firstDay == newDay)
        #expect(after.buckets.first?.days.first == newDay && after.buckets.last?.days.last == newDay)
        #expect(after.activeDays == [newDay] && after.totalTokens == 80)
    }

    @Test func refreshingCustomDatesKeepsTheSelectedDayWhenTheFirstDayMoves() throws {
        let d23 = try day("2026-12-23"), d24 = try day("2026-12-24")
        let d25 = try day("2026-12-25"), d26 = try day("2026-12-26")
        let now = try date("2026-12-26"), range = (from: d23, to: d26)
        let original = OCProjectUsage(
            since: try date("2026-12-23"),
            models: [.init(providerID: "openai", modelID: "m", provider: nil, name: "M", priced: false)],
            days: [
                .init(date: d24, used: [.init(model: 0, steps: 1, tokens: .init(input: 10), cost: nil)]),
                .init(date: d25, used: [.init(model: 0, steps: 1, tokens: .init(input: 20), cost: nil)]),
            ]
        )
        let refreshed = OCProjectUsage(since: try date("2026-12-24"), models: original.models, days: original.days)
        let before = OCUsageSnapshot(usage: original, sessionID: "s", period: .dates, customRange: range,
                                     selectedDays: [d24], now: now, timeZone: Self.utc)
        #expect(before.selectedBucket == 1 && before.activeDays == [d24] && before.totalTokens == 10)

        let selectedDays = OCUsageSnapshot.selectionAfterRefresh(
            before.activeDays, in: refreshed, period: .dates, customRange: range, now: now, timeZone: Self.utc
        )
        let after = OCUsageSnapshot(usage: refreshed, sessionID: "s", period: .dates, customRange: range,
                                    selectedDays: selectedDays, now: now, timeZone: Self.utc)
        #expect(after.selectedBucket == 0 && after.activeDays == [d24] && after.totalTokens == 10)
    }

    @Test func refreshingAcrossMidnightKeepsTheSameDayIfItIsStillVisible() throws {
        let d25 = try day("2026-12-25"), d26 = try day("2026-12-26")
        let beforeMidnight = try date("2026-12-25").addingTimeInterval(12 * 3600 - 1)
        let afterMidnight = beforeMidnight.addingTimeInterval(2)
        let since = try date("2026-12-19")
        let model = OCProjectUsage.Model(providerID: "openai", modelID: "m", provider: nil, name: "M", priced: false)
        let original = OCProjectUsage(since: since, models: [model], days: [
            .init(date: d25, used: [.init(model: 0, steps: 1, tokens: .init(input: 10), cost: nil)]),
        ])
        let refreshed = OCProjectUsage(since: since, models: [model], days: [
            .init(date: d25, used: [.init(model: 0, steps: 1, tokens: .init(input: 20), cost: nil)]),
        ])
        let before = OCUsageSnapshot(usage: original, sessionID: "s", period: .week, now: beforeMidnight, timeZone: Self.utc)
        let picked = try #require(before.buckets.last)
        #expect(picked.id == 6 && picked.days == [d25])

        let selectedDays = OCUsageSnapshot.selectionAfterRefresh(
            picked.days, in: refreshed, period: .week, now: afterMidnight, timeZone: Self.utc
        )
        let after = OCUsageSnapshot(usage: refreshed, sessionID: "s", period: .week,
                                    selectedDays: selectedDays, now: afterMidnight, timeZone: Self.utc)
        #expect(after.buckets.last?.days == [d26])
        #expect(after.selectedBucket == 5 && after.activeDays == [d25] && after.totalTokens == 20)

        let first = try #require(before.buckets.first)
        #expect(OCUsageSnapshot.selectionAfterRefresh(
            first.days, in: refreshed, period: .week, now: afterMidnight, timeZone: Self.utc
        ) == nil)
    }

    @Test func costNoteDescribesAnEstimateWithoutClaimingCurrentPrices() {
        #expect(OCUsageUnit.cost.providersNote == "An estimate at API prices, not a bill. Models on your Mac have no API price.")
    }

    // MARK: Clock change (DST)

    @Test func clockChangeOnNovember1_2026() throws {
        let model = OCProjectUsage.Model(providerID: "anthropic", modelID: "sonnet", provider: nil, name: "Sonnet", priced: true)
        let usage = OCProjectUsage(
            since: try date("2026-10-20", in: Self.newYork), pricesAt: nil, models: [model],
            days: [
                .init(date: try day("2026-10-31"), used: [.init(model: 0, steps: 1, tokens: .init(input: 100), cost: .init(input: 1))]),
                .init(date: try day("2026-11-01"), used: [.init(model: 0, steps: 1, tokens: .init(input: 250), cost: .init(input: 2.5))]),
                .init(date: try day("2026-11-02"), used: [.init(model: 0, steps: 1, tokens: .init(input: 400), cost: .init(input: 4))]),
            ],
            tasks: []
        )

        // 2026-11-01 in America/New_York is a 25-hour fall-back day.
        let across = OCUsageSnapshot(
            usage: usage, sessionID: "s", period: .week, offset: 0,
            now: try date("2026-11-04", in: Self.newYork), timeZone: Self.newYork
        )
        #expect(across.activeDays.map(\.iso) == [
            "2026-10-29", "2026-10-30", "2026-10-31", "2026-11-01", "2026-11-02", "2026-11-03", "2026-11-04",
        ])
        // Days with no usage stay as empty bars in their exact slots.
        #expect(across.buckets.map(\.total) == [0, 0, 100, 250, 400, 0, 0])

        let weekAfter = OCUsageSnapshot(
            usage: usage, sessionID: "s", period: .week, offset: 0,
            now: try date("2026-11-07", in: Self.newYork), timeZone: Self.newYork
        )
        #expect(weekAfter.activeDays.first?.iso == "2026-11-01" && weekAfter.activeDays.last?.iso == "2026-11-07")

        let weekBefore = OCUsageSnapshot(
            usage: usage, sessionID: "s", period: .week, offset: 1,
            now: try date("2026-11-07", in: Self.newYork), timeZone: Self.newYork
        )
        #expect(weekBefore.activeDays.first?.iso == "2026-10-25" && weekBefore.activeDays.last?.iso == "2026-10-31")

        // Also check the 23-hour spring-forward day on 2026-03-08.
        let spring = OCUsageSnapshot(
            usage: OCProjectUsage(since: try date("2026-03-01", in: Self.newYork), pricesAt: nil, models: [], days: [], tasks: []),
            sessionID: "s", period: .week, offset: 0,
            now: try date("2026-03-11", in: Self.newYork), timeZone: Self.newYork
        )
        #expect(spring.activeDays.map(\.iso) == [
            "2026-03-05", "2026-03-06", "2026-03-07", "2026-03-08", "2026-03-09", "2026-03-10", "2026-03-11",
        ])
    }

    // MARK: Totals, selection stability, colors and provider names

    @Test func rowsAndModelsAddUpToTotalInBothUnits() throws {
        let now = try date("2026-12-24")
        let d22 = try day("2026-12-22"), d23 = try day("2026-12-23"), d24 = try day("2026-12-24")
        let usage = OCProjectUsage(
            since: try date("2026-12-10"), pricesAt: now,
            models: [
                .init(providerID: "openai", modelID: "astra", provider: "openai", name: "Astra", priced: true),
                .init(providerID: "openai", modelID: "sol", provider: nil, name: "Sol", priced: true),
                .init(providerID: "anthropic", modelID: "sonnet", provider: "Claude", name: "Sonnet", priced: true),
            ],
            days: [
                .init(date: d22, used: [
                    .init(model: 0, steps: 2, tokens: .init(input: 1000, output: 500, cacheRead: 8000, cacheWrite: 500),
                          cost: .init(input: 1.0, output: 2.0, cacheRead: 0.4, cacheWrite: 0.6)),
                    .init(model: 2, steps: 1, tokens: .init(input: 200, output: 100, cacheRead: 1600, cacheWrite: 100),
                          cost: .init(input: 0.2, output: 0.5, cacheRead: 0.1, cacheWrite: 0.2)),
                ]),
                .init(date: d23, used: [
                    .init(model: 1, steps: 1, tokens: .init(input: 300, output: 200, cacheRead: 4000, cacheWrite: 500),
                          cost: .init(input: 0.3, output: 0.4, cacheRead: 0.2, cacheWrite: 0.1)),
                    .init(model: 2, steps: 2, tokens: .init(input: 1000, output: 500, cacheRead: 10000, cacheWrite: 500),
                          cost: .init(input: 2.0, output: 3.0, cacheRead: 0.5, cacheWrite: 0.5)),
                ]),
                .init(date: d24, used: [
                    .init(model: 0, steps: 1, tokens: .init(input: 500, output: 250, cacheRead: 3000, cacheWrite: 250),
                          cost: .init(input: 0.5, output: 1.0, cacheRead: 0.15, cacheWrite: 0.35)),
                ]),
            ],
            tasks: [
                .init(id: "ses_chat", title: "Original Chat Title", days: [
                    d22: .init(tokens: 7000, cost: 3.0), d23: .init(tokens: 5000, cost: 1.0), d24: .init(tokens: 4000, cost: 2.0),
                ]),
                .init(id: "ses_done", title: "Finish charts", days: [
                    d22: .init(tokens: 5000, cost: 2.0), d23: .init(tokens: 12000, cost: 6.0),
                ]),
            ]
        )

        for unit in OCUsageUnit.allCases {
            let week = OCUsageSnapshot(usage: usage, sessionID: "ses_chat", period: .week, unit: unit, now: now, timeZone: Self.utc)
            let providerSum = week.providers.reduce(0.0) { $0 + $1.value }
            let modelSum = week.providers.flatMap(\.models).reduce(0.0) { $0 + $1.value }
            let breakdownSum = week.breakdown.input + week.breakdown.output + week.breakdown.cacheWrite + week.breakdown.cacheRead
            let taskSum = week.tasks.reduce(0.0) { $0 + $1.value }
            let bucketSum = week.buckets.reduce(0.0) { $0 + $1.total }

            #expect(abs(providerSum - week.activeTotal) < 1e-9)
            #expect(abs(modelSum - week.activeTotal) < 1e-9)
            #expect(abs(breakdownSum - week.activeTotal) < 1e-9)
            #expect(abs(taskSum - week.activeTotal) < 1e-9)
            #expect(abs(bucketSum - week.activeTotal) < 1e-9)

            // Selecting a single day updates every summary while preserving bar order and Y scale.
            let picked = OCUsageSnapshot(
                usage: usage, sessionID: "ses_chat", period: .week, selectedDays: [d23], unit: unit, now: now, timeZone: Self.utc
            )
            #expect(picked.activeDays == [d23])
            #expect(picked.barOrder == week.barOrder)
            #expect(picked.axisStep == week.axisStep && picked.axisTop == week.axisTop)
            #expect(abs(picked.providers.flatMap(\.models).reduce(0.0) { $0 + $1.value } - picked.activeTotal) < 1e-9)
            #expect(abs(picked.tasks.reduce(0.0) { $0 + $1.value } - picked.activeTotal) < 1e-9)
            let pickedBreakdown = picked.breakdown.input + picked.breakdown.output + picked.breakdown.cacheWrite + picked.breakdown.cacheRead
            #expect(abs(pickedBreakdown - picked.activeTotal) < 1e-9)
        }

        // Provider names come from OCProviderName.title and current chat is "This chat itself".
        let weekTokens = OCUsageSnapshot(usage: usage, sessionID: "ses_chat", period: .week, unit: .tokens, now: now, timeZone: Self.utc)
        #expect(Set(weekTokens.providers.map(\.name)) == ["OpenAI", "Claude"])
        #expect(weekTokens.tasks.first(where: { $0.id == "ses_chat" })?.title == "This chat itself")
        #expect(weekTokens.tasks.first(where: { $0.id == "ses_done" })?.title == "Finish charts")

        // Colors stay fixed across periods, units and selections.
        let monthCost = OCUsageSnapshot(usage: usage, sessionID: "ses_chat", period: .month, unit: .cost, now: now, timeZone: Self.utc)
        let customOneDay = OCUsageSnapshot(
            usage: usage, sessionID: "ses_chat", period: .dates, customRange: (d24, d24), unit: .tokens, now: now, timeZone: Self.utc
        )
        #expect(weekTokens.colors == monthCost.colors && weekTokens.colors == customOneDay.colors)
        #expect(weekTokens.colors[0]?.hue == weekTokens.colors[1]?.hue)
        #expect(weekTokens.colors[0]?.shade != weekTokens.colors[1]?.shade)
        #expect(weekTokens.colors[0]?.hue != weekTokens.colors[2]?.hue)

        // The Google plan has its own ID and still gets Google's purple.
        let plan = OCProjectUsage(models: [.init(providerID: "google-ai-plan", modelID: "neon", provider: nil, name: "Neon", priced: true)])
        #expect(OCUsageSnapshot.colors(for: plan)[0]?.hue == .purple)
    }

    // MARK: Chart selection labels

    @Test func usageChartSelectionReplacesNearestDenseLabel() throws {
        let now = try date("2026-12-24")
        let usage = OCProjectUsage()
        func month(picking day: OCUsageDay? = nil) -> OCUsageSnapshot {
            OCUsageSnapshot(usage: usage, sessionID: "s", period: .month, selectedDays: day.map { [$0] },
                            now: now, timeZone: Self.utc)
        }

        let unselected = month()
        #expect(unselected.labeledBucketIndices() == [5, 11, 17, 23, 29])
        let betweenLabels = month(picking: try day("2026-12-08"))
        #expect(betweenLabels.labeledBucketIndices() == [5, 13, 17, 23, 29])
        #expect(betweenLabels.labeledBucketIndices(largeText: true) == [13, 19, 29])

        let firstDay = month(picking: try day("2026-11-25"))
        #expect(firstDay.labeledBucketIndices() == [0, 11, 17, 23, 29])
        let alreadyLabeled = month(picking: try day("2026-12-24"))
        #expect(alreadyLabeled.labeledBucketIndices() == unselected.labeledBucketIndices())
    }

    @Test func usageChartSelectionKeepsSparseLabelsAndScaleForAZeroDay() throws {
        let last = try day("2026-12-24")
        let now = try date("2026-12-24")
        let usage = OCProjectUsage(
            since: try date("2026-12-18"),
            models: [.init(providerID: "openai", modelID: "m", provider: nil, name: "M", priced: true)],
            days: [.init(date: last, used: [.init(model: 0, steps: 1, tokens: .init(input: 50), cost: .init(input: 0.5))])]
        )
        let period = OCUsageSnapshot(usage: usage, sessionID: "s", period: .week, now: now, timeZone: Self.utc)
        let selected = OCUsageSnapshot(usage: usage, sessionID: "s", period: .week, selectedDays: [try day("2026-12-22")],
                                       now: now, timeZone: Self.utc)

        #expect(selected.selectedBucket == 4)
        #expect(selected.activeTotal == 0)
        #expect(selected.labeledBucketIndices() == Array(0..<7))
        #expect(selected.axisTop == period.axisTop && selected.buckets == period.buckets)
    }

    // MARK: Empty period and unpriced models

    @Test func periodWithNothing() throws {
        let now = try date("2026-12-24")
        let blank = OCUsageSnapshot(usage: OCProjectUsage(), sessionID: "s", period: .week, now: now, timeZone: Self.utc)
        #expect(blank.buckets.count == 7 && !blank.hasChartData && blank.totalTokens == 0 && blank.totalCost == 0)
        #expect(blank.providers.isEmpty && blank.tasks.isEmpty && !blank.canGoEarlier && !blank.canGoLater)
        #expect(blank.sinceLabel(now: now, locale: Self.us) == nil)

        // An empty week in the middle of a longer history has 7 empty bars and both arrows active.
        let model = OCProjectUsage.Model(providerID: "openai", modelID: "m", provider: nil, name: "M", priced: true)
        let sparse = OCProjectUsage(
            since: try date("2026-11-10"), pricesAt: nil, models: [model],
            days: [
                .init(date: try day("2026-11-10"), used: [.init(model: 0, steps: 1, tokens: .init(input: 50), cost: .init(input: 0.5))]),
                .init(date: try day("2026-12-24"), used: [.init(model: 0, steps: 1, tokens: .init(input: 50), cost: .init(input: 0.5))]),
            ],
            tasks: [.init(id: "s", title: "Chat", days: [try day("2026-12-24"): .init(tokens: 50, cost: 0.5)])]
        )
        let emptyWeek = OCUsageSnapshot(usage: sparse, sessionID: "s", period: .week, offset: 1, unit: .cost, now: now, timeZone: Self.utc)
        #expect(emptyWeek.buckets.count == 7 && emptyWeek.buckets.allSatisfy { $0.segments.isEmpty && $0.total == 0 })
        #expect(emptyWeek.providers.isEmpty && emptyWeek.tasks.isEmpty && emptyWeek.totalTokens == 0 && emptyWeek.totalCost == 0)
        #expect(emptyWeek.breakdown == .init())
        #expect(emptyWeek.canGoEarlier && emptyWeek.canGoLater)
    }

    @Test func unpricedModels() throws {
        let now = try date("2026-12-24")
        let d24 = try day("2026-12-24")
        let usage = OCProjectUsage(
            since: now, pricesAt: now,
            models: [
                .init(providerID: "omlx", modelID: "muse", provider: "Mac Studio", name: "Muse", priced: false),
                .init(providerID: "openai", modelID: "gpt-5", provider: nil, name: "GPT-5", priced: true),
                .init(providerID: "openai", modelID: "preview", provider: nil, name: "Preview", priced: false),
            ],
            days: [
                .init(date: d24, used: [
                    .init(model: 0, steps: 3, tokens: .init(input: 5000, output: 2000), cost: nil),
                    .init(model: 1, steps: 2, tokens: .init(input: 1000, output: 500), cost: .init(input: 1.25, output: 2.75)),
                    .init(model: 2, steps: 1, tokens: .init(input: 500, output: 500), cost: nil),
                ]),
            ],
            tasks: [.init(id: "s", title: "Chat", days: [d24: .init(tokens: 9500, cost: 4.0)])]
        )

        let tokens = OCUsageSnapshot(usage: usage, sessionID: "s", period: .week, unit: .tokens, now: now, timeZone: Self.utc)
        #expect(tokens.totalTokens == 9500)
        #expect(tokens.providers.first?.name == "Mac Studio" && tokens.providers.first?.tokens == 7000)

        let cost = OCUsageSnapshot(usage: usage, sessionID: "s", period: .week, unit: .cost, now: now, timeZone: Self.utc)
        #expect(abs(cost.totalCost - 4.0) < 1e-9)
        let mac = try #require(cost.providers.first { $0.name == "Mac Studio" })
        #expect(!mac.hasPricedModel && mac.cost == 0 && mac.models.count == 1 && !mac.models[0].priced)
        let openai = try #require(cost.providers.first { $0.name == "OpenAI" })
        #expect(openai.hasPricedModel && abs(openai.cost - 4.0) < 1e-9)
        #expect(openai.models.first(where: { $0.name == "Preview" })?.priced == false)
        // Unpriced models take no bar height in cost mode.
        #expect(cost.buckets.last?.segments.map(\.id) == [1])
    }

    // MARK: Formats (Requirement 7)

    @Test func formatsMatchSpec() {
        #expect(OCUsageFormat.percent(0, of: 100, locale: Self.us) == "0%")
        #expect(OCUsageFormat.percent(0, of: 0, locale: Self.us) == "0%")
        #expect(OCUsageFormat.percent(1, of: 10_000, locale: Self.us) == "<1%")
        #expect(OCUsageFormat.percent(99, of: 10_000, locale: Self.us) == "<1%")
        #expect(OCUsageFormat.percent(1, of: 100, locale: Self.us) == "1%")
        #expect(OCUsageFormat.percent(41, of: 100, locale: Self.us) == "41%")
        #expect(OCUsageFormat.percent(100, of: 100, locale: Self.us) == "100%")

        #expect(OCUsageFormat.money(0, locale: Self.us) == "$0.00")
        #expect(OCUsageFormat.money(0.0004, locale: Self.us) == "<$0.01")
        #expect(OCUsageFormat.money(0.009, locale: Self.us) == "<$0.01")
        #expect(OCUsageFormat.money(0.01, locale: Self.us) == "$0.01")
        #expect(OCUsageFormat.money(12.3, locale: Self.us) == "$12.30")
        #expect(OCUsageFormat.money(99.99, locale: Self.us) == "$99.99")
        #expect(OCUsageFormat.money(100, locale: Self.us) == "$100")
        #expect(OCUsageFormat.money(142.6, locale: Self.us) == "$143")
        #expect(OCUsageFormat.money(1_234.4, locale: Self.us) == "$1,234")

        for count in [0, 950, 1_250, 730_000, 5_900_000, 88_000_000] {
            #expect(OCUsageFormat.tokens(count) == OCUsageTotals.short(count))
        }
        #expect(OCUsageFormat.tokens(0, locale: Self.us) == "0")
        #expect(OCUsageFormat.tokens(730_000, locale: Self.us) == "730K")
        #expect(OCUsageFormat.tokens(5_900_000, locale: Self.us) == "5.9M")
        #expect(OCUsageFormat.tokens(88_000_000, locale: Self.us) == "88M")
    }
}

@Suite("Project usage RPC client", .serialized)
struct OCProjectUsageClientTests {
    @Test func serverWithoutPluginReturnsNil() async throws {
        UsageWire.state.withLock { $0 = .init(plugins: [["id": "unbound.limits"]], failFirstRPC: true) }
        let client = OCProjectUsageClient(api: try UsageWire.api())
        let result = try await client.usage(sessionID: "ses_1", directory: "/work/app", timeZone: TimeZone(identifier: "America/New_York")!)
        #expect(result == nil)
        let seen = UsageWire.state.withLock { ($0.rpcCalls, $0.pluginCalls) }
        #expect(seen.0 == 1 && seen.1 == 1)
    }

    @Test func retriesOnceWhenPluginIsStartingAndSendsSessionAndTimeZone() async throws {
        let payload: OCValue = [
            "since": 1_798_070_400_000, "pricesAt": .null,
            "models": [["providerID": "openai", "modelID": "gpt-5", "provider": "OpenAI", "name": "GPT-5", "priced": true]],
            "days": [["date": "2026-12-24", "used": [["model": 0, "steps": 1, "tokens": [10, 5, 0, 0], "cost": [.number(0.01), .number(0.02), 0, 0]]]]],
            "tasks": [["id": "ses_1", "title": "Main", "days": ["2026-12-24": [15, .number(0.03)]]]],
        ]
        UsageWire.state.withLock { $0 = .init(plugins: [["id": "unbound.usage"]], failFirstRPC: true, output: payload) }
        let client = OCProjectUsageClient(api: try UsageWire.api())
        let fetched = try await client.usage(
            sessionID: "ses_1", directory: "/work/app", timeZone: TimeZone(identifier: "America/New_York")!
        )
        let usage = try #require(fetched)
        #expect(usage.days.count == 1 && usage.tasks.count == 1)
        let seen = UsageWire.state.withLock { ($0.rpcCalls, $0.pluginCalls, $0.lastDirectory, $0.lastInput) }
        #expect(seen.0 == 2 && seen.1 == 1 && seen.2 == "/work/app")
        #expect(seen.3?["sessionID"].string == "ses_1")
        #expect(seen.3?["timeZone"].string == "America/New_York")
    }

    @Test func malformedPluginPayloadThrows() async throws {
        UsageWire.state.withLock { $0 = .init(plugins: [["id": "unbound.usage"]], failFirstRPC: false, output: ["unexpected": true]) }
        let client = OCProjectUsageClient(api: try UsageWire.api())
        await #expect(throws: OCError.self) {
            _ = try await client.usage(sessionID: "ses_1", directory: "/work/app")
        }
    }
}

private final class UsageWire: URLProtocol {
    struct State: Sendable {
        var plugins: [OCValue] = []
        var failFirstRPC = false
        var output: OCValue = .null
        var rpcCalls = 0
        var pluginCalls = 0
        var lastDirectory: String?
        var lastInput: OCValue?
    }
    static let state = Mutex(State())

    static func api() throws -> OCAPI {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UsageWire.self]
        return try OCAPI(baseURL: #require(URL(string: "https://usage-fixture.invalid")), token: "fixture",
                         transport: URLSession(configuration: configuration))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "usage-fixture.invalid", let method = request.httpMethod else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let directory = items.first { $0.name == "location[directory]" }?.value
        let body = bodyData().flatMap { try? JSONDecoder().decode(OCValue.self, from: $0) }
        let (status, bytes) = Self.state.withLock { state -> (Int, Data) in
            if method == "POST", url.path == "/api/rpc/unbound.usage/getUsage" {
                state.rpcCalls += 1
                state.lastDirectory = directory
                state.lastInput = body?["input"]
                if state.failFirstRPC && state.rpcCalls == 1 {
                    return Self.json(400, ["_tag": "RpcError", "type": "rpc.unavailable"])
                }
                return Self.json(200, ["output": state.output])
            }
            if method == "GET", url.path == "/api/plugin" {
                state.pluginCalls += 1
                return Self.json(200, ["data": .array(state.plugins)])
            }
            return (500, Data())
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func json(_ status: Int, _ value: OCValue) -> (Int, Data) {
        (status, (try? JSONEncoder().encode(value)) ?? Data())
    }

    private func bodyData() -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}
