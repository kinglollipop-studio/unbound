import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@MainActor @Suite(.serialized)
struct OCProviderLoginTerminalTests {
    @Test func lostCreateResponseRecoversTheExactNativeTerminalWithoutStartingAgain() async throws {
        let (api, folder) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        Fixture.reset(folder, loseCreateResponse: true)
        let terminals = OCProviderLoginTerminals(folder: folder)

        let attempt = try await terminals.open(api: api, directory: "/fixture/project")

        #expect(attempt.terminalID == "pty_fixture")
        #expect(Fixture.requests == ["GET /api/config", "GET /api/model", "POST /api/pty", "GET /api/pty"])
        #expect(Fixture.savedBeforeCreate)
    }

    @Test func appRestartRemovesAnAbandonedLoginButDoesNotTouchAnotherShell() async throws {
        let (api, folder) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        Fixture.reset(folder)
        let terminals = OCProviderLoginTerminals(folder: folder)
        _ = try await terminals.open(api: api, directory: "/fixture/project")

        let sameProcessFailures = try await terminals.recover(api: api)
        #expect(sameProcessFailures.isEmpty)
        #expect(Fixture.requests == ["GET /api/config", "GET /api/model", "POST /api/pty"])

        let restarted = OCProviderLoginTerminals(folder: folder)
        let cleanupFailures = try await restarted.recover(api: api)
        #expect(cleanupFailures.isEmpty)
        #expect(Fixture.requests == ["GET /api/config", "GET /api/model", "POST /api/pty", "GET /api/pty", "DELETE /api/pty/pty_fixture"])
        #expect(!Fixture.requests.contains("DELETE /api/pty/pty_other"))
        _ = try await restarted.recover(api: api)
        #expect(Fixture.requests.last == "DELETE /api/pty/pty_fixture")
    }

    @Test func serverOfflineKeepsTheExactReceiptForRetry() async throws {
        let (api, folder) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        Fixture.reset(folder)
        let terminals = OCProviderLoginTerminals(folder: folder)
        let attempt = try await terminals.open(api: api, directory: "/fixture/project")
        Fixture.rejectDelete(true)

        await #expect(throws: OCError.self) {
            try await terminals.close(attempt, api: api)
        }

