import CoreGraphics
import Foundation
import Testing
@testable import OpenCodeKit

@MainActor
struct OCReadingPlaceTests {
    private struct Placed {
        let row = OCReadingRows.Row()
        let id: String
        var members: [String]?
        let y: CGFloat
        let height: CGFloat
        var parts: [(id: String, y: CGFloat, height: CGFloat)] = []
    }

    private func page(_ placed: [Placed], width: CGFloat = 370) -> OCReadingRows {
        let rows = OCReadingRows()
        for one in placed {
            rows.place(one.row, ids: one.members ?? [one.id], group: one.members != nil,
                       CGRect(x: 0, y: one.y, width: width, height: one.height))
            one.row.place("text", CGRect(x: 0, y: 0, width: width, height: one.height),
                          parts: OCReadingParts(one.parts.map { .init(id: $0.id, y: $0.y, height: $0.height) }), owner: UUID())
        }
        return rows
    }

    @Test func theLineStaysWhenSomethingAboveOrInsideItsRowGrows() throws {
        let reply: [(id: String, y: CGFloat, height: CGFloat)] = [("a", 0, 100), ("b", 110, 200)]
        let before = page([.init(id: "one", y: 0, height: 300), .init(id: "two", y: 314, height: 310, parts: reply)])
        let place = try #require(before.line(at: 500, viewport: 400, width: 370))

        // 90 points more in the message above, and 40 more in the paragraph before the one being read.
        let after = page([.init(id: "one", y: 0, height: 390),
                          .init(id: "two", y: 404, height: 350, parts: [("a", 0, 140), ("b", 150, 200)])])
        #expect(after.top(of: place, viewport: 700, width: 370) == 630)

        // The reply is still being written. More words at its end don't move the ones being read.
        let written = page([.init(id: "one", y: 0, height: 300),
                            .init(id: "two", y: 314, height: 900, parts: [("a", 0, 100), ("b", 110, 780)])])
        #expect(written.top(of: place, viewport: 700, width: 370) == 500)
    }

    @Test func anotherWidthShowsTheSameWordsAndTurningBackIsExact() throws {
        let upright = [Placed(id: "one", y: 0, height: 1_000, parts: [("a", 0, 400), ("b", 410, 590)])]
        let place = try #require(page(upright).line(at: 200, viewport: 700, width: 370))
        let sideways = page([.init(id: "one", y: 0, height: 500, parts: [("a", 0, 200), ("b", 210, 290)])], width: 700)
        // Half of the first paragraph is above the edge, in either width.
        #expect(sideways.top(of: place, viewport: 700, width: 700) == 100)
        #expect(page(upright).top(of: place, viewport: 700, width: 370) == 200)
    }

    @Test func aFoldedOrDeletedLineLeavesTheRestWhereItWas() throws {
        let before = page([.init(id: "one", y: 0, height: 600, parts: [("a", 0, 100), ("opened", 150, 450)]),
                           .init(id: "two", y: 614, height: 80), .init(id: "three", y: 708, height: 80)])
        let place = try #require(before.line(at: 200, viewport: 700, width: 370))

        // The opened part folds: the message below it was on screen, and doesn't move.
        let folded = page([.init(id: "one", y: 0, height: 140, parts: [("a", 0, 100)]),
                           .init(id: "two", y: 154, height: 80), .init(id: "three", y: 248, height: 80)])
        #expect(folded.top(of: place, viewport: 700, width: 370) == -260)

        // It filled the screen, so the paragraph before it stays at its distance above the edge.
        let filled = try #require(before.line(at: 200, viewport: 400, width: 370))
        #expect(folded.top(of: filled, viewport: 400, width: 370) == 200)

        // The whole message is gone, and the next one stays at its height on screen.
        let deleted = page([.init(id: "two", y: 0, height: 80), .init(id: "three", y: 94, height: 80)])
        #expect(deleted.top(of: place, viewport: 700, width: 370) == -414)
        #expect(page([.init(id: "other", y: 0, height: 80)]).top(of: place, viewport: 700, width: 370) == nil)
    }

    @Test func whatTheKeyboardCoversDoesNotCountAsBeingRead() throws {
        let before = page([.init(id: "note", y: 0, height: 480, parts: [("a", 0, 200), ("b", 210, 270)]), .init(id: "reply", y: 494, height: 900)])
        let place = try #require(before.line(at: 20, viewport: 700, width: 370))
        let folded = page([.init(id: "note", y: 0, height: 44), .init(id: "reply", y: 58, height: 900)])
        // The reply was on screen and doesn't move. Behind the keyboard it doesn't hold the page, so the note does.
        #expect(folded.top(of: place, viewport: 700, width: 370) == -416)
        #expect(folded.top(of: place, viewport: 300, width: 370) == 20)

        // The other way around, what the keyboard covered at first is on screen again.
        let typing = try #require(before.line(at: 20, viewport: 300, width: 370))
        #expect(folded.top(of: typing, viewport: 700, width: 370) == -416)
    }

