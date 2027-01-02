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

    @Test func checkingANewLocalAddressDoesNotReplaceAConfiguredProvider() async throws {
        let fixture = ConfigurationWire.self
        let original = Data(#"{"providers":{"ollama":{"settings":{"baseURL":"http://studio.example:11434/v1"}}}}"#.utf8)
        try fixture.state.withLock {
            $0 = try .init()
            $0.contents = original
        }
        let api = try makeAPI()
        let models = OCLocalModels(api: api, directory: fixture.project)
        do {
            _ = try await models.checkAddress(OCLocalRuntime.ollama.defaultAddress, runtime: .ollama)
            Issue.record("An explicitly configured provider must not be replaced.")
        } catch let error as OCError {
            #expect(error.localizedDescription.contains("Nothing was changed"))
        }
        fixture.state.withLock {
            #expect($0.writes == 0)
            #expect($0.contents == original)
        }
    }

    @Test(arguments: [true, false])
    func checkingAnUnavailableLocalAddressRestoresTheOldSettings(fileExists: Bool) async throws {
        let fixture = ConfigurationWire.self
        let original = Data("""
            {
              // Keep this comment and the rest of the owner’s settings.
              "mcp": {}
            }
            """.utf8)
        try fixture.state.withLock {
            $0 = try .init()
            $0.contents = fileExists ? original : Data()
            $0.missingFile = !fileExists
        }
        let api = try makeAPI()
        let models = OCLocalModels(api: api, directory: fixture.project)
        let found = try await models.checkAddress(OCLocalRuntime.omlx.defaultAddress, runtime: .omlx)
        #expect(found.isEmpty)
        try fixture.state.withLock {
            #expect($0.writes == 2)
            if fileExists {
                #expect($0.contents == original)
            } else {
                let restored = try OCJSONDocument($0.contents).value
                #expect(restored == [:])
            }
        }
    }

    @Test func addingAndRemovingAConnectionWithAnAPIKeyKeepsItsHeader() async throws {
        let fixture = ConfigurationWire.self
        try fixture.state.withLock { $0 = try .init() }
        let config = OCGlobalConfig(api: try makeAPI())
        let headers = ["X-API-Key": "gb_sk_fixture"]
        let skill = URL(string: "https://raw.githubusercontent.com/example/unbound/main/docs/graphban-skill")!
        try await config.addServer(name: "graphban", url: "http://localhost:8000/api/mcp",
                                   headers: headers, allowsHTTP: true, skillSource: skill, directory: fixture.project)
        let saved = try await config.mcpConfiguration(directory: fixture.project)
        let definition = try #require(saved.definitions["graphban"])
        #expect(definition.authorization == "API key header")
        #expect(definition.removal?.url == "http://localhost:8000/api/mcp")
        let before = try fixture.state.withLock { state in
            #expect(state.writes == 1)
            return try OCJSONDocument(state.contents).value
        }
        #expect(before["mcp"]["servers"]["graphban"]["headers"]["X-API-Key"].string == "gb_sk_fixture")
        #expect(before["skills"].array.contains(.string(skill.absoluteString)))
        let removal = try #require(definition.removal)
        try await config.removeServer(removal, directory: fixture.project)
        let after = try await config.mcpConfiguration(directory: fixture.project)
        #expect(after.definitions["graphban"] == nil)
        #expect(fixture.state.withLock { $0.writes } == 2)
    }

    @Test func addServerReportsWhetherItInsertedTheSkillSource() async throws {
        let fixture = ConfigurationWire.self
        try fixture.state.withLock { $0 = try .init() }
        let config = OCGlobalConfig(api: try makeAPI())
        let skill = URL(string: "https://raw.githubusercontent.com/example/unbound/abcdef0123456789/docs/graphban-skill/?unbound=graphban-graphban")!
        let first = try await config.addServer(name: "one", url: fixture.endpoint,
                                               skillSource: skill, directory: fixture.project)
        #expect(first)
        let second = try await config.addServer(name: "two", url: fixture.endpoint,
                                                skillSource: skill, directory: fixture.project)
        #expect(!second)
        let saved = try fixture.state.withLock { state in
            try OCJSONDocument(state.contents).value
        }
        #expect(saved["skills"].array.filter { $0 == .string(skill.absoluteString) }.count == 1)
    }

    private func makeAPI() throws -> OCAPI {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [ConfigurationWire.self]
        return try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                         transport: URLSession(configuration: session))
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
        var missingFile = false
        let keepsPrevious: Bool

        init(hasServer: Bool = false, keepsPrevious: Bool = false) throws {
            self.keepsPrevious = keepsPrevious
            let servers: OCValue = hasServer ? ["servers": ["type": "remote", "url": .string(ConfigurationWire.endpoint)]] : [:]
            contents = try JSONEncoder().encode(["mcp": ["servers": servers]])
        }

        mutating func configuration(scoped: Bool) throws -> OCValue {
            if missingFile { return [["type": "directory", "path": .string(ConfigurationWire.root)]] }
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
                    return state.missingFile ? (404, Data()) : (200, state.contents)
                case ("POST", "/api/experimental/fs/write", Self.root):
                    guard query.contains(URLQueryItem(name: "path", value: "opencode.jsonc")),
                          let newContents = try requestBody() else { return (400, Data()) }
                    state.previous = try OCJSONDocument(state.contents).value
                    state.contents = newContents
                    state.missingFile = false
                    state.writes += 1
                    return (204, Data())
                case ("GET", "/api/model", Self.project), ("GET", "/api/provider", Self.project):
                    let value: OCValue = ["data": [], "location": ["directory": .string(Self.project)]]
                    return (200, try JSONEncoder().encode(value))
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
