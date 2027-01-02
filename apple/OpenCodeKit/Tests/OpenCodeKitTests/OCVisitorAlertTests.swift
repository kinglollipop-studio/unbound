#if os(macOS)
import AppKit
#endif
import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import OpenCodeKit

private let publicKind = OCVisitorScope.Namespace.publicLinks
private let namedKind = OCVisitorScope.Namespace.namedLinks

private func message(_ namespace: OCVisitorScope.Namespace?, push: String = "1", session: String? = "ses_main",
                     kind: String? = nil) -> OCPushMessage {
    OCPushMessage(version: 2, type: "plugin", id: "unbound.alert:push:" + push, sessionID: session, directory: nil,
                  time: nil, ids: [], title: "Comment on Page · Main", body: "Dana: Can we move the date?", attention: false,
                  data: (kind ?? namespace.map { $0.rawValue + ".visitor.v1" }).map { ["kind": .string($0)] } ?? [:])
}

@Test func onlyAMarkedVisitorAlertIsRoutedToItsComment() throws {
    for namespace in [publicKind, namedKind] {
        let alert = try #require(OCVisitorAlert(message(namespace, push: "7")))
        #expect(alert.namespace == namespace && alert.pushID == "unbound.alert:push:7" && alert.sessionID == "ses_main")
    }
    #expect(OCVisitorAlert(message(nil)) == nil)
    #expect(OCVisitorAlert(message(nil, kind: "unbound.other.visitor.v1")) == nil)
    #expect(OCVisitorAlert(message(publicKind, session: nil)) == nil)
    #expect(OCVisitorAlert(message(publicKind, session: "")) == nil)
}

/// An app on one chat, paired with a fixture server that answers for one alert.
@MainActor private struct Tap {
    let app = OpenCodeApplication(server: OCServerSelection(), voiceShortcutLaunch: .init())
    let workspace: OCWorkspace
    let host: String

    init(_ mode: String, warm: Bool = true) throws {
        host = "\(mode).\(UUID().uuidString.lowercased()).invalid"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AlertServer.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://\(host)")), token: "alert-fixture",
                            transport: URLSession(configuration: config))
        workspace = OCWorkspace(api: api, profile: UUID().uuidString)
        workspace.isOnline = true
        app.workspace = workspace
        if warm {
            let other = try OCSession(raw: AlertServer.session("ses_cached", mode: mode) ?? [:])
            workspace.sessions = [other]
            workspace.select(other)
        }
    }

    func open(_ namespace: OCVisitorScope.Namespace = publicKind, push: String = "1",
              sceneID: UUID? = nil, patience: Duration = .seconds(8)) async throws -> Bool {
        let alert = try #require(OCVisitorAlert(message(namespace, push: push)))
        return await app.openVisitorAlert(alert, in: workspace, sceneID: sceneID, patience: patience)
    }

    /// Something the owner already has open when the tap arrives.
    func showArtifact(room: OCWindowRoom? = nil) {
        app.open(.artifact(OCArtifactItem(published: ["id": "art_other", "provider": "local", "visibility": "local",
                                                      "entry": "index.html", "title": "Other"], workspace: nil)!), room: room)
    }

    var presentation: OCWindowPresentation? { app.windowPresentation(in: nil) }
    var artifactPresentation: OCArtifactWindowPresentation? { presentation?.artifact }
    var artifactOpening: UUID? { artifactPresentation?.id }
    var artifactReading: OCArtifactReading? { artifactPresentation?.reading }
    var visitorFocus: OCVisitorFocus? { artifactPresentation?.visitorFocus }
    var visitorScope: OCVisitorScope? { artifactPresentation?.visitorScope }
    var visitorNotice: OCVisitorNotice? { presentation?.visitorNotice }

    var artifact: OCArtifactItem? {
        if case .artifact(let item)? = artifactPresentation?.item { item } else { nil }
    }

    /// Everything that could have written to the server.
    var posts: [String] { AlertServer.posts.withLock { $0[host] ?? [] } }
    var records: [AlertRecord] { AlertServer.records(for: host) }

    func finish() {
        for id in ["ses_main", "ses_cached", "ses_worker"] {
            try? FileManager.default.removeItem(at: OCDraftFile.path(profile: workspace.profile, id: id))
        }
        workspace.deactivate()
        UserDefaults.standard.removeObject(forKey: "unbound.selected." + workspace.profile)
    }

    var wroteDraft: Bool {
        ["ses_main", "ses_cached", "ses_worker"].contains {
            FileManager.default.fileExists(atPath: OCDraftFile.path(profile: workspace.profile, id: $0).path)
        }
    }
}

