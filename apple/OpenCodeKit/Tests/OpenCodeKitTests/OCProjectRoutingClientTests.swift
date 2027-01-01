import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite(.serialized)
struct OCProjectRoutingClientTests {
    private let old = OCModelReference(providerID: "fixture", modelID: "old")
    private let desired = OCModelReference(providerID: "fixture", modelID: "new", variant: "high")

    @Test func normalizedStoredSelectionsNeedNoCatalogOrWrites() async throws {
        var row = RoutingWire.session(model: ["providerID": "fixture", "id": "old", "variant": "default"], agent: "build")
        let expected = try OCSession(raw: row)
        row["model"] = old.native
        let client = try makeClient(.init(session: row))

        let saved = try await client.applyProjectRouting(model: old, agent: "build", to: expected)

        #expect(saved.id == expected.id)
        #expect(RoutingWire.state.withLock { $0.requests == ["GET /api/session/ses_root"] })
    }

    @Test func verifiedNaturalDefaultUsesItsModelBeforeHistoryAndDoesNotPin() async throws {
        let row = RoutingWire.session()
        let client = try makeClient(.init(session: row, defaultAgent: "plan", planModel: desired.native,
                                          history: [RoutingWire.assistant(model: old.native)]))

        let saved = try await client.applyProjectRouting(model: desired, agent: "plan", to: OCSession(raw: row))

        #expect(saved.agent == nil)
        #expect(saved.model == .null)
        #expect(posts.isEmpty)
    }

    @Test(arguments: [true, false])
    func latestAssistantTakesPrecedenceOverNativeFallback(assistantMatches: Bool) async throws {
        let row = RoutingWire.session(agent: "build")
        let requested = assistantMatches ? desired : desired.withVariant(nil)
        let client = try makeClient(.init(session: row, fallback: assistantMatches ? old.native : requested.native, history: [
            ["id": "msg_user", "sessionID": "ses_root", "type": "user", "text": "next"],
            RoutingWire.assistant(model: assistantMatches ? desired.native : old.native),
        ]))

        let saved = try await client.applyProjectRouting(model: requested, agent: nil, to: OCSession(raw: row))

        #expect(saved.agent == "build")
        #expect(saved.model == (assistantMatches ? .null : requested.native))
        #expect(posts.map(\.path) == (assistantMatches ? [] : ["/api/session/ses_root/model"]))
    }

    @Test func emptyHistoryUsesVerifiedNativeFallbackWithoutPinning() async throws {
        let row = RoutingWire.session()
        let client = try makeClient(.init(session: row))
        let saved = try await client.applyProjectRouting(model: old, agent: nil, to: OCSession(raw: row))
        #expect(saved.model == .null)
        #expect(posts.isEmpty)
    }

    @Test func explicitSelectionsWriteOnlyTheExpectedRootWithExactNativeValues() async throws {
        let row = RoutingWire.session(model: old.native, agent: "build")
        let client = try makeClient(.init(session: row, defaultAgent: "plan", planModel: desired.native))

        let saved = try await client.applyProjectRouting(model: desired, agent: "plan", to: OCSession(raw: row))

        #expect(saved.agent == "plan")
        #expect(saved.model == desired.native)
        #expect(posts.map(\.path) == ["/api/session/ses_root/agent", "/api/session/ses_root/model"])
        #expect(posts.map(\.body) == [["agent": "plan"], ["model": desired.native]])
    }

