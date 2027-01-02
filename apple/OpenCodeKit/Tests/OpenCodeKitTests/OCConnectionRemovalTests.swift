import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite(.serialized)
struct OCConnectionRemovalTests {
    private func graphbanPreset() throws -> OpenCodeMCPPreset {
        let profile = OCBuildProfile(info: ["UnboundPublicRepoURL": "https://github.com/example/unbound"],
                                     bundleIdentifier: "org.example.unbound")
        return try #require(OpenCodeMCPPreset.catalog(profile: profile).first { $0.id == "graphban" })
    }

    private func makeInventory() throws -> OCConnectionInventory {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [RemovalWire.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: session))
        return OCConnectionInventory(api: api, directory: RemovalWire.project)
    }

    @Test func ownServerRemovalDeletesConfigurationBeforeItsOwnStoredSignIn() async throws {
        let fixture = RemovalWire.self
        try fixture.state.withLock {
            $0 = try .init()
        }
        let preset = try graphbanPreset()
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        let removal = OCConnectionRemoval(global: entry, preset: preset,
                                          profile: OCBuildProfile(info: ["UnboundPublicRepoURL": "https://github.com/example/unbound"],
                                                                  bundleIdentifier: "org.example.unbound"))
        #expect(removal.removesSignIn)
        #expect(removal.skillSource?.absoluteString == RemovalWire.skill)
        try await inventory.remove(removal)

        let state = fixture.state.withLock { $0 }
        let writeIndex = try #require(state.requests.firstIndex(of: "POST /api/experimental/fs/write"))
        let deleteIndex = try #require(state.requests.firstIndex(of: "DELETE /api/credential/cred_mcp"))
        #expect(writeIndex < deleteIndex)
        #expect(!state.requests.contains("DELETE /api/credential/cred_provider"))
        #expect(!state.requests.contains("DELETE /api/credential/cred_shared"))
        let after = try OCJSONDocument(state.contents).value
        #expect(after["mcp"]["servers"]["graphban"] == .null)
        #expect(after["skills"] == .null)
        #expect(state.credentials.compactMap { $0["id"].string } == ["cred_provider", "cred_shared"])
    }

    @Test func failedConfigurationRemovalKeepsTheStoredSignIn() async throws {
        let fixture = RemovalWire.self
        try fixture.state.withLock {
            $0 = try .init(failWrites: true)
        }
        let preset = try graphbanPreset()
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        let removal = OCConnectionRemoval(global: entry, preset: preset,
                                          profile: OCBuildProfile(info: ["UnboundPublicRepoURL": "https://github.com/example/unbound"],
                                                                  bundleIdentifier: "org.example.unbound"))
        do {
            try await inventory.remove(removal)
            Issue.record("A failed configuration write must not remove the connection.")
        } catch {}
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
        let after = try OCJSONDocument(state.contents).value
        #expect(after["skills"] != .null)
    }

    @Test func storedSignInStaysWhenAnotherServerStillUsesThatIntegration() async throws {
        let fixture = RemovalWire.self
        try fixture.state.withLock {
            $0 = try .init(extraServers: [
                ["name": "graphban-work", "status": ["status": "connected"], "integrationID": .string("mcp_fixture")],
            ])
        }
        let preset = try graphbanPreset()
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "graphban", url: fixture.endpoint, path: fixture.file)
        let removal = OCConnectionRemoval(global: entry, preset: preset,
                                          profile: OCBuildProfile(info: ["UnboundPublicRepoURL": "https://github.com/example/unbound"],
                                                                  bundleIdentifier: "org.example.unbound"))
        try await inventory.remove(removal)
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_mcp" })
        // The configuration and skill source are still removed.
        let after = try OCJSONDocument(state.contents).value
        #expect(after["mcp"]["servers"]["graphban"] == .null)
        #expect(after["skills"] == .null)
    }

    @Test func hostedConnectionRemovalLeavesItsStoredSignInAlone() async throws {
        let fixture = RemovalWire.self
        try fixture.state.withLock {
            $0 = try .init(server: "figma", url: "https://mcp.figma.com/mcp",
                           skills: [],
                           credentials: [
                               ["id": "cred_figma", "integrationID": "mcp_figma", "value": ["type": "oauth"]],
                           ])
        }
        let figma = try #require(OpenCodeMCPPreset.all.first { $0.id == "figma" })
        let inventory = try makeInventory()
        let entry = OCGlobalMCPEntry(name: "figma", url: "https://mcp.figma.com/mcp", path: fixture.file)
        let removal = OCConnectionRemoval(global: entry, preset: figma)
        #expect(!removal.removesSignIn)
        try await inventory.remove(removal)
        let state = fixture.state.withLock { $0 }
        #expect(!state.requests.contains { $0.hasPrefix("DELETE /api/credential/") })
        #expect(state.credentials.contains { $0["id"].string == "cred_figma" })
        let after = try OCJSONDocument(state.contents).value
        #expect(after["mcp"]["servers"]["figma"] == .null)
    }
}

