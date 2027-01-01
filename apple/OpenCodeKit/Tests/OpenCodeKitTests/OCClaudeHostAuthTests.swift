import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite(.serialized)
struct OCClaudeHostAuthTests {
    @Test func signedOutUsesOneShortStatusCommandAndRemovesItsOutput() async throws {
        let api = try fixture(.init(exit: 1, output: #"{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}"#))
        let account = try await OCClaudeHostAuth(api: api, directory: directory).status()

        #expect(account == nil)
        let requests = observed()
        #expect(requests.map(\.route) == [
            "POST /api/shell", "GET /api/shell/sh_claude", "GET /api/shell/sh_claude/output", "DELETE /api/shell/sh_claude",
        ])
        #expect(requests.allSatisfy { $0.directory == directory })
        let body = try #require(requests.first?.body)
        let command = try #require(body["command"].string)
        #expect(body == ["command": .string(command), "timeout": 20_000, "metadata": [:]])
        let script = OCClaudeHostAuth.executablePrelude + "\n" + #"exec "$claude" auth status 2>/dev/null"#
        #expect(command == "/bin/sh -c '\(script)'")
        #expect(command.contains("OPENCODE_CLAUDE_PATH"))
        #expect(command.contains("command -v claude"))
        #expect(!command.contains(".credentials.json") && !command.contains("auth login"))
    }

