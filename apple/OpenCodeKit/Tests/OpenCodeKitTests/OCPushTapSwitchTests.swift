import Foundation
import Testing
@testable import OpenCodeKit

struct OCPushTapSwitchTests {
    @Test func repeatedUpdatesFromTheOldServerWaitForTheTappedServer() {
        let first = "https://first.example"
        let second = "https://second.example"
        let tap = UUID()
        var route = OCPushTapSwitch()

        #expect(route.route(tap: tap, destination: second, current: first) == .connect(second))
        #expect(route.route(tap: tap, destination: second, current: first) == .waiting)
        #expect(route.route(tap: tap, destination: second, current: first) == .waiting)
        #expect(route.route(tap: tap, destination: second, current: second) == .open)
    }

    @Test func theLatestTapWaitsForTheSameServerConnection() {
        let old = "https://first.example"
        let destination = "https://second.example"
        let first = UUID(), latest = UUID()
        var route = OCPushTapSwitch()

        #expect(route.route(tap: first, destination: destination, current: old) == .connect(destination))
        #expect(route.route(tap: latest, destination: destination, current: old) == .waiting)
        #expect(route.route(tap: latest, destination: destination, current: destination) == .open)
    }

    @Test func aFailedConnectionLetsTheNewTapRetryButAnOlderFailureCantClearIt() {
        let first = "https://first.example", second = "https://second.example"
        let original = UUID(), newer = UUID()
        var route = OCPushTapSwitch()
        #expect(route.route(tap: original, destination: second, current: first) == .connect(second))
        let clearedOriginal = route.failed(original)
        #expect(clearedOriginal)
        #expect(route.route(tap: newer, destination: second, current: first) == .connect(second))
        let clearedNewer = route.failed(original)
        #expect(!clearedNewer)
        #expect(route.route(tap: newer, destination: second, current: first) == .waiting)
    }

    @Test func aNewTapCanChooseItsOwnServer() {
        let first = "https://first.example"
        let second = "https://second.example"
        let last = "https://last.example"
        var route = OCPushTapSwitch()

        #expect(route.route(tap: UUID(), destination: first, current: first) == .open)
        #expect(route.route(tap: UUID(), destination: nil, current: first) == .open)
        let pending = UUID(), newer = UUID()
        #expect(route.route(tap: pending, destination: second, current: first) == .connect(second))
        #expect(route.route(tap: newer, destination: last, current: first) == .waiting)
        #expect(route.route(tap: newer, destination: last, current: second) == .connect(last))
    }
}
