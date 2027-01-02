import Foundation
import Testing
@testable import OpenCodeKit

@MainActor
struct OCVisitorReviewTests {
    @Test func sendingOneCommentPreservesSeparatelyWrittenSelectionDrafts() {
        let review = OCVisitorReview()
        review.toggle("south")
        review.editNote("Ask about the south path", in: .selection(["south"]))
        review.toggle("north")
        review.editNote("Ask about both paths", in: .selection(["north", "south"]))
        review.open("north", done: false)
        review.sent(["north"], isSelection: false)
        #expect(review.note(.selection(["south"])) == "Ask about the south path")
        #expect(review.note(.selection(["north", "south"])) == "Ask about both paths")
    }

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

    @Test func typedSelectionDraftReturnsWhenSelectionIsRestored() {
        let review = OCVisitorReview()
        review.toggle("north")
        review.editNote("North note", in: .selection(["north"]))
        review.toggle("south")
        #expect(review.selectionNote.isEmpty)
        review.editNote("Both notes", in: .selection(["north", "south"]))
        review.toggle("south")
        #expect(review.selectionNote == "North note")
        review.toggle("south")
        #expect(review.selectionNote == "Both notes")
    }

    @Test func pruningASelectionKeepsTheTypedNote() {
        let review = OCVisitorReview()
        review.toggle("north")
        review.toggle("south")
        review.editNote("Ask about both paths", in: .selection(["north", "south"]))
        review.retainSelection(["south"])
        #expect(review.selected == ["south"])
        #expect(review.selectionNote == "Ask about both paths")
        #expect(review.note(.selection(["south"])) == "Ask about both paths")
        review.retainSelection([])
        #expect(review.selectionNote.isEmpty)
        review.toggle("north")
        review.toggle("south")
        #expect(review.selectionNote == "Ask about both paths")
    }

    @Test func typedDraftAndSelectionSurviveRetentionWithoutCrossingKeys() {
        let key = OCVisitorReview.DictationKey(profile: "profile-a", artifact: "artifact-a")
        let other = OCVisitorReview.DictationKey(profile: "profile-b", artifact: "artifact-a")
        let otherArtifact = OCVisitorReview.DictationKey(profile: "profile-a", artifact: "artifact-b")
        let review = OCVisitorReview()
        review.toggle("north")
        review.editNote("Keep me", in: .comment("north"))
        review.retainDictation(key)
        review.releaseDictation(key)
        #expect(OCUnsent.value(key, as: OCVisitorReview.self) === review)
        #expect(OCUnsent.value(other, as: OCVisitorReview.self) == nil)
        #expect(OCUnsent.value(otherArtifact, as: OCVisitorReview.self) == nil)
        review.sent(["north"], isSelection: false)
        review.releaseDictation(key)
        #expect(OCUnsent.value(key, as: OCVisitorReview.self) == nil)
    }

    @Test func sendingSelectionClearsItsSavedNote() {
        let review = OCVisitorReview()
        review.toggle("north")
        review.editNote("Send this", in: .selection(["north"]))
        review.sent(["north"], isSelection: true)
        review.toggle("north")
        #expect(review.selectionNote.isEmpty)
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

    @Test @MainActor func reopeningAnArtifactDoesNotReuseTheClosedVisitorInbox() async throws {
        let app = OpenCodeApplication()
        let workspace = try OCWorkspace(api: OCAPI(baseURL: URL(string: "http://127.0.0.1:1")!, token: "fixture"),
                                        profile: "visitor-reopen-\(UUID())")
        defer { workspace.deactivate() }
        let item = try #require(OCArtifactItem(published: ["id": "art_local", "entry": "index.html", "title": "Page"],
                                              workspace: nil))
        app.workspace = workspace
        let presentation = try #require(app.windowPresentation(in: nil))
        app.open(.artifact(item))
        let previous = try #require(presentation.artifact?.visitorReview)
        previous.showing = true
        previous.review.open("old", done: false)
        let client = OCVisitorCommentsAPI(api: workspace.api, scope: .init(artifactID: "art_local", directory: "/fixture"))
        await previous.inbox.refresh(client)
        #expect(previous.inbox.readRevision > 0)
        app.closeArtifact()
        #expect(presentation.artifact == nil)

