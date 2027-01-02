#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor @Observable private final class ScrollScene {
    var phase = ScenePhase.active
    var isVisible = true
}

@MainActor @Suite(.serialized)
struct OCChatScrollTests {
    private func row(_ id: String, _ type: String, at time: Int, _ data: OCValue) throws -> OCMessage {
        var raw = data
        raw["id"] = .string(id)
        raw["type"] = .string(type)
        raw["time"] = ["created": .number(Decimal(time)), "completed": .number(Decimal(time))]
        return try OCMessage(raw: raw)
    }

    private func replies(_ range: ClosedRange<Int>, paragraphs: Int = 2) throws -> [OCMessage] {
        try range.map { index in
            let text = (1...paragraphs).map {
                "Section \($0) of day \(index). A field recorder checked the quiet bay and wrote down the tide."
            }.joined(separator: "\n\n")
            return try row("reply_\(index)", "assistant", at: index, ["finish": "stop", "content": [
                ["type": "text", "text": .string(text)]
            ]])
        }
    }

    private func longReply(_ id: String, at time: Int, paragraphs: Int, finish: String? = "stop") throws -> OCMessage {
        let text = (1...paragraphs).map {
            "Section \($0) of the long reply. A field recorder checked the quiet bay and wrote down the tide."
        }.joined(separator: "\n\n")
        var data: OCValue = ["content": [["type": "text", "text": .string(text)]]]
        if let finish { data["finish"] = .string(finish) }
        return try row(id, "assistant", at: time, data)
    }

    private func unreadSession(viewed: Int, idle: Int) throws -> OCSession {
        try OCSession(raw: ["id": "ses_unread", "title": "Tide log", "location": ["directory": "/fixture"],
                            "time": ["created": 1, "updated": .number(Decimal(idle)), "idle": .number(Decimal(idle)),
                                     "viewed": .number(Decimal(viewed))]])
    }

    private func unreadRows(extra: [OCMessage] = []) throws -> [OCMessage] {
        try [
            row("msg_ask", "user", at: 10, ["text": .string("Check the tide.")]),
            row("msg_answer", "assistant", at: 15, ["finish": "stop", "content": [
                ["type": "text", "text": .string("The tide is turning.")]
            ]]),
            row("msg_idle", "idle", at: 20, ["outcome": .string("succeeded")]),
        ] + extra
    }

    /// The New divider was shown for an unread reply. After reading it and returning with
    /// nothing new, it must not still sit above the already-read reply.
    @Test func unreadDividerClearsAfterReadingAndReturning() async throws {
        let session = try unreadSession(viewed: 5, idle: 20)
        let stage = try Stage(session, rows: unreadRows())
        defer { stage.close() }
        try await stage.settle()
        #expect(stage.exists("conversation.unread"), "The fixture must show the unread divider first.")

        stage.thread.session = try unreadSession(viewed: 20, idle: 20)
        try await stage.settle()
        stage.scene.phase = .background
        try await stage.settle()
        stage.scene.phase = .active
        try await stage.settle()
        stage.thread.snapshotRevision += 1
        stage.thread.freshSessionRevision += 1
        try await stage.settle()
        #expect(!stage.exists("conversation.unread"), "Returning with nothing new kept the old unread divider.")
    }

    /// Watching an already-read chat finish a reply must not turn it into an unread New line.
    @Test func replyWatchedFinishDoesNotArmUnreadDivider() async throws {
        let session = try unreadSession(viewed: 20, idle: 20)
        var rows = try unreadRows()
        let stage = try Stage(session, rows: rows)
        defer { stage.close() }
        try await stage.settle()
        #expect(!stage.exists("conversation.unread"))

        let ask = try row("msg_ask_2", "user", at: 22, ["text": .string("Is it turning?")])
        let fresh = try row("msg_watched", "assistant", at: 25, ["finish": "stop", "content": [
            ["type": "text", "text": .string("The tide has turned.")]
        ]])
        let idle = try row("msg_idle_2", "idle", at: 30, ["outcome": .string("succeeded")])
        rows += [ask, fresh, idle]
        stage.thread.session = try unreadSession(viewed: 20, idle: 30)
        stage.thread.rows = rows
        try await stage.settle()
        #expect(!stage.exists("conversation.unread"), "A reply watched to its end was marked New.")
    }

