#if os(macOS)
import AppKit
import SwiftUI
import Testing
import os
@testable import OpenCodeKit

@MainActor @Suite(.serialized)
struct OCProposalOpeningTests {
    @Test func replyProposalOpensAboveMessageBoxAndCollapsesInPlace() async throws {
        let stage = try await Stage(kind: .reply, size: CGSize(width: 430, height: 720))
        defer { stage.close() }
        try await verifyOpensAndCollapses(stage, row: "conversation.follow-up.task.0", needsReveal: true,
                                          name: "Reply task proposal")
    }

    @Test func briefSuggestionNearBottomOpensAboveMessageBoxAndCollapsesInPlace() async throws {
        let stage = try await Stage(kind: .brief, size: CGSize(width: 430, height: 720))
        defer { stage.close() }
        try await verifyOpensAndCollapses(stage, row: "conversation.brief.suggestion.0", needsReveal: true,
                                          name: "Brief suggestion")
    }

    @Test func briefSuggestionHighUpDoesNotScroll() async throws {
        let stage = try await Stage(kind: .briefHigh, size: CGSize(width: 500, height: 1_100))
        defer { stage.close() }
        try await verifyOpensAndCollapses(stage, row: "conversation.brief.suggestion.0", needsReveal: false,
                                          name: "High brief suggestion")
    }

    @Test func inlineDeckAtBottomOpensAboveMessageBoxAndCollapsesInPlace() async throws {
        let stage = try await Stage(kind: .deck, size: CGSize(width: 430, height: 720))
        defer { stage.close() }
        let row = "proactive.inline.review.review"
        try await verifyOpensAndCollapses(stage, row: row, needsReveal: true, name: "Inline suggestion deck")
    }

    @Test func scrolledAwayAndBackDoesNotRevealAnOpenCardAgain() async throws {
        let stage = try await Stage(kind: .reply, size: CGSize(width: 430, height: 720))
        defer { stage.close() }
        let row = "conversation.follow-up.task.0"
        _ = try await stage.waitForFrame(row, named: "Reply row")
        let before = try await stage.settle()
        try stage.press(row)
        _ = try await stage.waitForFrame("proposal.close", named: "Opened reply card")
        let opened = try await stage.settle()
        #expect(opened > before + 1)
        #expect(opened > 20)

        try stage.scroll(to: 0)
        let top = try await stage.settle()
        #expect(abs(top) <= 1, "Scrolling away should reach the top of the transcript.")

        let partial = opened - 60
        try stage.scroll(to: partial)
        let partialOrigin = try await stage.settle()
        #expect(abs(partialOrigin - partial) <= 1, "An open card must not pull the page while scrolling away.")

        let end = try stage.maxOrigin()
        try stage.scroll(to: opened)
        let back = try await stage.settle()
        #expect(abs(back - min(opened, end)) <= 1, "Returning to an open card must not move the page by itself: back \(back), opened \(opened), end \(end).")
    }

    @Test func returningToChatWithOpenCardKeepsItsLine() async throws {
        let line = OCReadingPlace(lines: [.init(row: "reply_3", offset: 0, height: 40)], width: 430)
        let reference = try await Stage(kind: .reply, size: CGSize(width: 430, height: 720), readingPlace: line)
        defer { reference.close() }
        let lineOrigin = try await reference.settle()

        let stage = try await Stage(kind: .reply, size: CGSize(width: 430, height: 720))
        defer { stage.close() }
        let row = "conversation.follow-up.task.0"
        _ = try await stage.waitForFrame(row, named: "Reply row")
        let before = try await stage.settle()
        try stage.press(row)
        _ = try await stage.waitForFrame("proposal.close", named: "Opened reply card")
        let opened = try await stage.settle()
        #expect(opened > before + 1)
        #expect(lineOrigin < opened - 100, "The saved line must sit well above the open card.")

        stage.thread.readingPlace = line
        try await stage.reload()
        let returned = try await stage.settle()
        #expect(abs(returned - lineOrigin) <= 2,
                "Returning to the chat must land on the saved line, not on the open card.")
        #expect(stage.frame("proposal.close") != nil, "The card stays open when the chat is rebuilt.")

