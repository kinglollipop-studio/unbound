#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor struct OCReactionGridTests {
    private func scroller(_ view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scroller).first
    }

    /// The popover gets little height beside a long message, on a Duo or above the keyboard.
    @Test func theGridScrollsWhereItDoesNotFit() throws {
        let host = NSHostingView(rootView: OCReactionGrid(current: nil) { _ in })
        let whole = host.fittingSize
        #expect(whole.height > 150 && whole.width > 200)

        let window = NSWindow(contentRect: CGRect(origin: .zero, size: whole), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let all = try #require(scroller(host))
        #expect((all.documentView?.frame.height ?? 0) <= all.contentSize.height + 0.5, "Nothing scrolls when every emoji is on screen.")

        window.setContentSize(CGSize(width: whole.width, height: 100))
        host.layoutSubtreeIfNeeded()
        let short = try #require(scroller(host))
        #expect(short.contentSize.height <= 100)
        #expect(abs((short.documentView?.frame.height ?? 0) - whole.height) < 1, "The rest can be reached by scrolling.")
    }

    /// A narrow popover takes fewer columns so no emoji is cut off at the sides.
    @Test func theGridUsesFewerColumnsWhenNarrow() throws {
        let host = NSHostingView(rootView: OCReactionGrid(current: nil) { _ in })
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 150, height: 800), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let narrow = try #require(scroller(host))
        #expect(narrow.frame.width <= 150, "The grid fits the narrow width instead of overflowing: \(narrow.frame.width).")
        #expect(narrow.frame.width >= 46, "At least one column remains: \(narrow.frame.width).")
    }
}
#endif
