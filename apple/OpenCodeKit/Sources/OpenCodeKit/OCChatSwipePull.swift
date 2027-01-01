import Foundation

enum OCDrawerEdge {
    /// The physical left edge of the window, not the leading edge of a pane or message.
    static let width: CGFloat = 44

    static func reservesSwipe(startX: CGFloat, displacementX: CGFloat) -> Bool {
        displacementX > 0 && startX <= width
    }
}

enum OCChatSwipeDirection: Sendable {
    case reply, tasks

    static func intended(x: CGFloat, y: CGFloat, startX: CGFloat) -> Self? {
        guard abs(x) > 1.8 * abs(y) else { return nil }
        // The existing sidebar has first use of the physical left edge.
        guard !OCDrawerEdge.reservesSwipe(startX: startX, displacementX: x) else { return nil }
        return x < 0 ? .tasks : .reply
    }

    func yields(to scrollRange: ClosedRange<CGFloat>, at offset: CGFloat) -> Bool {
        guard scrollRange.upperBound - scrollRange.lowerBound > 1 else { return false }
        return self == .reply ? offset > scrollRange.lowerBound + 1 : offset < scrollRange.upperBound - 1
    }
}

struct OCChatSwipePull: Equatable {
    enum Feedback { case ready, back }

    let direction: OCChatSwipeDirection
    private(set) var distance: CGFloat = 0

    // The old next-channel pull showed its destination at 48 and was ready at 80.
    var progress: CGFloat { min(1, max(0, (distance - 48) / 32)) }
    var presence: CGFloat { min(1, max(0, (distance - 12) / 36)) }
    var commits: Bool { distance >= 80 }
    var travel: CGFloat { min(distance, 80) * 0.72 + min(max(0, distance - 80) * 0.18, 18) }

    mutating func move(to x: CGFloat) -> Feedback? {
        let wasReady = commits
        distance = max(0, direction == .reply ? x : -x)
        guard commits != wasReady else { return nil }
        return commits ? .ready : .back
    }
}
