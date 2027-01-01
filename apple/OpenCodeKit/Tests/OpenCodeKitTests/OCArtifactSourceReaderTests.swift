import Foundation
import SwiftUI
import Testing
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
@testable import OpenCodeKit

@MainActor
@Suite(.serialized)
struct OCArtifactSourceReaderTests {
    @Test func viewportAndCrossLineSelection() throws {
        let reader = makeReader(try Self.preview(OCArtifactSourceFixture.multiline()))
        layout(reader)
        let view = try textView(reader)
        let manager = try #require(view.textLayoutManager, "Source must not fall back to TextKit 1.")
        let viewport = try #require(manager.textViewportLayoutController.viewportRange)
        let content = try #require(manager.textContentManager as? NSTextContentStorage)
        let start = content.documentRange.location
        #expect(content.offset(from: start, to: viewport.location) == 0)
        let end = content.offset(from: start, to: viewport.endLocation)
        #expect(end > 0)
        #expect(end < 16_384, "A 360-point viewport must not cover the whole 484 KiB file.")

        let selection = NSRange(location: 0, length: OCArtifactSourceFixture.beginning.utf16.count)
        #if os(macOS)
        // Exercise the native responder's copy path, not a detached text view.
        let displays = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
        try #require(!displays.isNull)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: displays.maxX + 1024, y: displays.maxY + 1024),
                                                  size: reader.frame.size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        defer { window.contentView = nil; window.close() }
        window.contentView = reader
        window.orderBack(nil)
        try #require(view.window === window && !window.isKeyWindow && !window.frame.intersects(displays))
        try #require(view.acceptsFirstResponder && window.makeFirstResponder(view))
        try #require(window.firstResponder === view)

        view.setSelectedRange(selection)
        try #require(view.selectedRange() == selection, "AppKit did not select both lines.")
        try #require(view.writablePasteboardTypes.contains(.string), "The native selection did not offer plain text.")
        let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        #expect(view.validateUserInterfaceItem(copyItem))
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        // A failing pasteboard service is distinct from a failing native selection writer.
        _ = clipboard.declareTypes([.string], owner: nil)
        try #require(clipboard.setString("Pasteboard fixture", forType: .string))
        try #require(clipboard.string(forType: .string) == "Pasteboard fixture")
        try #require(view.writeSelection(to: clipboard, types: [.string]), "AppKit did not copy the selected plain text.")
        let copied = try #require(clipboard.string(forType: .string))

        view.setSelectedRange(NSRange(location: 0, length: 0))
        let changeCount = clipboard.changeCount
        #expect(view.writablePasteboardTypes.isEmpty)
        #expect(!view.writeSelection(to: clipboard, types: [.string]))
        #expect(clipboard.changeCount == changeCount)
        #expect(clipboard.string(forType: .string).map { Data($0.utf8) } == Data(copied.utf8))

        let pieces = ["🔍", "café"]
        let ranges = pieces.map { (view.string as NSString).range(of: $0) }
        view.selectedRanges = ranges.map { NSValue(range: $0) }
        try #require(view.selectedRanges.map(\.rangeValue) == ranges)
        try #require(view.writeSelection(to: clipboard, types: [.string]))
        let discontiguous = try #require(clipboard.string(forType: .string))
        #expect(Data(discontiguous.utf8) == Data(pieces.joined(separator: "\n").utf8))
        #else
        view.selectedRange = selection
        try #require(view.selectedRange == selection)
        let range = try #require(view.selectedTextRange)
        let copied = try #require(view.text(in: range))
        #endif
        #expect(Data(copied.utf8) == Data(OCArtifactSourceFixture.beginning.utf8))
        #expect(view.isSelectable && !view.isEditable)
        #expect(view.textLayoutManager != nil, "Selection must not switch to TextKit 1.")
    }

