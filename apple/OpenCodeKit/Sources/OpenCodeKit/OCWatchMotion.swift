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

    static let strip: CGFloat = 22
    static let target: CGFloat = 44
    static let corner: CGFloat = 24
    static let tabCorner: CGFloat = 12
    static let dragThreshold: CGFloat = 5

    let room: CGSize
    let window: CGSize
    var edgeBounds: CGRect? = nil
    private var margin: CGFloat { OCWatchSpot.margin }
    var rightLimit: CGFloat { max(0, room.width - window.width) }
    private var bottomLimit: CGFloat { max(margin, room.height - window.height - margin) }
    var leftEdge: CGFloat { edgeBounds?.minX ?? 0 }
    var rightEdge: CGFloat { edgeBounds?.maxX ?? room.width }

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
        CGPoint(x: edge.right ? rightEdge - Self.strip : leftEdge + Self.strip - window.width,
                y: min(max(y, margin), bottomLimit))
    }

    func edgeOrigin(_ edge: OCWatchEdge, tab: CGRect) -> CGPoint {
        CGPoint(x: edge.right ? tab.minX : tab.maxX - window.width, y: tab.midY - window.height / 2)
    }

    func visiblePortion(of point: CGPoint, tabHeight: CGFloat) -> CGRect {
        let left = max(0, leftEdge - point.x)
        let right = max(0, point.x + window.width - rightEdge)
        let clipped = left + right
        let progress = min(1, clipped / max(1, window.width - Self.strip))
        let height = window.height + (tabHeight - window.height) * progress
        let y = point.y + (window.height - height) / 2
        let top = max(y, edgeBounds?.minY ?? y)
        let bottom = min(y + height, edgeBounds?.maxY ?? y + height)
        return CGRect(x: point.x + left, y: top, width: max(Self.strip, window.width - clipped), height: max(0, bottom - top))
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
    static let tabHeight: CGFloat = 72
    let room: CGSize
    var length: CGFloat = OCWatchDockGeometry.tabHeight

    var inset: CGFloat { min(OCWatchSpot.margin, max(0, (room.height - length) / 2)) }
    var travel: CGFloat { max(0, room.height - length - 2 * inset) }

    func bounded(_ height: CGFloat) -> CGFloat { min(travel, max(0, height)) }

    func face(in lane: CGRect, edge: OCWatchEdge, heightFraction: Double) -> CGRect {
        let strip = OCWatchMotionGeometry.strip
        return CGRect(x: edge.right ? lane.maxX - strip : lane.minX, y: lane.minY + inset + bounded(travel * heightFraction),
                      width: strip, height: length)
    }

    func pull(from edge: OCWatchEdge, by stroke: CGSize) -> CGFloat? {
        let inward = -stroke.width * edge.rawValue
        guard inward > 0, inward <= min(100, room.width / 3), abs(stroke.height) <= 12,
              place(from: edge, heightFraction: 0, by: stroke).edge == edge else { return nil }
        return inward
    }

    func restorePull(from edge: OCWatchEdge, by stroke: CGSize) -> Bool {
        pull(from: edge, by: stroke).map { $0 >= 28 } == true
    }

    func place(from edge: OCWatchEdge, heightFraction: Double, by stroke: CGSize) -> (edge: OCWatchEdge, height: Double) {
        let inset = OCWatchMotionGeometry.target / 2
        let start = edge.right ? room.width - inset : inset
        let landing: OCWatchEdge = start + stroke.width < room.width / 2 ? .left : .right
        let height = bounded(travel * heightFraction + stroke.height)
        return (landing, travel > 0 ? Double(height / travel) : heightFraction)
    }
}

struct OCWatchEdgePull: Equatable {
    let translation: CGSize
    let velocity: CGSize
}

enum OCWatchPictureSize {
    static let controlTarget: CGFloat = 48

    static func fit(aspect: CGFloat, preferredWidth: CGFloat, minimumWidth: CGFloat = 236, room: CGSize) -> CGSize {
        let aspect = aspect.isFinite && aspect > 0 ? aspect : 1.6
        let margin = 2 * OCWatchSpot.margin
        // A short window or keyboard should tuck the picture instead of
        // shrinking it into a tiny, still-interactive patch.
        let minimum = minimumWidth * min(1, aspect / 1.6)
        let available = min(room.width - margin, (room.height - margin) * aspect)
        let pictureWidth = min(preferredWidth, max(minimum, available)).rounded(.down)
        // The image fits within the panel; a portrait image cannot squeeze
        // the three top controls together or force the panel to grow taller.
        let panelWidth = max(pictureWidth, 3 * controlTarget + 32)
        return CGSize(width: panelWidth, height: (pictureWidth / aspect).rounded(.down))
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

    func velocity(at now: TimeInterval) -> CGSize {
        let elapsed = max(0, now - started)
        guard elapsed < Self.duration else { return .zero }
        let rate: CGFloat = tucking ? 22 : 17
        let decay = exp(-rate * elapsed)
        func axis(_ start: CGFloat, _ target: CGFloat, _ speed: CGFloat) -> CGFloat {
            (speed - rate * (speed + rate * (start - target)) * elapsed) * decay
        }
        return CGSize(width: axis(from.x, to.x, velocity.width), height: axis(from.y, to.y, velocity.height))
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
