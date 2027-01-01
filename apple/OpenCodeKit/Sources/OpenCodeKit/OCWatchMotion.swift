import CoreGraphics
import Foundation

enum OCWatchEdge: CGFloat, Sendable {
    case left = -1, right = 1

    var right: Bool { self == .right }
}

struct OCWatchMotionGeometry: Equatable, Sendable {
    struct Landing: Sendable {
        let point: CGPoint
        let edge: OCWatchEdge?
    }

    static let strip: CGFloat = 32
    static let target: CGFloat = 44
    static let dragThreshold: CGFloat = 5

    let room: CGSize
    let window: CGSize
    private var margin: CGFloat { OCWatchSpot.margin }
    var rightLimit: CGFloat { max(0, room.width - window.width) }
    private var bottomLimit: CGFloat { max(margin, room.height - window.height - margin) }

    func visible(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, margin), max(margin, rightLimit - margin)),
                y: min(max(point.y, margin), bottomLimit))
    }

    func edge(at x: CGFloat) -> OCWatchEdge? {
        if x < 0 { return .left }
        if x > rightLimit { return .right }
        return nil
    }

    func tucked(_ edge: OCWatchEdge, y: CGFloat) -> CGPoint {
        CGPoint(x: edge.right ? room.width - Self.strip : Self.strip - window.width,
                y: min(max(y, margin), bottomLimit))
    }

    func dragged(from origin: CGPoint, by delta: CGSize) -> CGPoint {
        let proposed = origin.x + delta.width
        let x = min(max(proposed, tucked(.left, y: 0).x), tucked(.right, y: 0).x)
        let y = origin.y + delta.height
        let bounded = min(max(y, margin), bottomLimit)
        let excess = y - bounded
        // Only the excess resists: tracking stays continuous where the finger crosses a bound.
        return CGPoint(x: x, y: bounded + 26 * excess / (26 + abs(excess)))
    }

    func release(at point: CGPoint, velocity: CGSize, reduceMotion: Bool = false) -> Landing {
        let glide = reduceMotion ? CGSize.zero : velocity
        let projected = visible(CGPoint(x: point.x + glide.width * 0.115, y: point.y + glide.height * 0.115))
        if let edge = edge(at: point.x) {
            let beyond = edge.right ? point.x - rightLimit : -point.x
            if max(beyond, beyond + velocity.width * edge.rawValue * 0.160) >= window.width / 2 {
                return Landing(point: tucked(edge, y: projected.y), edge: edge)
            }
        }
        return Landing(point: projected, edge: nil)
    }
}

struct OCWatchDockGeometry {
    static let tabHeight: CGFloat = 88
    let room: CGSize
    var length: CGFloat = OCWatchDockGeometry.tabHeight

    var inset: CGFloat { min(OCWatchSpot.margin, max(0, (room.height - length) / 2)) }
    var travel: CGFloat { max(0, room.height - length - 2 * inset) }

    func bounded(_ height: CGFloat) -> CGFloat { min(travel, max(0, height)) }

    func place(from edge: OCWatchEdge, heightFraction: Double, by stroke: CGSize) -> (edge: OCWatchEdge, height: Double) {
        let inset = OCWatchMotionGeometry.target / 2
        let start = edge.right ? room.width - inset : inset
        let landing: OCWatchEdge = start + stroke.width < room.width / 2 ? .left : .right
        let height = bounded(travel * heightFraction + stroke.height)
        return (landing, travel > 0 ? Double(height / travel) : heightFraction)
    }
}

/// Evaluate the critically damped response at the current presentation time. On retarget or
/// pickup, position is sampled from the running flight rather than read from its saved destination.
struct OCWatchMotionFlight: Sendable {
    static let duration: TimeInterval = 0.56

    let from, to: CGPoint
    let velocity: CGSize
    let started: TimeInterval
    let tucking: Bool

    func point(at now: TimeInterval) -> CGPoint {
        let elapsed = max(0, now - started)
        guard elapsed < Self.duration else { return to }
        let rate: CGFloat = tucking ? 22 : 17
        let decay = exp(-rate * elapsed)
        func axis(_ start: CGFloat, _ target: CGFloat, _ speed: CGFloat) -> CGFloat {
            let error = start - target
            return target + (error + (speed + rate * error) * elapsed) * decay
        }
        return CGPoint(x: axis(from.x, to.x, velocity.width), y: axis(from.y, to.y, velocity.height))
    }
}

/// The last part of a pointer stroke, in window coordinates so its own motion cannot distort it.
struct OCWatchStroke: Sendable {
    struct Sample: Sendable {
        let point: CGPoint
        let time: TimeInterval
    }

    let origin: CGPoint
    private(set) var moved = false
    private var samples: [Sample]

    init(origin: CGPoint, start: Sample) {
        self.origin = origin
        samples = [start]
    }

    mutating func append(_ sample: Sample, from start: CGPoint) {
        let distance = hypot(sample.point.x - start.x, sample.point.y - start.y)
        if distance > OCWatchMotionGeometry.dragThreshold { moved = true }
        samples.append(sample)
        while samples.count > 2, samples[1].time < sample.time - 0.085 { samples.removeFirst() }
    }

    var velocity: CGSize {
        guard moved, let first = samples.first, let last = samples.last, last.time > first.time,
              last.time - first.time <= 0.13 else { return .zero }
        let cutoff = last.time - 0.085
        let position: CGPoint
        if first.time < cutoff, let next = samples.dropFirst().first, next.time > first.time {
            let fraction = (cutoff - first.time) / (next.time - first.time)
            position = CGPoint(x: first.point.x + (next.point.x - first.point.x) * fraction,
                               y: first.point.y + (next.point.y - first.point.y) * fraction)
        } else { position = first.point }
        let elapsed = max(0.016, last.time - max(first.time, cutoff))
        func speed(_ distance: CGFloat) -> CGFloat { min(1_850, max(-1_850, distance / elapsed)) }
        return CGSize(width: speed(last.point.x - position.x), height: speed(last.point.y - position.y))
    }
}
