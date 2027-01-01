import Testing
@testable import OpenCodeKit

@MainActor
struct OCVisitorReviewTests {
    @Test func viewingAndSelectingDoNotChangeTheServerStatus() {
        let review = OCVisitorReview()
        review.open("north", done: false)
        #expect(review.detail == "north")
        #expect(review.seen == ["north"])
        #expect(review.selected.isEmpty)
        review.includeDetail()
        #expect(review.detail == nil)
        #expect(review.selected == ["north"])
        review.toggleAll(["north", "south"])
        #expect(review.selected == ["north", "south"])
        #expect(review.seen == ["north", "south"])
        review.toggleAll(["north", "south"])
        #expect(review.selected.isEmpty)
    }

    @Test func switchingTabsClearsTheSelectionWithoutDiscardingIndividualNotes() {
        let review = OCVisitorReview()
        review.open("north", done: false)
        review.notes["north"] = "Ask before editing"
        review.includeDetail()
        review.selectionNote = "Review the walk"
        review.filter(done: true)
        #expect(review.showsDone)
        #expect(review.selected.isEmpty)
        #expect(review.selectionNote.isEmpty)
        #expect(review.notes["north"] == "Ask before editing")
    }

    @Test func successClearsOnlyNotesThatWereActuallyHandedOff() {
        let review = OCVisitorReview()
        review.notes = ["north": "Sent", "south": "Still writing"]
        review.toggle("north")
        review.toggle("south")
        review.selectionNote = "Keep this on the selection"
        review.sent(["north"], isSelection: false)
        #expect(review.selected == ["south"])
        #expect(review.notes == ["south": "Still writing"])
        #expect(review.selectionNote == "Keep this on the selection")
    }
}
