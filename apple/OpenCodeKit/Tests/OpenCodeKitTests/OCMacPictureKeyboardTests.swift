#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor private final class OCMacPictureTestWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["OC_TEST_MAC_PICTURE_KEYS"] == "1"))
func galleryAnswersMacArrowAndEscapeKeys() async throws {
    // The fixture gets a key window inside the test process without activating it on the desktop.
    let app = NSApplication.shared
    try #require(!app.isActive && app.setActivationPolicy(.accessory))
    app.finishLaunching()
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    _ = app.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
    defer { _ = app.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
    let bounds = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
    try #require(!bounds.isNull)
    let window = OCMacPictureTestWindow(contentRect: .init(x: bounds.maxX + 4096, y: bounds.maxY + 4096, width: 720, height: 520),
                                       styleMask: .borderless, backing: .buffered, defer: false)
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.isReleasedWhenClosed = false
    defer { window.close() }

    let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture")
    defer { api.transport.retire() }
    let image = NSImage(size: .init(width: 200, height: 150), flipped: false) { NSColor.blue.setFill(); $0.fill(); return true }
    let bits = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
    let file = try OCMediaFile(filename: "fixture.png", bytes: bits.representation(using: .png, properties: [:]))
    let items = (1...3).map {
        OCMediaItem.project(.init(id: "\($0)", name: "Fixture picture \($0)", path: "fixture-\($0).png",
                                  directory: "/fixture", original: file))
    }
    var closed = false
    var expanded = true
    let host = NSHostingView(rootView: NavigationStack {
        OCOpenedPictures(api: api, items: items, start: 1,
                         pane: .init(expanded: Binding { expanded } set: { expanded = $0 }) { closed = true })
    })
    window.contentView = host
    window.orderBack(nil)
    window.makeKey()
    try #require(NSWorkspace.shared.frontmostApplication?.processIdentifier == front)
    func contains(_ value: Any, _ title: String, depth: Int = 0) -> Bool {
        guard depth < 30 else { return false }
        let item = value as AnyObject
        let valueSelector = NSSelectorFromString("accessibilityValue")
        let text = item.responds(to: valueSelector) ? item.perform(valueSelector)?.takeUnretainedValue() as? String : nil
        if item.accessibilityLabel?() == title || item.accessibilityTitle?() == title || text == title { return true }
        return ((item.accessibilityChildren?() ?? nil) ?? []).contains { contains($0, title, depth: depth + 1) }
    }
    func expectTitle(_ title: String) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            if contains(window, title) { return }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        Issue.record("Off-display viewer did not expose \(title).")
    }
    func send(_ code: UInt16, _ chars: String) throws {
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                               isARepeat: false, keyCode: code))
        app.sendEvent(key)
    }
    try await expectTitle("Fixture picture 2")
    try send(124, "\u{F703}")
    try await expectTitle("Fixture picture 3")
    try send(123, "\u{F702}")
    try await expectTitle("Fixture picture 2")
    try send(53, "\u{1B}")
    #expect(!expanded && !closed, "One Escape should narrow the expanded gallery without closing it.")
    try await expectTitle("Fixture picture 2")
    try send(53, "\u{1B}")
    #expect(closed, "A second Escape should close the side gallery.")

    closed = false
    window.contentView = NSHostingView(rootView: NavigationStack {
        OCOpenedPictures(api: api, items: items, start: 1, pane: .init { closed = true })
    })
    try await expectTitle("Fixture picture 2")
    try send(53, "\u{1B}")
    #expect(closed, "A gallery without room beside chat should close on the first Escape.")
    #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier == front)
}
#endif
