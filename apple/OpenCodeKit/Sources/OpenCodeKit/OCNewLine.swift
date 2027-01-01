import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

extension View {
    /// Shift and Return start a new line in a field where Return alone sends or finishes.
    /// The keyboard on the screen starts one with Return already, so this is for keys.
    func ocShiftReturn(_ enabled: Bool = true) -> some View { modifier(OCShiftReturn(enabled: enabled)) }
}

private struct OCShiftReturn: ViewModifier {
    let enabled: Bool
    @FocusState private var focused: Bool
    /// The number pad's Enter.
    private static let enter = KeyEquivalent("\u{3}")

    func body(content: Content) -> some View {
        content
            .focused($focused)
            .onKeyPress(keys: [.return, Self.enter], phases: [.down, .repeat]) { press in
                guard enabled, press.modifiers.intersection([.shift, .command, .option, .control]) == .shift,
                      OCNewLine.insert() else { return .ignored }
                #if os(iOS)
                // iPadOS can end editing on Return even when the key was taken.
                Task { if !focused { focused = true } }
                #endif
                return .handled
            }
    }
}

/// Goes in at the cursor and replaces a selection, as typing does, so Undo takes it back.
@MainActor
enum OCNewLine {
    static func insert() -> Bool {
        #if os(iOS)
        guard let field = OCEscapeResponder.current as? UITextView else { return false }
        return insert(in: field)
        #else
        guard let field = NSApp.keyWindow?.firstResponder as? NSTextView else { return false }
        return insert(in: field)
        #endif
    }

    #if os(iOS)
    static func insert(in field: UITextView) -> Bool {
        // While an input method is composing, the key belongs to it.
        guard field.isEditable, field.markedTextRange == nil, let selection = field.selectedTextRange else { return false }
        field.replace(selection, withText: "\n")
        return true
    }
    #else
    static func insert(in field: NSTextView) -> Bool {
        guard field.isEditable, !field.hasMarkedText() else { return false }
        field.insertNewlineIgnoringFieldEditor(nil)
        return true
    }
    #endif
}
