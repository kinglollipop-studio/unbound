import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite("Account-free model setup")
struct OCLocalModelSetupTests {
    @Test func acceptsAnAddressFromTheModelApp() {
        #expect(OCLocalRuntime.ollama.defaultAddress == "http://127.0.0.1:11434/v1")
        #expect(OCLocalRuntime.lmstudio.defaultAddress == "http://127.0.0.1:1234/v1")
        #expect(OCLocalRuntime.omlx.defaultAddress == "http://127.0.0.1:8000/v1")
        #expect(OCLocalRuntime.address(" http://127.0.0.1:11434/ ") == "http://127.0.0.1:11434/v1")
        #expect(OCLocalRuntime.address("https://kitchen.example/models/v1/") == "https://kitchen.example/models/v1")
        for raw in ["", "ftp://127.0.0.1", "https://user:secret@host/v1", "https://host/v1?key=secret",
                    "https://host/v1#secret", "https://host/a/../v1", "https://host/%2e%2e/v1", "https://host:0/v1"] {
            #expect(OCLocalRuntime.address(raw) == nil, "\(raw)")
        }
    }

    @Test func usesOnlyEnabledLocalChatModelsFromMatchingEndpoints() {
        let rows: [OCValue] = [
            ["providerID": "ollama", "id": "old", "enabled": true, "settings": ["baseURL": "http://127.0.0.1:11434/v1"]],
            ["providerID": "ollama", "id": "hidden", "enabled": false],
            ["providerID": "ollama", "id": "embedding", "enabled": true, "type": "embedding"],
            ["providerID": "ollama", "id": "new", "enabled": true, "type": "chat", "settings": ["baseURL": "http://127.0.0.1:51434/v1"]],
            ["providerID": "ollama", "id": "new", "enabled": true, "type": "chat", "settings": ["baseURL": "http://127.0.0.1:51434/v1"]],
            ["providerID": "ollama-cloud", "id": "hosted", "enabled": true],
            ["providerID": "claude-agent", "id": "claude", "enabled": true],
            ["providerID": "lmstudio", "id": "chat", "enabled": true],
        ]
        let providers: [OCValue] = [
            ["id": "ollama", "activation": "enabled", "settings": ["baseURL": "http://127.0.0.1:51434/v1"]],
            ["id": "lmstudio", "activation": "enabled", "settings": ["baseURL": "http://127.0.0.1:1234/v1"]],
        ]
        #expect(OCLocalModels.options(rows, providers: providers).map(\.id) == ["lmstudio/chat", "ollama/new"])
        #expect(OCLocalModels.options(rows, providers: providers, runtime: .ollama,
                                     address: "http://127.0.0.1:11434/v1").isEmpty)
        #expect(OCLocalModels.options(rows, providers: providers, runtime: .ollama,
                                     address: "http://127.0.0.1:51434/v1").map(\.id) == ["ollama/new"])
        #expect(OCLocalModels.options(rows, providers: [], runtime: .ollama).isEmpty)
    }

    @Test func checklistReadinessDoesNotRequireAnAccountButDoesRequireAModel() {
        var local = OCProviderEntry(id: "ollama", name: "Ollama", integration: nil, available: true)
        #expect(!local.hasReadyConnection)
        local.hasLocalModels = true
        #expect(local.hasReadyConnection)
        #expect(OCSetupChecklistStatus.provider(in: [local]) == .ready("Ollama"))
    }

    #if os(macOS)
    @Test @MainActor func aDiscoveredModelDoesNotCountAsAnAccountInMacWelcome() {
        let local = OCProviderEntry(id: "ollama", name: "Ollama", integration: nil, available: true, hasLocalModels: true)
        #expect(local.hasReadyConnection)
        #expect(!OCWelcomeAccounts.hasOtherAccount(in: [local]))
    }

    @Test @MainActor func aLocalChoiceGivesWayToASignInUnlessChosenAfterIt() throws {
        let model = try #require(OCModelOption(native: [
            "providerID": "ollama", "id": "chat", "enabled": true,
            "settings": ["baseURL": "http://127.0.0.1:11434/v1"],
        ]))
        #expect(!OCWelcomeSignIn.usesLocalModel(model, chosenAfterAccount: false, accountReady: true))
        #expect(OCWelcomeSignIn.usesLocalModel(model, chosenAfterAccount: false, accountReady: false))
        #expect(OCWelcomeSignIn.usesLocalModel(model, chosenAfterAccount: true, accountReady: true))
        #expect(!OCWelcomeSignIn.usesLocalModel(nil, chosenAfterAccount: true, accountReady: false))
    }
    #endif

    @Test func usesStockDiscoveryInsteadOfInventingModels() {
        let address = "http://127.0.0.1:8000/v1"
        let compatible = OCLocalRuntime.omlx.configuration(address: address)
        #expect(compatible["package"] == "@opencode/ai/providers/openai-compatible")
        #expect(compatible["discovery"]["format"] == "openai")
        #expect(compatible["models"] == .null)
        #expect(OCLocalRuntime.ollama.configuration(address: address) == ["settings": ["baseURL": .string(address)]])
        let docs: [OCValue] = [
            ["type": "document", "info": ["providers": ["ollama": ["name": "Existing"]]]],
            ["type": "directory", "path": "/fixture"],
        ]
        #expect(OCLocalModels.configured(.ollama, in: docs))
        #expect(!OCLocalModels.configured(.omlx, in: docs))
    }

    @Test func waitsForDiscoveryToShowTheChosenModel() async throws {
        let fixture = LocalDiscoveryWire.self
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [fixture]
        let api = try OCAPI(baseURL: #require(URL(string: "https://local.fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: session))
        let models = OCLocalModels(api: api, directory: fixture.directory)
        let model = OCModelReference(providerID: "ollama", modelID: "fixture")

        fixture.state.withLock { $0 = .init(emptyResponses: 1) }
        let found = try await models.waitFor(model, delays: [0, 0, 0])
        #expect(found)
        #expect(fixture.state.withLock { $0.modelCalls } >= 2)

        let missing = try await models.waitFor(OCModelReference(providerID: "ollama", modelID: "missing"),
                                               delays: [0, 0])
        #expect(!missing)
    }
}

private final class LocalDiscoveryWire: URLProtocol {
    struct State: Sendable {
        var emptyResponses = 0
        var modelCalls = 0
    }

    static let directory = "/fixture/local"
    static let state = Mutex(State())

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "local.fixture.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let directory = query.first { $0.name == "location[directory]" }?.value
        let (status, bytes) = Self.state.withLock { state -> (Int, Data) in
            guard directory == Self.directory else { return (404, Data()) }
            let rows: [OCValue]
            switch url.path {
            case "/api/provider":
                rows = [["id": "ollama", "activation": "enabled",
                         "settings": ["baseURL": "http://127.0.0.1:11434/v1"]]]
            case "/api/model":
                state.modelCalls += 1
                if state.emptyResponses > 0 {
                    state.emptyResponses -= 1
                    rows = []
                } else {
                    rows = [["providerID": "ollama", "id": "fixture", "name": "Fixture Chat",
                             "enabled": true, "type": "chat",
                             "settings": ["baseURL": "http://127.0.0.1:11434/v1"]]]
                }
            default:
                return (404, Data())
            }
            let value: OCValue = ["data": .array(rows), "location": ["directory": .string(Self.directory)]]
            return (200, (try? JSONEncoder().encode(value)) ?? Data())
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
}
