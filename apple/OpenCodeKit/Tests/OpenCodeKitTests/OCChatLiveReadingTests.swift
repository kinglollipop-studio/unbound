#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor
struct OCChatLiveReadingTests {
    enum Place { case inTheNote, aboveIt, behindTheKeyboard }

    @Test(arguments: [Place.inTheNote, .aboveIt, .behindTheKeyboard])
    func aLiveHandoffKeepsTheVisibleReadingLineInPlace(_ place: Place) async throws {
        let session = try OCSession(raw: ["id": "ses_live_reading", "title": "Tide log",
                                         "location": ["directory": "/fixture"]])
        let owner = try OCMessage(raw: ["id": "msg_owner", "type": "user", "text": "Check the tide log."])
        let note = try assistant("msg_handoff", finish: "tool-calls", parts: [
            text((1...8).map { "I’ll send measurement \($0) for review." }.joined(separator: "\n\n")),
            ["type": "tool", "name": "subagent", "id": "delegate", "state": [
                "status": "completed", "input": ["prompt": "Check the tide log."],
                "metadata": ["sessionID": "ses_reviewer"],
            ]],
        ])
        let marker = try assistant("msg_marker", finish: "tool-calls", parts: [text("Reading line: the tide is turning.")])
        let below = try assistant("msg_below", finish: "tool-calls", parts: [
            text((1...18).map { "Tide station \($0) recorded another measurement." }.joined(separator: "\n\n")),
        ])
        // Enough above the line that the page can move up by as much as the note loses.
        let earlier = try (1...12).map {
            try OCMessage(raw: ["id": .string("msg_earlier_\($0)"), "type": "user", "text": "Please write down the tide at the pier."])
        }
        let history = earlier + [owner, note, marker, below]
        let markerPart = try #require(marker.parts.first)
        let markerID = "message.bubble." + markerPart.id
        let stage = try Stage(session, rows: history, readingNote: note.id)
        defer { stage.close() }

        let initial = try await stage.measure(markerID, "the initial reading line")
        // A saved place gets the test near the note. Move the actual clip view
        // as a reader would with a scrollbar, then leave it alone for the updates.
        let initialPlace = stage.thread.readingPlace
        try stage.scroll(by: 10)
        var before = try await stage.measure(markerID, "the line after scrolling")
        try #require(before.origin > initial.origin + 5, "The native clip view must really scroll.")
        try #require(stage.thread.readingPlace != initialPlace && stage.thread.readingPlace?.row == note.id,
                     "The native scroll must pick a reading position, with the trailing line still visible.")
        try #require(before.isVisible && before.gap > 100, "The line must start on screen, with more to read below.")
        try #require(stage.handoffNotes(note.id).isEmpty)
        if place == .aboveIt {
            let row = try #require(stage.thread.readingPlace?.lines.first { $0.row == note.id && $0.part == nil })
            try stage.scroll(by: -row.offset - 7)
            before = try await stage.measure(markerID, "the line below the note")
            let start = try #require(stage.thread.readingPlace?.lines.first)
            try #require(start.row == note.id && start.offset < 0, "The edge must be in the space above the note.")
            try #require(before.isVisible && before.gap > 100)
        } else if place == .behindTheKeyboard {
            stage.resize(height: 400)
            before = try await stage.measure(markerID, "the line behind the keyboard")
            try #require(before.y > before.shown, "The line must be out of sight.")
        }

        let empty = try assistant("msg_closing", parts: [text("")])
        let liveText = OCWrittenText(messageID: empty.id, ordinal: 0)
        stage.thread.rows = history + [empty]
        stage.thread.beginText(liveText)
        let waiting = try await stage.measure(markerID, "the empty reply")
        expectSameLine(waiting, as: before, at: place, during: "an empty reply begins")

        let firstWords = "The reviewer has the measurements."
        try #require(stage.thread.append(firstWords, to: liveText))
        let streaming = try await stage.measure(markerID, "the first live words")
        try #require(stage.thread.working && stage.thread.rows.last?.parts.first?.text == firstWords)
        try #require(streaming.height > waiting.height + 12, "The first live words must add real transcript height below the line.")
        try #require(stage.handoffNotes(note.id).isEmpty, "The preamble is still open while the closing reply streams.")
        expectSameLine(streaming, as: before, at: place, during: "the first live words arrive")

