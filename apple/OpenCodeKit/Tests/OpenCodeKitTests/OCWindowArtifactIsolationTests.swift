import CoreGraphics
import Foundation
import Testing
@testable import OpenCodeKit

/// Window-owned reader state. These tests register measured geometry directly;
/// they do not mount SwiftUI scenes or run a simulator.
@Suite @MainActor
struct OCWindowArtifactIsolationTests {
    @Test func measuredWindowsOwnSeparateReadersReviewsAndReaderChats() throws {
        let fixture = try TwoWindowFixture()
        defer { fixture.finish() }
        let roomA = try #require(fixture.roomA)
        let roomB = try #require(fixture.roomB)
        #expect(roomA.sceneID == fixture.sceneA)
        #expect(roomB.sceneID == fixture.sceneB)
        #expect(fixture.app.windowPresentation(in: roomA) != nil)
        #expect(fixture.app.windowPresentation(in: roomA)?.artifact == nil)
        #expect(fixture.app.windowPresentation(in: roomB) != nil)

        let first = try #require(fixture.workspace.thread)
        #expect(first.session.parentID == nil)
        fixture.app.open(fixture.item, publication: fixture.publication, room: roomA, from: first)

        // B changes the shared workspace default while A's reader stays open.
        fixture.workspace.select(fixture.secondSession)
        let second = try #require(fixture.workspace.thread)
        #expect(second !== first && second.id == fixture.secondSession.id)
        #expect(second.session.parentID == nil)
        #expect(fixture.workspace.activeID == second.id)
        #expect(fixture.app.windowPresentation(in: roomA)?.readerChat === first)
        fixture.app.tab = .make
        #expect(fixture.app.visibleTab(in: roomA) == .chat)
        #expect(fixture.app.visibleTab(in: roomB) == .make)
        fixture.app.tab = .chat

        fixture.app.open(fixture.item, publication: fixture.publication, room: roomB, from: second)
        let presentationA = try #require(fixture.app.windowPresentation(in: roomA))
        let presentationB = try #require(fixture.app.windowPresentation(in: roomB))
        #expect(presentationA.readerChat === first && presentationB.readerChat === second)
        #expect(presentationA.readerChat !== presentationB.readerChat)

        let readerA = try #require(presentationA.artifact)
        let readerB = try #require(presentationB.artifact)
        #expect(readerA.id != readerB.id && readerA !== readerB)
        #expect(readerA.item == fixture.item && readerB.item == fixture.item)
        #expect(readerA.originID == first.id && readerB.originID == second.id)
        #expect(readerA.originID != readerB.originID)

        let readingA = try #require(readerA.reading)
        let readingB = try #require(readerB.reading)
        #expect(readingA !== readingB)
        #expect(readingA.firstPublication?["id"].string == "art_shared")
        #expect(readingB.firstPublication?["id"].string == "art_shared")
        readingA.place.scroll = 180
        readingB.place.scroll = 420
        #expect(readingA.place.scroll == 180 && readingB.place.scroll == 420)

        let reviewA = try #require(readerA.visitorReview)
        let reviewB = try #require(readerB.visitorReview)
        #expect(reviewA !== reviewB)
        reviewA.review.open("north", done: false)
        reviewA.review.toggle("north")
        reviewA.review.editNote("Only A", in: .comment("north"))
        reviewB.review.open("south", done: false)
        reviewB.review.editNote("Only B", in: .comment("south"))
        #expect(reviewA.review.selected == ["north"] && reviewB.review.selected.isEmpty)
        #expect(reviewA.review.note(.comment("north")) == "Only A")
        #expect(reviewB.review.note(.comment("south")) == "Only B")
        #expect(reviewB.review.note(.comment("north")).isEmpty)

        let scope = OCVisitorScope(artifactID: "art_shared", directory: "/fixture/alpha")
        let focus = OCVisitorFocus(id: "a-comment", scope: scope, comment: nil)
        readerA.visitorFocus = focus
        readerA.visitorScope = scope
        #expect(readerB.visitorFocus == nil && readerB.visitorScope == nil)
    }

    @Test func aDockedEditorDoesNotFollowAnotherWindowToAnotherChatOrPage() throws {
        let fixture = try TwoWindowFixture()
        defer { fixture.finish() }
        let roomA = try #require(fixture.roomA)
        let roomB = try #require(fixture.roomB)
        let first = try #require(fixture.workspace.thread)
        fixture.app.present(.connections, in: first, room: roomA)
        fixture.workspace.select(fixture.secondSession)
        fixture.app.tab = .make

        #expect(fixture.app.visibleTab(in: roomA) == .chat)
        #expect(fixture.app.visibleTab(in: roomB) == .make)
        #expect(fixture.app.shownPane(in: roomA) == .connections)
        #expect(fixture.app.paneThread(in: roomA) === first)
        #expect(fixture.app.shownPane(in: roomB) == nil)
    }

