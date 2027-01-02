import Foundation
import Testing
#if os(macOS)
import AppKit
import SwiftUI
#endif
@testable import OpenCodeKit

struct OCReadAcknowledgementTests {
    private func chat(_ id: String, idle: Int, viewed: Int = 10, marked: Bool = false) throws -> OCSession {
        var metadata: OCValue = [:]
        if marked { metadata["unbound.unread"] = .number(Decimal(idle)) }
        // Stock does not change time.updated when a viewed event is projected.
        return try OCSession(raw: ["id": .string(id), "title": "Fixture", "outcome": "succeeded",
                                   "metadata": metadata, "time": ["created": 1, "updated": 40,
                                                                 "idle": .number(Decimal(idle)), "viewed": .number(Decimal(viewed))]])
    }

    private func child(_ id: String, of parent: OCSession) throws -> OCSession {
        var raw = try chat(id, idle: 20).raw
        raw["parentID"] = .string(parent.id)
        return try OCSession(raw: raw)
    }

    private func receipt(_ id: String, through idle: Int) -> OCValue {
        ["id": "evt_view_fixture", "type": "session.viewed", "created": 50,
         "data": ["sessionID": .string(id), "idle": .number(Decimal(idle))],
         "durable": ["aggregateID": .string(id), "seq": 12, "version": 1]]
    }

