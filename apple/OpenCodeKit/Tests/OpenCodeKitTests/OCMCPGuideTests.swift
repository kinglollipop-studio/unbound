import Foundation
import Testing
@testable import OpenCodeKit

struct OCMCPGuideTests {
    @Test func everyPresetHasADistinctExampleAndBundledMark() {
        let presets = OpenCodeMCPPreset.catalog(profile: OCBuildProfile(info: [:], bundleIdentifier: "org.example.unbound"))
        #expect(!presets.isEmpty)
        #expect(Set(presets.map(\.example)).count == presets.count)
        for preset in presets {
            #expect(!preset.overview.isEmpty)
            #expect(!preset.access.isEmpty)
            if let documentation = preset.documentation {
                #expect(documentation.scheme == "https")
                #expect(documentation.host() != nil)
            } else {
                #expect(preset.id == "recap")
            }
            let asset = ConnectionLogo.asset(for: preset.id)
            #expect(asset == nil || asset?.hasPrefix("connection-") == true)
            if preset.requiresAddress {
                #expect(preset.address == preset.addressPlaceholder)
                #expect(OpenCodeMCPPreset.verified(address: preset.address, among: presets) == nil)
            } else {
                #expect(OpenCodeMCPPreset.verified(address: preset.address, among: presets) == preset)
            }
        }
        // Presets with an openly licensed icon use it; the rest keep the monogram.
        let monogramPresets: Set<String> = ["amplitude", "amplitude-eu", "attio", "better-design", "composio",
                                            "context7", "fellow", "fireflies", "granola", "graphban", "honeycomb",
                                            "launchdarkly", "monday", "otter", "recap", "spinach", "voiceflow"]
        for preset in presets {
            if monogramPresets.contains(preset.id) {
                #expect(ConnectionLogo.asset(for: preset.id) == nil)
            } else {
                #expect(ConnectionLogo.asset(for: preset.id) != nil)
            }
        }
    }

    @Test func publicRecapPresetRequiresTheUsersOwnServer() throws {
        let profile = OCBuildProfile(info: [:], bundleIdentifier: "org.example.unbound")
        let presets = OpenCodeMCPPreset.catalog(profile: profile)
        let recap = try #require(presets.first { $0.id == "recap" })
        #expect(recap.requiresAddress && recap.editableAddress)
        #expect(recap.address == "https://recap.example.com/mcp")
        #expect(recap.documentation == nil)
        #expect(OpenCodeMCPPreset.matching("recap").contains { $0.id == "recap" })
        #expect(OCConnectionCategory.preset(recap) == .productivity)
        #expect(ConnectionLogo.asset(for: recap.id) == nil)
        #expect(OpenCodeMCPPreset.verified(address: "https://recap.example.org/mcp", among: presets) == nil)
    }

    @Test func recapBrandingRequiresTheExactVerifiedEndpoint() {
        let endpoint = "https://recap.example.org/mcp"
        let profile = OCBuildProfile(info: [
            "UnboundRecapMCPAddress": endpoint,
            "UnboundRecapDocumentationURL": "https://recap.example.org/docs",
        ], bundleIdentifier: "org.example.unbound")
        let presets = OpenCodeMCPPreset.catalog(profile: profile)
        #expect(OpenCodeMCPPreset.verified(address: endpoint, among: presets)?.id == "recap")
        #expect(OpenCodeMCPPreset.verified(address: "https://recap.example.org/other", among: presets) == nil)
        #expect(OpenCodeMCPPreset.verified(address: "https://other.example.org/mcp", among: presets) == nil)
        #expect(OpenCodeMCPPreset.verified(address: OpenCodeMCPPreset.recapPlaceholderAddress, among: presets) == nil)
    }

