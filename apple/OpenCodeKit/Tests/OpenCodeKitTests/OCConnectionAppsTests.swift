import Foundation
import Testing
@testable import OpenCodeKit

@Suite(.serialized)
struct OCConnectionAppsTests {
    private static let unconnectedProviders: [[String: OCValue]] = [
        ["id": "302ai", "name": "302.AI"],
        ["id": "alibaba", "name": "Alibaba"],
        ["id": "alibaba-cn", "name": "Alibaba (China)"],
        ["id": "amazon-bedrock", "name": "Amazon Bedrock"],
        ["id": "azure", "name": "Azure OpenAI"],
        ["id": "cerebras", "name": "Cerebras"],
        ["id": "deepinfra", "name": "Deep Infra"],
        ["id": "deepseek", "name": "DeepSeek"],
        ["id": "fireworks-ai", "name": "Fireworks AI"],
        ["id": "groq", "name": "Groq"],
        ["id": "mistral", "name": "Mistral"],
        ["id": "moonshot", "name": "Moonshot"],
        ["id": "nebius", "name": "Nebius"],
        ["id": "openrouter", "name": "OpenRouter"],
        ["id": "perplexity", "name": "Perplexity"],
        ["id": "together", "name": "Together AI"],
        ["id": "venice", "name": "Venice AI"],
        ["id": "xai", "name": "xAI"],
    ]

    private static func integration(_ id: String, _ name: String,
                                    connections: [OCValue] = [],
                                    needsAuth: Bool = false) -> OCValue {
        let keyMethod: OCValue = ["type": "key"]
        let envMethod: OCValue = [
            "type": "env",
            "names": .array([.string("\(id.uppercased())_API_KEY")]),
        ]
        var row: OCValue = [
            "id": .string(id), "name": .string(name),
            "methods": .array([keyMethod, envMethod]),
            "connections": .array(connections),
        ]
        if needsAuth { row["experimental"] = ["status": ["status": "needs_auth"]] }
        return row
    }

    private static func signedInConnection(_ id: String, label: String = "Signed in") -> OCValue {
        ["type": "credential", "id": .string("cred_" + id), "method": "oauth", "label": .string(label),
         "status": ["status": "ok"]]
    }

    private static func expiredConnection(_ id: String) -> OCValue {
        ["type": "credential", "id": .string("cred_" + id), "method": "oauth",
         "status": ["status": "needs_auth"]]
    }

    private static func directory(deviceRouter: OCValue) -> [OCProviderEntry] {
        var integrations: [OCValue] = []
        for provider in unconnectedProviders {
            guard let id = provider["id"]?.string, let name = provider["name"]?.string else { continue }
            integrations.append(integration(id, name))
        }
        integrations.append(integration("openai", "OpenAI", connections: [signedInConnection("openai")]))
        integrations.append(integration("anthropic", "Anthropic", connections: [expiredConnection("anthropic")]))
        integrations.append(integration("google", "Gemini API key"))
        integrations.append([
            "id": "mcp_5264f743980983ef", "name": "better-design",
            "metadata": ["source": "mcp"],
            "methods": [["id": "mcp_5264f743980983ef", "type": "oauth", "label": "better-design"]],
            "connections": [],
        ])
        integrations.append(deviceRouter)
        let providers: [OCValue] = [
            ["id": "openai", "name": "OpenAI", "integrationID": "openai", "activation": "enabled"],
            ["id": "anthropic", "name": "Anthropic", "integrationID": "anthropic", "activation": "enabled"],
            ["id": "google", "name": "Google", "integrationID": "google", "activation": "enabled"],
        ]
        return OCProviderEntry.directory(integrations: integrations, providers: providers)
    }

    private static func deviceRouter(connections: [OCValue] = [], needsAuth: Bool = false) -> OCValue {
        var row: OCValue = [
            "id": "device-router", "name": "DeviceRouter",
            "methods": [["id": "browser", "type": "oauth", "label": "Sign in"]],
            "connections": .array(connections),
        ]
        if needsAuth { row["experimental"] = ["status": ["status": "needs_auth"]] }
        return row
    }

