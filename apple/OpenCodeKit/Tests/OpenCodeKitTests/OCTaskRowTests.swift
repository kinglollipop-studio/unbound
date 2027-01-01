import Foundation
import Network
import Synchronization
import Testing
@testable import OpenCodeKit

struct OCTaskRowTests {
    @Test func readsLatestSafeAssistantTextWithoutUsingReasoningOrToolOutput() {
        let messages: [OCValue] = [
            ["type": "user", "content": [["type": "text", "text": "Do not show this prompt."]]],
            ["type": "assistant", "content": [
                ["type": "reasoning", "text": "Do not display this reasoning."],
                ["type": "tool", "name": "shell", "state": ["content": [["type": "text", "text": "Unsuitable output"]]]],
                ["type": "text", "text": "Authorize at https://fixture.invalid/login?code=fixture\nAuthorization: fixture"],
                ["type": "text", "text": "The restored file is ready for review.\nDetails follow."],
            ]],
            ["type": "assistant", "content": [["type": "text", "text": "An older result."]]],
        ]

        let preview = OCTaskRowEvidence.assistant(messages)

        #expect(preview.reply == "The restored file is ready for review.")
        #expect(preview.pulls.isEmpty)
    }

    @Test func omitsSensitivePreviewLinesAndCodeBlocks() {
        let fence = String(repeating: "\u{60}", count: 3)
        #expect(OCTaskRowEvidence.summary("API key: fixture") == nil)
        #expect(OCTaskRowEvidence.summary("Paste device code 123456.") == nil)
        #expect(OCTaskRowEvidence.summary("https://fixture.invalid/?code=fixture") == nil)
        #expect(OCTaskRowEvidence.summary(fence + "\nprivate fixture value\n" + fence + "\nReview complete.") == "Review complete.")
    }

    @Test func aTaskPreviewDoesNotUseQuietTextOrLinksAsEvidence() {
        let messages: [OCValue] = [
            ["type": "assistant", "finish": "stop", "content": [
                ["type": "text", "text": "<qui"],
                ["type": "text", "text": "et>Inventory unchanged. https://github.com/example/project/pull/12</quiet>"],
            ]],
            ["type": "assistant", "finish": "stop", "content": [
                ["type": "text", "text": "The spare key is in the blue drawer."],
            ]],
        ]
        let preview = OCTaskRowEvidence.assistant(messages)
        #expect(preview.reply == "The spare key is in the blue drawer.")
        #expect(preview.pulls.isEmpty)
    }

