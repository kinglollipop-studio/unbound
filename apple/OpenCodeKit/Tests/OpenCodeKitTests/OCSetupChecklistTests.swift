import Foundation
import Testing
@testable import OpenCodeKit

@MainActor
struct OCSetupChecklistTests {
    @Test func firstPairingResumesUntilDismissedAndDoesNotFollowOtherServers() throws {
        let name = "FirstDay-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let origin = "https://new.example"
        let visit = OCSetupChecklistVisit(defaults: defaults, alreadyPaired: false)
        #expect(!visit.shouldOffer(for: origin))
        visit.begin(for: origin)

        let relaunched = OCSetupChecklistVisit(defaults: defaults, alreadyPaired: true)
        #expect(relaunched.shouldOffer(for: origin))
        #expect(!relaunched.shouldOffer(for: "https://other.example"))
        relaunched.finish(for: "https://other.example")
        #expect(relaunched.shouldOffer(for: origin))
        relaunched.finish(for: origin)

        let dismissed = OCSetupChecklistVisit(defaults: defaults, alreadyPaired: true)
        dismissed.begin(for: "https://other.example")
        #expect(!dismissed.shouldOffer(for: origin))
        #expect(!dismissed.shouldOffer(for: "https://other.example"))
    }

    @Test func existingPairingDoesNotBecomeOnboardingAfterItIsForgotten() throws {
        let name = "FirstDay-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let existing = OCSetupChecklistVisit(defaults: defaults, alreadyPaired: true)
        #expect(!existing.shouldOffer(for: "https://old.example"))

        let afterForgetting = OCSetupChecklistVisit(defaults: defaults, alreadyPaired: false)
        afterForgetting.begin(for: "https://new.example")
        #expect(!afterForgetting.shouldOffer(for: "https://new.example"))
    }

    @Test func nothingConnectedNamesNoProvider() {
        let entries = OCProviderEntry.directory(integrations: [
            ["id": "openai", "name": "ChatGPT"],
            ["id": "claude-agent", "name": "Claude Agent"],
        ], providers: [
            ["id": "openai", "name": "ChatGPT"], ["id": "claude-agent", "name": "Claude Agent"],
        ])
        let provider = OCSetupChecklistStatus.provider(in: entries)
        #expect(provider == .notConnected)
        #expect(!provider.ready)
    }

    @Test func chatGPTReadyIsNamed() {
        let chatGPT: OCValue = [
            "id": "openai", "name": "ChatGPT",
            "connections": [["type": "credential", "id": "cred_chatgpt", "method": "oauth"]],
        ]
        let entries = OCProviderEntry.directory(integrations: [chatGPT], providers: [
            ["id": "openai", "name": "ChatGPT"],
        ])
        let provider = OCSetupChecklistStatus.provider(in: entries)
        #expect(provider == .ready("ChatGPT"))
        #expect(provider.ready)
    }

    @Test func claudeReadyIsNamed() {
        let claude: OCValue = [
            "id": "claude-agent", "name": "Claude Agent",
            "connections": [["type": "credential", "id": "cred_claude", "method": "external"]],
        ]
        let entries = OCProviderEntry.directory(integrations: [claude], providers: [
            ["id": "claude-agent", "name": "Claude Agent"],
        ])
        let provider = OCSetupChecklistStatus.provider(in: entries)
        #expect(provider == .ready("Claude Agent"))
        #expect(provider.ready)
    }

    @Test func providerThatNeedsANewSignInIsNamed() {
        let chatGPT: OCValue = [
            "id": "openai", "name": "ChatGPT",
            "connections": [
                ["type": "credential", "id": "cred_chatgpt", "method": "oauth",
                 "status": ["status": "needs_auth"]],
            ],
        ]
        let entries = OCProviderEntry.directory(integrations: [chatGPT], providers: [
            ["id": "openai", "name": "ChatGPT"],
        ])
        let provider = OCSetupChecklistStatus.provider(in: entries)
        #expect(provider == .needsSignIn("ChatGPT"))
        #expect(!provider.ready)
    }

    @Test func aServiceWithoutAModelProviderIsNotAModelAccount() {
        let router: OCValue = [
            "id": "device-router", "name": "DeviceRouter",
            "methods": [["id": "browser", "type": "oauth", "label": "Sign in"]],
        ]
        let entries = OCProviderEntry.directory(integrations: [router, ["id": "openai", "name": "ChatGPT"]], providers: [
            ["id": "openai", "name": "ChatGPT"],
        ])
        let service = entries.first { $0.id == "device-router" }
        #expect(service?.isModelAccount == false)
        #expect(service?.name == "DeviceRouter")
        #expect(service?.integration?.methods.first?.name == "Sign in")
        #expect(entries.first { $0.id == "openai" }?.isModelAccount == true)
    }

    @Test func failedAlertAttemptUsesRelayCopyWhenAlertsCannotBeDelivered() {
        #expect(OCSetupChecklistStatus.resolvedNotifications(.unavailable, relayReady: false) == .relayUnavailable)
        #expect(OCSetupChecklistStatus.resolvedNotifications(.notEnabled, relayReady: false) == .relayUnavailable)
        #expect(OCSetupChecklistStatus.resolvedNotifications(.unavailable, relayReady: true) == .unavailable)
        #expect(OCSetupChecklistStatus.resolvedNotifications(.notEnabled, relayReady: true) == .notEnabled)
        #expect(OCSetupChecklistStatus.resolvedNotifications(.notEnabled, relayReady: nil) == .notEnabled)
        #expect(OCSetupChecklistStatus.resolvedNotifications(.ready, relayReady: false) == .ready)
        #expect(OCAlertSetupCopy.relayDetails(pushTopic: nil) == [OCAlertSetupCopy.requirement, OCAlertSetupCopy.without])
        #expect(OCAlertSetupCopy.relayDetails(pushTopic: "net.fixture.App") == [OCAlertSetupCopy.serverUnavailable])
    }

    @Test func skipIgnoresOnlyOptionalRows() {
        var status = OCSetupChecklistStatus(server: .online, provider: .ready("ChatGPT"),
                                            dictation: .microphoneOff, notifications: .notEnabled)
        #expect(!status.complete)
        #expect(status.canSkipOptional)
        status.provider = .checking
        #expect(!status.canSkipOptional)
        status.provider = .ready("Claude Agent")
        status.server = .offline
        #expect(!status.canSkipOptional)
        status.server = .online
        status.dictation = .ready
        status.notifications = .notOnMac
        #expect(status.complete)
    }
}
