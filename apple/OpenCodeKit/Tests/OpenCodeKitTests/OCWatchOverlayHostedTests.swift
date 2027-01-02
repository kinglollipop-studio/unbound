#if os(macOS)
import AppKit
import Observation
import SwiftUI
import Synchronization
import Testing
@testable import OpenCodeKit

@MainActor @Suite(.serialized)
struct OCWatchOverlayHostedTests {
    @Test func aSlowScreenshotCanFinishAfterItsTurnLeavesTheRoster() async throws {
        let fixture = try await WatchOverlayFixture(.compact, .dark)
        defer { fixture.close() }
        defer { WatchOverlayServer.deliverMedia() }
        fixture.defaults.set(true, forKey: "unbound.watch.putAway")
        try fixture.seedScreenshot(waitForMedia: true)
        try #require(try await fixture.wait { WatchOverlayServer.media.withLock { $0?.requested == true } })
        let session = fixture.thread.id
        fixture.workspace.watch.accept("session.execution.succeeded", ["sessionID": .string(session)],
                                       now: .now.addingTimeInterval(-5))
        try #require(try await fixture.wait { fixture.workspace.watch.log[session] == nil })
        #expect(fixture.frame("watch.show") == nil, "Not before the attachment has real pixels.")
        WatchOverlayServer.deliverMedia()
        try #require(try await fixture.wait { fixture.frame("watch.show") != nil },
                     "The still can finish loading within the hold even if the tool row expired.")
        let tab = try #require(fixture.element("watch.show"))
        try #require(tab.accessibilityPerformPress?() == true)
        #expect(try await fixture.wait { fixture.paintsReplacement() })
    }

    @Test(arguments: [true, false])
    func aNewScreenshotDoesNotBlankTheOpenViewerWhileTyping(_ valid: Bool) async throws {
        let fixture = try await WatchOverlayFixture(.compact, .dark)
        defer { fixture.close() }
        defer { WatchOverlayServer.deliverMedia() }
        try fixture.seedScreenshot()
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil })
        fixture.keyboard(true, height: 600)
        let short = try #require(fixture.frame("conversation.composer"))
        fixture.thread.composer.text = String(repeating: "Check the updated screen before replying. ", count: 4)
        try #require(try await fixture.wait {
            (fixture.frame("conversation.composer")?.height ?? 0) > short.height && fixture.frame("watch.open") != nil
        }, "Watch must still fit after the draft wraps.")
        try await fixture.settle()
        let wrapped = try #require(fixture.frame("watch.open"))
        try fixture.appendReply()
        try fixture.seedScreenshot(waitForMedia: true, valid: valid)
        try #require(try await fixture.wait { WatchOverlayServer.media.withLock { $0?.requested == true } },
                     "The replacement must be requested but not yet delivered.")
        #expect(fixture.frame("watch.open") != nil && fixture.frame("watch.show") == nil,
                "Keep showing the current screenshot until its replacement decodes.")
        fixture.thread.composer.text = "Check"
        WatchOverlayServer.deliverMedia()
        if valid { try #require(try await fixture.wait { fixture.paintsReplacement() }) }
        try await fixture.settle()
        let shortened = try #require(fixture.frame("watch.open"))
        #expect(abs(shortened.midY - wrapped.midY) < 2, "Don't jump when the draft gets shorter.")
        try fixture.checkControls(docked: false)
    }

    @Test(arguments: WatchTypingViewport.allCases)
    func watchStaysTuckedThroughTheKeyboardSession(_ viewport: WatchTypingViewport) async throws {
        let fixture = try await WatchOverlayFixture(viewport.wide ? .docked : .compact, .dark, size: viewport.size)
        defer { fixture.close() }
        try fixture.seedScreenshot()
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil })

        // AppKit hosts the real composer and Watch, but models the iOS keyboard
        // through the available workbench height instead of bringing up a keyboard.
        fixture.keyboard(true, height: 350)
        try #require(try await fixture.wait { fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil })
        let short = try #require(fixture.frame("conversation.composer"))
        fixture.thread.composer.text = String(repeating: "Check the current screen and reply here. ", count: 28)
        try #require(try await fixture.wait { (fixture.frame("conversation.composer")?.height ?? 0) > short.height })
        try fixture.checkControls(docked: viewport.wide)

        // Give room back for the same keyboard session while the user deletes
        // wrapped lines and another reply and picture arrive.
        let tucked = try await fixture.staysTucked {
            fixture.resize(height: viewport.size.height)
            fixture.thread.composer.text = "Check"
            try fixture.appendReply()
            try fixture.seedScreenshot()
        }
        #expect(tucked,
                "More room and incoming content must not pull Watch back out while typing.")
        try fixture.checkControls(docked: viewport.wide)

        fixture.keyboard(false, height: viewport.size.height)
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil && fixture.frame("watch.show") == nil })
        try fixture.checkControls(docked: viewport.wide)
    }

    @Test(arguments: WatchTypingViewport.allCases, WatchKeyboardRoomChange.allCases)
    func watchLeavesAStaleKeyboardTuckWhenTheRoomChanges(_ viewport: WatchTypingViewport,
                                                         _ change: WatchKeyboardRoomChange) async throws {
        let fixture = try await WatchOverlayFixture(viewport.wide ? .docked : .compact, .dark, size: viewport.size)
        defer { fixture.close() }
        try fixture.seedScreenshot()
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil })

        fixture.keyboard(true, height: 350)
        try #require(try await fixture.wait { fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil })

        // Folding, rotating or enlarging the window leaves the keyboard up but
        // gives Watch a new room. The old tuck and held height must not carry over.
        fixture.resize(to: change.size(from: viewport.size))
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil && fixture.frame("watch.show") == nil },
                     "A \(change.rawValue) room must not inherit the previous keyboard tuck.")
        try await fixture.settle()
        try fixture.checkControls(docked: viewport.wide)
    }

    @Test(arguments: WatchOverlayViewport.allCases, WatchOverlayAppearance.allCases)
    func watchDoesNotMoveTheTranscript(_ viewport: WatchOverlayViewport, _ appearance: WatchOverlayAppearance) async throws {
        let fixture = try await WatchOverlayFixture(viewport, appearance)
        defer { fixture.close() }

        try await fixture.settle()
        let absent = try fixture.transcriptGeometry()
        let initialOffset = try fixture.scrollOffset()
        try fixture.capture("absent")
        #expect(fixture.frame("watch.open") == nil && fixture.frame("watch.show") == nil)

        try fixture.seedScreenshot()
        let shown = viewport == .sideways ? "watch.show" : "watch.open"
        let didShow = try await fixture.wait { fixture.frame(shown) != nil }
        #expect(didShow, "Expected \(shown) at \(viewport) with a real picture.")
        try await fixture.settle()
        try fixture.capture("watch")
        let showing = try fixture.transcriptGeometry()
        let showingOffset = try fixture.scrollOffset()
        #expect(showing == absent, "Watch changed the real transcript frame or clip viewport.")
        #expect(showingOffset == initialOffset, "Opening Watch moved the transcript's reading position.")
        if viewport == .sideways { #expect(fixture.frame("watch.open") == nil) }
        try fixture.checkControls(docked: viewport == .docked)

        // The sideways case has no X in its automatic tab; show that increasing
        // the available height brings the float and its X back without a tap.
        if viewport == .sideways {
            fixture.resize(height: 678)
            let restored = try await fixture.wait { fixture.frame("watch.open") != nil }
            #expect(restored, "The height-constrained tab must recover to a picture.")
        }
        if let hide = fixture.element("watch.hide") {
            try #require(hide.accessibilityPerformPress?() == true)
            try #require(try await fixture.wait {
                fixture.frame("watch.open") == nil && fixture.frame("watch.show") != nil
            })
        } else {
            Issue.record("Missing the visible Watch dismissal control.")
        }
        if viewport == .sideways { fixture.resize(height: viewport.size.height) }
        try await fixture.settle()
        try fixture.capture("dismissed")
        let dismissed = try fixture.transcriptGeometry()
        #expect(dismissed == absent, "The X must leave the transcript where it was before Watch.")
        if viewport != .sideways {
            #expect(try fixture.scrollOffset() == initialOffset, "The X moved the transcript's reading position.")
        }
    }

    @Test(arguments: WatchOverlayAppearance.allCases)
    func heightAndQuestionTuckAutomaticallyWithoutChangingManualTuck(_ appearance: WatchOverlayAppearance) async throws {
        let fixture = try await WatchOverlayFixture(.compact, appearance)
        defer { fixture.close() }
        try await fixture.settle()
        let roomy = try fixture.transcriptGeometry()

        // An AppKit host cannot show the iOS keyboard. Give the same workbench
        // only the post-keyboard height and keep its actual composer mounted.
        fixture.resize(height: 390)
        try await fixture.settle()
        let keyboard = try fixture.transcriptGeometry()
        #expect(keyboard != roomy)
        try fixture.seedScreenshot()
        #expect(try await fixture.wait { fixture.frame("watch.show") != nil })
        try await fixture.settle()
        try fixture.capture("keyboard-watch")
        #expect(fixture.frame("watch.open") == nil)
        #expect(try fixture.transcriptGeometry() == keyboard)
        try fixture.checkControls(docked: false)
        let tucked = try #require(fixture.element("watch.show"))
        try #require(tucked.accessibilityPerformPress?() == true)
        try await fixture.settle()
        #expect(fixture.workspace.watch.opened == nil, "The edge arrow never opens a sheet in a crowded chat.")
        #expect(fixture.frame("watch.open") == nil, "Keep the picture clear of the composer until there's room.")

        fixture.resize(height: 678)
        #expect(try await fixture.wait { fixture.frame("watch.open") != nil && fixture.frame("watch.show") == nil })
        try await fixture.settle()
        #expect(try fixture.transcriptGeometry() == roomy)

        let document = try fixture.documentHeight()
        fixture.questionPending(true)
        // AppKit may omit the SwiftUI question's accessibility children when
        // offscreen, but its real scroll document still grows for the form.
        try #require(try await fixture.wait { (try? fixture.documentHeight()) ?? 0 > document + 80 },
                     "The fixture must mount a real pending question in the transcript.")
        #expect(try await fixture.wait { fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil })
        try await fixture.settle()
        try fixture.capture("question-watch")
        #expect(try fixture.transcriptGeometry() == roomy)
        try fixture.checkControls(docked: false, question: true)
        let waiting = try #require(fixture.element("watch.show"))
        try #require(waiting.accessibilityPerformPress?() == true)
        try await fixture.settle()
        #expect(fixture.workspace.watch.opened == nil && fixture.frame("watch.open") == nil,
                "A queued picture must not cover or dismiss the pending question.")
        fixture.questionPending(false)
        #expect(try await fixture.wait { fixture.frame("watch.open") != nil && fixture.frame("watch.show") == nil })

        try await fixture.verifyManualTuck()
    }
}

