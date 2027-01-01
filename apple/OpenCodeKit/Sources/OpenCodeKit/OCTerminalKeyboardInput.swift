#if os(iOS)
import UIKit

/// A first responder for the terminal's explicit keyboard action. The browser
/// remains the responder when the user focuses the terminal surface directly.
final class OCTerminalKeyboardInput: UITextField, UITextFieldDelegate {
    var onFocus: ((Bool) -> Void)?
    var onInput: ((String) -> Void)?
    var onKey: ((OCTerminalHardwareKey) -> Void)?
    var onPaste: ((String) -> Void)?
    var onCopy: (() -> Void)?
    var onSelectAll: (() -> Void)?

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        delegate = self
        textColor = .clear
        tintColor = .clear
        accessibilityElementsHidden = true
        autocapitalizationType = .none
        autocorrectionType = .no
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        writingToolsBehavior = .none
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        addTarget(self, action: #selector(sendCommittedText), for: .editingChanged)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }

    func textFieldDidBeginEditing(_ textField: UITextField) { onFocus?(true) }

    func textFieldDidEndEditing(_ textField: UITextField) {
        text = nil
        onFocus?(false)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        onInput?("\r")
        return false
    }

    @objc private func sendCommittedText() {
        guard markedTextRange == nil, let text, !text.isEmpty else { return }
        self.text = nil
        onInput?(text)
    }

    override func unmarkText() {
        super.unmarkText()
        sendCommittedText()
    }

    override func deleteBackward() {
        if markedTextRange != nil || !(text ?? "").isEmpty {
            super.deleteBackward()
        } else {
            onInput?("\u{7f}")
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = presses.filter { press in
            guard markedTextRange == nil, let key = press.key else { return true }
            if key.modifierFlags.contains(.command) {
                switch key.charactersIgnoringModifiers.lowercased() {
                case "c": copy(self); return false
                case "v": paste(self); return false
                case "a":
                    if let onSelectAll {
                        onSelectAll()
                    } else if let terminalKey = OCTerminalHardwareKey(key) {
                        onKey?(terminalKey)
                    }
                    return false
                default: return true
                }
            }
            guard let terminalKey = OCTerminalHardwareKey(key) else { return true }
            onKey?(terminalKey)
            return false
        }
        if !remaining.isEmpty { super.pressesBegan(remaining, with: event) }
    }

    override func paste(_ sender: Any?) {
        if let text = UIPasteboard.general.string { onPaste?(text) }
    }

    override func copy(_ sender: Any?) { onCopy?() }
}

/// Converts UIKit hardware key metadata into the browser event fields xterm
/// uses. xterm still chooses escape sequences, including application cursors.
struct OCTerminalHardwareKey: Equatable {
    let key: String
    let keyCode: Int
    let modifiers: UIKeyModifierFlags

    @MainActor init?(_ key: UIKey) {
        self.init(usage: key.keyCode, characters: key.charactersIgnoringModifiers, modifiers: key.modifierFlags)
    }

    init?(usage: UIKeyboardHIDUsage, characters: String, modifiers: UIKeyModifierFlags) {
        self.modifiers = modifiers
        if let navigation = Self.navigation[usage] {
            (key, keyCode) = navigation
        } else if (UIKeyboardHIDUsage.keyboardF1.rawValue...UIKeyboardHIDUsage.keyboardF12.rawValue).contains(usage.rawValue) {
            let offset = UIKeyboardHIDUsage.keyboardF1.rawValue.distance(to: usage.rawValue)
            key = "F\(offset + 1)"
            keyCode = 112 + offset
        } else {
            guard modifiers.contains(.control) || modifiers.contains(.command),
                  let code = Self.code(for: characters) else { return nil }
            key = characters
            keyCode = code
        }
    }

    init?(character: String, modifiers: UIKeyModifierFlags) {
        if character == "\u{7f}" {
            // xterm handles Backspace on keyCode 8, not ASCII DEL (127).
            key = "Backspace"
            keyCode = 8
        } else {
            guard let code = Self.code(for: character) else { return nil }
            key = character
            keyCode = code
        }
        self.modifiers = modifiers
    }

    private static func code(for character: String) -> Int? {
        character.uppercased().asciiValue.map { punctuation[$0] ?? Int($0) }
    }

    /// Keys that the software keyboard doesn't have.
    enum Named: String {
        case escape = "Escape", tab = "Tab", enter = "Enter"
        case up = "ArrowUp", down = "ArrowDown", left = "ArrowLeft", right = "ArrowRight"
    }

    init(_ named: Named, modifiers: UIKeyModifierFlags = []) {
        key = named.rawValue
        keyCode = switch named {
        case .escape: 27
        case .tab: 9
        case .enter: 13
        case .left: 37
        case .up: 38
        case .right: 39
        case .down: 40
        }
        self.modifiers = modifiers
    }

    var event: [String: Any] {
        ["key": key, "keyCode": keyCode,
         "shiftKey": modifiers.contains(.shift), "ctrlKey": modifiers.contains(.control),
         "altKey": modifiers.contains(.alternate), "metaKey": modifiers.contains(.command)]
    }

    private static let navigation: [UIKeyboardHIDUsage: (String, Int)] = [
        .keyboardDeleteOrBackspace: ("Backspace", 8), .keyboardTab: ("Tab", 9),
        .keyboardReturnOrEnter: ("Enter", 13), .keypadEnter: ("Enter", 13),
        .keyboardEscape: ("Escape", 27), .keyboardPageUp: ("PageUp", 33),
        .keyboardPageDown: ("PageDown", 34), .keyboardEnd: ("End", 35),
        .keyboardHome: ("Home", 36), .keyboardLeftArrow: ("ArrowLeft", 37),
        .keyboardUpArrow: ("ArrowUp", 38), .keyboardRightArrow: ("ArrowRight", 39),
        .keyboardDownArrow: ("ArrowDown", 40), .keyboardInsert: ("Insert", 45),
        .keyboardDeleteForward: ("Delete", 46)
    ]

    private static let punctuation: [UInt8: Int] = [
        91: 219, 92: 220, 93: 221, 96: 192, 59: 186, 39: 222,
        44: 188, 46: 190, 47: 191, 45: 189, 61: 187
    ]
}

private extension String {
    var asciiValue: UInt8? { utf8.count == 1 ? utf8.first : nil }
}
#endif
