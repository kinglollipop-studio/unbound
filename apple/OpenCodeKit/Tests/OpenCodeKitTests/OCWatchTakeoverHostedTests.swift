#if os(macOS)
import AppKit
import SwiftUI
import Synchronization
import Testing
import WebKit
@testable import OpenCodeKit

@Suite(.serialized) @MainActor struct OCWatchTakeoverHostedTests {
    private nonisolated static let compactSizes = [CGSize(width: 951, height: 669), CGSize(width: 466, height: 678)]
    private let directory = "/watch-takeover-fixture"

    @Test(arguments: compactSizes) func aSmallSharedChromeCardOffersDirectTakeover(_ size: CGSize) async throws {
        let workspace = try workspace()
        defer { clean(workspace) }
        try addStill(workspace)
        let host = hostedCompact(workspace, size: size)
        defer { host.close() }
        try #require(await host.wait { host.find("watch.open") != nil && host.paintsStill() })
        call(workspace, session: "ses_fixture_shared", tool: "server-chrome_browser_click", id: "shared")
        try await goToShared("Shared Chrome", in: host)
        #expect(workspace.takeoverAsks.isEmpty)
        host.report("shared Chrome, no ask", id: "watch.takeover")
        #expect(host.contains("watch.takeover"), "Shared Chrome needs a direct action without an ask.")
        #expect(host.separateCompactAction())

        // Check the same card and same geometry with the request supplied.
        await asks([ask("chrome", session: "ses_fixture_shared")], in: workspace)
        try #require(await host.wait { host.find("watch.takeover") != nil }, "Positive control: ask action must be observable.")
        host.report("shared Chrome, with ask", id: "watch.takeover")
        #expect(host.contains("watch.takeover"))
    }

