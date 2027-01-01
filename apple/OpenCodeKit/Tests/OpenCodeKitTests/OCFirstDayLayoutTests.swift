#if os(macOS)
import AppKit
import Observation
import SwiftUI
import Testing
@testable import OpenCodeKit

enum SidewaysPhone: String, CaseIterable, Sendable {
    case se = "se-667x375"
    case mini = "mini-812x375"

    var size: CGSize {
        switch self {
        case .se: CGSize(width: 667, height: 375)
        case .mini: CGSize(width: 812, height: 375)
        }
    }

    var keyboardHeight: CGFloat {
        switch self {
        case .se: 202
        case .mini: 171
        }
    }
}

enum KeyboardState: String, CaseIterable, Sendable {
    case closed, open
}

enum TextSize: String, CaseIterable, Sendable {
    case standard, largest
}

struct FirstDayConfiguration: Sendable, CustomTestStringConvertible {
    let phone: SidewaysPhone
    let keyboard: KeyboardState
    let text: TextSize

    var testDescription: String { "\(phone.rawValue)-\(keyboard.rawValue)-\(text.rawValue)" }

    static let all: [FirstDayConfiguration] = SidewaysPhone.allCases.flatMap { phone in
        KeyboardState.allCases.flatMap { keyboard in
            TextSize.allCases.map { text in FirstDayConfiguration(phone: phone, keyboard: keyboard, text: text) }
        }
    }
}

@MainActor @Observable
private final class EntryViewport {
    let phone: SidewaysPhone
    let largeText: Bool
    var keyboardHeight: CGFloat = 0

    init(phone: SidewaysPhone, largeText: Bool) {
        self.phone = phone
        self.largeText = largeText
    }
}

@MainActor
private struct HostedEntryForm: View {
    let viewport: EntryViewport

    var body: some View {
        EntryForm(largeText: viewport.largeText)
            .dynamicTypeSize(viewport.largeText ? .accessibility5 : .large)
            .environment(\.accessibilityEnabled, true)
            .padding(.top, 42)
            .padding(.bottom, viewport.keyboardHeight)
            .frame(width: viewport.phone.size.width, height: viewport.phone.size.height)
            .background(Color.white)
    }
}

/// A small form exercising OCEntryScroll without the shipped screen's Mac-only choices.
private struct EntryForm: View {
    let largeText: Bool
    @State private var link = ""
    @FocusState private var editingLink: Bool

    var body: some View {
        OCEntryScroll(focusedControl: editingLink ? "test.link" : nil) { compact in
            let layout = compact ? AnyLayout(HStackLayout(alignment: .top, spacing: 24))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 24))
            layout {
                Text("Unbound")
                    .font(.system(size: largeText ? 68 : 34, weight: .semibold))
                    .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: largeText ? 28 : 14) {
                    Text("Pair with a server")
                        .font(.system(size: largeText ? 34 : 17, weight: .semibold))
                    Button("Scan pairing code") {}
                        .buttonStyle(.borderedProminent).controlSize(.large)
                    Text("You can also paste a pairing link. A connected device makes one under Pair another device.")
                        .font(.system(size: largeText ? 30 : 15))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    SecureField("Pairing link", text: $link)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: largeText ? 30 : 17))
                        .focused($editingLink)
                        .accessibilityIdentifier("test.link")
                        .id("test.link")
                    Button("Continue") {}
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .accessibilityIdentifier("test.confirm")
                }
                .padding(largeText ? 30 : 20)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 20))
            }
            // Extra room below keeps the document scrollable while the viewport grows back after the keyboard leaves.
            .padding(.horizontal, 22).padding(.bottom, 320)
            .frame(maxWidth: compact ? 850 : 520).frame(maxWidth: .infinity)
        }
    }
}

