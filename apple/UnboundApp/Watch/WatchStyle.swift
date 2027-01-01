import SwiftUI

enum WatchStyle {
    static let ink = color(0xF4F3F1), muted = color(0xC3C1BE), quiet = color(0x6F6D68)
    static let card = color(0x232323), raised = color(0x2C2C2C)
    static let spark = color(0xFF9375), work = color(0x83AFFF)
    static let mine = color(0x4B1F0B), mineInk = color(0xFFF1E9)
    static let end = color(0xD33A2C), refuse = color(0x3A1714), refuseInk = color(0xFFB4A8)
    static let onLight = color(0x1A1918)

    private static func color(_ hex: UInt32) -> Color {
        Color(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// Unbound's mark. It moves only while something is going on.
struct WatchMark: View {
    let size: CGFloat
    var moving = false
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: !moving || still || dimmed)) { time in
            let turn = moving && !still && !dimmed
                ? time.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.8) / 2.8 * 2 * .pi : 0
            WatchMarkFrame(turn: turn, moving: moving)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// One frame of the mark, which is all the watch face can show.
struct WatchMarkFrame: View {
    var turn = 0.0
    var moving = false

    var body: some View {
        Canvas { context, bounds in Self.draw(in: context, size: bounds, turn: turn, moving: moving) }
    }

    private static func draw(in base: GraphicsContext, size: CGSize, turn: Double, moving: Bool) {
        var context = base
        let scale = min(size.width, size.height) / 100
        context.scaleBy(x: scale, y: scale)
        context.stroke(line(bend: sin(turn), lift: sin(turn * 2)), with: .color(WatchStyle.ink),
                       style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round))
        for (index, angle) in [-1.52, -0.82, -0.06].enumerated() {
            let pulse = moving ? 0.5 + 0.5 * cos(turn * 2 - Double(index) * 2 * .pi / 3) : 0.5
            let length = (index == 1 ? 13 : 8) + 5 * pulse
            let start = CGPoint(x: 76 + 9 * cos(angle), y: 33 + 9 * sin(angle))
            var beam = Path()
            beam.move(to: start)
            beam.addLine(to: CGPoint(x: start.x + length * cos(angle), y: start.y + length * sin(angle)))
            context.stroke(beam, with: .color(WatchStyle.spark), style: StrokeStyle(lineWidth: 6, lineCap: .round))
        }
    }

    /// The same line as `UnboundStroke` in the iPhone app.
    static func line(bend: Double, lift: Double) -> Path {
        var line = Path()
        line.move(to: CGPoint(x: 7, y: 53))
        line.addCurve(to: CGPoint(x: 39, y: 33), control1: CGPoint(x: 21, y: 59), control2: CGPoint(x: 39, y: 48))
        line.addCurve(to: CGPoint(x: 24, y: 46), control1: CGPoint(x: 39, y: 13), control2: CGPoint(x: 24, y: 19))
        line.addCurve(to: CGPoint(x: 63, y: 36 - bend * 2),
                      control1: CGPoint(x: 24, y: 89 + lift * 4), control2: CGPoint(x: 58, y: 89))
        line.addCurve(to: CGPoint(x: 59, y: 59), control1: CGPoint(x: 67, y: 20), control2: CGPoint(x: 56, y: 44))
        line.addCurve(to: CGPoint(x: 93, y: 56 - bend * 4), control1: CGPoint(x: 65, y: 76), control2: CGPoint(x: 82, y: 69))
        return line
    }
}

/// A wide button: one main answer, and the others as easy to press.
struct WatchButtonStyle: ButtonStyle {
    enum Kind { case main, plain, refuse }
    var kind = Kind.plain

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(kind == .main ? WatchStyle.onLight : kind == .refuse ? WatchStyle.refuseInk : WatchStyle.ink)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(kind == .main ? WatchStyle.ink : kind == .refuse ? WatchStyle.refuse : WatchStyle.raised,
                        in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct WatchRoundStyle: ButtonStyle {
    enum Kind { case main, plain, end }
    var kind = Kind.plain
    var size: CGFloat = 46

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.title3.weight(.medium))
            .labelStyle(.iconOnly)
            .foregroundStyle(kind == .main ? WatchStyle.onLight : WatchStyle.ink)
            .frame(width: size, height: size)
            .background(kind == .main ? WatchStyle.ink : kind == .end ? WatchStyle.end : WatchStyle.raised, in: Circle())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// A picture, a title and a sentence, for a screen with nothing else to show.
struct WatchNotice<Actions: View>: View {
    let symbol: String?
    let title: LocalizedStringKey
    let text: String
    @ViewBuilder let actions: Actions

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                if let symbol { Image(systemName: symbol).font(.largeTitle).foregroundStyle(WatchStyle.muted).accessibilityHidden(true) }
                else { WatchMark(size: 56) }
                Text(title).font(.headline)
                Text(verbatim: text).font(.footnote).foregroundStyle(WatchStyle.muted).multilineTextAlignment(.center)
                actions.padding(.top, 4)
            }
            .frame(maxWidth: .infinity)
        }
    }
}
