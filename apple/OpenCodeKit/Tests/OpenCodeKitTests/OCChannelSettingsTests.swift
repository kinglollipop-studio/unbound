import Foundation
import Synchronization
import Testing
#if canImport(AppKit)
import AppKit
#endif
@testable import OpenCodeKit

@Suite(.serialized)
struct OCChannelSettingsTests {
    private func row(_ id: String, parent: String? = nil, input: Int = 0, output: Int = 0, reasoning: Int = 0,
                     read: Int = 0, write: Int = 0, archived: Bool = false) throws -> OCSession {
        var value: OCValue = [
            "id": .string(id), "title": .string("Title " + id), "time": archived ? ["archived": 1] : [:],
            "tokens": ["input": .number(Decimal(input)), "output": .number(Decimal(output)), "reasoning": .number(Decimal(reasoning)),
                       "cache": ["read": .number(Decimal(read)), "write": .number(Decimal(write))]],
        ]
        if let parent { value["parentID"] = .string(parent) }
        return try OCSession(raw: value)
    }

    @Test func leavingWithAnEditedChannelNameOrIconAsksFirst() throws {
        let channel = try row("alpha")
        var style = channel.appearance
        func exit(name: String, style: OCSidebarPresentation) -> OCEditorExit {
            let changed = OCEditChannelDesign.hasChanges(name: name, style: style, session: channel)
            return OCEditorExit(changed: changed, busy: false)
        }
        #expect(exit(name: channel.displayName, style: style) == .dismiss)
        #expect(exit(name: "New name", style: style) == .ask)
        #expect(exit(name: channel.displayName + " ", style: style) == .ask)
        style.icon = "house"
        #expect(exit(name: channel.displayName, style: style) == .ask)
    }

    @Test func leavingIsBlockedDuringAChannelSave() {
        #expect(OCEditorExit(changed: true, busy: true) == .wait)
        #expect(OCEditorExit(changed: false, busy: true) == .wait)
        #expect(OCEditorExit(changed: true, busy: false) == .ask)
    }

    @Test func theSettingsBadgeUsesAFolderOnlyForProjectsWithoutAChosenIcon() throws {
        func session(_ sidebar: OCValue) throws -> OCSession {
            try OCSession(raw: ["id": "fixture", "metadata": [OCSidebarPresentation.key: sidebar]])
        }
        #expect(try session(["project": true]).settingsBadgeIcon == "folder")
        #expect(try session(["project": true, "icon": "number"]).settingsBadgeIcon == "number")
        #expect(try session(["project": true, "icon": "book"]).settingsBadgeIcon == "book")
        #expect(try session(["project": false]).settingsBadgeIcon == "number")
    }

    @Test @MainActor func aDriveSignOutClearsTheFolderAfterAFailedReadKeepsIt() async throws {
        let (api, thread) = try driveFixture()
        defer { thread.deactivate(); api.transport.retire() }
        let facts = OCProjectFacts()
        await facts.readDrive(api, thread: thread)
        #expect(facts.drive?.folder?.name == "Project files")

        ChannelDriveWire.wire.withLock { $0.status = nil }
        await facts.readDrive(api, thread: thread)
        #expect(facts.drive?.folder?.name == "Project files")

        ChannelDriveWire.wire.withLock { $0.status = "signIn" }
        await facts.readDrive(api, thread: thread)
        #expect(facts.drive == nil)
    }

    @Test @MainActor func theFolderPickerSharesTheSettingsDriveCheck() async throws {
        let (api, thread) = try driveFixture()
        defer { thread.deactivate(); api.transport.retire() }
        let facts = OCProjectFacts()
        await facts.readDrive(api, thread: thread)
        try #require(facts.drive?.folder?.name == "Project files")

        ChannelDriveWire.wire.withLock {
            $0.status = "signIn"
            $0.holdNextStatus = true
        }
        let settings = Task { await facts.readDrive(api, thread: thread) }
        defer { ChannelDriveWire.releaseStatus() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while !ChannelDriveWire.wire.withLock({ $0.heldStatus != nil }) && clock.now < deadline {
            try await clock.sleep(for: .milliseconds(10))
        }
        try #require(ChannelDriveWire.wire.withLock { $0.heldStatus != nil })

        // A separate request from the picker would fail while Settings is waiting for the sign-out reply.
        ChannelDriveWire.wire.withLock { $0.status = nil }
        let (started, signal) = AsyncStream<Void>.makeStream()
        let picker = Task {
            signal.yield(())
            signal.finish()
            await facts.readDrive(api, thread: thread)
            return facts.drive
        }
        for await _ in started { break }
        ChannelDriveWire.releaseStatus()

        await settings.value
        let pickerPlace = await picker.value
        #expect(pickerPlace == nil && facts.drive == nil)
        #expect(ChannelDriveWire.wire.withLock { $0.statusReads } == 2)
    }

    @MainActor private func driveFixture() throws -> (OCAPI, OCThread) {
        ChannelDriveWire.wire.withLock { $0 = .init() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChannelDriveWire.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: config))
        let thread = OCThread(client: OCSessionClient(api: api), session: try row("ses_drive"), profile: "fixture-" + UUID().uuidString)
        return (api, thread)
    }