@Test(arguments: [publicKind, namedKind], [true, false]) @MainActor
func aTappedAlertOpensItsExactCommentInsideTheVerifiedMainChat(namespace: OCVisitorScope.Namespace, warm: Bool) async throws {
    let tap = try Tap("verified", warm: warm)
    defer { tap.finish() }

    #expect(try await tap.open(namespace, push: "1"))

    #expect(tap.workspace.activeID == "ses_main" && tap.app.tab == .chat)
    #expect(tap.artifact?.source == .published("art_local"))
    let first = try #require(tap.visitorFocus)
    #expect(first.scope == .init(artifactID: "art_local", directory: "/repos/app-worktree", namespace: namespace))
    #expect(first.comment?.id == "1" && first.comment?.text == "Can we move the date?")
    #expect(tap.visitorNotice == nil)

    #expect(try await tap.open(namespace, push: "2"))

    let second = try #require(tap.visitorFocus)
    #expect(second.comment?.id == "2" && second.comment?.text == "A second comment.")
    #expect(second.id != first.id && tap.artifact?.source == .published("art_local"))
    #expect(!tap.wroteDraft)
    #expect(tap.posts == Array(repeating: "/api/rpc/\(namespace.rawValue)/resolveVisitorAlert", count: 2))

    tap.app.closeArtifact()
    #expect(tap.workspace.activeID == "ses_main" && tap.app.tab == .chat && tap.artifactPresentation == nil)
}

@Test(arguments: ["verified", "deleted-no-comment"]) @MainActor
func anOlderVisitorAlertDoesNotCancelANewerVoiceTap(mode: String) async throws {
    let tap = try Tap(mode)
    defer { tap.finish() }

    // A notification tap is counted when received. Its lookup can wait for the server.
    tap.app.voiceShortcutLaunch.userNavigated()
    tap.app.voiceShortcutLaunch.submit(profile: tap.workspace.profile)
    let voiceTap = try #require(tap.app.voiceShortcutLaunch.pending)

    #expect(try await tap.open())

    #expect(tap.artifact?.source == .published("art_local"))
    #expect(tap.app.voiceShortcutLaunch.pending == voiceTap)

    tap.showArtifact()
    #expect(tap.app.voiceShortcutLaunch.pending == nil)
}

@Test(arguments: [publicKind, namedKind]) @MainActor
func aVisitorAlertForTheOpenArtifactKeepsItsViewIdentityAndReader(namespace: OCVisitorScope.Namespace) async throws {
    let tap = try Tap("verified")
    defer { tap.finish() }

    #expect(try await tap.open(namespace, push: "1"))
    let opening = try #require(tap.artifactOpening)
    let reading = try #require(tap.artifactReading)

    #expect(try await tap.open(namespace, push: "2"))

    #expect(tap.workspace.activeID == "ses_main" && tap.app.tab == .chat)
    #expect(tap.artifactOpening == opening)
    #expect(tap.artifactReading === reading)
    let focus = try #require(tap.visitorFocus)
    #expect(focus.comment?.id == "2" && focus.comment?.text == "A second comment.")
    #expect(tap.visitorScope == focus.scope)

    let fromChat = try #require(tap.artifact).shown(in: "ses_main")
    tap.app.closeArtifact()
    tap.app.open(.artifact(fromChat))
    let chatOpening = try #require(tap.artifactOpening)
    let chatReading = try #require(tap.artifactReading)
    #expect(try await tap.open(namespace, push: "2"))
    #expect(tap.artifactOpening == chatOpening)
    #expect(tap.artifactReading === chatReading)
    #expect(tap.visitorFocus?.comment?.id == "2")

    tap.showArtifact()
    let otherOpening = try #require(tap.artifactOpening)
    let otherReading = try #require(tap.artifactReading)
    #expect(otherOpening != chatOpening && otherReading !== chatReading)

    #expect(try await tap.open(namespace, push: "1"))
    #expect(tap.artifactOpening != otherOpening)
    #expect(tap.artifactReading !== otherReading)
    #expect(tap.artifact?.source == .published("art_local"))
    #expect(tap.visitorFocus?.comment?.id == "1")
}

// Only the server saying the artifact is gone counts as gone; anything else may work next time.
@Test(arguments: ["missing-artifact", "missing-artifact-no-comment", "unreachable-artifact", "slow-artifact",
                  "stalled-artifact", "foreign-artifact"]) @MainActor
