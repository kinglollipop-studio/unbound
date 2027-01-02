#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor @Observable private final class KeepPlaceScene {
    var phase = ScenePhase.active
}

/// While someone reads, nothing the agent does may move the text under their eyes. Only a reader at the very
/// bottom is taken along.
@MainActor @Suite(.serialized)
struct OCChatKeepsPlaceTests {
    /// Where the reader is, and how they got there.
    enum Reader: String, CaseIterable, CustomTestStringConvertible {
        case atTheFirstLine, middle, middleAfterSmallSwipes, nearTheEnd, justAboveTheEnd
        case middleByScrollBar, nearTheEndByScrollBar
        case middleAfterAnOpenedEnd, middleAfterReadingToTheEnd, middleWhileItWasWritten, olderReply
        var testDescription: String { rawValue }
    }

    /// What the agent, or another device, does meanwhile.
    enum Change: String, CaseIterable, CustomTestStringConvertible {
        case turn, turnWithTools, ownMessageFromAnotherDevice, workerReport, reload, sameReplyAgain, hiddenTurn
        var testDescription: String { rawValue }
    }

    /// Every place with a turn, and the places where it went wrong with everything else. All 77 take ten minutes.
    nonisolated private static let cases = Reader.allCases.map { ($0, Change.turnWithTools) }
        + [Reader.middle, .nearTheEnd].flatMap { reader in
            Change.allCases.filter { $0 != .turnWithTools }.map { (reader, $0) }
        }

