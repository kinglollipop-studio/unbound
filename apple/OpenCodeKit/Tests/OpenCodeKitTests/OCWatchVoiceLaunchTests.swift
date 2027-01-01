import Foundation
import Testing
@testable import OpenCodeKit

@Suite("Watch face live voice")
struct OCWatchVoiceLaunchTests {
    private let now = ContinuousClock.now
    private let tap = URL(string: "unbound-watch-widget://live-voice")!

    @Test func coldLaunchWaitsForBothConnectionAndForeground() throws {
        var launch = OCWatchVoiceLaunch()
        let acceptedTap = launch.receive(tap, linked: true, inCall: false, now: now)
        let request = try #require(acceptedTap)
        #expect(launch.checked(.ready, for: request, now: now) == nil)
        #expect(launch.sceneChanged(to: .active, now: now) == .start)
        #expect(launch.sceneChanged(to: .active, now: now) == nil)
    }

    @Test func foregroundLaunchStartsWhenEverythingIsReady() throws {
        var launch = OCWatchVoiceLaunch()
        #expect(launch.sceneChanged(to: .active, now: now) == nil)
        let acceptedTap = launch.receive(tap, linked: true, inCall: false, now: now)
        let request = try #require(acceptedTap)
        #expect(launch.checked(.ready, for: request, now: now) == .start)
        #expect(launch.checked(.ready, for: request, now: now) == nil)
    }

    @Test func ordinaryLaunchAndOtherURLsDoNotStartVoice() {
        var launch = OCWatchVoiceLaunch()
        #expect(launch.sceneChanged(to: .active, now: now) == nil)
        for route in ["unbound://live-voice", "unbound-watch-widget://home", "unbound-watch-widget://live-voice?extra=1"] {
            #expect(launch.receive(URL(string: route)!, linked: true, inCall: false, now: now) == nil)
        }
    }

    @Test func existingCallIsNotReplaced() {
        var launch = OCWatchVoiceLaunch()
        #expect(launch.receive(tap, linked: true, inCall: true, now: now) == nil)
    }

    @Test func unlinkedTapIsNotReplayedAfterConnecting() {
        var launch = OCWatchVoiceLaunch()
        #expect(launch.receive(tap, linked: false, inCall: false, now: now) == nil)
        #expect(launch.sceneChanged(to: .active, now: now) == nil)
    }

    @Test(arguments: [OCWatchVoiceLaunch.Check.offline("The server is offline."), .noConversation])
    func failedReadinessEndsTheRequest(check: OCWatchVoiceLaunch.Check) throws {
        var launch = OCWatchVoiceLaunch()
        _ = launch.sceneChanged(to: .active, now: now)
        let acceptedTap = launch.receive(tap, linked: true, inCall: false, now: now)
        let request = try #require(acceptedTap)
        #expect(launch.checked(check, for: request, now: now) == .unavailable(check))
        #expect(launch.checked(.ready, for: request, now: now) == nil)
    }

    @Test func watchFaceActivationCanBrieflyBecomeInactiveWithoutLosingTheTap() throws {
        var launch = OCWatchVoiceLaunch()
        _ = launch.sceneChanged(to: .background, now: now)
        let acceptedTap = launch.receive(tap, linked: true, inCall: false, now: now)
        let request = try #require(acceptedTap)
        #expect(launch.sceneChanged(to: .active, now: now) == nil)
        #expect(launch.sceneChanged(to: .inactive, now: now) == nil)
        #expect(launch.checked(.ready, for: request, now: now) == nil)
        #expect(launch.sceneChanged(to: .active, now: now) == .start)
    }

    @Test func leavingBeforeReadyDropsTheRequest() throws {
        var launch = OCWatchVoiceLaunch()
        _ = launch.sceneChanged(to: .active, now: now)
        let acceptedTap = launch.receive(tap, linked: true, inCall: false, now: now)
        let request = try #require(acceptedTap)
        #expect(launch.sceneChanged(to: .inactive, now: now) == nil)
        #expect(launch.sceneChanged(to: .background, now: now) == nil)
        #expect(launch.checked(.ready, for: request, now: now) == nil)
        #expect(launch.sceneChanged(to: .active, now: now) == nil)
    }

    @Test func backgroundBeforeFirstActivationDropsTheRequest() throws {
        var launch = OCWatchVoiceLaunch()
        let acceptedTap = launch.receive(tap, linked: true, inCall: false, now: now)
        let request = try #require(acceptedTap)
        #expect(launch.sceneChanged(to: .background, now: now) == nil)
        #expect(launch.checked(.ready, for: request, now: now) == nil)
        #expect(launch.sceneChanged(to: .active, now: now) == nil)
    }

    @Test func lateReadinessCannotStartEvenIfTheTimerHasNotRun() throws {
        var launch = OCWatchVoiceLaunch()
        _ = launch.sceneChanged(to: .active, now: now)
        let acceptedTap = launch.receive(tap, linked: true, inCall: false, now: now)
        let request = try #require(acceptedTap)
        #expect(launch.checked(.ready, for: request, now: request) == .timedOut)
        #expect(launch.expire(request, now: request) == nil)
    }

    @Test func doubleTapDoesNotExtendDeadlineOrStartTwice() throws {
        var launch = OCWatchVoiceLaunch()
        _ = launch.sceneChanged(to: .active, now: now)
        let acceptedTap = launch.receive(tap, linked: true, inCall: false, now: now)
        let request = try #require(acceptedTap)
        #expect(launch.receive(tap, linked: true, inCall: false, now: now + .seconds(1)) == nil)
        #expect(launch.expire(request, now: request) == .timedOut)
        let acceptedRetry = launch.receive(tap, linked: true, inCall: false, now: request + .seconds(1))
        let retry = try #require(acceptedRetry)
        #expect(launch.checked(.ready, for: request, now: request + .seconds(1)) == nil)
        #expect(launch.checked(.ready, for: retry, now: request + .seconds(1)) == .start)
    }
}
