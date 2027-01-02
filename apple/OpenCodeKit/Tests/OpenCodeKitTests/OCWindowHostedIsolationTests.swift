#if os(macOS)
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import OpenCodeKit

/// Mounts two real macOS windows and checks the artifact panel each one shows.
/// This registers real SwiftUI geometry, not a simulator or a synthetic room.
@MainActor @Suite(.serialized)
struct OCWindowHostedIsolationTests {
    @Test func closingOneWindowsDrawingLeavesTheOtherWindowsPanel() async throws {
        _ = NSApplication.shared
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }

        let profile = "window-hosted-" + UUID().uuidString
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: .ephemeral))
        let workspace = OCWorkspace(api: api, profile: profile)
        let firstSession = try OCSession(raw: ["id": "ses_main", "title": "Main",
                                               "location": ["directory": "/fixture/alpha"]])
        let secondSession = try OCSession(raw: ["id": "ses_second", "title": "Second",
                                                "location": ["directory": "/fixture/beta"]])
        workspace.sessions = [firstSession, secondSession]
        workspace.select(firstSession)
        let app = OpenCodeApplication()
        app.server.learn.finish()
        app.workspace = workspace
        app.tab = .chat
        defer {
            workspace.deactivate()
            OCLaunchSnapshot.remove(profile: profile)
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
            for id in [firstSession.id, secondSession.id] {
                try? FileManager.default.removeItem(at: OCDraftFile.path(profile: profile, id: id))
            }
        }

        let sceneA = UUID(), sceneB = UUID()
        var mounted: [NSWindow] = []
        var hosts: [NSHostingView<AnyView>] = []
        func mount(_ scene: UUID) -> NSWindow {
            let bounds = CGRect(x: -6_000, y: 0, width: 1_160, height: 620)
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: AnyView(OCWorkbench(app: app, workspace: workspace, sceneID: scene)
                .environment(workspace)
                .environment(workspace.catalogs)
                .environment(\.ocDecisionApp, app)
                .environment(\.scenePhase, .active)))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            window.orderFrontRegardless()
            mounted.append(window)
            hosts.append(host)
            return window
        }
        func find(_ id: String, in root: Any) -> AnyObject? {
            var seen = Set<ObjectIdentifier>()
            func look(_ value: Any, depth: Int) -> AnyObject? {
                guard depth < 50 else { return nil }
                let element = value as AnyObject
                guard seen.insert(ObjectIdentifier(element)).inserted else { return nil }
                if element.accessibilityIdentifier?() == id { return element }
                for child in (element.accessibilityChildren?() ?? nil) ?? [] {
                    if let found = look(child, depth: depth + 1) { return found }
                }
                return nil
            }
            return look(root, depth: 0)
        }
        func hasPanel(in window: NSWindow) -> Bool {
            find("artifact.panel", in: window) != nil
        }
        func settle(_ description: String, _ condition: @MainActor () -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(8)
            while ContinuousClock.now < end {
                for (host, window) in zip(hosts, mounted) where window.contentView != nil {
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                }
                if condition() { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            Issue.record("Timed out waiting for \(description).")
        }

        let windowA = mount(sceneA)
        try await settle("window A has reported its room") {
            app.windowRoom(in: sceneA)?.hasSideRoom == true
        }
        let windowB = mount(sceneB)
        try await settle("window B has reported its room") {
            app.windowRoom(in: sceneB)?.hasSideRoom == true
        }
        defer {
            for window in mounted {
                window.contentView = nil
                window.close()
            }
        }
        let roomA = try #require(app.windowRoom(in: sceneA))
        let roomB = try #require(app.windowRoom(in: sceneB))

        let first = try #require(workspace.thread)
        #expect(first.id == firstSession.id)
        let drawingA = OCOpened.drawing(.init(
            source: "<svg viewBox='0 0 40 40'><rect width='40' height='40'/></svg>", runs: false))
        let drawingB = OCOpened.drawing(.init(
            source: "<svg viewBox='0 0 40 40'><circle cx='20' cy='20' r='12'/></svg>", runs: false))

        app.open(drawingA, room: roomA)
        try await settle("window A shows its drawing") { hasPanel(in: windowA) }
        #expect(hasPanel(in: windowA))
        #expect(!hasPanel(in: windowB))

        // The other real thread becomes the shared default before B opens.
        workspace.select(secondSession)
        let second = try #require(workspace.thread)
        #expect(second !== first && second.id == secondSession.id)
        #expect(workspace.activeID == secondSession.id)
        app.open(drawingB, room: roomB)
        try await settle("window B shows its drawing") { hasPanel(in: windowB) }
        #expect(hasPanel(in: windowA) && hasPanel(in: windowB))

        app.leaveArtifact(in: roomA)
        try await settle("window A closes its drawing") { !hasPanel(in: windowA) }
        #expect(!hasPanel(in: windowA))
        #expect(hasPanel(in: windowB))

        app.open(drawingA, room: roomA)
        try await settle("window A shows its drawing again") { hasPanel(in: windowA) }
        windowA.contentView = nil
        windowA.close()
        app.sceneClosed(sceneA)
        try await settle("window B keeps its drawing after scene A closes") { hasPanel(in: windowB) }
        #expect(hasPanel(in: windowB))
    }
}
#endif
