#if os(macOS)
import Testing
import WebKit
@testable import OpenCodeKit

/// Text that reaches the terminal without an ordinary key press must be sent once.
@MainActor @Test(.timeLimit(.minutes(1))) func terminalNeverSendsTypedTextAgain() async throws {
    let display = TerminalDisplay()
    var sent = ""
    display.input = { sent += $0 }
    var ready = false
    display.ready = { ready = true }
    let view = display.makeView()
    while !ready { try await Task.sleep(for: .milliseconds(20)) }
    _ = try await view.callAsyncJavaScript("""
        window.shell.enable(true, false)
        const field = document.querySelector('textarea')
        const type = (value, data) => {
          const key = new KeyboardEvent('keydown', { bubbles: true, cancelable: true })
          Object.defineProperty(key, 'keyCode', { value: 229 })
          field.dispatchEvent(key)
          field.value = value
          field.dispatchEvent(new InputEvent('input', { data, inputType: 'insertText', bubbles: true }))
        }
        type('c', 'c')
        type('ca', 'a')
        type('caf', 'f')
        type('cafe', 'e')
        type('café', 'é')
        await new Promise(resolve => setTimeout(resolve, 100))
        """, arguments: [:], in: nil, contentWorld: .page)
    while !sent.hasSuffix("é") { try await Task.sleep(for: .milliseconds(20)) }
    #expect(sent == "cafe\u{7f}é")
}
#endif
