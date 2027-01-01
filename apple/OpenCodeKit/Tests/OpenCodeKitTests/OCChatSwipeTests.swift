import Foundation
import Testing
@testable import OpenCodeKit

struct OCChatSwipeTests {
    @Test func drawerReservesOnlyRightwardSwipesAtThePhysicalLeftEdge() {
        #expect(OCDrawerEdge.reservesSwipe(startX: 40, displacementX: 21))
        #expect(!OCDrawerEdge.reservesSwipe(startX: 40, displacementX: -21))
        #expect(!OCDrawerEdge.reservesSwipe(startX: 45, displacementX: 21))
    }

    @Test @MainActor func interruptedDrawerPullReturnsToItsStartingSide() {
        let pull = OCDrawerPull()
        pull.open = 0.8
        #expect(!pull.settlesOpen(startedOpen: false, projectedDistance: nil, width: 260))
        #expect(pull.settlesOpen(startedOpen: false, projectedDistance: 200, width: 260))
        pull.open = 0.2
        #expect(pull.settlesOpen(startedOpen: true, projectedDistance: nil, width: 260))
        #expect(!pull.settlesOpen(startedOpen: true, projectedDistance: -200, width: 260))
    }

    @Test func requiresClearHorizontalIntentAndLeavesTheDrawerEdgeAlone() {
        let origin: CGFloat = 70
        #expect(OCChatSwipeDirection.intended(x: 18, y: 10, startX: origin) == nil)
        #expect(OCChatSwipeDirection.intended(x: 19, y: 10, startX: 40) == nil)
        #expect(OCChatSwipeDirection.intended(x: 19, y: 10, startX: 44) == nil)
        #expect(OCChatSwipeDirection.intended(x: 19, y: 10, startX: 44.01) == .reply)
        #expect(OCChatSwipeDirection.intended(x: -19, y: 10, startX: 44) == .tasks)
        #expect(OCChatSwipeDirection.intended(x: -4, y: 45, startX: origin) == nil)
    }

    @Test func nestedScrollKeepsSwipesOnlyWhileItCanMoveThatWay() {
        let limits: ClosedRange<CGFloat> = -12...300
        #expect(OCChatSwipeDirection.reply.yields(to: limits, at: 17))
        #expect(OCChatSwipeDirection.tasks.yields(to: limits, at: 17))
        #expect(!OCChatSwipeDirection.reply.yields(to: limits, at: -12))
        #expect(OCChatSwipeDirection.tasks.yields(to: limits, at: -12))
        #expect(!OCChatSwipeDirection.tasks.yields(to: limits, at: 300))
        #expect(!OCChatSwipeDirection.tasks.yields(to: 0...0, at: 0))
    }

    @Test(arguments: [OCChatSwipeDirection.reply, .tasks])
    func crossingReversingAndReleasing(_ direction: OCChatSwipeDirection) {
        var pull = OCChatSwipePull(direction: direction)
        let sign: CGFloat = direction == .reply ? 1 : -1
        #expect(pull.move(to: sign * 47) == nil)
        #expect(pull.progress < 1)
        #expect(!pull.commits)
        #expect(pull.move(to: sign * 80) == .ready)
        #expect(pull.progress == 1)
        #expect(pull.commits)
        #expect(pull.travel < 80)
        #expect(pull.move(to: sign * 99) == nil)
        #expect(pull.move(to: sign * 79) == .back)
        #expect(!pull.commits)
        #expect(pull.move(to: sign * -99) == nil)
        #expect(pull.travel == 0)
        #expect(pull.move(to: sign * 80) == .ready)
    }
}