func anArtifactThatCannotOpenShowsTheRetainedCommentOverTheMainChat(mode: String) async throws {
    let tap = try Tap(mode)
    defer { tap.finish() }

    let start = ContinuousClock.now

    #expect(try await tap.open(patience: .seconds(4)))

    #expect(ContinuousClock.now - start < .seconds(30))

    #expect(tap.workspace.activeID == "ses_main" && tap.app.tab == .chat)
    #expect(tap.artifactPresentation == nil && tap.visitorFocus == nil)
    #expect(tap.visitorNotice?.title == (mode.hasPrefix("missing-artifact")
        ? "This artifact is no longer available" : "This artifact couldn’t be loaded"))
    #expect(tap.visitorNotice?.message == (mode.hasSuffix("no-comment") ? nil : "Dana: Can we move the date?"))
    #expect(!tap.wroteDraft && tap.posts.count == 1)
}

@Test @MainActor func aCommentThatCannotBeReadStillOpensItsArtifact() async throws {
    let tap = try Tap("no-comment")
    defer { tap.finish() }

    #expect(try await tap.open())

    #expect(tap.workspace.activeID == "ses_main" && tap.artifact?.source == .published("art_local"))
    let focus = try #require(tap.visitorFocus)
    #expect(focus.comment == nil)
}

@Test(arguments: [OCVisitorScope.Namespace.publicLinks, .namedLinks]) @MainActor
func aVerifiedDeletedAlertOpensItsArtifactWithoutCommentFocusOrNotice(namespace: OCVisitorScope.Namespace) async throws {
    let tap = try Tap("deleted-no-comment")
    defer { tap.finish() }

    #expect(try await tap.open(namespace))
    #expect(tap.workspace.activeID == "ses_main" && tap.artifact?.source == .published("art_local"))
    #expect(tap.visitorFocus == nil && tap.visitorNotice == nil && !tap.wroteDraft)
}

@Test(arguments: ["unverified", "wrong-push", "wrong-chat", "no-source", "unrelated-author", "old-server",
                  "plugin-problem"]) @MainActor
func aFailedLookupOpensTheAlertsOwnMainChatAndSaysSo(mode: String) async throws {
    let tap = try Tap(mode)
    defer { tap.finish() }

    #expect(try await tap.open())

    #expect(tap.workspace.activeID == "ses_main" && tap.app.tab == .chat)
    #expect(tap.artifactPresentation == nil && tap.visitorFocus == nil && !tap.wroteDraft)
    #expect(tap.visitorNotice?.title == "Couldn’t open this comment")
    #expect(tap.visitorNotice?.message == "OpenCode couldn’t load it.")
}

@Test(arguments: ["archived-main", "child-destination", "missing-destination-chat",
                  "archived-main-unverified"]) @MainActor
func anAlertWhoseChatIsNotAnOpenMainChatOpensNothing(mode: String) async throws {
    let tap = try Tap(mode)
    defer { tap.finish() }

    #expect(try await tap.open())

    #expect(tap.workspace.activeID == "ses_cached")
    #expect(tap.artifactPresentation == nil && tap.visitorFocus == nil && !tap.wroteDraft)
    #expect(tap.visitorNotice?.title == "Couldn’t open this comment")
    #expect(tap.visitorNotice?.message == "OpenCode couldn’t verify its main chat.")
}

// With the reader inline, a native notice stays with the addressed window and does not close the compact reader.
@Test(arguments: ["unverified", "archived-main", "missing-artifact"]) @MainActor
func theMessageKeepsTheCompactArtifactAndShowsItsNoticeThere(mode: String) async throws {
    let tap = try Tap(mode)
    defer { tap.finish() }
    let compact = UUID(), sibling = UUID()
    tap.app.updateWindowRoom(.init(), for: compact)
    tap.app.updateWindowRoom(.init(hasSideRoom: true), for: sibling)
    let compactRoom = tap.app.windowRoom(in: compact)
    let siblingRoom = tap.app.windowRoom(in: sibling)
    tap.showArtifact(room: compactRoom)
    let reader = try #require(tap.app.windowPresentation(in: compactRoom)?.artifact)

    #expect(try await tap.open(sceneID: compact))

    #expect(tap.app.windowPresentation(in: compactRoom)?.artifact === reader)
    #expect(tap.app.windowPresentation(in: compactRoom)?.visitorNotice != nil)
    #expect(tap.app.windowPresentation(in: siblingRoom)?.visitorNotice == nil)
    #expect(tap.app.windowPresentation(in: siblingRoom)?.artifact == nil)
}