    @Test func restoresOldPixelsAndKeepsRenderedPositionSeparate() throws {
        let text = try Self.preview(OCArtifactSourceFixture.multiline())
        let legacyJSON = Data(#"{"path":"sample.md","source":true,"sourceScroll":740,"nativeScroll":295,"slide":0}"#.utf8)
        let reading = OCArtifactReading(try JSONDecoder().decode(OCArtifactReturn.Reading.self, from: legacyJSON))
        let reader = makeReader(text, place: reading.place)
        layout(reader)
        #expect(abs(offset(reader) - 740) <= 1)

        scroll(reader, to: 1_180)
        #expect(reading.saved.sourceScroll == 1_180)
        #expect(reading.saved.nativeScroll == 295)

        let restored = makeReader(text, place: reading.place)
        layout(restored)
        #expect(abs(offset(restored) - 1_180) <= 1)
        scroll(reader, to: 420) // The outgoing view cannot write into the current reader's position.
        #expect(reading.saved.sourceScroll == 1_180)

        reading.select("another.md")
        let other = makeReader("Another file\r\n", place: reading.place)
        layout(other)
        #expect(offset(other) == 0)
        #expect(reading.saved.nativeScroll == nil)
    }

    @Test func oneMinifiedLineUsesTheSameReaderWithoutChangingBytes() throws {
        let preview = try Self.preview(OCArtifactSourceFixture.minified)
        let start = ContinuousClock.now
        let reader = makeReader(preview)
        layout(reader)
        let elapsed = start.duration(to: .now)
        let view = try textView(reader)

        #expect(elapsed < .milliseconds(500), "Minified single-line source took \(elapsed) to open and lay out.")
        #expect(Data(string(view).utf8) == Data(OCArtifactSourceFixture.minified.utf8))
        #expect(view.textLayoutManager != nil)
        #expect(view.isSelectable && !view.isEditable)
        #if os(macOS)
        let container = try #require(view.textContainer)
        #expect(container.widthTracksTextView)
        let expectedWidth = reader.contentSize.width - 2 * view.textContainerInset.width
        #expect(abs(container.containerSize.width - expectedWidth) <= 1)
        #expect(view.frame.height > reader.contentSize.height + 740)
        #else
        #expect(view.textContainer.widthTracksTextView)
        let expectedWidth = reader.bounds.width - reader.textContainerInset.left - reader.textContainerInset.right
        #expect(abs(view.textContainer.size.width - expectedWidth) <= 1)
        #expect(reader.contentSize.height > reader.bounds.height + 740)
        #endif
        scroll(reader, to: 740)
        #expect(abs(offset(reader) - 740) <= 1)
    }

    @Test func preservesUTF8CRLFAndTrailingNewline() throws {
        let view = try textView(makeReader(try Self.preview(OCArtifactSourceFixture.multiline())))
        #expect(Data(string(view).utf8) == Data(OCArtifactSourceFixture.multiline().utf8))
        #expect(Data(string(view).utf8.suffix(OCArtifactSourceFixture.ending.utf8.count)) == Data(OCArtifactSourceFixture.ending.utf8))
    }

    @Test func truncationNoticeIsNotPartOfTheSelection() throws {
        let limit = 512 * 1_024
        let textBeforeCut = OCArtifactSourceFixture.multiline()
            + String(repeating: "x", count: limit - OCArtifactSourceFixture.length - 1)
        let bytes = Data((textBeforeCut + "🧪\r\n").utf8)
        let preview = try #require(OCUTF8Preview.decode(bytes, limit: limit))
        #expect(preview.truncated)
        let text = try textView(makeReader(preview.text, truncated: true))
        #if os(macOS)
        #expect(text.subviews.contains { ($0 as? NSTextField)?.stringValue == "Showing the first 512 KiB" })
        #else
        #expect(text.subviews.contains { ($0 as? UILabel)?.text == "Showing the first 512 KiB" })
        #endif
        #expect(Data(string(text).utf8) == Data(textBeforeCut.utf8))
    }

    private static func preview(_ payload: String) throws -> String {
        let bytes = Data(payload.utf8)
        #expect(bytes.count == OCArtifactSourceFixture.length)
        let preview = try #require(OCUTF8Preview.decode(bytes, limit: 512 * 1_024))
        #expect(!preview.truncated)
        return preview.text
    }

    #if os(macOS)
    private typealias NativeTextView = NSTextView

    private func layout(_ reader: OCArtifactSourceScrollView) {
        reader.frame = NSRect(x: 0, y: 0, width: 390, height: 360)
        reader.layoutSubtreeIfNeeded()
        reader.documentView?.layoutSubtreeIfNeeded()
        (reader.documentView as? NSTextView)?.textLayoutManager?.textViewportLayoutController.layoutViewport()
        reader.layoutSubtreeIfNeeded()
    }

    private func textView(_ reader: OCArtifactSourceScrollView) throws -> NativeTextView {
        try #require(reader.documentView as? NSTextView)
    }

    private func string(_ view: NativeTextView) -> String { view.string }
    private func offset(_ reader: OCArtifactSourceScrollView) -> CGFloat { reader.documentVisibleRect.minY }

    private func scroll(_ reader: OCArtifactSourceScrollView, to y: CGFloat) {
        reader.contentView.scroll(to: NSPoint(x: 0, y: y))
        reader.reflectScrolledClipView(reader.contentView)
    }
    #else
    private typealias NativeTextView = UITextView

    private func layout(_ reader: OCArtifactSourceScrollView) {
        reader.frame = CGRect(x: 0, y: 0, width: 390, height: 360)
        reader.layoutIfNeeded()
        reader.textLayoutManager?.textViewportLayoutController.layoutViewport()
        reader.layoutIfNeeded()
    }

    private func textView(_ reader: OCArtifactSourceScrollView) throws -> NativeTextView { reader }
    private func string(_ view: NativeTextView) -> String { view.text ?? "" }
    private func offset(_ reader: OCArtifactSourceScrollView) -> CGFloat { reader.contentOffset.y }
    private func scroll(_ reader: OCArtifactSourceScrollView, to y: CGFloat) { reader.setContentOffset(CGPoint(x: 0, y: y), animated: false) }
    #endif

    private func makeReader(_ text: String, place: OCPagePlace? = nil, truncated: Bool = false) -> OCArtifactSourceScrollView {
        OCArtifactSourceReader(text: text, truncated: truncated, place: place ?? OCPagePlace()).makeReader()
    }
}
