import Foundation
import Synchronization

/// The demo's stand-in for a server. It lives in memory and answers requests from `OCDemoStory`.
final class OCDemoServer: Sendable {
    struct Reply: Sendable {
        var status = 200
        var body: Data
        var type = "application/json"

        init(_ value: OCValue, status: Int = 200) {
            self.status = status
            body = (try? JSONEncoder().encode(value)) ?? Data()
        }

        init(page: String) {
            body = Data(page.utf8)
            type = "text/html; charset=utf-8"
        }

        static let unavailable = Reply(["_tag": "DemoUnavailableError", "message": "The demo has no server."], status: 501)
        static let missing = Reply(["_tag": "NotFoundError"], status: 404)
    }

    private struct State: Sendable {
        var story: OCDemoStory
        var streams: [UUID: @Sendable (Data) -> Void] = [:]
        var timers: [UUID: Task<Void, Never>] = [:]
        var closed = false
        var events = 0
        /// Requests the story has no answer for, so a test can name them.
        var unanswered: [String] = []
    }

    static let needsServer = String(localized: "This needs a server. The demo doesn’t connect to one.")
    static let domain = ".demo.invalid"
    let baseURL: URL
    /// The session that every request of the demo goes through.
    let transport: URLSession
    private let host: String
    /// Tests run the same story faster.
    private let pace: Double
    private let state: Mutex<State>

    init(pace: Double = 1, story: OCDemoStory = OCDemoStory()) {
        host = UUID().uuidString.lowercased() + Self.domain
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = host
        baseURL = parts.url ?? URL(filePath: "/")
        self.pace = pace
        state = Mutex(State(story: story))
        transport = URLSession(configuration: OCDemoProtocol.configuration, delegate: OCSessionDelegate(), delegateQueue: nil)
        OCDemoProtocol.servers.withLock { $0[host] = Weak(self) }
    }

    deinit { close() }

    static func owns(_ url: URL?) -> Bool { url?.host?.hasSuffix(domain) == true }

    func close() {
        let timers = state.withLock { state in
            state.closed = true
            state.streams = [:]
            defer { state.timers = [:] }
            return state.timers.values.map { $0 }
        }
        timers.forEach { $0.cancel() }
        OCDemoProtocol.servers.withLock { $0[host] = nil }
        transport.retire()
    }

    var story: OCDemoStory { state.withLock { $0.story } }
    var unanswered: [String] { state.withLock { $0.unanswered } }

    // MARK: Events

    /// Opens the event stream. The first frame tells the app to read everything once.
    func follow(_ id: UUID, _ send: @escaping @Sendable (Data) -> Void) {
        state.withLock { state in
            guard !state.closed else { return }
            state.streams[id] = send
            send(Self.frame(["type": "server.connected", "data": [:]], number: &state.events))
        }
        schedule(heartbeat: id)
    }

    func unfollow(_ id: UUID) {
        state.withLock { $0.streams[id] = nil }
    }

    /// The app gives up on a stream that is silent for 45 seconds.
    private func schedule(heartbeat id: UUID) {
        after(15, paced: false) { server in
            let send = server.state.withLock { $0.streams[id] }
            guard let send else { return }
            send(Data(": heartbeat\n\n".utf8))
            server.schedule(heartbeat: id)
        }
    }

    private func after(_ seconds: Double, paced: Bool = true, _ action: @escaping @Sendable (OCDemoServer) -> Void) {
        let id = UUID(), wait = paced ? seconds * pace : seconds
        state.withLock { state in
            guard !state.closed else { return }
            state.timers[id] = Task { [weak self] in
                guard (try? await Task.sleep(for: .seconds(wait))) != nil, let self else { return }
                let open = self.state.withLock { state in
                    state.timers[id] = nil
                    return !state.closed
                }
                if open { action(self) }
            }
        }
    }

    private static func frame(_ event: OCValue, number: inout Int) -> Data {
        number += 1
        var event = event
        event["id"] = .string("evt_demo_\(number)")
        return Data("data: ".utf8) + ((try? JSONEncoder().encode(event)) ?? Data("{}".utf8)) + Data("\n\n".utf8)
    }

    /// Changes the story, then tells the app. Events keep the order in which the story made them.
    private func tell<Result>(_ change: (inout OCDemoStory) -> (Result, OCDemoStory.Outcome)) -> Result {
        let (result, later) = state.withLock { state in
            let (result, outcome) = change(&state.story)
            for event in outcome.events {
                let frame = Self.frame(event, number: &state.events)
                for send in state.streams.values { send(frame) }
            }
            return (result, outcome.later)
        }
        for next in later {
            after(next.seconds) { server in server.tell { ((), $0.advance(next.beat)) } }
        }
        return result
    }

    private func tell(_ change: (inout OCDemoStory) -> OCDemoStory.Outcome?) -> Bool {
        tell { story in
            guard let outcome = change(&story) else { return (false, .init()) }
            return (true, outcome)
        }
    }

    // MARK: Requests