    @Test func manyUnconnectedModelProvidersStayModelAccountsAndDeviceRouterIsAnAppInEveryState() throws {
        let states: [(String, OCValue)] = [
            ("signed out", Self.deviceRouter()),
            ("signed in", Self.deviceRouter(connections: [Self.signedInConnection("device-router", label: "Signed in until 31 Mar 2027")])),
            ("expired", Self.deviceRouter(connections: [Self.expiredConnection("device-router")], needsAuth: true)),
        ]
        for (state, router) in states {
            let entries = Self.directory(deviceRouter: router)
            #expect(entries.contains { $0.id == "mcp_5264f743980983ef" } == false, "\(state): MCP rows are not provider entries")

            let unconnected = entries.filter { Self.unconnectedProviders.compactMap { $0["id"]?.string }.contains($0.id) }
            #expect(unconnected.count == Self.unconnectedProviders.count, "\(state): every unconnected integration is listed")
            #expect(unconnected.allSatisfy { $0.isModelAccount && !$0.installed }, "\(state): unconnected providers stay model accounts and stay out of Model accounts")

            let signedIn = try #require(entries.first { $0.id == "openai" })
            #expect(signedIn.isModelAccount && signedIn.installed && signedIn.hasReadyConnection, "\(state): signed-in model account")
            let expired = try #require(entries.first { $0.id == "anthropic" })
            #expect(expired.isModelAccount && expired.installed && expired.needsAttention, "\(state): expired model sign-in stays a model account")
            let removedSignIn = try #require(entries.first { $0.id == "google" })
            #expect(removedSignIn.isModelAccount && removedSignIn.installed && !removedSignIn.hasReadyConnection, "\(state): removed model sign-in stays a model account")

            let service = try #require(entries.first { $0.id == "device-router" })
            #expect(!service.isModelAccount, "\(state): DeviceRouter is an app")
            #expect(service.installed == (state != "signed out"), "\(state): installed only when it has a connection or needs sign-in")

            let models = entries.filter { $0.installed && $0.isModelAccount }.map(\.id)
            #expect(models.contains("openai") && models.contains("anthropic") && models.contains("google"), "\(state): model accounts remain")
            #expect(!models.contains("device-router"), "\(state): DeviceRouter never appears under Model accounts")
            #expect(!models.contains(where: { Self.unconnectedProviders.compactMap { $0["id"]?.string }.contains($0) }), "\(state): unconnected model providers are not listed under Model accounts")

            let apps = entries.filter {
                !$0.isModelAccount && ($0.integration?.methods.isEmpty == false
                    || $0.integration?.connections.isEmpty == false || $0.integration?.needsSignIn == true)
            }.map(\.id)
            #expect(apps == ["device-router"], "\(state): DeviceRouter is the only app row among integrations")

            let providerDirectory = OCProviderResults(entries: entries, query: "", connectedOnly: false)
            #expect(!providerDirectory.matches.contains { $0.id == "device-router" }, "\(state): DeviceRouter is absent from Sign in to a model provider")
            #expect(providerDirectory.matches.contains { $0.id == "openai" }, "\(state): model providers still appear in Sign in to a model provider")
            #expect(providerDirectory.matches.contains { $0.id == "anthropic" }, "\(state): expired model providers still appear in Sign in to a model provider")
            let searched = OCProviderResults(entries: entries, query: "DeviceRouter", connectedOnly: false)
            #expect(searched.matches.isEmpty, "\(state): searching the model provider directory cannot find DeviceRouter")
        }
    }

    @Test func setupChecklistIgnoresDeviceRouterWhenNoModelAccountIsReady() throws {
        let entries = Self.directory(deviceRouter: Self.deviceRouter())
        #expect(OCSetupChecklistStatus.provider(in: entries) == .ready("OpenAI"))

        let noModelReady = OCProviderEntry.directory(integrations: [
            Self.integration("openai", "OpenAI"),
            Self.deviceRouter(connections: [Self.expiredConnection("device-router")], needsAuth: true),
        ], providers: [])
        #expect(OCSetupChecklistStatus.provider(in: noModelReady) == .notConnected)
    }
}
