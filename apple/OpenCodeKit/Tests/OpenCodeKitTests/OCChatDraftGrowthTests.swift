#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor
struct OCChatDraftGrowthTests {
    @Test(arguments: [true, false])
    func draftGrowthAtEndKeepsLastLineAboveComposer(keysActive: Bool) async throws {
        let (session, rows, reply) = try fixture()
        let stage = try Stage(session, rows: rows, size: CGSize(width: 700, height: 300))
        defer { stage.close() }
        try await stage.settle()
        let part = try #require(reply.parts.first)
        let bubbleID = "message.bubble." + part.id
        stage.thread.composer.text = String(repeating: "A growing draft line. ", count: 80)
        if keysActive { stage.thread.pressedComposerKey() }
        let after = try await stage.sample(bubbleID)
        #expect(after.frame.minY >= after.visibleBottom - 1, "Last line must stay above the message box")
    }

    /// A reply that fits before the box grows, and no longer fits after it.
    @Test func growingBoxKeepsTheLastLineOfAReplyAtTheEnd() async throws {
        let session = try OCSession(raw: ["id": "ses_tall", "title": "Tide log",
                                          "location": ["directory": "/fixture"]])
        let earlier = try (1...10).flatMap { index -> [OCMessage] in
            [try OCMessage(raw: ["id": .string("u_\(index)"), "type": "user", "text": "Check the tide."]),
             try OCMessage(raw: ["id": .string("r_\(index)"), "type": "assistant", "finish": "stop", "content": [
                 ["type": "text", "text": .string("Reading marker \(index).")],
             ]])]
        }
        let stage = try Stage(session, rows: earlier, size: CGSize(width: 700, height: 400))
        defer { stage.close() }
        try await stage.settle()
        let paragraphs = (1...6).map { "Section \($0). The recorder measured another tide along the quiet bay and wrote it down." }.joined(separator: "\n\n")
        let reply = try OCMessage(raw: ["id": "tall", "type": "assistant", "content": [
            ["type": "text", "text": .string(paragraphs)],
        ]])
        stage.thread.active = [session.id]
        stage.thread.rows = earlier + [reply]
        try await stage.settle()
        let part = try #require(reply.parts.first)
        let bubbleID = "message.bubble." + part.id
        let before = try await stage.sample(bubbleID)
        #expect(before.frame.minY >= before.visibleBottom - 1, "The reply must start visible at the end.")
        stage.thread.composer.text = String(repeating: "A growing draft line. ", count: 80)
        stage.thread.pressedComposerKey()
        let after = try await stage.sample(bubbleID)
        #expect(after.frame.minY >= after.visibleBottom - 1, "The last line of the reply must stay above the message box")
    }

    private func earlier() throws -> [OCMessage] {
        try (1...10).flatMap { index -> [OCMessage] in
            [try OCMessage(raw: ["id": .string("u_\(index)"), "type": "user", "text": "Check the tide."]),
             try OCMessage(raw: ["id": .string("r_\(index)"), "type": "assistant", "finish": "stop", "content": [
                 ["type": "text", "text": .string("Reading marker \(index).")],
             ]])]
        }
    }

    private func reply(_ sections: Int, finished: Bool = false) throws -> OCMessage {
        let text = (1...sections).map { "Section \($0). The recorder measured another tide along the quiet bay and wrote it down." }.joined(separator: "\n\n")
        return try OCMessage(raw: finished
            ? ["id": "tall", "type": "assistant", "finish": "stop", "content": [["type": "text", "text": .string(text)]]]
            : ["id": "tall", "type": "assistant", "content": [["type": "text", "text": .string(text)]]])
    }

    private var draft: String { String(repeating: "A growing draft line. ", count: 80) }

