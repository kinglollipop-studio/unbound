import CoreGraphics
import Foundation
import Testing
@testable import OpenCodeKit

private let geometry = OCWatchMotionGeometry(room: CGSize(width: 390, height: 760), window: CGSize(width: 236, height: 160))

@Test func watchThrowProjectsTheVelocityThenClampsTheLanding() {
    let start = CGPoint(x: 80, y: 150)
    let velocity = CGSize(width: 500, height: -200)
    #expect(geometry.release(at: start, velocity: velocity).point == CGPoint(x: 137.5, y: 127))
    #expect(geometry.release(at: start, velocity: velocity, reduceMotion: true).point == start)
    #expect(geometry.release(at: start, velocity: CGSize(width: 1_000, height: -2_000)).point == CGPoint(x: 146, y: 8))
}

@Test func watchTuckRequiresAnEdgeAndHalfTheWindowByPositionOrVelocity() {
    func release(_ x: CGFloat, _ velocity: CGFloat) -> OCWatchEdge? {
        geometry.release(at: CGPoint(x: x, y: 150), velocity: CGSize(width: velocity, height: 0)).edge
    }
    #expect(release(154, 1_500) == nil)
    #expect(release(174, 600) == nil)
    #expect(release(174, 625) == .right)
    #expect(release(272, 0) == .right)
    #expect(release(-118, 0) == .left)
    #expect(release(-20, 625) == nil)
    #expect(release(-20, -625) == .left)
    let quiet = geometry.release(at: CGPoint(x: 174, y: 150), velocity: CGSize(width: 625, height: 0), reduceMotion: true)
    #expect(quiet.edge == .right && quiet.point.x == 358)
}

enum WatchTabViewport: CaseIterable, Sendable {
    case unfolded, folded

    var size: CGSize {
        // Duo landscape and folded captures: 2853 × 2007 and 1398 × 2034 at 3×.
        switch self {
        case .unfolded: CGSize(width: 951, height: 669)
        case .folded: CGSize(width: 466, height: 678)
        }
    }

    var gutter: CGFloat { self == .unfolded ? 72 : 0 }
}

@Test(arguments: WatchTabViewport.allCases, [OCWatchEdge.left, .right])
func aTuckedWatchMovesVerticallyWithoutRestoring(_ viewport: WatchTabViewport, edge: OCWatchEdge) {
    let dock = OCWatchDockGeometry(room: CGSize(width: viewport.size.width - viewport.gutter, height: viewport.size.height))
    let landing = dock.place(from: edge, heightFraction: 150 / dock.travel, by: CGSize(width: 0, height: 44))
    #expect(landing.edge == edge)
    #expect(abs(landing.height * dock.travel - 194) < 0.001)
    #expect(dock.place(from: edge, heightFraction: 0.5, by: CGSize(width: 0, height: 1_000)).height == 1)
}

@Test(arguments: WatchTabViewport.allCases, [OCWatchEdge.left, .right])
func aTuckedWatchCrossesToTheOtherEdgeWithoutPullingOpen(_ viewport: WatchTabViewport, edge: OCWatchEdge) {
    let dock = OCWatchDockGeometry(room: CGSize(width: viewport.size.width - viewport.gutter, height: viewport.size.height))
    let inward = -edge.rawValue
    let threshold = dock.place(from: edge, heightFraction: 0.5, by: CGSize(width: inward * 12, height: 0))
    #expect(threshold.edge == edge)
    let crossing = dock.place(from: edge, heightFraction: 0.5, by: CGSize(width: inward * dock.room.width, height: 0))
    #expect(crossing.edge != edge && crossing.height == 0.5)
}

@Test func theWatchResistsButDoesNotJumpAtVerticalBounds() {
    let belowTop = geometry.dragged(from: CGPoint(x: 60, y: 18), by: CGSize(width: 0, height: -19))
    #expect(belowTop.y < 8 && belowTop.y > -1)
    #expect(geometry.dragged(from: CGPoint(x: 60, y: 18), by: CGSize(width: 0, height: -10)).y == 8)
    #expect(geometry.release(at: belowTop, velocity: .zero).point.y == 8)
}

@Test func aWatchSpringStartsWhereTheFingerWasWithItsReleaseVelocity() {
    let origin = CGPoint(x: 80, y: 150)
    let spring = OCWatchMotionFlight(from: origin, to: CGPoint(x: 138, y: 127),
                                     velocity: CGSize(width: 500, height: -200), started: 10, tucking: false)
    #expect(spring.point(at: 10) == origin)
    let first = spring.point(at: 10.0001)
    #expect(abs((first.x - origin.x) / 0.0001 - 500) < 2)
    #expect(abs((first.y - origin.y) / 0.0001 + 200) < 2)
    #expect(spring.point(at: 11) == CGPoint(x: 138, y: 127))
}

@Test func watchReleaseVelocityUsesTheLastEightyFiveMilliseconds() {
    let start = OCWatchStroke.Sample(point: .zero, time: 0)
    var stroke = OCWatchStroke(origin: .zero, start: start)
    for (x, time) in [(20.0, 0.10), (30, 0.11), (40, 0.12)] {
        stroke.append(.init(point: CGPoint(x: x, y: 0), time: time), from: start.point)
    }
    #expect(abs(stroke.velocity.width - 388.235) < 0.1)
    stroke.append(.init(point: CGPoint(x: 40, y: 0), time: 0.28), from: start.point)
    #expect(stroke.velocity == .zero)
}

@Test func returningToTheStartDoesNotTurnAWatchDragBackIntoATap() {
    let start = OCWatchStroke.Sample(point: CGPoint(x: 75, y: 150), time: 1)
    var stroke = OCWatchStroke(origin: start.point, start: start)
    stroke.append(.init(point: CGPoint(x: 79, y: 150), time: 1.1), from: start.point)
    #expect(!stroke.moved)
    stroke.append(.init(point: CGPoint(x: 81, y: 150), time: 1.12), from: start.point)
    #expect(stroke.moved)
    stroke.append(.init(point: start.point, time: 1.3), from: start.point)
    stroke.append(.init(point: start.point, time: 1.5), from: start.point)
    #expect(stroke.moved && stroke.velocity == .zero)
    #expect(geometry.release(at: start.point, velocity: stroke.velocity).point == start.point)
}