    /// A scroll bar moves a following conversation upward without a finger swipe. It must stay there.
    @Test func scrollbarUpwardStopsFollowingAndStays() async throws {
        let session = try OCSession(raw: ["id": "ses_scrollbar", "title": "Tide log", "location": ["directory": "/fixture"]])
        let stage = try Stage(session, rows: replies(1...30)) { $0.transcriptEndMessage = "reply_30" }
        defer { stage.close() }
        try await stage.settle()
        let end = try stage.origin()
        try #require(end > 300)

        try stage.scroll(by: -300)
        try await stage.settle()
        let moved = try stage.origin()
        #expect(abs(moved - (end - 300)) <= 2, "The scroll bar moved to \(end - 300), and the chat snapped to \(moved).")
        #expect(stage.exists("conversation.latest"), "A reader moved away from the end needs the Latest button.")
        #expect(stage.thread.readingPlace != nil, "The scroll bar left no reading place.")
        #expect(stage.thread.transcriptEndMessage == nil,
                "A reading place and a seen end were both saved after scrolling away.")
    }

    /// Scrolling back to the real end with a scroll bar (not a swipe) follows new replies again.
    @Test func scrollbarBackToTheEndFollowsAgain() async throws {
        let session = try OCSession(raw: ["id": "ses_scrollbar_back", "title": "Tide log", "location": ["directory": "/fixture"]])
        var rows = try replies(1...30)
        let stage = try Stage(session, rows: rows)
        defer { stage.close() }
        try await stage.settle()
        try await stage.swipe(by: -300)
        try await stage.settle()
        let away = try stage.origin()
        #expect(stage.exists("conversation.latest"))

        try stage.scroll(by: 1_000_000)
        try await stage.settle()
        let end = try stage.origin()
        let bottom = try stage.maxOrigin()
        #expect(end > away)
        #expect(!stage.exists("conversation.latest"), "At the end the Latest button goes away.")
        #expect(abs(end - bottom) < 200, "The conversation must settle at its real end: \(end) vs \(bottom).")

        let newer = try replies(31...31)
        let extra = newer + [try row("reply_32", "assistant", at: 32, ["finish": "stop", "content": [
            ["type": "text", "text": .string((1...8).map { "Section \($0) of the new reply. The recorder measured another tide." }.joined(separator: "\n\n"))]
        ]])]
        rows += extra
        stage.thread.rows = rows
        try await stage.settle()
        #expect(try stage.origin() > end + 40, "The conversation stayed at an old offset after returning to its end with a scroll bar.")
    }

    /// Swiping all the way back to the end of a long newest reply lets new lines follow the end.
    @Test func swipingBackToTheEndOfALongReplyDropsItsFirstLineLimit() async throws {
        let session = try OCSession(raw: ["id": "ses_long_back", "title": "Tide log", "location": ["directory": "/fixture"]])
        let history = try replies(1...20)
        let stage = try Stage(session, rows: history)
        defer { stage.close() }
        try await stage.settle()
        stage.thread.rows = history + [try longReply("long", at: 21, paragraphs: 42)]
        try await stage.settle()
        let firstLine = try stage.origin()
        let tall = try stage.maxOrigin() - firstLine > 400
        try #require(tall, "The reply must be taller than the screen.")

        try await stage.swipe(by: -700)
        try await stage.settle()
        #expect(try stage.origin() < firstLine - 200)
        #expect(stage.exists("conversation.latest"))

        try await stage.swipe(by: 100_000)
        try await stage.settle()
        let atEnd = try stage.origin()
        #expect(atEnd > firstLine + 300, "It did not come back down to the end: \(atEnd).")
        #expect(!stage.exists("conversation.latest"))

        stage.thread.rows = history + [try longReply("long", at: 21, paragraphs: 44)]
        try await stage.settle()
        let after = try stage.origin()
        #expect(after > firstLine + 100, "Returning to the end snapped to the reply's first line: \(after).")
        #expect(after > atEnd + 10, "New lines did not move the end: \(after).")
        #expect(!stage.exists("conversation.latest"))
    }

    /// A slight upward move while partway through a long reply must not disable following after swiping back down.
    @Test func swipingBackDownFromPartwayThroughALongReplyFollowsTheEnd() async throws {
        let session = try OCSession(raw: ["id": "ses_partway_back", "title": "Tide log", "location": ["directory": "/fixture"]])
        let history = try replies(1...20)
        let stage = try Stage(session, rows: history)
        defer { stage.close() }
        try await stage.settle()
        stage.thread.rows = history + [try longReply("long", at: 21, paragraphs: 42)]
        try await stage.settle()
        let firstLine = try stage.origin()

        try await stage.swipe(by: 300)
        try await stage.settle()
        try await stage.swipe(by: -40)
        try await stage.settle()
        try await stage.swipe(by: 100_000)
        try await stage.settle()
        let atEnd = try stage.origin()
        #expect(atEnd > firstLine + 300, "It did not come back down to the end: \(atEnd).")
        #expect(!stage.exists("conversation.latest"))

        stage.thread.rows = history + [try longReply("long", at: 21, paragraphs: 44)]
        try await stage.settle()
        let after = try stage.origin()
        #expect(after > firstLine + 100, "It snapped to the reply's first line: \(after).")
        #expect(after > atEnd + 10, "New lines did not move the end: \(after).")
        #expect(!stage.exists("conversation.latest"))
    }

    /// A tiny bounce at the end while a new reply is still short must keep its first-line limit for later growth.
    @Test func aBounceAtTheEndKeepsAStreamingRepliesFirstLineLimit() async throws {
        let session = try OCSession(raw: ["id": "ses_bounce", "title": "Tide log", "location": ["directory": "/fixture"]])
        let history = try replies(1...20)
        let stage = try Stage(session, rows: history)
        defer { stage.close() }
        try await stage.settle()
        stage.thread.active = [session.id]
        let short = try longReply("growing", at: 21, paragraphs: 1, finish: nil)
        stage.thread.rows = history + [short]
        try await stage.settle()

        try await stage.bounce(by: 4)
        try await stage.settle()

        stage.thread.active = []
        stage.thread.rows = history + [try longReply("growing", at: 21, paragraphs: 42)]
        try await stage.settle(60)
        let origin = try stage.origin(), end = try stage.maxOrigin()
        #expect(end - origin > 200, "A bounce at the end dropped the streaming reply's first-line limit: \(origin) of \(end).")
    }

    /// Swiping from the first line to the end of a streaming reply stays at the end and follows new text.
    @Test func swipingToTheEndOfAStreamingReplyFollowsNewText() async throws {
        let session = try OCSession(raw: ["id": "ses_streaming_back", "title": "Tide log", "location": ["directory": "/fixture"]])
        let history = try replies(1...20)
        let stage = try Stage(session, rows: history)
        defer { stage.close() }
        try await stage.settle()
        stage.thread.active = [session.id]
        stage.thread.rows = history + [try longReply("long", at: 21, paragraphs: 42, finish: nil)]
        try await stage.settle()
        let firstLine = try stage.origin()
        let tall = try stage.maxOrigin() - firstLine > 400
        try #require(tall)

        try await stage.swipe(by: 100_000)
        try await stage.settle()
        let atEnd = try stage.origin()
        try #require(atEnd > firstLine + 300, "The swipe must reach the end.")

        stage.thread.rows = history + [try longReply("long", at: 21, paragraphs: 46, finish: nil)]
        try await stage.settle()
        let after = try stage.origin()
        #expect(after > firstLine + 300, "It pulled back to the reply's first line: \(after).")
        #expect(after > atEnd + 10, "New text did not follow at the end: \(after) from \(atEnd).")
    }

    /// Reaching the end while streaming from partway down the reply also follows new text.
    @Test func swipingBackToTheEndOfAStreamingReplyFromPartwayFollowsNewText() async throws {
        let session = try OCSession(raw: ["id": "ses_streaming_partway", "title": "Tide log", "location": ["directory": "/fixture"]])
        let history = try replies(1...20)
        let stage = try Stage(session, rows: history)
        defer { stage.close() }
        try await stage.settle()
        stage.thread.active = [session.id]
        stage.thread.rows = history + [try longReply("long", at: 21, paragraphs: 42, finish: nil)]
        try await stage.settle()
        let firstLine = try stage.origin()

        try await stage.swipe(by: 300)
        try await stage.settle()
        try await stage.swipe(by: 100_000)
        try await stage.settle()
        let atEnd = try stage.origin()
        try #require(atEnd > firstLine + 300, "The swipe must reach the end.")

        stage.thread.rows = history + [try longReply("long", at: 21, paragraphs: 46, finish: nil)]
        try await stage.settle()
        let after = try stage.origin()
        #expect(after > firstLine + 300, "It pulled back to the reply's first line: \(after).")
        #expect(after > atEnd + 10, "New text did not follow at the end: \(after) from \(atEnd).")
    }

    /// A small final move to the end after reading partway through a reply still restores following.
    @Test func aSmallFinalMoveToTheEndFromPartwayFollowsNewText() async throws {
        let session = try OCSession(raw: ["id": "ses_small_return", "title": "Tide log", "location": ["directory": "/fixture"]])
        let history = try replies(1...20)
        let stage = try Stage(session, rows: history)
        defer { stage.close() }
        try await stage.settle()
        stage.thread.rows = history + [try longReply("long", at: 21, paragraphs: 42)]
        try await stage.settle()
        let firstLine = try stage.origin()

        try await stage.swipe(by: 300)
        try await stage.settle()
        try stage.scrollToBottom(offsetFromEnd: 4)
        try await stage.settle()
        try await stage.swipe(by: 4)
        try await stage.settle()
        let atEnd = try stage.origin()
        try #require(atEnd > firstLine + 300, "The small swipe must reach the end.")

        stage.thread.rows = history + [try longReply("long", at: 21, paragraphs: 44)]
        try await stage.settle()
        let after = try stage.origin()
        #expect(after > atEnd + 10, "New text did not follow after the small return: \(after) from \(atEnd).")
        #expect(after > firstLine + 300, "It pulled back to the reply's first line: \(after).")
    }

    /// At accessibility sizes an archived chat has no message field. Its notices must still have height.
    @Test func accessibilitySizeNoticesKeepHeightWithoutMessageField() async throws {
        let session = try OCSession(raw: ["id": "ses_archived", "title": "Tide log", "location": ["directory": "/fixture"],
                                          "time": ["archived": 60]])
        let stage = try Stage(session, rows: replies(1...4), size: CGSize(width: 466, height: 678),
                              dynamicType: .accessibility3) { $0.error = "Couldn’t reach OpenCode." }
        defer { stage.close() }
        try await stage.settle()
        let notice = try stage.requireFrame("conversation.error", named: "archived notice")
        #expect(notice.height > 20, "The notice was clipped to \(notice.height) points tall.")
        let window = stage.window.frame
        #expect(notice.minY >= window.minY - 1 && notice.maxY <= window.maxY + 1,
                "The notice is outside the window: \(notice) vs \(window).")
    }

    /// After a suspension, the stale snapshot on return must wait for the refresh: a reply that
    /// finished while away still gets its New divider.
    @Test func replyFinishedWhileSuspendedKeepsItsUnreadDivider() async throws {
        let session = try unreadSession(viewed: 20, idle: 20)
        var rows = try unreadRows()
        let stage = try Stage(session, rows: rows)
        defer { stage.close() }
        try await stage.settle()
        #expect(!stage.exists("conversation.unread"))
        stage.scene.phase = .background
        try await stage.settle()
        stage.scene.phase = .active
        try await stage.settle()
        #expect(!stage.exists("conversation.unread"))

        let ask = try row("msg_ask_2", "user", at: 22, ["text": .string("Is it turning?")])
        let fresh = try row("msg_away", "assistant", at: 25, ["finish": "stop", "content": [
            ["type": "text", "text": .string("The tide has turned.")]
        ]])
        let idle = try row("msg_idle_2", "idle", at: 30, ["outcome": .string("succeeded")])
        rows += [ask, fresh, idle]
        stage.thread.session = try unreadSession(viewed: 20, idle: 30)
        stage.thread.rows = rows
        stage.thread.snapshotRevision += 1
        stage.thread.freshSessionRevision += 1
        try await stage.settle()
        #expect(stage.exists("conversation.unread"),
                "A reply that finished while the app was suspended lost its New divider.")
    }

    @Test(arguments: [false, true])
    func anUnfinishedReplyThatCompletesWhileAwayGetsItsNewDivider(metadataTogether: Bool) async throws {
        let session = try unreadSession(viewed: 20, idle: 20)
        let ask = try row("msg_ask_2", "user", at: 22, ["text": "Is it turning?"])
        let writing = try OCMessage(raw: ["id": "msg_away", "type": "assistant", "time": ["created": 25],
            "content": [["type": "text", "text": "The tide is"]]])
        let rows = try unreadRows(extra: [ask])
        let stage = try Stage(session, rows: rows + [writing])
        defer { stage.close() }
        try await stage.settle()
        stage.scene.phase = .background
        try await stage.settle()
        stage.scene.phase = .active
        try await stage.settle()

        let finished = try row("msg_away", "assistant", at: 25, ["finish": "stop",
            "content": [["type": "text", "text": "The tide has turned."]]])
        let idle = try row("msg_idle_2", "idle", at: 30, ["outcome": "succeeded"])
        stage.thread.rows = rows + [finished, idle]
        stage.thread.snapshotRevision += 1
        if !metadataTogether { try await stage.settle() }
        stage.thread.session = try unreadSession(viewed: 20, idle: 30)
        stage.thread.freshSessionRevision += 1
        try await stage.settle()
        #expect(stage.exists("conversation.unread"), "An offline completion is not a reply watched live.")
    }

    /// A fresh snapshot without new activity settles the divider so a reply watched after returning
    /// is not later marked New.
    @Test func returningWithoutNewsSettlesAfterTheFreshSnapshot() async throws {
        let session = try unreadSession(viewed: 20, idle: 20)
        var rows = try unreadRows()
        let stage = try Stage(session, rows: rows)
        defer { stage.close() }
        try await stage.settle()
        stage.scene.phase = .background
        try await stage.settle()
        stage.scene.phase = .active
        try await stage.settle()
        // The fresh snapshot and session metadata confirm there was nothing new.
        stage.thread.snapshotRevision += 1
        stage.thread.freshSessionRevision += 1
        try await stage.settle()

        let ask = try row("msg_ask_2", "user", at: 22, ["text": .string("Is it turning?")])
        let fresh = try row("msg_watched", "assistant", at: 25, ["finish": "stop", "content": [
            ["type": "text", "text": .string("The tide has turned.")]
        ]])
        let idle = try row("msg_idle_2", "idle", at: 30, ["outcome": .string("succeeded")])
        rows += [ask, fresh, idle]
        stage.thread.session = try unreadSession(viewed: 20, idle: 30)
        stage.thread.rows = rows
        try await stage.settle()
        #expect(!stage.exists("conversation.unread"), "A reply watched after returning was marked New.")
    }

    /// Finishing a reply that was already on screen records that reply as the seen end.
    @Test func completingTheVisibleReplyRemembersTheEnd() async throws {
        let session = try OCSession(raw: ["id": "ses_same_reply", "title": "Tide log", "location": ["directory": "/fixture"]])
        let history = try replies(1...5)
        let ask = try row("msg_ask", "user", at: 10, ["text": .string("Check the tide.")])
        let stage = try Stage(session, rows: history + [ask])
        defer { stage.close() }
        try await stage.settle()
        #expect(stage.thread.transcriptEndMessage == "msg_ask")

        let text = "The tide is turning."
        let writing = try row("msg_answer", "assistant", at: 15, ["content": [["type": "text", "text": .string(text)]]])
        stage.thread.rows = history + [ask, writing]
        try await stage.settle()
        #expect(stage.thread.transcriptEndMessage == "msg_ask")

        stage.thread.rows = history + [ask, try row("msg_answer", "assistant", at: 15, [
            "finish": "stop", "content": [["type": "text", "text": .string(text)]]
        ])]
        try await stage.settle()
        #expect(stage.thread.transcriptEndMessage == "msg_answer", "The reply that finished on screen was not remembered as read.")
    }

    /// Switching away from a channel and back keeps the end that was seen, not only its rows.
    @Test func switchingChannelsKeepsTheSavedTranscriptEnd() async throws {
        let profile = "scroll-switch-" + UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Offline.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: config))
        let workspace = OCWorkspace(api: api, profile: profile)
        defer {
            workspace.deactivate()
            OCLaunchSnapshot.remove(profile: profile)
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
        }
        let a = try OCSession(raw: ["id": "ses_a", "title": "Channel A", "location": ["directory": "/fixture"]])
        let b = try OCSession(raw: ["id": "ses_b", "title": "Channel B", "location": ["directory": "/fixture"]])
        workspace.sessions = [a, b]
        workspace.select(a)
        let threadA = try #require(workspace.thread)
        for _ in 0..<200 where !threadA.historyVisibilityReady { try await Task.sleep(for: .milliseconds(5)) }
        try #require(threadA.historyVisibilityReady)
        threadA.rows = [try row("msg_ask", "user", at: 10, ["text": .string("Check the tide.")])]
        threadA.loaded = true
        threadA.connected = true
        threadA.transcriptEndMessage = "msg_ask"

        workspace.select(b)
        workspace.select(a)
        #expect(workspace.thread?.transcriptEndMessage == "msg_ask",
                "Returning to the channel lost the end that had been read.")

        // The copy on this device carries the same end for a later launch.
        workspace.thread?.loaded = true
        workspace.thread?.connected = true
        workspace.select(b)
        let copy = try #require(await OCConversationCopy.load("ses_a", profile: profile))
        let reopened = OCThread(client: workspace.client, session: a, profile: profile)
        reopened.beginLoadingConversationCopy()
        reopened.finishLoadingConversationCopy(copy)
        #expect(reopened.transcriptEndMessage == "msg_ask", "The saved channel copy lost the seen end.")
        reopened.deactivate()
    }

    /// Rows that arrive before the fresh session metadata must not settle the unread state.
    @Test func suspendedReplyWaitsForFreshSessionAfterRows() async throws {
        let session = try unreadSession(viewed: 20, idle: 20)
        var rows = try unreadRows()
        let stage = try Stage(session, rows: rows)
        defer { stage.close() }
        try await stage.settle()
        stage.scene.phase = .background
        try await stage.settle()
        stage.scene.phase = .active
        try await stage.settle()

        let ask = try row("msg_ask_2", "user", at: 22, ["text": .string("Is it turning?")])
        let fresh = try row("msg_away", "assistant", at: 25, ["finish": "stop", "content": [
            ["type": "text", "text": .string("The tide has turned.")]
        ]])
        let idle = try row("msg_idle_2", "idle", at: 30, ["outcome": .string("succeeded")])
        rows += [ask, fresh, idle]
        stage.thread.rows = rows
        stage.thread.snapshotRevision += 1
        try await stage.settle()
        #expect(!stage.exists("conversation.unread"))

        stage.thread.session = try unreadSession(viewed: 20, idle: 30)
        stage.thread.freshSessionRevision += 1
        try await stage.settle()
        #expect(stage.exists("conversation.unread"),
                "A reply whose rows arrived before the fresh session lost its New divider.")
    }

    /// Session metadata that arrives before the new rows must wait for them instead of closing the divider.
    @Test func suspendedReplyWaitsForRowsWhenSessionArrivesFirst() async throws {
        let session = try unreadSession(viewed: 20, idle: 20)
        var rows = try unreadRows()
        let stage = try Stage(session, rows: rows)
        defer { stage.close() }
        try await stage.settle()
        stage.scene.phase = .background
        try await stage.settle()
        stage.scene.phase = .active
        try await stage.settle()

        stage.thread.session = try unreadSession(viewed: 20, idle: 30)
        stage.thread.freshSessionRevision += 1
        try await stage.settle()
        #expect(!stage.exists("conversation.unread"))

        let ask = try row("msg_ask_2", "user", at: 22, ["text": .string("Is it turning?")])
        let fresh = try row("msg_away", "assistant", at: 25, ["finish": "stop", "content": [
            ["type": "text", "text": .string("The tide has turned.")]
        ]])
        let idle = try row("msg_idle_2", "idle", at: 30, ["outcome": .string("succeeded")])
        rows += [ask, fresh, idle]
        stage.thread.rows = rows
        stage.thread.snapshotRevision += 1
        try await stage.settle()
        #expect(stage.exists("conversation.unread"),
                "A reply whose session arrived before its rows lost its New divider.")
    }

    /// Slow one-point scroll frames still count, and a short chat's rubber-band is not a scroll.
    @Test func slowScrollFramesCountAndShortRubberBandDoesNot() {
        let long = OCTranscriptOrigin(top: 100, inBounds: nil, returningEnd: false, content: 1_000,
                                      size: CGSize(width: 400, height: 600), insets: EdgeInsets(), viewport: 600)
        let onePoint = OCTranscriptOrigin(top: 101, inBounds: nil, returningEnd: false, content: 1_000,
                                          size: CGSize(width: 400, height: 600), insets: EdgeInsets(), viewport: 600)
        #expect(onePoint.scrolled(from: long))
        #expect(!onePoint.scrolled(from: long, following: true), "Downward alignment is not leaving the end.")
        #expect(long.scrolled(from: onePoint, following: true), "A slow upward move can still leave the end.")
        let short = OCTranscriptOrigin(top: -4, inBounds: nil, returningEnd: false, content: 600,
                                       size: CGSize(width: 400, height: 600), insets: EdgeInsets(), viewport: 600)
        let bounced = OCTranscriptOrigin(top: 0, inBounds: nil, returningEnd: false, content: 600,
                                         size: CGSize(width: 400, height: 600), insets: EdgeInsets(), viewport: 600)
        #expect(!bounced.scrolled(from: short))
    }

    /// A commanded move keeps the report that it was told, even before the offset catches up.
    @Test func commandedScrollKeepsItsGoalThroughEarlyCallbacks() {
        let layout = OCTranscriptLayout()
        layout.head(for: 900, glides: false)
        #expect(layout.arrived(at: 400), "A content callback before the offset moved looked unsolicited.")
        #expect(layout.arrived(at: 500))
        #expect(!layout.arrived(at: 200), "A reader moving away from the goal was still called told.")
        layout.top = 600
        layout.head(for: 900, glides: true)
        #expect(layout.arrived(at: 640))
        #expect(!layout.arrived(at: 300), "Moving away during a glide was still called told.")
        layout.top = 600
        layout.head(for: 900, glides: true)
        layout.scrollPhase = .animating
        #expect(layout.arrived(at: 580), "The foreground animation still owns its trailing offsets.")
        #expect(layout.arrived(at: 920), "Overshooting the target is part of the same animation.")
        #expect(layout.arrived(at: 900))
    }

    /// The old text size's field going away must not erase the height of its replacement.
    @Test func oldTextSizeFieldGoingAwayKeepsTheNewHeight() {
        let layout = OCTranscriptLayout()
        layout.setMessage(44, type: .large)
        layout.setMessage(52, type: .accessibility1)
        layout.clearMessage(type: .large)
        #expect(layout.message == 52)
        layout.clearMessage(type: .accessibility1)
        #expect(layout.message == 0)
    }

    /// A late saved copy cannot add a reading place to someone already at the end, nor both positions.
    @Test func savedCopyNeverRestoresBothPlaceAndEnd() async throws {
        let profile = "scroll-copy-" + UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Offline.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: config))
        let workspace = OCWorkspace(api: api, profile: profile)
        defer {
            workspace.deactivate()
            OCConversationCopy.remove("ses_copy", profile: profile)
            OCLaunchSnapshot.remove(profile: profile)
        }
        let session = try OCSession(raw: ["id": "ses_copy", "title": "Tide log", "location": ["directory": "/fixture"]])
        let rows = try replies(1...5)
        let place = OCReadingPlace(lines: [.init(row: "reply_2", offset: 0, height: 40)], width: 466)
        OCConversationCopy.save(session.id, profile: profile, messages: rows, children: [],
                                readingPlace: place, transcriptEndMessage: "reply_5")
        let copy = try #require(await OCConversationCopy.load(session.id, profile: profile))

        let atEnd = OCThread(client: workspace.client, session: session, profile: profile)
        atEnd.transcriptEndMessage = "reply_5"
        atEnd.beginLoadingConversationCopy()
        atEnd.finishLoadingConversationCopy(copy)
        #expect(atEnd.readingPlace == nil, "A reader at the end was given a stale reading place.")
        #expect(atEnd.transcriptEndMessage == "reply_5")
        atEnd.deactivate()

        let choseLatest = OCThread(client: workspace.client, session: session, profile: profile)
        choseLatest.beginLoadingConversationCopy()
        choseLatest.keepCurrentTranscriptPosition()
        choseLatest.finishLoadingConversationCopy(copy)
        #expect(choseLatest.timelineRows.map(\.id) == rows.map(\.id))
        #expect(choseLatest.readingPlace == nil && choseLatest.transcriptEndMessage == nil,
                "The copy still supplies rows, not a place the reader has already left.")
        choseLatest.deactivate()

        let fresh = OCThread(client: workspace.client, session: session, profile: profile)
        fresh.beginLoadingConversationCopy()
        fresh.finishLoadingConversationCopy(copy)
        #expect(fresh.readingPlace?.message == "reply_2")
        #expect(fresh.transcriptEndMessage == nil, "A saved copy set both a reading place and an end.")
        fresh.deactivate()
    }

    /// Leaving while the newest reply is still streaming drops the finished reply as the seen end.
    @Test func leavingWhileAReplyStreamsClearsTheSeenEnd() async throws {
        let session = try OCSession(raw: ["id": "ses_stream_leave", "title": "Tide log", "location": ["directory": "/fixture"]])
        let writing = try row("reply_writing", "assistant", at: 6, ["content": [["type": "text", "text": .string("The tide is")]]])
        let stage = try Stage(session, rows: try replies(1...5) + [writing]) { $0.transcriptEndMessage = "reply_5" }
        defer { stage.close() }
        try await stage.settle()
        let leave = try #require(stage.thread.leavesTranscript)
        leave()
        #expect(stage.thread.transcriptEndMessage == nil,
                "Leaving a streaming reply kept the previous finished reply as the seen end.")
    }

    @Test(arguments: [false, true])
    func completingAReplyAwayFromTheChatDoesNotRememberItAsSeen(background: Bool) async throws {
        let session = try OCSession(raw: ["id": "ses_hidden_completion", "title": "Tide log", "location": ["directory": "/fixture"]])
        let prompt = try row("msg_ask", "user", at: 10, ["text": .string("Check the tide.")])
        let contents: OCValue = ["content": [["type": "text", "text": "The tide is turning."]]]
        let writing = try row("reply_writing", "assistant", at: 15, contents)
        let stage = try Stage(session, rows: [prompt, writing])
        defer { stage.close() }
        try await stage.settle()
        if background { stage.scene.phase = .background }
        else { stage.scene.isVisible = false }
        try await stage.settle()
        #expect(stage.thread.transcriptEndMessage == nil)

        var completed = contents
        completed["finish"] = "stop"
        stage.thread.rows = [prompt, try row("reply_writing", "assistant", at: 15, completed)]
        try await stage.settle()
        #expect(stage.thread.transcriptEndMessage == nil, "A reply that finished offscreen was remembered as seen.")
    }

    @MainActor private final class Stage {
        let scene = ScrollScene()
        let app = OpenCodeApplication()
        let workspace: OCWorkspace
        let thread: OCThread
        let window: NSWindow
        let size: CGSize
        private let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")

        init(_ session: OCSession, rows: [OCMessage], size: CGSize = CGSize(width: 466, height: 678),
             dynamicType: DynamicTypeSize = .large, prepare: (OCThread) -> Void = { _ in }) throws {
            _ = NSApplication.shared
            self.size = size
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [Offline.self]
            let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                                transport: URLSession(configuration: config))
            workspace = OCWorkspace(api: api, profile: "chat-scroll-" + UUID().uuidString)
            workspace.sessions = [session]
            workspace.select(session)
            thread = try #require(workspace.thread)
            thread.rows = rows
            thread.loaded = true
            thread.connected = true
            prepare(thread)
            let bounds = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
            let offscreen = CGPoint(x: bounds.maxX + 1024, y: bounds.maxY + 1024)
            window = NSWindow(contentRect: CGRect(origin: offscreen, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            let host = NSHostingView(rootView: AnyView(Chat(stage: self, dynamicType: dynamicType)))
            host.wantsLayer = true
            window.contentView = host
            window.orderBack(nil)
            _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
            // The real app always holds the workspace it renders a chat for.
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

        func origin() throws -> CGFloat { try transcript().contentView.bounds.minY }

        func maxOrigin() throws -> CGFloat {
            let scroll = try transcript()
            return max(0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height)
        }

        /// A scroll bar or key scroll: the clip view moves without a finger's live-scroll phase.
        func scroll(by distance: CGFloat) throws {
            let scroll = try transcript(), clip = scroll.contentView
            // A raw clip-view move can overshoot; an actual scrollbar cannot.
            let proposed = clip.bounds.offsetBy(dx: 0, dy: distance)
            clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
            scroll.reflectScrolledClipView(clip)
        }

        func swipe(by distance: CGFloat) async throws {
            let scroll = try transcript()
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            try await settle(2)
            try self.scroll(by: distance)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            try await settle(2)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        }

        func scrollToBottom(offsetFromEnd: CGFloat) throws {
            let scroll = try transcript(), clip = scroll.contentView
            let far = NSRect(x: clip.bounds.minX, y: CGFloat.greatestFiniteMagnitude, width: clip.bounds.width, height: clip.bounds.height)
            let end = clip.constrainBoundsRect(far).minY
            clip.scroll(to: CGPoint(x: clip.bounds.minX, y: end - offsetFromEnd))
            scroll.reflectScrolledClipView(clip)
        }

        /// A tiny touch nudge away and back to the same real end, as a bounce without a scrollbar clamp.
        func bounce(by distance: CGFloat) async throws {
            let scroll = try transcript()
            func move(_ delta: CGFloat) {
                let clip = scroll.contentView
                clip.scroll(to: CGPoint(x: clip.bounds.minX, y: clip.bounds.minY + delta))
                scroll.reflectScrolledClipView(clip)
            }
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            try await settle(2)
            move(-distance)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            try await settle(2)
            move(distance)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            try await settle(2)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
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

        func frame(_ id: String) -> CGRect? {
            guard let match = elements().first(where: { $0.accessibilityIdentifier?() == id }),
                  let rect: CGRect = match.accessibilityFrame?(), !rect.isEmpty else { return nil }
            return rect
        }

        func requireFrame(_ id: String, named name: String) throws -> CGRect {
            try #require(frame(id), "Missing frame for \(name).")
        }

        func exists(_ id: String) -> Bool {
            elements().contains { $0.accessibilityIdentifier?() == id }
        }

        func visibleArea() throws -> (top: CGFloat, bottom: CGFloat) {
            let scroll = try transcript(), clip = scroll.contentView
            let screen = window.convertToScreen(clip.convert(clip.bounds, to: nil))
            return (screen.maxY - scroll.contentInsets.top, screen.minY + scroll.contentInsets.bottom)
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
        let dynamicType: DynamicTypeSize
        var body: some View {
            OCChat(app: stage.app, workspace: stage.workspace, thread: stage.thread, showMenu: true,
                   toggleSidebar: {}, editorFocused: .constant(false), isVisible: stage.scene.isVisible)
                .environment(\.scenePhase, stage.scene.phase)
                .environment(\.dynamicTypeSize, dynamicType)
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
