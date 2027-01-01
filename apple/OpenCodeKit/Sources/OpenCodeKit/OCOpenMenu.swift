#if os(iOS)
import UIKit

/// SwiftUI refreshes an open menu whenever anything near it is drawn again, which a busy conversation does many times a
/// second. The system then puts a new menu over the open one, even an identical one: its items move, and taps are lost.
/// So a press-and-hold menu keeps what it opened with, and a button's menu changes only when it would look different.
@MainActor enum OCOpenMenu {
    static let staysStill: Void = {
        guard let system = class_getInstanceMethod(UIContextMenuInteraction.self, #selector(UIContextMenuInteraction.updateVisibleMenu(_:))),
              let ours = class_getInstanceMethod(UIContextMenuInteraction.self, #selector(UIContextMenuInteraction.ocUpdateVisibleMenu(_:)))
        else { return }
        method_exchangeImplementations(system, ours)
    }()

    static func looksSame(_ one: UIMenuElement, _ other: UIMenuElement) -> Bool {
        guard one.title == other.title, one.subtitle == other.subtitle, one.image == other.image else { return false }
        if let one = one as? UIAction, let other = other as? UIAction {
            return one.state == other.state && one.attributes == other.attributes
        }
        if let one = one as? UIMenu, let other = other as? UIMenu {
            return one.options == other.options && one.children.count == other.children.count
                && zip(one.children, other.children).allSatisfy { looksSame($0, $1) }
        }
        return one === other
    }
}

private extension UIContextMenuInteraction {
    @objc func ocUpdateVisibleMenu(_ change: (UIMenu) -> UIMenu) {
        let ofButton = view is UIControl
        // The two methods have changed places, so this is the system's.
        ocUpdateVisibleMenu { open in
            guard ofButton else { return open }
            let next = change(open)
            return OCOpenMenu.looksSame(open, next) ? open : next
        }
    }
}
#endif
