import Foundation
import Testing
@testable import OpenCodeKit

@Test func sharedWatchHasOneRowPerPhysicalScreen() {
    let uses = [watchUse("chrome-a", .serverChrome), watchUse("studio-a", .mac("Mac Studio")),
                watchUse("chrome-b", .serverChrome), watchUse("studio-b", .mac("mac-studio"))]
    let roster = OCWatchRoster(uses: uses, asks: [desktopAsk("desktop-a"), desktopAsk("desktop-b")])
    #expect(roster.ids == ["shared.chrome", "shared.studio", "shared.desktop"])
    #expect(roster["shared.chrome"]?.sessions == ["chrome-a", "chrome-b"])
    #expect(roster["shared.studio"]?.sessions == ["studio-a", "studio-b"])
    #expect(roster["shared.desktop"]?.sessions == ["desktop-a", "desktop-b"])
    #expect(roster["shared.chrome"]?.screen?.name == "Shared Chrome")
    #expect(roster["shared.studio"]?.screen?.name == "Studio screen")
    #expect(roster["shared.desktop"]?.screen?.name == "Server desktop")
}

@Test func aWatchScreenshotDoesNotBecomeItsScreensSharedLivePicture() {
    var use = watchUse("chrome-a", .serverChrome)
    let file = OCMessageAttachment(id: "picture", raw: ["type": "file", "uri": "data:image/jpeg;base64,/9j/4AAQ", "mime": "image/jpeg"])!
    use.picture = OCWatchPicture(id: 7, file: file, at: .now)
    let roster = OCWatchRoster(uses: [use, watchUse("chrome-b", .serverChrome)])
    #expect(Set(roster.ids) == ["shared.chrome", "session.chrome-a"])
    #expect(roster["session.chrome-a"]?.sessions == ["chrome-a"])
    #expect(roster["session.chrome-a"]?.screen == nil)
    #expect(roster["shared.chrome"]?.screen == .chrome)
}

@Test func watchRequestsAttachToTheActualScreenAndSurviveHideOutsideTheRoster() {
    let use = watchUse("chrome-a", .serverChrome)
    let asks = [desktopAsk("chrome-a"), desktopAsk("other")]
    let roster = OCWatchRoster(uses: [use], asks: asks, hiddenAsks: [asks[1].id])
    #expect(roster["shared.chrome"]?.attention.isEmpty == true)
    #expect(roster["shared.desktop"]?.attention == ["chrome-a"])
    #expect(roster["shared.desktop"]?.sessions == ["chrome-a"])
    #expect(roster.requests == ["chrome-a", "other"])
}

@Test func textOnlyWatchDoesNotStartAScreenButKeepsAnExistingMemberUntilExpiry() {
    var use = watchUse("studio-a", .mac("Mac Studio"))
    let first = OCWatchRoster(uses: [use])
    use.macLiveEligible = false
    #expect(OCWatchRoster(uses: [use]).ids.isEmpty)
    let retained = OCWatchRoster(uses: [use], previous: first)
    #expect(retained["shared.studio"]?.sessions == ["studio-a"])
    use.phase = .finished
    let finished = OCWatchRoster(uses: [use], previous: retained)
    #expect(finished["shared.studio"]?.sessions == ["studio-a"])
    #expect(OCWatchRoster(uses: [], previous: finished).ids.isEmpty)
}

@Test func anOldWatchStillCannotOpenAChatEntryOnItsOwn() {
    var use = watchUse("studio-a", .mac("Mac Studio"))
    use.macLiveEligible = false
    let file = OCMessageAttachment(id: "picture", raw: ["type": "file", "uri": "data:image/jpeg;base64,/9j/4AAQ", "mime": "image/jpeg"])!
    use.picture = OCWatchPicture(id: 7, file: file, at: .now)
    use.pictureIsOld = true
    #expect(OCWatchRoster(uses: [use]).ids.isEmpty)
    use.pictureIsOld = false
    let shown = OCWatchRoster(uses: [use])
    #expect(shown.ids == ["session.studio-a"])
    use.phase = .finished
    #expect(OCWatchRoster(uses: [use], previous: shown)["session.studio-a"]?.use?.phase == .finished)
}

@Test func aHiddenWatchMemberCannotOpenItsSharedFeedThroughAnAsk() {
    let ask = desktopAsk("studio-a")
    let roster = OCWatchRoster(uses: [watchUse("studio-a", .mac("Mac Studio"))], asks: [ask],
                              hidden: ["studio-a"])
    #expect(roster.ids.isEmpty)
    #expect(roster.requests == ["studio-a"])
}

@Test func closingASharedWatchDoesNotHideItsChatsScreenshots() {
    var use = watchUse("chrome-a", .serverChrome)
    let file = OCMessageAttachment(id: "picture", raw: ["type": "file", "uri": "data:image/jpeg;base64,/9j/4AAQ", "mime": "image/jpeg"])!
    use.picture = OCWatchPicture(id: 7, file: file, at: .now)
    let closed = ["shared.chrome": Set([use.id])]
    #expect(OCWatchRoster(uses: [use], hiddenShared: closed).ids == ["session.chrome-a"])
    let joined = OCWatchRoster(uses: [use, watchUse("chrome-b", .serverChrome)], hiddenShared: closed)
    #expect(joined["shared.chrome"]?.sessions == ["chrome-a", "chrome-b"])
    let hiddenPicture = OCWatchRoster(uses: [use], hiddenPictures: [use.id])
    #expect(hiddenPicture.ids == ["shared.chrome"] && hiddenPicture["shared.chrome"]?.sessions == ["chrome-a"])
}

@Test func aNewRequestReopensItsSharedEntryWithoutShowingFinished() {
    var use = watchUse("chrome-a", .serverChrome)
    let previous = OCWatchRoster(uses: [use])
    use.phase = .finished
    let ask = OCTakeoverAsk(["id": "new-ask", "sessionID": "chrome-a", "screen": "chrome", "title": "Review"])!
    let roster = OCWatchRoster(uses: [use], asks: [ask], previous: previous,
                              hiddenShared: ["shared.chrome": ["chrome-a"]])
    #expect(roster["shared.chrome"]?.attention == ["chrome-a"])
    #expect(roster["shared.chrome"]?.finished == false)
}

private func watchUse(_ id: String, _ place: OCWatchPlace) -> OCWatchUse {
    var use = OCWatchUse(sessionID: id, place: place, surfaceBeganWith: id, changedAt: .now)
    if place == .serverChrome { use.chromePreviewStep = id }
    if case .mac = place { use.macLiveEligible = true }
    return use
}

private func desktopAsk(_ id: String) -> OCTakeoverAsk {
    OCTakeoverAsk(["id": .string(id), "sessionID": .string(id), "screen": "desktop", "title": "Please review"])!
}