        stage.thread.readingPlace = line
        try await stage.reload()
        let returnedAgain = try await stage.settle()
        #expect(abs(returnedAgain - lineOrigin) <= 2, "A second return must keep the same line.")
    }

    @Test(arguments: [Kind.reply, Kind.deck])
    func collapsingAProposalNearTheBottomLeavesAWayToTheNewReply(kind: Kind) async throws {
        let stage = try await Stage(kind: kind, size: CGSize(width: 430, height: 720))
        defer { stage.close() }
        let row = kind == .reply ? "conversation.follow-up.task.0" : "proactive.inline.review.review"
        _ = try await stage.waitForFrame(row, named: "card row")
        _ = try await stage.settle()
        try stage.press(row)
        try await stage.waitForFrame("proposal.close", named: "opened card")
        _ = try await stage.settle()
        try stage.press("proposal.close")
        try await stage.waitForFrame(row, named: "collapsed card")
        let closed = try await stage.settle()
        // The collapsed card reserves space below the page. Latest must offer the way back to the real end.
        #expect(stage.frame("conversation.latest") != nil, "Collapsing near the bottom hid Latest.")

        let extra = try OCMessage(raw: ["id": "reply_after", "type": "assistant", "finish": "stop",
            "time": ["created": 99_000, "completed": 99_000],
            "content": [["type": "text", "text": .string((1...8).map {
                "After \($0). The recorder measured another tide along the quiet bay."
            }.joined(separator: "\n\n"))]]])
        stage.thread.rows = stage.thread.rows + [extra]
        _ = try await stage.settle()
        #expect(stage.frame("conversation.latest") != nil, "A reply arriving after the collapse left Latest hidden.")
        try stage.press("conversation.latest")
        _ = try await stage.settle()
        let after = try stage.origin()
        #expect(after > closed + 100, "Latest stayed at the collapsed card instead of showing the new reply.")
        #expect(stage.frame("conversation.latest") == nil, "Latest must re-arm following the end.")
    }

    /// A tiny finger jitter at a collapsed card's tail must not drop the reservation and jump to the real end.
    @Test func tinyNudgeAtACollapsedCardStaysWhereTheReaderIs() async throws {
        let stage = try await Stage(kind: .reply, size: CGSize(width: 430, height: 720))
        defer { stage.close() }
        let row = "conversation.follow-up.task.0"
        _ = try await stage.waitForFrame(row, named: "card row")
        _ = try await stage.settle()
        try stage.press(row)
        try await stage.waitForFrame("proposal.close", named: "opened card")
        _ = try await stage.settle()
        try stage.press("proposal.close")
        try await stage.waitForFrame(row, named: "collapsed card")
        let closed = try await stage.settle()
        try #require(stage.frame("conversation.latest") != nil)

        try await stage.swipe(to: closed - 0.5)
        let nudged = try await stage.settle()
        #expect(abs(nudged - (closed - 0.5)) <= 2,
                "A half-point nudge jumped from \(closed) to \(nudged).")
    }

    private func verifyOpensAndCollapses(_ stage: Stage, row: String, needsReveal: Bool, name: String) async throws {
        let rowBefore = try await stage.waitForFrame(row, named: name + " row")
        let visible = try stage.visibleArea()
        #expect(rowBefore.minY >= visible.bottom - 1, "\(name) row should start above the message box.")
        if needsReveal {
            #expect(rowBefore.minY - visible.bottom < 120, "\(name) row should sit at the bottom of the viewport.")
        }
        let originBefore = try await stage.settle()
        let rowContent = rowBefore.minY - originBefore

        try stage.press(row)
        try await stage.waitForFrame("proposal.close", named: name + " heading")
        try await stage.waitForFrame("proposal.start", named: name + " Start")
        let originOpen = try await stage.settle()
        let heading = try stage.requireFrame("proposal.close", named: name + " heading")
        let instructions = try stage.requireFrame("proposal.text", named: name + " instructions")
        let start = try stage.requireFrame("proposal.start", named: name + " Start")
        let opened = try stage.visibleArea()
        try stage.requireInside(heading, opened, name + " heading")
        try stage.requireInside(instructions, opened, name + " instructions")
        try stage.requireInside(start, opened, name + " Start")
        if needsReveal {
            #expect(originOpen > originBefore + 1, "\(name) must scroll enough to show the opened card.")
            // The reveal stops once the bottom of the card is in view.
            #expect(start.minY - opened.bottom <= 80, "\(name) scrolled farther than needed.")
        } else {
            #expect(abs(originOpen - originBefore) <= 1, "\(name) is already in view and must not scroll.")
        }
        #expect(heading.maxY <= opened.top + 1, "\(name) heading left the top of the viewport.")

        // Collapsing keeps the page put and returns the row to its content position.
        let originBeforeCollapse = try await stage.settle()
        try stage.press("proposal.close")
        try await stage.waitForAbsence("proposal.close", named: name + " card after collapse")
        let rowAfter = try await stage.waitForFrame(row, named: name + " row after collapse")
        let originClosed = try await stage.settle()
        #expect(abs(originClosed - originBeforeCollapse) <= 1, "\(name) page moved while collapsing.")
        let collapsedVisible = try stage.visibleArea()
        #expect(rowAfter.minY >= collapsedVisible.bottom - 1, "\(name) row should return above the message box.")
        #expect(abs((rowAfter.minY - originClosed) - rowContent) <= 2,
                "\(name) row moved to a different place in the transcript.")

        // Opening and collapsing again must not drift.
        try stage.press(row)
        try await stage.waitForFrame("proposal.close", named: name + " reopened heading")
        let reopenedOrigin = try await stage.settle()
        let reopenedHeading = try stage.requireFrame("proposal.close", named: name + " reopened heading frame")
        let reopenedInstructions = try stage.requireFrame("proposal.text", named: name + " reopened instructions")
        let reopenedStart = try stage.requireFrame("proposal.start", named: name + " reopened Start")
        try stage.requireInside(reopenedHeading, try stage.visibleArea(), name + " reopened heading")
        if !needsReveal {
            #expect(abs(reopenedOrigin - originBefore) <= 1, "\(name) drifted when reopened.")
        } else {
            #expect(abs(reopenedOrigin - originOpen) <= 1, "\(name) drifted when reopened.")
        }

        // Typing in the open card must not move the page or fire the opening reveal again.
        stage.workspace.proposals.text = String(repeating: "A longer edited instruction for the task. ", count: 4)
        let afterTyping = try await stage.settle()
        #expect(abs(afterTyping - reopenedOrigin) <= 1, "\(name) moved while typing in the open card.")
        let headingAfterTyping = try stage.requireFrame("proposal.close", named: name + " heading after typing")
        #expect(abs(headingAfterTyping.minY - reopenedHeading.minY) <= 1, "\(name) heading drifted while typing.")
        #expect(reopenedInstructions.minY > 0 && reopenedStart.minY > 0)

        // A second collapse keeps the page where it is and leaves the row in place.
        let originBeforeSecondCollapse = try await stage.settle()
        try stage.press("proposal.close")
        try await stage.waitForFrame(row, named: name + " row after second collapse")
        let finalOrigin = try await stage.settle()
        #expect(abs(finalOrigin - originBeforeSecondCollapse) <= 1, "\(name) moved on the second collapse.")
        let finalRow = try stage.requireFrame(row, named: name + " final row")
        #expect(abs((finalRow.minY - finalOrigin) - rowContent) <= 2,
                "\(name) row drifted after a second open and collapse.")
    }

    enum Kind: Sendable { case reply, brief, briefHigh, deck }

    @MainActor private final class Stage {
        let app = OpenCodeApplication()
        let workspace: OCWorkspace
        let thread: OCThread
        let window: NSWindow
        let size: CGSize
        let hostName: String
        private let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        private var savedDefaults: [String: Any?] = [:]

        init(kind: Kind, size: CGSize, readingPlace: OCReadingPlace? = nil) async throws {
            _ = NSApplication.shared
            let fixtureHost = "\(UUID().uuidString.lowercased()).proposal.fixture.invalid"
            hostName = fixtureHost
            let mode: ProposalFixture.Mode = switch kind {
            case .reply: .none
            case .brief, .briefHigh: .brief
            case .deck: .deck
            }
            ProposalFixture.modes.withLock { $0[fixtureHost] = mode }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ProposalFixture.self]
            let transport = URLSession(configuration: config)
            let api = try OCAPI(baseURL: #require(URL(string: "https://\(fixtureHost)")), token: "fixture-only", transport: transport)
            workspace = OCWorkspace(api: api, profile: "proposal-opening-" + UUID().uuidString)
            workspace.showsFollowUps = true
            let primary = kind == .brief || kind == .briefHigh
            let session = try OCSession(raw: [
                "id": "ses_root", "title": primary ? "Everything" : "Release",
                "location": ["directory": "/fixture"],
                "metadata": [OCSidebarPresentation.key: ["icon": "number", "color": "gray", "primary": .bool(primary)]],
            ])
            workspace.sessions = [session]
            workspace.select(session)
            thread = try #require(workspace.thread)
            thread.rows = try Self.rows(kind: kind)
            thread.loaded = true
            thread.connected = true
            thread.active = []
            workspace.isOnline = true
            app.workspace = workspace
            if kind == .brief || kind == .briefHigh {
                savedDefaults["unbound.brief.folded"] = UserDefaults.standard.object(forKey: "unbound.brief.folded")
                savedDefaults["unbound.brief.shown"] = UserDefaults.standard.object(forKey: "unbound.brief.shown")
                UserDefaults.standard.removeObject(forKey: "unbound.brief.folded")
                UserDefaults.standard.set(Date.now.timeIntervalSinceReferenceDate + 10_000, forKey: "unbound.brief.shown")
                await workspace.suggestions.readBrief(["/fixture"], workspace)
            } else if kind == .deck {
                await workspace.suggestions.read(session, workspace)
            }
            self.size = size
            thread.readingPlace = readingPlace
            let bounds = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
            let offscreen = CGPoint(x: bounds.maxX + 1024, y: bounds.maxY + 1024)
            window = NSWindow(contentRect: CGRect(origin: offscreen, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.ignoresMouseEvents = true
            window.contentView = makeHost()
            window.orderFrontRegardless()
            _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
            let opening = ContinuousClock.now + .seconds(3)
            while transcriptIfAny() == nil, ContinuousClock.now < opening {
                try await layoutFrame()
            }
            if readingPlace == nil {
                _ = try await waitForFrame(kind == .reply ? "conversation.follow-up.task.0"
                                        : kind == .deck ? "proactive.inline.review.review"
                                        : "conversation.brief.suggestion.0", named: "initial row")
            }
        }

        private func makeHost() -> NSHostingView<AnyView> {
            let host = NSHostingView(rootView: AnyView(OCChat(app: app, workspace: workspace, thread: thread, showMenu: false,
                                                              toggleSidebar: {}, editorFocused: .constant(false))
                .environment(\.accessibilityEnabled, true)
                .environment(\.scenePhase, .active)
                .frame(width: size.width, height: size.height)))
            host.wantsLayer = true
            host.frame = NSRect(origin: .zero, size: size)
            return host
        }

        /// Leaves the chat and comes back with a fresh conversation view, keeping the workspace state.
        func reload() async throws {
            window.contentView = makeHost()
            let deadline = ContinuousClock.now + .seconds(3)
            while transcriptIfAny() == nil, ContinuousClock.now < deadline {
                try await layoutFrame()
            }
        }

        private func move(to y: CGFloat) throws {
            let scroll = try transcript(), clip = scroll.contentView
            let end = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
            clip.scroll(to: CGPoint(x: clip.bounds.minX, y: max(0, min(end, y))))
            scroll.reflectScrolledClipView(clip)
            window.contentView?.layoutSubtreeIfNeeded()
        }

        func scroll(to y: CGFloat) throws {
            let scroll = try transcript()
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            try move(to: y)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        }

        /// A finger drag that lets each phase arrive before the next, as a real scroll does.
        func swipe(to y: CGFloat) async throws {
            let scroll = try transcript(), clip = scroll.contentView
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            _ = try await settle(2)
            clip.scroll(to: CGPoint(x: clip.bounds.minX, y: max(0, y)))
            scroll.reflectScrolledClipView(clip)
            window.contentView?.layoutSubtreeIfNeeded()
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            _ = try await settle(2)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        }

        private static func rows(kind: Kind) throws -> [OCMessage] {
            func row(_ id: String, _ type: String, at seconds: Double, _ data: OCValue) throws -> OCMessage {
                var raw = data
                raw["id"] = .string(id)
                raw["type"] = .string(type)
                raw["time"] = ["created": .number(Decimal(seconds * 1_000)), "completed": .number(Decimal(seconds * 1_000))]
                return try OCMessage(raw: raw)
            }
            var rows: [OCMessage] = []
            let pairs = switch kind {
            case .briefHigh: 1
            case .reply, .brief, .deck: 8
            }
            for index in 1...pairs {
                rows.append(try row("user_\(index)", "user", at: Double(index * 10),
                                    ["text": .string("Check the workshop note \(index).")]))
                rows.append(try row("reply_\(index)", "assistant", at: Double(index * 10) + 5, [
                    "finish": "stop",
                    "content": [["type": "text", "text": .string("Reading marker \(index).")]],
                ]))
            }
            if kind == .reply {
                let markup = """
                    The workshop note is ready to file.

                    <quick_action kind="task" label="File the workshop note">File the workshop note in the fixture collection.</quick_action>
                    """
                rows.append(try row("offer", "assistant", at: Double(pairs * 10) + 20, [
                    "finish": "stop",
                    "content": [["type": "text", "text": .string(markup)]],
                ]))
            }
            return rows
        }

        func settle(_ frames: Int = 30) async throws -> CGFloat {
            var stable = 0
            var previous = try origin()
            let deadline = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < deadline {
                try await layoutFrame()
                let next = try origin()
                stable = abs(next - previous) < 0.25 ? stable + 1 : 0
                if stable >= 8 { return next }
                previous = next
            }
            return previous
        }

        private func layoutFrame() async throws {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
            try await Task.sleep(for: .milliseconds(12))
        }

        func origin() throws -> CGFloat { try transcript().contentView.bounds.minY }

        func maxOrigin() throws -> CGFloat {
            let scroll = try transcript(), clip = scroll.contentView
            return max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
        }

        func visibleArea() throws -> (top: CGFloat, bottom: CGFloat) {
            let scroll = try transcript(), clip = scroll.contentView
            let screen = window.convertToScreen(clip.convert(clip.bounds, to: nil))
            return (screen.maxY - scroll.contentInsets.top, screen.minY + scroll.contentInsets.bottom)
        }

        func requireInside(_ frame: CGRect, _ area: (top: CGFloat, bottom: CGFloat), _ name: String) throws {
            #expect(frame.minY >= area.bottom - 1, "\(name) is below the message box: \(frame) vs \(area)")
            #expect(frame.maxY <= area.top + 1, "\(name) is above the top of the conversation: \(frame) vs \(area)")
            #expect(frame.height > 0 && frame.width > 0, "\(name) has no frame.")
        }

        func press(_ id: String) throws {
            let matches = elements().filter { $0.accessibilityIdentifier?() == id }
            try #require(!matches.isEmpty, "Missing hosted control \(id)")
            guard matches.contains(where: { $0.accessibilityPerformPress?() == true }) else {
                throw OCError("Hosted control \(id) did not activate.")
            }
        }

        @discardableResult
        func waitForFrame(_ id: String, named name: String, timeout: Double = 5) async throws -> CGRect {
            let deadline = ContinuousClock.now + .seconds(timeout)
            repeat {
                try await layoutFrame()
                if let frame = frame(id), !frame.isEmpty { return frame }
            } while ContinuousClock.now < deadline
            throw OCError("Missing hosted frame for \(name).")
        }

        @discardableResult
        func requireFrame(_ id: String, named name: String) throws -> CGRect {
            try #require(frame(id), "Missing hosted frame for \(name).")
        }

        func waitForAbsence(_ id: String, named name: String, timeout: Double = 5) async throws {
            let deadline = ContinuousClock.now + .seconds(timeout)
            repeat {
                try await layoutFrame()
                if element(id) == nil { return }
            } while ContinuousClock.now < deadline
            throw OCError("Hosted control \(name) did not leave.")
        }

        func frame(_ id: String) -> CGRect? {
            guard let rect: CGRect = element(id)?.accessibilityFrame?(), !rect.isEmpty else { return nil }
            return rect
        }

        private func element(_ id: String) -> AnyObject? {
            elements().first { $0.accessibilityIdentifier?() == id }
        }

        private func elements() -> [AnyObject] {
            var nodes: [Any] = window.contentView.map { [$0, window] } ?? [window]
            var seen = Set<ObjectIdentifier>()
            var found: [AnyObject] = []
            while let candidate = nodes.popLast() {
                let node = candidate as AnyObject
                guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                found.append(node)
                if let children = node.accessibilityChildren?() { nodes.append(contentsOf: children.reversed()) }
            }
            return found
        }

        private func transcriptIfAny() -> NSScrollView? {
            func find(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView, scroll.frame.height > 100 { return scroll }
                return view.subviews.lazy.compactMap(find).first
            }
            return window.contentView.flatMap(find)
        }

        private func transcript() throws -> NSScrollView {
            try #require(transcriptIfAny(), "Missing transcript scroll view.")
        }

        func close() {
            for (key, value) in savedDefaults {
                if let value { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
            ProposalFixture.modes.withLock { $0[hostName] = nil }
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            workspace.deactivate()
            _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface")
        }
    }

    private final class ProposalFixture: URLProtocol {
        enum Mode: Sendable { case none, brief, deck }
        static let modes = OSAllocatedUnfairLock(initialState: [String: Mode]())

        override static func canInit(with request: URLRequest) -> Bool {
            request.url?.host?.hasSuffix("proposal.fixture.invalid") == true
        }
        override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let client, let url = request.url, let host = url.host else { return }
            let mode = Self.modes.withLock { $0[host] ?? .none }
            let card: OCValue = [
                "id": "review", "projectDirectory": "/fixture", "channelID": "ses_root",
                "channelTitle": "Release", "title": "Review the release guide",
                "detail": "Check the release steps before starting this task.",
                "evidence": "The release checklist changed in the latest chat.",
                "sourceKind": "background",
                "prompt": "Review the release guide and report what changed.",
                "actionPrompt": "Review the release guide and report what changed.",
                "childSessionID": "ses_child_review", "promptMessageID": "msg_review",
                "status": "open", "steps": .array([.string("Open the release guide"), .string("Find the changed steps")]),
                "createdAt": .number(Decimal(5_000_000)), "updatedAt": .number(Decimal(5_000_000)),
            ]
            let suggestions: OCValue
            switch url.path {
            case "/api/rpc/unbound.proactive/getDailyBrief":
                suggestions = mode == .brief ? .array([card]) : .array([])
            case "/api/rpc/unbound.proactive/getOverview":
                suggestions = mode == .deck ? .array([card]) : .array([])
            default:
                return
            }
            let body: OCValue = [
                "output": [
                    "stateHash": "fixture", "directory": "/fixture", "channelID": "ses_root",
                    "suggestions": suggestions, "morningBrief": .array([]),
                ],
            ]
            guard let data = try? JSONEncoder().encode(body),
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                 headerFields: ["Content-Type": "application/json"]) else {
                client.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: data)
            client.urlProtocolDidFinishLoading(self)
        }
    }
}
#endif
