#if os(macOS)
import Foundation
import Observation

/// Pure MCP JSON-RPC 2.0 protocol handler for Unbound's native Chrome bridge.
/// Connects over Stock OpenCode 2.6.6's `/api/experimental/client-mcp` reverse WebSocket.
/// Intentionally never exposes `claim` to the model — tab sharing stays owner-only.
struct OCChromeMCPProtocol: Sendable {
    typealias Executor = @Sendable (String) async throws -> String
    typealias ChannelResolver = @Sendable (String) async -> String?
    typealias StatusProvider = @Sendable () async -> OCValue

    let serverName: String
    let macName: String
    let execute: Executor
    let resolveChannel: ChannelResolver
    let statusProvider: StatusProvider

    static let exposedToolNames = ["status", "open", "observe", "click", "fill", "handoff", "release", "close"]

    static func sanitizeServerName(_ raw: String) -> String {
        let lower = raw.lowercased()
        var slug = ""
        var lastUnderscore = false
        for scalar in lower.unicodeScalars {
            if (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57) {
                slug.append(Character(scalar))
                lastUnderscore = false
            } else if !lastUnderscore && !slug.isEmpty {
                slug.append("_")
                lastUnderscore = true
            }
        }
        while slug.hasSuffix("_") { slug.removeLast() }
        if slug.isEmpty { slug = "mac" }
        let base = slug.hasPrefix("chrome_") ? slug : "chrome_\(slug)"
        return String(base.prefix(48))
    }

    static func validSessionID(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= 128 else { return nil }
        guard value.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else { return nil }
        return value
    }