@Test @MainActor func anArtifactBesideTheChatStaysWhenNothingElseOpens() async throws {
    let tap = try Tap("archived-main")
    defer { tap.finish() }
    let wideWindow = UUID(), compactWindow = UUID()
    tap.app.updateWindowRoom(.init(hasSideRoom: true), for: wideWindow)
    tap.app.updateWindowRoom(.init(), for: compactWindow)
    let wideRoom = tap.app.windowRoom(in: wideWindow)
    let compactRoom = tap.app.windowRoom(in: compactWindow)
    tap.showArtifact(room: wideRoom)
    let reader = try #require(tap.app.windowPresentation(in: wideRoom)?.artifact)

    #expect(try await tap.open(sceneID: wideWindow))

    #expect(tap.app.windowPresentation(in: wideRoom)?.artifact === reader)
    #expect(tap.app.windowPresentation(in: wideRoom)?.visitorNotice != nil)
    #expect(tap.app.windowPresentation(in: compactRoom)?.visitorNotice == nil)
}

// Workers get archived all the time; only the chat the alert opens has to be open.
@Test @MainActor func anArchivedWorkerStillOpensItsCommentInTheMainChat() async throws {
    let tap = try Tap("archived-author")
    defer { tap.finish() }

    #expect(try await tap.open())

    #expect(tap.workspace.activeID == "ses_main" && tap.artifact?.source == .published("art_local"))
    #expect(tap.visitorNotice == nil)
}

// A lookup that fails or takes too long still leaves the alert's own chat to open.
@Test(arguments: ["server-error", "lost-lookup", "stalled-lookup"]) @MainActor
func anUnansweredLookupOpensTheAlertsOwnMainChat(mode: String) async throws {
    let tap = try Tap(mode)
    defer { tap.finish() }

    let start = ContinuousClock.now

    #expect(try await tap.open(patience: .seconds(4)))

    #expect(ContinuousClock.now - start < .seconds(30))

    #expect(tap.workspace.activeID == "ses_main" && tap.app.tab == .chat && tap.artifactPresentation == nil)
    #expect(tap.visitorNotice?.message == "OpenCode couldn’t load it.")
    #expect(tap.workspace.error == nil && !tap.wroteDraft)
}

@Test(arguments: ["unreachable-server", "no-connection", "silent-server"]) @MainActor
func anAlertStaysPendingWhenItsChatCannotBeReachedEither(mode: String) async throws {
    let tap = try Tap(mode)
    defer { tap.finish() }

    let start = ContinuousClock.now

    #expect(try await !tap.open(patience: .seconds(4)))

    #expect(ContinuousClock.now - start < .seconds(30))

    #expect(tap.workspace.activeID == "ses_cached" && tap.workspace.error != nil)
    #expect(tap.visitorNotice == nil)
}

@Test @MainActor func aCancelledLookupKeepsTheAlertAndShowsNothing() async throws {
    let tap = try Tap("stalled-lookup")
    defer { tap.finish() }
    let alert = try #require(OCVisitorAlert(message(publicKind)))
    let opening = Task { await tap.app.openVisitorAlert(alert, in: tap.workspace) }
    let deadline = ContinuousClock.now + .seconds(10)
    while tap.posts.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(!tap.posts.isEmpty)
    opening.cancel()

    #expect(await !opening.value)
    #expect(tap.workspace.activeID == "ses_cached" && tap.workspace.error == nil && tap.visitorNotice == nil)
}

@Test @MainActor func anOfflineAlertStaysPendingForLater() async throws {
    let offline = try Tap("verified")
    defer { offline.finish() }
    offline.workspace.isOnline = false
    #expect(try await !offline.open())
    #expect(offline.workspace.activeID == "ses_cached" && offline.posts.isEmpty)
}

@Test @MainActor func aChatChosenWhileTheAlertLoadsIsNotReplaced() async throws {
    let tap = try Tap("held")
    defer { tap.finish() }
    let alert = try #require(OCVisitorAlert(message(publicKind)))
    let opening = Task { await tap.app.openVisitorAlert(alert, in: tap.workspace) }
    let deadline = ContinuousClock.now + .seconds(10)
    while tap.posts.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(!tap.posts.isEmpty)
    tap.workspace.select(try OCSession(raw: AlertServer.session("ses_other", mode: "held") ?? [:]))
    AlertServer.release.signal()

    #expect(await opening.value)
    #expect(tap.workspace.activeID == "ses_other" && tap.artifactPresentation == nil)
}

