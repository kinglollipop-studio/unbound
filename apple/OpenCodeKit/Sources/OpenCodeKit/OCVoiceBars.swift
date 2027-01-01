import QuartzCore
import SwiftUI

/// The voice mark. Its bars move while the conversation is live and lie flat while it is muted.
/// Core Animation moves them, so a live call doesn't lay the window out on every frame.
struct OCVoiceBars: OCArtifactRepresentable {
    enum Motion { case still, live, muted }

    let motion: Motion
    let tint: Color

    #if os(macOS)
    func makeNSView(context: Context) -> OCVoiceBarsView { OCVoiceBarsView() }
    func updateNSView(_ view: OCVoiceBarsView, context: Context) { update(view, context) }
    #else
    func makeUIView(context: Context) -> OCVoiceBarsView {
        let view = OCVoiceBarsView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }
    func updateUIView(_ view: OCVoiceBarsView, context: Context) { update(view, context) }
    #endif

    private func update(_ view: OCVoiceBarsView, _ context: Context) {
        view.show(motion, color: tint.resolve(in: context.environment).cgColor,
                  still: context.environment.accessibilityReduceMotion)
    }
}

final class OCVoiceBarsView: OCArcBase {
    private static let heights: [CGFloat] = [0.35, 0.7, 1, 0.6, 0.35]
    /// Uneven lengths keep the bars from moving in step.
    private static let periods: [Double] = [0.52, 0.41, 0.6, 0.46, 0.55]
    private let bars = OCVoiceBarsView.heights.map { _ in CALayer() }
    private(set) var moving = false

    init() {
        super.init(frame: .zero)
        #if os(macOS)
        wantsLayer = true
        for bar in bars { layer?.addSublayer(bar) }
        #else
        for bar in bars { layer.addSublayer(bar) }
        #endif
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(_ motion: OCVoiceBars.Motion, color: CGColor, still: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for bar in bars {
            bar.backgroundColor = color
            bar.transform = CATransform3DMakeScale(1, motion == .muted ? 0.2 : 1, 1)
        }
        CATransaction.commit()
        let moves = motion == .live && !still
        guard moves != moving else { return }
        moving = moves
        for (bar, period) in zip(bars, Self.periods) {
            guard moves else {
                bar.removeAnimation(forKey: "speak")
                continue
            }
            let speak = CABasicAnimation(keyPath: "transform.scale.y")
            speak.fromValue = 0.35
            speak.toValue = 1.15
            speak.duration = period
            speak.autoreverses = true
            speak.repeatCount = .infinity
            speak.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            // The system drops an animation when the app leaves the screen, unless it is told to keep it.
            speak.isRemovedOnCompletion = false
            speak.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
            bar.add(speak, forKey: "speak")
        }
    }

    private func place() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let step = bounds.width / CGFloat(bars.count)
        for (index, bar) in bars.enumerated() {
            bar.bounds = CGRect(x: 0, y: 0, width: step * 0.55, height: bounds.height * Self.heights[index])
            bar.position = CGPoint(x: step * (CGFloat(index) + 0.5), y: bounds.midY)
            bar.cornerRadius = step * 0.275
        }
        CATransaction.commit()
    }

    #if os(macOS)
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() { super.layout(); place() }
    #else
    override func layoutSubviews() { super.layoutSubviews(); place() }
    #endif
}