    /// OpenCode 2.6.7 counts each conversation on its own, so tasks at every level have to be added up here.
    @Test func usageAddsEveryTaskUnderTheChannelOnce() throws {
        let sessions = [
            try row("main", input: 100, output: 10),
            try row("task", parent: "main", input: 50, output: 5, reasoning: 5, read: 800, write: 30),
            try row("nested", parent: "task", input: 20, archived: true),
            try row("idle", parent: "main"),
            try row("elsewhere", input: 9_000), try row("other task", parent: "elsewhere", input: 9_000),
        ]
        let stale = try row("main", input: 1)
        let usage = OCUsageTotals(channel: stale, sessions: sessions)
        #expect(usage.tasks == 3)
        #expect(usage.tokens.input == 170 && usage.tokens.output == 20)
        #expect(usage.tokens.cacheRead == 800 && usage.tokens.cacheWrite == 30 && usage.tokens.total == 1_020)
        #expect(usage.tokens.cacheShare == 0.8)
        #expect(usage.parts.map(\.id) == ["task", "main", "nested"])
        #expect(usage.parts.map(\.tokens) == [890, 110, 20])
        #expect(usage.parts[0].title == "Title task" && usage.parts[1].title != "Title main")
    }

    @Test func usageOfANewChannelIsEmpty() throws {
        let channel = try OCSession(raw: ["id": "new", "title": "New"])
        let usage = OCUsageTotals(channel: channel, sessions: [])
        #expect(usage.tasks == 0 && usage.tokens.total == 0 && usage.tokens.cacheShare == nil && usage.parts.isEmpty)
    }

    @Test func aLoopOfTasksEnds() throws {
        let usage = OCUsageTotals(channel: try row("a", parent: "b", input: 1),
                                  sessions: [try row("a", parent: "b", input: 1), try row("b", parent: "a", input: 1)])
        #expect(usage.tasks == 1 && usage.tokens.input == 2)
    }

    @Test @MainActor func projectUsagePublishesWhileTaskSessionsArePending() async throws {
        let report = OCProjectUsage()
        let session = try row("task", parent: "main")
        let (scan, reply) = AsyncStream<[OCSession]>.makeStream()
        defer { reply.finish() }
        var published: OCProjectUsage?
        let reading = Task { @MainActor in
            try await OCChannelUsage.readReportAndSessions(
                report: { report },
                sessions: {
                    var pages = scan.makeAsyncIterator()
                    return .success(await pages.next() ?? [])
                },
                publishReport: { published = $0 }
            )
        }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while published == nil && clock.now < deadline {
            try await clock.sleep(for: .milliseconds(10))
        }
        #expect(published == report)

        reply.yield([session])
        reply.finish()
        let (hasReport, sessions) = try await reading.value
        #expect(hasReport)
        #expect(try sessions.get() == [session])
    }

    @Test @MainActor func aPublishedReportKeepsTheTaskScanErrorForRetry() async throws {
        let report = OCProjectUsage()
        var published: OCProjectUsage?
        let result = try await OCChannelUsage.readReportAndSessions(
            report: { report },
            sessions: { .failure(OCError("Couldn’t list tasks.")) },
            publishReport: { published = $0 }
        )
        #expect(result.hasReport && published == report)
        #expect(throws: OCError.self) { try result.sessions.get() }
    }

    @Test func onlyTheLatestChannelUsageLoadCanPublish() {
        let earlier = UUID(), latest = UUID()
        #expect(OCChannelUsage.canPublishLoad(earlier, latest: earlier))
        #expect(OCChannelUsage.canPublishLoad(latest, latest: latest))
        #expect(!OCChannelUsage.canPublishLoad(earlier, latest: latest))
    }