private enum WatchKeyboardRoomChange: String, CaseIterable, Sendable {
    case folded, enlarged

    /// A width change stands for a fold or rotation; a height change stands
    /// for a window enlargement. Both leave the keyboard visible.
    func size(from size: CGSize) -> CGSize {
        switch self {
        case .folded: CGSize(width: size.width + 220, height: size.height)
        case .enlarged: CGSize(width: size.width, height: size.height + 120)
        }
    }
}

enum WatchTypingViewport: String, CaseIterable, Sendable {
    case portrait, sideways, duo, pad

    var wide: Bool { self == .duo || self == .pad }
    var size: CGSize {
        switch self {
        case .portrait: CGSize(width: 466, height: 678)
        // This Mac host keeps its larger preview rather than selecting the
        // compact iPhone size from UIKit, so give the horizontal view room to start open.
        case .sideways: CGSize(width: 844, height: 450)
        case .duo: CGSize(width: 951, height: 669)
        case .pad: CGSize(width: 1194, height: 834)
        }
    }
}

@MainActor @Observable private final class WatchOverlayKeyboard {
    var visible = false
}

private struct WatchOverlayKeyboardHost: ViewModifier {
    let keyboard: WatchOverlayKeyboard

    func body(content: Content) -> some View {
        content.environment(\.ocWatchKeyboardVisible, keyboard.visible)
    }
}

