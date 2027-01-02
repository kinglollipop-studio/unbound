import Foundation
import Testing
@testable import OpenCodeKit

@Suite("Notification wording")
struct OCNotificationWordingTests {
    @Test func workingBuildKeepsFriendlyOfferAndStatusWording() {
        #expect(OCAlertSetupCopy.friendly == "Get a notification when a task finishes or asks a question.")
        #expect(OCAlertSetupCopy.notEnabledDetails(device: .phone) == ["Alerts aren’t enabled on this iPhone."])
        #expect(OCAlertSetupCopy.notEnabledDetails(device: .pad) == ["Alerts aren’t enabled on this iPad."])
        #expect(OCAlertSetupCopy.notEnabledDetails(device: .mac) == ["Alerts aren’t enabled."])
        #expect(OCAlertSetupCopy.notOnMac == "Push alerts are available on iPhone and iPad.")
        #expect(OCAlertSetupCopy.otherDevices == "Unbound push notifications are available on iPhone and iPad.")
    }

    @Test(arguments: [OCAlertUnavailableReason.build, .server, .connection])
    func outageCopyIsOnePlainSentenceWithoutBetaOrDeveloperSetup(reason: OCAlertUnavailableReason) {
        let text = OCAlertSetupCopy.unavailableSentence(reason)
        #expect(text.hasPrefix("This build") || text.hasPrefix("This server") || text.hasPrefix("Couldn’t check"))
        #expect(text.localizedCaseInsensitiveContains("open Unbound"))
        #expect(text.localizedCaseInsensitiveContains("replies and approvals"))
        #expect(!text.localizedCaseInsensitiveContains("TestFlight"))
        #expect(!text.localizedCaseInsensitiveContains("beta"))
        #expect(!text.localizedCaseInsensitiveContains("Apple Developer"))
        #expect(text.hasSuffix("."))
        #expect(text.filter { $0 == "." }.count == 1)
    }

    @Test func insecureCopyIsPreserved() {
        #expect(OCAlertSetupCopy.unavailableSentence(.insecure) == OCAlertSetupCopy.insecure)
        #expect(OCAlertSetupCopy.insecure.localizedCaseInsensitiveContains("https"))
    }

    @Test func buildEnvironmentNeedsProductionAndMatchingTopic() {
        let noTopic = OCAlertBuild(pushTopic: nil, pushEnvironment: .production)
        let development = OCAlertBuild(pushTopic: "net.fixture.App", pushEnvironment: .development)
        let noEnvironment = OCAlertBuild(pushTopic: "net.fixture.App", pushEnvironment: nil)
        let testFlight = OCAlertBuild(pushTopic: "net.fixture.App", pushEnvironment: .production)
        #expect(!noTopic.canDeliverAlerts)
        #expect(!development.canDeliverAlerts)
        #expect(!noEnvironment.canDeliverAlerts)
        #expect(testFlight.canDeliverAlerts)
    }

    @Test func deliveryRequiresProductionBuildAndOnlyConfirmedRelayAvailability() {
        let production = OCAlertBuild(pushTopic: "net.fixture.App", pushEnvironment: .production)
        let development = OCAlertBuild(pushTopic: "net.fixture.App", pushEnvironment: .development)
        let noTopic = OCAlertBuild(pushTopic: nil, pushEnvironment: .production)
        let noEnvironment = OCAlertBuild(pushTopic: "net.fixture.App", pushEnvironment: nil)

        #expect(OCAlertSetupCopy.delivery(build: noTopic, server: .compatible) == .unavailable(.build))
        #expect(OCAlertSetupCopy.delivery(build: development, server: .compatible) == .unavailable(.build))
        #expect(OCAlertSetupCopy.delivery(build: noEnvironment, server: .compatible) == .unavailable(.build))
        #expect(OCAlertSetupCopy.delivery(build: production, server: .unknown) == .checking)
        #expect(OCAlertSetupCopy.delivery(build: production, server: .compatible) == .available)
        #expect(OCAlertSetupCopy.delivery(build: production, server: .incompatible) == .unavailable(.server))
        #expect(OCAlertSetupCopy.delivery(build: production, server: .unreachable) == .unavailable(.connection))
        #expect(OCAlertSetupCopy.sentence(for: .available) == nil)
        #expect(OCAlertSetupCopy.sentence(for: .checking) == nil)
        #expect(OCAlertSetupCopy.sentence(for: .unavailable(.build)) == OCAlertSetupCopy.buildUnavailable)
        #expect(OCAlertSetupCopy.sentence(for: .unavailable(.server)) == OCAlertSetupCopy.serverUnavailable)
        #expect(OCAlertSetupCopy.sentence(for: .unavailable(.connection)) == OCAlertSetupCopy.connectionUnavailable)
    }

    @Test func previousGoodThen503IsNotVerifiedAvailability() {
        let production = OCAlertBuild(pushTopic: "net.fixture.App", pushEnvironment: .production)
        let after503 = OCPushRelayState.compatible.merged(with: .unreachable)
        #expect(after503 == .unreachable)
        #expect(OCAlertSetupCopy.delivery(build: production, server: after503) == .unavailable(.connection))
        #expect(OCPushRelayState.unreachable.merged(with: .compatible) == .compatible)
        #expect(OCPushRelayState.compatible.merged(with: .incompatible) == .incompatible)
        #expect(OCPushRelayState.unknown.merged(with: .unknown) == .unknown)
    }

    @Test func profileTopicAndEnvironmentMatchTheBuildContract() {
        let selfBuilt = OCBuildProfile(info: [:], bundleIdentifier: "net.fixture.App")
        let testFlight = OCBuildProfile(info: [
            "UnboundPushTopic": "net.fixture.App", "UnboundPushEnvironment": "production"
        ], bundleIdentifier: "net.fixture.App")
        let hardwareDevelopment = OCBuildProfile(info: [
            "UnboundPushTopic": "net.fixture.App", "UnboundPushEnvironment": "development"
        ], bundleIdentifier: "net.fixture.App")
        #expect(selfBuilt.pushTopic == nil)
        #expect(selfBuilt.pushEnvironment == nil)
        #expect(testFlight.pushTopic == "net.fixture.App")
        #expect(testFlight.pushEnvironment == .production)
        #expect(hardwareDevelopment.pushEnvironment == .development)
        #expect(OCAlertBuild(pushTopic: testFlight.pushTopic, pushEnvironment: testFlight.pushEnvironment).canDeliverAlerts)
        #expect(!OCAlertBuild(pushTopic: hardwareDevelopment.pushTopic, pushEnvironment: hardwareDevelopment.pushEnvironment).canDeliverAlerts)
    }
}
