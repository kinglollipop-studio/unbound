import CryptoKit
import Foundation
import Network
import Synchronization

/// A paired OpenCode token confers server access. Never follow redirects,
/// share the system cookie jar or use an HTTP cache for these requests.
final class OCSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Low Data Mode, as the owner set it for the network this device is on.
enum OCDataSaver {
    private static let monitor: NWPathMonitor = {
        let monitor = NWPathMonitor()
        monitor.start(queue: DispatchQueue(label: OCBuildProfile.current.queueLabel("network")))
        return monitor
    }()

    static var isOn: Bool { monitor.currentPath.isConstrained }
}

extension URLSession {
    /// Starting a request on an invalidated session is a crash, and something can still hold this one.
    /// What runs ends now. Whatever starts later finds no server.
    func retire() {
        getAllTasks { $0.forEach { $0.cancel() } }
        Task {
            try? await Task.sleep(for: .seconds(60))
            invalidateAndCancel()
        }
    }
}

/// Start a request and retire its visit under the same lock. Already-started
/// requests are cancelled, and a queued request cannot resume a retired visit.
final class OCReadAdmission: Sendable {
    private let tasks = Mutex<[UUID: URLSessionDataTask]?>([:])

    var isOpen: Bool { tasks.withLock { $0 != nil } }

    func close() {
        let pending = tasks.withLock { tasks in
            let active = tasks
            tasks = nil
            return active
        }
        pending?.values.forEach { $0.cancel() }
    }

    func data(for request: URLRequest, using session: URLSession) async throws -> (Data, URLResponse) {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                tasks.withLock { pending in
                    guard pending != nil, !Task.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let task = session.dataTask(with: request) { data, response, error in
                        self.tasks.withLock { $0?[id] = nil }
                        if let error { continuation.resume(throwing: error) }
                        else if let data, let response { continuation.resume(returning: (data, response)) }
                        else { continuation.resume(throwing: URLError(.badServerResponse)) }
                    }
                    pending?[id] = task
                    task.resume()
                }
            }
        } onCancel: {
            let task = self.tasks.withLock { $0?[id] }
            task?.cancel()
        }
    }
}

