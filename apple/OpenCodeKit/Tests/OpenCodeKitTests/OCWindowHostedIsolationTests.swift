#if os(macOS)
import AppKit
import Foundation
import SwiftUI
import Testing
import WebKit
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
        let selection = OCServerSelection(loadToken: { _ in nil }, transport: nil, defaults: nil)
        let app = OpenCodeApplication(server: selection)
        selection.resume(workspace.api, snapshot: nil)
        selection.learn.finish()
        app.workspace = workspace
        app.tab = .chat
        defer {
            workspace.deactivate()
            workspace.api.transport.retire()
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
            app.sceneClosed(sceneA)
            app.sceneClosed(sceneB)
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

    @Test func compactAndWideCrossingsKeepEachWindowsReaderAndLivePagePlace() async throws {
        _ = NSApplication.shared
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }

        let profile = "window-resize-" + UUID().uuidString
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: .ephemeral))
        let workspace = OCWorkspace(api: api, profile: profile)
        let firstSession = try OCSession(raw: ["id": "ses_main", "title": "Main",
                                               "location": ["directory": "/fixture/alpha"]])
        let secondSession = try OCSession(raw: ["id": "ses_second", "title": "Second",
                                                "location": ["directory": "/fixture/beta"]])
        workspace.sessions = [firstSession, secondSession]
        workspace.select(firstSession)
        let selection = OCServerSelection(loadToken: { _ in nil }, transport: nil, defaults: nil)
        let app = OpenCodeApplication(server: selection)
        selection.resume(workspace.api, snapshot: nil)
        selection.learn.finish()
        app.workspace = workspace
        app.tab = .chat
        let item = OCArtifactItem(publication: "art_tall", linkTitle: "Tall page")
        let html = "<!doctype html><html><body style='margin:0'><div id='tall' style='height:2400px'>Tall page</div></body></html>"
        let content: OCValue = ["data": [
            "info": ["id": "art_tall", "entry": "index.html", "title": "Tall page"],
            "files": ["index.html": .string(html)],
            "omitted": .object([:])
        ]]
        defer {
            workspace.deactivate()
            workspace.api.transport.retire()
            OCArtifactOpeningCopy.forget(item, api: api)
            OCLaunchSnapshot.remove(profile: profile)
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
            for id in [firstSession.id, secondSession.id] {
                try? FileManager.default.removeItem(at: OCDraftFile.path(profile: profile, id: id))
            }
        }

        let sceneA = UUID(), sceneB = UUID()
        var mounted: [NSWindow] = []
        var hosts: [NSHostingView<AnyView>] = []
        func mount(_ scene: UUID, width: CGFloat) -> (window: NSWindow, host: NSHostingView<AnyView>) {
            let x: CGFloat = scene == sceneA ? 2_000 : -6_000
            let bounds = CGRect(x: x, y: 0, width: width, height: 620)
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: AnyView(OCWorkbench(app: app, workspace: workspace, sceneID: scene)
                .environment(workspace)
                .environment(workspace.catalogs)
                .environment(\.ocDecisionApp, app)
                .environment(\.scenePhase, .active)))
            window.contentView = host
            host.frame = NSRect(origin: .zero, size: NSSize(width: width, height: 620))
            host.layoutSubtreeIfNeeded()
            window.orderFrontRegardless()
            mounted.append(window)
            hosts.append(host)
            return (window, host)
        }
        func resize(_ window: NSWindow, host: NSHostingView<AnyView>, width: CGFloat) {
            window.setContentSize(NSSize(width: width, height: 620))
            host.frame = NSRect(origin: .zero, size: NSSize(width: width, height: 620))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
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
        func webViews(in window: NSWindow) -> [WKWebView] {
            func find(_ view: NSView) -> [WKWebView] {
                if let web = view as? WKWebView { return [web] }
                return view.subviews.flatMap(find)
            }
            return window.contentView.map { find($0) } ?? []
        }
        func jsNumber(_ value: Any?) -> Double? {
            (value as? NSNumber)?.doubleValue ?? (value as? Double)
        }
        func scrollY(_ web: WKWebView) async -> Double? {
            let value = try? await web.callAsyncJavaScript("return scrollY", arguments: [:], in: nil, contentWorld: .page)
            return jsNumber(value)
        }
        func pageHeight(_ web: WKWebView) async -> Double? {
            let value = try? await web.callAsyncJavaScript(
                "return document.readyState === 'complete' && document.body ? document.body.scrollHeight : 0",
                arguments: [:], in: nil, contentWorld: .page)
            return jsNumber(value)
        }
        func waitUntil(_ description: String, _ condition: @MainActor () async -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(8)
            while ContinuousClock.now < end {
                for (host, window) in zip(hosts, mounted) where window.contentView != nil {
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                }
                if await condition() { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            Issue.record("Timed out waiting for \(description).")
        }
        func loadedWeb(in window: NSWindow) async throws -> WKWebView {
            var found: WKWebView?
            try await waitUntil("the tall page in this window") {
                for web in webViews(in: window) where web.url != nil && !web.isLoading {
                    if let height = await pageHeight(web), height >= 2_000 {
                        found = web
                        return true
                    }
                }
                return false
            }
            return try #require(found)
        }
        func scroll(_ web: WKWebView, to y: Double) async throws {
            _ = try await web.callAsyncJavaScript("scrollTo(0, y); return null", arguments: ["y": y],
                                                  in: nil, contentWorld: .page)
            try await waitUntil("the page at \(y)") {
                guard let current = await scrollY(web) else { return false }
                return abs(current - y) < 2
            }
        }
        func keeps(_ web: WKWebView, at y: Double, in window: NSWindow) async throws {
            try await waitUntil("the window to keep its live page at \(y)") {
                guard webViews(in: window).contains(where: { $0 === web }) else { return false }
                guard let current = await scrollY(web) else { return false }
                return abs(current - y) < 2
            }
            #expect(webViews(in: window).contains { $0 === web })
            let current = await scrollY(web)
            #expect(current.map { abs($0 - y) < 2 } == true)
        }

        let first = try #require(workspace.thread)
        #expect(first.id == firstSession.id)
        let windowB = mount(sceneB, width: 1_160)
        defer {
            for window in mounted {
                window.contentView = nil
                window.close()
            }
            app.sceneClosed(sceneA)
            app.sceneClosed(sceneB)
        }
        try await waitUntil("window B to report wide") {
            let room = app.windowRoom(in: sceneB)
            return room?.hasSideRoom == true && room?.hasPaneRoom == true && room?.split == true
        }
        let wideB = try #require(app.windowRoom(in: sceneB))
        app.open(.artifact(item), publication: content, room: wideB, from: first)
        try await waitUntil("window B to show its reader") { hasPanel(in: windowB.window) }
        let webB = try await loadedWeb(in: windowB.window)
        try await scroll(webB, to: 320)
        let presentationB = try #require(app.windowPresentation(in: wideB))
        let readerB = try #require(presentationB.artifact)
        let readingB = try #require(readerB.reading)
        let placeB = readingB.place
        placeB.scroll = 320
        #expect(presentationB.readerChat === first)
        #expect(readerB.originID == first.id)

        workspace.select(secondSession)
        let second = try #require(workspace.thread)
        #expect(second !== first && second.id == secondSession.id && workspace.activeID == secondSession.id)
        let windowA = mount(sceneA, width: 700)
        try await waitUntil("window A to report compact") {
            let room = app.windowRoom(in: sceneA)
            return room?.hasSideRoom == false && room?.hasPaneRoom == false && room?.split == false
        }
        let compactA = try #require(app.windowRoom(in: sceneA))
        #expect(!compactA.hasSideRoom && !compactA.hasPaneRoom && !compactA.split)
        app.open(.artifact(item), publication: content, room: compactA, from: second)
        try await waitUntil("window A to show its reader") { hasPanel(in: windowA.window) }
        let webA = try await loadedWeb(in: windowA.window)
        try await scroll(webA, to: 640)
        let presentationA = try #require(app.windowPresentation(in: compactA))
        let readerA = try #require(presentationA.artifact)
        let readingA = try #require(readerA.reading)
        let placeA = readingA.place
        placeA.scroll = 640
        #expect(presentationA.readerChat === second)
        #expect(readerA.originID == second.id)
        #expect(presentationA !== presentationB && readerA !== readerB && readingA !== readingB && placeA !== placeB)
        try await keeps(webA, at: 640, in: windowA.window)
        try await keeps(webB, at: 320, in: windowB.window)

        resize(windowA.window, host: windowA.host, width: 1_160)
        try await waitUntil("window A to report wide") {
            let room = app.windowRoom(in: sceneA)
            return room?.hasSideRoom == true && room?.hasPaneRoom == true && room?.split == true
        }
        let wideA = try #require(app.windowRoom(in: sceneA))
        #expect(wideA.hasSideRoom && wideA.hasPaneRoom && wideA.split)
        let widePresentationA = try #require(app.windowPresentation(in: wideA))
        #expect(widePresentationA === presentationA && widePresentationA.artifact === readerA)
        #expect(widePresentationA.readerChat === second)
        #expect(readerA.reading === readingA && readingA.place === placeA && placeA.scroll == 640)
        try await keeps(webA, at: 640, in: windowA.window)
        let roomBAfterWide = try #require(app.windowRoom(in: sceneB))
        #expect(roomBAfterWide.hasSideRoom && roomBAfterWide.hasPaneRoom && roomBAfterWide.split)
        let presentationBAfterWide = try #require(app.windowPresentation(in: roomBAfterWide))
        #expect(presentationBAfterWide === presentationB && presentationBAfterWide.artifact === readerB)
        #expect(presentationBAfterWide.readerChat === first)
        #expect(readerB.reading === readingB && readingB.place === placeB && placeB.scroll == 320)
        try await keeps(webB, at: 320, in: windowB.window)

        resize(windowA.window, host: windowA.host, width: 700)
        try await waitUntil("window A to report compact again") {
            let room = app.windowRoom(in: sceneA)
            return room?.hasSideRoom == false && room?.hasPaneRoom == false && room?.split == false
        }
        let compactAgainA = try #require(app.windowRoom(in: sceneA))
        #expect(!compactAgainA.hasSideRoom && !compactAgainA.hasPaneRoom && !compactAgainA.split)
        let compactPresentationA = try #require(app.windowPresentation(in: compactAgainA))
        #expect(compactPresentationA === presentationA && compactPresentationA.artifact === readerA)
        #expect(compactPresentationA.readerChat === second)
        #expect(readerA.reading === readingA && readingA.place === placeA && placeA.scroll == 640)
        try await keeps(webA, at: 640, in: windowA.window)
        let roomBAfterCompact = try #require(app.windowRoom(in: sceneB))
        #expect(roomBAfterCompact.hasSideRoom && roomBAfterCompact.hasPaneRoom && roomBAfterCompact.split)
        let presentationBAfterCompact = try #require(app.windowPresentation(in: roomBAfterCompact))
        #expect(presentationBAfterCompact === presentationB && presentationBAfterCompact.artifact === readerB)
        #expect(presentationBAfterCompact.readerChat === first)
        #expect(readerB.reading === readingB && readingB.place === placeB && placeB.scroll == 320)
        try await keeps(webB, at: 320, in: windowB.window)
    }
}
#endif
