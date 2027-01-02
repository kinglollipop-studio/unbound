import SwiftUI
import Testing
@testable import OpenCodeKit

@Test(arguments: [0.0, 96.0, 220.0, 410.0])
func transcriptBottomAccountsForBarsAndKeyboard(_ inset: CGFloat) {
    func position(_ distance: CGFloat) -> ScrollGeometry {
        ScrollGeometry(contentOffset: CGPoint(x: 0, y: 1_000 + inset - 700 - distance),
                       contentSize: CGSize(width: 360, height: 1_000),
                       contentInsets: EdgeInsets(top: 60, leading: 0, bottom: inset, trailing: 0),
                       containerSize: CGSize(width: 360, height: 700))
    }
    #expect(OCTranscriptPosition.isNearBottom(position(0)))
    #expect(OCTranscriptPosition.isNearBottom(position(-8)))
    #expect(OCTranscriptPosition.isNearBottom(position(63)))
    // A pull past the end stays at the end, also in the little room above a keyboard.
    #expect(OCTranscriptPosition.isNearBottom(position(-100)))
    #expect(!OCTranscriptPosition.isNearBottom(position(64)))
    #expect(!OCTranscriptPosition.isNearBottom(position(120)))
    #expect(OCTranscriptPosition(position(0)).tailOffset == 360 + inset)
    #expect(OCTranscriptPosition(position(120)).tailOffset == nil)
    #expect(OCTranscriptPosition(position(12)).readingOffset == 348 + inset)
    #expect(OCTranscriptPosition(position(-8)).readingOffset == 360 + inset)
    #expect(OCTranscriptPosition(position(120), following: false).readingOffset == nil)
    // The burst can expire as an explicit Latest jump is still moving.
    #expect(OCTranscriptPosition(position(0)).typingHandoffOffset == 360 + inset)
    #expect(OCTranscriptPosition(position(12)).typingHandoffOffset == nil)
    #expect(OCTranscriptPosition(position(-8)).typingHandoffOffset == nil)
}

@Test func transcriptRecoversFromAnOutOfBoundsViewportWithoutMovingShortChats() {
    func layout(_ height: CGFloat, _ offset: CGFloat) -> OCTranscriptPosition {
        .init(ScrollGeometry(contentOffset: CGPoint(x: 0, y: offset), contentSize: CGSize(width: 700, height: height),
                             contentInsets: EdgeInsets(top: 65, leading: 0, bottom: 120, trailing: 0),
                             containerSize: CGSize(width: 700, height: 650)))
    }
    #expect(!layout(100, -65).needsAlignment)
    #expect(layout(100, 500).pastEnd)
    #expect(layout(100, 500).needsAlignment)
    #expect(!layout(100, 500).nearBottom)
    #expect(layout(1_400, 1_600).pastEnd)
    #expect(!layout(1_400, 870).needsAlignment)
    #expect(layout(1_400, 760).clipped)
}

@Test func aMeasuredCompletionCannotReuseTheOldTranscriptEnd() {
    func position(content: CGFloat, top: CGFloat) -> OCTranscriptPosition {
        .init(ScrollGeometry(contentOffset: CGPoint(x: 0, y: top),
                             contentSize: CGSize(width: 393, height: content),
                             contentInsets: EdgeInsets(),
                             containerSize: CGSize(width: 393, height: 600)))
    }
    let old = position(content: 1_200, top: 600)
    #expect(old.confirmedTail(contentHeight: 1_200) == 600)
    #expect(old.confirmedTail(contentHeight: 1_227) == nil)
    #expect(position(content: 1_227, top: 600).confirmedTail(contentHeight: 1_227) == nil)
    #expect(position(content: 1_227, top: 627).confirmedTail(contentHeight: 1_227) == 627)
}

@Test func leavingTheReachedTailIsDifferentFromTheReplyGrowing() {
    func sample(content: CGFloat, top: CGFloat, bottomInset: CGFloat = 40, height: CGFloat = 700) -> OCTranscriptPosition {
        .init(ScrollGeometry(contentOffset: CGPoint(x: 0, y: top - 40),
                             contentSize: CGSize(width: 400, height: content),
                             contentInsets: EdgeInsets(top: 40, leading: 0, bottom: bottomInset, trailing: 0),
                             containerSize: CGSize(width: 400, height: height)), following: false)
    }

    let reached = sample(content: 1_220, top: 600)
    let grew = sample(content: 1_300, top: 600)
    #expect(!reached.clipped)
    #expect(grew.clipped)
    #expect(grew.resumesFollowing(from: reached.tailContact, at: 600))
    #expect(!grew.resumesFollowing(from: reached.tailContact, at: 589))
    #expect(!grew.resumesFollowing(from: nil, at: 600))
    #expect(!sample(content: 1_300, top: 600, bottomInset: 220).resumesFollowing(from: reached.tailContact, at: 600))
    #expect(reached.resumesFollowing(from: nil, at: 600))

    var contact = reached.tailContact
    contact?.furthest = 650
    #expect(!grew.resumesFollowing(from: contact, at: 625))

    let fractional = sample(content: 1_219.51, top: 599.25, height: 699.49)
    let after = sample(content: 1_299.51, top: 599.25, height: 699.49)
    #expect(!fractional.clipped)
    #expect(after.resumesFollowing(from: fractional.tailContact, at: 599.25))
}