    @Test(arguments: compactSizes) func aSmallChatChromeScreenshotKeepsItsExistingAsk(_ size: CGSize) async throws {
        let workspace = try workspace()
        defer { clean(workspace) }
        try addStill(workspace, ordinary: true)
        let host = hostedCompact(workspace, size: size)
        defer { host.close() }
        try #require(await host.wait { host.find("watch.open") != nil && host.paintsStill() })
        #expect(host.contains("watch.takeover"), "A server Chrome screenshot has direct control even with no ask.")
        #expect(host.separateCompactAction())
        await asks([ask("chrome")], in: workspace)
        let use = try #require(workspace.watch.log["ses_fixture_still"])
        #expect(use.place == .serverChrome && !use.isOver)
        #expect(workspace.watch.waits(use, in: workspace))
        #expect(workspace.watch.ask(of: use, in: workspace)?.id == "fixture-chrome")
        try #require(await host.wait {
            host.find("watch.next") != nil && host.paintsStill()
                && (host.find("watch.open")?.accessibilityLabel?() ?? "").contains("Watch fixture still")
        }, "The screenshot must stay selected after the ask is received.")
        host.report("chat Chrome screenshot, existing ask", id: "watch.takeover")
        #expect(host.find("watch.takeover") != nil, "A matching Chrome ask is lost on the screenshot branch.")

        try await goToShared("Shared Chrome", in: host)
        try #require(await host.wait { host.find("watch.takeover") != nil }, "The same ask must still work on Shared Chrome.")
        host.report("shared Chrome, same ask", id: "watch.takeover")
        #expect(host.contains("watch.takeover"))
    }

    @Test func theFoldedChromeActionFitsAtTheLargestTextSize() async throws {
        let workspace = try workspace()
        defer { clean(workspace) }
        try addStill(workspace)
        let host = hostedCompact(workspace, size: CGSize(width: 466, height: 678), largeText: true)
        defer { host.close() }
        try #require(await host.wait { host.contains("watch.takeover") && host.paintsStill() })
        #expect(host.separateCompactAction())
        let button = try #require(host.find("watch.takeover"))
        try #require(button.accessibilityPerformPress?() == true)
        #expect(workspace.watch.turn?.screen == .chrome && workspace.watch.turn?.ask == nil)
    }

    @Test(arguments: compactSizes) func theTappableDesktopPreviewDoesNotAdmitAnIdleDesktop(_ size: CGSize) async throws {
        let workspace = try workspace()
        defer { clean(workspace) }
        try addStill(workspace)
        let status = try await OCServerChromeClient(api: workspace.api, directory: directory).status()
        try #require(status?.desktop == true, "The authorized fixture advertises a Desktop regardless of requests.")
        let host = hostedCompact(workspace, size: size)
        defer { host.close() }
        try #require(await host.wait { host.paintsStill() })
        #expect(host.find("watch.next") == nil, "An available but idle Desktop stays on the Computer page.")
        #expect(!host.shows("Server desktop"))

        await asks([ask("desktop")], in: workspace)
        if !host.shows("Server desktop") { try await goToShared("Server desktop", in: host) }
        #expect(host.contains("watch.takeover"))
        #expect(host.separateCompactAction())
        let button = try #require(host.find("watch.takeover"))
        try #require(button.accessibilityPerformPress?() == true)
        #expect(workspace.watch.turn?.screen == .desktop && workspace.watch.turn?.ask?.id == "fixture-desktop")
    }

    @Test func largerActionsAreSeparateFromTheScrollingPicture() async throws {
        let workspace = try workspace()
        defer { clean(workspace) }
        try addStill(workspace, ordinary: true)
        let screens: [(String, AnyView, String)] = [
            ("chat Chrome no ask", AnyView(OCWatchDetail(sessionID: "ses_fixture_still", watch: workspace.watch,
                workspace: workspace, serverName: "Fixture", directory: directory, openChat: { _ in })), "watch.larger.takeover"),
            ("chat Chrome no directory", AnyView(OCWatchDetail(sessionID: "ses_fixture_still", watch: workspace.watch,
                workspace: workspace, serverName: "Fixture", directory: nil, openChat: { _ in })), "watch.larger.takeover"),
        ] + [OCWatchSharedScreen.chrome, .desktop, .studio].map { screen in
            let entry = OCWatchRoster.Entry(id: screen.id, screen: screen, sessions: ["ses_fixture_still"])
            let members = (1...30).map { OCWatchMember(id: "ses_fixture_\($0)", name: "Fixture conversation \($0)", waiting: false) }
            return (screen.name + " no ask", AnyView(OCWatchSharedDetail(entry: entry, workspace: workspace,
                directory: directory, members: members, openChat: { _ in })), "watch.takeover")
        }
        let sizes = Self.compactSizes + [CGSize(width: 669, height: 330)]
        for size in sizes {
            for (name, view, id) in screens {
                let absent = name.contains("no directory") || name.contains("Studio")
                let host = WatchTakeoverHost(view, size: size, largeText: size.height == 330)
                defer { host.close() }
                try #require(await host.wait {
                    host.find("watch.close") != nil && (!name.starts(with: "chat") || host.paintsStill())
                }, "The production detail (and the chat screenshot) must be mounted.")
                let frame = host.report(name, id: id)
                #expect((frame == nil) == absent)
                if name.contains("Studio") { #expect(host.contains("watch.viewOnly")) }
                if !absent {
                    let contained = host.contains(id)
                    #expect(contained, "The action must fit without scrolling: \(name), \(size).")
                }
            }
        }
    }

    @Test func directTakeoverCanOpenAnAuthorizedSyntheticTurnWithoutAnAsk() async throws {
        let workspace = try workspace(control: true)
        defer { clean(workspace) }
        for screen in [OCServerScreen.chrome, .desktop] {
            #expect(workspace.takeoverAsks.isEmpty)
            workspace.watch.takeOver(screen, in: directory)
            let turn = try #require(workspace.watch.turn)
            #expect(turn.screen == screen && turn.ask == nil)
            // No WebKit view or owner session: retry exercises the real acquisition on the fake authorized wire.
            await turn.retry()
            #expect(turn.phase == .using)
            #expect(turn.page?.fragment?.hasSuffix(screen == .desktop ? "&control=1&desktop=1" : "&control=1") == true)
            await turn.finish(carryOn: false)
            #expect(turn.phase == .over && turn.issue == nil)
            workspace.watch.endTurn()
        }
        let operations = WatchTakeoverWire.contents.withLock { $0.paths }
        #expect(operations == ["status", "take", "release", "desktop"], "No ask answer, interrupt, or real network is needed.")
        print("WATCH direct no-ask control operations: \(operations)")
    }

    @Test func directChromeControlDoesNotInterruptOrAnswerPendingRequests() async throws {
        let workspace = try workspace(control: true)
        defer { clean(workspace) }
        call(workspace, session: "ses_fixture_still", tool: "server-chrome_browser_click", id: "busy")
        var other = ask("chrome", session: "ses_fixture_other").object
        other["id"] = "second-chrome-request"
        await asks([ask("chrome"), .object(other)], in: workspace)

        workspace.watch.takeOver(.chrome, in: directory)
        let turn = try #require(workspace.watch.turn)
        await turn.retry()
        #expect(turn.phase == .using && turn.ask == nil && turn.paused == nil)
        await turn.finish(carryOn: false)
        let operations = WatchTakeoverWire.contents.withLock { $0.paths }
        #expect(operations == ["asks", "take", "release"])
        #expect(workspace.takeoverAsks.count == 2)
    }

    private func workspace(control: Bool = false) throws -> OCWorkspace {
        WatchTakeoverWire.contents.withLock { $0 = .init() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WatchTakeoverWire.self]
        let url = try #require(URL(string: control ? "https://watch-takeover-fixture.invalid:17421" : "https://127.0.0.254:1"))
        let api = try OCAPI(baseURL: url, token: "fixture-only", transport: URLSession(configuration: config))
        let result = OCWorkspace(api: api, profile: "watch-takeover-hosted-\(UUID())")
        result.home = directory
        result.isOnline = true
        return result
    }

    private func clean(_ workspace: OCWorkspace) {
        workspace.deactivate()
        OCLaunchSnapshot.remove(profile: workspace.profile)
        UserDefaults(suiteName: workspace.profile)?.removePersistentDomain(forName: workspace.profile)
    }

    private func hostedCompact(_ workspace: OCWorkspace, size: CGSize, largeText: Bool = false) -> WatchTakeoverHost {
        let app = OpenCodeApplication()
        app.workspace = workspace
        app.tab = .chat
        let defaults = UserDefaults(suiteName: workspace.profile)!
        defaults.set(1.0, forKey: "unbound.watch.place.x")
        defaults.set(0.0, forKey: "unbound.watch.place.y")
        return WatchTakeoverHost(Color.clear.ocWatchBounds(.chat, in: workspace.activeID ?? "")
            .ocWatchWindow(app: app, workspace: workspace)
            .defaultAppStorage(defaults), size: size, largeText: largeText)
    }

    private func goToShared(_ name: String, in host: WatchTakeoverHost) async throws {
        let ready = try await host.wait { host.find("watch.next") != nil }
        try #require(ready)
        let next = try #require(host.find("watch.next"))
        try #require(next.accessibilityPerformPress?() == true)
        try await host.paintLive()
        try #require(await host.wait { host.find("watch.open")?.accessibilityLabel?() == name }, "Expected \(name); got \(host.find("watch.open")?.accessibilityLabel?() ?? "<no card>").")
    }

    private func addStill(_ workspace: OCWorkspace, ordinary: Bool = false) throws {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 120, pixelsHigh: 75,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        for x in 0..<120 { for y in 0..<75 {
            rep.setColor(NSColor(deviceRed: 0.08, green: 0.90, blue: 0.47, alpha: 1), atX: x, y: y)
        } }
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let tool = ordinary ? "server-chrome_browser_take_screenshot" : "server-chrome_browser_snapshot"
        call(workspace, session: "ses_fixture_still", tool: tool, id: "still",
             picture: "data:image/png;base64," + png.base64EncodedString())
        let use = try #require(workspace.watch.log["ses_fixture_still"])
        try #require(use.picture != nil && use.place == .serverChrome && use.canStream == ordinary && !use.isOver)
    }

    private func call(_ workspace: OCWorkspace, session: String, tool: String, id: String, picture: String? = nil) {
        let base: [String: OCValue] = ["sessionID": .string(session), "assistantMessageID": "msg_fixture", "id": .string(id)]
        func send(_ stage: String, _ payload: [String: OCValue]) {
            workspace.watch.accept("session.tool." + stage, .object(base.merging(payload) { $1 }))
        }
        send("input.started", ["name": .string(tool)])
        send("called", ["input": [:]])
        if let picture {
            send("success", ["content": [["type": "file", "mime": "image/png", "uri": .string(picture)]]])
        }
    }

    private func ask(_ screen: String, session: String = "ses_fixture_still") -> OCValue {
        ["screen": .string(screen), "sessionID": .string(session), "id": .string("fixture-" + screen), "title": "Fixture ask"]
    }

    private func asks(_ items: [OCValue], in workspace: OCWorkspace) async {
        WatchTakeoverWire.contents.withLock { $0.asks = items }
        await workspace.refreshTakeovers()
        #expect(workspace.takeoverAsks.count == items.count)
    }
}

