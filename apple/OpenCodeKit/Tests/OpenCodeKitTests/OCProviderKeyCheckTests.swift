import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

private struct UncheckedSendable<T>: @unchecked Sendable {
    let value: T
}

private final class KeyCheckFixture: URLProtocol {
    enum Reply: Sendable {
        case ok
        case providerError(reason: String, status: Int?)
        case network
    }

    struct GenerateStep: Sendable {
        let reply: Reply
        let holdsUntilReleased: Bool

        init(reply: Reply, holdsUntilReleased: Bool = false) {
            self.reply = reply
            self.holdsUntilReleased = holdsUntilReleased
        }
    }

    private final class HeldGenerate: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (@Sendable () -> Void)?

        init(_ action: @escaping @Sendable () -> Void) { self.action = action }

        func release() {
            lock.lock()
            let action = self.action
            self.action = nil
            lock.unlock()
            action?()
        }
    }

    struct State: Sendable {
        var directory = "/fixture/project"
        var integrations: [OCValue] = [
            ["id": "uncensuredai", "name": "UncensuredAI", "methods": [["type": "key"]], "connections": []]
        ]
        var providers: [OCValue] = [
            ["id": "uncensuredai", "integrationID": "uncensuredai", "name": "UncensuredAI",
             "activation": "enabled", "settings": ["baseURL": "https://uncensuredai.com/v1"]]
        ]
        var models: [OCValue] = [
            ["id": "expensive", "providerID": "uncensuredai", "name": "Expensive", "type": "chat",
             "enabled": true, "cost": [["input": 5, "output": 20]]],
            ["id": "cheap", "providerID": "uncensuredai", "name": "Cheap", "type": "chat",
             "enabled": true, "cost": [["input": 1, "output": 2]]],
        ]
        var reply: Reply = .ok
        var generatePlan: [GenerateStep] = []
        var generateCount = 0
        var generateFinished = 0
        var emptyModelReplies = 0
        var emptyProviderReplies = 0
        var requests: [(method: String, path: String, body: String)] = []
    }

    private static let state = Mutex(State())
    private static let held = Mutex<[HeldGenerate]>([])

    static func reset() {
        state.withLock { $0 = State() }
        held.withLock { $0.removeAll() }
    }
    static func update(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
    static func takeRequests() -> [(method: String, path: String, body: String)] {
        state.withLock { defer { $0.requests = [] }; return $0.requests }
    }
    static func waitForGenerate(_ count: Int) async {
        for _ in 0..<200 {
            if state.withLock({ $0.generateCount >= count }) { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
    static func finishedGenerates() -> Int {
        state.withLock { $0.generateFinished }
    }
    static func waitForHeldGenerate(_ count: Int) async {
        for _ in 0..<1000 {
            if held.withLock({ $0.count }) >= count { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
    static func releaseHeldGenerates() {
        let pending = held.withLock { list -> [HeldGenerate] in
            defer { list.removeAll() }
            return list
        }
        pending.forEach { $0.release() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        let body = Self.bodyText(request)
        let value = Self.state.withLock { state -> State in
            state.requests.append((method, path, body))
            return state
        }
        if method == "POST", path == "/api/experimental/generate/text" {
            let step = Self.state.withLock { state -> GenerateStep in
                state.generateCount += 1
                return state.generatePlan.isEmpty ? GenerateStep(reply: state.reply) : state.generatePlan.removeFirst()
            }
            if step.holdsUntilReleased {
                let box = UncheckedSendable(value: self)
                let reply = step.reply
                let held = HeldGenerate {
                    box.value.respond(reply)
                    Self.state.withLock { $0.generateFinished += 1 }
                }
                Self.held.withLock { $0.append(held) }
            } else {
                respond(step.reply)
                Self.state.withLock { $0.generateFinished += 1 }
            }
            return
        }
        let location: OCValue = ["directory": .string(value.directory)]
        switch (method, path) {
        case ("GET", "/api/integration"):
            respond(200, ["location": location, "data": .array(value.integrations)])
        case ("GET", "/api/provider"):
            let rows = Self.state.withLock { state -> [OCValue] in
                if state.emptyProviderReplies > 0 {
                    state.emptyProviderReplies -= 1
                    return []
                }
                return state.providers
            }
            respond(200, ["location": location, "data": .array(rows)])
        case ("GET", "/api/model"):
            let rows = Self.state.withLock { state -> [OCValue] in
                if state.emptyModelReplies > 0 {
                    state.emptyModelReplies -= 1
                    return []
                }
                return state.models
            }
            respond(200, ["location": location, "data": .array(rows)])
        default:
            respond(404, .null)
        }
    }

    private func respond(_ reply: Reply) {
        switch reply {
        case .ok:
            respond(200, ["data": ["text": "OK"]])
        case .providerError(let reason, let status):
            var error: OCValue = ["_tag": "ProviderRequestError", "providerID": "uncensuredai", "reason": .string(reason),
                                  "message": "fixture refusal"]
            if let status { error["status"] = .number(Decimal(status)) }
            respond(502, error)
        case .network:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
    }

    private func respond(_ status: Int, _ value: OCValue) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let data = try? JSONEncoder().encode(value) { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func bodyText(_ request: URLRequest) -> String {
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                data.append(contentsOf: buffer.prefix(count))
            }
            return String(decoding: data, as: UTF8.self)
        }
        if let data = request.httpBody { return String(decoding: data, as: UTF8.self) }
        return ""
    }
}

@Suite(.serialized)
@MainActor
struct OCProviderKeyCheckTests {
    private let credential = "cred_fixture"

    private func fixtureAPI() throws -> OCAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [KeyCheckFixture.self]
        config.httpMaximumConnectionsPerHost = 6
        let transport = URLSession(configuration: config)
        return try OCAPI(baseURL: #require(URL(string: "https://offline.invalid")), token: "fixture", transport: transport)
    }

    private func freshChecks() -> OCProviderKeyChecks {
        let suite = UserDefaults(suiteName: "OCProviderKeyCheckTests.\(UUID().uuidString)")!
        return OCProviderKeyChecks(defaults: suite, storageKey: "check")
    }

    private func checker(_ api: OCAPI, checks: OCProviderKeyChecks, key: String = "fixture-key",
                         integrationID: String = "uncensuredai", credentialID: String? = nil) -> OCProviderKeyChecker {
        OCProviderKeyChecker(api: api, directory: "/fixture/project", integrationID: integrationID,
                             credentialID: credentialID ?? credential, providerName: "UncensuredAI",
                             key: key, checks: checks)
    }

    private func keyEntry(_ state: OCKeyCheckState, available: Bool = true) -> OCProviderEntry {
        let integration = OCIntegration(["id": "uncensuredai", "connections": [
            ["id": .string(credential), "type": "credential", "method": "key"]
        ]])!
        var entry = OCProviderEntry(id: "uncensuredai", name: "UncensuredAI", integration: integration,
                                    available: available)
        entry.keyCheck = state
        entry.webAddress = "uncensuredai.com"
        return entry
    }

    @Test func acceptedKeyUsesCheapestModelAndRunsOnce() async throws {
        KeyCheckFixture.reset()
        let api = try fixtureAPI()
        let suite = UserDefaults(suiteName: "OCProviderKeyCheckTests.\(UUID().uuidString)")!
        let checks = OCProviderKeyChecks(defaults: suite, storageKey: "check")
        await checker(api, checks: checks).run()
        #expect(checks.record(server: api.pendingTaskScope, integrationID: "uncensuredai", credentialID: credential)?.state == .accepted)
        let requests = KeyCheckFixture.takeRequests()
        #expect(requests.filter { $0.path == "/api/experimental/generate/text" }.count == 1)
        let generate = try #require(requests.first { $0.path == "/api/experimental/generate/text" })
        let body = try JSONDecoder().decode(OCValue.self, from: Data(generate.body.utf8))
        #expect(body["prompt"].string == "Reply with OK.")
        #expect(body["model"]["providerID"].string == "uncensuredai")
        #expect(body["model"]["id"].string == "cheap")
        #expect(!generate.body.contains("fixture-key"))

        await checker(api, checks: checks).run()
        #expect(KeyCheckFixture.takeRequests().filter { $0.path == "/api/experimental/generate/text" }.isEmpty)
        #expect(checks.record(server: api.pendingTaskScope, integrationID: "uncensuredai", credentialID: credential)?.prefixNote == nil)
        let stored = suite.data(forKey: "check") ?? Data()
        #expect(!String(decoding: stored, as: UTF8.self).contains("fixture-key"))
    }

    @Test(arguments: [401, 403, 400])
    func refusedKeyIsNotCalledConnected(_ status: Int) async throws {
        KeyCheckFixture.reset()
        KeyCheckFixture.update { $0.reply = .providerError(reason: "authentication", status: status) }
        let api = try fixtureAPI()
        let checks = freshChecks()
        await checker(api, checks: checks).run()
        #expect(checks.record(server: api.pendingTaskScope, integrationID: "uncensuredai", credentialID: credential)?.state == .refused)
        let requests = KeyCheckFixture.takeRequests()
        #expect(requests.contains { $0.path == "/api/experimental/generate/text" })
        #expect(!requests.contains { $0.path.hasSuffix("/models") })
        let entry = keyEntry(.refused)
        #expect(entry.connectionSummary == "API key not accepted")
        #expect(!entry.hasReadyConnection)
        #expect(entry.keyRejected)
    }

    @Test func networkAndEmptyBalanceAndBusyAreNotRefused() async throws {
        let cases: [(KeyCheckFixture.Reply, OCKeyCheckIssue)] = [
            (.network, .offline),
            (.providerError(reason: "rate_limit", status: 402), .noBalance),
            (.providerError(reason: "rate_limit", status: 429), .busy),
            (.providerError(reason: "overloaded", status: 503), .overloaded),
            (.providerError(reason: "provider", status: nil), .offline),
            (.providerError(reason: "provider", status: 500), .unavailable),
            (.providerError(reason: "invalid_request", status: 400), .unavailable),
        ]
        for (reply, issue) in cases {
            KeyCheckFixture.reset()
            KeyCheckFixture.update { $0.reply = reply }
            let api = try fixtureAPI()
            let checks = freshChecks()
            await checker(api, checks: checks).run()
            let state = checks.record(server: api.pendingTaskScope, integrationID: "uncensuredai", credentialID: credential)?.state
            #expect(state == .inconclusive(issue))
            #expect(state != .refused)
        }
    }

    @Test(arguments: [401, 403])
    func reportedCredentialStatusIsRefusedRegardlessOfReason(_ status: Int) async throws {
        KeyCheckFixture.reset()
        KeyCheckFixture.update { $0.reply = .providerError(reason: "provider", status: status) }
        let api = try fixtureAPI()
        let checks = freshChecks()
        await checker(api, checks: checks).run()
        #expect(checks.record(server: api.pendingTaskScope, integrationID: "uncensuredai", credentialID: credential)?.state == .refused)
    }

    @Test(arguments: [401, 402, 403])
    func quotaReasonWithPaymentStatusIsNoBalanceNotRefused(_ status: Int) async throws {
        KeyCheckFixture.reset()
        KeyCheckFixture.update { $0.reply = .providerError(reason: "rate_limit", status: status) }
        let api = try fixtureAPI()
        let checks = freshChecks()
        await checker(api, checks: checks).run()
        let state = checks.record(server: api.pendingTaskScope, integrationID: "uncensuredai", credentialID: credential)?.state
        #expect(state == .inconclusive(.noBalance))
        #expect(state != .refused)
        #expect(keyEntry(.inconclusive(.noBalance)).hasReadyConnection)
    }

    @Test func modelWithoutCostStillChoosesADeterministicModel() throws {
        let rows: [OCValue] = [
            ["id": "z-model", "providerID": "uncensuredai", "enabled": true],
            ["id": "a-model", "providerID": "uncensuredai", "enabled": true],
            ["id": "disabled", "providerID": "uncensuredai", "enabled": false],
        ]
        let chosen = OCProviderKeyChecker.cheapestModel(in: rows, routes: ["uncensuredai"])
        #expect(chosen == .init(providerID: "uncensuredai", id: "a-model"))
        let none = OCProviderKeyChecker.cheapestModel(in: [], routes: ["uncensuredai"])
        #expect(none == nil)
    }

    @Test func noChatModelIsNotARejectedKey() async throws {
        KeyCheckFixture.reset()
        KeyCheckFixture.update { $0.models = [] }
        let api = try fixtureAPI()
        let checks = freshChecks()
        await checker(api, checks: checks).run()
        #expect(checks.record(server: api.pendingTaskScope, integrationID: "uncensuredai", credentialID: credential)?.state
                == .inconclusive(.noModel))
        let requests = KeyCheckFixture.takeRequests()
        #expect(requests.filter { $0.path == "/api/model" }.count == 3)
    }

    @Test func laggingProviderOrModelListsAreReadAgain() async throws {
        for lagProvider in [false, true] {
            KeyCheckFixture.reset()
            KeyCheckFixture.update { state in
                if lagProvider { state.emptyProviderReplies = 1 } else { state.emptyModelReplies = 1 }
            }
            let api = try fixtureAPI()
            let checks = freshChecks()
            await checker(api, checks: checks).run()
            #expect(checks.record(server: api.pendingTaskScope, integrationID: "uncensuredai", credentialID: credential)?.state == .accepted)
            let requests = KeyCheckFixture.takeRequests()
            let laggingPath = lagProvider ? "/api/provider" : "/api/model"
            #expect(requests.filter { $0.path == laggingPath }.count == 2)
        }
    }

    @Test func oldSavedKeyIsNotShownConnectedUntilChecked() async throws {
        KeyCheckFixture.reset()
        KeyCheckFixture.update { state in
            state.integrations = [
                ["id": "uncensuredai", "name": "UncensuredAI", "methods": [["type": "key"]],
                 "connections": [["id": "cred_old", "type": "credential", "method": "key"]]]
            ]
        }
        let api = try fixtureAPI()
        let server = api.pendingTaskScope
        let shared = OCProviderKeyChecks.shared
        shared.clear(server: server, integrationID: "uncensuredai", credentialID: "cred_old")
        defer { shared.clear(server: server, integrationID: "uncensuredai", credentialID: "cred_old") }
        let service = OCIntegrationAuth(api: api, directory: "/fixture/project")
        let old = try #require(try await service.providers().first { $0.id == "uncensuredai" })
        #expect(old.keyCheck == .unchecked)
        #expect(old.connectionSummary == "API key saved")
        #expect(old.hasReadyConnection)
        #expect(!old.keyRejected)
        #expect(old.webAddress == "uncensuredai.com")
        #expect(KeyCheckFixture.takeRequests().allSatisfy { $0.path != "/api/experimental/generate/text" })

        let sharedChecker = OCProviderKeyChecker(api: api, directory: "/fixture/project", integrationID: "uncensuredai",
                                                 credentialID: "cred_old", providerName: "UncensuredAI",
                                                 key: "fixture-key", checks: shared)
        await sharedChecker.run()
        #expect(shared.record(server: server, integrationID: "uncensuredai", credentialID: "cred_old")?.state == .accepted)
        let checked = try #require(try await service.providers().first { $0.id == "uncensuredai" })
        #expect(checked.keyCheck == .accepted)
        #expect(checked.connectionSummary == "Connected")
        #expect(checked.hasReadyConnection)
    }

    @Test func keyBeginningNamesAKnownSimilarProvider() async throws {
        KeyCheckFixture.reset()
        KeyCheckFixture.update { state in
            state.integrations.append(["id": "openuncensored", "name": "OpenUncensored",
                                       "methods": [["type": "key"]], "connections": []])
            state.providers.append(["id": "openuncensored", "integrationID": "openuncensored", "name": "OpenUncensored",
                                    "activation": "enabled", "settings": ["baseURL": "https://openuncensored.com/v1"]])
        }
        let api = try fixtureAPI()
        let checks = freshChecks()
        await checker(api, checks: checks, key: "ou-test-value").run()
        let note = checks.record(server: api.pendingTaskScope, integrationID: "uncensuredai", credentialID: credential)?.prefixNote
        #expect(note == "Keys starting with ou- are for OpenUncensored.")

        KeyCheckFixture.reset()
        let unknown = freshChecks()
        await checker(api, checks: unknown, key: "ou-test-value").run()
        #expect(unknown.record(server: api.pendingTaskScope, integrationID: "uncensuredai", credentialID: credential)?.prefixNote == nil)

        KeyCheckFixture.update { state in
            state.integrations.append(["id": "openuncensored", "name": "OpenUncensored",
                                       "methods": [["type": "key"]], "connections": []])
        }
        let same = freshChecks()
        await checker(api, checks: same, key: "ou-test-value", integrationID: "openuncensored").run()
        #expect(same.record(server: api.pendingTaskScope, integrationID: "openuncensored", credentialID: credential)?.prefixNote == nil)
    }

    @Test func providerFactsGiveTheAddressAndKnownPrefixOwner() async throws {
        KeyCheckFixture.reset()
        KeyCheckFixture.update { state in
            state.integrations.append(["id": "openuncensored", "name": "OpenUncensored",
                                       "methods": [["type": "key"]], "connections": []])
            state.providers.append(["id": "openuncensored", "integrationID": "openuncensored", "name": "OpenUncensored",
                                    "activation": "enabled", "settings": ["baseURL": "https://openuncensored.com/v1"]])
        }
        let api = try fixtureAPI()
        let entry = keyEntry(.unchecked)
        let facts = try await OCProviderFacts.read(api: api, directory: "/fixture/project", entry: entry)
        #expect(facts.address == "uncensuredai.com")
        #expect(facts.keyPrefixNote(for: "ou-test-value", savedID: "uncensuredai")
                == "Keys starting with ou- are for OpenUncensored.")
        #expect(KeyCheckFixture.takeRequests().contains { $0.path == "/api/integration" })
    }

    @Test func webAddressComesFromOpenCodeDataOnly() throws {
        let row: OCValue = ["settings": ["baseURL": "https://uncensuredai.com/v1"]]
        #expect(OCProviderAddress.host(in: row.object) == "uncensuredai.com")
        #expect(OCProviderAddress.host(from: .string("https://user:pass@uncensuredai.com/v1")) == "uncensuredai.com")
        #expect(OCProviderAddress.host(from: .string("not a url")) == nil)
        #expect(OCProviderAddress.host(from: .null) == nil)
    }

    @Test func acceptedStateSurvivesANewStoreInstance() async throws {
        KeyCheckFixture.reset()
        KeyCheckFixture.update { state in
            state.integrations.append(["id": "openuncensored", "name": "OpenUncensored",
                                       "methods": [["type": "key"]], "connections": []])
        }
        let api = try fixtureAPI()
        let suite = UserDefaults(suiteName: "OCProviderKeyCheckTests.\(UUID().uuidString)")!
        let first = OCProviderKeyChecks(defaults: suite, storageKey: "check")
        await checker(api, checks: first, key: "ou-test-value").run()
        let server = api.pendingTaskScope
        #expect(first.record(server: server, integrationID: "uncensuredai", credentialID: credential)?.state == .accepted)
        #expect(first.record(server: server, integrationID: "uncensuredai", credentialID: credential)?.prefixNote
                == "Keys starting with ou- are for OpenUncensored.")
        let second = OCProviderKeyChecks(defaults: suite, storageKey: "check")
        #expect(second.record(server: server, integrationID: "uncensuredai", credentialID: credential)?.state == .accepted)
        #expect(second.record(server: server, integrationID: "uncensuredai", credentialID: credential)?.prefixNote
                == "Keys starting with ou- are for OpenUncensored.")
    }

    @Test func replacingAKeyWithTheSameCredentialIDChecksAgain() async throws {
        KeyCheckFixture.reset()
        let api = try fixtureAPI()
        let checks = freshChecks()
        await checker(api, checks: checks, key: "old-key").run()
        let server = api.pendingTaskScope
        #expect(checks.record(server: server, integrationID: "uncensuredai", credentialID: credential)?.state == .accepted)
        checks.clear(server: server, integrationID: "uncensuredai", credentialID: credential)
        #expect(checks.record(server: server, integrationID: "uncensuredai", credentialID: credential) == nil)
        KeyCheckFixture.update { $0.reply = .providerError(reason: "authentication", status: 401) }
        await checker(api, checks: checks, key: "new-key").run()
        #expect(checks.record(server: server, integrationID: "uncensuredai", credentialID: credential)?.state == .refused)
    }

    @Test func inconclusiveSavedKeyCanBeCheckedAgainWithoutTheKey() async throws {
        KeyCheckFixture.reset()
        KeyCheckFixture.update { $0.reply = .network }
        let api = try fixtureAPI()
        let checks = freshChecks()
        let server = api.pendingTaskScope
        await checker(api, checks: checks, key: "").run()
        #expect(checks.record(server: server, integrationID: "uncensuredai", credentialID: credential)?.state
                == .inconclusive(.offline))
        KeyCheckFixture.update { $0.reply = .ok }
        await checker(api, checks: checks, key: "").run()
        #expect(checks.record(server: server, integrationID: "uncensuredai", credentialID: credential)?.state == .accepted)
        let requests = KeyCheckFixture.takeRequests()
        #expect(requests.filter { $0.path == "/api/experimental/generate/text" }.count == 2)
    }

    @Test func manualRecheckKeepsThePrefixNote() async throws {
        KeyCheckFixture.reset()
        KeyCheckFixture.update { state in
            state.integrations.append(["id": "openuncensored", "name": "OpenUncensored",
                                       "methods": [["type": "key"]], "connections": []])
            state.providers.append(["id": "openuncensored", "integrationID": "openuncensored", "name": "OpenUncensored",
                                    "activation": "enabled", "settings": ["baseURL": "https://openuncensored.com/v1"]])
        }
        KeyCheckFixture.update { $0.reply = .network }
        let api = try fixtureAPI()
        let checks = freshChecks()
        let server = api.pendingTaskScope
        await checker(api, checks: checks, key: "ou-test-value").run()
        #expect(checks.record(server: server, integrationID: "uncensuredai", credentialID: credential)?.prefixNote
                == "Keys starting with ou- are for OpenUncensored.")
        KeyCheckFixture.update { $0.reply = .ok }
        await checker(api, checks: checks, key: "").run()
        let record = checks.record(server: server, integrationID: "uncensuredai", credentialID: credential)
        #expect(record?.state == .accepted)
        #expect(record?.prefixNote == "Keys starting with ou- are for OpenUncensored.")
    }

    private func staleCheck(old: KeyCheckFixture.Reply, new: KeyCheckFixture.Reply,
                            expected: OCKeyCheckState) async throws {
        KeyCheckFixture.reset()
        KeyCheckFixture.update { state in
            state.generatePlan = [
                .init(reply: old, holdsUntilReleased: true),
                .init(reply: new),
            ]
        }
        let oldAPI = try fixtureAPI()
        let newAPI = try fixtureAPI()
        let checks = freshChecks()
        let server = oldAPI.pendingTaskScope
        #expect(server == newAPI.pendingTaskScope)
        let oldTask = Task { await checker(oldAPI, checks: checks, key: "old-key").run() }
        await KeyCheckFixture.waitForHeldGenerate(1)
        checks.clear(server: server, integrationID: "uncensuredai", credentialID: credential)
        let newTask = Task { await checker(newAPI, checks: checks, key: "new-key").run() }
        await newTask.value
        #expect(KeyCheckFixture.finishedGenerates() == 1)
        #expect(checks.record(server: server, integrationID: "uncensuredai", credentialID: credential)?.state == expected)
        KeyCheckFixture.releaseHeldGenerates()
        await oldTask.value
        #expect(KeyCheckFixture.finishedGenerates() == 2)
        #expect(checks.record(server: server, integrationID: "uncensuredai", credentialID: credential)?.state == expected)
    }

    @Test func staleAcceptedCheckCannotOverwriteRefusedReplacement() async throws {
        try await staleCheck(old: .ok, new: .providerError(reason: "authentication", status: 401), expected: .refused)
    }

    @Test func staleRefusedCheckCannotOverwriteAcceptedReplacement() async throws {
        try await staleCheck(old: .providerError(reason: "authentication", status: 401), new: .ok, expected: .accepted)
    }

    @Test func refusedKeyCanBeCheckedAgainAndBecomeReady() async throws {
        KeyCheckFixture.reset()
        KeyCheckFixture.update { $0.reply = .providerError(reason: "authentication", status: 403) }
        let api = try fixtureAPI()
        let checks = freshChecks()
        let server = api.pendingTaskScope
        await checker(api, checks: checks, key: "fixture-key").run()
        #expect(checks.record(server: server, integrationID: "uncensuredai", credentialID: credential)?.state == .refused)
        let refused = keyEntry(.refused)
        #expect(!refused.hasReadyConnection)
        #expect(!refused.hasVerifiedConnection)
        #expect(refused.keyRejected)
        #expect(OCSetupChecklistStatus.provider(in: [refused]) == .notConnected)
        #expect(OCProviderResults(entries: [refused], query: "", connectedOnly: true).matches.isEmpty)

        KeyCheckFixture.update { $0.reply = .ok }
        let attempt = try #require(checks.begin(server: server, integrationID: "uncensuredai", credentialID: credential))
        await checker(api, checks: checks, key: "").run(attempt: attempt)
        #expect(checks.record(server: server, integrationID: "uncensuredai", credentialID: credential)?.state == .accepted)
        let accepted = keyEntry(.accepted)
        #expect(accepted.hasReadyConnection)
        #expect(accepted.hasVerifiedConnection)
        #expect(!accepted.keyRejected)
        #expect(accepted.status == "Connected")
        #expect(accepted.connectionSummary == "Connected")
        #expect(accepted.directoryStatus == "Connected")
        #expect(OCSetupChecklistStatus.provider(in: [accepted]) == .ready("UncensuredAI"))
        #expect(OCProviderResults(entries: [accepted], query: "", connectedOnly: true).matches.map(\.id) == ["uncensuredai"])
        #expect(KeyCheckFixture.takeRequests().filter { $0.path == "/api/experimental/generate/text" }.count == 2)
    }

    @Test func savedKeyWithoutCheckStaysReadyButNotGreen() {
        let unchecked = keyEntry(.unchecked)
        #expect(unchecked.connectionSummary == "API key saved")
        #expect(unchecked.directoryStatus == "API key saved")
        #expect(unchecked.hasReadyConnection)
        #expect(!unchecked.keyRejected)
        #expect(OCSetupChecklistStatus.provider(in: [unchecked]) == .ready("UncensuredAI"))

        let inconclusive = keyEntry(.inconclusive(.offline))
        #expect(inconclusive.connectionSummary == "API key saved")
        #expect(inconclusive.hasReadyConnection)
        #expect(OCSetupChecklistStatus.provider(in: [inconclusive]) == .ready("UncensuredAI"))

        let checking = keyEntry(.checking)
        #expect(checking.connectionSummary == "Checking API key…")
        #expect(checking.hasReadyConnection)

        let refused = keyEntry(.refused)
        #expect(refused.connectionSummary == "API key not accepted")
        #expect(!refused.hasReadyConnection)
        #expect(refused.keyRejected)
        #expect(OCSetupChecklistStatus.provider(in: [refused]) == .notConnected)

        let accepted = keyEntry(.accepted)
        #expect(accepted.connectionSummary == "Connected")
        #expect(accepted.hasReadyConnection)
        #expect(accepted.directoryStatus == "Connected")
        #expect(!keyEntry(.accepted, available: false).hasReadyConnection)
    }
}