    @Test(arguments: ["id", "directory", "workspace", "missing workspace", "archived", "parent"])
    func changedRootIdentityOrScopeNeverWrites(field: String) async throws {
        var reviewed = RoutingWire.session(model: old.native, agent: "build")
        var current = reviewed
        switch field {
        case "id": current["id"] = "ses_neighbor"
        case "directory": current["location"]["directory"] = "/fixture/neighbor"
        case "workspace": current["location"]["workspaceID"] = "wrk_other"
        case "missing workspace": reviewed["location"]["workspaceID"] = "wrk_reviewed"
        case "archived": current["time"]["archived"] = 1
        default: current["parentID"] = "ses_parent"
        }
        let expected = try OCSession(raw: reviewed)
        let client = try makeClient(.init(session: current))

        await #expect(throws: OCError.self) {
            try await client.applyProjectRouting(model: desired, agent: "plan", to: expected)
        }
        #expect(posts.isEmpty)
    }

    @Test func anExpectedChildIsNotLookedUpOrWritten() async throws {
        var row = RoutingWire.session(model: old.native, agent: "build")
        row["parentID"] = "ses_parent"
        let expected = try OCSession(raw: row)
        let client = try makeClient(.init(session: row))

        await #expect(throws: OCError.self) {
            try await client.applyProjectRouting(model: desired, agent: "plan", to: expected)
        }
        #expect(RoutingWire.state.withLock { $0.requests.isEmpty })
    }

    @Test(arguments: ["agent", "model", "preserved agent"])
    func newerManualSelectionsStopBeforeEitherWrite(field: String) async throws {
        let row = RoutingWire.session(model: old.native, agent: "build")
        var current = row
        if field == "model" { current["model"] = ["providerID": "fixture", "id": "manual"] }
        else { current["agent"] = "manual" }
        let client = try makeClient(.init(session: current))

        await #expect(throws: OCError.self) {
            try await client.applyProjectRouting(model: desired, agent: field == "preserved agent" ? nil : "plan",
                                                 to: OCSession(raw: row))
        }
        #expect(posts.isEmpty)
    }

    @Test func aManualModelChangeBetweenNativeWritesIsNotOverwritten() async throws {
        let row = RoutingWire.session(model: old.native, agent: "build")
        let manual: OCValue = ["providerID": "fixture", "id": "manual"]
        let client = try makeClient(.init(session: row, modelAfterAgentPost: manual))

        await #expect(throws: OCError.self) {
            try await client.applyProjectRouting(model: desired, agent: "plan", to: OCSession(raw: row))
        }

        #expect(RoutingWire.state.withLock { $0.session["model"] } == manual)
        #expect(posts.map(\.path) == ["/api/session/ses_root/agent"])
    }

    @Test(arguments: [true, false])
    func aCommittedWriteWithLostPostResponseOrReadIsNotSubmittedTwice(postTimesOut: Bool) async throws {
        let row = RoutingWire.session(model: old.native, agent: "build")
        let client = try makeClient(.init(session: row, timeoutModelPost: postTimesOut, timeoutModelRead: !postTimesOut))

        let saved = try await client.applyProjectRouting(model: desired, agent: nil, to: OCSession(raw: row))

        #expect(saved.model == desired.native)
        #expect(saved.agent == "build")
        #expect(posts.map(\.path) == ["/api/session/ses_root/model"])
    }

    @Test @MainActor
    func aProjectSaveAndNativeSwitchDoNotDependOnTheActiveInventory() async throws {
        var row = RoutingWire.session(model: old.native, agent: "build")
        row["metadata"] = OCSidebarPresentation().metadata()
        let client = try makeClient(.init(session: row))
        let routing = OCProjectRouting()
        let expected = try OCSession(raw: row)
        var order: [String] = []
        let pending = routing.start(expected: expected, client: client, model: desired, agent: nil, save: {
            order.append("saved")
            return OCFile(directory: RoutingWire.directory, name: "opencode.jsonc", original: nil)
        }, accept: { accepted in
            #expect(accepted.model == self.desired.native)
            order.append("applied")
        })
        let route = try #require(pending)
        #expect(await route.value)
        #expect(order == ["saved", "applied"])
        #expect(posts.map(\.path) == ["/api/session/ses_root/model"])
        #expect(!RoutingWire.state.withLock { $0.requests.contains("GET /api/session/active") })
    }

    @Test func explicitRetrySkipsTheAgentAlreadyAppliedAndWritesOnlyTheUnappliedModel() async throws {
        let row = RoutingWire.session(model: old.native, agent: "build")
        let expected = try OCSession(raw: row)
        let client = try makeClient(.init(session: row, timeoutModelPost: true, discardTimedOutModel: true))

        await #expect(throws: OCModelClient.SessionSelectionUnconfirmed.self) {
            try await client.applyProjectRouting(model: desired, agent: "plan", to: expected)
        }
        #expect(posts.map(\.path) == ["/api/session/ses_root/agent", "/api/session/ses_root/model"])

        let saved = try await client.applyProjectRouting(model: desired, agent: "plan", to: expected)

        #expect(saved.agent == "plan")
        #expect(saved.model == desired.native)
        #expect(posts.map(\.path) == ["/api/session/ses_root/agent", "/api/session/ses_root/model", "/api/session/ses_root/model"])
    }

    @Test func aNativeAgentNoOpDoesNotConfirmAStaleDefault() async throws {
        let row = RoutingWire.session(model: desired.native)
        let expected = try OCSession(raw: row)
        let client = try makeClient(.init(session: row, ignoreAgentPost: true))

        await #expect(throws: OCError.self) {
            try await client.applyProjectRouting(model: desired, agent: "plan", to: expected)
        }
        #expect(posts.map(\.path) == ["/api/session/ses_root/agent"])
        RoutingWire.state.withLock { $0.defaultAgent = "plan" }

        let saved = try await client.applyProjectRouting(model: desired, agent: "plan", to: expected)

        #expect(saved.agent == nil)
        #expect(posts.map(\.path) == ["/api/session/ses_root/agent"])
    }

    @Test func aNativeAgentNoOpIsConfirmedWhenTheScopedDefaultCatchesUp() async throws {
        let row = RoutingWire.session(model: desired.native)
        let client = try makeClient(.init(session: row, ignoreAgentPost: true, defaultAgentAfterPost: "plan"))

        let saved = try await client.applyProjectRouting(model: desired, agent: "plan", to: OCSession(raw: row))

        #expect(saved.agent == nil)
        #expect(saved.model == desired.native)
        #expect(posts.map(\.path) == ["/api/session/ses_root/agent"])
    }

    private var posts: [RoutingWire.Post] { RoutingWire.state.withLock { $0.posts } }

    private func makeClient(_ state: RoutingWire.State) throws -> OCModelClient {
        RoutingWire.state.withLock { $0 = state }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutingWire.self]
        let origin = try #require(URL(string: "https://project-routing.invalid"))
        return try OCModelClient(api: OCAPI(baseURL: origin, token: "fixture-only", transport: URLSession(configuration: config)))
    }
}

