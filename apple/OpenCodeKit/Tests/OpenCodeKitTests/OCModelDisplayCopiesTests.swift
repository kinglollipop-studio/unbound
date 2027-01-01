import Foundation
import Testing
@testable import OpenCodeKit

@Test func modelDisplayCopyKeepsSettingsRowsAndLimitsWithoutBackingFileOrCredentials() throws {
    let config: OCValue = [
        "model": ["providerID": "fixture", "model": "b", "variant": "high", "apiKey": "secret-model-value"],
        "default_agent": "general",
        "agents": ["general": ["model": "fixture/b#high", "prompt": "secret-prompt-value"]],
        "providers": [
            "fixture": ["package": "secret-package-text", "settings": ["baseURL": "https://secret-host.invalid", "apiKey": "secret-key"],
                        "models": ["b": ["limit": ["input": 128_000], "credential": "secret-model-credential"]]]
        ],
        "credentials": ["token": "secret-token"]
    ]
    let option = try #require(OCModelOption(native: [
        "providerID": "fixture", "id": "b", "name": "Second", "enabled": true, "variants": [["id": "high"]]
    ]))
    let agent = try #require(OCModelAgent(native: ["id": "general", "name": "General", "mode": "primary"]))
    let catalog = OCModelCatalog(models: [option], agents: [agent], nativeDefault: OCModelDefault(native: option.reference.native))
    let prefs = OCModelPreferences(file: .init(directory: "/fixture/project", name: "opencode.jsonc", original: try JSONEncoder().encode(config)),
                                   configured: config, global: catalog, channelDefault: catalog.nativeDefault,
                                   main: .init(directory: "/fixture/main", configured: [:], catalog: catalog))
    let bytes = try JSONEncoder().encode(OCModelPreferencesCopy(prefs))
    #expect(!String(decoding: bytes, as: UTF8.self).contains("secret"))
    let reopened = try JSONDecoder().decode(OCModelPreferencesCopy.self, from: bytes).display
    #expect(reopened.file.displayOnly && reopened.file.original == nil)
    #expect(reopened.global == catalog)
    #expect(reopened.projectModel == option.reference.withVariant("high"))
    #expect(reopened.main?.directory == "/fixture/main")
    let window = OCContextWindow(option: option, configured: reopened.configured, main: reopened.main?.configured)
    #expect(window.limit?.window == 128_000)
    #expect(window.projectOnly)
}

@Test func modelDisplayCopyKeepsSharedRoleTitlesAndOriginalIDs() throws {
    let agents = try [
        #require(OCModelAgent(native: ["id": "code-review", "name": "code-review", "mode": "primary"])),
        #require(OCModelAgent(native: ["id": "designer", "name": "my Design Desk", "mode": "subagent"]))
    ]
    let catalog = OCModelCatalog(models: [], agents: agents, nativeDefault: nil)
    let bytes = try JSONEncoder().encode(OCModelCatalogCopy(catalog))
    let restored = try JSONDecoder().decode(OCModelCatalogCopy.self, from: bytes).catalog.agents
    #expect(restored == agents)
    #expect(restored.map(\.id) == ["code-review", "designer"])
    #expect(restored.map(\.displayTitle) == ["Code review", "my Design Desk"])
}

@Test(arguments: [OCModelSettings.RoleList.workers, .additional])
func cachedRolePickerRequiresLiveMembershipInTheOriginalList(_ list: OCModelSettings.RoleList) throws {
    let coordinator = try #require(OCModelAgent(native: ["id": "build", "mode": "primary"]))
    let mode = list == .workers ? "subagent" : "primary"
    func preferences(name: String, promoted: Bool = false, displayOnly: Bool = false) throws -> OCModelPreferences {
        let agent = try #require(OCModelAgent(native: [
            "id": "code-review", "name": .string(name), "mode": .string(promoted ? "primary" : mode)
        ]))
        let catalog = OCModelCatalog(models: [], agents: promoted ? [agent, coordinator] : [coordinator, agent], nativeDefault: nil)
        return .init(file: .init(directory: "/fixture/project", name: "opencode.jsonc", original: nil, displayOnly: displayOnly),
                     configured: [:], global: catalog, channelDefault: nil)
    }
    let saved = try preferences(name: "code-review", displayOnly: true)
    #expect(list.agents(in: saved.global, excluding: saved.global.defaultAgent?.id).first?.displayTitle == "Code review")
    #expect(!list.canChoose("code-review", in: saved, excluding: saved.global.defaultAgent?.id))

    let promoted = try preferences(name: "Lead", promoted: true)
    #expect(promoted.global.defaultAgent?.id == "code-review")
    #expect(!list.canChoose("code-review", in: promoted, excluding: promoted.global.defaultAgent?.id))

    let renamed = try preferences(name: "My Reviews")
    let roles = list.agents(in: renamed.global, excluding: renamed.global.defaultAgent?.id)
    #expect(roles.first?.displayTitle == "My Reviews")
    #expect(roles.first?.id == "code-review")
    #expect(list.canChoose("code-review", in: renamed, excluding: renamed.global.defaultAgent?.id))
}