    @Test func usesDecisionCopyAndNeverItsAnswersOrURLs() throws {
        let form = try #require(OCTaskDecision(sessionID: "ses_task", kind: .form, raw: [
            "id": "form_1", "sessionID": "ses_task", "title": "Choose the shipping date",
            "fields": [["type": "external", "url": "https://fixture.invalid/authorize?state=fixture"]],
            "state": ["answer": ["code": "fixture"]],
        ]))
        #expect(OCTaskRowEvidence.decisionExcerpt(form) == "Choose the shipping date")
        let permission = try #require(OCTaskDecision(sessionID: "ses_task", kind: .permission, raw: [
            "id": "perm_1", "sessionID": "ses_task", "action": "shell", "resources": ["git status\necho second"],
        ]))
        #expect(OCTaskRowEvidence.decisionExcerpt(permission) == "Run a command: git status")
        let secret = try #require(OCTaskDecision(sessionID: "ses_task", kind: .permission, raw: [
            "id": "perm_2", "sessionID": "ses_task", "action": "shell", "resources": ["export API key: fixture"],
        ]))
        #expect(OCTaskRowEvidence.decisionExcerpt(secret) == "Run a command")
    }

    @Test func pullRequestStatusRequiresCanonicalStructuredGithubEvidence() {
        let messages: [OCValue] = [
            ["type": "assistant", "content": [
                receipt("shell", number: 30, url: "https://github.com/example/project/pull/30", draft: false),
                receipt("github_pull_request_read", number: 53, url: "https://github.com/example/project/pull/53", draft: true),
                receipt("github_pull_request_read", number: 1, url: "https://github.com.evil.invalid/example/project/pull/1", draft: true),
                ["type": "text", "text": "PR #22 merged. See https://github.com/example/project/pull/57?token=fixture and https://github.com/example/project/pull/53."],
            ]],
        ]

        let pulls = OCTaskRowEvidence.assistant(messages).pulls

        #expect(pulls.map(\.label) == ["#53 draft", "#57"])
        #expect(pulls.map(\.repository) == ["example/project", "example/project"])
    }

    @Test func latestReceiptWinsWithinOneAssistantTurn() {
        let url = "https://github.com/example/project/pull/53"
        let message: OCValue = ["type": "assistant", "content": [
            receipt("github_create_pull_request", number: 53, url: url, draft: true),
            receipt("github_pull_request_read", number: 53, url: url, draft: false)
        ]]
        #expect(OCTaskRowEvidence.assistant([message]).pulls.map(\.label) == ["#53 open"])
    }

    @Test @MainActor func ageUsesOneCompactTimeUnit() {
        let now = Date(timeIntervalSince1970: 10_000_000)

        #expect(OCTaskRowAge.label(for: now.addingTimeInterval(-2_400), now: now) == "40m")
        #expect(OCTaskRowAge.label(for: now.addingTimeInterval(-7_200), now: now) == "2h")
        #expect(OCTaskRowAge.label(for: now.addingTimeInterval(-10), now: now) == "Now")
    }

    @Test func aWorkingTasksRowIsReadAgainOnlyNowAndThen() throws {
        func key(updated: Int, idle: Int? = nil, id: String = "ses_row") throws -> OCTaskRowReadKey {
            var time: OCValue = ["updated": .number(Decimal(updated))]
            if let idle { time["idle"] = .number(Decimal(idle)) }
            return .init(server: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                         session: try OCSession(raw: ["id": .string(id), "time": time]))
        }
        let short = Duration.milliseconds(220), read = ContinuousClock.Instant.now
        func wait(_ next: OCTaskRowReadKey, _ last: OCTaskRowReadKey?, after passed: Duration, working: Bool = true) -> Duration {
            OCTaskRowReader.wait(before: next, after: last, since: last == nil ? nil : read, working: working, now: read + passed)
        }
        let first = try key(updated: 1), next = try key(updated: 2)
        #expect(wait(first, nil, after: .zero) == short)
        // Each change starts the wait again, so it counts from the last read and still ends.
        #expect(wait(next, first, after: .seconds(10)) == .seconds(50))
        #expect(wait(next, first, after: .seconds(90)) == short)
        // How it ended, and anything about a task that isn't working, shows at once.
        #expect(try wait(key(updated: 2, idle: 2), first, after: .seconds(1)) == short)
        #expect(wait(next, first, after: .seconds(1), working: false) == short)
        #expect(try wait(key(updated: 2, id: "ses_other"), first, after: .seconds(1)) == short)
    }

    @Test func readsOneSmallNativePageAndOneOwnedArtifactThenReusesTheSnapshot() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OCTaskRowWire.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://task-preview.invalid")), token: "fixture",
                            transport: URLSession(configuration: config))
        let client = OCSessionClient(api: api)
        let session = try OCSession(raw: ["id": "ses_pane", "time": ["updated": 1],
                                         "location": ["directory": "/fixture/pane"]])
        let key = OCTaskRowReadKey(server: api.scopeID, session: session)
        let reader = OCTaskRowReader()
        let cold = OCTaskLocationScope(loaded: [])
        #expect(try await reader.read(client, key: key) { cold.mayRead($0) } == nil)
        #expect(OCTaskRowWire.requests.withLock { $0.isEmpty })
        let loaded = OCTaskLocationScope(loaded: ["/fixture/pane"])
        let result = try await reader.read(client, key: key) { loaded.mayRead($0) }
        let preview = try #require(result)
        let cached = try await reader.read(client, key: key) { cold.mayRead($0) }
        #expect(cached?.reply == preview.reply)
        #expect(cached?.artifact?.title == preview.artifact?.title)

        #expect(preview.reply == "The native fixture is ready.")
        #expect(preview.artifact?.title == "Summary")
        #expect(preview.artifact?.excerpt == "The fixture document is ready.")
        let requestPaths = OCTaskRowWire.requests.withLock { $0.map { $0.url?.path ?? "" } }
        #expect(requestPaths == ["/api/session/ses_pane/message", "/api/experimental/artifacts",
                                 "/api/experimental/artifacts/art_owned/view/notes/summary.md"])
        let queries = OCTaskRowWire.requests.withLock { $0.map { $0.url?.query ?? "" } }
        #expect(queries == ["limit=4&order=desc&type=assistant", "sessionID=ses_pane", ""])
        let ranges = OCTaskRowWire.requests.withLock { $0.compactMap { $0.value(forHTTPHeaderField: "Range") } }
        #expect(ranges == ["bytes=0-131071"])
        let historyCapability = OCTaskRowWire.requests.withLock { $0.first?.value(forHTTPHeaderField: "X-OpenCode-Capabilities") }
        #expect(historyCapability == "experimental-media-uri")
        #expect(OCTaskRowWire.requests.withLock { $0.first?.value(forHTTPHeaderField: "Accept-Encoding") } != "identity")
    }

    @Test @MainActor func aRowWaitingForAReadSlotRechecksLocationAfterShutdown() async throws {
        let (started, notices) = AsyncStream<String>.makeStream()
        let server = try await OCQueuedTaskRowServer(started: notices)
        let config = URLSessionConfiguration.ephemeral
        let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:\(server.port.rawValue)")),
                            token: "fixture", transport: URLSession(configuration: config))
        let workspace = OCWorkspace(api: api, profile: "queued-task-preview-fixture")
        defer { workspace.deactivate(); api.transport.retire() }
        defer { server.release(); notices.finish() }
        workspace.isOnline = true
        workspace.taskLocationScope = .init(loaded: ["/fixture/busy", "/fixture/evicted"])
        let reader = OCTaskRowReader()
        func key(_ id: String, _ directory: String) throws -> OCTaskRowReadKey {
            let session = try OCSession(raw: ["id": .string(id), "location": ["directory": .string(directory)]])
            return .init(server: api.scopeID, session: session)
        }
        let busy = try (0..<3).map { try key("ses_busy_\($0)", "/fixture/busy") }
        let inFlight = busy.map { key in
            Task {
                try await reader.read(workspace.client, key: key) { workspace.canReadTaskPreview(in: $0) }
            }
        }
        defer { for task in inFlight { task.cancel() } }
        var observed = started.makeAsyncIterator()
        for _ in busy { _ = try #require(await observed.next()) }

        let target = try key("ses_queued", "/fixture/evicted")
        let (checked, notice) = AsyncStream<Bool>.makeStream()
        defer { notice.finish() }
        let queued = Task {
            try await reader.read(workspace.client, key: target) { directory in
                let readable = workspace.canReadTaskPreview(in: directory)
                notice.yield(readable)
                return readable
            }
        }
        defer { queued.cancel() }
        var checks = checked.makeAsyncIterator()
        #expect(await checks.next() == true)
        workspace.acceptEvent(["type": "location.shutdown", "location": ["directory": "/fixture/evicted"], "data": [:]])
        server.release()
        let preview = try await queued.value
        notice.finish()
        #expect(preview == nil)
        #expect(await checks.next() == false)
        #expect(!server.paths.contains { $0.hasPrefix("/api/session/ses_queued/message?") })
        for task in inFlight { _ = try await task.value }
    }

    @Test func htmlArtifactExcerptSkipsLongStyleBlockAndNeverLeaksUnclosedCSS() {
        let longCSS = String(repeating: "body { margin: 0; color: #333; }\n", count: 200)
        let html = "<!doctype html><html><head><style>\(longCSS)</style></head><body><h1>Report</h1>\n<p>Quarterly results are ready.</p></body></html>"
        #expect(OCTaskRowEvidence.artifactExcerpt(Data(html.utf8), kind: .webPage, skipping: "Report") == "Quarterly results are ready.")

        let hugeCSS = String(repeating: ".panel { padding: 12px; display: flex; }\n", count: 4_000)
        let truncated = "<!doctype html><html><head><style>\(hugeCSS)"
        #expect(OCTaskRowEvidence.artifactExcerpt(Data(truncated.utf8), kind: .webPage, skipping: "Mockup") == nil)
    }

    private func receipt(_ tool: String, number: Int, url: String, draft: Bool) -> OCValue {
        let result = """
        {"number":\(number),"html_url":"\(url)","state":"open","draft":\(draft)}
        """
        return ["type": "tool", "name": .string(tool), "state": [
            "status": "completed", "content": [["type": "text", "text": .string(result)]],
        ]]
    }
}

