import Testing
@testable import OpenCodeKit

@Test func watchSessionsJoinAtTheEndWithoutStealingThePreview() {
    var selection = OCWatchSelection()
    selection.update(["studio", "calendar"])
    selection.choose("calendar")
    selection.update(["proof", "calendar", "studio"])
    #expect(selection.ids == ["studio", "calendar", "proof"])
    #expect(selection.selected == "calendar")
    #expect(selection.index == 1)
}

@Test func watchArrowsCycleInBothDirectionsAndSkipRemovedSessions() {
    var selection = OCWatchSelection()
    selection.update(["studio", "calendar", "proof"])
    selection.cycle(-1)
    #expect(selection.selected == "proof")
    selection.cycle(1)
    #expect(selection.selected == "studio")
    selection.update(["calendar", "proof"])
    #expect(selection.selected == "calendar")
    selection.cycle(-1)
    #expect(selection.selected == "proof")
}

@Test func anExpiredWatchUsesTheNextSessionOrLeavesIfNoneAreLeft() {
    var selection = OCWatchSelection()
    selection.update(["studio", "calendar", "proof"])
    selection.choose("calendar")
    selection.update(["studio", "calendar", "proof", "map"])
    #expect(selection.selected == "calendar")
    selection.update(["studio", "proof", "map"])
    #expect(selection.selected == "proof")
    selection.choose("map")
    selection.update(["studio", "proof"])
    #expect(selection.selected == "studio")
    selection.update(["proof"])
    #expect(selection.selected == "proof")
    selection.update([])
    #expect(selection.selected == nil && selection.index == nil)
}

@Test func anUnselectedTakeoverRequestIsMarkedWithoutStealingThePreview() {
    var selection = OCWatchSelection()
    selection.update(["studio", "archive"])
    selection.update(["studio", "archive"], requests: ["archive"])
    #expect(selection.selected == "studio" && selection.requests == ["archive"])
    selection.update(["studio"], requests: ["archive"])
    #expect(selection.selected == "studio" && selection.requests == ["archive"])
    selection.update([], requests: ["archive"])
    #expect(selection.selected == nil && selection.requests == ["archive"])
}

@Test func anUnavailableFirstPreviewDoesNotBlockLaterSessions() {
    var selection = OCWatchSelection()
    selection.update(["unavailable"])
    selection.tryAnother(afterUnavailable: ["unavailable"])
    #expect(selection.selected == "unavailable")
    selection.update(["unavailable", "calendar"])
    selection.tryAnother(afterUnavailable: ["unavailable"])
    #expect(selection.selected == "calendar" && selection.ids == ["unavailable", "calendar"])
}

@Test func thePickerMarksTheDisplayedFallbackRatherThanAnUnavailablePreference() {
    let picker = OCWatchPickerPresentation(displayed: "session.picture", preferred: "shared.studio")
    #expect(picker.selected == "session.picture")
    #expect(OCWatchPickerPresentation(displayed: nil, preferred: "shared.studio").selected == "shared.studio")
    #expect(OCWatchPickerPresentation(displayed: nil, preferred: nil).selected == nil)
}
