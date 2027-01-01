import QuartzCore
import SwiftUI

/// The mark as a badge. It sways while its conversation works.
public struct UnboundEmblemMedallion: View {
    let size: CGFloat
    let isWorking: Bool

    public init(size: CGFloat = 28, isWorking: Bool = false) {
        self.size = size
        self.isWorking = isWorking
    }

    public var body: some View {
        UnboundWorkingMark(size: size, motion: .sway, active: isWorking)
    }
}

/// How the mark moves. Each kind of work in a conversation has its own motion.
enum UnboundMotion: Hashable, Sendable {
    /// Thinking: bubbles rise out of the bowl and pop.
    case bubbles
    /// Writing: the line writes itself.
    case scribble
    /// Reading, searching and running: a small hop.
    case hop
    /// Everywhere else: the line sways and two strokes dim in turn.
    case sway

    /// How long it takes until the motion repeats. A hop leans the other way each time.
    var period: Double {
        switch self {
        case .bubbles: 2.7
        case .scribble: 3.2
        case .hop: 3.6
        case .sway: 2.8
        }
    }
}

/// One moment of a motion, in the mark's own 100-point square.
struct UnboundPose: Equatable, Sendable {
    struct Bubble: Equatable, Sendable { var x, y, radius, opacity: Double }
    struct Beam: Equatable, Sendable { var length = 1.0, push = 0.0, opacity = 1.0 }

    var bend = 0.0, lift = 0.0
    /// The part of the line that is drawn, and how faint the rest is.
    var line = 0.0...1.0
    var ghost = 0.0
    var rise = 0.0, tilt = 0.0, width = 1.0, height = 1.0
    var beams = [Beam(), Beam(), Beam()]
    var bubbles = Array(repeating: Bubble(x: 49.5, y: 63, radius: 0, opacity: 0), count: 3)

    init() {}

    init(_ motion: UnboundMotion, time: Double) {
        let time = max(0, time)
        switch motion {
        case .bubbles: bubble(time / motion.period)
        case .scribble: scribble((time / motion.period).truncatingRemainder(dividingBy: 1))
        case .hop: hop(time / motion.period * 2)
        case .sway: sway(time / motion.period * 2 * .pi)
        }
    }

    func beam(_ index: Int) -> Path {
        UnboundStroke.beam(index, bend: bend, length: beams[index].length, push: beams[index].push)
    }

    /// Turns and squashes around the point where the mark stands.
    var placement: CGAffineTransform {
        CGAffineTransform(translationX: 50, y: 82 - rise)
            .rotated(by: tilt * .pi / 180)
            .scaledBy(x: width, y: height)
            .translatedBy(x: -50, y: -82)
    }

    private static func clamp(_ value: Double) -> Double { min(1, max(0, value)) }
    private static func ease(_ value: Double) -> Double { let v = clamp(value); return v * v * (3 - 2 * v) }

    private mutating func bubble(_ turns: Double) {
        bend = 0.45 * sin(turns * 2 * .pi)
        lift = 0.8 * sin(turns * 4 * .pi)
        for index in beams.indices {
            // The first round starts one bubble at a time.
            let own = turns - Double(index) / 3
            guard own >= 0 else { beams[index].length = 0.8; continue }
            let progress = own.truncatingRemainder(dividingBy: 1)
            let climb = Self.clamp(progress / 0.62), pop = Self.clamp((progress - 0.62) / 0.1)
            if progress < 0.72 {
                bubbles[index] = Bubble(x: 49.5 + 2.5 * sin(climb * 7 + Double(index) * 2), y: 63 - 49 * climb,
                                        radius: 5.2 * Self.ease(climb / 0.35) * (1 + pop * 0.55), opacity: 1 - pop)
            }
            // Each bubble that pops makes its own stroke jump.
            let kick = sin(Self.clamp((progress - 0.62) / 0.3) * .pi)
            beams[index] = Beam(length: 0.8 + kick * 0.75, push: kick * 4)
        }
    }

    private mutating func scribble(_ progress: Double) {
        ghost = 0.16
        line = progress < 0.8 ? 0...Self.ease(progress / 0.46) : Self.ease((progress - 0.8) / 0.2)...1
        for index in beams.indices {
            let grow = Self.clamp((progress - 0.44 - Double(index) * 0.045) / 0.11)
            beams[index].length = grow * (1 + 0.75 * sin(grow * .pi)) * (1 - Self.ease((progress - 0.8) / 0.12))
        }
    }

    private mutating func sway(_ phase: Double) {
        bend = sin(phase)
        lift = sin(phase * 2)
        for index in beams.indices where index != 1 { beams[index].opacity = 0.42 + 0.28 * bend }
    }

    private mutating func hop(_ turns: Double) {
        let progress = turns.truncatingRemainder(dividingBy: 1)
        let air = Self.clamp((progress - 0.2) / 0.38), up = 4 * air * (1 - air)
        let settle = Self.clamp((progress - 0.58) / 0.32)
        let crouch = 0.11 * sin(Self.clamp(progress / 0.2) * .pi)
        let wobble = 0.1 * sin(settle * 2 * .pi) * (1 - settle)
        let squash = crouch + wobble - 0.05 * up
        rise = 12 * up
        tilt = (Int(turns).isMultiple(of: 2) ? 7 : -7) * up
        width = 0.93 * (1 + squash * 0.7)
        height = 0.93 * (1 - squash)
        lift = -0.8 * up
        let land = sin(Self.clamp((progress - 0.58) / 0.3) * .pi)
        beams = Array(repeating: Beam(length: 0.75 + land * 0.75 - up * 0.2, push: land * 4), count: 3)
    }
}