@Test @MainActor func theAlertsCommentStaysListedUntilItsPageLoads() async throws {
    let tap = try Tap("verified")
    defer { tap.finish() }
    let client = OCVisitorCommentsAPI(api: tap.workspace.api,
                                      scope: .init(artifactID: "art_local", directory: "/repos/app-worktree"))
    let later = OCVisitorComment(id: "9", publicationID: "art_public", version: nil, release: AlertServer.releaseID,
                                 entry: "index.html", author: "Dana", text: "A later page.",
                                 createdAt: "2026-12-27T20:00:00Z", anchor: nil)
    let inbox = OCVisitorInbox()
    inbox.retain(later, using: client)
    await inbox.refresh(client)
    #expect(inbox.comments.map(\.id) == ["1"])
    #expect(inbox.listed.map(\.id) == ["1", "9"])

    let loaded = try #require(inbox.comments.first)
    inbox.retain(loaded, using: client)
    await inbox.refresh(client)
    #expect(inbox.listed.map(\.id) == ["1"])

    inbox.retain(later, using: client)
    await inbox.refresh(client.scoped(to: namedKind))
    #expect(!inbox.listed.contains { $0.id == "9" })
}

#if os(macOS)
/// The second comment isn't on the first page the list returns.
@Test @MainActor func theOpenedArtifactShowsTheAlertsCommentInTheExistingReviewPanel() async throws {
    let tap = try Tap("verified")
    defer { tap.finish() }
    #expect(try await tap.open(push: "2"))
    let opening = try #require(tap.artifactPresentation)
    let size = CGSize(width: 1000, height: 700)
    let host = NSHostingView(rootView: OCOpenedItem(app: tap.app, workspace: tap.workspace, opening: opening, beside: true)
        .frame(width: size.width, height: size.height))
    let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -6_000, y: 0), size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderFrontRegardless() // The fixture stays offscreen and never becomes the key window.
    defer { window.close() }

    // Selectable text is a native text view, and its value may be attributed.
    func shows(_ value: Any, _ target: String) -> Bool {
        let element = value as AnyObject
        if element.accessibilityLabel?() == target || (value as? NSTextView)?.string == target
            || (value as? NSTextField)?.stringValue == target { return true }
        let selector = NSSelectorFromString("accessibilityValue")
        if let object = element as? NSObject, object.responds(to: selector) {
            let found = object.perform(selector)?.takeUnretainedValue()
            if (found as? String) == target || (found as? NSAttributedString)?.string == target { return true }
        }
        return ((element.accessibilityChildren?() ?? nil) ?? []).contains { shows($0, target) }
            || ((value as? NSView)?.subviews ?? []).contains { shows($0, target) }
    }
    let deadline = ContinuousClock.now + .seconds(10)
    while !shows(host, "A second comment."), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }

    #expect(shows(host, "A second comment."))
    #expect(!shows(host, "Can we move the date?"))
    #expect(tap.visitorFocus == nil)
}
#endif

private struct AlertRecord: Sendable {
    let id: UUID
    let path: String
    let method: String
    let started: Date
    var ended: Date?
}

private func alertsOverlap(_ one: AlertRecord, _ two: AlertRecord) -> Bool {
    let oneEnd = (one.ended ?? Date()).timeIntervalSince1970
    let twoEnd = (two.ended ?? Date()).timeIntervalSince1970
    return min(oneEnd, twoEnd) - max(one.started.timeIntervalSince1970, two.started.timeIntervalSince1970) > 0.08
}

@Test @MainActor func aTappedAlertVerifiesAndFetchesItsPageAtTheSameTime() async throws {
    let tap = try Tap("delayed")
    defer { tap.finish() }

    #expect(try await tap.open(patience: .seconds(8)))

    let records = tap.records
    #expect(records.filter { $0.method == "GET" && $0.path == "/api/session/ses_main" }.count == 1)
    let resolve = try #require(records.first { $0.path.hasSuffix("/resolveVisitorAlert") })
    let location = try #require(records.first { $0.path == "/api/location" })
    #expect(alertsOverlap(resolve, location), "verification location does not wait for the RPC lookup")
    let artifact = try #require(records.first { $0.path == "/api/experimental/artifacts/art_local" })
    let worker = try #require(records.first { $0.path == "/api/session/ses_worker" })
    #expect(alertsOverlap(artifact, worker), "the page record downloads while the main chat is verified")
    #expect(tap.artifact?.source == .published("art_local"))
}

