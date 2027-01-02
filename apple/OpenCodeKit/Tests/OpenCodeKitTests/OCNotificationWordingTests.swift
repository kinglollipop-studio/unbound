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

    @Test func buildCapabilityNeedsBothTopicAndEntitlement() {
        let noTopic = OCAlertBuild(pushTopic: nil, hasPushEntitlement: true)
        let noEntitlement = OCAlertBuild(pushTopic: "net.fixture.App", hasPushEntitlement: false)
        let ready = OCAlertBuild(pushTopic: "net.fixture.App", hasPushEntitlement: true)
        #expect(!noTopic.canDeliverAlerts)
        #expect(!noEntitlement.canDeliverAlerts)
        #expect(ready.canDeliverAlerts)
    }

    @Test func deliveryCombinesBuildCapabilityAndServerCompatibility() {
        let ready = OCAlertBuild(pushTopic: "net.fixture.App", hasPushEntitlement: true)
        let noTopic = OCAlertBuild(pushTopic: nil, hasPushEntitlement: true)
        let noEntitlement = OCAlertBuild(pushTopic: "net.fixture.App", hasPushEntitlement: false)

        #expect(OCAlertSetupCopy.delivery(build: noTopic, server: .compatible) == .unavailable(.build))
        #expect(OCAlertSetupCopy.delivery(build: noEntitlement, server: .compatible) == .unavailable(.build))
        #expect(OCAlertSetupCopy.delivery(build: ready, server: .unknown) == .checking)
        #expect(OCAlertSetupCopy.delivery(build: ready, server: .compatible) == .available)
        #expect(OCAlertSetupCopy.delivery(build: ready, server: .incompatible) == .unavailable(.server))
        #expect(OCAlertSetupCopy.delivery(build: ready, server: .unreachable) == .unavailable(.connection))
        #expect(OCAlertSetupCopy.sentence(for: .available) == nil)
        #expect(OCAlertSetupCopy.sentence(for: .checking) == nil)
        #expect(OCAlertSetupCopy.sentence(for: .unavailable(.build)) == OCAlertSetupCopy.buildUnavailable)
        #expect(OCAlertSetupCopy.sentence(for: .unavailable(.server)) == OCAlertSetupCopy.serverUnavailable)
        #expect(OCAlertSetupCopy.sentence(for: .unavailable(.connection)) == OCAlertSetupCopy.connectionUnavailable)
    }

    @Test func profileTopicMustMatchBundleAndServerChecksUseThatTopic() throws {
        let selfBuilt = OCBuildProfile(info: [:], bundleIdentifier: "net.fixture.App")
        let distributed = OCBuildProfile(info: ["UnboundPushTopic": "net.fixture.App"], bundleIdentifier: "net.fixture.App")
        #expect(selfBuilt.pushTopic == nil)
        #expect(distributed.pushTopic == "net.fixture.App")
    }
}
