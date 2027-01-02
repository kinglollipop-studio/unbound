import CoreGraphics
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

    @Test @MainActor func anArtifactSwipeWaitsForEveryOpenEditorToLeave() {
        let reading = OCArtifactReading()
        let comment = UUID()
        let share = UUID()
        #expect(reading.canSwipeBack)
        reading.setSwipeBlocked(true, by: comment)
        reading.setSwipeBlocked(true, by: share)
        #expect(!reading.canSwipeBack)
        reading.setSwipeBlocked(false, by: share)
        #expect(!reading.canSwipeBack)
        reading.setSwipeBlocked(false, by: comment)
        #expect(reading.canSwipeBack)
        #expect(OCArtifactReading(reading.saved).canSwipeBack)
    }

    @Test @MainActor func slidesWhenTheRowIsNotThere() {
        let place = OCRowFrames().place(of: "gone")
        #expect(place == .edge(of: .zero))
        #expect(!place.fades)
    }
}