    static func normalizedShareCode(_ raw: String) -> String? {
        let allowed = Set("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let cleaned = raw.uppercased().filter { $0 != " " && $0 != "-" && $0 != "\n" && $0 != "\t" }
        guard cleaned.count == 16, cleaned.allSatisfy(allowed.contains) else { return nil }
        return cleaned
    }

    static var toolDefinitions: [[String: Any]] {
        [
            [
                "name": "status",
                "description": "Report readiness of Google Chrome on this Mac (extension state, Mac namespace, active handoffs).",
                "inputSchema": [
                    "type": "object",
                    "properties": [:] as [String: Any],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "open",
                "description": "Open a background tab in Google Chrome on this Mac on a site the owner allowed in Unbound for Chrome. Bound to the current OpenCode session.",
                "inputSchema": [
                    "type": "object",
                    "required": ["url"],
                    "properties": [
                        "url": ["type": "string", "description": "HTTP(S) URL on an allowed site."]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "observe",
                "description": "Read sanitized visible text and up to 32 safe interactive controls from a tab linked to this session. Returns a single-use 30-second observation token required for click or fill.",
                "inputSchema": [
                    "type": "object",
                    "required": ["handle"],
                    "properties": [
                        "handle": ["type": "string", "description": "Opaque tab handle returned by open or shared by the owner."]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "click",
                "description": "Click a non-textbox control from the latest single-use observation token on a tab linked to this session.",
                "inputSchema": [
                    "type": "object",
                    "required": ["handle", "origin", "observation", "ref"],
                    "properties": [
                        "handle": ["type": "string"],
                        "origin": ["type": "string"],
                        "observation": ["type": "string"],
                        "ref": ["type": "string"]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "fill",
                "description": "Fill an empty safe textbox from the latest single-use observation token without submitting forms or entering secrets.",
                "inputSchema": [
                    "type": "object",
                    "required": ["handle", "origin", "observation", "ref", "text"],
                    "properties": [
                        "handle": ["type": "string"],
                        "origin": ["type": "string"],
                        "observation": ["type": "string"],
                        "ref": ["type": "string"],
                        "text": ["type": "string", "description": "Non-sensitive text (<= 2000 chars)."]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "handoff",
                "description": "Pause this tab so the owner can take over in Chrome (e.g., sign-in, 2FA, payment, or review).",
                "inputSchema": [
                    "type": "object",
                    "required": ["handle"],
                    "properties": [
                        "handle": ["type": "string"]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "release",
                "description": "Unlink a tab from this session while leaving it open in Chrome.",
                "inputSchema": [
                    "type": "object",
                    "required": ["handle"],
                    "properties": [
                        "handle": ["type": "string"]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "close",
                "description": "Close a background tab opened by Unbound (owner-shared tabs cannot be closed by the model).",
                "inputSchema": [
                    "type": "object",
                    "required": ["handle", "origin"],
                    "properties": [
                        "handle": ["type": "string"],
                        "origin": ["type": "string"]
                    ],
                    "additionalProperties": false
                ]
            ]
        ]
    }

    func handleTextFrame(_ text: String) async -> (reply: String?, initialized: Bool) {
        guard let data = text.data(using: .utf8),
              let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = message["method"] as? String else {
            return (nil, false)
        }
        if method == "notifications/initialized" {
            return (nil, true)
        }
        if method.hasPrefix("notifications/") {
            return (nil, false)
        }
        guard let id = message["id"] else { return (nil, false) }
        let params = (message["params"] as? [String: Any]) ?? [:]
        let response = await handleRequest(id: id, method: method, params: params)
        guard let out = try? JSONSerialization.data(withJSONObject: response),
              let string = String(data: out, encoding: .utf8) else {
            return (nil, false)
        }
        return (string, false)
    }

    private func handleRequest(id: Any, method: String, params: [String: Any]) async -> [String: Any] {
        switch method {
        case "initialize":
            let proto = (params["protocolVersion"] as? String) ?? "2025-11-25"
            return [
                "jsonrpc": "2.0",
                "id": id,
                "result": [
                    "protocolVersion": proto,
                    "capabilities": ["tools": ["listChanged": true]],
                    "serverInfo": ["name": serverName, "version": "0.1.0"]
                ]
            ]
        case "ping":
            return ["jsonrpc": "2.0", "id": id, "result": [:] as [String: Any]]
        case "tools/list":
            return ["jsonrpc": "2.0", "id": id, "result": ["tools": Self.toolDefinitions]]
        case "tools/call":
            let result = await callTool(params: params)
            return ["jsonrpc": "2.0", "id": id, "result": result]
        default:
            return [
                "jsonrpc": "2.0",
                "id": id,
                "error": ["code": -32601, "message": "Method not found: \(method)"]
            ]
        }
    }

    private func toolText(_ object: [String: Any], isError: Bool) -> [String: Any] {
        let text: String
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            text = str
        } else {
            text = #"{"ok":false,"error":"encoding_failed"}"#
        }
        return ["content": [["type": "text", "text": text]], "isError": isError]
    }

    private func toolError(_ code: String, _ message: String) -> [String: Any] {
        toolText(["ok": false, "error": ["code": code, "message": message]], isError: true)
    }

    private func callTool(params: [String: Any]) async -> [String: Any] {
        guard let tool = params["name"] as? String else {
            return toolError("invalid_request", "Missing tool name.")
        }
        let args = (params["arguments"] as? [String: Any]) ?? [:]
        if tool == "status" {
            let status = await statusProvider()
            let text: String
            if let data = try? JSONEncoder().encode(status), let str = String(data: data, encoding: .utf8) {
                text = str
            } else {
                text = #"{"connected":false}"#
            }
            return ["content": [["type": "text", "text": text]], "isError": false]
        }
        guard ["open", "observe", "click", "fill", "handoff", "release", "close"].contains(tool) else {
            return toolError("unknown_tool", "Unknown or owner-only Chrome tool: \(tool)")
        }
        let meta = params["_meta"] as? [String: Any]
        guard let sessionID = Self.validSessionID(meta?["ai.opencode/sessionID"] as? String) else {
            return toolError("missing_session", "Missing authenticated OpenCode session ID.")
        }
        guard let channelID = await resolveChannel(sessionID) else {
            return toolError("session_unavailable", "This session is unavailable in the connected workspace.")
        }
        var packet: [String: Any] = [
            "type": "request",
            "id": UUID().uuidString.lowercased(),
            "channel_id": channelID,
            "thread_id": sessionID,
            "op": tool
        ]
        let requiredKeys: [String] = switch tool {
        case "open": ["url"]
        case "observe", "handoff", "release": ["handle"]
        case "close": ["handle", "origin"]
        case "click": ["handle", "origin", "observation", "ref"]
        case "fill": ["handle", "origin", "observation", "ref", "text"]
        default: []
        }
        guard args.count == requiredKeys.count, requiredKeys.allSatisfy({ args[$0] is String }) else {
            return toolError("invalid_request", "Check the required fields for \(tool).")
        }
        for key in requiredKeys { packet[key] = args[key] }
        guard let packetData = try? JSONSerialization.data(withJSONObject: packet),
              let packetJSON = String(data: packetData, encoding: .utf8) else {
            return toolError("invalid_request", "Could not encode Chrome request.")
        }
        do {
            let rawResponse = try await execute(packetJSON)
            guard let respData = rawResponse.data(using: .utf8),
                  let respObj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
                return toolError("uncertain", "Chrome returned an unreadable response.")
            }
            let ok = respObj["ok"] as? Bool == true
            return ["content": [["type": "text", "text": rawResponse]], "isError": !ok]
        } catch {
            return toolError("unavailable", error.localizedDescription)
        }
    }
}

/// Hosts `Unbound for Chrome` on this Mac as a native Stock OpenCode 2.6.6
/// reverse-WebSocket client MCP server (`/api/experimental/client-mcp`).
@MainActor @Observable
final class OCChromeClientMCP {
    struct ClaimedChromeTab: Identifiable, Sendable, Equatable {
        let id = UUID()
        let serverName: String
        let macLabel: String
        let handle: String
        let origin: String
        let status: String
        let sessionID: String
        let channelID: String

        var promptSnippet: String {
            "Use my shared Chrome tab on \(macLabel) (MCP server `\(serverName)`, handle `\(handle)`, origin `\(origin)`)."
        }
    }

    struct HandoffNotice: Identifiable, Sendable, Equatable {
        let id: UUID
        let sessionID: String
        let handle: String
        let origin: String
        let status: OCChromeHandoff.Status
        let receivedAt: Date

        var promptSnippet: String {
            switch status {
            case .returned:
                "I returned the Chrome tab (\(origin.isEmpty ? handle : origin)) to Unbound. Please observe handle `\(handle)` and continue."
            case .closed:
                "I closed or unlinked the Chrome tab (\(origin.isEmpty ? handle : origin))."
            }
        }
    }

    private(set) var enabled = false
    private(set) var serverName = "chrome_mac"
    private(set) var macLabel = "This Mac"
    private(set) var extensionConnected = false
    private(set) var connectedDirectories: Set<String> = []
    private(set) var desiredDirectories: [String] = []
    private(set) var lastIssue: String?
    private(set) var hasPinnedProfile = false
    private(set) var recentHandoffs: [HandoffNotice] = []

    func statusText(online: Bool, directory: String?) -> String {
        guard enabled else { return String(localized: "Off") }
        guard extensionConnected else {
            return hasPinnedProfile ? String(localized: "Waiting for Chrome") : String(localized: "Link a Chrome profile")
        }
        return Self.linkedStatus(online: online, directory: directory, connected: connectedDirectories)
    }

    static func linkedStatus(online: Bool, directory: String?, connected: Set<String>) -> String {
        guard online else { return String(localized: "Not connected") }
        if let directory, connected.contains(directory) { return String(localized: "Ready to share") }
        return connected.isEmpty ? String(localized: "Connecting to OpenCode") : String(localized: "Chrome linked")
    }

    static var extensionURL: URL? {
        guard let folder = Bundle.main.url(forResource: "Unbound Chrome", withExtension: nil),
              FileManager.default.isReadableFile(atPath: folder.appending(path: "manifest.json").path) else { return nil }
        return folder
    }

    let chrome = OCPairedChrome()
    var isAvailable: Bool

    init(isAvailable: Bool = OCChromeClientMCP.extensionURL != nil && OCBuildProfile.current.allowsMacChromeBridge) {
        self.isAvailable = isAvailable
    }

    isolated deinit {
        for runner in sockets.values { runner.stop() }
        wsSession?.invalidateAndCancel()
    }

    @ObservationIgnored private var currentProfile: String?
    @ObservationIgnored private var currentAPI: OCAPI?
    @ObservationIgnored private var online = false
    @ObservationIgnored private var resolvedRootBySession: [String: (directory: String?, root: String)] = [:]
    @ObservationIgnored private var routeRevision = 0
    /// Folders nothing needs anymore, and when to let go of them briefly so switching back is instant.
    @ObservationIgnored private var leaving: [String: Date] = [:]
    @ObservationIgnored private var requested: [String] = []
    @ObservationIgnored private var letGo: Task<Void, Never>?
    static let linger: TimeInterval = 120
    @ObservationIgnored private var sockets: [String: SocketRunner] = [:]
    @ObservationIgnored private let pacer = ConnectionPacer()
    @ObservationIgnored private(set) var wsSession: URLSession?

    func webSocketSession() -> URLSession {
        if let wsSession { return wsSession }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpMaximumConnectionsPerHost = 128
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        OCTailnetRoute.shared?.apply(to: config)
        let session = URLSession(configuration: config, delegate: OCSessionDelegate(), delegateQueue: nil)
        wsSession = session
        return session
    }

    private var enabledKey: String? { currentProfile.map { "unbound.chrome.enabled." + $0 } }
    private var nameKey: String? { currentProfile.map { "unbound.chrome.name." + $0 } }
    private var profileIDKey: String? { currentProfile.map { "unbound.chrome.profile." + $0 } }

    func configure(api: OCAPI, profile: String, isOnline: Bool) {
        let profileChanged = currentProfile != profile || currentAPI?.scopeID != api.scopeID
        if profileChanged { deactivate() }
        currentProfile = profile
        currentAPI = api
        online = isOnline

        if profileChanged {
            let defaults = UserDefaults.standard
            let defaultHost = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            macLabel = defaultHost.isEmpty ? "This Mac" : defaultHost
            let storedName = defaults.string(forKey: "unbound.chrome.name." + profile)
            serverName = OCChromeMCPProtocol.sanitizeServerName(storedName ?? macLabel)
            enabled = isAvailable && defaults.bool(forKey: "unbound.chrome.enabled." + profile)
            hasPinnedProfile = pinnedProfileUUID() != nil
            bindChromeCallbacks()
        }
    }

    func updateDirectories(_ directories: [String], now: Date = .now) {
        var seen = Set<String>()
        requested = directories.filter { $0.hasPrefix("/") && seen.insert($0).inserted }
        for directory in desiredDirectories where !seen.contains(directory) && leaving[directory] == nil {
            leaving[directory] = now.addingTimeInterval(Self.linger)
        }
        leaving = leaving.filter { !seen.contains($0.key) && $0.value > now }
        let next = requested + leaving.keys.sorted()
        if desiredDirectories != next { desiredDirectories = next }
        reconcile()
        letGo?.cancel()
        guard let first = leaving.values.min() else { letGo = nil; return }
        letGo = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(1, first.timeIntervalSince(now)))) } catch { return }
            guard let self else { return }
            self.updateDirectories(self.requested)
        }
    }

    private func forgetDirectories() {
        letGo?.cancel()
        letGo = nil
        leaving.removeAll()
        requested.removeAll()
        desiredDirectories.removeAll()
    }

    func invalidateParentChainCache() {
        routeRevision &+= 1
        resolvedRootBySession.removeAll()
    }

    /// Resolve against the paired server so a newly spawned or moved task can use
    /// its actual native location even before the sidebar refresh finishes.
    func resolveRootChannel(sessionID: String, directory: String? = nil) async -> String? {
        guard let api = currentAPI, !Task.isCancelled else { return nil }
        if let cached = resolvedRootBySession[sessionID] {
            return directory == nil || cached.directory == directory ? cached.root : nil
        }
        let revision = routeRevision
        let client = OCSessionClient(api: api)
        var current = sessionID
        var visited = Set<String>()
        var sessionDirectory: String?
        while visited.count < 64, visited.insert(current).inserted {
            guard let row = try? await client.session(current), row.archivedAt == nil,
                  !Task.isCancelled, revision == routeRevision else { return nil }
            if current == sessionID {
                sessionDirectory = row.directory
                guard directory == nil || sessionDirectory == directory else { return nil }
            }
            if let parent = row.parentID {
                current = parent
                continue
            }
            if resolvedRootBySession.count >= 256 { resolvedRootBySession.removeAll(keepingCapacity: true) }
            resolvedRootBySession[sessionID] = (sessionDirectory, current)
            return current
        }
        return nil
    }

    func setEnabled(_ next: Bool) {
        guard isAvailable, let key = enabledKey else { return }
        enabled = next
        UserDefaults.standard.set(next, forKey: key)
        if !next {
            closeAllSockets()
            forgetDirectories()
            chrome.stop()
            extensionConnected = false
            recentHandoffs.removeAll()
            lastIssue = nil
        } else {
            reconcile()
        }
    }

    func setServerName(_ raw: String) {
        let sanitized = OCChromeMCPProtocol.sanitizeServerName(raw)
        guard sanitized != serverName else { return }
        serverName = sanitized
        if let key = nameKey { UserDefaults.standard.set(sanitized, forKey: key) }
        closeAllSockets()
        reconcile()
    }

    func forgetChromeProfile() {
        if let key = profileIDKey { UserDefaults.standard.removeObject(forKey: key) }
        hasPinnedProfile = false
        closeAllSockets()
        chrome.stop()
        extensionConnected = false
        if enabled { reconcile() }
    }

    func dismissHandoff(_ notice: HandoffNotice) {
        recentHandoffs.removeAll { $0.id == notice.id }
    }

    func claimSharedTab(code rawCode: String, sessionID: String, directory: String) async throws -> ClaimedChromeTab {
        guard enabled, online, chrome.connected, connectedDirectories.contains(directory) else {
            throw OCChromeLinkError.unavailable
        }
        guard let code = OCChromeMCPProtocol.normalizedShareCode(rawCode) else {
            throw OCError("Enter the 16-character code from Unbound for Chrome.")
        }
        guard let resolvedChannelID = await resolveRootChannel(sessionID: sessionID, directory: directory),
              enabled, online, chrome.connected, connectedDirectories.contains(directory) else {
            throw OCChromeLinkError.unavailable
        }
        let packet: [String: Any] = [
            "type": "request",
            "id": UUID().uuidString.lowercased(),
            "channel_id": resolvedChannelID,
            "thread_id": sessionID,
            "op": "claim",
            "code": code
        ]
        let data = try JSONSerialization.data(withJSONObject: packet)
        guard let json = String(data: data, encoding: .utf8) else { throw OCChromeLinkError.invalid }
        let raw = try await chrome.perform(json)
        guard let respData = raw.data(using: .utf8),
              let resp = try? JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            throw OCChromeLinkError.uncertain
        }
        guard resp["ok"] as? Bool == true,
              let result = resp["result"] as? [String: Any],
              let handle = result["handle"] as? String,
              let origin = result["origin"] as? String,
              let status = result["status"] as? String else {
            let msg = ((resp["error"] as? [String: Any])?["message"] as? String)
                ?? "Could not claim this Chrome tab. Generate a fresh code in the extension popup."
            throw OCError(msg)
        }
        return ClaimedChromeTab(
            serverName: serverName,
            macLabel: macLabel,
            handle: handle,
            origin: origin,
            status: status,
            sessionID: sessionID,
            channelID: resolvedChannelID
        )
    }

    func releaseSharedTab(_ tab: ClaimedChromeTab) async {
        let packet = [
            "type": "request",
            "id": UUID().uuidString.lowercased(),
            "channel_id": tab.channelID,
            "thread_id": tab.sessionID,
            "op": "release",
            "handle": tab.handle
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: packet),
              let json = String(data: data, encoding: .utf8) else { return }
        _ = try? await chrome.perform(json)
    }

    func suspend() {
        online = false
        closeAllSockets()
    }

    func deactivate() {
        closeAllSockets()
        wsSession?.invalidateAndCancel()
        wsSession = nil
        chrome.onConnectionChanged = nil
        chrome.onHandoff = nil
        chrome.stop()
        currentProfile = nil
        currentAPI = nil
        online = false
        enabled = false
        extensionConnected = false
        forgetDirectories()
        recentHandoffs.removeAll()
    }

    private func bindChromeCallbacks() {
        chrome.onConnectionChanged = { [weak self] connected in
            guard let self else { return }
            self.extensionConnected = connected
            if connected {
                self.reconcile()
            } else {
                self.closeAllSockets()
                self.recentHandoffs.removeAll()
            }
        }
        chrome.onHandoff = { [weak self] event, info in
            guard let self else { return }
            let notice = HandoffNotice(
                id: event.id,
                sessionID: info.sessionID,
                handle: info.handle,
                origin: info.origin,
                status: event.status,
                receivedAt: Date()
            )
            self.recentHandoffs.removeAll { $0.sessionID == info.sessionID && $0.handle == info.handle }
            self.recentHandoffs.insert(notice, at: 0)
            if self.recentHandoffs.count > 12 { self.recentHandoffs.removeLast() }
        }
    }

    private func pinnedProfileUUID() -> UUID? {
        guard let key = profileIDKey, let raw = UserDefaults.standard.string(forKey: key) else { return nil }
        return UUID(uuidString: raw)
    }

    private func reconcile() {
        guard enabled else {
            return
        }
        if !chrome.enabled {
            do {
                try chrome.enable(profile: pinnedProfileUUID()) { [weak self] id in
                    guard let self, let key = self.profileIDKey else { return }
                    UserDefaults.standard.set(id.uuidString, forKey: key)
                    self.hasPinnedProfile = true
                }
                lastIssue = nil
            } catch {
                lastIssue = error.localizedDescription
            }
        }
        extensionConnected = chrome.connected
        guard online, extensionConnected, let api = currentAPI else {
            closeAllSockets()
            return
        }
        let targetSet = Set(desiredDirectories)
        for (dir, runner) in sockets where !targetSet.contains(dir) {
            runner.stop()
            sockets.removeValue(forKey: dir)
            connectedDirectories.remove(dir)
        }
        for dir in desiredDirectories where sockets[dir] == nil {
            let id = UUID()
            let runner = SocketRunner(
                api: api,
                session: webSocketSession(),
                serverName: serverName,
                directory: dir,
                id: id,
                pacer: pacer,
                handler: makeProtocol(directory: dir, runnerID: id),
                onStateChange: { [weak self] isUp, issue in
                    guard let self, self.sockets[dir]?.id == id else { return }
                    if isUp {
                        self.connectedDirectories.insert(dir)
                        self.lastIssue = nil
                    } else {
                        self.connectedDirectories.remove(dir)
                        if let issue { self.lastIssue = issue }
                    }
                }
            )
            sockets[dir] = runner
            runner.start()
        }
    }

    private func closeAllSockets() {
        let old = sockets.values
        sockets.removeAll()
        connectedDirectories.removeAll()
        for runner in old { runner.stop() }
        pacer.reset()
        invalidateParentChainCache()
    }

    private func makeProtocol(directory: String, runnerID: UUID) -> OCChromeMCPProtocol {
        OCChromeMCPProtocol(
            serverName: serverName,
            macName: macLabel,
            execute: { [weak self] raw in
                guard let self else { throw OCChromeLinkError.unavailable }
                return try await self.perform(raw, directory: directory, runnerID: runnerID)
            },
            resolveChannel: { [weak self] sessionID in
                await self?.resolveRootChannel(sessionID: sessionID, directory: directory)
            },
            statusProvider: { [weak self] in
                await MainActor.run {
                    guard let self else { return .object(["connected": .bool(false)]) }
                    return .object([
                        "connected": .bool(self.extensionConnected),
                        "serverName": .string(self.serverName),
                        "macName": .string(self.macLabel),
                        "attachedWorkspaces": .number(Decimal(self.connectedDirectories.count)),
                        "pendingHandoffs": .number(Decimal(self.recentHandoffs.count))
                    ])
                }
            }
        )
    }

    private func perform(_ raw: String, directory: String, runnerID: UUID) async throws -> String {
        guard enabled, online, connectedDirectories.contains(directory), sockets[directory]?.id == runnerID else {
            throw OCChromeLinkError.unavailable
        }
        return try await chrome.perform(raw)
    }

    /// Opening a client MCP may start OpenCode services for its directory.
    @MainActor private final class ConnectionPacer {
        private let clock = ContinuousClock()
        private var next: ContinuousClock.Instant?

        func wait() async throws {
            try Task.checkCancellation()
            let slot = max(next ?? clock.now, clock.now)
            next = slot.advanced(by: .milliseconds(300))
            try await clock.sleep(until: slot)
        }

        func reset() { next = nil }
    }

    @MainActor private final class SocketRunner {
        let api: OCAPI
        let session: URLSession
        let serverName: String
        let directory: String
        let id: UUID
        private let pacer: ConnectionPacer
        let handler: OCChromeMCPProtocol
        let onStateChange: @MainActor (Bool, String?) -> Void

        private var loopTask: Task<Void, Never>?
        private var currentTask: URLSessionWebSocketTask?

        init(api: OCAPI, session: URLSession, serverName: String, directory: String,
             id: UUID, pacer: ConnectionPacer, handler: OCChromeMCPProtocol,
             onStateChange: @escaping @MainActor (Bool, String?) -> Void) {
            self.api = api
            self.session = session
            self.serverName = serverName
            self.directory = directory
            self.id = id
            self.pacer = pacer
            self.handler = handler
            self.onStateChange = onStateChange
        }

        func start() {
            loopTask = Task { [weak self] in
                guard let self else { return }
                var delayMs = 1_000
                while !Task.isCancelled {
                    do {
                        try await self.pacer.wait()
                        var req = try self.api.webSocketRequest(
                            "/api/experimental/client-mcp",
                            query: ["name": self.serverName, "location[directory]": self.directory]
                        )
                        req.timeoutInterval = 15
                        // The wait can end just before a stop, which also closes the session. Opening a socket on it would crash.
                        try Task.checkCancellation()
                        let ws = self.session.webSocketTask(with: req)
                        ws.maximumMessageSize = 65_536
                        self.currentTask = ws
                        ws.resume()
                        let pingTask = Task {
                            while !Task.isCancelled {
                                try? await Task.sleep(for: .seconds(10))
                                guard !Task.isCancelled else { return }
                                ws.sendPing { _ in }
                            }
                        }
                        defer {
                            pingTask.cancel()
                            ws.cancel(with: .normalClosure, reason: nil)
                            self.currentTask = nil
                            self.onStateChange(false, nil)
                        }
                        while !Task.isCancelled {
                            let message = try await ws.receive()
                            try Task.checkCancellation()
                            guard case .string(let text) = message else { continue }
                            let outcome = await self.handler.handleTextFrame(text)
                            if outcome.initialized {
                                delayMs = 1_000
                                self.onStateChange(true, nil)
                            }
                            if let reply = outcome.reply {
                                try await ws.send(.string(reply))
                            }
                        }
                    } catch {
                        if Task.isCancelled { break }
                        let message = OCServerSelection.explain(error)
                        self.onStateChange(false, message)
                        try? await Task.sleep(for: .milliseconds(delayMs + Int.random(in: 0...700)))
                        delayMs = min(delayMs * 2, 60_000)
                    }
                }
            }
        }

        func stop() {
            loopTask?.cancel()
            loopTask = nil
            currentTask?.cancel(with: .normalClosure, reason: nil)
        }
    }
}
#endif