@Test @MainActor func theAlertCommentIsCheckedAfterItsListLoads() async throws {
    let tap = try Tap("delayed-inbox")
    defer { tap.finish() }
    let client = OCVisitorCommentsAPI(api: tap.workspace.api,
                                      scope: .init(artifactID: "art_local", directory: "/repos/app-worktree"))
    let retained = OCVisitorComment(id: "1", publicationID: "art_public", version: nil, release: AlertServer.releaseID,
                                    entry: "index.html", author: "Dana", text: "Can we move the date?",
                                    createdAt: "2026-12-27T20:00:00Z", anchor: nil)
    let inbox = OCVisitorInbox()
    inbox.retain(retained, using: client)
    await inbox.refresh(client)

    let list = try #require(tap.records.first { $0.path.hasSuffix("/listVisitorComments") })
    let exact = try #require(tap.records.first { $0.path.hasSuffix("/readVisitorComment") })
    let listFinished = try #require(list.ended)
    #expect(listFinished <= exact.started, "the exact read must not replace the list with an older snapshot")
    #expect(inbox.listed.contains { $0.id == "1" })
}

#if os(macOS)
private func alertViewShows(_ value: Any, _ target: String) -> Bool {
    let element = value as AnyObject
    if element.accessibilityLabel?() == target || (value as? NSTextView)?.string == target
        || (value as? NSTextField)?.stringValue == target { return true }
    let selector = NSSelectorFromString("accessibilityValue")
    if let object = element as? NSObject, object.responds(to: selector) {
        let found = object.perform(selector)?.takeUnretainedValue()
        if (found as? String) == target || (found as? NSAttributedString)?.string == target { return true }
    }
    return ((element.accessibilityChildren?() ?? nil) ?? []).contains { alertViewShows($0, target) }
        || ((value as? NSView)?.subviews ?? []).contains { alertViewShows($0, target) }
}

@Test @MainActor func theOpenedAlertArtifactReusesItsCheckedPublication() async throws {
    let tap = try Tap("verified")
    defer { tap.finish() }
    #expect(try await tap.open(push: "1"))
    let opening = try #require(tap.artifactPresentation)
    let size = CGSize(width: 1000, height: 700)
    let host = NSHostingView(rootView: OCOpenedItem(app: tap.app, workspace: tap.workspace, opening: opening, beside: true)
        .frame(width: size.width, height: size.height))
    let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -6_000, y: 0), size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderFrontRegardless()
    defer { window.close() }
    let deadline = ContinuousClock.now + .seconds(10)
    while !alertViewShows(host, "Can we move the date?"), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(alertViewShows(host, "Can we move the date?"))
    let fetches = tap.records.filter { $0.method == "GET" && $0.path == "/api/experimental/artifacts/art_local" }
    #expect(fetches.count == 1, "the preview and visitor inbox use the publication record already checked for the tap")
}

private struct AlertArtifactHost: View {
    let app: OpenCodeApplication
    let workspace: OCWorkspace

    var body: some View {
        if let opening = app.windowPresentation(in: nil)?.artifact {
            OCOpenedItem(app: app, workspace: workspace, opening: opening, beside: true)
                .id(opening.id)
        }
    }
}

@Test @MainActor func aRestoredAlertForTheSameArtifactKeepsTheReviewSheetAndDraft() async throws {
    let tap = try Tap("verified")
    defer { tap.finish() }
    #expect(try await tap.open(push: "1"))
    let opening = try #require(tap.artifactOpening)
    let reading = try #require(tap.artifactReading)
    let artifact = try #require(tap.artifact)
    let dictationKey = OCVisitorReview.DictationKey(profile: tap.workspace.profile, artifact: artifact.pinID)
    let review = OCVisitorReview()
    OCUnsent.keep(review, for: dictationKey)
    defer { OCUnsent.keep(nil as OCVisitorReview?, for: dictationKey) }

    let size = CGSize(width: 1000, height: 700)
    let host = NSHostingView(rootView: AlertArtifactHost(app: tap.app, workspace: tap.workspace)
        .frame(width: size.width, height: size.height))
    let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -6_000, y: 0), size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderFrontRegardless()
    defer { window.close() }

    let firstDeadline = ContinuousClock.now + .seconds(10)
    while (!alertViewShows(host, "Can we move the date?") || review.detail == nil || tap.visitorFocus != nil),
          ContinuousClock.now < firstDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(alertViewShows(host, "Can we move the date?"))
    let firstComment = try #require(review.detail)
    // Clear the unsent cache so a recreated OCVisitorFeedback cannot recover this review instance.
    OCUnsent.keep(nil as OCVisitorReview?, for: dictationKey)

    review.editNote("Keep this draft", in: .comment(firstComment))
    let draftDeadline = ContinuousClock.now + .seconds(5)
    while !alertViewShows(host, "Keep this draft"), ContinuousClock.now < draftDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(alertViewShows(host, "Keep this draft"))

    #expect(try await tap.open(push: "2"))
    #expect(tap.artifactOpening == opening)
    #expect(tap.artifactReading === reading)
    let secondDeadline = ContinuousClock.now + .seconds(10)
    while (!alertViewShows(host, "A second comment.") || tap.visitorFocus != nil),
          ContinuousClock.now < secondDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(alertViewShows(host, "A second comment."))
    #expect(tap.visitorFocus == nil)
    #expect(review.detail != firstComment)
    #expect(review.notes[firstComment] == "Keep this draft")

    #expect(try await tap.open(push: "1"))
    #expect(tap.artifactOpening == opening)
    #expect(tap.artifactReading === reading)
    let restoredDeadline = ContinuousClock.now + .seconds(10)
    while (!alertViewShows(host, "Can we move the date?") || tap.visitorFocus != nil),
          ContinuousClock.now < restoredDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(alertViewShows(host, "Can we move the date?"))
    #expect(tap.visitorFocus == nil)
    #expect(review.detail == firstComment)
    let keptDraftDeadline = ContinuousClock.now + .seconds(2)
    while !alertViewShows(host, "Keep this draft"), ContinuousClock.now < keptDraftDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(alertViewShows(host, "Keep this draft"))
}
#endif

