import Foundation
import Testing
@testable import OpenCodeKit

struct OCProviderGuideTests {
    @Test func catalogRecognizesPublicIdentityWithoutTrustingCustomEndpoints() throws {
        let known = OCProviderEntry(id: "openai", name: "OpenAI", integration: nil, available: true)
        let custom = OCProviderEntry(id: "studio", name: "OpenAI", integration: nil, available: true)
        let renamed = OCProviderEntry(id: "openai", name: "Studio Inference", integration: nil, available: true)
        let guide = try #require(OCProviderGuide.candidate(for: known))
        #expect(OCProviderGuide.candidate(for: custom) == nil)
        #expect(OCProviderGuide.candidate(for: renamed) == nil)
        #expect(guide.documentation.host() == "opencode.ai")
        #expect(guide.documentation.fragment() == "chatgpt")
        #expect(OCProviderGuide.catalog.count == 345)
        #expect(guide.identifies([
            "id": "openai", "name": "OpenAI", "settings": ["baseURL": "https://api.openai.com/v1"]
        ], id: known.id))
        #expect(!guide.identifies([
            "id": "openai", "name": "OpenAI", "settings": ["baseURL": "https://api.openai.com.example.test/v1"]
        ], id: known.id))
        #expect(!guide.identifies([
            "id": "openai", "name": "OpenAI", "settings": ["baseURL": "http://127.0.0.1:8000/v1"]
        ], id: known.id))
    }

    @Test func modelInventoryUsesExactIntegrationRoutesAndEnabledModels() throws {
        let integration = try #require(OCIntegration(["id": "account", "name": "Account"]))
        let provider = OCProviderEntry(id: "account", name: "Account", integration: integration, available: true)
        let routes: [OCValue] = [
            ["id": "one", "integrationID": "account", "activation": "auto"],
            ["id": "two", "integrationID": "account", "activation": "enabled"],
            ["id": "three", "integrationID": "account", "activation": "disabled"],
            ["id": "four", "integrationID": "other", "activation": "auto", "name": "Account"]
        ]
        let rows: [OCValue] = [
            ["id": "alpha", "providerID": "one", "name": "Alpha", "enabled": true, "status": "beta"],
            ["id": "alpha", "providerID": "one", "name": "Alpha", "enabled": true],
            ["id": "bravo", "providerID": "two", "name": "Bravo", "enabled": true],
            ["id": "disabled", "providerID": "one", "name": "Disabled", "enabled": false],
            ["id": "wrong-route", "providerID": "three", "enabled": true],
            ["id": "wrong-account", "providerID": "four", "enabled": true]
        ]
        let modelList = OCProviderFacts.models(from: rows, routes: OCProviderFacts.routes(for: provider, in: routes))
        #expect(modelList.map(\.option.name) == ["Alpha", "Bravo"])
        #expect(modelList.first?.label == "Beta")
    }
}