struct OCAPI: Sendable {
    /// A shorter wait for reads that are safe to repeat, such as reconnecting.
    @TaskLocal static var readTimeout: TimeInterval?
    @TaskLocal static var readAdmission: OCReadAdmission?
    let scopeID = UUID()
    #if os(iOS) || os(macOS)
    let formSends = OCFormSend.Store()
    #endif
    let baseURL: URL
    /// The built-in demo answers from memory. No request of it leaves the app.
    var isDemo: Bool { OCDemoServer.owns(baseURL) }
    private let authorization: String
    private let localSettingsProfile: String?
    /// Stable only for the same server address and pairing credential. Never send this identifier.
    var pendingTaskScope: String {
        SHA256.hash(data: Data((baseURL.absoluteString + "\u{0}" + authorization).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
    func settingsCopyKey(surface: String, directory: String?) -> OCSettingsDisplayCopies.Key {
        OCSettingsDisplayCopies.Key(server: localSettingsProfile ?? baseURL.absoluteString,
                                    pairing: localSettingsProfile ?? pendingTaskScope,
                                    surface: surface, directory: directory)
    }
    private let ownTransport: URLSession?
    var transport: URLSession { ownTransport ?? Self.session.withLock { $0 } }
    private static let session = Mutex(makeSession())

    private static func makeSession() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.urlCredentialStorage = nil
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 40
        c.httpMaximumConnectionsPerHost = 12
        #if !os(watchOS)
        OCTailnetRoute.shared?.apply(to: c)
        #endif
        return URLSession(configuration: c, delegate: OCSessionDelegate(), delegateQueue: nil)
    }

    /// HTTP/2 sends every new request over the connection it already has, even
    /// when that connection stopped answering. Start the next ones on a new
    /// connection, and let prompts and uploads finish on the old one.
    func leaveConnection() {
        guard ownTransport == nil else { return }
        let previous = Self.session.withLock { current in
            defer { current = Self.makeSession() }
            return current
        }
        Task {
            // Starting a request on an invalidated session is a crash, so leave
            // ample time for a caller that already holds this one.
            try? await Task.sleep(for: .seconds(60))
            previous.finishTasksAndInvalidate()
        }
    }

    init(baseURL: URL, token: String, transport: URLSession? = nil, localSettingsProfile: String? = nil) throws {
        guard Self.valid(baseURL), !token.isEmpty, token.utf8.count <= 4096,
              !token.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw OCError("Check the OpenCode address and pairing.")
        }
        self.baseURL = baseURL
        self.ownTransport = transport
        self.localSettingsProfile = localSettingsProfile
        authorization = "Basic " + Data("opencode:\(token)".utf8).base64EncodedString()
    }

    static func valid(_ url: URL) -> Bool {
        guard let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, ["", "/"].contains(url.path),
              url.port.map({ 1...65535 ~= $0 }) ?? true else { return false }
        return url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host))
    }

    static func segment(_ value: String) -> String {
        value.utf8.map { ch in
            switch ch {
            case 48...57, 65...90, 97...122, 45, 95, 126, 46: String(UnicodeScalar(ch))
            default: String(format: "%%%02X", ch)
            }
        }.joined()
    }

    static func location(_ directory: String) -> [String:String] { ["location[directory]":directory] }

    private static func makeRequest(_ baseURL: URL, path: String, query: [String:String]) throws -> URLRequest {
        guard valid(baseURL), path.hasPrefix("/api/") || path.hasPrefix("/auth/connect/"),
              !path.contains(where: { "?#\\\r\n".contains($0) }),
              let decoded = path.removingPercentEncoding,
              !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !decoded.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              let url = URL(string: path, relativeTo: baseURL)?.absoluteURL,
              url.scheme == baseURL.scheme, url.host == baseURL.host, url.port == baseURL.port,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw OCError("OpenCode request address is invalid.")
        }
        if !query.isEmpty {
            parts.percentEncodedQuery = query.sorted(by: { $0.key < $1.key })
                .map { segment($0.key) + "=" + segment($0.value) }.joined(separator: "&")
        }
        guard let endpoint = parts.url else { throw OCError("Check the OpenCode address.") }
        var request = URLRequest(url: endpoint)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return request
    }

    func request(_ path: String, query: [String:String] = [:], savingData: Bool = OCDataSaver.isOn) throws -> URLRequest {
        var request = try Self.makeRequest(baseURL, path: path, query: query)
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        // A busy server takes longer to compress an answer than to send it whole, even over a slow
        // connection, and compressed events fall further and further behind.
        if !savingData { request.setValue("identity", forHTTPHeaderField: "Accept-Encoding") }
        return request
    }

    func webSocketRequest(_ path: String, query: [String:String] = [:]) throws -> URLRequest {
        var req = try request(path, query: query)
        guard let url = req.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw OCError("OpenCode WebSocket address is invalid.")
        }
        switch parts.scheme {
        case "https": parts.scheme = "wss"
        case "http": parts.scheme = "ws"
        default: throw OCError("OpenCode WebSocket scheme is unsupported.")
        }
        guard let endpoint = parts.url else {
            throw OCError("OpenCode WebSocket address is invalid.")
        }
        req.url = endpoint
        // Intentionally never set an Origin header so OpenCode 2.6.6's
        // client-mcp origin check accepts both ws:// and wss:// clients.
        return req
    }

    static func pairingSession(using transport: URLSession?) -> URLSession {
        let configuration = (transport ?? session.withLock { $0 }).configuration
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration, delegate: OCSessionDelegate(), delegateQueue: nil)
    }

    static func redeem(_ code: String, at origin: URL, transport: URLSession? = nil) async throws -> String {
        guard !code.isEmpty, code.utf8.count < 1024, !code.contains("/") else { throw OCError("Check the pairing link.") }
        let request = try makeRequest(origin, path: "/auth/connect/" + segment(code), query: [:])
        let bytes = try await load(request, using: transport ?? session.withLock { $0 })
        guard let token = try JSONDecoder().decode(OCValue.self, from: bytes)["token"].string, !token.isEmpty else {
            throw OCError("OpenCode didn’t issue a pairing token.")
        }
        return token
    }

    func pairingInfo(using session: URLSession) async throws -> OCValue {
        try Self.json(await Self.load(request("/api/info"), using: session))
    }

    /// `waiting` is false for a large read that nobody waits for. It then travels compressed and leaves the
    /// connection to what the owner just opened.
    func get(_ path: String, query: [String:String] = [:], waiting: Bool = true) async throws -> OCValue {
        try Self.json(await Self.load(request(path, query: query, savingData: !waiting || OCDataSaver.isOn), using: transport))
    }

    /// A widget must not present a partial list as an exact total.
    func getWidgetInventory(_ path: String, query: [String: String] = [:], paged: Bool = false) async throws -> OCValue {
        let read = try await inventory(path, query: query, paged: paged)
        guard read.complete else { throw OCError("OpenCode returned an incomplete inventory.") }
        return read.data
    }

    /// Keep partial data usable for the board, but not as proof of an exact count.
    func inventory(_ path: String, query: [String: String] = [:], paged: Bool = false,
                   waiting: Bool = true) async throws -> (data: OCValue, complete: Bool) {
        let (bytes, response) = try await Self.loadResponse(
            request(path, query: query, savingData: !waiting || OCDataSaver.isOn), using: transport)
        let data = try Self.json(bytes)
        let cursor = data["cursor"]
        let complete = Self.isComplete(response) && (cursor == .null || cursor == .object(cursor.object))
            && (paged || cursor["next"] == .null && cursor["previous"] == .null)
        return (data, complete)
    }

    struct LoadedLocations: Equatable, Sendable {
        let directories: Set<String>
        let local: Set<String>
    }

    func loadedLocations() async throws -> LoadedLocations {
        let message = "OpenCode returned an incomplete list of loaded folders."
        let (bytes, response) = try await Self.loadResponse(request("/api/debug/location"), using: transport)
        guard Self.isComplete(response), case let .array(rows) = try Self.json(bytes) else { throw OCError(message) }
        var directories = Set<String>(), local = Set<String>()
        for row in rows {
            guard let directory = row["directory"].string, !directory.isEmpty else { throw OCError(message) }
            directories.insert(directory)
            if row["workspaceID"] == .null { local.insert(directory) }
        }
        return .init(directories: directories, local: local)
    }

    /// Stock OpenCode returns an unpaged array of all currently loaded locations.
    func loadedLocationDirectories() async throws -> Set<String> {
        try await loadedLocations().directories
    }

    enum SessionMediaRead {
        case history
        case message(String)
        case inbox
    }

    /// Only these native reads support returning references instead of attachment bytes.
    /// `waiting` as in `get`.
    func sessionMedia(_ sessionID: String, _ resource: SessionMediaRead, query: [String: String] = [:],
                      waiting: Bool = true) async throws -> OCValue {
        let suffix: String = switch resource {
        case .history: "/message"
        case .message(let id): "/message/" + Self.segment(id)
        case .inbox: "/inbox"
        }
        var req = try request("/api/session/" + Self.segment(sessionID) + suffix, query: query, savingData: !waiting || OCDataSaver.isOn)
        req.setValue("experimental-media-uri", forHTTPHeaderField: "X-OpenCode-Capabilities")
        return try Self.json(await Self.load(req, using: transport))
    }

    @discardableResult
    func send(_ method: String, _ path: String, body: OCValue? = nil, query: [String:String] = [:],
              authSecrets: [String]? = nil, timeout: TimeInterval? = nil) async throws -> OCValue {
        var req = try request(path, query: query)
        req.httpMethod = method
        if let timeout { req.timeoutInterval = timeout }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        return try Self.json(await Self.load(req, using: transport, authSecrets: authSecrets))
    }

    private static func json(_ bytes: Data) throws -> OCValue {
        if bytes.isEmpty { return .null }
        do { return try JSONDecoder().decode(OCValue.self, from: bytes) }
        catch { throw OCError("OpenCode returned an unexpected response for this request.") }
    }

    func data(_ path: String, query: [String:String] = [:]) async throws -> Data {
        try await Self.load(request(path, query: query), using: transport)
    }

    func download(_ path: String) async throws -> URL {
        let (url, response) = try await transport.download(for: request(path))
        do {
            try Self.check(response)
            try Task.checkCancellation()
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    @discardableResult
    func upload(_ data: Data, to path: String, query: [String:String], contentType: String = "application/octet-stream") async throws -> OCValue {
        var req = try request(path, query: query)
        req.httpMethod = "POST"
        req.httpBody = data
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        let bytes = try await Self.load(req, using: transport)
        return bytes.isEmpty ? .null : try JSONDecoder().decode(OCValue.self, from: bytes)
    }

    /// Open the event stream. A connection that stops answering while the
    /// device sleeps must fail here, not after the stream's idle allowance.
    func events(openingWithin limit: TimeInterval, types: [String] = []) async throws -> (URLSession.AsyncBytes, URLResponse) {
        var req = try request("/api/event")
        if !types.isEmpty {
            guard let url = req.url, var endpoint = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw OCError("OpenCode event address is invalid.")
            }
            endpoint.queryItems = types.map { URLQueryItem(name: "types", value: $0) }
            req.url = endpoint.url
        }
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        // OpenCode sends a heartbeat every 15 seconds. Three missed ones mean it stopped answering.
        req.timeoutInterval = 45
        return try await withThrowingTaskGroup(of: (URLSession.AsyncBytes, URLResponse).self) { [req, transport] group in
            group.addTask { try await transport.bytes(for: req) }
            group.addTask {
                try await Task.sleep(for: .seconds(limit))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let opened = try await group.next() else { throw CancellationError() }
            return opened
        }
    }

    private static func load(_ request: URLRequest, using session: URLSession, authSecrets: [String]? = nil) async throws -> Data {
        try await loadResponse(request, using: session, authSecrets: authSecrets).0
    }

    private static func isComplete(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200 && http.value(forHTTPHeaderField: "Content-Range") == nil
            && http.value(forHTTPHeaderField: "Link") == nil
    }

    private static func loadResponse(_ request: URLRequest, using session: URLSession,
                                     authSecrets: [String]? = nil) async throws -> (Data, URLResponse) {
        var req = request
        if let readTimeout, req.httpMethod == "GET" { req.timeoutInterval = readTimeout }
        let (bytes, response): (Data, URLResponse)
        if let readAdmission {
            (bytes, response) = try await readAdmission.data(for: req, using: session)
        } else {
            (bytes, response) = try await session.data(for: req)
        }
        // Stock distinguishes a stopped or absent plugin from an installed older one.
        // Don't expose arbitrary plugin error text to users.
        if (response as? HTTPURLResponse)?.statusCode == 400, req.url?.path.hasPrefix("/api/rpc/") == true,
           let body = try? json(bytes), body["_tag"].string == "RpcError" {
            if body["type"].string == "rpc.unavailable" {
                throw OCError("This plugin is unavailable on the server.", status: 400, rpcUnavailable: true)
            }
            if body["type"].string == "rpc.method_not_found" {
                throw OCError("This plugin doesn’t support that setting.", status: 400, rpcMethodMissing: true)
            }
        }
        if (response as? HTTPURLResponse)?.statusCode == 400, req.url?.path == "/api/rpc/unbound.artifacts/submitReview",
           let body = try? json(bytes), body["_tag"].string == "RpcError", body["type"].string == "review_not_admitted" {
            throw OCError("The mockup decision was not sent.", status: 400, reviewNotAdmitted: true)
        }
        let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
        let isPromptPost = req.httpMethod == "POST" && req.url?.path.hasPrefix("/api/session/") == true
            && req.url?.lastPathComponent == "prompt"
        let promptRequestFailed = isPromptPost && httpStatus >= 400
        let sessionCreationRefused = req.httpMethod == "POST" && req.url?.path == "/api/session"
            && (400..<500).contains(httpStatus) && httpStatus != 408 && httpStatus != 429
        var missingSessionID: String?
        if httpStatus == 404, let body = try? json(bytes) {
            let tag = body["_tag"].string
            if tag == "LocationNotFoundError" {
                throw OCError("This folder isn’t on the server anymore.", status: 404, folderMissing: true,
                              promptRequestFailed: promptRequestFailed, sessionCreationRefused: sessionCreationRefused)
            }
            if tag == "PermissionNotFoundError", let request = body["requestID"].string,
               req.url?.path.contains("/permission/" + segment(request)) == true {
                throw OCError("This request no longer waits for an answer.", status: 404, permissionMissing: true)
            }
            if tag == "MessageNotFoundError", let session = body["sessionID"].string,
               let message = body["messageID"].string,
               req.url?.path == "/api/session/" + segment(session) + "/message/" + segment(message) {
                throw OCError("OpenCode couldn’t find this message in the conversation.", status: 404, messageMissing: true)
            }
            if tag == "SessionNotFoundError", let session = body["sessionID"].string, !session.isEmpty,
               let url = req.url, let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath {
                let scope = "/api/session/" + segment(session)
                if path == scope || path.hasPrefix(scope + "/") { missingSessionID = session }
            }
        }
        var promptRejected = false
        if isPromptPost, [400, 401, 404, 409].contains(httpStatus),
           let body = try? json(bytes), let tag = body["_tag"].string {
            let session = req.url?.deletingLastPathComponent().lastPathComponent
            promptRejected = (httpStatus == 400 && tag == "InvalidRequestError") ||
                (httpStatus == 401 && tag == "UnauthorizedError") || (httpStatus == 404 && tag == "SessionNotFoundError") ||
                (httpStatus == 409 && tag == "ConflictError" && session.map {
                    body["resource"].string == $0 && body["message"].string == "Session is closed and read-only: " + $0
                } == true)
        }
        try check(response, body: bytes, missingSessionID: missingSessionID, promptRejected: promptRejected,
                  promptRequestFailed: promptRequestFailed, sessionCreationRefused: sessionCreationRefused) {
            guard let authSecrets else { return nil }
            return OCSignInReason.response(bytes, hiding: authSecrets, authorization: req.value(forHTTPHeaderField: "Authorization"))
        }
        return (bytes, response)
    }

    private static func check(_ response: URLResponse, body: Data? = nil, missingSessionID: String? = nil, promptRejected: Bool = false,
                              promptRequestFailed: Bool = false, sessionCreationRefused: Bool = false,
                              reason: () -> String? = { nil }) throws {
        guard let http = response as? HTTPURLResponse else { throw OCError("The server didn’t respond.") }
        guard 200...299 ~= http.statusCode else {
            let message: String = switch http.statusCode {
            case 501 where OCDemoServer.owns(http.url): OCDemoServer.needsServer
            case 401: "Pair with OpenCode again. The code or token is no longer valid."
            case 403: "OpenCode denied this request. Check the server’s access policy."
            case 404: "OpenCode couldn’t find this item on the connected server."
            case 409: "OpenCode reported a conflict. Refresh before trying again."
            case 429: "OpenCode reported a rate limit. Try again later."
            default: "OpenCode returned HTTP \(http.statusCode)."
            }
            let serverReason = (400...599).contains(http.statusCode) ? reason() : nil
            if http.statusCode == 503, let body, let error = try? json(body),
               error["_tag"].string == "ServiceUnavailableError" {
                throw OCError(message, status: 503, serverReason: serverReason, unavailableService: error["service"].string,
                              promptRequestFailed: promptRequestFailed, sessionCreationRefused: sessionCreationRefused)
            }
            if http.statusCode == 404, let body, (try? json(body))?["_tag"].string == "ArtifactNotFoundError" {
                throw OCError(message, status: 404, artifactMissing: true,
                              promptRequestFailed: promptRequestFailed, sessionCreationRefused: sessionCreationRefused)
            }
            let providerRequest = body.flatMap(providerRequestFailure)
            throw OCError(message, status: http.statusCode, serverReason: serverReason,
                          missingSessionID: missingSessionID, promptRejected: promptRejected,
                          promptRequestFailed: promptRequestFailed, sessionCreationRefused: sessionCreationRefused,
                          providerRequest: providerRequest)
        }
    }

    private static func providerRequestFailure(_ body: Data) -> OCProviderRequestFailure? {
        guard let value = try? json(body), value["_tag"].string == "ProviderRequestError",
              let reason = value["reason"].string, !reason.isEmpty else { return nil }
        return OCProviderRequestFailure(providerID: value["providerID"].string,
                                        reason: reason, status: value["status"].int)
    }
}