enum WatchOverlayViewport: String, CaseIterable, Sendable {
    case compact, docked, sideways

    var size: CGSize {
        switch self {
        case .compact: CGSize(width: 466, height: 678)
        case .docked: CGSize(width: 951, height: 669)
        case .sideways: CGSize(width: 669, height: 330)
        }
    }

    var gutter: CGFloat { self == .compact ? 0 : 72 }
}

enum WatchOverlayAppearance: String, CaseIterable, Sendable {
    case light, dark
    var scheme: ColorScheme { self == .dark ? .dark : .light }
}

@MainActor
private final class WatchOverlayFixture {
    let viewport: WatchOverlayViewport
    let appearance: WatchOverlayAppearance
    let workspace: OCWorkspace
    let thread: OCThread
    let profile: String
    let defaults: UserDefaults
    let host: NSHostingView<AnyView>
    let window: NSWindow
    private let keyboardState = WatchOverlayKeyboard()
    private let application = NSApplication.shared
    private let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    private var screenshot = 0

    init(_ viewport: WatchOverlayViewport, _ appearance: WatchOverlayAppearance, size: CGSize? = nil) async throws {
        self.viewport = viewport
        self.appearance = appearance
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WatchOverlayServer.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://127.0.0.252:1")), token: "fixture-only",
                            transport: URLSession(configuration: configuration))
        profile = "watch-overlay-" + UUID().uuidString
        defaults = try #require(UserDefaults(suiteName: profile))
        defaults.set(1.0, forKey: "unbound.watch.place.x")
        defaults.set(1.0, forKey: "unbound.watch.place.y")
        workspace = OCWorkspace(api: api, profile: profile)
        let chat = try OCSession(raw: WatchOverlayServer.chat)
        let sibling = try OCSession(raw: WatchOverlayServer.sidebar)
        workspace.sessions = [chat, sibling]
        workspace.select(chat)
        workspace.isOnline = true
        await workspace.refresh()
        thread = try #require(workspace.thread)
        thread.rows = try WatchOverlayServer.messages.map { try OCMessage(raw: $0) }
        thread.loaded = true
        thread.connected = true
        thread.active = [chat.id]
        let task = try OCSession(raw: WatchOverlayServer.task)
        workspace.taskDirectory = OCTaskDirectory(sessions: [chat, sibling, task], active: [task.id])