    @Test func closingOneWindowKeepsTheOtherReaderReviewAndDraft() throws {
        let fixture = try TwoWindowFixture()
        defer { fixture.finish() }
        let roomA = try #require(fixture.roomA)
        let roomB = try #require(fixture.roomB)
        let first = try #require(fixture.workspace.thread)
        first.composer.text = "An unsent draft in A"
        fixture.app.open(fixture.item, publication: fixture.publication, room: roomA, from: first)

        fixture.workspace.select(fixture.secondSession)
        let second = try #require(fixture.workspace.thread)
        fixture.app.open(fixture.item, publication: fixture.publication, room: roomB, from: second)

        let readerA = try #require(fixture.app.windowPresentation(in: roomA)?.artifact)
        let readerB = try #require(fixture.app.windowPresentation(in: roomB)?.artifact)
        let readingB = try #require(readerB.reading)
        readingB.place.scroll = 420
        let reviewB = try #require(readerB.visitorReview)
        reviewB.review.open("kept", done: false)
        reviewB.review.toggle("kept")
        reviewB.review.editNote("Keep this draft", in: .comment("kept"))
        reviewB.showing = true
        let scope = OCVisitorScope(artifactID: "art_shared", directory: "/fixture/alpha")
        let focus = OCVisitorFocus(id: "kept-comment", scope: scope, comment: nil)
        readerB.visitorFocus = focus
        readerB.visitorScope = scope

        fixture.app.closeArtifact(in: roomA)

        let presentationA = try #require(fixture.app.windowPresentation(in: roomA))
        #expect(presentationA.artifact == nil)
        #expect(presentationA.readerChat === first)
        #expect(first.composer.text == "An unsent draft in A")
        #expect(fixture.workspace.activeID == second.id)
        let readerChatB = try #require(fixture.app.windowPresentation(in: roomB)?.readerChat)
        #expect(readerChatB === second)

        let stillB = try #require(fixture.app.windowPresentation(in: roomB)?.artifact)
        #expect(stillB === readerB && stillB.id == readerB.id)
        #expect(stillB.reading === readingB && readingB.place.scroll == 420)
        #expect(stillB.visitorReview === reviewB)
        #expect(reviewB.showing && reviewB.review.detail == "kept" && reviewB.review.selected == ["kept"])
        #expect(reviewB.review.note(.comment("kept")) == "Keep this draft")
        #expect(stillB.visitorFocus == focus && stillB.visitorScope == scope)

        fixture.app.open(fixture.item, publication: fixture.publication, room: roomA, from: first)
        let reopenedA = try #require(fixture.app.windowPresentation(in: roomA)?.artifact)
        #expect(reopenedA.id != readerA.id && reopenedA.id != readerB.id)
        let reopenedReview = try #require(reopenedA.visitorReview)
        #expect(reopenedReview !== reviewB)
        #expect(fixture.app.windowPresentation(in: roomB)?.artifact === readerB)
    }

    @Test func closingOneSceneRemovesOnlyItsWindowAndKeepsTheOtherReading() throws {
        let fixture = try TwoWindowFixture()
        defer { fixture.finish() }
        let roomA = try #require(fixture.roomA)
        let roomB = try #require(fixture.roomB)
        let first = try #require(fixture.workspace.thread)
        fixture.app.open(fixture.item, publication: fixture.publication, room: roomA, from: first)
        fixture.workspace.select(fixture.secondSession)
        let second = try #require(fixture.workspace.thread)
        second.composer.text = "Keep B's draft"
        fixture.app.open(fixture.item, publication: fixture.publication, room: roomB, from: second)

        let readerB = try #require(fixture.app.windowPresentation(in: roomB)?.artifact)
        let readingB = try #require(readerB.reading)
        readingB.place.scroll = 310
        let reviewB = try #require(readerB.visitorReview)
        reviewB.review.open("north", done: false)
        reviewB.review.toggle("north")
        reviewB.review.editNote("Keep this note", in: .comment("north"))
        reviewB.showing = true

        fixture.app.sceneClosed(fixture.sceneA)

        #expect(fixture.app.windowRoom(in: fixture.sceneA) == nil)
        #expect(fixture.app.windowPresentation(in: roomA)?.artifact == nil)
        #expect(fixture.app.windowPresentation(in: roomA)?.readerChat == nil)
        let stillRoomB = try #require(fixture.app.windowRoom(in: fixture.sceneB))
        #expect(stillRoomB.sceneID == fixture.sceneB)
        let presentationB = try #require(fixture.app.windowPresentation(in: stillRoomB))
        #expect(presentationB.readerChat === second)
        let stillB = try #require(presentationB.artifact)
        #expect(stillB === readerB && stillB.id == readerB.id)
        #expect(stillB.reading === readingB && readingB.place.scroll == 310)
        #expect(stillB.visitorReview === reviewB)
        #expect(reviewB.showing && reviewB.review.selected == ["north"])
        #expect(reviewB.review.note(.comment("north")) == "Keep this note")
        #expect(second.composer.text == "Keep B's draft")
    }

