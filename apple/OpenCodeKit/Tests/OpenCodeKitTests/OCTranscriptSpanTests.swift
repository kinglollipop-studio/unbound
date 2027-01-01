import Foundation
import Testing
@testable import OpenCodeKit

@MainActor
struct OCTranscriptSpanTests {
    private typealias Item = OCInternalMessages.Item

    private func rows(_ range: ClosedRange<Int>, words: Int = 100) throws -> [OCMessage] {
        try range.map {
            try OCMessage(raw: ["id": .string("msg_\($0)"), "type": "user", "text": .string(String(repeating: "tide ", count: words))])
        }
    }

    private func part(_ span: OCTranscriptSpan?, _ rows: [OCMessage], shown: [OCMessage]? = nil) -> OCTranscriptSpan.Part {
        OCTranscriptSpan.part(span, of: (shown ?? rows).map { Item(first: $0) }, rows: rows)
    }

    @Test func onlyRowsNearThePlaceAreLaidOut() throws {
        let all = try rows(1...400)
        #expect(part(nil, all).range == 0..<400)
        let near = part(.init(place: ["msg_101"]), all)
        #expect(near.range.contains(100) && near.range.count < 80 && near.hidesAbove && near.hidesBelow)
        // Close to the end there is nothing to save.
        let last = part(.init(place: ["msg_390"]), all)
        #expect(!last.hidesBelow && last.span?.last == nil)
        let short = part(.init(place: ["msg_3"]), try rows(1...12))
        #expect(short.span == nil && short.range == 0..<12)
    }

    @Test func theSameRowsStayLaidOutWhateverIsAdded() throws {
        let first = part(.init(place: ["msg_201"]), try rows(101...400))
        let grown = part(first.span, try rows(1...450))
        #expect(grown.range == first.range.lowerBound + 100..<first.range.upperBound + 100)
        #expect(grown.span == first.span)
        // At the end, new messages belong to it.
        let end = part(.init(end: true), try rows(1...400))
        let more = part(end.span, try rows(1...401))
        #expect(!more.hidesBelow && more.range.lowerBound == end.range.lowerBound)
    }

    @Test func theEndIsThereWhileThePlaceIsLookedFor() throws {
        let span = OCTranscriptSpan(place: ["msg_20"])
        let before = part(span, try rows(300...400))
        #expect(before.searches && !before.hidesBelow && before.span == span)
        let after = part(before.span, try rows(1...400))
        #expect(!after.searches && after.range.contains(19) && after.hidesBelow)
    }

    @Test func aRowThatIsGoneLeavesItsSpotToTheNextOne() throws {
        let all = try rows(1...400), first = part(.init(place: ["msg_201"]), all)
        let edges = Set([first.span?.first, first.span?.last].compactMap { $0 })
        let folded = part(first.span, all, shown: all.filter { !edges.contains($0.id) })
        #expect(folded.range.count == first.range.count - 2)
    }

    @Test func shortRowsAreMoreOfThem() throws {
        let short = part(.init(place: ["msg_201"]), try rows(1...400, words: 1))
        let long = part(.init(place: ["msg_201"]), try rows(1...400, words: 1_000))
        #expect(short.range.count > 3 * long.range.count)
        #expect(long.range.count >= 5)
    }
}
