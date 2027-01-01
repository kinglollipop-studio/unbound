#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

@Test @MainActor func watchDetailsKeepTheirCloseControlInTheAccessibilityTree() async throws {
    let url = try #require(URL(string: "http://127.0.0.1:1"))
    let api = try OCAPI(baseURL: url, token: "fixture-only", transport: URLSession(configuration: .ephemeral))
    let workspace = OCWorkspace(api: api, profile: "watch-detail-ax-fixture-\(UUID())")
    defer { workspace.deactivate() }
    let watch = workspace.watch
    let session = "ses_watch_detail_fixture"
    watch.accept("session.tool.input.started", ["sessionID": .string(session), "assistantMessageID": "msg_1",
                                                "id": "tool_1", "name": "browse_screenshot"])
    watch.accept("session.tool.called", ["sessionID": .string(session), "assistantMessageID": "msg_1",
                                         "id": "tool_1", "input": [:]])
    _ = try #require(watch.log[session])

    let shared = OCWatchRoster.Entry(id: "shared.studio", screen: .studio, sessions: [session])
    let views = [
        (session, AnyView(OCWatchDetail(sessionID: session, watch: watch, workspace: workspace,
                                        serverName: "Fixture", directory: nil, openChat: { _ in }))),
        (shared.id, AnyView(OCWatchSharedDetail(entry: shared, workspace: workspace, directory: nil,
                                                members: [], openChat: { _ in })))
    ]
    let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
    defer { _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
    for (selection, view) in views {
        watch.opened = selection
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 640, height: 700),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless() // Offscreen; never made key or activated.
        defer { window.close() }

        let deadline = ContinuousClock.now + .seconds(3)
        var close: AnyObject?
        repeat {
            host.layoutSubtreeIfNeeded()
            close = watchAXElement(in: window, with: "watch.close")
            if close != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline

        if let close {
            #expect(watchAXElement(in: window, with: "watch.detail") != nil, "Missing detail container for \(selection).")
            #expect(close.accessibilityPerformPress?() == true, "Close has no accessibility action for \(selection).")
            #expect(watch.opened == nil, "Accessibility Close did not dismiss \(selection).")
        } else {
            Issue.record("Missing independent watch.close control for \(selection).")
        }
    }
}

@MainActor private func watchAXElement(in value: Any, with id: String) -> AnyObject? {
    let element = value as AnyObject
    if element.accessibilityIdentifier?() == id { return element }
    for child in (element.accessibilityChildren?() ?? nil) ?? [] {
        if let found = watchAXElement(in: child, with: id) { return found }
    }
    return nil
}
#endif
