import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import OpenCodeKit

private final class AuthFixture: URLProtocol {
    private struct ResponseState: Sendable {
        var signedIn = false
        var claudeLinked = false
        var unavailable = false
        var keyFailure: OCValue?
        var completionFailure: OCValue?
        var cancelStatus = 204
        var browserHost = "localhost"
    }

    private static let requests = Mutex<[URLRequest]>([])
    private static let responses = Mutex(ResponseState())

    static func reset() {
        responses.withLock { $0 = .init() }
        _ = takeRequests()
    }

    static func setUnavailable(_ unavailable: Bool) {
        responses.withLock { $0.unavailable = unavailable }
    }

    static func restoreClaudeLink() {
        responses.withLock { $0.claudeLinked = true }
    }

    static func reject(key: OCValue? = nil, completion: OCValue? = nil) {
        responses.withLock {
            $0.keyFailure = key
            $0.completionFailure = completion
        }
    }

    static func rejectCancellation(status: Int) {
        responses.withLock { $0.cancelStatus = status }
    }

    static func setBrowserHost(_ host: String) {
        responses.withLock { $0.browserHost = host }
    }

    static func takeRequests() -> [URLRequest] {
        requests.withLock {
            defer { $0 = [] }
            return $0
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.requests.withLock { $0.append(request) }
        let (status, value): (Int, OCValue)
        switch (request.httpMethod, request.url?.path) {
        case ("GET", "/api/integration"):
            (status, value) = (200, ["data": [
                ["id": "openai", "name": "OpenAI", "methods": [
                    ["type": "oauth", "id": "chatgpt-token-sharing", "label": "Sign in with ChatGPT"]
                ], "connections": []],
                ["id": "anthropic", "name": "Anthropic", "methods": [["type": "key"]], "connections": []],
                ["id": "notes", "name": "Notes", "metadata": ["source": "mcp"],
                 "methods": [["type": "oauth", "id": "mcp", "label": "Sign in"]], "connections": []]
            ]])
        case ("GET", "/api/provider"):
            (status, value) = (200, ["data": [["id": "hosted-model", "name": "Hosted model", "activation": "enabled"]]])
        case ("POST", "/api/integration/anthropic/connect/key"):
            (status, value) = Self.responses.withLock { $0.keyFailure.map { (400, $0) } ?? (204, .null) }
        case ("POST", "/api/integration/openai/connect/oauth"):
            (status, value) = (200, ["data": [
                "attemptID": "con_fixture", "mode": "auto", "paste": true, "instructions": "Continue.",
                "url": "https://auth.example.invalid/authorize?state=sample&redirect_uri=http%3A%2F%2F127.0.0.1%3A49499%2Fauth%2Fcallback"
            ]])
        case ("POST", "/api/integration/digitalocean/connect/oauth"):
            let host = Self.responses.withLock { $0.browserHost }
            (status, value) = (200, ["data": [
                "attemptID": "con_host_only", "mode": "auto",
                "url": .string("https://cloud.digitalocean.com/v1/oauth/authorize?response_type=token&state=sample&redirect_uri=http%3A%2F%2F\(host)%3A1456%2Fauth%2Fcallback")
            ]])
        case ("DELETE", "/api/integration/digitalocean/connect/oauth/con_host_only"):
            (status, value) = Self.responses.withLock { ($0.cancelStatus, .null) }
        case ("POST", "/api/integration/openai/connect/oauth/con_fixture/complete"):
            (status, value) = Self.responses.withLock { $0.completionFailure.map { (400, $0) } ?? (204, .null) }
        case ("GET", "/api/integration/openai"):
            let response = Self.responses.withLock { $0 }
            if response.unavailable {
                (status, value) = (503, .null)
            } else {
                let connections: [OCValue] = response.signedIn
                    ? [["type": "credential", "id": "cred_fixture", "method": "oauth", "label": "Fixture account"]]
                    : []
                let state: OCValue = response.signedIn ? [:] : ["status": ["status": "needs_auth"]]
                (status, value) = (200, ["data": [
                    "id": "openai", "name": "OpenAI", "connections": .array(connections), "experimental": state,
                ]])
            }
        case ("GET", "/api/integration/claude-agent"):
            let connections: [OCValue] = Self.responses.withLock { $0.claudeLinked }
                ? [["type": "credential", "id": "cred_claude", "method": "external"]]
                : []
            (status, value) = (200, ["data": [
                "id": "claude-agent", "name": "Claude Agent", "connections": .array(connections),
            ]])
        case ("GET", "/api/integration/openai/connect/oauth/con_fixture"):
            Self.responses.withLock { $0.signedIn = true }
            (status, value) = (200, ["data": ["status": "complete"]])
        case ("DELETE", "/api/integration/openai/connect/oauth/con_fixture"):
            (status, value) = (204, .null)
        default:
            (status, value) = (404, .null)
        }
        let result = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: result, cacheStoragePolicy: .notAllowed)
        if status == 200 || status == 400, let bytes = try? JSONEncoder().encode(value) { client?.urlProtocol(self, didLoad: bytes) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized)
struct IntegrationAuthTests {
    @Test func directSignInOnlySkipsAnUnnecessaryMethodChoice() throws {
        let oauth: OCValue = ["type": "oauth", "id": "browser", "label": "Continue"]
        func method(source: String = "mcp", methods: [OCValue], connected: Bool = false) throws -> OCAuthMethod? {
            let credentials: [OCValue] = connected ? [["type": "credential", "method": "oauth", "id": "cred_test"]] : []
            let integration = try #require(OCIntegration([
                "id": "mcp_fixture", "metadata": ["source": .string(source)],
                "methods": .array(methods), "connections": .array(credentials)
            ]))
            return integration.singleSignInMethod
        }
        #expect(try method(methods: [oauth])?.methodID == "browser")
        #expect(try method(source: "provider", methods: [oauth]) == nil)
        #expect(try method(methods: [oauth], connected: true) == nil)
        #expect(try method(methods: [oauth, ["type": "key"]]) == nil)
        #expect(try method(methods: [["type": "key"]]) == nil)
        #expect(try method(methods: [["type": "oauth", "id": "browser", "form": [["type": "text"]]]]) == nil)
    }

    @Test func usesDirectStockProviderAndOAuthRoutes() async throws {
        AuthFixture.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AuthFixture.self]
        let transport = URLSession(configuration: config)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "https://offline.invalid")), token: "fixture", transport: transport)
        let service = OCIntegrationAuth(api: api, directory: "/project/Private Notes")
        let entries = try await service.providers()
        #expect(entries.map(\.id) == ["openai", "anthropic", "hosted-model"])
        #expect(entries.map(\.installed) == [false, false, true])
        let anthropic = try #require(entries.first(where: { $0.id == "anthropic" })?.integration?.methods.first)
        #expect(anthropic.kind == .key)
        let keyReply = try await service.connect("anthropic", method: anthropic, key: "fixture-key", answers: [:])
        #expect(keyReply == nil)
        let chat = try #require(entries.first?.integration?.methods.first)
        #expect(chat.isChatGPT)
        let attempt = try #require(try await service.connect("openai", method: chat, key: "", answers: [:]))
        let redirect = "http://127.0.0.1:49499/auth/callback?state=sample&code=fixture&client_id=local"
        #expect(attempt.redirectMatches(redirect))
        #expect(!attempt.redirectMatches(redirect.replacingOccurrences(of: "49499", with: "49500")))
        #expect(!attempt.redirectMatches(redirect.replacingOccurrences(of: "sample", with: "another")))
        #expect(!attempt.redirectMatches(redirect + "&state=second"))
        #expect(!attempt.redirectMatches(redirect.replacingOccurrences(of: "/auth/callback", with: "/unexpected")))
        try await service.complete("openai", attemptID: attempt.id, code: redirect)
        #expect(try await service.status("openai", attemptID: attempt.id) == "complete")
        try await service.cancel("openai", attemptID: attempt.id)

        let requests = AuthFixture.takeRequests()
        #expect(requests.count == 7)
        #expect(requests.allSatisfy { request in
            request.value(forHTTPHeaderField: "Authorization") == "Basic b3BlbmNvZGU6Zml4dHVyZQ=="
                && URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
                    == [.init(name: "location[directory]", value: "/project/Private Notes")]
        })
        let keyRequest = try #require(requests.first { $0.url?.path.hasSuffix("/connect/key") == true })
        #expect(try body(keyRequest) == ["key": "fixture-key"])
        let oauth = try #require(requests.first { $0.url?.path.hasSuffix("/connect/oauth") == true })
        #expect(try body(oauth) == ["methodID": "chatgpt-token-sharing"])
        let completion = try #require(requests.first { $0.url?.path.hasSuffix("/complete") == true })
        #expect(try body(completion) == ["code": .string(redirect)])
    }

    @Test func remoteSignInCancelsRatherThanOpeningABrowserThatCannotReturn() async throws {
        AuthFixture.reset()
        defer { AuthFixture.reset() }
        let service = try fixtureService()
        let method = try #require(OCAuthMethod(["type": "oauth", "id": "browser"]))

        await #expect(throws: OCHostBrowserRequired.self) {
            _ = try await service.connect("digitalocean", method: method, key: "", answers: [:])
        }
        let requests = AuthFixture.takeRequests()
        #expect(requests.map(\.httpMethod) == ["POST", "DELETE"])
        #expect(requests.last?.url?.path == "/api/integration/digitalocean/connect/oauth/con_host_only")
        #expect(requests.last?.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }
            == [.init(name: "location[directory]", value: "/fixture/project")])
    }

    @Test(arguments: [404, 503]) func hostBrowserRequirementDoesNotConfirmAnUnconfirmedCancellation(_ status: Int) async throws {
        AuthFixture.reset()
        defer { AuthFixture.reset() }
        AuthFixture.rejectCancellation(status: status)
        let service = try fixtureService()
        let method = try #require(OCAuthMethod(["type": "oauth", "id": "browser"]))

        do {
            _ = try await service.connect("digitalocean", method: method, key: "", answers: [:])
            Issue.record("The unusable attempt should never be returned to the browser.")
        } catch let error as OCHostBrowserRequired {
            #expect(error.localizedDescription.contains("expire"))
        }
        #expect(AuthFixture.takeRequests().map(\.httpMethod) == ["POST", "DELETE"])
    }

    @Test func remoteSignInDoesNotOpenANoncanonicalIPv4Loopback() async throws {
        AuthFixture.reset()
        defer { AuthFixture.reset() }
        AuthFixture.setBrowserHost("127.0.0.2")
        let service = try fixtureService()
        let method = try #require(OCAuthMethod(["type": "oauth", "id": "browser"]))

        await #expect(throws: OCHostBrowserRequired.self) {
            _ = try await service.connect("digitalocean", method: method, key: "", answers: [:])
        }
        #expect(AuthFixture.takeRequests().map(\.httpMethod) == ["POST", "DELETE"])
    }

    @Test func hostBrowserCanStillUseItsOwnLoopback() async throws {
        AuthFixture.reset()
        defer { AuthFixture.reset() }
        let service = try fixtureService()
        let method = try #require(OCAuthMethod(["type": "oauth", "id": "browser"]))

        let attempt = try await service.connect("digitalocean", method: method, key: "", answers: [:], browserOnServer: true)

        #expect(attempt?.id == "con_host_only")
        #expect(AuthFixture.takeRequests().map(\.httpMethod) == ["POST"])
    }

    @Test func digitalOceanOpensItsKeyFormDirectlyOnARemoteHost() throws {
        let integration = try #require(OCIntegration([
            "id": "digitalocean", "methods": [["type": "oauth", "id": "browser"], ["type": "key"],
                                            ["type": "oauth", "id": "device"]],
        ]))
        #expect(integration.directRemoteKey(browserOnServer: false)?.kind == .key)
        #expect(integration.directRemoteKey(browserOnServer: true) == nil)
        #expect(integration.signInMethods(browserOnServer: false).map(\.id) == ["key:", "oauth:device"])
        #expect(integration.signInMethods(browserOnServer: true).map(\.id) == ["oauth:browser", "key:", "oauth:device"])
        let otherProvider = try #require(OCIntegration([
            "id": "poe", "methods": [["type": "oauth", "id": "browser"], ["type": "key"]],
        ]))
        #expect(otherProvider.directRemoteKey(browserOnServer: false) == nil)
    }

    @Test @MainActor func nativeFormOnlySendsApplicableAnswers() {
        let fields: [OCValue] = [
            ["key": "enabled", "type": "boolean"],
            ["key": "region", "type": "string", "required": true,
             "when": [["key": "enabled", "op": "eq", "value": true]]],
            ["key": "defaultOnly", "type": "string", "hidden": true, "default": "stock"],
            ["key": "quantity", "type": "integer"],
        ]
        #expect(OCAuthFields.submission(fields, answers: ["enabled": true]) == nil)
        #expect(OCAuthFields.submission(fields, answers: [
            "enabled": false, "region": "ignored", "quantity": "12", "defaultOnly": "ignored"
        ]) == ["enabled": false, "quantity": 12])
    }

    @Test @MainActor func completedOAuthRefreshSurvivesCancellationOfThePollingTask() async throws {
        AuthFixture.reset()
        defer { AuthFixture.reset() }
        let auth = try fixtureService()
        let status = OCSignInStatus()
        await status.reload(using: auth, integrationID: "openai")
        #expect(status.integration?.needsSignIn == true)
        #expect(status.integration?.connections.isEmpty == true)
        let previous = status.refreshID
        status.pollError = "Previous poll failed."

        let changed = AsyncStream<Void>.makeStream()
        let poll = Task {
            defer { changed.continuation.finish() }
            let result = try await auth.status("openai", attemptID: "con_fixture")
            status.receivedPollStatus(result)
            changed.continuation.yield(())
            try await Task.sleep(for: .seconds(15))
        }
        for await _ in changed.stream { break }
        poll.cancel()
        _ = await poll.result
        #expect(poll.isCancelled)
        #expect(status.refreshID != previous)
        #expect(status.pollError == nil)
        #expect(status.integration == nil)
        #expect(status.loading)

        await status.reload(using: auth, integrationID: "openai")
        #expect(status.integration?.connections.map(\.id) == ["cred_fixture"])
        #expect(status.integration?.needsSignIn == false)
        #expect(!status.loading)
    }

    @Test @MainActor func returningFromAProviderFormReadsTheLatestDeferredRevisionOnce() async throws {
        AuthFixture.reset()
        defer { AuthFixture.reset() }
        let auth = try fixtureService()
        let status = OCSignInStatus()
        let initial: OCSignInStatus.ProviderRevision = .init(scope: 0, revision: 0)
        let intermediate: OCSignInStatus.ProviderRevision = .init(scope: 0, revision: 1)
        let updated: OCSignInStatus.ProviderRevision = .init(scope: 0, revision: 2)
        status.beganProviderRead(initial)
        await status.reload(using: auth, integrationID: "claude-agent")
        #expect(status.integration?.connections.isEmpty == true)
        _ = AuthFixture.takeRequests()

        AuthFixture.restoreClaudeLink()
        #expect(!status.needsProviderRead(OCSignInStatus.overviewRevision(
            intermediate, formOpen: true, browserOpen: false, working: false)))
        let form = OCSignInStatus.overviewRevision(updated, formOpen: true, browserOpen: false, working: false)
        #expect(!status.needsProviderRead(form))
        #expect(AuthFixture.takeRequests().isEmpty)
        let overview = OCSignInStatus.overviewRevision(updated, formOpen: false, browserOpen: false, working: false)
        try #require(status.needsProviderRead(overview))
        status.beganProviderRead(overview)
        await status.reload(using: auth, integrationID: "claude-agent")

        let entry = OCProviderEntry(id: "claude-agent", name: "Claude Agent", integration: status.integration, available: true)
        #expect(entry.claudeMeterCredentialID == "cred_claude")
        #expect(!status.needsProviderRead(overview))
        #expect(AuthFixture.takeRequests().map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }
                == ["GET /api/integration/claude-agent"])
    }

    @Test @MainActor func returningFromAnUnchangedOrAlreadyRefreshedFormDoesNotReadAgain() {
        let status = OCSignInStatus()
        let initial: OCSignInStatus.ProviderRevision = .init(scope: 0, revision: 0)
        status.beganProviderRead(initial)
        #expect(!status.needsProviderRead(OCSignInStatus.overviewRevision(
            initial, formOpen: false, browserOpen: false, working: false)))

        let updated: OCSignInStatus.ProviderRevision = .init(scope: 1, revision: 2)
        #expect(!status.needsProviderRead(OCSignInStatus.overviewRevision(
            updated, formOpen: false, browserOpen: false, working: true)))
        #expect(!status.needsProviderRead(OCSignInStatus.overviewRevision(
            updated, formOpen: false, browserOpen: true, working: false)))
        status.beganProviderRead(updated) // The successful save already refreshed this revision.
        #expect(!status.needsProviderRead(OCSignInStatus.overviewRevision(
            updated, formOpen: false, browserOpen: false, working: false)))
    }

    @Test @MainActor func lateOAuthSubmissionCannotReplaceThePollingOutcome() async {
        let original = OCOAuthSubmissionScope(viewEpoch: UUID(), attemptID: "con_fixture")
        var current: OCOAuthSubmissionScope? = original
        var outcomes: [Result<Void, any Error>] = []

        await original.resolve({
            await Task.yield()
            current = nil
            throw OCError("The native attempt already finished.")
        }, current: { current }) { outcomes.append($0) }
        #expect(outcomes.isEmpty)

        current = original
        await original.resolve({
            await Task.yield()
            current = OCOAuthSubmissionScope(viewEpoch: UUID(), attemptID: original.attemptID)
        }, current: { current }) { outcomes.append($0) }
        #expect(outcomes.isEmpty)

        current = original
        await original.resolve({}, current: { current }) { outcomes.append($0) }
        await original.resolve({
            throw OCError("The current response was rejected.")
        }, current: { current }) { outcomes.append($0) }
        let labels = outcomes.map { outcome in
            switch outcome {
            case .success: "accepted"
            case .failure(let error): error.localizedDescription
            }
        }
        #expect(labels == ["accepted", "The current response was rejected."])
    }

    @Test @MainActor func successfulLoadsAndPollsClearOnlyTheirOwnErrors() async throws {
        AuthFixture.reset()
        defer { AuthFixture.reset() }
        let auth = try fixtureService()
        let status = OCSignInStatus()
        AuthFixture.setUnavailable(true)
        await status.reload(using: auth, integrationID: "openai")
        #expect(status.loadError != nil)
        #expect(!status.loading)
        status.pollError = "Previous poll failed."
        let previous = status.refreshID
        status.receivedPollStatus("pending")
        #expect(status.pollError == nil)
        #expect(status.loadError != nil)
        #expect(status.refreshID == previous)

        status.pollError = "Another poll failed."
        AuthFixture.setUnavailable(false)
        await status.reload(using: auth, integrationID: "openai")
        #expect(status.loadError == nil)
        #expect(status.pollError == "Another poll failed.")
        #expect(status.integration?.id == "openai")
    }

    @Test @MainActor func nativeAuthFormRequiresPreviouslyDeclaredInputDependencies() {
        let early: OCValue = ["key": "region", "type": "string", "required": true,
                              "when": [["key": "enabled", "op": "eq", "value": true]]]
        let later: OCValue = ["key": "enabled", "type": "boolean", "default": true]
        let answers: [String: OCValue] = ["region": "fixture", "enabled": true]
        #expect(OCAuthFields.submission([early, later], answers: answers) == nil)
        #expect(OCAuthFields.submission([later, early], answers: answers) == answers)
        #expect(!OCAuthFields.hasValidFieldOrder([later, later]))
        #expect(!OCAuthFields.hasValidFieldOrder([
            ["key": "enabled", "type": "external", "url": "https://fixture.invalid"], early,
        ]))
        #expect(OCAuthFields.submission([], answers: [:]) == [:])
    }

    @Test @MainActor func openingExternalAuthLinkStillRequiresExplicitAcknowledgment() {
        let key = "external-step"
        let fields: [OCValue] = [
            ["key": .string(key), "type": "external", "url": "https://fixture.invalid/start"],
            ["key": "region", "type": "string", "default": "fixture"],
        ]
        var answers: [String: OCValue] = [:]
        let binding = Binding(get: { answers }, set: { answers = $0 })
        let unopened = OCAuthExternalStep.acknowledgment(key: key, didOpen: false, answers: binding)
        unopened.wrappedValue = true
        #expect(!unopened.wrappedValue)
        #expect(OCAuthFields.submission(fields, answers: answers) == nil)

        let opened = OCAuthExternalStep.acknowledgment(key: key, didOpen: true, answers: binding)
        #expect(!opened.wrappedValue)
        #expect(OCAuthFields.submission(fields, answers: answers) == nil)

        opened.wrappedValue = true
        #expect(OCAuthFields.submission(fields, answers: answers) == [key: true, "region": "fixture"])

        opened.wrappedValue = false
        #expect(OCAuthFields.submission(fields, answers: answers) == nil)
    }

    @Test @MainActor func everyExternalAuthStepRequiresAnExactBooleanAndSafeLink() {
        let fields: [OCValue] = [
            ["key": "first", "type": "external", "url": "https://fixture.invalid/first", "default": true],
            ["key": "second", "type": "external", "url": "https://fixture.invalid/second"],
        ]
        #expect(OCAuthFields.submission(fields, answers: ["second": true]) == nil)
        #expect(OCAuthFields.submission(fields, answers: ["first": true, "second": false]) == nil)
        #expect(OCAuthFields.submission(fields, answers: ["first": "true", "second": true]) == nil)
        #expect(OCAuthFields.submission(fields, answers: ["first": true, "second": true]) == [
            "first": true, "second": true,
        ])
        #expect(OCAuthFields.submission([
            ["key": "unsafe", "type": "external", "url": "http://fixture.invalid/start"],
        ], answers: ["unsafe": true]) == nil)
    }

    @Test @MainActor func nativeAuthFormDropsInactiveCascadingAnswersAndRetainsDefaults() {
        let fields: [OCValue] = [
            ["key": "enabled", "type": "boolean"],
            ["key": "region", "type": "string", "default": "fixture",
             "when": [["key": "enabled", "op": "eq", "value": true]]],
            ["key": "workspace", "type": "string", "required": true,
             "when": [["key": "region", "op": "eq", "value": "fixture"]]],
        ]
        #expect(OCAuthFields.submission(fields, answers: ["enabled": true]) == nil)
        #expect(OCAuthFields.submission(fields, answers: [
            "enabled": true, "workspace": "one",
        ]) == ["enabled": true, "region": "fixture", "workspace": "one"])
        #expect(OCAuthFields.submission(fields, answers: [
            "enabled": false, "workspace": "one", "region": "fixture",
        ]) == ["enabled": false])
    }

    @Test func pastedOAuthStillRequiresExactStockCallbackAndState() throws {
        let attempt = try #require(OCOAuthAttempt([
            "attemptID": "con_fixture", "mode": "auto", "paste": true,
            "url": "https://auth.example.invalid/start?state=sample&redirect_uri=https%3A%2F%2Fcallback.example.invalid",
        ]))
        #expect(attempt.redirectMatches("https://callback.example.invalid?state=sample&code=fixture"))
        for redirect in [
            "https://callback.example.invalid/?state=sample&code=fixture",
            "https://CALLBACK.example.invalid?state=sample&code=fixture",
            "https://callback.example.invalid?state=sample&code=fixture#_=_",
            "https://callback.example.invalid:443?state=sample&code=fixture",
            "https://another.example.invalid?state=sample&code=fixture",
            "https://callback.example.invalid?state=wrong&code=fixture",
            "https://callback.example.invalid?state=sample&state=other&code=fixture",
        ] {
            #expect(!attempt.redirectMatches(redirect))
        }
    }

    @Test func theCodeForTheSignInPageIsReadFromTheInstructions() throws {
        func code(_ instructions: String) throws -> String? {
            try #require(OCOAuthAttempt([
                "attemptID": "con_fixture", "mode": "auto", "instructions": .string(instructions),
                "url": "https://auth.example.invalid/device"
            ])).deviceCode
        }
        #expect(try code("Enter code: ABCD-12345") == "ABCD-12345")
        #expect(try code("Continue in your browser.") == nil)
        #expect(try code("Complete the sign-in for MCP.") == nil)
    }

    @Test @MainActor func keyInputIgnoresEditsWhileSavingAndKeepsTheDraftAfterFailure() {
        var key = "fixture-key"
        var working = false
        let input = OCSignIn.keyInput(Binding(get: { key }, set: { key = $0 }),
                                      working: Binding(get: { working }, set: { working = $0 }))

        working = true
        input.wrappedValue = "typed-replacement"
        input.wrappedValue = "pasted-replacement"
        #expect(key == "fixture-key")

        working = false
        #expect(input.wrappedValue == "fixture-key")
        input.wrappedValue = "next-key"
        #expect(key == "next-key")
    }

    @Test func keyFailureShowsOnlyTheShortReasonWithoutSubmittedSecrets() async throws {
        AuthFixture.reset()
        let service = try fixtureService()
        let method = try #require(OCAuthMethod(["type": "key"]))
        AuthFixture.reject(key: ["_tag": "IntegrationError",
                                 "message": "The key sk-sample and answer answer-secret were refused for fixture."])
        let failure = await #expect(throws: OCError.self) {
            _ = try await service.connect("anthropic", method: method, key: "sk-sample", answers: ["token": "answer-secret"])
        }
        #expect(failure?.status == 400)
        #expect(failure?.serverReason == "The key … and answer … were refused for ….")

        for message in ["sk-sample", String(repeating: "a", count: 181)] {
            AuthFixture.reject(key: ["message": .string(message)])
            let unusable = await #expect(throws: OCError.self) {
                _ = try await service.connect("anthropic", method: method, key: "sk-sample", answers: [:])
            }
            #expect(unusable?.serverReason == nil)
            #expect(unusable?.errorDescription == "OpenCode returned HTTP 400.")
        }

        AuthFixture.reject(key: ["message": "For this request only."])
        let unrelated = await #expect(throws: OCError.self) {
            try await service.api.send("POST", "/api/integration/anthropic/connect/key")
        }
        #expect(unrelated?.status == 400)
        #expect(unrelated?.serverReason == nil)
    }

    @Test @MainActor func browserCompletionCarriesTheReasonWithoutCallbackSecrets() async throws {
        AuthFixture.reset()
        AuthFixture.reject(completion: ["error": ["message": "Code browser%2Bsecret with state state-secret expired."]])
        let service = try fixtureService()
        let scope = OCOAuthSubmissionScope(viewEpoch: UUID(), attemptID: "con_fixture")
        let callback = "http://127.0.0.1:49499/auth/callback?state=state-secret&code=browser%2Bsecret"
        var reason: String?
        await scope.resolve({
            try await service.complete("openai", attemptID: scope.attemptID, code: callback)
        }, current: { scope }) { result in
            if case .failure(let error) = result { reason = (error as? OCError)?.serverReason }
        }
        #expect(reason == "Code … with state … expired.")
    }

    private func fixtureService() throws -> OCIntegrationAuth {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AuthFixture.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://offline.invalid")), token: "fixture",
                            transport: URLSession(configuration: config))
        return OCIntegrationAuth(api: api, directory: "/fixture/project")
    }

    private func body(_ request: URLRequest) throws -> OCValue {
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            let json = try JSONSerialization.jsonObject(with: stream)
            return try JSONDecoder().decode(OCValue.self, from: JSONSerialization.data(withJSONObject: json))
        }
        return try JSONDecoder().decode(OCValue.self, from: #require(request.httpBody))
    }
}
