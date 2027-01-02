import CoreGraphics
import Foundation
import Testing
@testable import OpenCodeKit

struct OCGrowTests {
    private let page = CGRect(x: 0, y: 60, width: 400, height: 800)

    @Test func startsExactlyOverTheRow() throws {
        let place = try #require(OCGrowTransition.Place(row: .init(x: 20, y: 160, width: 360, height: 72), page: page))
        #expect(place.scale == 0.9)
        #expect(place.offset == .init(width: 20, height: 100))
        #expect(abs(place.height * place.scale - 72) < 0.001)
    }

    @Test func leavesRowsThatAreNotFullyOnScreen() {
        #expect(OCGrowTransition.Place(row: .init(x: 20, y: 20, width: 360, height: 72), page: page) == nil)
        #expect(OCGrowTransition.Place(row: .init(x: 20, y: 830, width: 360, height: 72), page: page) == nil)
        #expect(OCGrowTransition.Place(row: .zero, page: page) == nil)
    }

    @Test func leavesCardsThatArePartlyPastTheSideOfTheWindow() {
        #expect(OCGrowTransition.Place(row: .init(x: -12, y: 160, width: 160, height: 110), page: page) == nil)
        #expect(OCGrowTransition.Place(row: .init(x: 360, y: 160, width: 160, height: 110), page: page) == nil)
        #expect(OCGrowTransition.Place(row: .init(x: 240, y: 160, width: 160, height: 110), page: page) != nil)
    }

    @Test func repeatedTranscriptCardsHaveSeparateTransitionSources() {
        let page = OCArtifactItem(publication: "art_page", linkTitle: "Page")
        let first = page.delivered(in: "ses_review", by: "msg_first")
        let second = page.delivered(in: "ses_review", by: "msg_second")
        #expect(OCOpened.artifact(first).id == OCOpened.artifact(second).id)
        #expect(first.growSourceID != second.growSourceID)
        #expect(first.growSourceID != page.growSourceID)
    }

    @Test @MainActor func artifactBackDismissesOnlyItsCurrentTopLayer() {
        let back = OCArtifactBack()
        let panel = UUID()
        let detail = UUID()
        let dictation = UUID()
        var dismissed: [UUID] = []
        back.set(.dictation, owner: dictation) { dismissed.append(dictation) }
        back.set(.visitor, owner: panel) { dismissed.append(panel) }
        back.set(.visitorDetail, owner: detail) { dismissed.append(detail) }
        #expect(back.top == dictation)
        #expect(back.perform(ifTop: dictation))
        #expect(dismissed == [dictation])

        back.remove(dictation)
        // A swipe that started while recording must not close the detail after recording stops.
        #expect(!back.perform(ifTop: dictation))
        #expect(dismissed == [dictation])
        #expect(back.perform(ifTop: detail))
        back.remove(detail)
        #expect(back.perform(ifTop: panel))
        back.remove(panel)
        #expect(back.top == nil)
        #expect(dismissed == [dictation, detail, panel])
    }

    @Test @MainActor func slidesWhenTheRowIsNotThere() {
        let place = OCRowFrames().place(of: "gone")
        #expect(place == .edge(of: .zero))
        #expect(!place.fades)
    }
}