        stage.thread.finishText(liveText, firstWords)
        let finished = try assistant(empty.id, finish: "stop", parts: [text(firstWords)])
        stage.thread.rows = history + [finished]
        let folded = try await stage.measure(markerID, "the folded handoff")
        try #require(stage.thread.working && stage.handoffNotes(note.id).count == 1)
        try #require(streaming.height - folded.height > 80, "The preamble must actually shrink when it folds.")
        try #require(streaming.documentY - folded.documentY > 80,
                     "The fold must change where the same line lies in the document, not just remove a footer.")
        expectSameLine(folded, as: before, at: place, during: "the handoff note folds")

        let idle = try OCMessage(raw: ["id": "msg_idle", "type": "idle", "outcome": "succeeded"])
        stage.thread.rows = history + [finished, idle]
        stage.thread.active = []
        let completed = try await stage.measure(markerID, "the completed turn")
        try #require(!stage.thread.working && stage.handoffNotes(note.id).count == 1)
        expectSameLine(completed, as: before, at: place, during: "the turn completes")
    }

    private func expectSameLine(_ sample: Stage.Measurement, as before: Stage.Measurement, at place: Place, during change: String) {
        guard place != .behindTheKeyboard else {
            // Only the note is on screen. It folds where it is, and what the keyboard covers moves up.
            #expect(abs(sample.origin - before.origin) <= 2, "The page went from \(before.origin) to \(sample.origin) when \(change).")
            return
        }
        #expect(sample.isVisible && sample.gap > 100, "The reader left the visible line or returned to the end when \(change).")
        #expect(abs(sample.frame.maxY - before.frame.maxY) <= 2,
                "The same line moved from \(before.frame.maxY) to \(sample.frame.maxY) pt when \(change).")
        #expect(sample.seen.allSatisfy { abs($0 - before.frame.maxY) <= 2 },
                "The line was elsewhere for a moment when \(change): \(sample.seen).")
    }

    private func text(_ words: String) -> OCValue { ["type": "text", "text": .string(words)] }

    private func assistant(_ id: String, finish: String? = nil, parts: [OCValue]) throws -> OCMessage {
        var raw: OCValue = ["id": .string(id), "type": "assistant", "content": .array(parts)]
        if let finish { raw["finish"] = .string(finish) }
        return try OCMessage(raw: raw)
    }

    /// Host the production chat just like OCChatReturnTests, with a private
    /// snapshot namespace and an ephemeral transport that cannot reach a server.
    @MainActor private final class Stage {
        struct Measurement: Equatable {
            let frame: CGRect
            let viewport: CGRect
            let origin: CGFloat
            let height: CGFloat
            /// How much of the page is above the keyboard and the message box.
            let shown: CGFloat
            /// Where the line was each time it was drawn until it came to rest.
            var seen: [CGFloat] = []

            var y: CGFloat { viewport.maxY - frame.maxY }
            var documentY: CGFloat { origin + y }
            var isVisible: Bool { viewport.contains(frame) }
            var gap: CGFloat { height - origin - viewport.height }
        }

        let app = OpenCodeApplication()
        let workspace: OCWorkspace
        let thread: OCThread
        let window: NSWindow
        private let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")

        init(_ session: OCSession, rows: [OCMessage], readingNote: String) throws {
            _ = NSApplication.shared
            let bounds = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
            try #require(!bounds.isNull)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [Offline.self]
            let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                                transport: URLSession(configuration: config))
            workspace = OCWorkspace(api: api, profile: "live-reading-" + UUID().uuidString)
            workspace.sessions = [session]
            workspace.select(session)
            thread = try #require(workspace.thread)
            thread.rows = rows
            thread.loaded = true
            thread.connected = true
            thread.active = [session.id]
            thread.readingPlace = .init(lines: [.init(row: readingNote, offset: 0, height: 200)], width: 466)

            let size = CGSize(width: 466, height: 600)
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
            // Prime SwiftUI's AX tree for the invisible host, as PreviewRetryFixture does.
            _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
            // The real app always holds the workspace it renders a chat for.
            app.workspace = workspace
        }

        func handoffNotes(_ id: String) -> [OCInternalMessages.Note] {
            let rows = thread.timelineRows
            let links = OCTranscriptChildIndex(messages: rows, children: [], parentID: thread.id)
            let shown = Set(OCConversationRows.visible(rows, links: links).map(\.id))
            return OCInternalMessages.items(in: rows, shown: shown).first { $0.id == id }?.notes ?? []
        }

        func resize(height: CGFloat) {
            window.setContentSize(CGSize(width: window.frame.width, height: height))
        }

        func scroll(by distance: CGFloat) throws {
            let scroll = try #require(transcript())
            let clip = scroll.contentView
            clip.scroll(to: CGPoint(x: clip.bounds.minX, y: clip.bounds.minY + distance))
            scroll.reflectScrolledClipView(clip)
        }

        func measure(_ id: String, _ phase: String) async throws -> Measurement {
            var previous: Measurement?
            var unchanged = 0
            var seen: [CGFloat] = []
            let start = ContinuousClock.now
            repeat {
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
                let next = sample(id)
                unchanged = next != nil && next == previous ? unchanged + 1 : 0
                // Give the live reveal and scroll/layout callbacks a chance to
                // run. Never wait for the expected Y: that would hide a jump.
                if let next { seen.append(next.frame.maxY) }
                if var next, unchanged >= 5, start.duration(to: .now) >= .milliseconds(400) {
                    next.seen = seen
                    return next
                }
                previous = next
                try await Task.sleep(for: .milliseconds(4))
            } while start.duration(to: .now) < .seconds(3)
            throw OCError("No stable native frame for \(phase); last measurement: \(String(describing: previous)).")
        }

        private func sample(_ id: String) -> Measurement? {
            guard let scroll = transcript(), let document = scroll.documentView,
                  let frame = frame(for: id) else { return nil }
            let clip = scroll.contentView
            return Measurement(frame: frame, viewport: window.convertToScreen(clip.convert(clip.bounds, to: nil)),
                               origin: clip.bounds.minY, height: document.frame.height,
                               shown: clip.bounds.height - scroll.contentInsets.bottom)
        }

        private func transcript() -> NSScrollView? {
            func find(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView, scroll.frame.height > 300 { return scroll }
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
            OCLaunchSnapshot.remove(profile: workspace.profile)
            _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface")
        }
    }

    private final class Offline: URLProtocol {
        override static func canInit(with request: URLRequest) -> Bool { true }
        override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        // Hold the chat's automatic snapshot reads until teardown. Failing a
        // read here would mark the thread disconnected before its live delta.
        override func startLoading() {}
        override func stopLoading() {}
    }
}
#endif
