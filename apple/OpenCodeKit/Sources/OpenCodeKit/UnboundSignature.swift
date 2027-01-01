import SwiftUI

/// The channel and live-call marks share the same continuous signature.
enum UnboundStroke {
    static func path(bend: Double, lift: Double) -> Path {
        var line = Path()
        line.move(to: CGPoint(x: 7, y: 53))
        line.addCurve(to: CGPoint(x: 39, y: 33),
                      control1: CGPoint(x: 21, y: 59), control2: CGPoint(x: 39, y: 48))
        line.addCurve(to: CGPoint(x: 24, y: 46),
                      control1: CGPoint(x: 39, y: 13), control2: CGPoint(x: 24, y: 19))
        line.addCurve(to: CGPoint(x: 63, y: 36 - bend * 2),
                      control1: CGPoint(x: 24, y: 89 + lift * 4), control2: CGPoint(x: 58, y: 89))
        line.addCurve(to: CGPoint(x: 59, y: 59),
                      control1: CGPoint(x: 67, y: 20), control2: CGPoint(x: 56, y: 44))
        line.addCurve(to: CGPoint(x: 93, y: 56 - bend * 4),
                      control1: CGPoint(x: 65, y: 76), control2: CGPoint(x: 82, y: 69))
        return line
    }

    static func beam(_ index: Int, bend: Double = 0, length: Double = 1, push: Double = 0) -> Path {
        let angle = [-1.52, -0.82, -0.06][index] + bend * 0.12
        let near = 9 + push, far = near + (index == 1 ? 15 : 10) * length
        var path = Path()
        path.move(to: CGPoint(x: 76 + near * cos(angle), y: 33 + near * sin(angle)))
        path.addLine(to: CGPoint(x: 76 + far * cos(angle), y: 33 + far * sin(angle)))
        return path
    }
}

/// Breakaway, at rest. A heavier line keeps the loop open at compact toolbar sizes.
struct UnboundSignature: View {
    let size: CGFloat
    let ink: Color
    let spark: Color

    static func lineWidth(_ size: CGFloat) -> CGFloat { size < 33 ? 7.9 : 6.25 }
    static func beamWidth(_ size: CGFloat) -> CGFloat { size < 33 ? 6.8 : 5.2 }

    var body: some View {
        Canvas { context, bounds in
            let scale = min(bounds.width, bounds.height) / 100
            context.scaleBy(x: scale, y: scale)
            context.stroke(UnboundStroke.path(bend: 0, lift: 0), with: .color(ink),
                           style: StrokeStyle(lineWidth: Self.lineWidth(size), lineCap: .round, lineJoin: .round))
            for index in 0..<3 {
                context.stroke(UnboundStroke.beam(index), with: .color(spark),
                               style: StrokeStyle(lineWidth: Self.beamWidth(size), lineCap: .round))
            }
        }
        .frame(width: size, height: size)
    }
}
