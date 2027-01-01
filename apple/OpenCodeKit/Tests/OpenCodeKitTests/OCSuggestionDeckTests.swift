import Foundation
import Testing
@testable import OpenCodeKit

struct OCSuggestionDeckTests {
    @Test func lightFlickTurnsButShortSlowPullDoesNot() {
        let deck = OCSuggestionPaging(index: 1, count: 3, width: 300)
        #expect(deck.destination(x: -30, velocity: 0) == 1)
        #expect(deck.destination(x: -30, velocity: -560) == 2)
        #expect(deck.destination(x: 30, velocity: 560) == 0)
        #expect(deck.destination(x: -30, velocity: 560) == 1)
    }

    @Test func aThirdOfTheCardTurnsOnePageRegardlessOfMomentum() {
        let deck = OCSuggestionPaging(index: 0, count: 4, width: 300)
        #expect(deck.destination(x: -99, velocity: 0) == 0)
        #expect(deck.destination(x: -100, velocity: 0) == 1)
        #expect(deck.destination(x: -285, velocity: -1600) == 1)
        let wide = OCSuggestionPaging(index: 0, count: 4, width: 600)
        #expect(wide.destination(x: -110, velocity: 0) == 0)
        #expect(wide.destination(x: -30, velocity: -560) == 1)
    }

    @Test func followsTheFingerBetweenCardsAndResistsAtEitherEnd() {
        let first = OCSuggestionPaging(index: 0, count: 3, width: 300)
        let last = OCSuggestionPaging(index: 2, count: 3, width: 300)
        #expect(first.travel(-70) == -70)
        #expect(last.travel(70) == 70)
        #expect(first.travel(70) > 0 && first.travel(70) < 70)
        #expect(last.travel(-70) < 0 && last.travel(-70) > -70)
        #expect(first.destination(x: 200, velocity: 900) == 0)
        #expect(last.destination(x: -200, velocity: -900) == 2)
    }

    @Test func tapsVerticalScrollAndDrawerEdgeDoNotBeginAPageDrag() {
        #expect(!OCSuggestionPaging.begins(x: 2, y: 0, startX: 150))
        #expect(!OCSuggestionPaging.begins(x: -12, y: 34, startX: 150))
        #expect(!OCSuggestionPaging.begins(x: 30, y: 0, startX: 30))
        #expect(OCSuggestionPaging.begins(x: -14, y: 3, startX: 30))
    }

    @Test func compactHeightIsIndependentOfSelectionAndPreviewHeight() {
        #expect(OCSuggestionPaging.height([100, 215, 120], selected: nil) == 215)
        #expect(OCSuggestionPaging.height([100, 215, 340], selected: 1) == 215)
    }

    @Test func keepsTheSelectedCardWhenTheDeckIsReorderedAndClampsWhenItDisappears() {
        var selected = OCSuggestionSelection()
        selected.select(1, in: ["a", "b", "c"])
        #expect(selected.index(in: ["a", "b", "c"]) == 1)
        #expect(selected.index(in: ["b", "c", "a"]) == 0)
        #expect(selected.index(in: ["a"]) == 0)
    }

    @Test func collapseReservesOnlyEnoughScrollRoomToKeepTheCurrentLine() {
        #expect(OCSuggestionPaging.minimumContentHeight(top: 420, viewport: 620) == 1040)
        #expect(OCSuggestionPaging.minimumContentHeight(top: -40, viewport: 620) == 0)
        #expect(OCSuggestionPaging.minimumContentHeight(top: 0, viewport: 620) == 0)
    }

    @Test func endingReviewDoesNotLeaveAnEmptyViewportBelowTheDeck() {
        #expect(OCSuggestionPaging.visibleFallback(top: 420, content: 810, viewport: 620) == nil)
        #expect(OCSuggestionPaging.visibleFallback(top: 825, content: 810, viewport: 620) == 190)
        #expect(OCSuggestionPaging.visibleFallback(top: 600, content: 530, viewport: 620) == 0)
    }
}