    @Test func aReaderKeepsItsTaskChatWhenAnotherWindowChangesChannel() throws {
        let fixture = try TwoWindowFixture()
        defer { fixture.finish() }
        let room = try #require(fixture.roomA)
        let origin = try #require(fixture.workspace.thread)
        let task = try OCSession(raw: ["id": "ses_fixture_task", "parentID": .string(origin.id),
                                       "title": "Draft a task", "location": ["directory": "/fixture/alpha"]])
        fixture.workspace.openTask(.init(session: task, channel: origin.session, status: .idle, decision: nil), fromBoard: true)
        let taskChat = try #require(fixture.workspace.thread)
        #expect(taskChat.id == task.id)
        fixture.app.tab = .tasks
        fixture.app.open(fixture.item, room: room, from: taskChat)
        taskChat.composer.text = "Keep this task draft"

        fixture.workspace.select(fixture.secondSession)
        fixture.app.tab = .make
        #expect(fixture.workspace.activeID == fixture.secondSession.id)
        #expect(fixture.app.visibleTab(in: room) == .tasks)
        #expect(fixture.app.windowPresentation(in: room)?.readerChat === taskChat)
        #expect(fixture.workspace.openThread(origin.id) === origin)
        #expect(taskChat.composer.text == "Keep this task draft")

        fixture.app.closeArtifact(in: room)
        #expect(fixture.app.windowPresentation(in: room)?.readerChat === taskChat)
    }

    @Test func nextChannelMovesTheWindowThatReturnedFromAReader() throws {
        let fixture = try TwoWindowFixture()
        defer { fixture.finish() }
        let room = try #require(fixture.roomA)
        let first = try #require(fixture.workspace.thread)
        fixture.app.open(fixture.item, room: room, from: first)
        fixture.app.closeArtifact(in: room)
        #expect(fixture.app.windowPresentation(in: room)?.readerChat == nil)
        #expect(fixture.workspace.readerChat(in: fixture.sceneA) == nil)

        fixture.app.changeChannel(by: 1, in: fixture.sceneA)
        #expect(fixture.workspace.activeID == fixture.secondSession.id)
        #expect(fixture.app.windowPresentation(in: room)?.readerChat == nil)
    }

    @Test func closingARedundantReaderInOneWindowKeepsTheOthersHold() throws {
        let fixture = try TwoWindowFixture()
        defer { fixture.finish() }
        let roomA = try #require(fixture.roomA)
        let roomB = try #require(fixture.roomB)
        let first = try #require(fixture.workspace.thread)
        fixture.app.open(fixture.item, publication: fixture.publication, room: roomA, from: first)
        fixture.app.open(fixture.item, publication: fixture.publication, room: roomB, from: first)
        #expect(fixture.workspace.readerChat(in: fixture.sceneA) === first)
        #expect(fixture.workspace.readerChat(in: fixture.sceneB) === first)

        fixture.app.closeArtifact(in: roomA)
        #expect(fixture.app.windowPresentation(in: roomA)?.artifact == nil)
        #expect(fixture.app.windowPresentation(in: roomA)?.readerChat == nil)
        #expect(fixture.workspace.readerChat(in: fixture.sceneA) == nil)
        #expect(fixture.app.windowPresentation(in: roomB)?.artifact != nil)
        #expect(fixture.app.windowPresentation(in: roomB)?.readerChat === first)
        #expect(fixture.workspace.readerChat(in: fixture.sceneB) === first)

        fixture.app.closeArtifact(in: roomB)
        #expect(fixture.app.windowPresentation(in: roomB)?.readerChat == nil)
        #expect(fixture.workspace.readerChat(in: fixture.sceneB) == nil)
    }