    func reply(to method: String, _ path: String, query: [String: String], body: OCValue) -> Reply {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.first == "api" else { return .missing }
        let reply = answer(method, Array(parts.dropFirst()), query: query, body: body)
        if reply.status == 501 { state.withLock { $0.unanswered.append("\(method) \(path)") } }
        return reply
    }

    private func answer(_ method: String, _ path: [String], query: [String: String], body: OCValue) -> Reply {
        let story = story
        switch (method, path.first) {
        case ("GET", "info"): return Reply(["version": "2.0.0-demo", "hostname": "Demo"])
        case ("GET", "location"):
            return Reply(["directory": .string(OCDemoContent.directory),
                          "project": ["id": .string(OCDemoContent.projectID), "directory": .string(OCDemoContent.directory)]])
        case ("GET", "debug") where path.last == "location": return Reply([["directory": .string(OCDemoContent.directory)]])
        case ("GET", "project"):
            return Reply(["data": [["id": .string(OCDemoContent.projectID), "worktree": .string(OCDemoContent.directory),
                                    "name": .string(OCDemoContent.project)]]])
        case (_, "session"): return session(method, Array(path.dropFirst()), query: query, body: body, story: story)
        case ("GET", "permission") where path.last == "request": return scoped(story.permission.map { [$0] } ?? [])
        case ("GET", "permission") where path.last == "saved": return scoped(.array(story.saved))
        case ("DELETE", "permission") where path.count == 3 && path[1] == "saved":
            return tell { $0.forget(saved: path[2]) } ? Reply([:]) : .missing
        case ("GET", "form"): return scoped(story.form.map { [$0] } ?? [])
        case ("GET", "model"):
            let model: OCValue = ["providerID": "demo", "id": "prepared-replies", "name": "Prepared replies", "enabled": true, "variants": []]
            return path.last == "default" ? scoped(model) : scoped([model])
        case ("GET", "agent"):
            return scoped([["id": "demo", "name": "Demo", "mode": "primary", "description": "Prepared replies for the sample shop"]])
        case ("GET", "provider"), ("GET", "integration"), ("GET", "skill"), ("GET", "command"), ("GET", "plugin"), ("GET", "websearch"),
             ("GET", "pty"), ("GET", "shell"):
            return path.count == 1 || path.last == "provider" ? scoped([]) : .missing
        case ("GET", "config"):
            return Reply([["type": "directory", "path": "/demo/.config/opencode"]])
        case ("GET", "fs"): return path.dropFirst().first == "read" ? .missing : query["path"] == nil ? scoped([]) : .missing
        case ("GET", "experimental"): return experimental(Array(path.dropFirst()), query: query, story: story)
        case ("POST", "rpc"): return Reply(["_tag": "RpcError", "type": "rpc.unavailable"], status: 400)
        default: return .unavailable
        }
    }

    private func scoped(_ data: OCValue) -> Reply {
        Reply(["location": ["directory": .string(OCDemoContent.directory)], "data": data, "cursor": [:]])
    }

    private func experimental(_ path: [String], query: [String: String], story: OCDemoStory) -> Reply {
        switch path.first {
        case "artifacts":
            guard path.count > 1 else {
                let wanted = query["sessionID"].map { $0 == OCDemoStory.rootID } ?? true
                return scoped(wanted ? story.artifact.map { [$0["info"]] } ?? [] : [])
            }
            guard path[1] == OCDemoContent.artifactID, let artifact = story.artifact else {
                return Reply(["_tag": "ArtifactNotFoundError"], status: 404)
            }
            if path.count == 2 { return scoped(artifact) }
            guard path[2] == "view", path.count == 3 || path.last == "index.html",
                  let page = artifact["files"]["index.html"].string else { return .missing }
            return Reply(page: page)
        case "job", "automation", "machine": return path.count == 1 ? scoped([]) : .missing
        case "session" where path.last == "asset" || path.last == "entries": return scoped([])
        default: return .missing
        }
    }

