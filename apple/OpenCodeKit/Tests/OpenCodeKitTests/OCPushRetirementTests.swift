import Foundation
import Testing
@testable import OpenCodeKit

struct OCPushRetirementTests {
    @Test func erasesOnlyExistingAlertsForTheForgottenRegistrationWithoutReadingTheirContent() throws {
        let cutoff = Date(timeIntervalSince1970: 1_000)
        let retired = try #require(OCPushEnvelope(userInfo: ["oc": ["deviceID": "retired", "box": "no-longer-readable"]]))
        let other = try #require(OCPushEnvelope(userInfo: ["oc": ["deviceID": "other", "box": "no-longer-readable"]]))
        let removal = OCPushAlertRemoval(deviceID: "retired", through: cutoff)

        #expect(removal.includes(retired, deliveredAt: cutoff))
        #expect(!removal.includes(other, deliveredAt: cutoff))
        #expect(!removal.includes(retired, deliveredAt: cutoff.addingTimeInterval(1)))
    }
}
