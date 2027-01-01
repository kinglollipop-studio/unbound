import QuartzCore
import SwiftUI

struct OCRepositoryCopyMark: Equatable {
    private var sawCopy = false

    @MainActor mutating func received(_ copy: OCProjectRepositories.Copy) -> Bool {
        switch copy {
        case .copying: sawCopy = true
        // A stopped copy is verified on disk by the existing read before it can be ready.
        case .checking: break
        case .missing: sawCopy = false
        case .ready:
            defer { sawCopy = false }
            return sawCopy
        }
        return false
    }

    static func draw(in layer: CALayer, ink: CGColor, paper: CGColor) {
        func shape(_ path: CGPath, fill: CGColor? = nil, width: CGFloat = 2.15) -> CAShapeLayer {
            let line = CAShapeLayer()
            line.path = path
            line.strokeColor = ink
            line.fillColor = fill
            line.lineWidth = width
            line.lineJoin = .round
            line.lineCap = .round
            return line
        }

        let page = CGMutablePath()
        page.move(to: CGPoint(x: 8.5, y: 3))
        page.addLines(between: [CGPoint(x: 26, y: 3), CGPoint(x: 26, y: 29), CGPoint(x: 8.5, y: 29)])
        page.addQuadCurve(to: CGPoint(x: 5, y: 25.5), control: CGPoint(x: 5, y: 29))
        page.addLine(to: CGPoint(x: 5, y: 6.5))
        page.addQuadCurve(to: CGPoint(x: 8.5, y: 3), control: CGPoint(x: 5, y: 3))
        page.closeSubpath()
        layer.addSublayer(shape(page, fill: paper))

        let rules = CGMutablePath()
        for (end, y) in [(22.0, 8.0), (19, 12), (20, 16)] {
            rules.move(to: CGPoint(x: 9, y: y))
            rules.addLine(to: CGPoint(x: end, y: y))
        }
        let words = shape(rules, width: 1.4)
        words.opacity = 0.62
        layer.addSublayer(words)

        let coverPath = CGMutablePath()
        coverPath.move(to: CGPoint(x: 8.5, y: 3))
        coverPath.addLines(between: [CGPoint(x: 26, y: 3), CGPoint(x: 26, y: 22), CGPoint(x: 8.5, y: 22)])
        coverPath.addQuadCurve(to: CGPoint(x: 5, y: 25.5), control: CGPoint(x: 5, y: 22))
        coverPath.addLine(to: CGPoint(x: 5, y: 6.5))
        coverPath.addQuadCurve(to: CGPoint(x: 8.5, y: 3), control: CGPoint(x: 5, y: 3))
        coverPath.closeSubpath()
        let cover = shape(coverPath, fill: paper)
        let spine = CGMutablePath()
        spine.move(to: CGPoint(x: 10, y: 4))
        spine.addLine(to: CGPoint(x: 10, y: 22))
        cover.addSublayer(shape(spine))
        cover.bounds = CGRect(x: 5, y: 3, width: 21, height: 22.5)
        cover.position = CGPoint(x: 5, y: 14.25)
        cover.anchorPoint = CGPoint(x: 0, y: 0.5)
        layer.addSublayer(cover)

        let edge = CGMutablePath()
        edge.move(to: CGPoint(x: 9, y: 25.5))
        edge.addLine(to: CGPoint(x: 25, y: 25.5))
        layer.addSublayer(shape(edge, width: 1.55))

        func hinge(_ scale: CGFloat, _ degrees: CGFloat) -> NSValue {
            NSValue(caTransform3D: CATransform3DMakeAffineTransform(
                CGAffineTransform(a: scale, b: scale * tan(degrees * .pi / 180), c: 0, d: 1, tx: 0, ty: 0)))
        }
        let close = CAKeyframeAnimation(keyPath: "transform")
        close.values = [hinge(-0.42, 23), hinge(0.05, -22), hinge(1, 1.4), hinge(1, 0)]
        close.keyTimes = [0, 0.42, 0.84, 1]
        let ease = CAMediaTimingFunction(controlPoints: 0.34, 0.06, 0.22, 1)
        close.timingFunctions = [ease, ease, ease]
        close.duration = 0.38
        cover.add(close, forKey: "close")
    }
}
