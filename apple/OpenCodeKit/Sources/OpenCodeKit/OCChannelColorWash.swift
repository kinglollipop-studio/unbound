import QuartzCore
import SwiftUI

struct OCColorWashReceipt {
    private var colors: (old: String, new: String)?

    mutating func saved(from previous: String, to saved: String) {
        colors = previous == saved ? nil : (previous, saved)
    }

    mutating func take(visible color: String) -> String? {
        defer { colors = nil }
        return colors?.new == color ? colors?.old : nil
    }
}

struct OCChannelColorWash {
    let from: String
    let to: String
    let mark: OCQuietMark

    @MainActor func draw(in layer: CALayer, icon: String, palette: DuetPalette, environment: EnvironmentValues) {
        let dark = environment.colorScheme == .dark
        func fill(_ color: String) -> CGColor { palette.channelFill(color, dark: dark).resolve(in: environment).cgColor }
        func ink(_ color: String) -> CGColor { palette.channelTint(color).resolve(in: environment).cgColor }
        layer.backgroundColor = fill(from)
        layer.cornerRadius = 32 * 0.29
        layer.masksToBounds = true

        let pool = CAShapeLayer()
        let path = CGMutablePath()
        path.move(to: CGPoint(x: -38, y: 1))
        path.addQuadCurve(to: CGPoint(x: -4, y: -42), control: CGPoint(x: -40, y: -41))
        path.addQuadCurve(to: CGPoint(x: 43, y: -5), control: CGPoint(x: 32, y: -43))
        path.addQuadCurve(to: CGPoint(x: 37, y: 31), control: CGPoint(x: 55, y: 16))
        path.addQuadCurve(to: CGPoint(x: -3, y: 48), control: CGPoint(x: 19, y: 46))
        path.addQuadCurve(to: CGPoint(x: -38, y: 1), control: CGPoint(x: -38, y: 44))
        path.closeSubpath()
        pool.path = path
        pool.fillColor = fill(to)
        layer.addSublayer(pool)
        let spread = CABasicAnimation(keyPath: "transform.scale")
        spread.fromValue = 0.001
        spread.toValue = 1
        spread.duration = 0.42
        spread.timingFunction = CAMediaTimingFunction(controlPoints: 0.42, 0.05, 0.25, 0.95)
        pool.add(spread, forKey: "wash")

        // Render the unchanged symbol once at display resolution. Its alpha stays
        // fixed while Core Animation changes the tint, never the icon's shape.
        let renderer = ImageRenderer(content: Image(systemName: icon)
            .font(.system(size: 36, weight: .medium)).foregroundStyle(.white).frame(width: 72, height: 72))
        renderer.scale = environment.displayScale
        guard let image = renderer.cgImage else { return }
        let mask = CALayer()
        mask.frame = layer.bounds
        mask.contents = image
        let symbol = CALayer()
        symbol.frame = layer.bounds
        symbol.mask = mask
        symbol.backgroundColor = ink(to)
        layer.addSublayer(symbol)
        let color = CAKeyframeAnimation(keyPath: "backgroundColor")
        color.values = [ink(from), ink(from), ink(to), ink(to)]
        color.keyTimes = [0, 0.25, 0.77, 1]
        color.duration = 0.42
        symbol.add(color, forKey: "color")
    }
}
