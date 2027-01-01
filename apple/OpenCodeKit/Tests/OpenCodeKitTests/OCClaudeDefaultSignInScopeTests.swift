import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@MainActor @Suite(.serialized)
struct OCClaudeDefaultSignInScopeTests {
    @Test(arguments: [
        ["providers": ["claude-agent": ["models": ["my-second-model": ["settings": ["configDir": "~/.claude-1"]]]]]],
        ["plugins": [["package": "fixture-limits", "options": ["claudeAccounts": ["~/.claude", "~/.claude-1"]]]]],
        ["providers": ["custom": ["canonical": "claude-agent", "settings": ["configDir": ["one", "two"]]]]],
        ["providers": ["claude-agent": ["models": ["sonnet": ["variants": [
            ["id": "intensive", "settings": ["configDir": "~/.claude-1"]],
        ]]]]]],
    ] as [OCValue])
    func configuredProfilesNeverStartAnUnscopedTerminal(info: OCValue) async throws {
        let (api, folder) = try fixture(config: [["type": "document", "info": info]])
        defer { try? FileManager.default.removeItem(at: folder) }

        await #expect(throws: OCClaudeHostAuth.DefaultSignInError.scoped) {
            _ = try await OCProviderLoginTerminals(folder: folder).open(api: api, directory: "/fixture")
        }
        #expect(Wire.requests == ["GET /api/config"])
    }

    @Test func aliasedProfilesAcrossConfigFilesDoNotNeedALoadedModelCatalogToBlockLogin() async throws {
        let (api, folder) = try fixture(config: [
            ["type": "document", "info": ["providers": ["alias": ["canonical": "claude-agent"]]]],
            ["type": "document", "info": ["providers": ["alias": ["models": [
                "first": ["settings": ["configDir": "/fixture/first"]],
                "second": ["settings": ["configDir": "/fixture/second"]],
            ]]]]],
        ])
        defer { try? FileManager.default.removeItem(at: folder) }

        await #expect(throws: OCClaudeHostAuth.DefaultSignInError.scoped) {
            _ = try await OCProviderLoginTerminals(folder: folder).open(api: api, directory: "/fixture")
        }
        #expect(Wire.requests == ["GET /api/config"])
    }

    @Test(arguments: ["aisdk:@opencode/claude-agent", "@opencode/claude-agent"])
    func modelPackageAndProfileInDifferentFilesBlockUnscopedLogin(package: String) async throws {
        let (api, folder) = try fixture(config: [
            ["type": "document", "info": ["providers": ["mixed": ["models": [
                "secondary": ["package": .string(package)],
            ]]]]],
            ["type": "document", "info": ["providers": ["mixed": ["models": [
                "secondary": ["settings": ["configDir": "/fixture/second"]],
            ]]]]],
        ])
        defer { try? FileManager.default.removeItem(at: folder) }

        await #expect(throws: OCClaudeHostAuth.DefaultSignInError.scoped) {
            _ = try await OCProviderLoginTerminals(folder: folder).open(api: api, directory: "/fixture")
        }
        #expect(Wire.requests == ["GET /api/config"])
    }

    @Test func aCustomClaudeModelInheritsTheProfileOfItsProviderAlias() async throws {
        let (api, folder) = try fixture(config: [
            ["type": "document", "info": ["providers": ["mixed": ["models": [
                "secondary": ["package": "aisdk:@opencode/claude-agent"],
            ]]]]],
            ["type": "document", "info": ["providers": ["alias": ["canonical": "mixed"]]]],
            ["type": "document", "info": ["providers": ["alias": [
                "settings": ["configDir": ["/fixture/first", "/fixture/second"]],
            ]]]],
        ])
        defer { try? FileManager.default.removeItem(at: folder) }

        await #expect(throws: OCClaudeHostAuth.DefaultSignInError.scoped) {
            _ = try await OCProviderLoginTerminals(folder: folder).open(api: api, directory: "/fixture")
        }
        #expect(Wire.requests == ["GET /api/config"])
    }

    @Test(arguments: [
        [
            "base": ["settings": ["configDir": "/fixture/second"]],
            "alias": ["canonical": "base", "package": "aisdk:@opencode/claude-agent"],
        ],
        [
            "base": ["models": ["original": ["settings": ["configDir": "/fixture/second"]]]],
            "alias": ["canonical": "base", "models": [
                "renamed": ["modelID": "original", "package": "aisdk:@opencode/claude-agent"],
            ]],
        ],
    ] as [OCValue])
    func aClaudeAliasDoesNotIgnoreAProfileInheritedFromAnotherProvider(providers: OCValue) async throws {
        let (api, folder) = try fixture(config: [["type": "document", "info": ["providers": providers]]])
        defer { try? FileManager.default.removeItem(at: folder) }

        await #expect(throws: OCClaudeHostAuth.DefaultSignInError.scoped) {
            _ = try await OCProviderLoginTerminals(folder: folder).open(api: api, directory: "/fixture")
        }
        #expect(Wire.requests == ["GET /api/config"])
    }

    @Test func aFailedConfigReadDoesNotStartTheLogin() async throws {
        let (api, folder) = try fixture(config: .null, configStatus: 503)
        defer { try? FileManager.default.removeItem(at: folder) }

        await #expect(throws: OCClaudeHostAuth.DefaultSignInError.unconfirmed) {
            _ = try await OCProviderLoginTerminals(folder: folder).open(api: api, directory: "/fixture")
        }
        #expect(Wire.requests == ["GET /api/config"])
    }

    @Test func accountsAdvertisedOnlyByANativeModelAlsoPreventLogin() async throws {
        let (api, folder) = try fixture(config: [], models: [
            ["id": "second", "providerID": "alias", "package": "aisdk:@opencode/claude-agent",
             "settings": ["configDir": "/fixture/another-account"]],
        ])
        defer { try? FileManager.default.removeItem(at: folder) }

        await #expect(throws: OCClaudeHostAuth.DefaultSignInError.scoped) {
            _ = try await OCProviderLoginTerminals(folder: folder).open(api: api, directory: "/fixture")
        }
        #expect(Wire.requests == ["GET /api/config", "GET /api/model"])
    }

    @Test func cancellingDuringPreflightDoesNotSendACreateRequest() async throws {
        let (api, folder) = try fixture(config: [])
        defer { try? FileManager.default.removeItem(at: folder) }

        var checks = 0
        await #expect(throws: CancellationError.self) {
            _ = try await OCProviderLoginTerminals(folder: folder).open(api: api, directory: "/fixture") {
                checks += 1
                return checks == 1
            }
        }
        #expect(Wire.requests == ["GET /api/config", "GET /api/model"])
    }

    @Test func aPlainHostStillOpensTheSameNativeLogin() async throws {
        let (api, folder) = try fixture(config: [["type": "document", "info": [
            "providers": [
                "completely-unrelated": ["settings": ["configDir": "~/.different-tool"]],
                "mixed": ["models": [
                    "claude": ["package": "aisdk:@opencode/claude-agent"],
                    "other": ["settings": ["configDir": "~/.different-tool"]],
                ]],
            ],
        ]]])
        defer { try? FileManager.default.removeItem(at: folder) }

        let attempt = try await OCProviderLoginTerminals(folder: folder).open(api: api, directory: "/fixture")

        #expect(attempt.terminalID == "pty_fixture")
        #expect(Wire.requests == ["GET /api/config", "GET /api/model", "POST /api/pty"])
    }

    private func fixture(config: OCValue, configStatus: Int = 200, models: [OCValue] = []) throws -> (OCAPI, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Wire.state.withLock { $0 = .init(config: config, configStatus: configStatus, models: models) }
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [Wire.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://scope.fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: transport))
        return (api, folder)
    }

    private final class Wire: URLProtocol {
        struct State: Sendable {
            let config: OCValue
            let configStatus: Int
            var models: [OCValue] = []
            var queries: [String] = []
        }

        static let state = Mutex(State(config: .null, configStatus: 404))
        static var requests: [String] { state.withLock { $0.queries } }
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            let path = request.url?.path ?? ""
            let verb = request.httpMethod ?? ""
            let (status, value): (Int, OCValue) = Self.state.withLock {
                $0.queries.append(verb + " " + path)
                if path == "/api/config" { return ($0.configStatus, $0.config) }
                if path == "/api/model" { return (200, ["location": ["directory": "/fixture"], "data": .array($0.models)]) }
                if path == "/api/pty", verb == "POST", let body = try? payload() {
                    return (200, ["location": ["directory": "/fixture"], "data": [
                        "id": "pty_fixture", "command": body["command"], "args": body["args"], "cwd": "/fixture",
                    ]])
                }
                return (404, .null)
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if let bytes = try? JSONEncoder().encode(value) { client?.urlProtocol(self, didLoad: bytes) }
            client?.urlProtocolDidFinishLoading(self)
        }

        private func payload() throws -> OCValue {
            if let data = request.httpBody { return try JSONDecoder().decode(OCValue.self, from: data) }
            guard let stream = request.httpBodyStream else { return .null }
            stream.open()
            defer { stream.close() }
            let json = try JSONSerialization.jsonObject(with: stream)
            return try JSONDecoder().decode(OCValue.self, from: JSONSerialization.data(withJSONObject: json))
        }
    }
}