private final class AlertServer: URLProtocol {
    static let posts = Mutex([String: [String]]())
    static let logs = Mutex([String: [AlertRecord]]())
    static let release = DispatchSemaphore(value: 0)
    static let releaseID = "5ccf5366-a866-44c3-bbf7-19fc25981872"
    static let generation = "2b24a51b-9a29-42f4-91a2-5e3368f51565"
    private static let main = "/unbound/main"
    private static let worktree = "/repos/app-worktree"
    private let lock = NSLock()
    private var logKey: String?
    private var logID: UUID?
    private var finished = false

    static func records(for host: String) -> [AlertRecord] {
        logs.withLock { $0[host] ?? [] }
    }

    static func session(_ id: String, mode: String) -> OCValue? {
        let folder = id == "ses_worker" ? worktree : main
        var row: OCValue = ["id": .string(id), "projectID": .string(folder == main ? "plain-project" : "git-project"),
                            "location": ["directory": .string(folder)]]
        switch id {
        case "ses_main":
            if mode == "missing-destination-chat" { return nil }
            if mode == "child-destination" { row["parentID"] = "ses_other" }
            if mode.hasPrefix("archived-main") { row["time"]["archived"] = 1798400000000 }
        case "ses_worker":
            row["parentID"] = mode == "unrelated-author" ? "ses_other" : "ses_main"
            if mode == "archived-author" { row["time"]["archived"] = 1798400000000 }
        case "ses_cached", "ses_other": break
        default: return nil
        }
        return row
    }

