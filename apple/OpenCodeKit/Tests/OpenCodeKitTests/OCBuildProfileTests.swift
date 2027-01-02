import Foundation
import Testing
@testable import OpenCodeKit

struct OCBuildProfileTests {
    @Test func unconfiguredBuildHasIsolatedStorageAndNeutralRecapPreset() throws {
        let profile = OCBuildProfile(info: [:], bundleIdentifier: "example.Trial")
        #expect(profile.pairingKeychainService == "unbound.client.example.Trial.stock-opencode")
        #expect(profile.selectedServerKeychainService == profile.pairingKeychainService + ".selected")
        #expect(profile.pushKeychainService == profile.pairingKeychainService + ".push")
        #expect(profile.watchKeychainService == "unbound.client.example.Trial.watch")
        #expect(profile.pushTopic == nil)
        #expect(profile.macToolsAgentPlist == nil)
        #expect(profile.macToolsStoragePath == nil)
        #expect(profile.publicRepoURL == nil)
        #expect(profile.publicRepoFileURL("docs/recap.md") == nil)
        #expect(profile.publicRepoFileURL("docs/first-server-setup.md") == nil)
        #expect(profile.issuesURL == nil)
        #expect(profile.updateFeedURL == nil)
        #expect(profile.recap == nil)
        let presets = OpenCodeMCPPreset.catalog(profile: profile)
        #expect(presets.contains { $0.id == "figma" })
        let recap = try #require(presets.first { $0.id == "recap" })
        #expect(recap.address == "https://recap.example.com/mcp")
        #expect(recap.address == OpenCodeMCPPreset.recapPlaceholderAddress)
        #expect(recap.editableAddress && recap.requiresAddress)
        #expect(recap.addressPlaceholder == "https://recap.example.com/mcp")
        #expect(recap.documentation == nil)
    }

    @Test func neutralSourceMacToolsAndPushMetadataAreAccepted() {
        let profile = OCBuildProfile(info: [
            "UnboundPushTopic": "org.example.unbound",
            "UnboundPushEnvironment": "production",
            "UnboundMacToolsAgentPlist": "org.example.unbound.tools.plist",
            "UnboundMacToolsStoragePath": "Unbound/Tools"
        ], bundleIdentifier: "org.example.unbound")
        #expect(profile.pushTopic == "org.example.unbound")
        #expect(profile.pushEnvironment == .production)
        #expect(profile.macToolsAgentPlist == "org.example.unbound.tools.plist")
        #expect(profile.macToolsStoragePath == "Unbound/Tools")
    }

    @Test func pushEnvironmentIsGeneratedFromTheSignedBuildContract() {
        let missing = OCBuildProfile(info: ["UnboundPushTopic": "net.fixture.App"],
                                     bundleIdentifier: "net.fixture.App")
        #expect(missing.pushTopic == "net.fixture.App")
        #expect(missing.pushEnvironment == nil)
        #expect(!OCAlertBuild(pushTopic: missing.pushTopic, pushEnvironment: missing.pushEnvironment).canDeliverAlerts)

        let development = OCBuildProfile(info: [
            "UnboundPushTopic": "net.fixture.App", "UnboundPushEnvironment": "development"
        ], bundleIdentifier: "net.fixture.App")
        #expect(development.pushEnvironment == .development)
        #expect(!OCAlertBuild(pushTopic: development.pushTopic, pushEnvironment: development.pushEnvironment).canDeliverAlerts)

        for value in ["production", "PRODUCTION"] as [String] {
            let profile = OCBuildProfile(info: [
                "UnboundPushTopic": "net.fixture.App", "UnboundPushEnvironment": value
            ], bundleIdentifier: "net.fixture.App")
            #expect(profile.pushEnvironment == .production, "\(value)")
            #expect(OCAlertBuild(pushTopic: profile.pushTopic, pushEnvironment: profile.pushEnvironment).canDeliverAlerts)
        }
        for value in ["none", "", "$(UNBOUND_PUSH_ENVIRONMENT)", "sandbox", "false", "YES"] as [String] {
            let profile = OCBuildProfile(info: [
                "UnboundPushTopic": "net.fixture.App", "UnboundPushEnvironment": value
            ], bundleIdentifier: "net.fixture.App")
            #expect(profile.pushEnvironment == nil, "\(value)")
        }
        let wrongType = OCBuildProfile(info: [
            "UnboundPushTopic": "net.fixture.App", "UnboundPushEnvironment": 42
        ], bundleIdentifier: "net.fixture.App")
        #expect(wrongType.pushEnvironment == nil)
        #expect(!OCAlertBuild(pushTopic: nil, pushEnvironment: .production).canDeliverAlerts)
    }