@MainActor private final class WatchTakeoverHost {
    let host: NSHostingView<AnyView>
    let window: NSWindow
    let size: CGSize
    private let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")

    init(_ view: some View, size: CGSize, largeText: Bool = false) {
        self.size = size
        let palette = DuetPalette.resolved(for: .dark, theme: .unbound)
        host = NSHostingView(rootView: AnyView(view
            .frame(width: size.width, height: size.height)
            .clipped()
            .background(palette.background)
            .environment(\.duetPalette, palette)
            .environment(\.scenePhase, .active)
            .environment(\.accessibilityEnabled, true)
            .environment(\.ocWatchAssistiveControls, true)
            .dynamicTypeSize(largeText ? .accessibility5 : .large)
            .preferredColorScheme(.dark)))
        window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -6000, y: 0), size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.contentView = host
        host.wantsLayer = true
        _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        window.orderFrontRegardless()
        #expect(window.contentLayoutRect.size == size && !window.isKeyWindow
            && NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) })
    }

    func close() {
        window.contentView = nil
        window.close()
        _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface")
    }

    func wait(_ predicate: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if predicate() { return true }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return false
    }

    func find(_ id: String) -> AnyObject? {
        func walk(_ value: Any, _ depth: Int) -> AnyObject? {
            guard depth < 40 else { return nil }
            let element = value as AnyObject
            if element.accessibilityIdentifier?() == id { return element }
            return ((element.accessibilityChildren?() ?? nil) ?? []).lazy.compactMap { walk($0, depth + 1) }.first
        }
        return walk(window, 0) ?? walk(host, 0)
    }

    private var viewport: CGRect { window.convertToScreen(host.convert(host.bounds, to: nil)) }

    func shows(_ label: String) -> Bool { find("watch.open")?.accessibilityLabel?() == label }

    func separateCompactAction() -> Bool {
        guard let action = find("watch.takeover")?.accessibilityFrame?(), !action.isEmpty,
              let picture = find("watch.open")?.accessibilityFrame?() else { return false }
        let controls = ["watch.hide", "watch.next", "watch.previous", "watch.choose"]
            .compactMap { find($0)?.accessibilityFrame?() }
        return picture.contains(action) && action.width >= 44 && action.height >= 44
            && !controls.contains(where: { $0.intersects(action) })
    }

    func paintLive() async throws {
        func webView(in view: NSView) -> WKWebView? {
            if let web = view as? WKWebView, String(describing: type(of: web)) == "OCServerChromeWebView" { return web }
            return view.subviews.lazy.compactMap(webView(in:)).first
        }
        try #require(await wait { webView(in: host) != nil })
        let web = try #require(webView(in: host))
        try #require(web.window === window && !window.isKeyWindow
            && NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) })
        web.stopLoading()
        let delegate = web.navigationDelegate
        web.navigationDelegate = nil
        defer { web.navigationDelegate = delegate }
        web.loadHTMLString("""
        <div id="screen"><canvas id="fixture" width="80" height="50"></canvas></div>
        """, baseURL: nil)
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            if (try? await web.evaluateJavaScript("!!document.getElementById('fixture')")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        _ = try await web.callAsyncJavaScript("""
        const canvas = document.getElementById('fixture')
        canvas.getContext('2d').fillRect(0, 0, canvas.width, canvas.height)
        window.webkit.messageHandlers.serverChrome.postMessage({state: "connected"})
        """, arguments: [:], in: nil, contentWorld: .page)
    }

    func contains(_ id: String) -> Bool {
        guard let frame = find(id)?.accessibilityFrame?(), !frame.isEmpty else { return false }
        return viewport.contains(frame)
    }

    @discardableResult func report(_ name: String, id: String) -> CGRect? {
        let frame = find(id)?.accessibilityFrame?().offsetBy(dx: -viewport.minX, dy: -viewport.minY)
        let visible = frame.map { $0.intersection(CGRect(origin: .zero, size: viewport.size)) }
        print("WATCH \(Int(size.width))x\(Int(size.height)) \(name): \(id) \(frame.map { NSStringFromRect($0) } ?? "not in AX"), visible \(visible.map { $0.isNull ? "none" : NSStringFromRect($0) } ?? "none")")
        return frame
    }

    func paintsStill() -> Bool {
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        for y in stride(from: 8, to: bitmap.pixelsHigh, by: 24) {
            for x in stride(from: 8, to: bitmap.pixelsWide, by: 24) {
                if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                   c.redComponent < 0.25 && c.greenComponent > 0.72 && c.blueComponent > 0.33 && c.blueComponent < 0.62 {
                    return true
                }
            }
        }
        return false
    }
}

