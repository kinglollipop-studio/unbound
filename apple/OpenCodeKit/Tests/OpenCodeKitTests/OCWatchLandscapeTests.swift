#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

/// Uses the production workbench and its Watch window. At this landscape size a side
/// status area and the expanded channel list both take room, as on an unfolded iPhone.
@Test @MainActor func watchSkipsAnUnavailableStudioInAnUnfoldedChat() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [WatchLandscapeServer.self]
    let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:1")), token: "fixture-only",
                        transport: URLSession(configuration: configuration))
    let profile = "watch-landscape-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: profile))
    defaults.set(1.0, forKey: "unbound.watch.place.x")
    defaults.set(0.0, forKey: "unbound.watch.place.y")
    let workspace = OCWorkspace(api: api, profile: profile)
    let chat = try OCSession(raw: ["id": "ses_watch_landscape", "title": "Example chat",
                                   "location": ["directory": "/fixture"]])
    let sibling = try OCSession(raw: ["id": "ses_watch_sidebar", "title": "Another channel",
                                      "location": ["directory": "/fixture"]])
    let tasks = try (1...8).map { number in
        try OCSession(raw: ["id": .string("ses_landscape_task_\(number)"), "parentID": .string(chat.id),
                            "title": .string("Check \(number)"), "location": ["directory": "/fixture"]])
    }
    workspace.sessions = [chat, sibling]
    workspace.select(chat)
    workspace.isOnline = true
    await workspace.refresh()
    try #require(workspace.isOnline && workspace.sidebarSessions?.contains(where: { $0.id == sibling.id }) == true,
                 "The isolated sidebar inventory must be loaded before capture.")
    workspace.taskDirectory = OCTaskDirectory(sessions: [chat, sibling] + tasks, active: Set(tasks.map(\.id)))
    let thread = try #require(workspace.thread)
    thread.rows = [try OCMessage(raw: ["id": "msg_fixture", "type": "user", "text": "Could you check both screens?"])]
    thread.loaded = true
    thread.connected = true
    thread.active = [chat.id]
    let app = OpenCodeApplication()
    app.workspace = workspace
    app.tab = .chat

    // Duo LCD-1 in landscape: 2853 × 2007 pixels at 3×.
    let size = CGSize(width: 951, height: 669)
    let palette = DuetPalette.resolved(for: .dark, theme: .unbound)
    let host = NSHostingView(rootView: OCWorkbench(app: app, workspace: workspace)
        .safeAreaInset(edge: .trailing, spacing: 0) { Color.clear.frame(width: 72) }
        .frame(width: size.width, height: size.height)
        .background(palette.background)
        .defaultAppStorage(defaults)
        .environment(\.duetPalette, palette)
        .environment(\.scenePhase, .active)
        .environment(\.accessibilityEnabled, true)
        .environment(\.ocWatchAssistiveControls, true)
        .preferredColorScheme(.dark))
    let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -6000, y: 0), size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.ignoresMouseEvents = true
    window.contentView = host
    host.wantsLayer = true
    let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
    window.orderFrontRegardless()
    defer {
        window.contentView = nil
        window.close()
        _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface")
        workspace.deactivate()
        OCLaunchSnapshot.remove(profile: profile)
        UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
        defaults.removePersistentDomain(forName: profile)
    }
    try #require(NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) } && !window.isKeyWindow,
                 "The fixture must remain offscreen and take no focus.")

    func find(_ id: String) -> AnyObject? {
        func match(_ value: Any, _ depth: Int) -> AnyObject? {
            guard depth < 40 else { return nil }
            let element = value as AnyObject
            if element.accessibilityIdentifier?() == id { return element }
            return ((element.accessibilityChildren?() ?? nil) ?? []).lazy.compactMap { match($0, depth + 1) }.first
        }
        return match(window, 0) ?? match(host, 0)
    }

    func wait(for timeout: Duration = .seconds(7), _ predicate: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        repeat {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if predicate() { return true }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return false
    }

    func send(_ session: String, _ tool: String, _ stage: String, _ values: [String: OCValue]) {
        let base: [String: OCValue] = ["sessionID": .string(session), "assistantMessageID": "msg_watch", "id": .string(tool)]
        workspace.watch.accept("session.tool." + stage, .object(base.merging(values) { $1 }))
    }

    func call(_ session: String, _ name: String, tool: String = "watch_tool", picture: String? = nil) {
        send(session, tool, "input.started", ["name": .string(name)])
        send(session, tool, "called", ["input": [:]])
        if let picture {
            send(session, tool, "success", ["content": [["type": "file", "mime": "image/png", "uri": .string(picture)]]])
        }
    }

    func picture(_ color: NSColor) throws -> String {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 120, pixelsHigh: 75,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        for x in 0..<120 { for y in 0..<75 { rep.setColor(color, atX: x, y: y) } }
        return "data:image/png;base64," + (try #require(rep.representation(using: .png, properties: [:]))).base64EncodedString()
    }

    let protected = ["conversation.project", "conversation.composer", "sidebar.close", "chat.pin"]
    let ready = try await wait { protected.allSatisfy { find($0) != nil } }
    try #require(ready, "Missing hosted controls: \(protected.filter { find($0) == nil }).")
    let working = try #require(find("chat.pin")?.accessibilityLabel?())
    try #require(working.contains("8 working"), "Exactly eight synthetic tasks must be working.")
    call("ses_watch_first", "browse_screenshot",
         picture: try picture(NSColor(deviceRed: 0.26, green: 0.22, blue: 0.78, alpha: 1)))
    // The first picture must actually render before cycling can reproduce the placeholder.
    try #require(await wait { find("watch.open") != nil })
    call("ses_watch_studio", "mac-studio_see")
    let thirdPicture = try picture(NSColor(deviceRed: 0.10, green: 0.68, blue: 0.64, alpha: 1))
    call("ses_watch_third", "browse_screenshot", picture: thirdPicture)
    try #require(workspace.watch.log.uses.count == 3)
    try #require(workspace.watch.log["ses_watch_studio"]?.picture == nil)
    try #require(await wait { find("watch.next") != nil })
    let next = try #require(find("watch.next"))
    try #require(next.accessibilityPerformPress?() == true)
    func showsThirdPicture() -> Bool {
        guard let frame: CGRect = find("watch.open")?.accessibilityFrame?(),
              let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        let windowFrame = window.convertFromScreen(frame)
        let center = host.convert(CGPoint(x: windowFrame.midX, y: windowFrame.midY), from: nil)
        guard host.bounds.contains(center) else { return false }
        host.cacheDisplay(in: host.bounds, to: rep)
        let x = Int((center.x - host.bounds.minX) * CGFloat(rep.pixelsWide) / host.bounds.width)
        let y = Int((center.y - host.bounds.minY) * CGFloat(rep.pixelsHigh) / host.bounds.height)
        guard let ink = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
        return ink.redComponent < 0.35 && ink.greenComponent > 0.5 && ink.blueComponent > 0.45
    }

    // Give the unavailable live source time to fail without ever presenting it as
    // a sheet or replacing the window with an empty surface.
    var stayedVisible = true
    try #require(await wait(for: .seconds(12)) {
        stayedVisible = stayedVisible && find("watch.open") != nil && find("watch.show") == nil
            && workspace.watch.opened == nil
        return showsThirdPicture()
    }, "Next must silently skip the unavailable Studio source and show the third source's real pixels.")
    #expect(stayedVisible, "Cycling kept the floating window visible without a tab or detail sheet.")

    func capture(_ path: String) throws {
        window.displayIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }
    if let path = ProcessInfo.processInfo.environment["OC_WATCH_LANDSCAPE_CAPTURE"] { try capture(path) }
    let selection = find("watch.choose")?.accessibilityLabel?() ?? ""
    try #require(!selection.isEmpty, "The test lost the roster before the picture could be checked.")
    #expect(!selection.contains("Studio screen"), "The unavailable Studio screen may not occupy the float.")
    #expect(selection.hasPrefix("2 screens open, "), "Only the two sources that have pictures belong to this counter: \(selection)")
    let windowFrame = try #require(find("watch.open")?.accessibilityFrame?())
    for id in protected {
        let control = try #require(find(id)?.accessibilityFrame?(), "Missing protected control \(id)")
        #expect(!windowFrame.intersects(control), "The Watch window covers \(id).")
    }
    // The real question's document grows. Watch becomes a tab, without
    // shrinking the scroll area to make room for either presentation.
    func scrollViews(_ view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }
    let transcript = try #require(scrollViews(host).filter { $0.frame.height > 170 }.max {
        $0.frame.width < $1.frame.width
    })
    let before = try #require(transcript.documentView?.frame.height)
    let viewport = window.convertToScreen(transcript.convert(transcript.bounds, to: nil))
    thread.forms = [[
        "id": "form_watch_fixture", "sessionID": .string(chat.id),
        "title": "Questions", "metadata": ["kind": "question"], "state": ["status": "pending"],
        "fields": [["key": "screen", "type": "string", "title": "Watch layout",
                    "description": "Which screen should we review?", "required": true,
                    "options": [["value": "first", "label": "First screen"], ["value": "third", "label": "Third screen"]]]],
    ]]
    try #require(await wait {
        (transcript.documentView?.frame.height ?? 0) > before + 80
            && find("watch.open") == nil && find("watch.show") != nil
    }, "The pending question should temporarily tuck the picture.")
    #expect(window.convertToScreen(transcript.convert(transcript.bounds, to: nil)) == viewport)
    #expect(!defaults.bool(forKey: "unbound.watch.putAway"), "Temporary tuck must not change the owner's dock choice.")
    if let path = ProcessInfo.processInfo.environment["OC_WATCH_LANDSCAPE_QUESTION_CAPTURE"] { try capture(path) }
    thread.forms = []
    try #require(await wait { find("watch.open") != nil && find("watch.show") == nil },
                 "The picture must return without tapping when the question is gone.")

    let hide = try #require(find("watch.hide"))
    try #require(hide.accessibilityPerformPress?() == true)
    try #require(await wait { find("watch.open") == nil && find("watch.show") != nil })
    workspace.watch.accept("session.execution.succeeded", ["sessionID": "ses_watch_third"])
    call("ses_watch_third", "browse_screenshot", tool: "watch_new")
    try await Task.sleep(for: .milliseconds(400))
    #expect(find("watch.open") == nil, "An old picture cannot reopen the window while the new use has none.")
    send("ses_watch_third", "watch_new", "success", ["content": [
        ["type": "file", "mime": "image/png", "uri": .string(thirdPicture)],
    ]])
    try #require(await wait { find("watch.show") != nil && find("watch.open") == nil })
    let tab = try #require(find("watch.show"))
    try #require(tab.accessibilityPerformPress?() == true)
    try #require(await wait { find("watch.open") != nil && find("watch.show") == nil })
}

