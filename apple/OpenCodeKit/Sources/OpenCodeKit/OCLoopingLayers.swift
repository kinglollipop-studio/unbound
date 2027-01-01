import QuartzCore
import SwiftUI

/// A drawing that repeats for as long as it is on screen. Core Animation plays
/// frames that are worked out once, so the app does nothing while it moves.
@MainActor class OCLoopingLayersView: OCArcBase {
    static let rate = 30.0

    /// Holds the drawing, with its origin at the top left on both systems.
    let canvas = CALayer()

    init() {
        super.init(frame: .zero)
        #if os(macOS)
        wantsLayer = true
        layer?.addSublayer(canvas)
        #else
        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.addSublayer(canvas)
        #endif
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func shape() -> CAShapeLayer {
        let shape = CAShapeLayer()
        shape.fillColor = nil
        shape.lineCap = .round
        shape.lineJoin = .round
        canvas.addSublayer(shape)
        return shape
    }

    /// Evenly spaced moments of one period, at the rate the drawing plays.
    static func times(period: Double) -> [Double] {
        let count = Int((period * rate).rounded())
        return (0..<count).map { period * Double($0) / Double(count) }
    }

    static func still(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    private func place(flipped: Bool, scale: CGFloat) {
        Self.still {
            canvas.bounds = CGRect(origin: .zero, size: bounds.size)
            canvas.position = CGPoint(x: bounds.midX, y: bounds.midY)
            canvas.setAffineTransform(flipped ? CGAffineTransform(scaleX: 1, y: -1) : .identity)
            canvas.sublayers?.forEach { $0.contentsScale = scale }
        }
    }

    #if os(macOS)
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() {
        super.layout()
        // Ask where the top of the view is in its layer instead of assuming it.
        place(flipped: convertToLayer(.zero).y > bounds.midY, scale: window?.backingScaleFactor ?? 2)
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }
    #else
    override func layoutSubviews() {
        super.layoutSubviews()
        place(flipped: false, scale: max(1, traitCollection.displayScale))
    }
    #endif
}

extension CALayer {
    /// Plays `intro` once, if there is one, and then `frames` without end.
    func play(_ key: String, _ frames: [Any], intro: [Any]? = nil, period: Double, from start: CFTimeInterval) {
        func keyframes(_ values: [Any]) -> CAKeyframeAnimation {
            let animation = CAKeyframeAnimation(keyPath: key)
            animation.values = values
            // Each frame holds until the next. That takes one more time than there are frames.
            animation.calculationMode = .discrete
            animation.keyTimes = (0...values.count).map { NSNumber(value: Double($0) / Double(values.count)) }
            animation.duration = period
            // The system drops an animation when the app leaves the screen, unless it is told to keep it.
            animation.isRemovedOnCompletion = false
            animation.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
            return animation
        }
        let round = keyframes(frames)
        round.beginTime = start
        round.repeatCount = .infinity
        if let intro {
            let first = keyframes(intro)
            first.beginTime = start
            first.fillMode = .forwards
            add(first, forKey: key + ".intro")
            round.beginTime = start + period
        } else {
            removeAnimation(forKey: key + ".intro")
        }
        add(round, forKey: key)
    }

    /// A number that never changes needs no animation.
    func play(numbers key: String, _ frames: [Double], intro: [Double]? = nil, period: Double, from start: CFTimeInterval) {
        if let first = frames.first, (frames + (intro ?? [])).allSatisfy({ $0 == first }) {
            removeAnimation(forKey: key + ".intro")
            removeAnimation(forKey: key)
            setValue(first, forKeyPath: key)
        } else {
            play(key, frames, intro: intro, period: period, from: start)
        }
    }
}