@Test func aHandoffFoldReservesOnlySpaceLostAtTheSameWidth() {
    let before = CGSize(width: 390, height: 1572)
    let folded = CGSize(width: 390, height: 1306)
    #expect(OCTranscriptFoldTail.padding(before: before, after: folded) == 266)
    #expect(OCTranscriptFoldTail.padding(before: folded, after: before) == 0)
    #expect(OCTranscriptFoldTail.padding(before: before, after: before) == 0)
    #expect(OCTranscriptFoldTail.padding(before: before, after: CGSize(width: 500, height: 1306)) == 0)
}

@Test func interruptingAFoldUsesTheRealTailAndTheSameReplyStartRule() {
    let geometry = ScrollGeometry(contentOffset: CGPoint(x: 0, y: 960), contentSize: CGSize(width: 390, height: 1572),
                                  contentInsets: EdgeInsets(), containerSize: CGSize(width: 390, height: 600))
    let naturalHeight: CGFloat = 1306
    let folded = OCTranscriptPosition(geometry, following: false, contentHeight: naturalHeight)
    #expect(folded.tailContact?.furthest == 706)
    #expect(OCTranscriptPosition.inBoundsOffset(geometry, contentHeight: naturalHeight) == 706)
    let padded = OCTranscriptPosition(geometry)
    let fittingWithCardsBelow = CGRect(x: 16, y: 605, width: 354, height: 560)
    #expect(padded.followingOffset(newestReply: nil, contentHeight: naturalHeight) == 706)
    #expect(padded.followingOffset(newestReply: fittingWithCardsBelow, contentHeight: naturalHeight) == 605)
}

@Test func aRestoredReplyBatchedWithHistoryDoesNotLeadTheScroll() throws {
    func reply(_ id: String) throws -> OCMessage {
        try OCMessage(raw: ["id": .string(id), "type": "assistant", "content": [["type": "text", "text": "Reply"]]])
    }
    let a = try reply("msg_a"), b = try reply("msg_b"), c = try reply("msg_c")
    let unrelated = try OCMessage(raw: ["id": "msg_idle", "type": "idle", "outcome": "succeeded"])
    let opened = UUID(), deleted = UUID(), restored = UUID()
    func arrival(_ id: String, _ mask: UUID) -> OCTranscriptArrival {
        .init(id: id, reply: true, loaded: true, active: true, maskVersion: mask)
    }

    var scroll = OCTranscriptArrivalState()
    #expect(scroll.receive(arrival(b.id, opened), in: [a, b], removed: []) == nil)
    #expect(scroll.receive(arrival(a.id, deleted), in: [a, b], removed: [b.id]) == nil)
    #expect(scroll.receive(arrival(b.id, restored), in: [a, b, unrelated], removed: []) == nil)
    #expect(scroll.receive(arrival(c.id, restored), in: [a, b, unrelated, c], removed: [])?.id == b.id)

    // Folding or unfolding the same reply does not count as its arrival again.
    #expect(scroll.receive(arrival(b.id, restored), in: [a, b, unrelated, c], removed: []) == nil)
    #expect(scroll.receive(arrival(c.id, restored), in: [a, b, unrelated, c], removed: []) == nil)
    var otherChat = OCTranscriptArrivalState()
    #expect(otherChat.receive(arrival(c.id, restored), in: [a, b, unrelated, c], removed: []) == nil)

    // C can first become readable in the same update as B is masked,
    // whether C was just appended or had already been folded in native history.
    var batched = OCTranscriptArrivalState()
    _ = batched.receive(arrival(b.id, opened), in: [a, b, c], removed: [])
    #expect(batched.receive(arrival(c.id, deleted), in: [a, b, c], removed: [b.id])?.id == b.id)

    // A restored reply can be newer than anything visible when the chat opened.
    var openedWhileMasked = OCTranscriptArrivalState()
    _ = openedWhileMasked.receive(arrival(a.id, deleted), in: [a, b], removed: [b.id])
    #expect(openedWhileMasked.receive(arrival(b.id, restored), in: [a, b, unrelated], removed: []) == nil)
    #expect(openedWhileMasked.receive(arrival(c.id, restored), in: [a, b, unrelated, c], removed: [])?.id == b.id)
}

