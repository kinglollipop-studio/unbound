import QuartzCore
import SwiftUI

struct OCScheduleResumeMark {
    let schedule: String
    let mark: OCQuietMark

    static func matches(previous: String, returned: String, rendered: String) -> Bool {
        previous == "paused" && returned == "active" && rendered == "active"
    }

    static func draw(in layer: CALayer, tint: CGColor) {
        let center = CGPoint(x: 16, y: 16)
        let rim = CAShapeLayer()
        let ring = CGMutablePath()
        ring.addArc(center: center, radius: 13.5, startAngle: -.pi / 2, endAngle: 3 * .pi / 2, clockwise: false)
        rim.path = ring
        style(rim, tint: tint)
        layer.addSublayer(rim)
        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0
        draw.toValue = 1
        draw.fillMode = .backwards
        draw.beginTime = rim.convertTime(CACurrentMediaTime(), from: nil) + 0.065
        draw.duration = 0.295
        rim.add(draw, forKey: "rim")
        let reveal = CAKeyframeAnimation(keyPath: "opacity")
        reveal.values = [0, 1, 1]
        reveal.keyTimes = [0, 0.04, 1]
        reveal.beginTime = draw.beginTime
        reveal.fillMode = .backwards
        reveal.duration = draw.duration
        rim.add(reveal, forKey: "reveal")

        func segment(_ x: CGFloat, _ y: CGFloat, _ end: CGPoint) -> CGPath {
            let path = CGMutablePath()
            path.move(to: CGPoint(x: x, y: y))
            path.addLine(to: end)
            return path
        }

        func hand(_ frames: [CGPath], halfway: NSNumber) {
            let line = CAShapeLayer()
            line.path = frames.last
            style(line, tint: tint)
            layer.addSublayer(line)
            let move = CAKeyframeAnimation(keyPath: "path")
            move.values = frames
            move.keyTimes = [0, halfway, 1]
            let ease = CAMediaTimingFunction(controlPoints: 0.3, 0.02, 0.28, 1)
            move.timingFunctions = [ease, ease]
            move.duration = 0.36
            line.add(move, forKey: "hands")
        }

        hand([segment(12, 9.76, CGPoint(x: 12, y: 22)), segment(17.87, 7.2, center), segment(16, 7, center)], halfway: 0.48)
        hand([segment(20, 9.75, CGPoint(x: 20, y: 22)), segment(12.5, 9.94, center), segment(9.94, 19.5, center)], halfway: 0.45)
    }

    private static func style(_ line: CAShapeLayer, tint: CGColor) {
        line.fillColor = nil
        line.strokeColor = tint
        line.lineCap = .round
        line.lineWidth = 2.4
    }
}