    @Test func missingExecutableIsNotSignedOut() async throws {
        let api = try fixture(.init(exit: 127))
        await #expect(throws: OCClaudeHostAuth.StatusError.missingExecutable) {
            try await OCClaudeHostAuth(api: api, directory: directory).status()
        }
    }

    @Test func statusReturnsOnlySanitizedSubscriptionAccountMetadata() async throws {
        let api = try fixture(.init(exit: 0, output: """
        {"loggedIn":true,"authMethod":"claude.ai","email":"  test@example.invalid  ","fixtureExtra":"ignored"}
        """))
        let account = try #require(await OCClaudeHostAuth(api: api, directory: directory).status())

        #expect(account.email == "test@example.invalid")
        #expect(!observed().contains { $0.route.contains("/api/integration") || $0.route.contains("/api/credential") })
    }

    @Test(arguments: [
        #"{"loggedIn":true,"authMethod":"claude.ai"}"#,
        #"{"loggedIn":true,"authMethod":"claude.ai","email":"person@example.invalid\nother"}"#,
        #"{"loggedIn":true,"authMethod":"claude.ai","email":"not-an-email"}"#,
        #"{"loggedIn":true,"authMethod":"claude.ai","email":"person@\u202Eexample.invalid"}"#,
    ])
    func subscriptionCanBeVerifiedWithoutDisplayableEmail(_ output: String) async throws {
        let api = try fixture(.init(exit: 0, output: output))
        let account = try #require(await OCClaudeHostAuth(api: api, directory: directory).status())

        #expect(account.email == nil)
    }

    @Test(arguments: [
        (0, "unexpected diagnostic"),
        (1, ""),
        (0, #"{"loggedIn":"true","authMethod":"claude.ai"}"#),
        (0, #"{"loggedIn":true}"#),
        (0, #"{"loggedIn":true,"authMethod":"claude.ai","email":17}"#),
        (0, #"{"loggedIn":false,"authMethod":"none"}"#),
        (0, #"{"loggedIn":true,"authMethod":"none"}"#),
        (1, #"{"loggedIn":true,"authMethod":"claude.ai"}"#),
        (124, #"{"loggedIn":true,"authMethod":"claude.ai"}"#),
    ])
    func invalidOrInconsistentStatusNeverVerifies(_ exit: Int, _ output: String) async throws {
        let api = try fixture(.init(exit: exit, output: output))
        await #expect(throws: OCClaudeHostAuth.StatusError.unexpectedStatus) {
            try await OCClaudeHostAuth(api: api, directory: directory).status()
        }
    }

    @Test(arguments: ["api_key", "api_key_helper", "oauth_token", "third_party"])
    func otherAuthenticationNeverVerifiesAsASubscription(_ method: String) async throws {
        let api = try fixture(.init(exit: 0, output: """
        {"loggedIn":true,"authMethod":"\(method)","email":"test@example.invalid"}
        """))
        await #expect(throws: OCClaudeHostAuth.StatusError.notSubscription) {
            try await OCClaudeHostAuth(api: api, directory: directory).status()
        }
    }

    @Test func unavailableServerDoesNotBecomeSignedOutOrWriteALink() async throws {
        let api = try fixture(.init(shellUnavailable: true))
        do {
            _ = try await OCClaudeHostAuth(api: api, directory: directory).status()
            Issue.record("The unavailable server returned an account status")
        } catch let error as OCError {
            #expect(error.status == 503)
        }
        #expect(observed().map(\.route) == ["POST /api/shell"])
    }

    @Test func existingExternalLinkIsPreservedEvenIfItNeedsSignIn() async throws {
        let api = try fixture(.init(connections: [
            Self.connection("cred_active_key", method: "key"),
            Self.connection("cred_another_client", status: "needs_auth"),
        ]))
        let integration = try await OCClaudeHostAuth(api: api, directory: directory).ensureExternalLink()

        #expect(integration.connections.map(\.id) == ["cred_active_key", "cred_another_client"])
        #expect(integration.connections.last?.needsSignIn == true)
        #expect(observed().map(\.route) == ["GET /api/integration/claude-agent"])
    }

    @Test func firstLinkWritesOnlyAFixedExternalReferenceWithoutReplacingTheActiveKey() async throws {
        let api = try fixture(.init(connections: [Self.connection("cred_active_key", method: "key")]))
        let integration = try await OCClaudeHostAuth(api: api, directory: directory).ensureExternalLink()

        #expect(integration.connections.map(\.id) == ["cred_active_key", "cred_unbound_claude_host"])
        let requests = observed()
        #expect(requests.map(\.route) == [
            "GET /api/integration/claude-agent", "POST /api/credential", "GET /api/integration/claude-agent",
        ])
        #expect(requests.filter { $0.route.hasPrefix("GET ") }.allSatisfy { $0.directory == directory })
        let post = try #require(requests.first { $0.route == "POST /api/credential" })
        #expect(post.directory == nil)
        #expect(post.body == [
            "id": "cred_unbound_claude_host", "integrationID": "claude-agent", "label": "Claude Agent",
            "activate": false, "value": ["type": "external", "methodID": "claude-login"],
        ])
    }

    @Test(arguments: [WriteReply.lostAfterSave, .conflictAfterOtherClientSaved, .serverErrorAfterOtherClientSaved])
    func ambiguousCreateIsReconciledWithoutAnotherWrite(_ reply: WriteReply) async throws {
        let api = try fixture(.init(writeReply: reply))
        let auth = OCClaudeHostAuth(api: api, directory: directory)
        let afterCreate = try await auth.ensureExternalLink()
        let afterRetry = try await auth.ensureExternalLink()

        #expect(afterCreate.connections.map(\.id) == ["cred_unbound_claude_host"])
        #expect(afterRetry == afterCreate)
        #expect(observed().map(\.route) == [
            "GET /api/integration/claude-agent", "POST /api/credential",
            "GET /api/integration/claude-agent", "GET /api/integration/claude-agent",
        ])
    }

    @Test func conflictWithNoVisibleExternalLinkDoesNotSucceedOrWriteAgain() async throws {
        let api = try fixture(.init(writeReply: .unrelatedConflict))
        do {
            _ = try await OCClaudeHostAuth(api: api, directory: directory).ensureExternalLink()
            Issue.record("An unavailable link was treated as confirmed")
        } catch let error as OCError {
            #expect(error.status == 409)
        }
        #expect(observed().map(\.route) == [
            "GET /api/integration/claude-agent", "POST /api/credential", "GET /api/integration/claude-agent",
        ])
    }

    @Test func missingAdvertisedMethodDoesNotWrite() async throws {
        let api = try fixture(.init(advertisesMethod: false))
        await #expect(throws: OCError.self) {
            try await OCClaudeHostAuth(api: api, directory: directory).ensureExternalLink()
        }
        #expect(observed().map(\.route) == ["GET /api/integration/claude-agent"])
    }

    @Test func createReceiptWithoutAVisibleLinkDoesNotConfirmTheConnection() async throws {
        let api = try fixture(.init(writeReply: .receiptOnly))
        await #expect(throws: OCError.self) {
            try await OCClaudeHostAuth(api: api, directory: directory).ensureExternalLink()
        }
        #expect(observed().map(\.route) == [
            "GET /api/integration/claude-agent", "POST /api/credential", "GET /api/integration/claude-agent",
        ])
    }

    enum WriteReply: Sendable {
        case saved, lostAfterSave, conflictAfterOtherClientSaved, serverErrorAfterOtherClientSaved, unrelatedConflict, receiptOnly
    }

    private let directory = "/fixture project"

    private func fixture(_ state: Fixture.State) throws -> OCAPI {
        Fixture.state.withLock { $0 = state }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Fixture.self]
        return try OCAPI(baseURL: #require(URL(string: "https://claude-status.invalid")), token: "fixture",
                         transport: URLSession(configuration: configuration))
    }

    private func observed() -> [Fixture.Request] {
        Fixture.state.withLock { $0.requests }
    }

    private static func connection(_ id: String, method: String = "external", status: String = "ok") -> OCValue {
        ["type": "credential", "id": .string(id), "method": .string(method), "status": ["status": .string(status)]]
    }

    private final class Fixture: URLProtocol {
        struct Request: Sendable {
            let route: String
            let directory: String?
            let body: OCValue?
        }

        struct State: Sendable {
            var exit = 0
            var output = ""
            var shellUnavailable = false
            var connections: [OCValue] = []
            var advertisesMethod = true
            var writeReply = WriteReply.saved
            var requests: [Request] = []
        }

        static let state = Mutex(State())

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let url = request.url else { return }
            let route = (request.httpMethod ?? "GET") + " " + url.path
            let directory = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "location[directory]" }?.value
            let body = requestBody().flatMap { try? JSONDecoder().decode(OCValue.self, from: $0) }
            let (status, value) = Self.state.withLock { state -> (Int?, OCValue) in
                state.requests.append(Request(route: route, directory: directory, body: body))
                switch route {
                case "POST /api/shell":
                    if state.shellUnavailable { return (503, .null) }
                    return (200, ["data": ["id": "sh_claude", "status": "running"]])
                case "GET /api/shell/sh_claude":
                    return (200, ["data": ["id": "sh_claude", "status": "exited", "exit": .number(Decimal(state.exit))]])
                case "GET /api/shell/sh_claude/output":
                    let size = OCValue.number(Decimal(state.output.utf8.count))
                    return (200, ["data": ["output": .string(state.output), "cursor": size, "size": size, "truncated": false]])
                case "DELETE /api/shell/sh_claude":
                    return (204, .null)
                case "GET /api/integration/claude-agent":
                    let methods: [OCValue] = state.advertisesMethod ? [["type": "external", "id": "claude-login"]] : []
                    return (200, ["data": ["id": "claude-agent", "methods": .array(methods),
                                            "connections": .array(state.connections)]])
                case "POST /api/credential":
                    if state.writeReply != .unrelatedConflict && state.writeReply != .receiptOnly {
                        state.connections += [OCClaudeHostAuthTests.connection("cred_unbound_claude_host")]
                    }
                    switch state.writeReply {
                    case .saved, .receiptOnly:
                        return (200, ["data": ["id": "cred_unbound_claude_host", "integrationID": "claude-agent",
                                               "label": "Claude Agent", "active": true,
                                               "value": ["type": "external", "methodID": "claude-login"]]])
                    case .lostAfterSave: return (nil, .null)
                    case .conflictAfterOtherClientSaved, .unrelatedConflict: return (409, .null)
                    case .serverErrorAfterOtherClientSaved: return (500, .null)
                    }
                default:
                    return (404, .null)
                }
            }
            guard let status else {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if status != 204, let data = try? JSONEncoder().encode(value) {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        }

        private func requestBody() -> Data? {
            guard let stream = request.httpBodyStream else { return request.httpBody }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 1_024)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { return data }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
    }
}
