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

    @Test func aNewTapCanChooseItsOwnServer() {
        let first = "https://first.example"
        let second = "https://second.example"
        let last = "https://last.example"
        var route = OCPushTapSwitch()

        #expect(route.route(tap: UUID(), destination: first, current: first) == .open)
        #expect(route.route(tap: UUID(), destination: nil, current: first) == .open)
        #expect(route.route(tap: UUID(), destination: second, current: first) == .connect(second))
        #expect(route.route(tap: UUID(), destination: last, current: first) == .connect(last))
    }
}