        let app = OpenCodeApplication()
        app.workspace = workspace
        app.tab = .chat
        let palette = DuetPalette.resolved(for: appearance.scheme, theme: .unbound)
        let size = size ?? viewport.size
        host = NSHostingView(rootView: AnyView(OCWorkbench(app: app, workspace: workspace)
            .modifier(WatchOverlayKeyboardHost(keyboard: keyboardState))
            .safeAreaInset(edge: .trailing, spacing: 0) { Color.clear.frame(width: viewport.gutter) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.background)
            .defaultAppStorage(defaults)
            .environment(\.duetPalette, palette)
            .environment(\.colorScheme, appearance.scheme)
            .environment(\.scenePhase, .active)
            .environment(\.accessibilityEnabled, true)
            .environment(\.ocWatchAssistiveControls, true)
            .preferredColorScheme(appearance.scheme)))
        window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -6_000, y: 0), size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.appearance = NSAppearance(named: appearance == .dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setContentSize(size)
        host.wantsLayer = true
        _ = application.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        window.orderFrontRegardless()
        do {
            try #require(!application.isActive && !window.isKeyWindow)
            try #require(NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) })
            try #require(try await wait {
                self.host.bounds.size == size && self.frame("conversation.project") != nil
                    && self.frame("conversation.composer") != nil && self.longDocument != nil
            }, "Require real transcript content and controls before measuring geometry.")
            if viewport == .docked {
                try #require(try await wait { self.frame("sidebar.close") != nil },
                             "The wide case must show its actual docked channels.")
            }
        } catch {
            close()
            throw error
        }
    }

    func close() {
        window.contentView = nil
        window.close()
        _ = application.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface")
        workspace.deactivate()
        OCLaunchSnapshot.remove(profile: profile)
        UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
        defaults.removePersistentDomain(forName: profile)
    }

    func resize(height: CGFloat) {
        window.setContentSize(CGSize(width: host.bounds.width, height: height))
        layout()
    }

    func resize(to size: CGSize) {
        window.setContentSize(size)
        layout()
    }

    func keyboard(_ visible: Bool, height: CGFloat) {
        keyboardState.visible = visible
        resize(height: height)
    }

    func appendReply() throws {
        thread.rows.append(try OCMessage(raw: ["id": "msg_overlay_incoming", "type": "assistant",
                                               "text": "The screen is still available."]))
    }

    func element(_ id: String) -> AnyObject? {
        func find(in value: Any, depth: Int) -> AnyObject? {
            guard depth < 40 else { return nil }
            let item = value as AnyObject
            if item.accessibilityIdentifier?() == id { return item }
            return ((item.accessibilityChildren?() ?? nil) ?? []).lazy.compactMap { find(in: $0, depth: depth + 1) }.first
        }
        return find(in: window, depth: 0) ?? find(in: host, depth: 0)
    }

    func frame(_ id: String) -> CGRect? {
        guard let bounds: CGRect = element(id)?.accessibilityFrame?(), !bounds.isEmpty else { return nil }
        return window.convertFromScreen(bounds)
    }

    func checkControls(docked: Bool, question: Bool = false) throws {
        var controls = ["conversation.project", "conversation.composer"]
        if !question { controls.append("chat.pin") } // A pending inline request replaces the working pill.
        if docked { controls.append("sidebar.close") }
        let watch = frame("watch.window") ?? frame("watch.open") ?? frame("watch.show")
        for id in controls {
            let control = try #require(frame(id), "Missing protected control \(id).")
            if let watch { #expect(!watch.intersects(control), "Watch intersects \(id): \(watch), \(control).") }
        }
        if let question = frame("opencode.form"), let watch {
            #expect(!watch.intersects(question), "Watch intersects the pending question: \(watch), \(question).")
        }
        if let latest = frame("conversation.latest"), let watch {
            #expect(!watch.intersects(latest), "Watch intersects Latest.")
        }
    }

    struct TranscriptGeometry: Equatable {
        let scrollFrame: CGRect
        let clipViewport: CGRect
    }

    private var longDocument: NSScrollView? {
        func scrollViews(in view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        return scrollViews(in: host).filter { ($0.documentView?.frame.height ?? 0) > 700 }.max { $0.frame.width < $1.frame.width }
    }

    /// Don't wait for this one: a failed `#require` counts even when its error is dropped.
    private func transcript() throws -> NSScrollView {
        try #require(longDocument, "Use the scroll view with the long message document, not the composer or sidebar.")
    }

    func documentHeight() throws -> CGFloat { try #require(transcript().documentView?.frame.height) }

    func scrollOffset() throws -> CGPoint { try transcript().contentView.bounds.origin }

    func transcriptGeometry() throws -> TranscriptGeometry {
        let scroll = try transcript()
        let frame = scroll.convert(scroll.bounds, to: nil)
        let clip = scroll.contentView.convert(scroll.contentView.bounds, to: nil)
        try #require(frame.height > 60 && clip.height > 60 && frame.width > 200)
        return TranscriptGeometry(scrollFrame: frame, clipViewport: clip)
    }

    func seedScreenshot(waitForMedia: Bool = false, valid: Bool = true) throws {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 240, pixelsHigh: 150,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let paper = NSColor(deviceRed: 0.88, green: 0.93, blue: 0.91, alpha: 1)
        let banner = NSColor(deviceRed: 0.17, green: 0.35, blue: 0.32, alpha: 1)
        let line = NSColor(deviceRed: 0.38, green: 0.58, blue: 0.52, alpha: 1)
        let replacement = NSColor(deviceRed: 0, green: 1, blue: 0, alpha: 1)
        for y in 0..<150 {
            for x in 0..<240 {
                let row = (y - 51) / 20
                let ruled = y >= 51 && row < 4 && (y - 51) % 20 < 5 && x > 35 && x < 203 - row * 13
                rep.setColor(waitForMedia ? replacement : y < 26 ? banner : ruled ? line : paper, atX: x, y: y)
            }
        }
        let png = try #require(rep.representation(using: .png, properties: [:]))
        if waitForMedia { WatchOverlayServer.media.withLock { $0 = .init(bytes: valid ? png : Data([0])) } }
        let uri = waitForMedia ? "media:" + WatchOverlayServer.mediaID : "data:image/png;base64," + png.base64EncodedString()
        screenshot += 1
        let event: [String: OCValue] = ["sessionID": .string(thread.id), "assistantMessageID": "msg_overlay_run",
                                        "id": .string("tool_overlay_screenshot_\(screenshot)")]
        workspace.watch.accept("session.tool.input.started", .object(event.merging(["name": "browse_screenshot"]) { $1 }))
        workspace.watch.accept("session.tool.called", .object(event.merging(["input": [:]]) { $1 }))
        workspace.watch.accept("session.tool.success", .object(event.merging(["content": [[
            "type": "file", "mime": "image/png", "uri": .string(uri),
        ]]]) { $1 }))
    }

    func paintsReplacement() -> Bool {
        guard let picture = frame("watch.open"),
              let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: rep)
        let point = host.convert(CGPoint(x: picture.midX, y: picture.midY), from: nil)
        guard host.bounds.contains(point) else { return false }
        let x = Int(point.x * CGFloat(rep.pixelsWide) / host.bounds.width)
        let y = Int(point.y * CGFloat(rep.pixelsHigh) / host.bounds.height)
        guard let ink = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
        return ink.greenComponent > 0.7 && ink.greenComponent - max(ink.redComponent, ink.blueComponent) > 0.45
    }

    func questionPending(_ pending: Bool) {
        thread.forms = pending ? [[
            "id": "form_overlay_review", "sessionID": .string(thread.id), "title": "Questions",
            "metadata": ["kind": "question"], "state": ["status": "pending"],
            "fields": [["key": "scope", "type": "string", "title": "Release scope",
                        "description": "Which layout should the review cover?", "required": true,
                        "options": [["value": "compact", "label": "Compact only"], ["value": "both", "label": "Both layouts"]]]],
        ]] : []
    }

    func verifyManualTuck() async throws {
        guard frame("watch.open") != nil else { return }
        defaults.set(true, forKey: "unbound.watch.putAway")
        #expect(try await wait { self.frame("watch.show") != nil && self.frame("watch.open") == nil })
        resize(height: 390)
        try await settle()
        resize(height: 678)
        try await settle()
        #expect(defaults.bool(forKey: "unbound.watch.putAway") && frame("watch.show") != nil && frame("watch.open") == nil,
                "Room returning is not permission to undo a manual tuck.")
    }

    private func layout() {
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    func wait(_ predicate: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            layout()
            if predicate() { return true }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return false
    }

    func settle() async throws {
        // Give layout preferences and the native clip view time to settle after
        // SwiftUI changes its accessibility state.
        try await Task.sleep(for: .milliseconds(320))
        layout()
    }

    func staysTucked(after change: () throws -> Void) async throws -> Bool {
        try change()
        let deadline = ContinuousClock.now + .milliseconds(360)
        repeat {
            layout()
            if frame("watch.open") != nil { return false }
            try await Task.sleep(for: .milliseconds(16))
        } while ContinuousClock.now < deadline
        return frame("watch.show") != nil
    }

    func capture(_ state: String) throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["OC_WATCH_OVERLAY_CAPTURE"] else { return }
        let prefix = env["OC_WATCH_OVERLAY_VARIANT"] ?? "watch-overlay"
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let destination = url.appendingPathComponent("\(prefix)-\(viewport.rawValue)-\(appearance.rawValue)-\(state).png")
        // The hosted native raster skips the middle of SwiftUI's AppKit scroll
        // view. Capture its actual visible document separately and put it behind
        // the unmodified chrome, so Watch, the header and composer still occlude it.
        let scroll = try transcript()
        let document = try #require(scroll.documentView)
        let visible = scroll.documentVisibleRect
        let doc = try #require(document.bitmapImageRepForCachingDisplay(in: visible))
        document.cacheDisplay(in: visible, to: doc)
        let workbench = NSImage(size: host.bounds.size)
        workbench.addRepresentation(rep)
        var clip = host.convert(scroll.contentView.bounds, from: scroll.contentView)
        if host.isFlipped { clip.origin.y = host.bounds.height - clip.maxY }
        let transcript = NSImage(size: clip.size)
        transcript.addRepresentation(doc)
        let canvas = host.bounds
        let viewportFrame = clip
        let palette = DuetPalette.resolved(for: appearance.scheme, theme: .unbound)
        let backdropColor = NSColor(palette.background)
        let image = NSImage(size: canvas.size, flipped: false) { _ in
            backdropColor.setFill()
            NSBezierPath(rect: canvas).fill()
            transcript.draw(in: viewportFrame)
            workbench.draw(in: canvas)
            return true
        }
        let composite = try #require(image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) })
        try #require(composite.representation(using: .png, properties: [:])).write(to: destination)
        // The original header material is slightly translucent; sample it
        // rather than the opaque fill we supplied behind the native layers.
        let backdrop = try #require(rep.colorAt(x: rep.pixelsWide / 2, y: 12)?.usingColorSpace(.deviceRGB))
        let luma = (backdrop.redComponent + backdrop.greenComponent + backdrop.blueComponent) / 3
        #expect(backdrop.alphaComponent > 0.85 && (appearance == .dark ? luma < 0.25 : luma > 0.75),
                "The captured \(appearance) backdrop must actually render in that appearance: \(backdrop).")
    }
}