private final class RoutingWire: URLProtocol {
    struct Post: Sendable {
        let path: String
        let body: OCValue
    }

    struct State: Sendable {
        var session: OCValue
        var defaultAgent = "build"
        var fallback: OCValue = ["providerID": "fixture", "id": "old"]
        var planModel: OCValue = .null
        var history: [OCValue] = []
        var ignoreAgentPost = false
        var modelAfterAgentPost: OCValue?
        var defaultAgentAfterPost: String?
        var timeoutModelPost = false
        var timeoutModelRead = false
        var discardTimedOutModel = false
        var timeoutNextRead = false
        var requests: [String] = []
        var posts: [Post] = []
    }

    static let state = Mutex(State(session: .null))
    static let directory = "/fixture/project"

    static func session(model: OCValue = .null, agent: String? = nil) -> OCValue {
        var row: OCValue = ["id": "ses_root", "title": "Project", "location": ["directory": .string(directory)],
                            "time": ["created": 1, "updated": 1]]
        row["model"] = model
        if let agent { row["agent"] = .string(agent) }
        return row
    }

    static func assistant(model: OCValue) -> OCValue {
        ["id": "msg_assistant", "sessionID": "ses_root", "type": "assistant", "model": model,
         "agent": "build", "time": ["created": 1, "completed": 2], "content": []]
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "project-routing.invalid", let method = request.httpMethod else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let body = requestBody().flatMap { try? JSONDecoder().decode(OCValue.self, from: $0) } ?? .null
        let (status, payload): (Int, OCValue) = Self.state.withLock { state in
            state.requests.append("\(method) \(url.path)")
            if method == "POST" { state.posts.append(Post(path: url.path, body: body)) }
            if ["/api/agent", "/api/model", "/api/model/default"].contains(url.path) {
                guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .contains(URLQueryItem(name: "location[directory]", value: Self.directory)) == true else { return (400, .null) }
            }
            let location: OCValue = ["directory": .string(Self.directory)]
            switch (method, url.path) {
            case ("GET", "/api/session/active"): return (503, .null)
            case ("GET", "/api/session/ses_root"):
                if state.timeoutNextRead {
                    state.timeoutNextRead = false
                    return (0, .null)
                }
                return (200, ["data": state.session])
            case ("GET", "/api/session/ses_root/message"):
                return (200, ["data": .array(state.history)])
            case ("GET", "/api/model"):
                return (200, ["location": location, "data": [
                    ["providerID": "fixture", "id": "old", "enabled": true],
                    ["providerID": "fixture", "id": "new", "enabled": true, "variants": [["id": "high"]]]
                ]])
            case ("GET", "/api/model/default"):
                return (200, ["location": location, "data": state.fallback])
            case ("GET", "/api/agent"):
                let build: OCValue = ["id": "build", "mode": "primary"]
                let plan: OCValue = ["id": "plan", "mode": "primary", "model": state.planModel]
                return (200, ["location": location, "data": .array(state.defaultAgent == "build" ? [build, plan] : [plan, build])])
            case ("POST", "/api/session/ses_root/agent"):
                if !state.ignoreAgentPost { state.session["agent"] = body["agent"] }
                if let model = state.modelAfterAgentPost { state.session["model"] = model }
                if let agent = state.defaultAgentAfterPost { state.defaultAgent = agent }
                return (204, .null)
            case ("POST", "/api/session/ses_root/model"):
                if !state.timeoutModelPost || !state.discardTimedOutModel { state.session["model"] = body["model"] }
                if state.timeoutModelPost {
                    state.timeoutModelPost = false
                    return (0, .null)
                }
                state.timeoutNextRead = state.timeoutModelRead
                state.timeoutModelRead = false
                return (204, .null)
            default: return (405, .null)
            }
        }
        if status == 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if status != 204, let bytes = try? JSONEncoder().encode(payload) { client?.urlProtocol(self, didLoad: bytes) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read < 0 { return nil }
            if read == 0 { return bytes }
            bytes.append(contentsOf: buffer.prefix(read))
        }
    }
}