    @MainActor private func fixture(_ check: (OCWorkspace) throws -> Void) throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OCReadAcknowledgementNoNetwork.self]
        let transport = URLSession(configuration: config)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "https://read-fixture.invalid")), token: "fixture", transport: transport)
        let profile = UUID().uuidString
        let workspace = OCWorkspace(api: api, profile: profile)
        defer {
            workspace.deactivate()
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
        }
        workspace.isOnline = true
        try check(workspace)
    }

    @MainActor private func viewed(_ id: String, in workspace: OCWorkspace) -> Int? {
        workspace.sessions.first(where: { $0.id == id })?.raw["time"]["viewed"].int
    }

    @Test @MainActor func durableViewClearsOnlyItsOwnAutomaticDotAndSurvivesAStaleSessionSnapshot() throws {
        try fixture { workspace in
            let opened = try chat("ses_opened", idle: 20)
            let sibling = try chat("ses_sibling", idle: 20)
            workspace.sessions = [opened, sibling]
            workspace.selected = opened
            let thread = OCThread(client: workspace.client, session: opened, profile: workspace.profile)
            workspace.thread = thread

            workspace.acceptEvent(receipt(opened.id, through: 20))
            #expect(viewed(opened.id, in: workspace) == 20)
            #expect(workspace.selected?.raw["time"]["viewed"].int == 20)
            #expect(thread.session.raw["time"]["viewed"].int == 20)
            #expect(viewed(sibling.id, in: workspace) == 10)

            workspace.acceptSession(opened)
            workspace.selected = sibling
            let shown = try #require(workspace.sessions.first(where: { $0.id == opened.id }))
            #expect(viewed(opened.id, in: workspace) == 20)
            #expect(!workspace.hasUnreadWork(in: shown), "The read dot must not return when leaving the channel.")
        }
    }

    @Test @MainActor func aReceiptInFlightCannotReadANewerReplyOrClearManualUnreadOrAttention() throws {
        try fixture { workspace in
            let newer = try chat("ses_newer", idle: 30, marked: true)
            let sibling = try chat("ses_sibling", idle: 20)
            workspace.sessions = [newer, sibling]
            let thread = OCThread(client: workspace.client, session: newer, profile: workspace.profile)
            workspace.thread = thread
            thread.permissions = [["id": "per_fixture", "sessionID": "ses_newer"]]
            thread.forms = [["id": "form_fixture", "sessionID": "ses_newer"]]

            workspace.acceptEvent(receipt(newer.id, through: 20))
            let shown = try #require(workspace.sessions.first(where: { $0.id == newer.id }))
            #expect(viewed(newer.id, in: workspace) == 20)
            #expect(shown.hasNewReply)
            #expect(shown.isMarkedUnread)
            #expect(workspace.attentionCount(for: shown) == 1)
            #expect(viewed(sibling.id, in: workspace) == 10)
        }
    }

    @Test @MainActor func anOlderEqualVersionSummaryCannotHideANewerTerminal() throws {
        try fixture { workspace in
            let before = try chat("ses_opened", idle: 20)
            let newer = try chat("ses_opened", idle: 30)
            workspace.sessions = [newer]
            workspace.selected = newer

            workspace.acceptEvent(receipt(newer.id, through: 20))
            workspace.acceptSession(before)

            let current = try #require(workspace.sessions.first)
            #expect(current.raw["time"]["idle"].int == 30)
            #expect(current.raw["time"]["viewed"].int == 20)
            #expect(current.hasNewReply)
            #expect(workspace.selected == current)
        }
    }

    @Test @MainActor func openingAChatReadsItOnceItsHistoryIsThere() throws {
        try fixture { workspace in
            let opened = try chat("ses_opened", idle: 20)
            let thread = OCThread(client: workspace.client, session: opened, profile: workspace.profile)
            workspace.selected = opened
            workspace.thread = thread
            #expect(OCViewedReply.Observation(workspace: workspace, thread: thread) == nil)
            thread.loaded = true
            thread.connected = true
            #expect(OCViewedReply.Observation(workspace: workspace, thread: thread)?.idle == 20)
            thread.active = [opened.id]
            #expect(OCViewedReply.Observation(workspace: workspace, thread: thread) == nil)
        }
    }

    @Test @MainActor func aRealListRefreshRetainsTheReceiptButKeepsANewerReplyUnread() async throws {
        try await withListFixture(host: "stale.read-fixture.invalid") { workspace in
            let opened = try chat("ses_opened", idle: 20)
            workspace.sessions = [opened]
            workspace.selected = opened

            _ = try await workspace.api.send("POST", "/api/session/ses_opened/view", body: ["idle": 20])
            #expect(viewed(opened.id, in: workspace) == 10, "No Content does not prove the server projected the read.")
            workspace.acceptEvent(receipt(opened.id, through: 20))
            await workspace.refresh()

            let shown = try #require(workspace.sessions.first(where: { $0.id == opened.id }))
            #expect(shown.raw["time"]["idle"].int == 30)
            #expect(viewed(opened.id, in: workspace) == 20, "The list's older viewed value must not erase the receipt.")
            #expect(shown.hasNewReply)
        }
    }

    @Test @MainActor func aFreshServerSnapshotAfterDisconnectCanHaveALowerViewedWatermark() async throws {
        try await withListFixture(host: "reset.read-fixture.invalid") { workspace in
            let opened = try chat("ses_opened", idle: 20)
            workspace.sessions = [opened]
            workspace.selected = opened
            workspace.acceptEvent(receipt(opened.id, through: 20))
            #expect(viewed(opened.id, in: workspace) == 20)

            workspace.markDisconnected()
            await workspace.refresh()
            let restored = try #require(workspace.sessions.first(where: { $0.id == opened.id }))

            #expect(restored.raw["time"]["idle"].int == 15)
            #expect(viewed(opened.id, in: workspace) == 5)
            #expect(workspace.selected?.raw["time"]["viewed"].int == 5)
            #expect(restored.hasNewReply, "Don't carry old-connection receipts into a restored server.")
        }
    }

    @Test @MainActor func selectingAnotherCachedChatBeforeReconnectDoesNotKeepItsOldState() async throws {
        try await withListFixture(host: "reset.read-fixture.invalid") { workspace in
            let a = try chat("ses_a", idle: 20)
            let b = try chat("ses_opened", idle: 20, viewed: 19)
            workspace.sessions = [a, b]
            workspace.selected = a

            workspace.markDisconnected()
            workspace.select(b, clearingUnread: false)
            await workspace.refresh()

            #expect(workspace.selected?.id == b.id)
            #expect(workspace.selected?.raw["time"]["idle"].int == 15)
            #expect(workspace.selected?.raw["time"]["viewed"].int == 5)
            #expect(workspace.thread?.session.raw["time"]["viewed"].int == 5)
        }
    }

    @Test @MainActor func aSidebarSelectionBehindUnsplitTasksKeepsItsManualMark() throws {
        try fixture { workspace in
            let marked = try chat("ses_opened", idle: 20, marked: true)
            workspace.sessions = [marked]
            let exposesChat = OCReadPresentation.sidebarExposesChat(keepingTasksOpen: true, split: false)

            workspace.select(marked, clearingUnread: exposesChat)

            #expect(workspace.selected?.id == marked.id)
            #expect(workspace.unreadWrites[marked.id] == nil)
            #expect(OCReadPresentation.sidebarExposesChat(keepingTasksOpen: true, split: true))
            #expect(OCReadPresentation.sidebarExposesChat(keepingTasksOpen: false, split: false))
            #expect(!OCReadPresentation.transcriptExposed(visible: true, covered: true))
            #expect(!OCReadPresentation.transcriptExposed(visible: false, covered: false))
            #expect(OCReadPresentation.transcriptExposed(visible: true, covered: false))
        }
    }

    @Test func aFullscreenArtifactTakesTheKeyboardFromTheConversationBehindIt() {
        #expect(!OCReadPresentation.composerReachable(visible: true, underArtifact: true))
        #expect(!OCReadPresentation.composerReachable(visible: false, underArtifact: false))
        #expect(OCReadPresentation.composerReachable(visible: true, underArtifact: false))
    }

    @Test @MainActor func aChildReceiptDoesNotReadTheParentOrSibling() throws {
        try fixture { workspace in
            let parent = try chat("ses_parent", idle: 20)
            let opened = try child("ses_opened", of: parent)
            let sibling = try child("ses_sibling", of: parent)
            workspace.sessions = [parent]
            workspace.selected = opened
            let thread = OCThread(client: workspace.client, session: opened, profile: workspace.profile)
            workspace.thread = thread
            workspace.taskDirectory = OCTaskDirectory(sessions: [parent, opened, sibling], active: [])

            workspace.acceptEvent(receipt(opened.id, through: 20))

            #expect(thread.session.raw["time"]["viewed"].int == 20)
            #expect(viewed(parent.id, in: workspace) == 10)
            #expect(workspace.taskDirectory?.tasks.first(where: { $0.id == sibling.id })?.session.hasUnseenReply == true)
        }
    }

    @Test @MainActor func aPassiveRevealKeepsTheManualMarkUntilAnExplicitReadPath() throws {
        try fixture { workspace in
            let marked = try chat("ses_opened", idle: 20, marked: true)
            workspace.sessions = [marked]
            workspace.select(marked, clearingUnread: false)

            #expect(workspace.selected?.isMarkedUnread == true)
            #expect(workspace.thread?.loaded == false)
            #expect(viewed(marked.id, in: workspace) == 10)
        }
    }

    @Test @MainActor func aReceiptFromBeforeAConnectionResetIsOnlyARefreshHint() throws {
        try fixture { workspace in
            let opened = try chat("ses_opened", idle: 20)
            workspace.sessions = [opened]
            let oldEpoch = workspace.taskConnectionEpoch
            workspace.markDisconnected()
            workspace.isOnline = true

            workspace.acceptEvent(receipt(opened.id, through: 20), readReceiptEpoch: oldEpoch)
            #expect(viewed(opened.id, in: workspace) == 10)
            workspace.acceptEvent(receipt(opened.id, through: 20), readReceiptEpoch: workspace.taskConnectionEpoch)
            #expect(viewed(opened.id, in: workspace) == 20)
        }
    }

    @Test @MainActor func aReceiptFromARetiredPairingCannotReadTheSameIDOnAnotherServer() throws {
        try fixture { retired in
            let opened = try chat("ses_opened", idle: 20)
            retired.sessions = [opened]
            retired.deactivate()
            try fixture { replacement in
                replacement.sessions = [opened]
                retired.acceptEvent(receipt(opened.id, through: 20))
                #expect(viewed(opened.id, in: retired) == 10)
                #expect(viewed(opened.id, in: replacement) == 10)
            }
        }
    }

    @MainActor private func withListFixture(host: String, _ check: (OCWorkspace) async throws -> Void) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OCReadAcknowledgementListWire.self]
        let transport = URLSession(configuration: config)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "https://" + host)), token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: UUID().uuidString)
        defer { workspace.deactivate() }
        workspace.isOnline = true
        try await check(workspace)
    }
}