private final class WatchOverlayServer: URLProtocol {
    struct HeldMedia {
        let bytes: Data
        let release = DispatchSemaphore(value: 0)
        var requested = false
    }

    static let mediaID = String(repeating: "a", count: 64)
    static let media = Mutex<HeldMedia?>(nil)

    static func deliverMedia() {
        media.withLock {
            $0?.release.signal()
            $0 = nil
        }
    }
    static let chat: OCValue = ["id": "ses_watch_overlay", "title": "Release checklist",
        "location": ["directory": "/fixture"], "metadata": ["unbound.sidebar": ["icon": "checklist", "color": "blue"]]]
    static let sidebar: OCValue = ["id": "ses_watch_overlay_notes", "title": "QA notes",
        "location": ["directory": "/fixture"], "metadata": ["unbound.sidebar": ["icon": "note.text", "color": "green"]]]
    static let task: OCValue = ["id": "ses_watch_overlay_task", "parentID": "ses_watch_overlay",
        "title": "Compare the layouts", "location": ["directory": "/fixture"]]
    static let messages: [OCValue] = [
        ("Could you review the release checklist before we hand it to QA?",
         "I’ve grouped the checks into layout, accessibility, and recovery. The first pass will cover the conversation and the channel list."),
        ("Please keep the conversation visible while you check the screenshots.",
         "**Layout.** The compact version should keep the reply field reachable. On a wider display, the channel list should remain available beside the conversation.\n\nI’ll compare both widths with the same transcript."),
        ("What about the short sideways view?",
         "I’ll include it. I’ll check that there’s room to reply, and check the taller view again after restoring the window."),
        ("Also check light and dark before calling it ready.",
         "**Appearance.** I’ll use the same sample content in both themes so the background and the screenshot controls are easy to compare."),
        ("Leave the last few messages visible in the evidence, please.",
         "I have the fixture ready. I’ll compare the transcript before opening the picture, while it’s visible, and immediately after closing it."),
        ("Go ahead. Keep the rest of the release checklist unchanged.",
         "I’m checking the release preview now. The screenshots will show the same thread and composer in every case."),
    ].enumerated().flatMap { index, turn -> [OCValue] in
        [
            ["id": .string("msg_overlay_user_\(index)"), "type": "user", "text": .string(turn.0)],
            ["id": .string("msg_overlay_answer_\(index)"), "type": "assistant", "finish": "stop",
             "content": [["type": "text", "text": .string(turn.1)]]],
        ]
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "127.0.0.252" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/api/experimental/media/" + Self.mediaID,
           let held = Self.media.withLock({ media in
               media?.requested = true
               return media
           }) {
            guard held.release.wait(timeout: .now() + .seconds(5)) == .success,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "image/png"]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: held.bytes)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let stream = url.path == "/api/event"
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": stream ? "text/event-stream" : "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if stream {
            let connected = #"data: {"id":"evt_overlay","type":"server.connected","data":{"stream":"fixture"}}"#
            client?.urlProtocol(self, didLoad: Data((connected + "\n\n").utf8))
            return
        }
        let body: OCValue = switch url.path {
        case "/api/session/active": ["data": ["ses_watch_overlay": ["status": "running"]]]
        case "/api/session": ["data": [Self.chat, Self.sidebar, Self.task]]
        case "/api/session/ses_watch_overlay": ["data": Self.chat]
        case "/api/session/ses_watch_overlay_notes": ["data": Self.sidebar]
        case "/api/session/ses_watch_overlay_task": ["data": Self.task]
        case "/api/session/ses_watch_overlay/message": ["data": .array(Array(Self.messages.reversed()))]
        case "/api/location": ["directory": "/fixture"]
        default: ["data": []]
        }
        if let data = try? JSONEncoder().encode(body) { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