    @Test func publicRepoBuildsNeutralDocumentationIssueAndFeedLinks() throws {
        let profile = OCBuildProfile(info: [
            "UnboundPublicRepoURL": "https://github.com/example/unbound"
        ], bundleIdentifier: "org.example.unbound")
        #expect(profile.publicRepoURL?.absoluteString == "https://github.com/example/unbound")
        #expect(profile.publicRepoFileURL("docs/recap.md")?.absoluteString
            == "https://github.com/example/unbound/blob/main/docs/recap.md")
        #expect(profile.issuesURL?.absoluteString == "https://github.com/example/unbound/issues")
        #expect(profile.updateFeedURL?.absoluteString
            == "https://github.com/example/unbound/releases/latest/download/appcast.xml")
        let recap = try #require(OpenCodeMCPPreset.catalog(profile: profile).first { $0.id == "recap" })
        #expect(recap.documentation?.absoluteString
            == "https://github.com/example/unbound/blob/main/docs/recap.md")
        #expect(recap.address == OpenCodeMCPPreset.recapPlaceholderAddress)
        #expect(recap.editableAddress && recap.requiresAddress)
    }

    @Test func publicRepoTrailingSlashIsNormalized() {
        let profile = OCBuildProfile(info: [
            "UnboundPublicRepoURL": "https://github.com/example/unbound///"
        ], bundleIdentifier: "org.example.unbound")
        #expect(profile.publicRepoURL?.absoluteString == "https://github.com/example/unbound")
        #expect(profile.publicRepoFileURL("docs/recap.md")?.absoluteString
            == "https://github.com/example/unbound/blob/main/docs/recap.md")
        #expect(profile.issuesURL?.absoluteString == "https://github.com/example/unbound/issues")
        #expect(profile.updateFeedURL?.absoluteString
            == "https://github.com/example/unbound/releases/latest/download/appcast.xml")
    }

    @Test func malformedPublicRepoValuesLeaveNoLinks() {
        for value in [
            "http://github.com/example/unbound",
            "https://user:secret@github.com/example/unbound",
            "https://github.com/example/unbound?branch=main",
            "https://github.com/example/unbound#docs",
            " https://github.com/example/unbound",
            "https://github.com/example/unbound ",
            "https://github.com/example/unbound/path with space",
            "https://",
            "not a url",
            "$(UNBOUND_PUBLIC_REPO_URL)",
            ""
        ] {
            let profile = OCBuildProfile(info: ["UnboundPublicRepoURL": value],
                                         bundleIdentifier: "org.example.unbound")
            #expect(profile.publicRepoURL == nil)
            #expect(profile.publicRepoFileURL("docs/recap.md") == nil)
            #expect(profile.issuesURL == nil)
            #expect(profile.updateFeedURL == nil)
            let recap = OpenCodeMCPPreset.catalog(profile: profile).first { $0.id == "recap" }
            #expect(recap?.documentation == nil)
            #expect(recap?.requiresAddress == true && recap?.editableAddress == true)
        }
    }

    @Test func explicitRecapDocumentationOverrideWinsOverPublicRepo() throws {
        let profile = OCBuildProfile(info: [
            "UnboundPublicRepoURL": "https://github.com/example/unbound",
            "UnboundRecapMCPAddress": "https://recap.example.org/mcp",
            "UnboundRecapDocumentationURL": "https://docs.example.org/#questions"
        ], bundleIdentifier: "org.example.unbound")
        let recap = try #require(OpenCodeMCPPreset.catalog(profile: profile).first { $0.id == "recap" })
        #expect(recap.address == "https://recap.example.org/mcp")
        #expect(recap.documentation?.absoluteString == "https://docs.example.org/#questions")
        #expect(recap.editableAddress && !recap.requiresAddress)
        #expect(profile.updateFeedURL?.absoluteString
            == "https://github.com/example/unbound/releases/latest/download/appcast.xml")
    }

    @Test func theSetupGuideUsesTheConfiguredPublicRepository() {
        let good = OCBuildProfile(info: ["UnboundPublicRepoURL": "https://github.com/example/unbound/"],
                                  bundleIdentifier: nil)
        #expect(good.publicRepoFileURL("docs/first-server-setup.md")?.absoluteString
                == "https://github.com/example/unbound/blob/main/docs/first-server-setup.md")
        let bad = OCBuildProfile(info: ["UnboundPublicRepoURL": "https://user:password@example.net/unbound"],
                                 bundleIdentifier: nil)
        #expect(bad.publicRepoFileURL("docs/first-server-setup.md") == nil)
    }

    @Test func configuredAppAndExtensionsUseTheExactSamePersistedNamespace() throws {
        let metadata = ["UnboundStorageNamespace": "net.fixture.Legacy"]
        let host = OCBuildProfile(info: metadata, bundleIdentifier: "net.fixture.App")
        let share = OCBuildProfile(info: metadata, bundleIdentifier: "net.fixture.App.share")
        let notification = OCBuildProfile(info: metadata, bundleIdentifier: "net.fixture.App.notifications")
        let watch = OCBuildProfile(info: metadata, bundleIdentifier: "net.fixture.App.watch")
        #expect(host.pairingKeychainService == "net.fixture.Legacy.stock-opencode")
        #expect(share.pairingKeychainService == host.pairingKeychainService)
        #expect(share.selectedServerKeychainService == "net.fixture.Legacy.stock-opencode.selected")
        #expect(notification.pushKeychainService == "net.fixture.Legacy.stock-opencode.push")
        #expect(watch.watchKeychainService == "net.fixture.Legacy.watch")
        #expect(host.queueLabel("network") == "net.fixture.Legacy.network")
    }

    @Test func optionalServicesUseExplicitValidMetadata() throws {
        let profile = OCBuildProfile(info: [
            "UnboundPushTopic": "net.fixture.App",
            "UnboundMacToolsAgentPlist": "net.fixture.Tools.plist",
            "UnboundMacToolsStoragePath": "Fixture/Tools",
            "UnboundRecapMCPAddress": "https://recap.example.org/mcp",
            "UnboundRecapDocumentationURL": "https://docs.example.org/#questions"
        ], bundleIdentifier: "net.fixture.App")
        #expect(profile.pushTopic == "net.fixture.App")
        #expect(profile.macToolsAgentPlist == "net.fixture.Tools.plist")
        #expect(profile.macToolsStoragePath == "Fixture/Tools")
        let presets = OpenCodeMCPPreset.catalog(profile: profile)
        let recap = try #require(presets.first { $0.id == "recap" })
        #expect(recap.address == "https://recap.example.org/mcp")
        #expect(recap.documentation?.absoluteString == "https://docs.example.org/#questions")
        #expect(recap.editableAddress && !recap.requiresAddress)
        #expect(recap.addressPlaceholder == "https://recap.example.com/mcp")
        #expect(OpenCodeMCPPreset.matches("recap transcripts", preset: recap))
    }

    @Test func malformedOrPartialMetadataNeverEnablesPrivateServices() throws {
        let profile = OCBuildProfile(info: [
            "UnboundStorageNamespace": 42,
            "UnboundPushTopic": "$(PRODUCT_BUNDLE_IDENTIFIER)",
            "UnboundMacToolsAgentPlist": "../tools.plist",
            "UnboundMacToolsStoragePath": "Private/../Tools",
            "UnboundRecapMCPAddress": "https://user:pass@recap.example.org/mcp",
            "UnboundRecapDocumentationURL": "https://docs.example.org/"
        ], bundleIdentifier: "net.fixture.App")
        #expect(profile.pairingKeychainService == "unbound.client.net.fixture.App.stock-opencode")
        #expect(profile.pushTopic == nil)
        #expect(profile.macToolsAgentPlist == nil)
        #expect(profile.macToolsStoragePath == nil)
        #expect(profile.recap == nil)
        let malformed = try #require(OpenCodeMCPPreset.catalog(profile: profile).first { $0.id == "recap" })
        #expect(malformed.address == OpenCodeMCPPreset.recapPlaceholderAddress)
        #expect(malformed.requiresAddress)
        #expect(!malformed.address.contains("example.org"))
        let partial = OCBuildProfile(info: [
            "UnboundRecapMCPAddress": "https://recap.example.org/mcp",
        ], bundleIdentifier: nil)
        #expect(partial.recap == nil)
        let unconfigured = try #require(OpenCodeMCPPreset.catalog(profile: partial).first { $0.id == "recap" })
        #expect(unconfigured.address == OpenCodeMCPPreset.recapPlaceholderAddress)
        #expect(unconfigured.requiresAddress)
    }

    @Test func configuredThemeKeepsItsExactSavedValueAndPublicIgnoresIt() {
        let legacy = "fixture-old-colors"
        let configured = OCBuildProfile(info: [
            "UnboundCustomThemeStorageAlias": legacy,
            "UnboundCustomThemeTitle": "Fixture Colors"
        ], bundleIdentifier: nil)
        let publicBuild = OCBuildProfile(info: [:], bundleIdentifier: nil)
        #expect(configured.customTheme?.title == "Fixture Colors")
        #expect(DuetVisualTheme.choices(in: configured) == [.unbound, .classic, .additional])
        #expect(DuetVisualTheme(rawValue: legacy, profile: configured) == .additional)
        #expect(DuetVisualTheme.additional.storedValue(in: configured) == legacy)
        #expect(DuetVisualTheme.choices(in: publicBuild) == [.unbound, .classic])
        #expect(DuetVisualTheme(rawValue: legacy, profile: publicBuild) == nil)
        #expect(DuetVisualTheme(rawValue: "classic", profile: publicBuild) == .classic)
        let conflicting = OCBuildProfile(info: [
            "UnboundCustomThemeStorageAlias": "classic", "UnboundCustomThemeTitle": "Fixture Colors"
        ], bundleIdentifier: nil)
        #expect(conflicting.customTheme == nil)
    }

    @Test func publicMacBuildIsolatedWithoutPortableMode() throws {
        #if os(macOS)
        let owner = OCBuildProfile(info: ["UnboundStorageNamespace": "net.example.owner"],
                                   bundleIdentifier: "net.example.owner")
        let trial = OCBuildProfile(info: ["UnboundStorageNamespace": "net.example.trial"],
                                   bundleIdentifier: "net.example.trial")
        let release = OCBuildProfile(info: [
            "UnboundStorageNamespace": "net.example.release",
            "UnboundIsolatedMacStorage": true,
            "UnboundDisableMacChromeBridge": true
        ], bundleIdentifier: "net.example.release")
        #expect(!release.isPortable)
        #expect(release.storageDirectory == "UB-15c45f8848")
        #expect(release.pairingKeychainService == "net.example.release.stock-opencode")
        #expect(release.pairingKeychainService != owner.pairingKeychainService)
        #expect(release.pairingKeychainService != trial.pairingKeychainService)
        #expect(release.pairingURLScheme == "unbound-net.example.release")
        #expect(!release.allowsMacChromeBridge)
        #expect(release.sharedCopyPrefix == "unbound-net.example.release-share-")

        let home = URL(fileURLWithPath: "/Users/fixture")
        #expect(release.macOpenCodeHome(under: home)
                == home.appending(path: "Library/Application Support/UB-15c45f8848/Personal Hub/state/opencode/home",
                                  directoryHint: .isDirectory))
        for existing in [owner, trial] {
            #expect(existing.storageDirectory == "Unbound")
            #expect(existing.macOpenCodeHome(under: home) == home)
            #expect(existing.pairingURLScheme == "unbound")
            #expect(existing.allowsMacChromeBridge)
            #expect(existing.sharedCopyPrefix == "unbound-share-")
            #expect(!release.sharedCopyPrefix.hasPrefix(existing.sharedCopyPrefix))
        }
        let oldURL = try #require(URL(string: "unbound://pair#https://example.com/auth/connect/fixture"))
        let newURL = try #require(URL(string: "unbound-net.example.release://pair#https://example.com/auth/connect/fixture"))
        #expect(OCPairing.invitationLink(from: oldURL, scheme: release.pairingURLScheme) == nil)
        #expect(OCPairing.invitationLink(from: newURL, scheme: owner.pairingURLScheme) == nil)
        let pasted = try OCPairing.pasted(oldURL.absoluteString)
        #expect(OCPairing.invitationLink(from: newURL, scheme: release.pairingURLScheme) == pasted)
        #endif
    }

    @Test func portableBuildIsolatesStorageDirectoryOnMacOS() {
        let owner = OCBuildProfile(info: [:], bundleIdentifier: "com.example.app")
        #expect(!owner.isPortable)
        #expect(owner.storageDirectory == "Unbound")

        let portable = OCBuildProfile(info: [
            "UnboundPortableBuild": true,
            "UnboundStorageNamespace": "org.example.unbound"
        ], bundleIdentifier: "org.example.unbound")
        #expect(portable.isPortable)
        #if os(macOS)
        #expect(portable.storageDirectory == "Unbound-org.example.unbound")
        #else
        #expect(portable.storageDirectory == "Unbound")
        #endif

        let nonBool = OCBuildProfile(info: [
            "UnboundPortableBuild": "true",
            "UnboundStorageNamespace": "org.example.unbound"
        ], bundleIdentifier: "org.example.unbound")
        #expect(!nonBool.isPortable)
        #expect(nonBool.storageDirectory == "Unbound")

        let unconfiguredPortable = OCBuildProfile(info: [
            "UnboundPortableBuild": true
        ], bundleIdentifier: "example.Trial")
        #expect(unconfiguredPortable.isPortable)
        #if os(macOS)
        #expect(unconfiguredPortable.storageDirectory == "Unbound-unbound.client.example.Trial")
        #else
        #expect(unconfiguredPortable.storageDirectory == "Unbound")
        #endif

        let sanitized = OCBuildProfile(info: [
            "UnboundPortableBuild": true
        ], bundleIdentifier: "example/Trial app")
        #expect(sanitized.isPortable)
        #if os(macOS)
        #expect(sanitized.storageDirectory == "Unbound-unbound.client.example-Trial-app")
        #else
        #expect(sanitized.storageDirectory == "Unbound")
        #endif
    }
}