    @Test(arguments: cases)
    func nothingMovesTheTextBeingRead(_ reader: Reader, _ change: Change) async throws {
        let (stage, rows) = try await open(reader)
        defer { stage.close() }
        let before = try await stage.place("long")
        try #require(before.gap > 4, "There must be more to read below: \(before).")
        try await play(change, on: stage, rows: rows) { step in
            let after = try await stage.place("long")
            #expect(after.seen.allSatisfy { abs($0 - before.y) <= 1 },
                    "\(reader), \(change), \(step): the text moved by \(after.seen.map { ($0 - before.y).rounded() }.max { abs($0) < abs($1) } ?? 0), from offset \(before.origin) to \(after.origin).")
        }
    }

    /// At the very bottom the chat goes on with the agent.
    @Test(arguments: [Change.turn, .turnWithTools, .ownMessageFromAnotherDevice, .sameReplyAgain])
    func theVeryBottomFollows(_ change: Change) async throws {
        let (stage, rows) = try await open(.middle)
        defer { stage.close() }
        try await stage.swipe(by: 100_000)
        try await stage.settle()
        let before = try await stage.place("long")
        try #require(before.gap <= 4)
        try await play(change, on: stage, rows: rows) { step in
            let now = try await stage.place("long")
            // A reply that is taller than the screen shows from its first line.
            #expect(step == "the reply grows" ? now.gap > 100 : now.gap <= 4, "\(change), \(step): from \(before) to \(now).")
        }
        let after = try await stage.place("long")
        #expect(after.origin > before.origin + 20, "The chat stayed behind: \(before) to \(after).")
    }

    /// What was below the text can go away: the working line, or a message that was only shown while it was sent.
    @Test(arguments: [false, true])
    func whatGoesAwayBelowDoesNotPullTheTextDown(theWorkingLine: Bool) async throws {
        let (stage, rows) = try await open(.middle)
        defer { stage.close() }
        if theWorkingLine { stage.thread.active = [stage.thread.id] }
        else { stage.thread.rows = rows + [try row("pending", "user", at: 40, ["text": "And what about tomorrow?"])] }
        try await stage.settle()
        try await stage.swipe(by: try await stage.place("long").gap - 12)
        try await stage.settle()
        let before = try await stage.place("long")
        try #require(before.gap > 4 && before.gap < 20, "It must rest just above the end: \(before).")
        stage.thread.active = []
        stage.thread.rows = rows
        let after = try await stage.place("long")
        #expect(after.seen.allSatisfy { abs($0 - before.y) <= 1 }, "The text moved: \(before) to \(after).")
        // The next turn still finds the reader there, and the end is the end again for whoever goes there.
        stage.thread.active = [stage.thread.id]
        let later = try await stage.place("long")
        #expect(later.seen.allSatisfy { abs($0 - before.y) <= 1 }, "The text moved: \(before) to \(later).")
        try await stage.swipe(by: 100_000)
        try await stage.settle()
        stage.thread.active = []
        let end = try await stage.place("long")
        #expect(end.gap <= 4, "There is an empty space below the end: \(end).")
    }

    /// A tall reply below goes away while only the last lines of the text above it are still on the screen.
    @Test func aTallReplyThatGoesAwayBelowDoesNotPullTheTextDown() async throws {
        let (stage, rows) = try await open(.middle)
        defer { stage.close() }
        stage.thread.rows = rows + [try reply("next", at: 41, paragraphs: 12)]
        try await stage.settle()
        try await stage.swipe(by: try await stage.place("long").bottom - 170)
        try await stage.settle()
        let before = try await stage.place("long")
        try #require(abs(before.bottom - 170) < 20, "Only its last lines must show: \(before).")
        stage.thread.rows = rows
        let after = try await stage.place("long")
        #expect(after.seen.allSatisfy { abs($0 - before.y) <= 1 }, "The text moved: \(before) to \(after).")
        // A scroll bar that comes back to the last line is at the end again, without the empty space.
        try stage.scroll(by: -200)
        try await stage.settle()
        try stage.scroll(by: 100_000)
        try await stage.settle()
        stage.thread.active = [stage.thread.id]
        let end = try await stage.place("long")
        #expect(end.gap <= 4, "It must follow the end again: \(end).")
    }

    /// Words come in below the first screen of a reply, and that screen stays as it is.
    @Test func aReplyThatGrowsPastTheScreenKeepsItsFirstLine() async throws {
        let session = try OCSession(raw: ["id": "ses_grows", "title": "Tide log", "location": ["directory": "/fixture"]])
        let history = try (1...20).map { try reply("reply_\($0)", at: $0, paragraphs: 2) }
        let stage = try Stage(session, rows: history)
        defer { stage.close() }
        try await stage.settle()
        stage.thread.active = [session.id]
        var start: Stage.Place?
        for paragraphs in 1...20 {
            stage.thread.rows = history + [try reply("long", at: 21, paragraphs: paragraphs, finish: nil)]
            try await stage.settle()
            let now = try await stage.place("long")
            if let start {
                #expect(now.seen.allSatisfy { abs($0 - start.y) <= 1 }, "\(paragraphs) paragraphs: from \(start) to \(now).")
            } else if now.gap > 4 { start = now }
        }
        #expect(start != nil, "The reply must outgrow the screen.")
    }

    // MARK: -

    private func open(_ reader: Reader) async throws -> (Stage, [OCMessage]) {
        let session = try OCSession(raw: ["id": "ses_keep", "title": "Tide log", "location": ["directory": "/fixture"]])
        let history = try (1...20).map { try reply("reply_\($0)", at: $0, paragraphs: 2) }
        let long = try reply("long", at: 21, paragraphs: 42)
        let rows = history + [long]
        if reader == .middleAfterAnOpenedEnd || reader == .olderReply {
            let shown = reader == .olderReply ? rows + (try (22...30).map { try reply("reply_\($0)", at: $0, paragraphs: 2) }) : rows
            let stage = try Stage(session, rows: shown)
            try await stage.settle()
            let long = try await stage.place("long")
            try await stage.swipe(by: reader == .olderReply ? -(long.gap(below: stage) + 500) : -600)
            try await stage.settle()
            return (stage, shown)
        }
        let stage = try Stage(session, rows: history)
        try await stage.settle()
        if reader == .middleWhileItWasWritten {
            stage.thread.active = [session.id]
            stage.thread.rows = history + [try reply("long", at: 21, paragraphs: 3, finish: nil)]
            try await stage.settle()
            // The finger is already down when the reply outgrows the screen, and it moves on through it.
            try await stage.swipe(by: 400) { stage.thread.rows = history + [try self.reply("long", at: 21, paragraphs: 42, finish: nil)] }
            try await stage.settle()
            return (stage, history + [try reply("long", at: 21, paragraphs: 42, finish: nil)])
        }
        // It arrives while it is watched, and so shows from its first line.
        stage.thread.active = [session.id]
        stage.thread.rows = history + [try reply("long", at: 21, paragraphs: 42, finish: nil)]
        try await stage.settle()
        stage.thread.rows = rows
        stage.thread.active = []
        try await stage.settle()
        let gap = try await stage.place("long").gap
        try #require(gap > 400, "It must start at its first line, with much more below: \(gap).")
        switch reader {
        case .atTheFirstLine: break
        case .middle: try await stage.swipe(by: gap / 2)
        case .middleAfterSmallSwipes: for _ in 0..<12 { try await stage.swipe(by: 7); try await stage.settle(3) }
        case .nearTheEnd: try await stage.swipe(by: gap - 90)
        case .justAboveTheEnd: try await stage.swipe(by: gap - 20)
        case .middleByScrollBar: for _ in 0..<5 { try stage.scroll(by: 60); try await stage.settle(3) }
        case .nearTheEndByScrollBar: try stage.scroll(by: gap - 90)
        case .middleAfterReadingToTheEnd:
            try await stage.swipe(by: 100_000)
            try await stage.settle()
            try await stage.swipe(by: -300)
        default: break
        }
        try await stage.settle()
        if reader != .atTheFirstLine {
            let moved = try await stage.place("long").gap
            #expect(abs(moved - gap) > 50, "\(reader): the reader's own scroll was taken back, \(moved) of \(gap).")
        }
        return (stage, rows)
    }

    private func play(_ change: Change, on stage: Stage, rows: [OCMessage], check: (String) async throws -> Void) async throws {
        let thread = stage.thread, id = thread.id
        let calls: OCValue = ["type": "tool", "name": "read", "id": "read", "state": ["status": "completed", "input": ["path": "tide.txt"]]]
        switch change {
        case .turn, .turnWithTools, .ownMessageFromAnotherDevice, .workerReport, .hiddenTurn:
            var now = rows
            if change == .ownMessageFromAnotherDevice {
                now.append(try row("ask", "user", at: 40, ["text": "And what about tomorrow?",
                                                          "metadata": [OCSessionClient.ownerKey: true]]))
                thread.rows = now
                try await check("the message arrives")
            } else if change == .workerReport {
                now.append(try row("report", "synthetic", at: 40, ["text": "The samples are checked.",
                    "metadata": ["source": "subagent", "childID": "ses_other", "state": "completed"]]))
                thread.rows = now
                try await check("the report arrives")
            }
            thread.active = [id]
            try await check("the turn starts")
            thread.rows = now + [try row("next", "assistant", at: 41, ["content": []])]
            try await check("the empty reply begins")
            thread.rows = now + [try row("next", "assistant", at: 41, ["content": [["type": "reasoning", "text": "The tide turns at noon."]]])]
            try await check("it thinks")
            if change == .turnWithTools {
                now.append(try row("step", "assistant", at: 41, ["finish": "tool-calls", "content": [
                    ["type": "text", "text": "I’ll read the log first."], calls]]))
                thread.rows = now
                try await check("a step with a tool ends")
            }
            let answer = change == .hiddenTurn || change == .workerReport ? "<quiet>Nothing to report.</quiet>" : "The tide turns at noon."
            if change != .hiddenTurn {
                thread.rows = now + [try row("next", "assistant", at: 42, ["content": [["type": "text", "text": "The tide"]]])]
                try await check("the first words arrive")
                thread.rows = now + [try reply("next", at: 42, paragraphs: 12, finish: nil)]
                try await check("the reply grows")
            }
            now.append(try row("next", "assistant", at: 42, ["finish": "stop", "content": [["type": "text", "text": .string(answer)]]]))
            thread.rows = now
            try await check("the reply ends")
            now.append(try row("idle", "idle", at: 43, ["outcome": "succeeded"]))
            thread.rows = now
            thread.active = []
            try await check("the turn ends")
        case .reload:
            thread.connected = false
            try await check("the connection drops")
            thread.rows = try rows.map { try OCMessage(raw: $0.raw) }
            thread.connected = true
            thread.snapshotRevision += 1
            thread.freshSessionRevision += 1
            try await check("it is read again")
        case .sameReplyAgain:
            // For a moment the newest rows are missing, as between a saved copy and the server's answer.
            thread.rows = rows + [try row("pending", "user", at: 40, ["text": "And tomorrow?"])]
            try await check("something new is shown")
            thread.rows = rows
            try await check("it goes away again")
            thread.active = [id]
            try await check("the turn starts")
        }
    }

    private func reply(_ id: String, at time: Int, paragraphs: Int, finish: String? = "stop") throws -> OCMessage {
        let text = (1...paragraphs).map {
            "Section \($0) of \(id). A field recorder checked the quiet bay and wrote down the tide."
        }.joined(separator: "\n\n")
        var data: OCValue = ["content": [["type": "text", "text": .string(text)]]]
        if let finish { data["finish"] = .string(finish) }
        return try row(id, "assistant", at: time, data)
    }

    private func row(_ id: String, _ type: String, at time: Int, _ data: OCValue) throws -> OCMessage {
        var raw = data
        raw["id"] = .string(id)
        raw["type"] = .string(type)
        raw["time"] = ["created": .number(Decimal(time)), "completed": .number(Decimal(time))]
        return try OCMessage(raw: raw)
    }

    @MainActor private final class Stage {
        struct Place: CustomStringConvertible {
            /// The first line of the reply, below the window's top edge.
            let y: CGFloat
            let origin: CGFloat
            /// How much is below the screen.
            let gap: CGFloat
            /// Where that line was in every frame until it came to rest.
            var seen: [CGFloat] = []
            var bottom: CGFloat = 0
            var description: String { "line at \(y), offset \(origin), \(gap) below" }
            @MainActor func gap(below stage: Stage) -> CGFloat { max(0, stage.size.height - bottom) }
        }

        let scene = KeepPlaceScene()
        let app = OpenCodeApplication()
        let workspace: OCWorkspace
        let thread: OCThread
        let window: NSWindow
        let size = CGSize(width: 466, height: 678)
        private let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")

        init(_ session: OCSession, rows: [OCMessage]) throws {
            _ = NSApplication.shared
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [Offline.self]
            let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                                transport: URLSession(configuration: config))
            workspace = OCWorkspace(api: api, profile: "keep-place-" + UUID().uuidString)
            workspace.sessions = [session]
            workspace.select(session)
            thread = try #require(workspace.thread)
            thread.rows = rows
            thread.loaded = true
            thread.connected = true
            let bounds = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
            window = NSWindow(contentRect: CGRect(origin: CGPoint(x: bounds.maxX + 1024, y: bounds.maxY + 1024), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            let host = NSHostingView(rootView: Chat(stage: self))
            host.wantsLayer = true
            window.contentView = host
            window.orderBack(nil)
            _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
            app.workspace = workspace
        }

        func settle(_ frames: Int = 28) async throws {
            for _ in 0..<frames { try await layoutFrame() }
        }

        private func layoutFrame() async throws {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
            try await Task.sleep(for: .milliseconds(12))
        }

        private func transcript() throws -> NSScrollView {
            func find(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView, scroll.frame.height > 300 { return scroll }
                return view.subviews.lazy.compactMap(find).first
            }
            return try #require(window.contentView.flatMap(find))
        }

        /// Where the reply is in every frame of the next half second.
        func place(_ message: String) async throws -> Place {
            let id = "message.bubble." + (try #require(thread.rows.first { $0.id == message }?.parts.first).id)
            var seen: [CGFloat] = []
            var bubble = CGRect.zero
            for _ in 0..<32 {
                try await layoutFrame()
                bubble = try #require(frame(id), "The reply isn’t on screen.")
                seen.append(window.frame.maxY - bubble.maxY)
            }
            let scroll = try transcript(), clip = scroll.contentView
            let end = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: 1_000_000)).origin.y
            return Place(y: seen.last ?? 0, origin: clip.bounds.minY, gap: end - clip.bounds.minY, seen: seen,
                         bottom: window.frame.maxY - bubble.minY)
        }

        /// A scroll bar, key or mouse wheel: the page moves without a finger.
        func scroll(by distance: CGFloat) throws {
            let scroll = try transcript(), clip = scroll.contentView
            clip.scroll(to: clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: distance)).origin)
            scroll.reflectScrolledClipView(clip)
        }

        func swipe(by distance: CGFloat, meanwhile: () throws -> Void = {}) async throws {
            let scroll = try transcript()
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            try await settle(2)
            try meanwhile()
            try await settle(4)
            try self.scroll(by: distance)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            try await settle(2)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        }

        private func frame(_ id: String) -> CGRect? {
            var nodes: [Any] = window.contentView.map { [$0] } ?? []
            var seen = Set<ObjectIdentifier>()
            while let candidate = nodes.popLast() {
                let node = candidate as AnyObject
                guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                if node.accessibilityIdentifier?() == id, let rect: CGRect = node.accessibilityFrame?(), !rect.isEmpty { return rect }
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

    private struct Chat: View {
        let stage: Stage
        var body: some View {
            OCChat(app: stage.app, workspace: stage.workspace, thread: stage.thread, showMenu: true,
                   toggleSidebar: {}, editorFocused: .constant(false))
                .environment(\.scenePhase, stage.scene.phase)
                .environment(\.accessibilityEnabled, true)
                .frame(width: stage.size.width, height: stage.size.height)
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