    /// The app before this one saved the whole row ahead of what is below it.
    @Test func aPlaceSavedBeforeTheUpdateKeepsTheReplyBelowAFoldedNote() throws {
        let saved = Data("""
            {"width":370,"lines":[{"row":"note","group":false,"part":"b","offset":90,"height":490},
             {"row":"note","group":false,"part":"a","offset":200,"height":100},
             {"row":"note","group":false,"offset":200,"height":600},{"row":"reply","group":false,"offset":-414,"height":900}]}
            """.utf8)
        let place = try JSONDecoder().decode(OCReadingPlace.self, from: saved)
        let folded = page([.init(id: "note", y: 0, height: 44), .init(id: "reply", y: 58, height: 900)])
        #expect(folded.top(of: place, viewport: 700, width: 370) == -356)
        // With nothing else of it on screen, the note is still the place.
        #expect((0...44).contains(try #require(folded.top(of: place, viewport: 300, width: 370))))
        // Opened, or in another width, the note holds what was read in it.
        let changed = page([.init(id: "note", y: 0, height: 300), .init(id: "reply", y: 314, height: 500)], width: 700)
        #expect(changed.top(of: place, viewport: 700, width: 700) == 100)
    }

    @Test func wordsOfTheSameMessageBehindTheKeyboardStayAfterIt() throws {
        let before = page([.init(id: "reply", y: 0, height: 900, parts: [("a", 0, 200), ("b", 210, 270), ("words", 490, 410)])])
        let typing = try #require(before.line(at: 20, viewport: 300, width: 370))
        // The note at its start folds, once with the keyboard gone and once still behind it.
        let folded = page([.init(id: "reply", y: 0, height: 464, parts: [("words", 54, 410)])])
        #expect(folded.top(of: typing, viewport: 700, width: 370) == -416)
        #expect(folded.top(of: typing, viewport: 300, width: 370) == 20)
    }

    @Test func inTheSpaceAboveANoteItsWordsAreBeingRead() throws {
        let before = page([.init(id: "ask", y: 0, height: 86), .init(id: "note", y: 100, height: 480, parts: [("a", 0, 200), ("b", 210, 270)]),
                           .init(id: "reply", y: 594, height: 900)])
        let place = try #require(before.line(at: 93, viewport: 700, width: 370))
        #expect(before.top(of: place, viewport: 700, width: 370) == 93)
        let folded = page([.init(id: "ask", y: 0, height: 86), .init(id: "note", y: 100, height: 44), .init(id: "reply", y: 158, height: 900)])
        #expect(folded.top(of: place, viewport: 700, width: 370) == -343)
    }

    @Test func aGroupIsFoundByAnyMessageThatStaysInIt() throws {
        let before = page([.init(id: "", members: ["b", "c"], y: 100, height: 44), .init(id: "d", y: 158, height: 300)])
        let place = try #require(before.line(at: 90, viewport: 400, width: 370))
        // Earlier messages joined the group at its front.
        let after = page([.init(id: "", members: ["a", "b", "c"], y: 700, height: 44), .init(id: "d", y: 758, height: 300)])
        #expect(after.top(of: place, viewport: 700, width: 370) == 690)
    }

    @Test func aPlaceSurvivesTheDisk() throws {
        let place = try #require(page([.init(id: "one", y: 0, height: 300, parts: [("a", 0, 300)])]).line(at: 40, viewport: 400, width: 370))
        #expect(try JSONDecoder().decode(OCReadingPlace.self, from: JSONEncoder().encode(place)) == place)
    }

    @Test func aCardIsKeptWithItsMessage() throws {
        let place = try #require(page([.init(id: "msg_7 art_report", y: 0, height: 300)]).line(at: 40, viewport: 400, width: 370))
        #expect(place.message == "msg_7")
    }

    @Test func theRowBeingReadIsKeptWithSomeRoomAbove() throws {
        let messages = try (0..<500).map {
            try OCMessage(raw: ["id": .string("msg_\($0)"), "type": "user", "text": "The tide log."])
        }
        #expect(OCWorkspace.recentRows(messages).count == 60)
        #expect(OCWorkspace.recentRows(messages, from: "msg_200").first?.id == "msg_180")
        #expect(OCWorkspace.recentRows(messages, from: "gone").count == 60)
    }
}
