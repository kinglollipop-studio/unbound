#if os(iOS)
import UIKit
#endif

/// The one light tap an iPhone gives when something the owner did went through.
/// Views that go away at that moment can't carry a `sensoryFeedback` of their own.
@MainActor enum OCTap {
    static func light() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }
}
