#if os(iOS)
import Testing
import UIKit
@testable import OpenCodeKit

@MainActor
@Test func terminalNativeKeyboardForwardsCommittedTextEraseAndReturn() {
    let field = OCTerminalKeyboardInput()
    var input: [String] = []
    field.onInput = { input.append($0) }

    field.text = "echo café"
    field.sendActions(for: .editingChanged)
    field.deleteBackward()
    #expect(!field.textFieldShouldReturn(field))

    #expect(input == ["echo café", "\u{7f}", "\r"])
    #expect(field.text?.isEmpty != false)
}

@MainActor
@Test func terminalNativeKeyboardPreservesXtermNavigationAndControlKeys() throws {
    let up = try #require(OCTerminalHardwareKey(usage: .keyboardUpArrow, characters: "", modifiers: [.alternate, .shift]))
    #expect(up.key == "ArrowUp")
    #expect(up.keyCode == 38)
    #expect(up.event["altKey"] as? Bool == true)
    #expect(up.event["shiftKey"] as? Bool == true)

    let controlC = try #require(OCTerminalHardwareKey(usage: .keyboardC, characters: "c", modifiers: .control))
    #expect(controlC.keyCode == 67)
    #expect(controlC.event["ctrlKey"] as? Bool == true)

    let function = try #require(OCTerminalHardwareKey(usage: .keyboardF12, characters: "", modifiers: []))
    #expect(function.key == "F12")
    #expect(function.keyCode == 123)
    #expect(OCTerminalHardwareKey(usage: .keyboardC, characters: "c", modifiers: []) == nil)
}

@MainActor
@Test func terminalKeyBarSendsTheSameEventsAsAKeyboard() throws {
    let up = OCTerminalHardwareKey(.up)
    #expect(up.key == "ArrowUp")
    #expect(up.keyCode == 38)
    let controlLeft = OCTerminalHardwareKey(.left, modifiers: .control)
    #expect(controlLeft.event["ctrlKey"] as? Bool == true)
    let controlC = try #require(OCTerminalHardwareKey(character: "c", modifiers: .control))
    #expect(controlC.keyCode == 67)
    let controlBackspace = try #require(OCTerminalHardwareKey(character: "\u{7f}", modifiers: .control))
    #expect(controlBackspace.key == "Backspace")
    #expect(controlBackspace.keyCode == 8)
    #expect(controlBackspace.event["ctrlKey"] as? Bool == true)
    #expect(OCTerminalHardwareKey(character: "é", modifiers: .control) == nil)
}

@MainActor
@Test func terminalKeyboardCanBeHiddenWhileReconnecting() {
    for state in [OCTerminalSession.State.checking, .paused, .attaching] {
        #expect(OCTerminalKeys.canToggleKeyboard(state: state, inputFocused: true))
        #expect(!OCTerminalKeys.canToggleKeyboard(state: state, inputFocused: false))
    }
    #expect(OCTerminalKeys.canToggleKeyboard(state: .live, inputFocused: false))
}

@MainActor
@Test func terminalDisplayTracksWhetherTapCanRaiseKeyboard() {
    let display = TerminalDisplay()
    #expect(!display.inputEnabled)
    display.enable(true)
    #expect(display.inputEnabled)
    display.pause()
    #expect(!display.inputEnabled)
    display.enable(true)
    #expect(display.inputEnabled)
    display.enable(false)
    #expect(!display.inputEnabled)
    display.enable(true)
    #expect(display.inputEnabled)
    display.reset()
    #expect(!display.inputEnabled)
}
#endif