@MainActor @Test func aDisplayFileCannotAuthorizeAWriteEvenWhenTheRealFileDoesNotExist() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [DisplayCopyNoNetwork.self]
    let api = try OCAPI(baseURL: #require(URL(string: "https://display-only.invalid")), token: "fixture-only",
                        transport: URLSession(configuration: configuration))
    let file = OCFile(directory: "/fixture", name: "opencode.jsonc", original: nil, displayOnly: true)
    let queue = OCModelSettingsSaveQueue()
    #expect(!queue.accepts(file))
    #expect(!queue.didRead(file, since: OCModelSettingsSaveQueue.readStamp()))
    do {
        _ = try await file.edit(["model"], value: "fixture/b", api: api)
        Issue.record("A display copy authorized a write.")
    } catch let error as OCError {
        #expect(error.status == 409)
    }
}

private final class DisplayCopyNoNetwork: URLProtocol {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
    }
}

@Test func backupDisplayCopyPreservesPerRoleChoicesButNotTheMutationRevision() throws {
    let previous = try #require(OCFallbackSettings([
        "revision": 42, "settings": ["fallback": "fixture/default", "planLimit": "ask",
                                     "agents": ["general": "off", "explore": "fixture/backup#high"]]
    ]))
    let bytes = try JSONEncoder().encode(OCFallbackSettingsCopy(previous))
    let shown = try #require(JSONDecoder().decode(OCFallbackSettingsCopy.self, from: bytes).settings)
    #expect(shown.revision != previous.revision)
    #expect(shown.standard == previous.standard)
    #expect(shown.choice("general") == .off)
    #expect(shown.choice("explore") == previous.choice("explore"))
    #expect(OCFallbackSettingsCopy(nil).settings == nil)
}

@Test func planDisplayCopyKeepsProviderMeterWithoutStoringClaudeAccountReadingOrIdentity() throws {
    let limits = try #require(OCUsageLimits(["alerts": false, "providers": [
        ["provider": "openai", "name": "OpenAI", "windows": [["id": "week", "percent": 12]]],
        ["provider": "claude-agent", "name": "Claude Agent", "accounts": [
            ["id": "private-account", "ordinal": 2, "windows": [["id": "private-window", "percent": 91]]]
        ]]
    ]]))
    let bytes = try JSONEncoder().encode(OCUsageDisplayCopy(limits))
    #expect(!String(decoding: bytes, as: UTF8.self).contains("private"))
    let shown = try #require(JSONDecoder().decode(OCUsageDisplayCopy.self, from: bytes).limits)
    #expect(shown.plans.first?.windows.first?.percent == 12)
    #expect(shown.claudeAccounts.isEmpty)
    #expect(!shown.alerts)
}

@Test func copiesUseStableLocalProfilesAndSeparateRemotePairings() throws {
    let one = try #require(URL(string: "http://127.0.0.1:4001"))
    let two = try #require(URL(string: "http://127.0.0.1:4002"))
    let local = try OCAPI(baseURL: one, token: "one-fixture", localSettingsProfile: "local")
    let restarted = try OCAPI(baseURL: two, token: "two-fixture", localSettingsProfile: "local")
    let remote = try OCAPI(baseURL: one, token: "one-fixture")
    let repaired = try OCAPI(baseURL: one, token: "two-fixture")
    func key(_ api: OCAPI, _ directory: String = "/fixture") -> OCSettingsDisplayCopies.Key {
        api.modelSettingsCopyKey(directory: directory, project: true)
    }
    #expect(key(local) == key(restarted))
    #expect(key(local) != key(remote))
    #expect(key(remote) != key(repaired))
    #expect(key(local) != key(local, "/other"))
}
