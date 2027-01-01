import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite(.serialized)
struct OCMCPConfigurationConfirmationTests {
    @Test func aSavedConnectionWaitingForActivationDoesNotAskToReloadChats() async throws {
        let fixture = ConfigurationWire.self
        try fixture.state.withLock { $0 = try .init(keepsPrevious: true) }
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [fixture]
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: session))

        do {
            try await OCGlobalConfig(api: api).addServer(name: "servers", url: fixture.endpoint, directory: fixture.project)
            Issue.record("The unscoped configuration never confirmed activation.")
        } catch let pending as OCConfigurationPending {
            let message = try #require(pending.errorDescription)
            #expect(message.localizedCaseInsensitiveContains("saved"))
            #expect(!message.localizedCaseInsensitiveContains("reload"))
        }
        let saved = try fixture.state.withLock { state in
            #expect(state.writes == 1)
            return try OCJSONDocument(state.contents).value
        }
        #expect(saved["mcp"]["servers"]["servers"]["url"].string == fixture.endpoint)
    }

    @Test(arguments: [true, false])
    func waitsForTheUnscopedConfigToReflectAMutation(adding: Bool) async throws {
        let fixture = ConfigurationWire.self
        try fixture.state.withLock { $0 = try .init(hasServer: !adding) }
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [fixture]
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: session))
        let config = OCGlobalConfig(api: api)
        if adding {
            try await config.addServer(name: "servers", url: fixture.endpoint, directory: fixture.project)
        } else {
            let before = try await config.mcpConfiguration(directory: fixture.project)
            let removal = try #require(before.definitions["servers"]?.removal)
            try await config.removeServer(removal, directory: fixture.project)
        }
        let after = try await config.mcpConfiguration(directory: fixture.project)
        if adding {
            #expect(after.definitions["servers"]?.removal?.url == fixture.endpoint)
        } else {
            #expect(after.definitions["servers"] == nil)
        }
        #expect(fixture.state.withLock { $0.writes } == 1)
    }
}

private final class ConfigurationWire: URLProtocol {
    struct State: Sendable {
        var contents: Data
        var previous: OCValue?
        var writes = 0
        let keepsPrevious: Bool

        init(hasServer: Bool = false, keepsPrevious: Bool = false) throws {
            self.keepsPrevious = keepsPrevious
            let servers: OCValue = hasServer ? ["servers": ["type": "remote", "url": .string(ConfigurationWire.endpoint)]] : [:]
            contents = try JSONEncoder().encode(["mcp": ["servers": servers]])
        }

        mutating func configuration(scoped: Bool) throws -> OCValue {
            let current = try OCJSONDocument(contents).value
            let snapshot: OCValue
            if !scoped, let previous {
                // A scoped read and runtime inventory already reflect the write.
                // The next unscoped config read still sees the prior generation.
                snapshot = previous
                if !keepsPrevious { self.previous = nil }
            } else {
                snapshot = current
            }
            return [["type": "document", "path": .string(ConfigurationWire.root + "/opencode.jsonc"), "info": snapshot]]
        }
    }

    static let endpoint = "https://fixture.invalid/mcp"
    static let project = "/fixture/project"
    static let root = "/fixture/.config/opencode"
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
            let (status, bytes) = try Self.state.withLock { state -> (Int, Data) in
                switch (request.httpMethod, url.path, directory) {
                case ("GET", "/api/config", nil), ("GET", "/api/config", Self.project):
                    return (200, try JSONEncoder().encode(state.configuration(scoped: directory != nil)))
                case ("GET", "/api/fs/read/opencode.jsonc", Self.root):
                    return (200, state.contents)
                case ("POST", "/api/experimental/fs/write", Self.root):
                    guard query.contains(URLQueryItem(name: "path", value: "opencode.jsonc")),
                          let newContents = try requestBody() else { return (400, Data()) }
                    state.previous = try OCJSONDocument(state.contents).value
                    state.contents = newContents
                    state.writes += 1
                    return (204, Data())
                case ("GET", "/api/mcp", Self.project):
                    let servers = try OCJSONDocument(state.contents).value["mcp"]["servers"].object
                    let rows: [OCValue] = servers.keys.map { ["name": .string($0), "status": ["status": "disabled"]] }
                    let value: OCValue = ["data": .array(rows), "location": ["directory": .string(Self.project)]]
                    return (200, try JSONEncoder().encode(value))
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