    @Test func publicRecapPresetUsesTheConfiguredRepositoryGuide() throws {
        let profile = OCBuildProfile(info: ["UnboundPublicRepoURL": "https://github.com/example/unbound"],
                                     bundleIdentifier: "org.example.unbound")
        let recap = try #require(OpenCodeMCPPreset.catalog(profile: profile).first { $0.id == "recap" })
        #expect(recap.documentation?.absoluteString
            == "https://github.com/example/unbound/blob/main/docs/recap.md")
        #expect(recap.requiresAddress && recap.editableAddress)
    }

    @Test func customDefinitionsDescribeConfirmedTransport() {
        let local = OCConfiguredMCP(name: "linear", scope: .global, value: ["type": "local"], removal: nil)
        #expect(local.verifiedPreset == nil)
        #expect(OCMCPDetailTarget(configured: local, live: nil).customOverview.symbol == "terminal")
        #expect(OCMCPDetailTarget(configured: local, live: nil, usesSSH: true).customOverview.symbol == "desktopcomputer")

        let remote = OCConfiguredMCP(name: "linear", scope: .project,
                                     value: ["type": "remote", "url": "https://fixture.invalid/mcp"], removal: nil)
        #expect(remote.verifiedPreset == nil)
        #expect(OCMCPDetailTarget(configured: remote, live: nil).customOverview.symbol == "network")
    }

    @Test func graphbanUsesTheUsersOwnServerAndAPlainInitial() throws {
        let profile = OCBuildProfile(info: [:], bundleIdentifier: "org.example.unbound")
        let presets = OpenCodeMCPPreset.catalog(profile: profile)
        let graphban = try #require(presets.first { $0.id == "graphban" })
        #expect(graphban.requiresAddress && graphban.editableAddress)
        #expect(graphban.address == "https://graphban.example.com/api/mcp")
        #expect(graphban.addressPlaceholder == graphban.address)
        #expect(graphban.allowsHTTP)
        #expect(graphban.apiKeyHeader == "X-API-Key")
        #expect(graphban.documentation?.absoluteString == "https://github.com/asc-me/graphban/blob/main/docs/mcp.md")
        #expect(graphban.localAddressHint == "localhost means the computer running OpenCode.")
        #expect(graphban.skillPath == "docs/graphban-skill")
        #expect(graphban.skillRevision == OpenCodeMCPPreset.graphbanSkillRevision)
        #expect(graphban.skillRevision?.count == 40)
        #expect(!graphban.access.localizedCaseInsensitiveContains("localhost"))
        #expect(graphban.access.contains("Sign-in") && graphban.access.contains("API key"))
        #expect(OCConnectionCategory.preset(graphban) == .productivity)
        #expect(ConnectionLogo.asset(for: graphban.id) == nil)
        #expect(OpenCodeMCPPreset.matching("graphban").contains { $0.id == "graphban" })
        #expect(OpenCodeMCPPreset.matching("task board").contains { $0.id == "graphban" })
        #expect(OpenCodeMCPPreset.verified(address: graphban.address, among: presets) == nil)
    }

    @Test func graphbanPinsItsSkillSourceToACommit() throws {
        let profile = OCBuildProfile(info: ["UnboundPublicRepoURL": "https://github.com/example/unbound"],
                                     bundleIdentifier: "org.example.unbound")
        let graphban = try #require(OpenCodeMCPPreset.catalog(profile: profile).first { $0.id == "graphban" })
        let path = try #require(graphban.skillPath)
        let revision = try #require(graphban.skillRevision)
        #expect(revision == OpenCodeMCPPreset.graphbanSkillRevision)
        #expect(profile.publicRepoRawURL(path, revision: revision)?.absoluteString
            == "https://raw.githubusercontent.com/example/unbound/\(revision)/docs/graphban-skill")
        #expect(profile.publicRepoRawURL(path, revision: "main") == nil)

        let source = try #require(graphban.skillSource(profile: profile))
        #expect(source.absoluteString.hasSuffix("/\(revision)/docs/graphban-skill/?unbound=graphban"))
        #expect(graphban.ownsSkillSource(source, profile: profile))
        let older = try #require(URL(string: "https://raw.githubusercontent.com/example/unbound/abcdef0123456789/docs/graphban-skill/?unbound=graphban"))
        #expect(graphban.ownsSkillSource(older, profile: profile))
        let connectionMarker = try #require(URL(string: "https://raw.githubusercontent.com/example/unbound/\(revision)/docs/graphban-skill/?unbound=graphban-work"))
        let plain = try #require(URL(string: "https://raw.githubusercontent.com/example/unbound/\(revision)/docs/graphban-skill"))
        let handAdded = try #require(URL(string: "https://raw.githubusercontent.com/example/unbound/main/docs/graphban-skill/?unbound=graphban"))
        let otherQuery = try #require(URL(string: "https://raw.githubusercontent.com/example/unbound/\(revision)/docs/graphban-skill/?ref=main"))
        #expect(!graphban.ownsSkillSource(connectionMarker, profile: profile))
        #expect(!graphban.ownsSkillSource(plain, profile: profile))
        #expect(!graphban.ownsSkillSource(handAdded, profile: profile))
        #expect(!graphban.ownsSkillSource(otherQuery, profile: profile))

        let other = OCBuildProfile(info: ["UnboundPublicRepoURL": "https://example.net/unbound"],
                                   bundleIdentifier: "org.example.unbound")
        #expect(other.publicRepoRawURL(path, revision: revision) == nil)
        let none = OCBuildProfile(info: [:], bundleIdentifier: "org.example.unbound")
        #expect(none.publicRepoRawURL(path, revision: revision) == nil)
        #expect(profile.publicRepoRawURL("docs/a b", revision: revision) == nil)
    }

    @Test func elevenLabsUsesItsOfficialHostedConnection() throws {
        let address = "https://api.elevenlabs.io/v1/mcp"
        let connection = try #require(OpenCodeMCPPreset.verified(address: address))
        #expect(connection.id == "elevenlabs")
        #expect(connection.title == "ElevenLabs")
        #expect(OCConnectionCategory.preset(connection) == .design)
        #expect(ConnectionLogo.asset(for: connection.id) == "connection-elevenlabs")
        #expect(connection.access.localizedStandardContains("credits"))

        let other = OCConfiguredMCP(name: connection.id, scope: .global,
                                    value: ["type": "remote", "url": "https://api.elevenlabs.io/v1"], removal: nil)
        #expect(other.verifiedPreset == nil)
    }

    @Test(arguments: ["ElevenLabs", "Eleven Labs", "11 Labs"])
    func findsElevenLabsByNameOrAlias(_ query: String) {
        #expect(OpenCodeMCPPreset.matching(query).map(\.id) == ["elevenlabs"])
    }

    @Test func elevenLabsModelProviderKeepsItsModelIcon() {
        #expect(OCProviderGuide.catalog["elevenlabs"]?.kind.symbol == "cpu")
        #expect(OCProviderGuide.logo(for: "elevenlabs") == nil)
        #expect(OCProviderGuide.logo(for: "openai") == "openai")
    }
}