        app.open(.artifact(item))
        let reopened = try #require(presentation.artifact?.visitorReview)
        #expect(!reopened.showing)
        #expect(reopened.review.detail == nil)
        #expect(reopened.inbox !== previous.inbox && reopened.namedInbox !== previous.namedInbox)
        #expect(reopened.inbox.readRevision == 0 && reopened.inbox.listed.isEmpty)
    }

    @Test @MainActor func visitorDraftSelectionAndPlaceSurviveAWidthChange() throws {
        let app = OpenCodeApplication()
        let workspace = try OCWorkspace(api: OCAPI(baseURL: URL(string: "http://127.0.0.1:1")!, token: "fixture"),
                                        profile: "visitor-swap-\(UUID())")
        defer { workspace.deactivate() }
        let item = try #require(OCArtifactItem(published: ["id": "art_local", "entry": "index.html", "title": "Page",
                                                         "sessionID": "ses_verified"], workspace: nil))
        app.workspace = workspace
        let scene = UUID()
        app.updateWindowRoom(.init(hasSideRoom: true), for: scene)
        app.open(.artifact(item), room: app.windowRoom(in: scene))
        let session = try #require(app.windowPresentation(in: app.windowRoom(in: scene))?.artifact?.visitorReview)
        session.review.open("north", done: false)
        session.review.editNote("Keep my note", in: .comment("north"))
        session.review.toggle("north")
        session.showing = true
        app.updateWindowRoom(.init(hasSideRoom: false), for: scene)
        let next = try #require(app.windowPresentation(in: app.windowRoom(in: scene))?.artifact?.visitorReview)
        #expect(next === session)
        #expect(next.inbox === session.inbox && next.namedInbox === session.namedInbox)
        #expect(next.showing && next.review.detail == "north" && next.review.selected == ["north"])
        #expect(next.review.note(.comment("north")) == "Keep my note")
        app.updateWindowRoom(.init(hasSideRoom: true), for: scene)
        let afterGap = try #require(app.windowPresentation(in: app.windowRoom(in: scene))?.artifact?.visitorReview)
        #expect(afterGap === session && afterGap.showing && afterGap.review.detail == "north")
        #expect(afterGap.review.selected == ["north"] && afterGap.review.note(.comment("north")) == "Keep my note")
    }

    @Test func pruningSelectionKeepsOnlyLoadedRowsInTheChosenFilter() {
        let review = OCVisitorReview()
        review.toggle("open-kept")
        review.toggle("open-done")
        review.toggle("done-open")
        review.filter(done: true)
        review.toggle("done-kept")
        review.toggle("done-open")
        #expect(review.selected == ["done-kept", "done-open"])

        review.pruneSelection([
            .init(id: "done-kept", done: true),
            .init(id: "done-open", done: false),
            .init(id: "open-kept", done: false),
            .init(id: "open-done", done: true)
        ], loading: false, hasMore: false, failed: false, available: true, ready: true)
        #expect(review.selected == ["done-kept"])

        review.filter(done: false)
        review.toggle("open-kept")
        review.toggle("open-done")
        review.pruneSelection([
            .init(id: "open-kept", done: false),
            .init(id: "open-done", done: true)
        ], loading: false, hasMore: false, failed: false, available: true, ready: true)
        #expect(review.selected == ["open-kept"])

        // A loaded row that changes tab is known ineligible even while more pages load.
        review.toggle("open-done")
        review.pruneSelection([
            .init(id: "open-kept", done: false),
            .init(id: "open-done", done: true)
        ], loading: true, hasMore: true, failed: false, available: true, ready: true)
        #expect(review.selected == ["open-kept"])
    }

    @Test func pruningSelectionRetainsSelectedIdsThatMayStillBeUnloaded() {
        let review = OCVisitorReview()
        review.toggle("loaded")
        review.toggle("unloaded")
        review.editNote("Keep the selection note", in: .selection(["loaded", "unloaded"]))
        let loaded: [OCVisitorReview.SelectionRow] = [.init(id: "loaded", done: false)]

        for state in [(true, false, false, true, true),
                      (false, true, false, true, true),
                      (false, false, true, true, true),
                      (false, false, false, false, true),
                      (false, false, false, true, false)] {
            let (loading, hasMore, failed, available, ready) = state
            review.pruneSelection(loaded, loading: loading, hasMore: hasMore, failed: failed,
                                  available: available, ready: ready)
            #expect(review.selected == ["loaded", "unloaded"])
            #expect(review.selectionNote == "Keep the selection note")
        }

        review.pruneSelection(loaded, loading: false, hasMore: false, failed: false, available: true, ready: true)
        #expect(review.selected == ["loaded"])
        #expect(review.selectionNote == "Keep the selection note")
    }

    @Test func dictationKeysSeparateWindowsOfTheSameArtifact() {
        let review = OCVisitorReview()
        let scene = UUID(), otherScene = UUID()
        let key = OCVisitorReview.DictationKey(profile: "profile-a", artifact: "artifact-a", sceneID: scene)
        let other = OCVisitorReview.DictationKey(profile: "profile-a", artifact: "artifact-a", sceneID: otherScene)
        let legacy = OCVisitorReview.DictationKey(profile: "profile-a", artifact: "artifact-a")
        review.retainDictation(key)
        defer { OCUnsent.keep(nil as OCVisitorReview?, for: key) }
        #expect(OCUnsent.value(key, as: OCVisitorReview.self) === review)
        #expect(OCUnsent.value(other, as: OCVisitorReview.self) == nil)
        #expect(OCUnsent.value(legacy, as: OCVisitorReview.self) == nil)
    }
}
