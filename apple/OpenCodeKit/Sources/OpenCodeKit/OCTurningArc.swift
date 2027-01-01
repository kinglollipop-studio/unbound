import QuartzCore
import SwiftUI

/// The open part of a ring, turning for as long as it is on screen.
/// Core Animation turns it, so a window full of running tasks doesn't lay itself out on every frame.
struct OCTurningArc: OCArtifactRepresentable {
    let fraction: Double
    let tint: Color
    let lineWidth: CGFloat
    var period: Double = 1.6

    #if os(macOS)
    func makeNSView(context: Context) -> OCTurningArcView { OCTurningArcView(period: period) }
    func updateNSView(_ view: OCTurningArcView, context: Context) { update(view, context) }
    #else
    func makeUIView(context: Context) -> OCTurningArcView {
        let view = OCTurningArcView(period: period)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }
    func updateUIView(_ view: OCTurningArcView, context: Context) { update(view, context) }
    #endif

    private func update(_ view: OCTurningArcView, _ context: Context) {
        view.show(fraction: fraction, color: tint.resolve(in: context.environment).cgColor, lineWidth: lineWidth)
    }
}

#if os(macOS)
typealias OCArcBase = NSView
#else
typealias OCArcBase = UIView
#endif

final class OCTurningArcView: OCArcBase {
    private let arc = CAShapeLayer()

    init(period: Double) {
        super.init(frame: .zero)
        #if os(macOS)
        wantsLayer = true
        layer?.addSublayer(arc)
        #else
        layer.addSublayer(arc)
        #endif
        arc.fillColor = nil
        arc.lineCap = .round
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = Double.pi * 2
        turn.duration = period
        turn.repeatCount = .infinity
        // The system drops an animation when the app leaves the screen, unless it is told to keep it.
        turn.isRemovedOnCompletion = false
        turn.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        arc.add(turn, forKey: "turn")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(fraction: Double, color: CGColor, lineWidth: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arc.strokeColor = color
        arc.strokeEnd = fraction
        arc.lineWidth = lineWidth
        CATransaction.commit()
    }

    private func place() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arc.bounds = CGRect(origin: .zero, size: bounds.size)
        arc.position = CGPoint(x: bounds.midX, y: bounds.midY)
        arc.path = CGPath(ellipseIn: arc.bounds, transform: nil)
        CATransaction.commit()
    }

    #if os(macOS)
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() { super.layout(); place() }
    #else
    override func layoutSubviews() { super.layoutSubviews(); place() }
    #endif
}
