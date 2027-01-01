#if os(iOS)
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// A pan's actual start and displacement in its window, not UIKit's rebased translation.
/// The first UIKit sample can report zero in the delegate even after a fast stroke.
class OCWindowPan: UIPanGestureRecognizer {
    private weak var finger: UITouch?
    private(set) weak var touchedView: UIView?
    private(set) var origin = CGPoint.zero
    private var position = CGPoint.zero

    var displacement: CGPoint { CGPoint(x: position.x - origin.x, y: position.y - origin.y) }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if finger == nil, let touch = touches.first {
            finger = touch
            touchedView = touch.view
            origin = touch.location(in: touch.window)
            position = origin
        }
        super.touchesBegan(touches, with: event)
    }

    // Sample before UIKit asks the delegate or delivers the final action.
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        note(touches)
        super.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        note(touches)
        super.touchesEnded(touches, with: event)
    }

    override func reset() {
        super.reset()
        finger = nil
        touchedView = nil
    }

    private func note(_ touches: Set<UITouch>) {
        if let finger, touches.contains(finger) {
            position = finger.location(in: finger.window)
        }
    }
}
#endif