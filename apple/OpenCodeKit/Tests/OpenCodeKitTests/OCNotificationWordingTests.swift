import Foundation
import Testing
@testable import OpenCodeKit

@Suite("Notification wording")
struct OCNotificationWordingTests {
    @Test func requirementNamesDeveloperAccountAndServerDelivery() {
        let text = OCAlertSetupCopy.requirement
        #expect(text.localizedCaseInsensitiveContains("If you build Unbound yourself"))
        #expect(text.localizedCaseInsensitiveContains("paid Apple Developer account"))
        #expect(text.localizedCaseInsensitiveContains("Apple push delivery"))
        #expect(text.localizedCaseInsensitiveContains("server"))
        #expect(!text.localizedCaseInsensitiveContains("Enable notifications"))
    }

    @Test func explainsWhatWorksWithoutAlerts() {
        let text = OCAlertSetupCopy.without
        #expect(text.localizedCaseInsensitiveContains("open Unbound"))
        #expect(text.localizedCaseInsensitiveContains("replies and approvals"))
        #expect(!text.localizedCaseInsensitiveContains("Enable notifications"))
    }

    @Test func offerKeepsPurposeSentenceOnBuildsThatCanDeliverAlerts() {
        #expect(OCAlertSetupCopy.friendly == "Get a notification when a task finishes or asks a question.")
        #expect(OCAlertSetupCopy.offerDetails(pushTopic: "net.fixture.App") == [OCAlertSetupCopy.friendly])
        #expect(OCAlertSetupCopy.offerDetails(pushTopic: nil) == [OCAlertSetupCopy.requirement, OCAlertSetupCopy.without])
    }

    @Test func requirementOnlyAppearsOnSelfBuiltApps() throws {
        let selfBuilt = OCBuildProfile(info: [:], bundleIdentifier: "net.fixture.App")
        let distributed = OCBuildProfile(info: ["UnboundPushTopic": "net.fixture.App"], bundleIdentifier: "net.fixture.App")
        #expect(selfBuilt.pushTopic == nil)
        #expect(distributed.pushTopic == "net.fixture.App")

        let selfBuiltTexts = OCAlertSetupCopy.offerDetails(pushTopic: selfBuilt.pushTopic)
            + (OCAlertSetupCopy.settingsExplanation(pushTopic: selfBuilt.pushTopic) ?? [])
            + OCAlertSetupCopy.relayDetails(pushTopic: selfBuilt.pushTopic)
            + OCAlertSetupCopy.notEnabledDetails(pushTopic: selfBuilt.pushTopic, device: .phone)
        #expect(selfBuiltTexts.contains(OCAlertSetupCopy.requirement))
        #expect(selfBuiltTexts.contains(OCAlertSetupCopy.without))

        let distributedTexts = OCAlertSetupCopy.offerDetails(pushTopic: distributed.pushTopic)
            + (OCAlertSetupCopy.settingsExplanation(pushTopic: distributed.pushTopic) ?? [])
            + OCAlertSetupCopy.relayDetails(pushTopic: distributed.pushTopic)
            + OCAlertSetupCopy.notEnabledDetails(pushTopic: distributed.pushTopic, device: .phone)
            + OCAlertSetupCopy.notEnabledDetails(pushTopic: distributed.pushTopic, device: .pad)
            + OCAlertSetupCopy.notEnabledDetails(pushTopic: distributed.pushTopic, device: .mac)
        #expect(!distributedTexts.contains(OCAlertSetupCopy.requirement))
        #expect(!distributedTexts.contains { $0.localizedCaseInsensitiveContains("Apple Developer") })
        #expect(OCAlertSetupCopy.offerDetails(pushTopic: distributed.pushTopic) == [OCAlertSetupCopy.friendly])
        #expect(OCAlertSetupCopy.settingsExplanation(pushTopic: distributed.pushTopic) == nil)
        #expect(OCAlertSetupCopy.relayDetails(pushTopic: distributed.pushTopic) == [OCAlertSetupCopy.serverUnavailable])
    }

    @Test func inChatOfferOnlyShowsOnBuildsWithPushTopic() {
        let selfBuilt = OCBuildProfile(info: [:], bundleIdentifier: "net.fixture.App")
        let distributed = OCBuildProfile(info: ["UnboundPushTopic": "net.fixture.App"], bundleIdentifier: "net.fixture.App")
        #expect(!OCAlertSetupCopy.showsOffer(pushTopic: selfBuilt.pushTopic))
        #expect(OCAlertSetupCopy.showsOffer(pushTopic: distributed.pushTopic))
    }

    @Test func checklistKeepsPreviousWordingOnBuildsThatCanDeliverAlerts() {
        #expect(OCAlertSetupCopy.notEnabledDetails(pushTopic: "net.fixture.App", device: .phone) == ["Alerts aren’t enabled on this iPhone."])
        #expect(OCAlertSetupCopy.notEnabledDetails(pushTopic: "net.fixture.App", device: .pad) == ["Alerts aren’t enabled on this iPad."])
        #expect(OCAlertSetupCopy.notEnabledDetails(pushTopic: "net.fixture.App", device: .mac) == ["Alerts aren’t enabled."])
        #expect(OCAlertSetupCopy.relayDetails(pushTopic: nil) == [OCAlertSetupCopy.requirement, OCAlertSetupCopy.without])
        #expect(!OCAlertSetupCopy.relayDetails(pushTopic: nil).contains { $0.localizedCaseInsensitiveContains("server couldn’t deliver") })
        #expect(OCAlertSetupCopy.notOnMac == "Push alerts are available on iPhone and iPad.")
        #expect(OCAlertSetupCopy.otherDevices == "Unbound push notifications are available on iPhone and iPad.")
    }
}
