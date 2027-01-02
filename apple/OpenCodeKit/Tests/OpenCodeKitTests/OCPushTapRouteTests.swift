import Foundation
import Testing
@testable import OpenCodeKit

struct OCPushTapRouteTests {
    private let old = "https://first.example"
    private let target = "https://second.example"
    private let other = "https://third.example"
    private let instant = ContinuousClock.now

    @Test func aNewTapWaitsForAnExistingConnectionButNotForItsOldTap() {
        let latest = OCPushTapRoute(destination: target, expires: instant + .seconds(30))
        #expect(latest.route(current: old, connecting: true, now: instant) == .waiting)
        #expect(latest.route(current: target, connecting: false, now: instant) == .open)
    }

    @Test func aTapForTheCurrentServerSurvivesAnAlreadyRunningManualSwitch() {
        let tap = OCPushTapRoute(destination: old, expires: instant + .seconds(30))
        #expect(tap.route(current: old, connecting: true, now: instant) == .waiting)
        #expect(tap.route(current: target, connecting: false, now: instant) == .connect(old))
        #expect(tap.route(current: old, connecting: false, now: instant) == .open)
    }
    @Test(arguments: [true, false])
    func pauseClearAndSwitchDoNotLeaveAnOldServerToWaitFor(succeeded: Bool) {
        let first = OCPushTapRoute(destination: target, expires: instant + .seconds(30))
        #expect(first.route(current: old, connecting: false, now: instant) == .connect(target))
        // The first tap is cleared while the route has no eligible window.
        // Both outcomes end the *server's* connection; no route must see it happen.
        let latest = OCPushTapRoute(destination: other, expires: instant + .seconds(30))
        let current = succeeded ? target : old
        #expect(latest.route(current: current, connecting: true, now: instant) == .waiting)
        #expect(latest.route(current: current, connecting: false, now: instant) == .connect(other))
        #expect(latest.route(current: other, connecting: false, now: instant) == .open)
        #expect(latest.route(current: old, connecting: false, now: instant) == .connect(other))
    }

    @Test(arguments: [true, false])
    func anExpiredTapCannotOpenOrConnectEvenIfTheServerHasNotFinished(connecting: Bool) {
        let deadline = instant + .seconds(30)
        let tap = OCPushTapRoute(destination: target, expires: deadline)
        #expect(tap.route(current: old, connecting: connecting, now: deadline) == .expired)
        #expect(tap.route(current: target, connecting: connecting, now: deadline + .seconds(1)) == .expired)
        let next = OCPushTapRoute(destination: other, expires: deadline + .seconds(30))
        #expect(next.route(current: old, connecting: false, now: deadline + .seconds(1)) == .connect(other))
    }
}