        Fixture.rejectDelete(false)
        let retried = try await OCProviderLoginTerminals(folder: folder).recover(api: api)
        #expect(retried.isEmpty)
        #expect(Fixture.requests.filter { $0.hasPrefix("DELETE") } == Array(repeating: "DELETE /api/pty/pty_fixture", count: 2))
    }

    @Test func expiredLoginReplayIsRemovedButOrdinaryShellsRemainListed() async throws {
        let (api, folder) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        Fixture.reset(folder)
        let terminals = OCProviderLoginTerminals(folder: folder)
        _ = try await terminals.open(api: api, directory: "/fixture/project")
        let pty = OCPty(api: api, directory: "/fixture/project")
        #expect(try await pty.running().map(\.id) == ["pty_other"])
        Fixture.expireTerminal()

        let cleanup = try await OCProviderLoginTerminals(folder: folder).recover(api: api)

        #expect(cleanup.isEmpty)
        #expect(Fixture.requests.last == "DELETE /api/pty/pty_fixture")
        #expect(try await pty.running().map(\.id) == ["pty_other"])
    }

    @Test func lostDeleteResponseClearsAnAcknowledgedTerminalFromTheReceiptOnRestart() async throws {
        let (api, folder) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        Fixture.reset(folder)
        let terminals = OCProviderLoginTerminals(folder: folder)
        let attempt = try await terminals.open(api: api, directory: "/fixture/project")
        Fixture.loseDeleteResponse()

        await #expect(throws: OCError.self) {
            try await terminals.close(attempt, api: api)
        }

        let restarted = OCProviderLoginTerminals(folder: folder)
        #expect(try await restarted.recover(api: api).isEmpty)
        #expect(Fixture.requests == ["GET /api/config", "GET /api/model", "POST /api/pty", "DELETE /api/pty/pty_fixture", "GET /api/pty"])
        _ = try await restarted.recover(api: api)
        #expect(Fixture.requests.count == 5)
    }

    @Test func lateCreateEventReclaimsOnlyTheExactMarkerAfterAnEmptyScan() async throws {
        let (api, folder) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        Fixture.reset(folder, loseCreateResponse: true, hideTerminal: true)
        let terminals = OCProviderLoginTerminals(folder: folder)
        await #expect(throws: OCError.self) {
            _ = try await terminals.open(api: api, directory: "/fixture/project")
        }
        #expect(Fixture.requests == ["GET /api/config", "GET /api/model", "POST /api/pty", "GET /api/pty"])

        let row = try #require(Fixture.revealTerminal())
        await terminals.reconcileCreation(["id": "pty_other", "command": "/bin/sh", "args": [],
                                           "cwd": "/fixture/project"], api: api)
        #expect(Fixture.requests.count == 4)

        await terminals.reconcileCreation(row, api: api)
        #expect(Fixture.requests == ["GET /api/config", "GET /api/model", "POST /api/pty", "GET /api/pty",
                                     "GET /api/pty", "DELETE /api/pty/pty_fixture"])
        #expect(!terminals.cleanupNeeded(for: api))
    }

    private func fixture() throws -> (OCAPI, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Fixture.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://stock.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: config))
        return (api, folder)
    }

    private final class Fixture: URLProtocol {
        struct State: Sendable {
            var folder: URL?
            var loseCreateResponse = false
            var rejectDelete = false
            var loseDeleteResponse = false
            var hideTerminal = false
            var savedBeforeCreate = false
            var queries: [String] = []
            var row: OCValue?
        }

        private static let state = Mutex(State())
        static var requests: [String] { state.withLock { $0.queries } }
        static var savedBeforeCreate: Bool { state.withLock { $0.savedBeforeCreate } }

        static func reset(_ folder: URL, loseCreateResponse: Bool = false, hideTerminal: Bool = false) {
            state.withLock { $0 = State(folder: folder, loseCreateResponse: loseCreateResponse, hideTerminal: hideTerminal) }
        }

        static func rejectDelete(_ value: Bool) { state.withLock { $0.rejectDelete = value } }
        static func loseDeleteResponse() { state.withLock { $0.loseDeleteResponse = true } }
        static func revealTerminal() -> OCValue? {
            state.withLock { $0.hideTerminal = false; return $0.row }
        }
        static func expireTerminal() {
            state.withLock { $0.row?["status"] = "exited"; $0.row?["exitCode"] = 124 }
        }
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            let verb = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            let body = payload()
            let location: OCValue = ["directory": "/fixture/project"]
            let (status, value): (Int, OCValue) = Self.state.withLock { state in
                state.queries.append(verb + " " + path)
                switch (verb, path) {
                case ("GET", "/api/config"): return (200, [["type": "document", "info": [:]]])
                case ("GET", "/api/model"): return (200, ["location": location, "data": []])
                case ("POST", "/api/pty"):
                    if let folder = state.folder, let contents = FileManager.default.enumerator(atPath: folder.path) {
                        state.savedBeforeCreate = contents.allObjects.contains { ($0 as? String)?.hasSuffix(".json") == true }
                    }
                    let row: OCValue = ["id": "pty_fixture", "command": body["command"], "args": body["args"],
                                        "title": body["title"], "cwd": "/fixture/project", "status": "running"]
                    state.row = row
                    return state.loseCreateResponse ? (503, .null) : (200, ["location": location, "data": row])
                case ("GET", "/api/pty"):
                    let unrelated: OCValue = ["id": "pty_other", "command": "/bin/zsh", "args": [],
                                              "title": state.row?["title"] ?? "Another terminal", "cwd": "/fixture/project",
                                              "status": "running"]
                    let login = state.hideTerminal ? nil : state.row
                    return (200, ["location": location, "data": .array([unrelated] + [login].compactMap { $0 })])
                case ("DELETE", "/api/pty/pty_fixture"):
                    if state.rejectDelete { return (503, .null) }
                    state.row = nil
                    return (state.loseDeleteResponse ? 503 : 204, .null)
                default:
                    return (404, .null)
                }
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if status == 200, let data = try? JSONEncoder().encode(value) { client?.urlProtocol(self, didLoad: data) }
            client?.urlProtocolDidFinishLoading(self)
        }

        private func payload() -> OCValue {
            if let data = request.httpBody { return (try? JSONDecoder().decode(OCValue.self, from: data)) ?? .null }
            guard let stream = request.httpBodyStream else { return .null }
            stream.open()
            defer { stream.close() }
            return (try? JSONDecoder().decode(OCValue.self,
                from: JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: stream)))) ?? .null
        }
    }
}