@Suite(.serialized) @MainActor
struct OCFirstDayLayoutTests {
    @Test func smallSidewaysPhoneKeepsThePairingFieldInItsScrollViewport() async throws {
        _ = NSApplication.shared
        let size = CGSize(width: 844, height: 390)
        let selection = OCServerSelection(loadToken: { _ in nil }, defaults: nil)
        // Reserve the compact phone's navigation and on-screen keyboard space. AppKit
        // hosts the real form and scroll view but does not present an iOS keyboard.
        let host = NSHostingView(rootView: OCServerView(selection: selection, isPage: true)
            .padding(.top, 42).padding(.bottom, 136)
            .frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -6_000, y: 0), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }

        func secureFields(_ view: NSView) -> [NSSecureTextField] {
            guard !view.isHidden else { return [] }
            if let field = view as? NSSecureTextField, field.isEditable { return [field] }
            return view.subviews.flatMap(secureFields)
        }

        func settle() async throws {
            for _ in 0..<6 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        try await settle()
        let fields = secureFields(host)
        let field = try #require(fields.count == 1 ? fields.first : nil, "Expected one editable secure field.")
        let clip = try #require(field.enclosingScrollView?.contentView, "The secure field must be in the entry scroll view.")
        // AppKit's editable field is shorter than its padded SwiftUI row. Check
        // the entire native field, not a point threshold on an offscreen AX frame.
        let frame = field.convert(field.bounds, to: host)
        let viewport = clip.convert(clip.bounds, to: host)
        try #require(!frame.isEmpty && !viewport.isEmpty)
        #expect(viewport.contains(frame),
                "The secure input must be in reach without scrolling; field \(frame), viewport \(viewport).")
    }

    @Test(arguments: FirstDayConfiguration.all)
    func sidewaysPhoneEntryKeepsFocusAndButtonReachable(_ config: FirstDayConfiguration) async throws {
        _ = NSApplication.shared
        setAccessibilityForHostedControls(true)
        defer { setAccessibilityForHostedControls(false) }
        let viewport = EntryViewport(phone: config.phone, largeText: config.text == .largest)
        let host = NSHostingView(rootView: HostedEntryForm(viewport: viewport))
        let window = try makeWindow(size: config.phone.size, host: host)
        defer { window.contentView = nil; window.close() }

        try await settle(host, window)
        let scroll = try #require(scrollView(in: host), "The form must live in a scroll view.")
        let field = try #require(editableSecureFields(in: host).first, "Expected one editable pairing field.")
        let fieldFrame: () -> CGRect? = { field.convert(field.bounds, to: host) }
        if config.text == .largest {
            #expect((fieldFrame()?.height ?? 0) > 30, "The largest-text fixture must grow the pairing field.")
        }
        if config.text == .standard && config.keyboard == .closed {
            #expect(fullyVisible(fieldFrame, in: scroll, host: host),
                    "The empty form must show the whole pairing field before scrolling.")
        }
        if !fullyVisible(fieldFrame, in: scroll, host: host) {
            let documentHeight = try #require(scroll.documentView).frame.height
            #expect(documentHeight > scroll.contentView.bounds.height,
                    "Content taller than the viewport must live in a scrollable document.")
            try await reveal(fieldFrame, in: scroll, host: host, window: window)
            #expect(fullyVisible(fieldFrame, in: scroll, host: host),
                    "Scrolling must bring the pairing field into view.")
        }

        try #require(window.makeFirstResponder(field), "The pairing field must accept focus.")
        try await settle(host, window)
        if config.keyboard == .open {
            viewport.keyboardHeight = config.phone.keyboardHeight
            let settled = try await wait(host, window) {
                self.fullyVisible(fieldFrame, in: scroll, host: host)
            }
            #expect(settled, "The focused field must come into view when the keyboard height is applied.")
        } else {
            #expect(fullyVisible(fieldFrame, in: scroll, host: host),
                    "Focus must keep the pairing field in view.")
        }

        guard let confirm = control(id: "test.confirm", title: "Continue", in: host, window: window) else {
            Issue.record("The form must show its continue button.")
            return
        }
        if !fullyVisible(confirm, in: scroll, host: host) {
            try await reveal(confirm, in: scroll, host: host, window: window)
        }
        #expect(fullyVisible(confirm, in: scroll, host: host),
                "The continue button must be reachable inside the scroll view with the keyboard open.")
    }

    @Test(arguments: SidewaysPhone.allCases)
    func growingViewportDoesNotJumpTheFocusedControlBack(_ phone: SidewaysPhone) async throws {
        _ = NSApplication.shared
        let viewport = EntryViewport(phone: phone, largeText: true)
        let host = NSHostingView(rootView: HostedEntryForm(viewport: viewport))
        let window = try makeWindow(size: phone.size, host: host)
        defer { window.contentView = nil; window.close() }

        try await settle(host, window)
        let scroll = try #require(scrollView(in: host))
        let field = try #require(editableSecureFields(in: host).first)
        let fieldFrame: () -> CGRect? = { field.convert(field.bounds, to: host) }
        if !fullyVisible(fieldFrame, in: scroll, host: host) {
            try await reveal(fieldFrame, in: scroll, host: host, window: window)
        }
        try #require(window.makeFirstResponder(field))
        viewport.keyboardHeight = phone.keyboardHeight
        let appeared = try await wait(host, window) {
            self.fullyVisible(fieldFrame, in: scroll, host: host)
        }
        try #require(appeared, "The focused field must be visible above the keyboard.")
        let clip = scroll.contentView
        let afterShrink = clip.bounds.origin.y
        viewport.keyboardHeight = 0
        try await settle(host, window)
        #expect(abs(clip.bounds.origin.y - afterShrink) < 0.5,
                "Growing the viewport while the keyboard leaves must not jump the form back.")
    }

    @Test(arguments: SidewaysPhone.allCases, TextSize.allCases)
    func accessibilityTextStacksTheEntryForm(_ phone: SidewaysPhone, _ text: TextSize) async throws {
        _ = NSApplication.shared
        setAccessibilityForHostedControls(true)
        defer { setAccessibilityForHostedControls(false) }
        let viewport = EntryViewport(phone: phone, largeText: text == .largest)
        let host = NSHostingView(rootView: HostedEntryForm(viewport: viewport))
        let window = try makeWindow(size: phone.size, host: host)
        defer { window.contentView = nil; window.close() }

        try await settle(host, window)
        let heading = try #require(accessibilityNode(label: "Unbound", in: window))
        let title = try #require(accessibilityNode(label: "Pair with a server", in: window))
        let headingFrame = try #require(windowFrame(of: heading, in: host))
        let titleFrame = try #require(windowFrame(of: title, in: host))
        if text == .largest {
            #expect(titleFrame.minY >= headingFrame.maxY,
                    "Accessibility text must stack the form below the heading; title \(titleFrame), heading \(headingFrame).")
        } else {
            #expect(titleFrame.minY < headingFrame.maxY,
                    "Standard sideways text keeps the header and form side by side; title \(titleFrame), heading \(headingFrame).")
        }
    }

    private func makeWindow(size: CGSize, host: NSHostingView<some View>) throws -> NSWindow {
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -6_000, y: 0), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        return window
    }

    private func setAccessibilityForHostedControls(_ enabled: Bool) {
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApplication.shared.perform(assistive, with: enabled as NSNumber, with: "AXEnhancedUserInterface")
    }

    private func settle(_ host: NSView, _ window: NSWindow) async throws {
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func wait(_ host: NSView, _ window: NSWindow, timeout: Double = 2,
                      _ ready: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(timeout)
        repeat {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if ready() { return true }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        return ready()
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.documentView != nil { return scroll }
        return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    private func editableSecureFields(in view: NSView) -> [NSSecureTextField] {
        guard !view.isHidden else { return [] }
        if let field = view as? NSSecureTextField, field.isEditable { return [field] }
        return view.subviews.flatMap(editableSecureFields(in:))
    }

    private func visibleRect(of scroll: NSScrollView, in host: NSView) -> CGRect {
        scroll.contentView.convert(scroll.contentView.bounds, to: host)
    }

    private func fullyVisible(_ frame: () -> CGRect?, in scroll: NSScrollView, host: NSView) -> Bool {
        guard let rect = frame() else { return false }
        let viewport = visibleRect(of: scroll, in: host)
        return !rect.isEmpty && viewport.insetBy(dx: -0.5, dy: -0.5).contains(rect)
    }

    private func reveal(_ frame: @escaping () -> CGRect?, in scroll: NSScrollView,
                        host: NSView, window: NSWindow) async throws {
        let clip = scroll.contentView
        guard let document = scroll.documentView else { return }
        let maxY = max(0, document.frame.height - clip.bounds.height)
        guard maxY > 0 else { return }
        if let rect = frame() {
            let viewport = visibleRect(of: scroll, in: host)
            let centered = clip.bounds.origin.y + rect.midY - viewport.midY
            clip.scroll(to: CGPoint(x: clip.bounds.origin.x, y: min(max(0, centered), maxY)))
            scroll.reflectScrolledClipView(clip)
            try await settle(host, window)
            if fullyVisible(frame, in: scroll, host: host) { return }
        }
        var offsets: [CGFloat] = [maxY, 0, maxY / 2]
        let step = max(1, maxY / 24)
        offsets.append(contentsOf: stride(from: CGFloat(0), through: maxY, by: step))
        for y in offsets {
            clip.scroll(to: CGPoint(x: clip.bounds.origin.x, y: y))
            scroll.reflectScrolledClipView(clip)
            try await settle(host, window)
            if fullyVisible(frame, in: scroll, host: host) { return }
        }
    }

    private func identifier(of view: NSView) -> String? {
        (view as AnyObject).accessibilityIdentifier?()
    }

    private func label(of view: NSView) -> String? {
        (view as AnyObject).accessibilityLabel?()
    }

    private func control(id: String, title: String, in view: NSView, window: NSWindow) -> (() -> CGRect?)? {
        if let native = controlView(id: id, title: title, in: view) {
            return { native.convert(native.bounds, to: view) }
        }
        if let node = accessibilityNode(id: id, title: title, in: window) {
            return { self.windowFrame(of: node, in: view) }
        }
        return nil
    }

    private func controlView(id: String, title: String, in view: NSView) -> NSView? {
        if identifier(of: view) == id { return view }
        if let button = view as? NSButton, button.title == title || label(of: button) == title {
            return button
        }
        for subview in view.subviews {
            if let match = controlView(id: id, title: title, in: subview) { return match }
        }
        return nil
    }

    private func accessibilityText(of node: AnyObject) -> String? {
        if let label = node.accessibilityLabel?() { return label }
        if let title = node.accessibilityTitle?() { return title }
        let selector = NSSelectorFromString("accessibilityValue")
        guard node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue() as? String
    }

    private func accessibilityNode(label: String, in root: AnyObject) -> AnyObject? {
        var nodes: [AnyObject] = [root]
        var visited = Set<ObjectIdentifier>()
        while let node = nodes.popLast() {
            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
            if accessibilityText(of: node) == label { return node }
            if let children = node.accessibilityChildren?() {
                nodes.append(contentsOf: children.map { $0 as AnyObject })
            }
        }
        return nil
    }

    private func accessibilityNode(id: String, title: String, in root: AnyObject) -> AnyObject? {
        var nodes: [AnyObject] = [root]
        var visited = Set<ObjectIdentifier>()
        while let node = nodes.popLast() {
            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
            if node.accessibilityIdentifier?() == id || accessibilityText(of: node) == title { return node }
            if let children = node.accessibilityChildren?() {
                nodes.append(contentsOf: children.map { $0 as AnyObject })
            }
        }
        return nil
    }

    private func windowFrame(of node: AnyObject, in host: NSView) -> CGRect? {
        guard let screen = node.accessibilityFrame?(), let window = host.window else { return nil }
        let inWindow = window.convertFromScreen(screen)
        return host.convert(inWindow, from: nil)
    }
}
#endif