@Test func aTinySwipeAtTheTailKeepsFollowingButARealSwipeDoesNot() {
    func sample(at offset: CGFloat) -> OCTranscriptPosition {
        .init(ScrollGeometry(contentOffset: CGPoint(x: 0, y: offset), contentSize: CGSize(width: 390, height: 1_000),
                             contentInsets: EdgeInsets(), containerSize: CGSize(width: 390, height: 700)), following: false)
    }
    let atEnd = sample(at: 300)
    #expect(sample(at: 295).resumesFollowing(from: atEnd.tailContact, at: 295))
    #expect(!sample(at: 270).resumesFollowing(from: atEnd.tailContact, at: 270))
    #expect(!sample(at: 295).resumesFollowing(from: nil, at: 295))

    // The page grew during the swipe. Reading on through what came isn't the end, but coming close to the new end is.
    let grown = { (offset: CGFloat) in
        OCTranscriptPosition(ScrollGeometry(contentOffset: CGPoint(x: 0, y: offset), contentSize: CGSize(width: 390, height: 2_000),
                                            contentInsets: EdgeInsets(), containerSize: CGSize(width: 390, height: 700)), following: false)
    }
    var contact = atEnd.tailContact
    #expect(grown(300).resumesFollowing(from: contact, at: 300))
    contact?.furthest = 700
    #expect(!grown(700).resumesFollowing(from: contact, at: 700))
    contact?.furthest = 1_270
    #expect(grown(1_270).resumesFollowing(from: contact, at: 1_270))
}

@Test func aMessageShownForAMomentDoesNotMakeTheOneBeforeItNew() throws {
    let rows = try ["first", "long", "pending", "next"].map { try OCMessage(raw: ["id": .string($0), "type": "assistant"]) }
    let mask = UUID()
    func arrival(_ id: String) -> OCTranscriptArrival { .init(id: id, reply: true, loaded: true, active: true, maskVersion: mask) }

    var state = OCTranscriptArrivalState()
    #expect(state.receive(arrival("long"), in: Array(rows[..<2]), removed: []) == nil)
    #expect(state.receive(arrival("pending"), in: Array(rows[..<3]), removed: [])?.id == "long")
    #expect(state.receive(arrival("long"), in: Array(rows[..<2]), removed: []) == nil)
    // What really is new still arrives, also in place of a message that was only shown for a moment.
    #expect(state.receive(arrival("next"), in: [rows[0], rows[1], rows[3]], removed: [])?.id == "long")
    #expect(state.receive(arrival("pending"), in: rows, removed: []) == nil)

    var replaced = OCTranscriptArrivalState()
    _ = replaced.receive(arrival("long"), in: Array(rows[..<2]), removed: [])
    _ = replaced.receive(arrival("pending"), in: Array(rows[..<3]), removed: [])
    #expect(replaced.receive(arrival("next"), in: [rows[0], rows[1], rows[3]], removed: [])?.id == "pending")
}

@Test func aSavedEndOnlyLeadsAReplyProvenNewer() throws {
    let old = try OCMessage(raw: ["id": "old", "type": "assistant"])
    let new = try OCMessage(raw: ["id": "new", "type": "assistant"])
    let mask = UUID()
    let incoming = OCTranscriptArrival(id: new.id, reply: true, loaded: true, active: true, maskVersion: mask)
    var afterRestart = OCTranscriptArrivalState()
    let before = afterRestart.receive(incoming, in: [old, new], removed: [], savedEnd: old.id)
    #expect(before?.id == old.id && before?.active == false)
    #expect(afterRestart.receive(incoming, in: [old, new], removed: [], savedEnd: old.id) == nil)

    for removed: Set<String> in [[], [old.id]] {
        var unavailable = OCTranscriptArrivalState()
        let rows = removed.isEmpty ? [new] : [old, new]
        #expect(unavailable.receive(incoming, in: rows, removed: removed, savedEnd: old.id) == nil)
    }
}

@Test func anOversizedNewestReplyStopsAtItsStartButTheNextReplyStillFollows() {
    func sample(content: CGFloat, viewport: CGFloat = 600) -> OCTranscriptPosition {
        .init(ScrollGeometry(contentOffset: CGPoint(x: 0, y: 400), contentSize: CGSize(width: 390, height: content),
                             contentInsets: EdgeInsets(), containerSize: CGSize(width: 390, height: viewport)))
    }

    let incoming = CGRect(x: 16, y: 990, width: 320, height: 700)
    #expect(sample(content: 1_700).followingOffset(newestReply: incoming) == 978)
    // More content in the same reply should not push its first line away.
    #expect(sample(content: 1_960).followingOffset(newestReply: incoming.union(CGRect(x: 16, y: 1_740, width: 320, height: 180))) == 978)
    let next = CGRect(x: 16, y: 1_934, width: 290, height: 84)
    #expect(sample(content: 2_030).followingOffset(newestReply: next) == 1_430)
    // Below-the-reply cards can reach the end while this fitting reply is still cut off at the top.
    let fitting = CGRect(x: 16, y: 990, width: 290, height: 580)
    #expect(sample(content: 1_700).followingOffset(newestReply: fitting) == 990)
    #expect(sample(content: 1_580).followingOffset(newestReply: fitting) == 980)
    // A changed viewport, not a new message, may let the newest reply all fit.
    #expect(sample(content: 1_700, viewport: 850).followingOffset(newestReply: incoming) == 850)
    // Opening history, or explicitly choosing Latest, does not introduce a cap.
    #expect(sample(content: 1_700).followingOffset(newestReply: nil) == 1_100)
}