private final class RemovalWire: URLProtocol {
    struct State: Sendable {
        var contents: Data
        var credentials: [OCValue]
        var extraServers: [OCValue]
        var failWrites: Bool
        var writes = 0
        var requests: [String] = []

        init(server: String = "graphban", url: String = RemovalWire.endpoint, skills: [String] = [RemovalWire.skill],
             credentials: [OCValue] = [
                 ["id": "cred_mcp", "integrationID": "mcp_fixture", "value": ["type": "oauth"]],
                 ["id": "cred_provider", "integrationID": "openscale-plan", "value": ["type": "key"]],
                 ["id": "cred_shared", "integrationID": "company-sso", "value": ["type": "oauth"]],
             ],
             extraServers: [OCValue] = [], failWrites: Bool = false) throws {
            self.extraServers = extraServers
            self.failWrites = failWrites
            self.credentials = credentials
            let config: OCValue = [
                "mcp": ["servers": [server: ["type": "remote", "url": .string(url)]]],
                "skills": .array(skills.map { .string($0) }),
            ]
            contents = try JSONEncoder().encode(config)
        }
    }

    static let endpoint = "https://graphban.example.org/api/mcp"
    static let skill = "https://raw.githubusercontent.com/example/unbound/main/docs/graphban-skill"
    static let root = "/fixture/.config/opencode"
    static let file = root + "/opencode.jsonc"
    static let project = "/fixture/project"
    static let state = Mutex(try! State())

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "fixture.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let directory = query.first { $0.name == "location[directory]" }?.value
            let method = request.httpMethod ?? "GET"
            let (status, bytes) = try Self.state.withLock { state -> (Int, Data) in
                state.requests.append("\(method) \(url.path)")
                switch (method, url.path, directory) {
                case ("GET", "/api/config", nil), ("GET", "/api/config", Self.project):
                    let docs: OCValue = [
                        ["type": "directory", "path": .string(Self.root)],
                        ["type": "document", "path": .string(Self.file), "info": try OCJSONDocument(state.contents).value],
                    ]
                    return (200, try JSONEncoder().encode(docs))
                case ("GET", "/api/fs/read/opencode.jsonc", Self.root):
                    return (200, state.contents)
                case ("POST", "/api/experimental/fs/write", Self.root):
                    guard !state.failWrites,
                          query.contains(URLQueryItem(name: "path", value: "opencode.jsonc")),
                          let newContents = try requestBody() else { return (500, Data()) }
                    state.contents = newContents
                    state.writes += 1
                    return (204, Data())
                case ("GET", "/api/mcp", Self.project):
                    let servers = try OCJSONDocument(state.contents).value["mcp"]["servers"].object
                    var rows: [OCValue] = servers.keys.sorted().map {
                        ["name": .string($0), "status": ["status": "connected"], "integrationID": .string("mcp_fixture")]
                    }
                    rows.append(contentsOf: state.extraServers)
                    let value: OCValue = ["data": .array(rows), "location": ["directory": .string(Self.project)]]
                    return (200, try JSONEncoder().encode(value))
                case ("GET", "/api/credential", nil):
                    let value: OCValue = ["data": .array(state.credentials)]
                    return (200, try JSONEncoder().encode(value))
                case ("DELETE", let path, nil) where path.hasPrefix("/api/credential/"):
                    let id = String(path.dropFirst("/api/credential/".count))
                    state.credentials.removeAll { $0["id"].string == id }
                    return (204, Data())
                default:
                    return (404, Data())
                }
            }
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
                throw URLError(.badServerResponse)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !bytes.isEmpty { client?.urlProtocol(self, didLoad: bytes) }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private func requestBody() throws -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
            if count == 0 { return bytes }
            bytes.append(contentsOf: buffer.prefix(count))
        }
    }
}
