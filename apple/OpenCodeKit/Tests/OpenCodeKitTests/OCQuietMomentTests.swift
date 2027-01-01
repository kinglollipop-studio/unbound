import Testing
@testable import OpenCodeKit

struct OCQuietMomentTests {
    @MainActor @Test func aMomentIsNeverReplayedOrCaughtUpLater() {
        let now = ContinuousClock.now
        let visible = OCQuietMark(at: now)
        #expect(visible.take(at: now, allowed: true))
        #expect(!visible.take(at: now, allowed: true))
        let covered = OCQuietMark(at: now)
        #expect(!covered.take(at: now, allowed: false))
        #expect(!covered.take(at: now, allowed: true))
        let late = OCQuietMark(at: now)
        #expect(!late.take(at: now.advanced(by: .seconds(1)), allowed: true))
    }
}