    private func session(_ method: String, _ path: [String], query: [String: String], body: OCValue, story: OCDemoStory) -> Reply {
        guard let id = path.first else {
            guard method == "GET" else { return .unavailable }
            return Reply(["data": .array(sessions(query, in: story)), "cursor": [:]])
        }
        if id == "active", method == "GET" {
            return Reply(["data": .object(Dictionary(uniqueKeysWithValues: story.active.map { ($0, OCValue.object([:])) }))])
        }
        guard let session = story.session(id), let history = story.history(id) else {
            return Reply(["_tag": "SessionNotFoundError", "sessionID": .string(id)], status: 404)
        }
        let isRoot = id == OCDemoStory.rootID
        switch (method, path.dropFirst().first, path.count) {
        case ("GET", nil, _): return Reply(["data": session])
        case ("PATCH", nil, _):
            guard tell({ $0.rename(id, title: body["title"].string, metadata: body["metadata"]) }) else { return .unavailable }
            return Reply(["data": self.story.root])
        case ("GET", "message", 2): return page(of: history, query)
        case ("GET", "message", 3):
            guard let row = history.first(where: { $0["id"].string == path[2] }) else {
                return Reply(["_tag": "MessageNotFoundError", "sessionID": .string(id), "messageID": .string(path[2])], status: 404)
            }
            return Reply(["data": row])
        case ("GET", "inbox", 2): return Reply(["data": [], "cursor": [:]])
        case ("GET", "permission", 2): return Reply(["data": .array(isRoot ? story.permission.map { [$0] } ?? [] : [])])
        case ("GET", "form", 2): return Reply(["data": .array(isRoot ? story.form.map { [$0] } ?? [] : [])])
        case ("GET", "form", 3):
            guard isRoot, let form = story.form, form["id"].string == path[2] else { return .missing }
            return Reply(["data": form])
        case ("GET", "diff", 2): return Reply(["data": .array(id == OCDemoStory.Work.fix.sessionID || isRoot ? story.diff : [])])
        case ("POST", "view", 2):
            _ = tell { $0.viewed(id, idle: body["idle"].int) }
            return Reply([:])
        case ("POST", "interrupt", 2):
            guard isRoot else { return Reply(["interrupted": false]) }
            return Reply(["interrupted": .bool(tell { $0.stop() })])
        case ("POST", "prompt", 2): return prompt(body, in: id)
        case ("POST", "permission", 4) where path[3] == "reply":
            guard isRoot, tell({ $0.answer(permission: path[2], decision: body["decision"].string ?? "reject") }) else {
                return Reply(["_tag": "PermissionNotFoundError", "requestID": .string(path[2])], status: 404)
            }
            return Reply([:])
        case ("POST", "form", 4) where path[3] == "reply":
            return isRoot && tell({ $0.answer(form: path[2], body["answer"]) }) ? Reply([:]) : .missing
        case ("DELETE", "form", 3):
            return isRoot && tell({ $0.cancel(form: path[2], message: query["message"]) }) ? Reply([:]) : .missing
        default: return .unavailable
        }
    }

    private func sessions(_ query: [String: String], in story: OCDemoStory) -> [OCValue] {
        if query["archived"] == "true" { return [] }
        if let directory = query["directory"], directory != OCDemoContent.directory { return [] }
        return switch query["parentID"] {
        case "null": [story.root]
        case OCDemoStory.rootID: story.children
        case nil: [story.root] + story.children
        default: []
        }
    }

    /// Newest first, in pages, as OpenCode answers `order=desc`.
    private func page(of history: [OCValue], _ query: [String: String]) -> Reply {
        let limit = query["limit"].flatMap { Int($0) } ?? 50, start = query["cursor"].flatMap { Int($0) } ?? 0
        let rows = Array(history.reversed().dropFirst(max(0, start)).prefix(max(1, limit)))
        let next = start + rows.count
        return Reply(["data": .array(rows), "cursor": next < history.count ? ["next": .string(String(next))] : [:]])
    }

    private func prompt(_ body: OCValue, in id: String) -> Reply {
        guard let message = body["id"].string, let text = body["text"].string else {
            return Reply(["_tag": "InvalidRequestError"], status: 400)
        }
        // A task has nothing prepared. Its page says so, and the conversation has the whole story.
        guard id == OCDemoStory.rootID else { return .unavailable }
        _ = tell { $0.send(id: message, text: text, metadata: body["metadata"], files: body["files"]) }
        return Reply(["data": ["id": .string(message), "sessionID": .string(id), "type": "user",
                               "payload": ["text": .string(text), "metadata": body["metadata"]]]])
    }

    private func tell(_ change: (inout OCDemoStory) -> (interrupted: Bool, OCDemoStory.Outcome)) -> Bool {
        tell { story -> (Bool, OCDemoStory.Outcome) in
            let (interrupted, outcome) = change(&story)
            return (interrupted, outcome)
        }
    }

    struct Weak: Sendable {
        weak let server: OCDemoServer?
        init(_ server: OCDemoServer) { self.server = server }
    }
}

/// Takes every request of a demo session, whatever its address, so none of them can reach a network.
final class OCDemoProtocol: URLProtocol {
    static let servers = Mutex<[String: OCDemoServer.Weak]>([:])

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OCDemoProtocol.self]
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return configuration
    }

    /// The client is only used while this request runs. Foundation accepts its calls from any thread.
    private struct Delivery: @unchecked Sendable { let source: OCDemoProtocol }
    private let stream = UUID()
    private var following: OCDemoServer?

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canInit(with task: URLSessionTask) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host, let server = Self.servers.withLock({ $0[host]?.server }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if url.path == "/api/event" {
            following = server
            respond(at: url, status: 200, type: "text/event-stream")
            let delivery = Delivery(source: self)
            server.follow(stream) { delivery.source.client?.urlProtocol(delivery.source, didLoad: $0) }
            return
        }
        let query = Dictionary((parts?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        let body = sent().flatMap { try? JSONDecoder().decode(OCValue.self, from: $0) } ?? .null
        let reply = server.reply(to: request.httpMethod ?? "GET", url.path(percentEncoded: false), query: query, body: body)
        respond(at: url, status: reply.status, type: reply.type)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        following?.unfollow(stream)
        following = nil
    }

    private func respond(at url: URL, status: Int, type: String) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": type, "Cache-Control": "no-store"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    /// Foundation hands a body to a protocol as a stream.
    private func sent() -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0, data.count < 8_000_000 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}