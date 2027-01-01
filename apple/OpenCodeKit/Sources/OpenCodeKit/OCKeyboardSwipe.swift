import SwiftUI
#if os(iOS)
import UIKit
#endif

/// A swipe down on the message box closes the keyboard.
enum OCKeyboardSwipe {
    static func closes(_ movement: CGSize) -> Bool {
        movement.height > 40 && movement.height > abs(movement.width)
    }

    #if os(iOS)
    /// A message longer than its box scrolls there, so the swipe belongs to the text.
    @MainActor static var textScrolls: Bool {
        guard let field = OCEscapeResponder.current as? UITextView else { return false }
        return field.contentSize.height > field.bounds.height + 1
    }
    #endif
}