    @Test func actionsWithoutAMeasuredSceneLeaveBothWindowsAlone() throws {
        let fixture = try TwoWindowFixture()
        defer { fixture.finish() }
        let roomA = try #require(fixture.roomA)
        let roomB = try #require(fixture.roomB)
        let first = try #require(fixture.workspace.thread)
        fixture.app.open(fixture.item, publication: fixture.publication, room: roomA, from: first)
        fixture.workspace.select(fixture.secondSession)
        let second = try #require(fixture.workspace.thread)
        fixture.app.open(fixture.item, publication: fixture.publication, room: roomB, from: second)

        let readerA = try #require(fixture.app.windowPresentation(in: roomA)?.artifact)
        let readerB = try #require(fixture.app.windowPresentation(in: roomB)?.artifact)
        let reviewA = try #require(readerA.visitorReview)
        reviewA.review.open("a", done: false)
        reviewA.review.editNote("Draft A", in: .comment("a"))
        let scope = OCVisitorScope(artifactID: "art_shared", directory: "/fixture/alpha")
        let focus = OCVisitorFocus(id: "a-comment", scope: scope, comment: nil)
        readerA.visitorFocus = focus
        readerA.visitorScope = scope
        let unmeasuredRoom = OCWindowRoom(hasSideRoom: true, hasPaneRoom: true, split: true)

        fixture.app.open(fixture.other, publication: fixture.publication, room: nil, from: first)
        fixture.app.open(fixture.other, room: unmeasuredRoom, from: second)
        fixture.app.closeArtifact(in: nil)
        fixture.app.closeArtifact(in: unmeasuredRoom)
        let missingScene = UUID()
        for place in OpenCodeApplication.Place.allCases {
            fixture.app.show(place, in: missingScene)
            #expect(fixture.app.tab == .chat)
        }
        fixture.app.sceneClosed(missingScene)

        let afterA = try #require(fixture.app.windowPresentation(in: roomA)?.artifact)
        let afterB = try #require(fixture.app.windowPresentation(in: roomB)?.artifact)
        #expect(afterA === readerA && afterB === readerB)
        #expect(afterA.item == fixture.item && afterB.item == fixture.item)
        #expect(afterA.originID == first.id && afterB.originID == second.id)
        #expect(afterA.visitorFocus == focus && afterA.visitorScope == scope)
        #expect(reviewA.review.detail == "a" && reviewA.review.note(.comment("a")) == "Draft A")
        #expect(fixture.app.windowRoom(in: fixture.sceneA)?.sceneID == fixture.sceneA)
        #expect(fixture.app.windowRoom(in: fixture.sceneB)?.sceneID == fixture.sceneB)
    }

    @Test func openingSnapshotsOnlyItsOwnAddressedCompactCardFrame() throws {
        let fixture = try TwoWindowFixture()
        defer { fixture.finish() }
        let compact = OCWindowRoom(hasSideRoom: false, hasPaneRoom: false, split: false)
        fixture.app.updateWindowRoom(compact, for: fixture.sceneA)
        fixture.app.updateWindowRoom(compact, for: fixture.sceneB)
        let roomA = try #require(fixture.roomA)
        let roomB = try #require(fixture.roomB)
        let presentationA = try #require(fixture.app.windowPresentation(in: roomA))
        let presentationB = try #require(fixture.app.windowPresentation(in: roomB))
        let artifact: OCArtifactItem
        switch fixture.item {
        case .artifact(let item): artifact = item
        default:
            Issue.record("Expected an artifact in the isolation fixture")
            return
        }
        let source = artifact.growSourceID

        let pageA = CGRect(x: 0, y: 0, width: 390, height: 844)
        let rowA = CGRect(x: 20, y: 120, width: 350, height: 76)
        let ownerA = UUID()
        presentationA.artifactFrames.rememberPage { pageA }
        presentationA.artifactFrames.rememberRow(source, owner: ownerA, frame: { rowA }, setMonitor: { _ in })
        let pageB = CGRect(x: 0, y: 0, width: 430, height: 932)
        let firstRowB = CGRect(x: 24, y: 210, width: 380, height: 84)
        let ownerB = UUID()
        presentationB.artifactFrames.rememberPage { pageB }
        presentationB.artifactFrames.rememberRow(source, owner: ownerB, frame: { firstRowB }, setMonitor: { _ in })

        let first = try #require(fixture.workspace.thread)
        fixture.app.open(fixture.item, publication: fixture.publication, room: roomA, from: first)
        let readerA = try #require(presentationA.artifact)
        let expectedA = try #require(OCGrowTransition.Place(row: rowA, page: pageA))
        let expectedB1 = try #require(OCGrowTransition.Place(row: firstRowB, page: pageB))
        #expect(readerA.growFrom == expectedA)
        #expect(readerA.growFrom != expectedB1)

        let secondRowB = CGRect(x: 24, y: 370, width: 380, height: 84)
        presentationB.artifactFrames.rememberRow(source, owner: ownerB, frame: { secondRowB }, setMonitor: { _ in })
        fixture.workspace.select(fixture.secondSession)
        let second = try #require(fixture.workspace.thread)
        fixture.app.open(fixture.item, publication: fixture.publication, room: roomB, from: second)
        let readerB = try #require(presentationB.artifact)
        let expectedB2 = try #require(OCGrowTransition.Place(row: secondRowB, page: pageB))
        #expect(readerB.growFrom == expectedB2)
        #expect(readerB.growFrom != expectedA && readerB.growFrom != expectedB1)
        #expect(readerA.growFrom == expectedA)

        fixture.app.closeArtifact(in: roomB)
        presentationB.artifactFrames.forgetRow(source, owner: ownerB)
        fixture.app.open(fixture.item, publication: fixture.publication, room: roomB, from: second)
        #expect(try #require(presentationB.artifact).growFrom == nil)

        fixture.app.closeArtifact(in: roomB)
        let offscreen = CGRect(x: 24, y: pageB.maxY + 20, width: 380, height: 84)
        presentationB.artifactFrames.rememberRow(source, owner: ownerB, frame: { offscreen }, setMonitor: { _ in })
        fixture.app.open(fixture.item, publication: fixture.publication, room: roomB, from: second)
        #expect(try #require(presentationB.artifact).growFrom == nil)

        fixture.app.closeArtifact(in: roomB)
        fixture.app.updateWindowRoom(OCWindowRoom(hasSideRoom: true, hasPaneRoom: true, split: true), for: fixture.sceneB)
        let wideRoomB = try #require(fixture.roomB)
        presentationB.artifactFrames.rememberRow(source, owner: ownerB, frame: { secondRowB }, setMonitor: { _ in })
        fixture.app.open(fixture.item, publication: fixture.publication, room: wideRoomB, from: second)
        #expect(try #require(presentationB.artifact).growFrom == nil)
    }
}

