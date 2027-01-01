#if os(macOS)
import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@MainActor @Suite("OpenCodeKit Chrome client-MCP bridge")
struct OCChromeClientMCPTests {
    @Test func linkedChromeShowsWhenOpenCodeIsDisconnected() {
        let directory = "/fixture/project"
        #expect(OCChromeClientMCP.linkedStatus(online: true, directory: directory, connected: [directory]) == "Ready to share")
        #expect(OCChromeClientMCP.linkedStatus(online: false, directory: directory, connected: [directory]) == "Not connected")
        #expect(OCChromeClientMCP.linkedStatus(online: false, directory: directory, connected: []) == "Not connected")
        #expect(OCChromeClientMCP.linkedStatus(online: true, directory: directory, connected: []) == "Connecting to OpenCode")
    }

    private func scratch() throws -> URL {
        let root = ProcessInfo.processInfo.environment["OC_TEST_CHROME_TMPDIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let home = root.appending(path: "chrome-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return home
    }

    private func connect(_ address: URL, hello: [String: Any]) throws -> OCChromeStream {
        let stream = try OCChromeStream()
        try stream.address(address, operation: Darwin.connect)
        try stream.verifyPeer()
        try stream.sendFrame(JSONSerialization.data(withJSONObject: hello))
        return stream
    }

    private func wait(_ done: () -> Bool) async throws {
        for _ in 0..<100 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out waiting for Chrome bridge state")
        throw OCChromeLinkError.unavailable
    }

    @Test("Server namespace sanitization and share code validation")
    func sanitizationAndShareCodes() {
        #expect(OCChromeMCPProtocol.sanitizeServerName("Example’s Mac") == "chrome_example_s_mac")
        #expect(OCChromeMCPProtocol.sanitizeServerName("chrome_office-mac") == "chrome_office_mac")
        #expect(OCChromeMCPProtocol.sanitizeServerName("   ") == "chrome_mac")
        #expect(OCChromeMCPProtocol.validSessionID("ses_abc123") == "ses_abc123")
        #expect(OCChromeMCPProtocol.validSessionID("bad id with spaces") == nil)
        #expect(OCChromeMCPProtocol.normalizedShareCode("abcd-efgh jklm-npqr") == "ABCDEFGHJKLMNPQR")
        #expect(OCChromeMCPProtocol.normalizedShareCode("TOO_SHORT") == nil)
        #expect(OCChromeMCPProtocol.normalizedShareCode("ABCDEFGHJKLMNPQ1") == nil) // 1 excluded from base32
    }

    @Test("Native Messaging manifest install, symlink refusal, handshake and handoff queue")
    func nativeMessagingLifecycle() async throws {
        let home = try scratch()
        let link = OCPairedChrome()
        defer { link.stop(); try? FileManager.default.removeItem(at: home) }

        let executable = Bundle.main.executableURL ?? URL(filePath: "/usr/bin/true")
        let address = home.appending(path: "link/socket")
        var pinned: UUID?
        try link.start(home: home, executable: executable, profile: nil, socketURL: address) { pinned = $0 }

        // Single-instance lock prevents second listener on same home and keeps the manifest intact.
        let duplicate = OCPairedChrome()
        let impostor = URL(fileURLWithPath: "/tmp/other-unbound-executable")
        do {
            try duplicate.start(home: home, executable: impostor, profile: nil, socketURL: address) { _ in }
            Issue.record("Expected duplicate start to fail with busy")
        } catch let error as OCChromeLinkError {
            if case .busy = error {} else { Issue.record("Expected busy error, got \(error)") }
        }

        // Manifest has 0o600 permissions and exact allowed origin.
        let manifest = home.appending(path: "Library/Application Support/Google/Chrome/NativeMessagingHosts/org.unbound.chrome.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: manifest.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let data = try Data(contentsOf: manifest)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["allowed_origins"] as? [String] == [OCChromeNativeMessaging.origin])
        #expect(json["path"] as? String == executable.path)

        // Non-owner-initiated retry cannot claim initial profile.
        let profile = UUID()
        let retry = try connect(address, hello: [
            "type": "hello", "version": 1, "profile_id": profile.uuidString, "owner_initiated": false
        ])
        try await wait { !retry.open }
        #expect(!link.connected && pinned == nil)

        // Owner-initiated hello succeeds and pins profile.
        let valid = try connect(address, hello: [
            "type": "hello", "version": 1, "profile_id": profile.uuidString, "owner_initiated": true
        ])
        try await wait { link.connected }
        #expect(pinned == profile)
        let ready = try JSONSerialization.jsonObject(with: valid.receiveFrame()) as? [String: Any]
        #expect(ready?["type"] as? String == "ready")
        #expect(ready?["handoff_receipts"] as? Bool == true)

        var returned: OCChromePausedTab?
        link.onHandoff = { event, tab in
            #expect(event.status == .returned)
            returned = tab
        }
        let nonce = UUID()
        let fixture = Task.detached {
            _ = try valid.receiveFrame()
            try valid.sendFrame(Data(#"{"type":"tab_handoff","version":1,"id":"\#(nonce)","status":"returned"}"#.utf8))
            try valid.sendFrame(Data(#"{"type":"response","id":"\#(nonce)","ok":true,"result":{"handle":"tab_1","status":"paused"}}"#.utf8))
        }
        let packet = #"{"type":"request","id":"\#(nonce)","channel_id":"root","thread_id":"child","op":"handoff","handle":"tab_1"}"#
        _ = try await link.perform(packet)
        try await fixture.value
        #expect(returned?.sessionID == "child")
        #expect(returned?.handle == "tab_1")

        // Symlink refusal check.
        let symHome = try scratch()
        defer { try? FileManager.default.removeItem(at: symHome) }
        let symDir = symHome.appending(path: "Library/Application Support/Google/Chrome/NativeMessagingHosts")
        try FileManager.default.createDirectory(at: symDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: symDir.appending(path: "org.unbound.chrome.json"),
            withDestinationURL: manifest
        )
        #expect(throws: OCChromeLinkError.self) {
            try OCChromeNativeMessaging.install(home: symHome, executable: executable)
        }
    }

    @Test("MCP protocol exposes safe toolset (never claim) and enforces session ownership")
    func mcpProtocolAndIsolation() async throws {
        actor FakeExtension {
            var owners: [String: String] = [:]
            var pausedEvents: [UUID] = []

            func handle(_ raw: String) -> String {
                let req = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
                let id = req["id"] as? String ?? "bad"
                let op = req["op"] as? String ?? ""
                let thread = req["thread_id"] as? String ?? ""
                if op == "open" {
                    let handle = "tab_1"
                    owners[handle] = thread
                    return #"{"type":"response","id":"\#(id)","ok":true,"result":{"handle":"\#(handle)","origin":"https://docs.example.com","status":"ready"}}"#
                }
                if op == "observe" {
                    let handle = req["handle"] as? String ?? ""
                    guard owners[handle] == thread else {
                        return #"{"type":"response","id":"\#(id)","ok":false,"error":{"code":"not_available","message":"This link is unavailable."}}"#
                    }
                    return #"{"type":"response","id":"\#(id)","ok":true,"result":{"handle":"\#(handle)","origin":"https://docs.example.com","status":"ready","observation":"obs_1","title":"Docs","text":"Hello","controls":[]}}"#
                }
                if op == "handoff" {
                    let handle = req["handle"] as? String ?? ""
                    if let u = UUID(uuidString: id) { pausedEvents.append(u) }
                    return #"{"type":"response","id":"\#(id)","ok":true,"result":{"handle":"\#(handle)","status":"paused"}}"#
                }
                return #"{"type":"response","id":"\#(id)","ok":false,"error":{"code":"invalid_request","message":"bad"}}"#
            }
        }

        let ext = FakeExtension()
        let proto = OCChromeMCPProtocol(
            serverName: "chrome_studio",
            macName: "Studio",
            execute: { await ext.handle($0) },
            resolveChannel: { $0 == "ses_a" ? "chan_a" : ($0 == "ses_b" ? "chan_b" : nil) },
            statusProvider: { .object(["connected": .bool(true), "serverName": .string("chrome_studio")]) }
        )

        // 1. initialize
        let initOut = await proto.handleTextFrame(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)
        #expect(initOut.reply?.contains("2025-11-25") == true)

        // 2. notifications/initialized sets initialized = true with nil reply
        let notifOut = await proto.handleTextFrame(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        #expect(notifOut.reply == nil && notifOut.initialized)

        // 3. tools/list exposes exactly the 8 safe tools and NEVER exposes `claim`
        let listOut = await proto.handleTextFrame(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let listData = try #require(listOut.reply?.data(using: .utf8))
        let listJSON = try #require(try JSONSerialization.jsonObject(with: listData) as? [String: Any])
        let tools = ((listJSON["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        let names = Set(tools.compactMap { $0["name"] as? String })
        #expect(names == Set(OCChromeMCPProtocol.exposedToolNames))
        #expect(!names.contains("claim"))

        // 4. Rejects missing _meta["ai.opencode/sessionID"]
        let unauthCall = await proto.handleTextFrame(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"open","arguments":{"url":"https://docs.example.com"}}}"#)
        #expect(unauthCall.reply?.contains("missing_session") == true)

        // 5. Rejects owner-only `claim` if called directly over MCP
        let claimCall = await proto.handleTextFrame(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"claim","arguments":{"code":"ABCDEFGHJKLMNPQR"},"_meta":{"ai.opencode/sessionID":"ses_a"}}}"#)
        #expect(claimCall.reply?.contains("unknown_tool") == true)

        // 6. Session A opens tab_1 and observes it
        let openCall = await proto.handleTextFrame(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"open","arguments":{"url":"https://docs.example.com"},"_meta":{"ai.opencode/sessionID":"ses_a"}}}"#)
        #expect(openCall.reply?.contains("tab_1") == true)
        let obsA = await proto.handleTextFrame(#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"observe","arguments":{"handle":"tab_1"},"_meta":{"ai.opencode/sessionID":"ses_a"}}}"#)
        #expect(obsA.reply?.contains("obs_1") == true)

        // 7. Session B CANNOT observe Session A's tab
        let obsB = await proto.handleTextFrame(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"observe","arguments":{"handle":"tab_1"},"_meta":{"ai.opencode/sessionID":"ses_b"}}}"#)
        #expect(obsB.reply?.contains("not_available") == true)

        // 8. Handoff records paused nonce
        let handoffCall = await proto.handleTextFrame(#"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"handoff","arguments":{"handle":"tab_1"},"_meta":{"ai.opencode/sessionID":"ses_a"}}}"#)
        #expect(handoffCall.reply?.contains("paused") == true)
        let wrongWorkspace = await proto.handleTextFrame(#"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"open","arguments":{"url":"https://docs.example.com"},"_meta":{"ai.opencode/sessionID":"ses_elsewhere"}}}"#)
        #expect(wrongWorkspace.reply?.contains("session_unavailable") == true)
    }

    @Test("Only open or running work keeps its folder connected")
    func projectDirectorySelection() throws {
        let api = try OCAPI(baseURL: URL(string: "http://127.0.0.1:9")!, token: "test")
        let workspace = OCWorkspace(api: api, profile: "routing-\(UUID())")
        workspace.home = "/fixture/home"
        let projects = try (1...28).map { number in
            var raw: [String: OCValue] = [
                "id": .string("ses_project_\(number)"),
                "location": ["directory": .string("/fixture/project_\(number)")],
                "projectID": .string("project_\(number)")
            ]
            // The third project was used an hour ago; none is running or open.
            let hours = number == 3 ? 1.0 : 48.0
            raw["time"] = ["updated": .number(Decimal(Int((Date.now.timeIntervalSince1970 - hours * 3600) * 1000)))]
            if number != 28 { raw["metadata"] = ["unbound.sidebar": ["icon": "folder"]] }
            return try OCSession(raw: .object(raw))
        }
        let stock = try (1...127).map { number in
            try OCSession(raw: ["id": .string("ses_stock_\(number)"),
                                "projectID": "project_28",
                                "location": ["directory": .string("/fixture/stock_\(number)")]])
        }
        let parent = try OCSession(raw: ["id": "ses_child", "parentID": "ses_project_28",
                                         "location": ["directory": "/fixture/old_worktree"]])
        let child = try OCSession(raw: ["id": "ses_nested", "parentID": "ses_child",
                                        "location": ["directory": "/fixture/active_worktree"]])
        workspace.sessions = projects + stock
        workspace.active = [child.id]
        workspace.taskDirectory = OCTaskDirectory(sessions: workspace.sessions + [parent, child], active: workspace.active)
        workspace.selected = stock.last

        let projectsByDirectory = ["project_28": "/fixture/project_28"]
        let routes = workspace.chromeWorkspaceRoutes(projectDirectories: projectsByDirectory)
        workspace.chromeBridge.updateDirectories(routes.directories)
        let directories = workspace.chromeBridge.desiredDirectories
        #expect(Set(directories) == ["/fixture/stock_127", "/fixture/home", "/fixture/active_worktree"])
        #expect(directories.first == "/fixture/stock_127")
        #expect(!directories.contains("/fixture/stock_126"))
        #expect(!directories.contains("/fixture/project_3"))
        #expect(!directories.contains("/fixture/old_worktree"))
        #expect(routes.roots["ses_project_1"] == "ses_project_1")
        #expect(routes.roots[child.id] == "ses_project_28")

        workspace.selected = child
        let switched = workspace.chromeWorkspaceRoutes(projectDirectories: projectsByDirectory)
        #expect(switched.directories.first == "/fixture/active_worktree")
        #expect(!switched.directories.contains("/fixture/stock_127"))

        // A chat that was just left stays connected for a while.
        let bridge = workspace.chromeBridge, left = Date.now
        bridge.updateDirectories(switched.directories, now: left)
        #expect(bridge.desiredDirectories.contains("/fixture/stock_127"))
        bridge.updateDirectories(switched.directories, now: left.addingTimeInterval(OCChromeClientMCP.linger + 1))
        #expect(!bridge.desiredDirectories.contains("/fixture/stock_127"))
        workspace.chromeBridge.deactivate()
    }

    @Test("A scheduled run in an unselected channel keeps Chrome connected only while it runs")
    func scheduledRunDirectorySelection() throws {
        let api = try OCAPI(baseURL: URL(string: "http://127.0.0.1:9")!, token: "test")
        let workspace = OCWorkspace(api: api, profile: "scheduled-\(UUID())")
        workspace.home = "/fixture/home"
        let scheduled = try OCSession(raw: [
            "id": "ses_scheduled",
            "location": ["directory": "/fixture/scheduled_worktree"],
            "metadata": ["unbound.sidebar": ["icon": "folder"]]
        ])
        workspace.sessions = [scheduled]
        workspace.selected = nil
        workspace.active = [scheduled.id]

        let running = workspace.chromeWorkspaceRoutes(projectDirectories: [:])
        #expect(running.directories.contains("/fixture/scheduled_worktree"))
        #expect(running.roots[scheduled.id] == scheduled.id)

        workspace.active = []
        let idle = workspace.chromeWorkspaceRoutes(projectDirectories: [:])
        #expect(!idle.directories.contains("/fixture/scheduled_worktree"))

        // Leaving it briefly still keeps the socket up, so a quick follow-up turn can use Chrome at once.
        let bridge = workspace.chromeBridge
        let left = Date.now
        bridge.updateDirectories(running.directories, now: left)
        bridge.updateDirectories(idle.directories, now: left)
        #expect(bridge.desiredDirectories.contains("/fixture/scheduled_worktree"))
        bridge.updateDirectories(idle.directories, now: left.addingTimeInterval(OCChromeClientMCP.linger + 1))
        #expect(!bridge.desiredDirectories.contains("/fixture/scheduled_worktree"))
        bridge.deactivate()
    }

    @Test("An agent starting Chrome in a folder the app is not showing connects it at once")
    func chromeStartInUnshownFolder() throws {
        let home = try scratch()
        let previousHome = ProcessInfo.processInfo.environment["UNBOUND_CHROME_HOME"]
        setenv("UNBOUND_CHROME_HOME", home.path, 1)
        let profile = "chrome-start-\(UUID().uuidString)"
        let enabledKey = "unbound.chrome.enabled." + profile
        let api = try OCAPI(baseURL: URL(string: "http://127.0.0.1:9")!, token: "test")
        let workspace = OCWorkspace(api: api, profile: profile)
        defer {
            workspace.deactivate()
            UserDefaults.standard.removeObject(forKey: enabledKey)
            if let previousHome { setenv("UNBOUND_CHROME_HOME", previousHome, 1) } else { unsetenv("UNBOUND_CHROME_HOME") }
            try? FileManager.default.removeItem(at: home)
        }
        workspace.home = "/fixture/home"
        let shown = try OCSession(raw: [
            "id": "ses_shown",
            "location": ["directory": "/fixture/shown"],
            "metadata": ["unbound.sidebar": ["icon": "folder"]]
        ])
        let channel = try OCSession(raw: [
            "id": "ses_channel",
            "location": ["directory": "/fixture/channel"],
            "metadata": ["unbound.sidebar": ["icon": "folder"]]
        ])
        let task = try OCSession(raw: [
            "id": "ses_task",
            "parentID": "ses_channel",
            "location": ["directory": "/fixture/worktree"]
        ])
        workspace.sessions = [shown, channel]
        workspace.taskDirectory = OCTaskDirectory(sessions: [channel, task], active: [])
        workspace.selected = shown
        workspace.isOnline = true
        workspace.chromeBridge.isAvailable = true
        workspace.chromeBridge.setEnabled(true)
        workspace.syncChromeBridge()

        // The app is looking at /fixture/shown; the channel and its worktree are not open or selected.
        #expect(workspace.chromeBridge.desiredDirectories.contains("/fixture/shown"))
        #expect(!workspace.chromeBridge.desiredDirectories.contains("/fixture/channel"))
        #expect(!workspace.chromeBridge.desiredDirectories.contains("/fixture/worktree"))

        // Its agent starts running in /fixture/worktree and calls Chrome while the app still shows /fixture/shown.
        // Like the server's start event, it names only the session, so its folder comes from the task list.
        workspace.acceptEvent([
            "type": "session.execution.started",
            "data": ["sessionID": .string(task.id)]
        ])
        // The event connects the worktree immediately, before the next active-session poll.
        #expect(workspace.chromeBridge.desiredDirectories.contains("/fixture/worktree"))
        #expect(workspace.chromeWorkspaceRoutes(projectDirectories: [:]).directories.contains("/fixture/worktree"))

        // When its run ends, the worktree is no longer requested, and it leaves after the short linger.
        workspace.acceptEvent([
            "type": "session.execution.succeeded",
            "data": ["sessionID": .string(task.id)]
        ])
        let idleRoutes = workspace.chromeWorkspaceRoutes(projectDirectories: [:])
        #expect(!idleRoutes.directories.contains("/fixture/worktree"))
        let left = Date.now
        workspace.chromeBridge.updateDirectories(idleRoutes.directories, now: left)
        #expect(workspace.chromeBridge.desiredDirectories.contains("/fixture/worktree"))
        workspace.chromeBridge.updateDirectories(idleRoutes.directories, now: left.addingTimeInterval(OCChromeClientMCP.linger + 1))
        #expect(!workspace.chromeBridge.desiredDirectories.contains("/fixture/worktree"))
    }

    @Test("Async parent-chain resolver walks child -> parent -> root and caches result")
    func asyncParentChainResolution() async throws {
        final class ChainProtocol: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let client, let url = request.url else { return }
                let id = url.lastPathComponent
                let body: String
                switch id {
                case "ses_child": body = #"{"data":{"id":"ses_child","parentID":"ses_mid"}}"#
                case "ses_mid": body = #"{"data":{"id":"ses_mid","parentID":"ses_root"}}"#
                default: body = #"{"data":{"id":"ses_root","parentID":null}}"#
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
                client.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(self, didLoad: Data(body.utf8))
                client.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ChainProtocol.self]
        let api = try OCAPI(baseURL: URL(string: "http://127.0.0.1:9")!, token: "test", transport: URLSession(configuration: cfg))
        let bridge = OCChromeClientMCP()
        bridge.configure(api: api, profile: "chain-\(UUID().uuidString)", isOnline: false)
        let resolved = await bridge.resolveRootChannel(sessionID: "ses_child")
        #expect(resolved == "ses_root")
        let wrongDirectory = await bridge.resolveRootChannel(sessionID: "ses_child", directory: "/fixture/unrelated")
        #expect(wrongDirectory == nil)
        bridge.invalidateParentChainCache()
        let resolvedAgain = await bridge.resolveRootChannel(sessionID: "ses_child")
        #expect(resolvedAgain == "ses_root")
        bridge.deactivate()
        let afterLogout = await bridge.resolveRootChannel(sessionID: "ses_child")
        #expect(afterLogout == nil)
    }

    @Test("OCWorkspace syncChromeBridge walks multi-level nested tasks to root and never returns intermediate parent")
    func workspaceNestedTaskRootLookup() async throws {
        final class ChainProtocol: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let client, let url = request.url else { return }
                let id = url.lastPathComponent
                let body: String
                switch id {
                case "ses_gc": body = #"{"data":{"id":"ses_gc","parentID":"ses_child"}}"#
                case "ses_child": body = #"{"data":{"id":"ses_child","parentID":"ses_root"}}"#
                default: body = #"{"data":{"id":"ses_root","parentID":null}}"#
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
                client.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(self, didLoad: Data(body.utf8))
                client.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ChainProtocol.self]
        let api = try OCAPI(baseURL: URL(string: "http://127.0.0.1:9")!, token: "test", transport: URLSession(configuration: cfg))
        let workspace = OCWorkspace(api: api, profile: "nested-chrome-\(UUID().uuidString)")
        let gc = try OCSession(raw: [
            "id": "ses_gc",
            "parentID": "ses_child",
            "title": "Grandchild",
            "location": ["directory": "/tmp/proj_nested"]
        ])
        workspace.select(gc)
        workspace.syncChromeBridge()
        // Even though ses_child is not in memory, syncChromeBridge MUST NOT return "ses_child" —
        // it returns nil so resolveRootChannel walks HTTP GET /api/session/<id> to "ses_root".
        let resolved = await workspace.chromeBridge.resolveRootChannel(sessionID: "ses_gc")
        #expect(resolved == "ses_root")
        workspace.chromeBridge.deactivate()
    }

    @Test("UNBOUND_CHROME_HOME accepts user-owned real directory and rejects symlinks or relative paths")
    func homeOverrideValidation() throws {
        let dir = try scratch()
        let sym = dir.deletingLastPathComponent().appending(path: "chrome-sym-" + UUID().uuidString.prefix(8))
        defer {
            try? FileManager.default.removeItem(at: sym)
            try? FileManager.default.removeItem(at: dir)
        }
        try FileManager.default.createSymbolicLink(at: sym, withDestinationURL: dir)
        let fallback = FileManager.default.homeDirectoryForCurrentUser

        #expect(OCChromeNativeMessaging.resolvedHomeDirectory(environment: ["UNBOUND_CHROME_HOME": dir.path]).path == dir.path)
        #expect(OCChromeNativeMessaging.resolvedHomeDirectory(environment: ["UNBOUND_CHROME_HOME": sym.path]).path == fallback.path)
        #expect(OCChromeNativeMessaging.resolvedHomeDirectory(environment: ["UNBOUND_CHROME_HOME": "relative/path"]).path == fallback.path)
        #expect(OCChromeNativeMessaging.resolvedHomeDirectory(environment: [:]).path == fallback.path)
    }

    @Test("Chrome bridge UI prefers active Chrome error over stale OpenCode socket error")
    func chromeBridgeDisplayedIssue() {
        let profileMismatch = OCChromeLinkError.identity.localizedDescription
        let staleSocket = "Connection to OpenCode timed out."

        // Disconnected after a prior socket error: show Chrome mismatch, not stale socket error.
        #expect(OCChromeBridgeSection.displayedIssue(
            chromeIssue: profileMismatch, bridgeIssue: staleSocket,
            extensionConnected: false, chromeEnabled: true
        ) == profileMismatch)

        // Disconnected with no Chrome error: hide stale socket error while waiting for Chrome.
        #expect(OCChromeBridgeSection.displayedIssue(
            chromeIssue: nil, bridgeIssue: staleSocket,
            extensionConnected: false, chromeEnabled: true
        ) == nil)

        // Connected with a socket error: show the active socket error.
        #expect(OCChromeBridgeSection.displayedIssue(
            chromeIssue: nil, bridgeIssue: staleSocket,
            extensionConnected: true, chromeEnabled: true
        ) == staleSocket)

        // Failed to enable Chrome bridge before OCPairedChrome set chrome.issue: show bridgeIssue.
        #expect(OCChromeBridgeSection.displayedIssue(
            chromeIssue: nil, bridgeIssue: "Registration failed.",
            extensionConnected: false, chromeEnabled: false
        ) == "Registration failed.")
    }

    @Test("Share Chrome Tab claim ignores a second submission")
    func chromeTabClaimLifecycle() async throws {
        let state = OCChromeTabClaimState()
        state.editCode("ABCDEFGHJKLMNPQR")
        let calls = Mutex(0)
        let resumeFirst = Mutex<CheckedContinuation<OCChromeClientMCP.ClaimedChromeTab, any Error>?>(nil)

        state.claim(isCurrentConversation: true, directory: "/fixture/project", release: { _ in
            Issue.record("A visible claim should keep its tab")
        }) { code, directory in
            calls.withLock { $0 += 1 }
            #expect(code == "ABCDEFGHJKLMNPQR" && directory == "/fixture/project")
            return try await withCheckedThrowingContinuation { continuation in
                resumeFirst.withLock { $0 = continuation }
            }
        }
        #expect(state.busy)

        // Rapid double trigger must not start a second concurrent claim.
        state.claim(isCurrentConversation: true, directory: "/fixture/project", release: { _ in }) { _, _ in
            calls.withLock { $0 += 1 }
            throw OCChromeLinkError.busy
        }
        try await wait { resumeFirst.withLock { $0 != nil } }
        #expect(calls.withLock { $0 } == 1)

        resumeFirst.withLock { continuation -> CheckedContinuation<OCChromeClientMCP.ClaimedChromeTab, any Error>? in
            let next = continuation
            continuation = nil
            return next
        }?.resume(returning: OCChromeClientMCP.ClaimedChromeTab(
            serverName: "chrome_mac", macLabel: "Studio", handle: "tab_1",
            origin: "https://example.com", status: "ready", sessionID: "ses_1", channelID: "ses_1"
        ))
        try await wait { !state.busy }
        #expect(state.claimed?.handle == "tab_1")
        #expect(state.code.isEmpty)
        #expect(state.error == nil)
    }

    @Test func shareCodeKeepsItsTextAfterAFailedClaim() async throws {
        let state = OCChromeTabClaimState()
        state.editCode("ABCDEFGHJKLMNPQR")
        state.claim(isCurrentConversation: true, directory: "/fixture/project", release: { _ in }) { code, _ in
            #expect(code == "ABCDEFGHJKLMNPQR")
            throw OCChromeLinkError.unavailable
        }
        #expect(state.busy)
        state.editCode("replacement")
        #expect(state.code == "ABCDEFGHJKLMNPQR")
        try await wait { !state.busy }
        #expect(state.error != nil && state.code == "ABCDEFGHJKLMNPQR")
        state.editCode("replacement")
        #expect(state.code == "replacement")
    }

    @Test func dismissingAnActiveClaimReleasesOnlyTheNewTabOnTheSameSocket() async throws {
        let home = try scratch()
        let bridge = OCChromeClientMCP(isAvailable: true)
        let link = bridge.chrome
        defer { link.stop(); try? FileManager.default.removeItem(at: home) }
        let executable = Bundle.main.executableURL ?? URL(filePath: "/usr/bin/true")
        let address = home.appending(path: "link/socket")
        try link.start(home: home, executable: executable, profile: nil, socketURL: address) { _ in }
        let peer = try connect(address, hello: [
            "type": "hello", "version": 1, "profile_id": UUID().uuidString, "owner_initiated": true
        ])
        try await wait { link.connected }
        _ = try peer.receiveFrame()

        let state = OCChromeTabClaimState()
        state.editCode("ABCDEFGHJKLMNPQR")
        let claimID = UUID().uuidString.lowercased()
        let tab = OCChromeClientMCP.ClaimedChromeTab(
            serverName: "chrome_mac", macLabel: "Studio", handle: "tab_2",
            origin: "https://example.com", status: "ready", sessionID: "ses_child", channelID: "ses_root"
        )
        state.claim(isCurrentConversation: true, directory: "/fixture/project", release: { tab in
            await bridge.releaseSharedTab(tab)
        }) { code, _ in
            let packet = #"{"type":"request","id":"\#(claimID)","channel_id":"ses_root","thread_id":"ses_child","op":"claim","code":"\#(code)"}"#
            _ = try await link.perform(packet)
            return tab
        }
        try await wait { peer.hasInput }
        _ = try peer.receiveFrame()
        state.didDismiss()
        try peer.sendFrame(Data(#"{"type":"response","id":"\#(claimID)","ok":true,"result":{"handle":"tab_2","status":"ready","origin":"https://example.com"}}"#.utf8))

        try await wait { peer.hasInput || !state.busy }
        try #require(peer.hasInput)
        let release = try #require(try JSONSerialization.jsonObject(with: peer.receiveFrame()) as? [String: String])
        #expect(release["op"] == "release" && release["handle"] == tab.handle)
        #expect(release["channel_id"] == tab.channelID && release["thread_id"] == tab.sessionID)
        let releaseID = try #require(release["id"])
        try peer.sendFrame(Data(#"{"type":"response","id":"\#(releaseID)","ok":true,"result":{"handle":"tab_2","status":"released"}}"#.utf8))
        try await wait { !state.busy }
        #expect(link.connected && peer.open)
        #expect(state.claimed == nil && state.error == nil)
    }

    @Test("Concurrent perform calls serialize in FIFO order and cancelled waiter preserves active call")
    func concurrentPerformSerializesCalls() async throws {
        let home = try scratch()
        let link = OCPairedChrome()
        defer { link.stop(); try? FileManager.default.removeItem(at: home) }

        let executable = Bundle.main.executableURL ?? URL(filePath: "/usr/bin/true")
        let address = home.appending(path: "link/socket")
        try link.start(home: home, executable: executable, profile: nil, socketURL: address) { _ in }
        let peer = try connect(address, hello: [
            "type": "hello", "version": 1, "profile_id": UUID().uuidString, "owner_initiated": true
        ])
        try await wait { link.connected }
        _ = try peer.receiveFrame()

        let id1 = UUID()
        let id2 = UUID()
        let id3 = UUID()
        func request(_ id: UUID, handle: String) -> String {
            #"{"type":"request","id":"\#(id)","channel_id":"root","thread_id":"child","op":"handoff","handle":"\#(handle)"}"#
        }
        actor Gate {
            private var open = false
            private var waiter: CheckedContinuation<Void, Never>?
            func wait() async {
                if open { return }
                await withCheckedContinuation { waiter = $0 }
            }
            func signal() {
                open = true
                waiter?.resume()
                waiter = nil
            }
        }
        let firstArrived = Gate()
        let releaseFirst = Gate()
        let server = Task.detached { () throws -> [String] in
            let frame1: Data
            do { frame1 = try peer.receiveFrame() }
            catch { await firstArrived.signal(); throw error }
            let obj1 = try JSONSerialization.jsonObject(with: frame1) as? [String: Any]
            let rid1 = obj1?["id"] as? String ?? ""
            let h1 = obj1?["handle"] as? String ?? ""
            await firstArrived.signal()
            await releaseFirst.wait()
            let reply1 = #"{"type":"response","id":"\#(rid1)","ok":true,"result":{"handle":"\#(h1)","status":"paused"}}"#
            try peer.sendFrame(Data(reply1.utf8))

            let frame2 = try peer.receiveFrame()
            let obj2 = try JSONSerialization.jsonObject(with: frame2) as? [String: Any]
            let rid2 = obj2?["id"] as? String ?? ""
            let h2 = obj2?["handle"] as? String ?? ""
            let reply2 = #"{"type":"response","id":"\#(rid2)","ok":true,"result":{"handle":"\#(h2)","status":"paused"}}"#
            try peer.sendFrame(Data(reply2.utf8))
            return [rid1, rid2]
        }

        let first = Task { try await link.perform(request(id1, handle: "tab_1")) }
        await firstArrived.wait()
        let cancelled = Task { try await link.perform(request(id2, handle: "tab_2")) }
        try await Task.sleep(for: .milliseconds(10))
        let third = Task { try await link.perform(request(id3, handle: "tab_3")) }
        try await Task.sleep(for: .milliseconds(10))
        cancelled.cancel()
        try await Task.sleep(for: .milliseconds(10))
        await releaseFirst.signal()

        let firstReply = try await first.value
        let thirdReply = try await third.value
        let cancelledFailed: Bool
        do {
            _ = try await cancelled.value
            cancelledFailed = false
        } catch is CancellationError {
            cancelledFailed = true
        }
        let receivedIDs = try await server.value
        #expect(cancelledFailed)
        #expect(receivedIDs == [id1.uuidString, id3.uuidString])
        #expect(firstReply.contains(id1.uuidString))
        #expect(thirdReply.contains(id3.uuidString))
        #expect(link.connected)
    }

    @Test("WebSocket URLSession is created lazily and invalidated on deactivate")
    func lazyWebSocketSessionLifecycle() {
        let bridge = OCChromeClientMCP(isAvailable: true)
        defer { bridge.deactivate() }
        #expect(bridge.wsSession == nil)
        let first = bridge.webSocketSession()
        #expect(bridge.wsSession === first)
        #expect(bridge.webSocketSession() === first)
        bridge.deactivate()
        #expect(bridge.wsSession == nil)
        let second = bridge.webSocketSession()
        #expect(second !== first)
    }

    /// Opening a socket on the closed session would end the whole test run.
    @Test func leavingAServerStopsAConnectionWhoseTurnJustCame() async throws {
        let home = try scratch()
        let profile = "leaving-\(UUID().uuidString)"
        let bridge = OCChromeClientMCP(isAvailable: true)
        defer {
            bridge.deactivate()
            UserDefaults.standard.removeObject(forKey: "unbound.chrome.enabled." + profile)
            try? FileManager.default.removeItem(at: home)
        }
        let server = try #require(URL(string: "http://127.0.0.1:9"))
        bridge.configure(api: try OCAPI(baseURL: server, token: "fixture"), profile: profile, isOnline: true)
        let executable = Bundle.main.executableURL ?? URL(filePath: "/usr/bin/true")
        let address = home.appending(path: "link/socket")
        try bridge.chrome.start(home: home, executable: executable, profile: nil, socketURL: address) { _ in }
        let peer = try connect(address, hello: [
            "type": "hello", "version": 1, "profile_id": UUID().uuidString, "owner_initiated": true
        ])
        try await wait { bridge.chrome.connected }
        _ = try peer.receiveFrame()

        // The second connection waits 300 milliseconds for its turn, which comes while the main thread is busy.
        bridge.updateDirectories(["/fixture/one", "/fixture/two"])
        bridge.setEnabled(true)
        #expect(bridge.wsSession != nil)
        try await Task.sleep(for: .milliseconds(20))
        usleep(400_000)
        bridge.deactivate()
        try await Task.sleep(for: .milliseconds(100))
        #expect(bridge.wsSession == nil)
    }
}
#endif
