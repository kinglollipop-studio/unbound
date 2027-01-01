import Testing
@testable import OpenCodeKit

@Test @MainActor func largeCSVColumnSortKeepsMainActorResponsive() async throws {
    let csv = "Name,Amount\n" + (0..<70_000).map { "r,\(($0 * 619) % 997)\n" }.joined()
    let table = try #require(OCTable(csv))
    let sort = OCTableSort()

    let start = ContinuousClock.now
    var last = start
    var longestGap = Duration.zero
    let task = sort.select(1, numeric: true, in: table)
    repeat {
        try await Task.sleep(for: .milliseconds(10))
        let now = ContinuousClock.now
        longestGap = max(longestGap, now - last)
        last = now
    } while sort.pending != nil && last - start < .seconds(10)

    #expect(longestGap < .milliseconds(500), "Main actor paused for \(longestGap)")
    await task.value
    #expect(sort.rows?.count == 70_000)
    #expect(sort.rows?.first == ["r", "996"])
    #expect(sort.rows?.last == ["r", "0"])
}

@Test @MainActor func tableSortKeepsTiesStableAndEmptyCellsLastInBothDirections() async throws {
    let table = try #require(OCTable("""
        Entry;Amount;Key
        First;1,5;box 10
        Second;2;box 2
        Third;1,50;box 1
        Blank;;box 4
        Total;5;summary
        """))
    let sort = OCTableSort()

    await sort.select(1, numeric: table.isNumeric(1), in: table).value
    #expect(sort.rows == [["Second", "2", "box 2"], ["First", "1,5", "box 10"],
                          ["Third", "1,50", "box 1"], ["Blank", "", "box 4"]])

    await sort.select(1, numeric: table.isNumeric(1), in: table).value
    #expect(sort.rows?.map(\.[0]) == ["First", "Third", "Second", "Blank"])
    #expect(table.total == ["Total", "5", "summary"])

    await sort.select(2, numeric: table.isNumeric(2), in: table).value
    #expect(sort.rows?.map(\.[0]) == ["Third", "Second", "Blank", "First"])
}

@Test @MainActor func latestTableSortWinsEvenWhenTheColumnIsTappedAgain() async throws {
    let table = try #require(OCTable("Name,Amount\nAlpha,2\nBeta,1\nGamma,3"))
    let sort = OCTableSort()
    let first = sort.select(1, numeric: true, in: table)
    let second = sort.select(1, numeric: true, in: table)
    let latest = sort.select(1, numeric: true, in: table)

    #expect(sort.rows == nil)
    await latest.value
    await second.value
    await first.value
    #expect(first.isCancelled && second.isCancelled)
    #expect(sort.rows?.map(\.[0]) == ["Gamma", "Alpha", "Beta"])
    #expect(sort.pending == nil)
}

@Test @MainActor func cancellingTableSortKeepsDisplayedRowsAndResetClearsThem() async throws {
    let table = try #require(OCTable("Name,Amount\nBeta,2\nAlpha,1"))
    let other = try #require(OCTable("Name,Amount\nWest,40\nEast,80"))
    let sort = OCTableSort()
    await sort.select(0, numeric: false, in: table).value

    let cancelled = sort.select(1, numeric: true, in: table)
    sort.cancel()
    await cancelled.value
    #expect(cancelled.isCancelled)
    #expect(sort.rows?.map(\.[0]) == ["Alpha", "Beta"])
    #expect(sort.order?.column == 0)
    #expect(sort.pending == nil)

    let obsolete = sort.select(0, numeric: false, in: table)
    sort.reset()
    #expect(sort.rows == nil)
    #expect(sort.order == nil)
    let current = sort.select(1, numeric: true, in: other)
    await obsolete.value
    await current.value
    #expect(obsolete.isCancelled)
    #expect(sort.rows?.map(\.[0]) == ["East", "West"])
}