    @Test func usageLinksOnlyToTasksConfirmedByTheCurrentScan() {
        #expect(!OCChannelUsage.canOpenTask("deleted", liveSessionIDs: nil))
        #expect(!OCChannelUsage.canOpenTask("deleted", liveSessionIDs: ["live"]))
        #expect(OCChannelUsage.canOpenTask("live", liveSessionIDs: ["live"]))
    }

    @Test func instructionsShowTheirFirstWords() {
        #expect(OCInstructionLayer.summary(of: "\n# Unbound rules\nKeep it simple.") == "Unbound rules")
        #expect(OCInstructionLayer.summary(of: "- **Be kind**") == "Be kind")
        #expect(OCInstructionLayer.summary(of: " \n#\n") == nil)
        #expect(OCInstructionLayer.summary(of: String(repeating: "a", count: 200))?.count == 91)
    }

    @Test @MainActor func coordinatorInstructionsFollowTheSettingsTargetBesideATask() throws {
        let address = try #require(URL(string: "https://fixture.invalid"))
        let api = try OCAPI(baseURL: address, token: "fixture-only", transport: URLSession(configuration: .ephemeral))
        let workspace = OCWorkspace(api: api, profile: "fixture-" + UUID().uuidString)
        defer {
            workspace.deactivate()
            api.transport.retire()
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + workspace.profile)
        }
        let app = OpenCodeApplication()
        app.workspace = workspace
        let root = try row("ses_root")
        let child = try row("ses_child", parent: root.id)
        workspace.select(root)
        let origin = try #require(workspace.thread)
        workspace.openLinkedTask(child)
        let task = try #require(workspace.thread)
        #expect(task.id == child.id)

        app.present(.channel, in: origin)
        let page = OCProjectPage(app: app, workspace: workspace, thread: origin, route: .coordinator)
        #expect(page.isCurrent(serverScope: api.scopeID))
        #expect(!page.isCurrent(serverScope: UUID()))
        app.present(.channel, in: task)
        #expect(!page.isCurrent(serverScope: api.scopeID))
    }

    @Test func iconsAreFoundByNameOrSymbol() {
        #expect(DuetChannelIconCatalog.symbols(matching: "  ") == DuetChannelIconCatalog.symbols)
        #expect(DuetChannelIconCatalog.symbols(matching: "HOME") == ["house"])
        #expect(DuetChannelIconCatalog.symbols(matching: "chart pie") == ["chart.pie"])
        #expect(DuetChannelIconCatalog.symbols(matching: "nothing like it").isEmpty)
        #expect(Set(DuetChannelIconCatalog.symbols).count == DuetChannelIconCatalog.symbols.count)
        #expect(DuetChannelIconCatalog.colors.contains(OCSidebarPresentation().color))
    }

    #if canImport(AppKit)
    @Test func everyIconExists() {
        let missing = DuetChannelIconCatalog.symbols.filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil }
        #expect(missing.isEmpty)
    }
    #endif
}

private final class ChannelDriveWire: URLProtocol {
    struct Wire: Sendable {
        var status: String? = "connected"
        var statusReads = 0
        var holdNextStatus = false
        var heldStatus: HeldStatus?
    }

    struct HeldStatus: @unchecked Sendable {
        let source: ChannelDriveWire
        let status: String

        func release() { source.respond(["state": .string(status)]) }
    }

    static let wire = Mutex(Wire())

    static func releaseStatus() {
        let held = wire.withLock { current in
            defer {
                current.heldStatus = nil
                current.holdNextStatus = false
            }
            return current.heldStatus
        }
        held?.release()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        switch request.url?.path {
        case "/api/rpc/unbound.drive/status":
            let (status, held) = Self.wire.withLock { wire -> (String?, Bool) in
                wire.statusReads += 1
                if wire.holdNextStatus, let status = wire.status {
                    wire.holdNextStatus = false
                    wire.heldStatus = HeldStatus(source: self, status: status)
                    return (nil, true)
                }
                return (wire.status, false)
            }
            guard !held else { return }
            guard let status else {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            respond(["state": .string(status)])
        case "/api/rpc/unbound.drive/getFolder":
            respond(["ok": true, "state": "ready", "id": "folder", "name": "Project files"])
        default: respond(.null)
        }
    }

    private func respond(_ output: OCValue) {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil),
              let data = try? JSONEncoder().encode(["output": output]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