    /// The keyboard and the box have settled, and the reply goes on.
    @Test func textThatComesAfterTheBoxGrewDoesNotMoveTheReaderBackUp() async throws {
        let session = try OCSession(raw: ["id": "ses_goes_on", "title": "Tide log", "location": ["directory": "/fixture"]])
        let stage = try Stage(session, rows: earlier(), size: CGSize(width: 700, height: 400))
        defer { stage.close() }
        try await stage.settle()
        stage.thread.active = [session.id]
        let short = try reply(6)
        stage.thread.rows = try earlier() + [short]
        try await stage.settle()
        let bubbleID = "message.bubble." + (try #require(short.parts.first).id)
        stage.thread.composer.text = draft
        stage.thread.pressedComposerKey()
        try await stage.settle()
        let before = try await stage.sample(bubbleID)
        try #require(before.frame.minY >= before.visibleBottom - 1)
        for sections in 7...9 {
            stage.thread.rows = try earlier() + [reply(sections)]
            try await stage.settle()
            let after = try await stage.sample(bubbleID)
            #expect(after.origin >= before.origin - 2, "Section \(sections) moved the page back from \(before.origin) to \(after.origin).")
        }
    }

    @Test func aLongReplyThatArrivesWhileTheBoxGrowsOpensAtItsFirstLine() async throws {
        func origin(waiting: Bool) async throws -> CGFloat {
            let session = try OCSession(raw: ["id": "ses_arrives", "title": "Tide log", "location": ["directory": "/fixture"]])
            let stage = try Stage(session, rows: earlier(), size: CGSize(width: 700, height: 400))
            defer { stage.close() }
            try await stage.settle()
            stage.thread.composer.text = draft
            stage.thread.pressedComposerKey()
            try await stage.settle(waiting ? 60 : 3)
            let long = try reply(24, finished: true)
            stage.thread.rows = try earlier() + [long]
            try await stage.settle(60)
            return try await stage.sample("message.bubble." + (try #require(long.parts.first).id)).origin
        }
        let first = try await origin(waiting: true), meanwhile = try await origin(waiting: false)
        #expect(abs(meanwhile - first) <= 2, "It opened at \(meanwhile), and without a growing box at \(first).")
    }

    /// Working stands below a reply that is there as a whole. One more line in the box may cover Working, but not
    /// push the reply's first lines away while all of it still fits.
    @Test func aWholeReplyKeepsItsFirstLineWhileItStillFits() async throws {
        var checked = 0
        for height in stride(from: 300 as CGFloat, through: 480, by: 20) {
            let session = try OCSession(raw: ["id": "ses_working", "title": "Tide log", "location": ["directory": "/fixture"]])
            let stage = try Stage(session, rows: earlier(), size: CGSize(width: 700, height: height))
            defer { stage.close() }
            try await stage.settle()
            stage.thread.active = [session.id]
            let whole = try reply(5), bubbleID = "message.bubble." + (try #require(whole.parts.first).id)
            stage.thread.rows = try earlier() + [whole]
            stage.thread.composer.text = "One line."
            try await stage.settle(70)
            let before = try await stage.sample(bubbleID)
            stage.thread.composer.text = "One line.\nAnd another."
            stage.thread.pressedComposerKey()
            try await stage.settle(60)
            let after = try await stage.sample(bubbleID)
            let room = after.clip - after.header - after.insets
            guard after.insets > before.insets || after.clip < before.clip, room > after.frame.height + 8 else { continue }
            checked += 1
            #expect(after.frame.maxY <= after.clipMaxY - after.header + 1,
                    "In \(height), with \(room) for \(after.frame.height), \(after.frame.maxY - after.clipMaxY + after.header) points of it are above.")
            #expect(after.frame.minY >= after.visibleBottom - 1)
        }
        #expect(checked > 1, "Only \(checked) window sizes showed this.")
    }

    @Test func theFirstLineOfALongReplyStaysWhenTheBoxGrows() async throws {
        let session = try OCSession(raw: ["id": "ses_first_line", "title": "Tide log", "location": ["directory": "/fixture"]])
        let stage = try Stage(session, rows: earlier(), size: CGSize(width: 700, height: 400))
        defer { stage.close() }
        try await stage.settle()
        let long = try reply(24, finished: true), bubbleID = "message.bubble." + (try #require(long.parts.first).id)
        stage.thread.rows = try earlier() + [long]
        try await stage.settle()
        let before = try await stage.sample(bubbleID)
        stage.thread.composer.text = draft
        stage.thread.pressedComposerKey()
        try await stage.settle()
        let after = try await stage.sample(bubbleID)
        #expect(abs(after.origin - before.origin) <= 2, "The page went from \(before.origin) to \(after.origin).")
    }

    @Test func draftGrowthWhileScrolledUpMovesNothing() async throws {
        let session = try OCSession(raw: ["id": "ses_up", "title": "Tide log", "location": ["directory": "/fixture"]])
        let rows = try (1...30).flatMap { index -> [OCMessage] in
            [try OCMessage(raw: ["id": .string("u_\(index)"), "type": "user", "text": "Check the tide."]),
             try OCMessage(raw: ["id": .string("r_\(index)"), "type": "assistant", "finish": "stop", "content": [
                 ["type": "text", "text": .string("Reading marker \(index).")],
             ]])]
        }
        let stage = try Stage(session, rows: rows, size: CGSize(width: 700, height: 300)) {
            $0.readingPlace = .init(lines: [.init(row: "r_20", offset: 40, height: 400)], width: 466)
        }
        defer { stage.close() }
        try await stage.settle()
        let marker = try #require(rows.first { $0.id == "r_20" }?.parts.first)
        let bubbleID = "message.bubble." + marker.id
        let reading = try await stage.sample(bubbleID)
        stage.thread.composer.text = String(repeating: "A growing draft line. ", count: 80)
        stage.thread.pressedComposerKey()
        let after = try await stage.sample(bubbleID)
        #expect(abs(after.frame.maxY - reading.frame.maxY) <= 2, "A reader partway up must not move")
    }

    @Test(arguments: [true, false])
    func draftGrowthInsideTheReadersOwnLongMessageMovesNothing(keysActive: Bool) async throws {
        let session = try OCSession(raw: ["id": "ses_own", "title": "Tide log", "location": ["directory": "/fixture"]])
        let own = try OCMessage(raw: ["id": "own", "type": "user", "text": .string((1...40).map { "- Buoy \($0): calm" }.joined(separator: "\n"))])
        let stage = try Stage(session, rows: [own] + earlier(), size: CGSize(width: 700, height: 400)) {
            $0.readingPlace = .init(lines: [.init(row: "own", part: "own.0.19", offset: 5, height: 16), .init(row: "own", offset: 330, height: 700)], width: 700)
        }
        defer { stage.close() }
        try await stage.settle()
        let bubbleID = "message.bubble." + own.id
        let before = try await stage.sample(bubbleID)
        try #require(before.origin > 200)
        stage.thread.composer.text = draft
        if keysActive { stage.thread.pressedComposerKey() }
        try await stage.settle()
        let after = try await stage.sample(bubbleID)
        #expect(after.insets > before.insets || after.clip < before.clip, "The box must have grown.")
        #expect(abs(after.origin - before.origin) <= 1, "The page went from \(before.origin) to \(after.origin).")
    }

    private func fixture() throws -> (OCSession, [OCMessage], OCMessage) {
        let session = try OCSession(raw: ["id": "ses_draft", "title": "Tide log",
                                          "location": ["directory": "/fixture"]])
        var rows: [OCMessage] = []
        for index in 1...30 {
            rows.append(try OCMessage(raw: ["id": .string("earlier_\(index)"), "type": "user",
                                            "text": "Please write down the tide at the pier."]))
            let reply = try OCMessage(raw: ["id": .string("reply_\(index)"), "type": "assistant", "finish": "stop", "content": [
                ["type": "text", "text": .string("Paragraph \(index). The recorder measured another tide.")],
            ]])
            rows.append(reply)
            if index == 30 { return (session, rows, reply) }
        }
        throw OCError("empty")
    }

    @MainActor private final class Stage {
        struct Sample {
            let frame: CGRect
            let origin: CGFloat
            let height: CGFloat
            let clip: CGFloat
            let insets: CGFloat
            let header: CGFloat
            let clipMaxY: CGFloat
            var visibleBottom: CGFloat { clipMaxY - clip + insets }
        }
        let app = OpenCodeApplication()
        let workspace: OCWorkspace
        let thread: OCThread
        let window: NSWindow
        private let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")

        init(_ session: OCSession, rows: [OCMessage], size: CGSize, prepare: (OCThread) -> Void = { _ in }) throws {
            _ = NSApplication.shared
            let bounds = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [Offline.self]
            let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                                transport: URLSession(configuration: config))
            workspace = OCWorkspace(api: api, profile: "draft-growth-" + UUID().uuidString)
            workspace.sessions = [session]
            workspace.select(session)
            thread = try #require(workspace.thread)
            thread.rows = rows
            thread.loaded = true
            thread.connected = true
            prepare(thread)
            let offscreen = CGPoint(x: bounds.maxX + 1024, y: bounds.maxY + 1024)
            window = NSWindow(contentRect: CGRect(origin: offscreen, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            let host = NSHostingView(
                rootView: OCChat(app: app, workspace: workspace, thread: thread, showMenu: false,
                                 toggleSidebar: {}, editorFocused: .constant(false))
                    .environment(\.scenePhase, .active)
                    .frame(maxWidth: .infinity, maxHeight: .infinity))
            host.wantsLayer = true
            window.contentView = host
            window.orderBack(nil)
            _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
            // The real app always holds the workspace it renders a chat for.
            app.workspace = workspace
        }

        func settle(_ frames: Int = 40) async throws {
            for _ in 0..<frames {
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
                try await Task.sleep(for: .milliseconds(12))
            }
        }

        func sample(_ id: String) async throws -> Sample {
            var last: Sample?
            var stable = 0
            let start = ContinuousClock.now
            repeat {
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
                if let scroll = transcript(), let document = scroll.documentView, let frame = frame(for: id) {
                    let clip = scroll.contentView
                    let next = Sample(frame: frame, origin: clip.bounds.minY, height: document.frame.height,
                                      clip: clip.bounds.height, insets: scroll.contentInsets.bottom, header: scroll.contentInsets.top,
                                      clipMaxY: window.convertToScreen(clip.convert(clip.bounds, to: nil)).maxY)
                    stable = last != nil && next.frame == last!.frame && next.origin == last!.origin
                        && next.height == last!.height && next.insets == last!.insets ? stable + 1 : 0
                    last = next
                    if stable >= 5 { return next }
                }
                try await Task.sleep(for: .milliseconds(8))
            } while start.duration(to: .now) < .seconds(3)
            return try #require(last)
        }

        private func transcript() -> NSScrollView? {
            func find(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView, scroll.frame.height > 100 { return scroll }
                return view.subviews.lazy.compactMap(find).first
            }
            return window.contentView.flatMap(find)
        }

        private func frame(for id: String) -> CGRect? {
            var nodes: [Any] = window.contentView.map { [$0, window] } ?? [window]
            var seen = Set<ObjectIdentifier>()
            while let candidate = nodes.popLast() {
                let node = candidate as AnyObject
                guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                if node.accessibilityIdentifier?() == id, let frame = node.accessibilityFrame?(), !frame.isEmpty {
                    return frame
                }
                if let children = node.accessibilityChildren?() { nodes.append(contentsOf: children.reversed()) }
            }
            return nil
        }

        func close() {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            workspace.deactivate()
            _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface")
        }
    }

    private final class Offline: URLProtocol {
        override static func canInit(with request: URLRequest) -> Bool { true }
        override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {}
        override func stopLoading() {}
    }
}
#endif