/// Two measured windows over one workspace with two real, ordinary leaf chats.
/// No SwiftUI scene is mounted here; only geometry is registered with the app.
@MainActor
private struct TwoWindowFixture {
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    let firstSession: OCSession
    let secondSession: OCSession
    let sceneA = UUID()
    let sceneB = UUID()
    let item: OCOpened
    let other: OCOpened
    let publication: OCValue

    init() throws {
        let api = try OCAPI(baseURL: URL(string: "https://fixture.invalid")!, token: "fixture-only",
                            transport: URLSession(configuration: .ephemeral))
        let workspace = OCWorkspace(api: api, profile: "fixture-" + UUID().uuidString)
        let selection = OCServerSelection(loadToken: { _ in nil }, transport: nil, defaults: nil)
        selection.learn.finish()
        let firstSession = try OCSession(raw: ["id": "ses_main", "title": "Main",
                                               "location": ["directory": "/fixture/alpha"]])
        let secondSession = try OCSession(raw: ["id": "ses_second", "title": "Second",
                                                "location": ["directory": "/fixture/beta"]])
        workspace.sessions = [firstSession, secondSession]
        workspace.select(firstSession)
        let item = OCOpened.artifact(OCArtifactItem(publication: "art_shared", linkTitle: "Shared page"))
        let other = OCOpened.artifact(OCArtifactItem(publication: "art_other", linkTitle: "Other page"))
        let publication: OCValue = ["id": "art_shared", "revision": "one"]

        self.app = OpenCodeApplication(server: selection)
        self.workspace = workspace
        self.firstSession = firstSession
        self.secondSession = secondSession
        self.item = item
        self.other = other
        self.publication = publication
        app.workspace = workspace
        app.tab = .chat
        app.updateWindowRoom(OCWindowRoom(hasSideRoom: true, hasPaneRoom: true, split: true), for: sceneA)
        app.updateWindowRoom(OCWindowRoom(hasSideRoom: true, hasPaneRoom: true, split: true), for: sceneB)
    }

    var roomA: OCWindowRoom? { app.windowRoom(in: sceneA) }
    var roomB: OCWindowRoom? { app.windowRoom(in: sceneB) }

    func finish() {
        app.sceneClosed(sceneA)
        app.sceneClosed(sceneB)
        workspace.deactivate()
        workspace.api.transport.retire()
        UserDefaults.standard.removeObject(forKey: "unbound.selected." + workspace.profile)
        for id in [firstSession.id, secondSession.id] {
            try? FileManager.default.removeItem(at: OCDraftFile.path(profile: workspace.profile, id: id))
        }
    }
}
