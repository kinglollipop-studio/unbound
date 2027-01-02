#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor struct OCReactionGridTests {
    @Test func foldingTheBubbleClosesItsPicker() async throws {
        let stage = PickerStage()
        defer { stage.window.close() }
        try await stage.settle()
        // The action and the fold land in the same update. No presented AppKit
        // popover exists to dismiss itself or reset the message's binding.
        stage.showing = true
        stage.bubbleExists = false
        try await stage.settle()
        #expect(!stage.showing)
        #expect(!stage.parts.choosing)
    }

    @Test func hidingTheChatClosesItsPickerWithoutRemovingTheBubble() async throws {
        let stage = PickerStage()
        defer { stage.window.close() }
        try await stage.open()
        stage.hidden = true
        try await stage.settle()
        #expect(stage.bubbleExists)
        #expect(!stage.showing)
        #expect(!stage.parts.choosing)
    }

    @Test func archivingTheChatClosesItsPickerWithoutRemovingTheBubble() async throws {
        let stage = PickerStage()
        defer { stage.window.close() }
        try await stage.open()
        stage.canReact = false
        try await stage.settle()
        #expect(stage.bubbleExists)
        #expect(!stage.showing)
        #expect(!stage.parts.choosing)
    }

    @Test func aRemovedPickerCannotReleaseAnotherPickersHold() {
        let parts = OCOpenedParts()
        let old = UUID(), current = UUID()
        parts.setReactionPicker(old, open: true)
        parts.setReactionPicker(current, open: true)
        parts.setReactionPicker(old, open: false)
        #expect(parts.choosing)
        parts.setReactionPicker(current, open: false)
        #expect(!parts.choosing)
    }

    @Observable @MainActor
    fileprivate final class PickerStage {
        let window: NSWindow
        let press = OCPress()
        let parts = OCOpenedParts()
        var showing = false
        var bubbleExists = true
        var hidden = false
        var canReact = true

        init() {
            _ = NSApplication.shared
            window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 440, height: 440),
                              styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: Fixture(stage: self))
            window.orderFrontRegardless()
        }

        func open() async throws {
            try await settle()
            showing = true
            try await settle()
            try #require(showing)
            try #require(parts.choosing)
        }

        func settle() async throws {
            for _ in 0..<12 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    private struct Fixture: View {
        @Bindable var stage: PickerStage

        var body: some View {
            ScrollView {
                if stage.bubbleExists {
                    Text("Fixture message")
                        .ocReactionPopover(isPresented: $stage.showing, current: nil, press: stage.press, key: "reply", canReact: stage.canReact) { _ in }
                }
            }
            .environment(\.ocOpenedParts, stage.parts)
            .environment(\.ocOutOfSight, stage.hidden)
            .frame(width: 440, height: 440)
        }
    }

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