private final class OCTaskRowWire: URLProtocol {
    static let requests = Mutex<[URLRequest]>([])

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "task-preview.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.requests.withLock { $0.append(request) }
        let bytes: Data
        switch url.path {
        case "/api/session/ses_pane/message":
            bytes = Data(#"{"data":[{"type":"assistant","content":[{"type":"text","text":"The native fixture is ready."}]}]}"#.utf8)
        case "/api/experimental/artifacts":
            bytes = Data(#"{"data":[{"sessionID":"ses_foreign","id":"art_foreign","entry":"secret.md","title":"Foreign"},{"sessionID":"ses_pane","id":"art_owned","title":"Summary","entry":"notes/summary.md","provider":"local"}]}"#.utf8)
        case "/api/experimental/artifacts/art_owned/view/notes/summary.md":
            bytes = Data("# Summary\nThe fixture document is ready.".utf8)
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Length": String(bytes.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class OCQueuedTaskRowServer: Sendable {
    private struct State: Sendable {
        var connections: [(NWConnection, Data)] = []
        var paths: [String] = []
        var released = false
    }

    private final class Requests: Sendable {
        let state = Mutex(State())
    }

    let port: NWEndpoint.Port
    private let listener: NWListener
    private let requests: Requests
    var paths: [String] { requests.state.withLock { $0.paths } }

    init(started: AsyncStream<String>.Continuation,
         route: @escaping @Sendable (String) -> (OCValue, Bool) = { request in
             let path = request.split(separator: "?").first ?? ""
             return (["data": []], path.hasPrefix("/api/session/ses_busy_") && path.hasSuffix("/message"))
         }) async throws {
        let requests = Requests()
        let running = try await OCLoopbackPorts.listen(
            timeout: .seconds(8),
            timeoutError: { (port: NWEndpoint.Port) -> any Error in
                GateFailure("QUEUE_LISTENER_TIMEOUT configuredPort=\(port)")
            }
        ) { listener in
            listener.newConnectionHandler = { conn in
                conn.start(queue: .global())
                Self.readLine(conn) { path in
                    let (response, hold) = route(path)
                    guard let body = try? JSONEncoder().encode(response) else { conn.cancel(); return }
                    let parked = requests.state.withLock { state in
                        state.paths.append(path)
                        guard hold, !state.released else { return false }
                        state.connections.append((conn, body))
                        started.yield(path)
                        return true
                    }
                    if !parked { Self.reply(conn, body: body) }
                }
            }
        }
        self.port = running.port
        self.listener = running.listener
        self.requests = requests
    }

    deinit { listener.cancel() }

    private struct GateFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    func waitForHeld(
        _ count: Int, requests stream: AsyncStream<String>, receipt: AsyncStream<String>.Continuation,
        label: String, connectionLimit: Int
    ) async throws -> [String] {
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            receipt.finish()
        }
        defer { deadline.cancel() }
        var arrived = [String]()
        var iterator = stream.makeAsyncIterator()
        while arrived.count < count, let path = await iterator.next() { arrived.append(path) }
        let kind = arrived.count == count ? "QUEUE_GATE_READY" : "QUEUE_GATE_TIMEOUT"
        let message = "\(kind) \(label) limit=\(connectionLimit) held=\(arrived.count)/\(count) "
            + "arrived=\(arrived.sorted()) allPaths=\(paths.sorted())"
        // These paths are generated by the loopback fixture, with no headers or request bodies.
        FileHandle.standardError.write(Data((message + "\n").utf8))
        guard arrived.count == count else { throw GateFailure(message) }
        return arrived
    }

    func release() {
        let held = requests.state.withLock {
            $0.released = true
            let held = $0.connections
            $0.connections = []
            return held
        }
        for (conn, body) in held { Self.reply(conn, body: body) }
    }

    private static func readLine(_ conn: NWConnection, previous: Data = Data(),
                                 received: @escaping @Sendable (String) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { bytes, _, complete, error in
            let data = previous + (bytes ?? Data())
            if let end = data.firstIndex(of: 10) {
                let line = String(decoding: data[..<end], as: UTF8.self)
                let path = line.split(separator: " ").dropFirst().first
                received(path.map(String.init) ?? "")
            } else if !complete && error == nil && data.count < 8192 {
                readLine(conn, previous: data, received: received)
            } else {
                conn.cancel()
            }
        }
    }

    private static func reply(_ conn: NWConnection, body: Data) {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + body, contentContext: .finalMessage, isComplete: true,
                  completion: .contentProcessed { _ in conn.cancel() })
    }
}