private final class OCReadAcknowledgementNoNetwork: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Issue.record("Read lifecycle fixture attempted a network request.")
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

private final class OCReadAcknowledgementListWire: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let body: OCValue
        let status: Int
        switch (request.httpMethod, url.path) {
        case ("POST", "/api/session/ses_opened/view"):
            status = 204
            body = .null
        case ("GET", "/api/location"):
            status = 200
            body = ["directory": "/fixture/home"]
        case ("GET", "/api/session/active"):
            status = 200
            body = ["data": [:]]
        case ("GET", "/api/session"):
            let reset = url.host == "reset.read-fixture.invalid"
            status = 200
            body = ["data": [["id": "ses_opened", "title": "Fixture", "outcome": "succeeded",
                              "time": ["created": 1, "updated": reset ? 18 : 40,
                                       "idle": reset ? 15 : 30, "viewed": reset ? 5 : 10]]]]
        default:
            Issue.record("Unexpected request in read acknowledgement fixture: \(url.path)")
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if status != 204, let data = try? JSONEncoder().encode(body) { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

#if os(macOS)
@MainActor @Observable private final class CoveredScreen {
    var active = true
    var artifact = false
    var reply = 1
    @ObservationIgnored var phases: [Bool] = []
    @ObservationIgnored var drawn = 0
}

private struct CoveredConversation: View {
    let screen: CoveredScreen
    var body: some View {
        let active = screen.active, reply = screen.reply
        OCRestsWhileCovered(covered: OCReadPresentation.transcriptRests(visible: true, underArtifact: screen.artifact,
                                                                        active: active, paging: false), id: "ses_a") {
            Text(verbatim: "\(reply)")
                .onChange(of: active) { _, here in screen.phases.append(here) }
                .onChange(of: reply, initial: true) { _, reply in screen.drawn = reply }
        }
    }
}

/// Leaving the app has to reach the conversation while an artifact covers it, or the next reply gets no unread line.
@Test @MainActor func aConversationUnderAnArtifactNoticesThatTheOwnerLeft() async throws {
    let screen = CoveredScreen()
    let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 200, height: 100),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: CoveredConversation(screen: screen))
    window.contentView = host
    window.orderFrontRegardless()
    defer { window.close() }
    func settle() async throws {
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    try await settle()
    screen.artifact = true
    try await settle()
    screen.reply = 2
    try await settle()
    #expect(screen.drawn == 1)

    screen.active = false
    try await settle()
    screen.reply = 3
    try await settle()
    screen.active = true
    try await settle()
    #expect(screen.phases == [false, true])

    screen.reply = 4
    try await settle()
    #expect(screen.drawn == 3)
    screen.artifact = false
    try await settle()
    #expect(screen.drawn == 4 && screen.phases == [false, true])
}
#endif