    private static func comment(_ id: String, named: Bool) -> OCValue {
        var row: OCValue = ["id": .string(id), "publicationID": .string(named ? generation : "art_public"),
                            "release": .string(releaseID), "entry": "index.html", "version": 5,
                            "author": named ? "Dana@example.invalid" : "Dana",
                            "text": .string(id == "1" ? "Can we move the date?" : "A second comment."),
                            "createdAt": "2026-12-27T20:00:00Z", "state": "open"]
        if named { row["verifiedEmail"] = row["author"] }
        return row
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {
        lock.lock()
        let pending = !finished
        finished = true
        lock.unlock()
        if pending { client?.urlProtocol(self, didFailWithError: URLError(.cancelled)) }
    }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return send(404, [:]) }
        let mode = String(host.prefix { $0 != "." })
        let token = UUID()
        lock.withLock {
            logKey = host
            logID = token
        }
        AlertServer.logs.withLock { records in
            records[host, default: []].append(.init(id: token, path: url.path, method: request.httpMethod ?? "GET",
                                                    started: Date(), ended: nil))
        }
        if mode == "delayed" || mode == "delayed-inbox" {
            let latency = mode == "delayed-inbox" ? 0.25 : 0.2
            nonisolated(unsafe) let server = self
            DispatchQueue.global().asyncAfter(deadline: .now() + latency) {
                server.respond(mode: mode, host: host, url: url)
            }
            return
        }
        respond(mode: mode, host: host, url: url)
    }

    private func respond(mode: String, host: String, url: URL) {
        if mode == "silent-server" { return }
        if mode == "unreachable-server" { return send(503, [:]) }
        if mode == "no-connection" {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let directory = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "location[directory]" }?.value
        if request.httpMethod == "GET" {
            if url.path.hasPrefix("/api/session/"), let row = Self.session(url.lastPathComponent, mode: mode) {
                return send(200, ["data": row])
            }
            if url.path == "/api/location", let directory {
                return send(200, ["directory": .string(directory),
                                  "project": ["id": .string(directory == Self.main ? "plain-project" : "git-project")]])
            }
            if url.path == "/api/experimental/artifacts/art_local" {
                if mode.hasPrefix("missing-artifact") { return send(404, ["_tag": "ArtifactNotFoundError"]) }
                if mode == "unreachable-artifact" { return send(503, [:]) }
                if mode == "stalled-artifact" { return }
                if mode == "slow-artifact" {
                    client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                    return
                }
                let info: OCValue = ["id": "art_local", "provider": "local",
                                     "visibility": mode == "foreign-artifact" ? "private" : "local",
                                     "entry": "index.html", "title": "Page", "sessionID": "ses_worker"]
                return send(200, ["location": ["directory": .string(Self.worktree)], "data": ["info": info]])
            }
            return send(404, [:])
        }
        Self.posts.withLock { $0[host, default: []].append(url.path) }
        if url.lastPathComponent == "listVisitorComments" {
            return send(200, ["output": ["comments": [Self.comment("1", named: false)], "nextCursor": "1"]])
        }
        if url.lastPathComponent == "namedLinkComments" { return send(200, ["output": ["comments": []]]) }
        if url.lastPathComponent == "readVisitorComment" {
            if mode == "delayed-inbox" {
                let bytes = request.httpBody ?? request.httpBodyStream.flatMap(Self.read)
                let decoded = bytes.flatMap { try? JSONDecoder().decode(OCValue.self, from: $0) }
                let id = decoded?["input"]["commentID"].string ?? "1"
                return send(200, ["output": ["status": "current", "comment": Self.comment(id, named: false)]])
            }
            return send(400, ["_tag": "RpcError", "type": "rpc.method_not_found"])
        }
        let named = url.path == "/api/rpc/unbound.named-links/resolveVisitorAlert"
        guard named || url.path == "/api/rpc/unbound.public-links/resolveVisitorAlert", directory == Self.main,
              let bytes = request.httpBody ?? request.httpBodyStream.flatMap(Self.read),
              let input = try? JSONDecoder().decode(OCValue.self, from: bytes)["input"],
              let pushID = input["pushID"].string, input["sessionID"] == "ses_main", input.object.count == 2 else {
            return send(403, [:])
        }
        if mode == "server-error" { return send(503, [:]) }
        if mode == "stalled-lookup" { return }
        if mode == "lost-lookup" {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        if mode == "old-server" { return send(400, ["_tag": "RpcError", "type": "rpc.unavailable"]) }
        if mode == "unverified" || mode.hasSuffix("-unverified") { return send(200, ["output": [:]]) }
        if mode == "plugin-problem" { return send(200, ["output": ["problem": "Couldn’t load private feedback."]]) }
        var output: OCValue = ["pushID": .string(mode == "wrong-push" ? pushID + "0" : pushID),
                               "sessionID": mode == "wrong-chat" ? "ses_other" : "ses_main", "artifactID": "art_local",
                               "directory": .string(Self.worktree), "sourceSessionID": "ses_worker",
                               "comment": Self.comment(String(pushID.suffix(1)), named: named)]
        if mode == "no-source" { output["sourceSessionID"] = .null }
        if mode.hasSuffix("no-comment") { output["comment"] = .null }
        if mode == "deleted-no-comment" { output["commentDeleted"] = true }
        if mode == "held" {
            // Off the URL loading thread, which other requests share.
            let answer = output
            nonisolated(unsafe) let server = self
            DispatchQueue.global().async {
                Self.release.wait()
                server.send(200, ["output": answer])
            }
            return
        }
        send(200, ["output": output])
    }

    private static func read(_ stream: InputStream) -> Data? {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { return data }
            data.append(buffer, count: count)
        }
    }

    private func finishLog() {
        let now = Date()
        lock.lock()
        defer { lock.unlock() }
        guard let key = logKey, let id = logID else { return }
        AlertServer.logs.withLock { records in
            if let index = records[key]?.lastIndex(where: { $0.id == id }) {
                records[key]?[index].ended = now
            }
        }
    }

    private func send(_ status: Int, _ body: OCValue) {
        lock.lock()
        finished = true
        lock.unlock()
        finishLog()
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]),
              let data = try? JSONEncoder().encode(body) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
