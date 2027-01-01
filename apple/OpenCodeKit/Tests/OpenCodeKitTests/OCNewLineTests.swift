#if os(macOS)
import AppKit
import Testing
@testable import OpenCodeKit

@MainActor @Suite("New line")
struct OCNewLineTests {
    /// The kind of text view a Mac text field edits in, where Return finishes.
    private func field(_ text: String, selecting: NSRange) -> NSTextView {
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        view.isFieldEditor = true
        view.string = text
        view.setSelectedRange(selecting)
        return view
    }

    @Test func startsWhereTheCursorIs() {
        let view = field("OneTwo", selecting: NSRange(location: 3, length: 0))
        #expect(OCNewLine.insert(in: view))
        #expect(view.string == "One\nTwo")
        #expect(view.selectedRange() == NSRange(location: 4, length: 0))
    }

    @Test func replacesTheSelection() {
        let view = field("One and two", selecting: NSRange(location: 3, length: 5))
        #expect(OCNewLine.insert(in: view))
        #expect(view.string == "One\ntwo")
    }

    @Test func leavesTheKeyToAnInputMethod() {
        let view = field("", selecting: NSRange(location: 0, length: 0))
        view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!OCNewLine.insert(in: view))
        #expect(view.string == "か")
    }
}
#endif