private final class WatchLandscapeServer: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "127.0.0.1" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let stream = url.path == "/api/event"
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": stream ? "text/event-stream" : "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if stream {
            let connected = #"data: {"id":"evt_fixture","type":"server.connected","data":{"stream":"fixture"}}"#
            client?.urlProtocol(self, didLoad: Data((connected + "\n\n").utf8))
            return
        }
        let chat = #"{"id":"ses_watch_landscape","title":"Example chat","location":{"directory":"/fixture"},"metadata":{"unbound.sidebar":{"icon":"number","color":"blue"}}}"#
        let sibling = #"{"id":"ses_watch_sidebar","title":"Another channel","location":{"directory":"/fixture"},"metadata":{"unbound.sidebar":{"icon":"bubble.left","color":"green","order":1}}}"#
        let tasks = (1...8).map { number in
            #"{"id":"ses_landscape_task_\#(number)","parentID":"ses_watch_landscape","title":"Check \#(number)","location":{"directory":"/fixture"}}"#
        }
        let active = (["ses_watch_landscape", "ses_watch_studio", "ses_watch_first", "ses_watch_third"]
            + (1...8).map { "ses_landscape_task_\($0)" }).map { #""\#($0)":{"status":"running"}"# }.joined(separator: ",")
        let body = switch url.path {
        case "/api/session/active": #"{"data":{\#(active)}}"#
        case "/api/session": #"{"data":[\#(([chat, sibling] + tasks).joined(separator: ","))]}"#
        case "/api/session/ses_watch_landscape": #"{"data":\#(chat)}"#
        case "/api/session/ses_watch_sidebar": #"{"data":\#(sibling)}"#
        case "/api/session/ses_watch_landscape/message":
            #"{"data":[{"id":"msg_fixture","type":"user","text":"Could you check both screens?"}]}"#
        case "/api/session/ses_watch_first": #"{"data":{"id":"ses_watch_first","title":"First picture","location":{"directory":"/fixture"}}}"#
        case "/api/session/ses_watch_third": #"{"data":{"id":"ses_watch_third","title":"Third picture","location":{"directory":"/fixture"}}}"#
        case "/api/session/ses_watch_studio": #"{"data":{"id":"ses_watch_studio","title":"Studio activity","location":{"directory":"/fixture"}}}"#
        case "/api/location": #"{"directory":"/fixture"}"#
        case "/api/rpc/unbound.server-chrome/mac": #"{"output":{"token":null,"name":"Mac Studio"}}"#
        default: #"{"data":[]}"#
        }
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