private final class WatchTakeoverWire: URLProtocol {
    struct State {
        var asks: [OCValue] = []
        var paths: [String] = []
    }
    static let contents = Mutex(State())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let method = url.lastPathComponent
        let authorization = "Basic " + Data("opencode:fixture-only".utf8).base64EncodedString()
        guard request.value(forHTTPHeaderField: "Authorization") == authorization else {
            client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired))
            return
        }
        let body: OCValue = switch method {
        case "asks": ["output": ["items": .array(Self.contents.withLock { $0.asks })]]
        case "watch", "take", "desktop": ["output": ["token": "0123456789abcdef0123456789abcdef", "heldUntil": 4_000_000_000_000]]
        case "release": ["output": ["released": true]]
        case "status": ["output": ["running": true, "desktop": true]]
        case "ses_fixture_still": ["data": ["id": "ses_fixture_still", "title": "Watch fixture still", "location": ["directory": "/watch-takeover-fixture"]]]
        case "ses_fixture_shared": ["data": ["id": "ses_fixture_shared", "title": "Watch fixture shared", "location": ["directory": "/watch-takeover-fixture"]]]
        default: ["data": []]
        }
        if url.path.hasPrefix("/api/rpc/") || method == "interrupt" || method == "prompt" {
            Self.contents.withLock { $0.paths.append(method) }
        }
        guard let data = try? JSONEncoder().encode(body),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