/// The mark while something works. It rests when the conversation is hidden
/// or Reduce Motion is on.
struct UnboundWorkingMark: View {
    let size: CGFloat
    let motion: UnboundMotion
    let active: Bool
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if active && !reduceMotion {
                // Room around the mark, so a stroke that jumps isn't cut off.
                UnboundMovingMark(size: size, motion: motion, ink: palette.ink, spark: palette.markSpark)
                    .frame(width: size * 1.2, height: size * 1.2)
                    .padding(-size * 0.1)
                    .allowsHitTesting(false)
            } else {
                UnboundSignature(size: size, ink: palette.ink, spark: palette.markSpark)
            }
        }
        .frame(width: size, height: size)
        // A button that shows the mark still takes a tap on it.
        .contentShape(Rectangle())
        .accessibilityHidden(true)
    }
}

private struct UnboundMovingMark: OCArtifactRepresentable {
    let size: CGFloat
    let motion: UnboundMotion
    let ink: Color
    let spark: Color

    #if os(macOS)
    func makeNSView(context: Context) -> UnboundMovingMarkView { UnboundMovingMarkView() }
    func updateNSView(_ view: UnboundMovingMarkView, context: Context) { update(view, context) }
    #else
    func makeUIView(context: Context) -> UnboundMovingMarkView { UnboundMovingMarkView() }
    func updateUIView(_ view: UnboundMovingMarkView, context: Context) { update(view, context) }
    #endif

    private func update(_ view: UnboundMovingMarkView, _ context: Context) {
        view.show(motion, size: size)
        view.tint(ink: ink.resolve(in: context.environment).cgColor, spark: spark.resolve(in: context.environment).cgColor)
    }
}

final class UnboundMovingMarkView: OCLoopingLayersView {
    private lazy var ghost = shape()
    private lazy var line = shape()
    private lazy var beams = (0..<3).map { _ in shape() }
    private lazy var bubbles = (0..<3).map { _ in shape() }
    private var shown: (motion: UnboundMotion, size: CGFloat)?

    override init() {
        super.init()
        // The order in which they are drawn.
        _ = (ghost, line, beams, bubbles)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func tint(ink: CGColor, spark: CGColor) {
        Self.still {
            ghost.strokeColor = ink
            line.strokeColor = ink
            beams.forEach { $0.strokeColor = spark }
            bubbles.forEach { $0.fillColor = spark }
        }
    }

    /// A new motion starts from its own beginning.
    func show(_ motion: UnboundMotion, size: CGFloat) {
        if let shown, shown == (motion, size) { return }
        shown = (motion, size)
        let period = motion.period, times = Self.times(period: period)
        // Only the bubbles begin differently: they start one at a time.
        let intro = motion == .bubbles ? times.map { UnboundPose(motion, time: $0) } : nil
        let poses = times.map { UnboundPose(motion, time: period + $0) }
        let start = canvas.convertTime(CACurrentMediaTime(), from: nil)
        let scale = Double(size) / 100
        let placed = CGAffineTransform(translationX: size * 0.1, y: size * 0.1).scaledBy(x: scale, y: scale)

        func number(_ layer: CALayer, _ key: String, _ value: (UnboundPose) -> Double) {
            layer.play(numbers: key, poses.map(value), intro: intro?.map(value), period: period, from: start)
        }
        func draw(_ layer: CAShapeLayer, width: CGFloat, opacity: (UnboundPose) -> Double, path: (UnboundPose) -> Path) {
            layer.isHidden = (poses + (intro ?? [])).allSatisfy { opacity($0) == 0 }
            if layer.isHidden { return layer.removeAllAnimations() }
            var frames: [Any] = [], first: [Any] = []
            for pose in poses { frames.append(path(pose).applying(pose.placement.concatenating(placed)).cgPath) }
            for pose in intro ?? [] { first.append(path(pose).applying(pose.placement.concatenating(placed)).cgPath) }
            layer.play("path", frames, intro: first.isEmpty ? nil : first, period: period, from: start)
            number(layer, "opacity", opacity)
            // The pen thins and thickens with the mark.
            number(layer, "lineWidth") { Double(width) * scale * ($0.width * $0.height).squareRoot() }
        }

        Self.still {
            let pen = UnboundSignature.lineWidth(size)
            draw(ghost, width: pen, opacity: { $0.ghost }, path: { UnboundStroke.path(bend: $0.bend, lift: $0.lift) })
            draw(line, width: pen, opacity: { $0.line.upperBound - $0.line.lowerBound > 0.005 ? 1 : 0 },
                 path: { UnboundStroke.path(bend: $0.bend, lift: $0.lift) })
            number(line, "strokeStart") { $0.line.lowerBound }
            number(line, "strokeEnd") { $0.line.upperBound }
            for (index, layer) in beams.enumerated() {
                draw(layer, width: UnboundSignature.beamWidth(size),
                     opacity: { $0.beams[index].length > 0.03 ? $0.beams[index].opacity : 0 },
                     path: { $0.beam(index) })
            }
            for (index, layer) in bubbles.enumerated() {
                draw(layer, width: 0, opacity: { $0.bubbles[index].opacity }, path: { pose in
                    let bubble = pose.bubbles[index]
                    return Path(ellipseIn: CGRect(x: bubble.x - bubble.radius, y: bubble.y - bubble.radius,
                                                  width: bubble.radius * 2, height: bubble.radius * 2))
                })
            }
        }
    }
}
