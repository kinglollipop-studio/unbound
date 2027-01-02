#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor @Observable private final class ChatReturnScene {
    var phase = ScenePhase.active
    var size = CGSize.zero
    var isVisible = true
    /// How often the conversation was put together.
    @ObservationIgnored var looks = 0
    var canBePressed = false
}

@MainActor @Suite(.serialized)
struct OCChatReturnTests {
    @Test func lateInternalRowsDoNotRestoreTheOldReplyLead() async throws {
        let (session, children, taskLine) = try taskFixture()
        var conversation: [OCMessage] = []
        for i in 1...20 {
            try conversation.append(row("user_\(i)", "user", at: 2 * i - 1, ["text": .string("Check marker \(i).")]))
            let paragraphs = i == 20
                ? (1...7).map { "Section \($0). A field recorder checked the quiet bay and wrote down the tide." }
                : ["The tide log is ready."]
            try conversation.append(row("reply_\(i)", "assistant", at: 2 * i,
                                        ["finish": "stop", "content": [["type": "text",
                                          "text": .string((["Reading marker \(i)."] + paragraphs).joined(separator: "\n\n"))]]]))
        }
        let refreshed = try conversation + reports(7, after: 1000) + [taskLine] + reports(8, after: 3000)

        // An independently opened chat with all the rows already present gives
        // the actual end. AppKit's scroll bounds alone include the overlay.
        let end: CGFloat
        do {
            let reference = try Stage(session, rows: refreshed, children: children)
            defer { reference.close() }
            try await reference.settle()
            end = try reference.origin()
        }

        let stage = try Stage(session, rows: Array(conversation.dropLast()))
        defer { stage.close() }
        try await stage.settle()
        stage.thread.rows = conversation // A real arrival installs a leading reply.
        try await stage.settle()
        let before = try stage.origin()
        // The refreshed layout must extend the end, whether it shows one
        // collapsed disclosure or several.
        try #require(end - before > 1)

        stage.scene.phase = .inactive
        try await stage.settle()
        stage.scene.phase = .background
        try await stage.settle()
        stage.scene.phase = .active
        try await stage.settle()
        #expect(try abs(stage.origin() - before) <= 1)

        stage.thread.childSessions = children
        stage.thread.rows = refreshed
        try await stage.settle()
        #expect(try abs(stage.origin() - end) <= 1)
    }

    @Test func aNewOversizedReplyAfterRestartOpensAtItsFirstLine() async throws {
        let session = try OCSession(raw: ["id": "ses_restart", "title": "Tide log",
                                        "location": ["directory": "/fixture"]])
        let cached = try (1...20).map { index in
            try row("reply_\(index)", "assistant", at: index,
                    ["finish": "stop", "content": [["type": "text", "text": .string("Reading marker \(index).")]]])
        }
        let text = (1...42).map { "Section \($0). The recorder measured another tide." }.joined(separator: "\n\n")
        let long = try row("next", "assistant", at: 21,
                           ["finish": "stop", "content": [["type": "text", "text": .string(text)]]])
        let firstLine: CGFloat
        do {
            let reference = try Stage(session, rows: cached)
            defer { reference.close() }
            try await reference.settle()
            let before = try reference.origin()
            reference.thread.rows = cached + [long]
            try await reference.settle()
            firstLine = try await reference.settledOrigin()
            try #require(firstLine - before > 100)
        }

        let before = try Stage(session, rows: cached)
        defer { before.close() }
        try await before.settle()
        before.workspace.saveSnapshot(waiting: true)
        let snapshot = try #require(await OCLaunchSnapshot.load(profile: before.workspace.profile))
        #expect(snapshot.transcriptEndMessage == cached.last?.id)

        let reopened = try Stage(session, rows: [], snapshot: snapshot)
        defer { reopened.close() }
        try await reopened.settle()
        reopened.thread.rows = cached + [long]
        reopened.thread.loaded = true
        reopened.thread.connected = true
        try await reopened.settle()
        let reopenedLine = try await reopened.settledOrigin()
        #expect(abs(firstLine - reopenedLine) <= 1,
                "The live reply starts at \(firstLine); after restart it starts at \(reopenedLine).")
    }

    /// The message box appears together with the chat. That isn't someone typing below a reply they have read.
    @Test(arguments: [8, 11, 14, 17, 20])
    func aNewReplyOfAboutTheScreensHeightOpensAtItsFirstLine(_ sections: Int) async throws {
        let session = try session("about")
        let cached = try (1...20).map { index in
            try row("reply_\(index)", "assistant", at: index,
                    ["finish": "stop", "content": [["type": "text", "text": .string("Reading marker \(index).")]]])
        }
        let text = (1...sections).map { "Section \($0). The recorder measured another tide." }.joined(separator: "\n\n")
        let new = try row("next", "assistant", at: 21, ["finish": "stop", "content": [["type": "text", "text": .string(text)]]])
        let line: CGFloat
        do {
            let watched = try Stage(session, rows: cached)
            defer { watched.close() }
            try await watched.settle()
            watched.thread.rows = cached + [new]
            try await watched.settle()
            line = try await watched.settledOrigin()
        }
        let before = try Stage(session, rows: cached)
        defer { before.close() }
        try await before.settle()
        before.workspace.saveSnapshot(waiting: true)
        let snapshot = try #require(await OCLaunchSnapshot.load(profile: before.workspace.profile))
        let opened = try Stage(session, rows: [], snapshot: snapshot)
        defer { opened.close() }
        opened.thread.rows = cached + [new]
        opened.thread.loaded = true
        opened.thread.connected = true
        try await opened.settle()
        let shown = try await opened.settledOrigin()
        #expect(abs(shown - line) <= 1, "It opened at \(shown), and someone watching saw it from \(line).")
    }

    enum LiveReply: CaseIterable {
        case alreadyFinished, finishingAtLatest, growingAtCompletion
    }

    @Test(arguments: LiveReply.allCases)
    func completionKeepsTheFirstLineLimitOnlyUntilTheReplyIsSeen(_ delivery: LiveReply) async throws {
        let session = try OCSession(raw: ["id": "ses_live_reaction", "title": "Weather log",
                                         "location": ["directory": "/fixture"]])
        let history = try (1...20).map { index in
            try row("reply_\(index)", "assistant", at: index,
                    ["finish": "stop", "content": [["type": "text", "text": "The station is ready."]]])
        }
        let paragraphs = (1...19).map { "Wind reading \($0)." }
        let svg = """
        ```svg
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 360 166">
        <rect width="360" height="166" fill="#eeffff"/>
        </svg>
        ```
        """
        let words = (paragraphs.prefix(10) + [svg] + paragraphs.dropFirst(10)).joined(separator: "\n\n")
        let content: OCValue = [["type": "text", "text": .string(words)]]
        let reply = try row("station", "assistant", at: 21, ["finish": "stop", "content": content])
        let partial = (paragraphs.prefix(10) + [svg] + paragraphs.dropFirst(10).dropLast()).joined(separator: "\n\n")
        let pending: OCValue = delivery == .growingAtCompletion
            ? [["type": "text", "text": .string(partial)]] : content
        let writing = try row(reply.id, "assistant", at: 21, ["content": pending])
        let target = try OCReactionTarget(messageID: reply.id, partID: #require(reply.parts.first).id)
        let reaction = try row("thumbs", "synthetic", at: 22, ["text": "👍",
                     "metadata": OCReactions.metadata("👍", removed: false, on: target)])
        let size = CGSize(width: 393, height: 1_072)
        let completed = history + [reply]
        let reacted = try completed + [reaction] + (delivery == .growingAtCompletion ? reports(1, after: 23) : [])
        let afterReaction: CGFloat
        let beforeReaction: CGFloat
        do {
            let reference = try Stage(session, rows: completed, size: size)
            defer { reference.close() }
            try await reference.settle()
            beforeReaction = try await reference.settledOrigin()
        }
        do {
            let reference = try Stage(session, rows: reacted, size: size)
            defer { reference.close() }
            try await reference.settle()
            afterReaction = try await reference.settledOrigin()
        }
        try #require(afterReaction - beforeReaction > 20, "The rendered reaction must extend the end.")
        let stage = try Stage(session, rows: history, size: size)
        defer { stage.close() }
        try await stage.settle()
        stage.thread.rows = history + [delivery == .alreadyFinished ? reply : writing]
        try await stage.settle()
        if delivery == .finishingAtLatest {
            stage.thread.rows = completed
            try await stage.settle()
        }
        let before = try await stage.settledOrigin()
        if delivery == .growingAtCompletion {
            try #require(before < beforeReaction - 10, "The unfinished reply must be shorter in the first layout.")
            stage.thread.rows = reacted
            try await stage.settle()
            let after = try await stage.settledOrigin()
            #expect(after > before + 10, "The view must reveal the newly completed words.")
            #expect(after < afterReaction - 10,
                    "The completed reply must still start above the disclosure: got \(after); the end is \(afterReaction).")
            return
        }
        try #require(abs(before - beforeReaction) <= 2,
                     "Start at the true end of the completed reply: got \(before), expected \(beforeReaction).")
        stage.thread.rows = reacted
        #expect(stage.thread.reactions[target] == "👍")
        try await stage.settle()
        let after = try await stage.settledOrigin()
        #expect(abs(after - afterReaction) <= 2,
                "The same reply led to \(after); the end with the reaction is \(afterReaction).")
    }

    @Test(arguments: [true, false])
    func aReplyThatGrowsWhileAwayKeepsItsFirstLine(finished: Bool) async throws {
        let session = try OCSession(raw: ["id": "ses_growing_reply", "title": "Tide log",
                                        "location": ["directory": "/fixture"]])
        let history = try (1...20).map { index in
            try row("reply_\(index)", "assistant", at: index,
                    ["finish": "stop", "content": [["type": "text", "text": .string("Reading marker \(index).")]]])
        }
        func reply(_ text: String, finished: Bool) throws -> OCMessage {
            var raw: OCValue = ["content": [["type": "text", "text": .string(text)]]]
            if finished { raw["finish"] = "stop" }
            return try row("growing", "assistant", at: 21, raw)
        }
        let short = try reply("The recorder took a new measurement.", finished: false)
        let text = (["The recorder took a new measurement."] + (1...42).map {
            "Section \($0). The recorder measured another tide."
        }).joined(separator: "\n\n")
        let long = try reply(text, finished: finished)

        let firstLine: CGFloat
        do {
            let reference = try Stage(session, rows: history)
            defer { reference.close() }
            try await reference.settle()
            let before = try reference.origin()
            if !finished { reference.thread.active = [session.id] }
            reference.thread.rows = history + [long]
            firstLine = try await reference.settledOrigin { $0 > before + 100 }
        }
        let end: CGFloat
        do {
            let reference = try Stage(session, rows: history + [long])
            defer { reference.close() }
            if !finished { reference.thread.active = [session.id] }
            try await reference.settle()
            end = try reference.origin()
        }
        try #require(end - firstLine > 200, "The grown reply must extend well below the viewport.")

        let stage = try Stage(session, rows: history)
        defer { stage.close() }
        try await stage.settle()
        stage.thread.active = [session.id]
        stage.thread.rows = history + [short]
        try await stage.settle()
        try #require(stage.origin() < firstLine, "The unfinished reply must start smaller than the viewport.")
        stage.scene.phase = .inactive
        try await stage.settle()
        stage.scene.phase = .background
        try await stage.settle()
        if finished { stage.thread.active = [] }
        stage.thread.rows = history + [long]
        try await stage.settle()
        stage.scene.phase = .active
        let returned = try await stage.settledOrigin("return to the first line at \(firstLine), not the end at \(end)") {
            abs($0 - firstLine) <= 1
        }
        #expect(abs(returned - firstLine) <= 1, "Return showed offset \(returned); reply starts at \(firstLine) and ends at \(end).")
    }

    @Test func theLineBeingReadStaysForEveryWayBack() async throws {
        let session = try OCSession(raw: ["id": "ses_reading", "title": "Tide log", "location": ["directory": "/fixture"]])
        func reply(_ index: Int, paragraphs: Int = 6) throws -> OCMessage {
            let text = (1...paragraphs).map {
                "Section \($0) of day \(index). A field recorder checked the quiet bay, wrote down the tide and walked back along the shore."
            }.joined(separator: "\n\n")
            return try row("reply_\(index)", "assistant", at: index, ["finish": "stop", "content": [["type": "text", "text": .string(text)]]])
        }
        var rows = try (1...40).map { try reply($0) }
        let upright = CGSize(width: 466, height: 678)
        let stage = try Stage(session, rows: rows, size: upright) {
            $0.readingPlace = .init(lines: [.init(row: "reply_20", offset: 40, height: 400)], width: 466)
        }
        defer { stage.close() }
        // The reader scrolled up here on an earlier visit.
        try await stage.settle()
        let start = try await stage.settledOrigin(), height = try stage.height()
        try #require(height - start > 3_000, "It must open at the saved line, not at the end.")

        // Something above and something below it grow.
        rows[4] = try reply(5, paragraphs: 14)
        stage.thread.rows = rows
        try await stage.settle()
        let moved = try await stage.settledOrigin(), growth = try stage.height() - height
        try #require(growth > 200)
        #expect(abs(moved - start - growth) <= 1, "\(growth) more above moved the line by \(moved - start).")
        rows[30] = try reply(31, paragraphs: 14)
        rows.append(try reply(41))
        stage.thread.rows = rows
        try await stage.settle()
        #expect(try await abs(stage.settledOrigin() - moved) <= 1)

        try await stage.resize(to: CGSize(width: 844, height: 420))
        #expect(try stage.origin() < moved - 200, "Wider lines need less height.")
        try await stage.resize(to: upright)
        #expect(try await abs(stage.settledOrigin() - moved) <= 1)

        stage.scene.phase = .background
        try await stage.settle()
        stage.workspace.saveSnapshot(waiting: true)
        let snapshot = try #require(await OCLaunchSnapshot.load(profile: stage.workspace.profile))
        let kept = try #require(snapshot.readingPlace?.lines.first { $0.row == "reply_20" })
        #expect(abs(kept.offset - 40) <= 1, "It kept \(kept).")
        let reopened = try Stage(session, rows: [], snapshot: snapshot, size: upright)
        defer { reopened.close() }
        try await reopened.settle()
        reopened.thread.rows = rows
        reopened.thread.loaded = true
        reopened.thread.connected = true
        try await reopened.settle()
        // A new start may lay out other rows above, so compare with a conversation opened at that very line.
        let reference = try Stage(session, rows: rows, size: upright) {
            $0.readingPlace = .init(lines: [.init(row: "reply_20", offset: 40, height: 400)], width: 466)
        }
        defer { reference.close() }
        try await reference.settle()
        #expect(try await abs(reopened.settledOrigin() - reference.settledOrigin()) <= 1)
    }

    /// The closed phone has shorter lines and so a much longer page. The end must be on screen from the first frames.
    @Test(arguments: [true, false])
    func openingAndClosingThePhoneKeepsTheEnd(whileAway: Bool) async throws {
        let session = try OCSession(raw: ["id": "ses_folding", "title": "Tide log", "location": ["directory": "/fixture"]])
        let rows = try (1...30).map { index in
            let text = (1...5).map {
                "Section \($0) of day \(index). A field recorder checked the quiet bay, wrote down the tide and walked back along the shore."
            }.joined(separator: "\n\n")
            return try row("reply_\(index)", "assistant", at: index, ["finish": "stop", "content": [["type": "text", "text": .string(text)]]])
        }
        let closed = CGSize(width: 466, height: 678), open = CGSize(width: 951, height: 669), upright = CGSize(width: 669, height: 951)
        var ends: [CGFloat: CGFloat] = [:]
        for size in [closed, open, upright] {
            let reference = try Stage(session, rows: rows, size: size)
            defer { reference.close() }
            try await reference.settle()
            ends[size.width] = try await reference.settledOrigin()
        }
        try #require(ends[466]! - ends[951]! > 1_000)

        let stage = try Stage(session, rows: rows, size: closed)
        defer { stage.close() }
        try await stage.settle()
        for size in [open, closed, upright, closed] {
            if whileAway {
                stage.scene.phase = .inactive
                try await stage.settle()
                stage.scene.phase = .background
                try await stage.settle()
            }
            try await stage.resize(to: size, frames: 4)
            let end = try #require(ends[size.width])
            for _ in 0..<24 {
                #expect(try abs(stage.origin() - end) <= 1, "At \(size) the end is at \(end).")
                try await stage.settle(1)
            }
            stage.scene.phase = .active
            try await stage.settle()
            #expect(try abs(stage.origin() - end) <= 1)
        }
    }

    private func replies(_ range: ClosedRange<Int>, paragraphs: Int = 3, weight: Int = 0) throws -> [OCMessage] {
        try range.map { index in
            let text = (1...paragraphs).map {
                "Section \($0) of day \(index). A field recorder checked the quiet bay, wrote down the tide and walked back along the shore."
            }.joined(separator: "\n\n")
            var raw: OCValue = ["finish": "stop", "content": [["type": "text", "text": .string(text)]]]
            if weight > 0 { raw["trace"] = .string(String(repeating: "x", count: weight)) }
            return try row("reply_\(index)", "assistant", at: index, raw)
        }
    }

    /// Left with the first line of a reply 40 points above the edge.
    private func place(_ index: Int, next: Bool = false) -> OCReadingPlace {
        .init(lines: [.init(row: "reply_\(index)", offset: 40, height: 400)]
              + (next ? [.init(row: "reply_\(index + 1)", offset: -200, height: 400)] : []), width: 466)
    }

    private func session(_ name: String) throws -> OCSession {
        try OCSession(raw: ["id": .string("ses_" + name), "title": "Tide log", "location": ["directory": "/fixture"]])
    }

    @Test func aLongConversationLaysOutOnlyWhatIsNearTheLine() async throws {
        let session = try session("far_back"), rows = try replies(1...500)
        let stage = try Stage(session, rows: rows) { $0.readingPlace = place(100) }
        defer { stage.close() }
        try await stage.settle()
        let line = try await stage.settledOrigin(), height = try stage.height()
        #expect(height < 14_000, "500 replies are about 150,000 points, and \(height) were laid out.")
        #expect(height - line > 1_500, "There must be more to read below.")

        // Whoever scrolls on always finds more, up to the end.
        let deadline = ContinuousClock.now + .seconds(60)
        while try stage.gap() > 60 || stage.height() < 100_000, .now < deadline {
            try stage.scroll(by: 500)
            try await stage.settle(3)
        }
        let end = try await stage.settledOrigin()
        #expect(try stage.gap() <= 60)
        #expect(try stage.height() > 100_000)
        // What was already there didn't move, and nothing is left out.
        stage.thread.rows = rows + (try replies(501...501))
        try await stage.settle()
        #expect(try await stage.settledOrigin() >= end)
    }

    /// Reaching the bottom of the part that is laid out is not the end of the whole conversation.
    @Test func scrollbarToTheEndOfALaidOutSliceDoesNotJumpToTheWholeEnd() async throws {
        let session = try session("slice_end"), rows = try replies(1...500)
        let stage = try Stage(session, rows: rows) { $0.readingPlace = place(100) }
        defer { stage.close() }
        try await stage.settle()
        let height = try stage.height()
        try #require(height < 14_000, "The fixture must only lay out near the reading line.")
        try stage.scroll(by: 100_000)
        try await stage.settle()
        #expect(stage.thread.readingPlace != nil,
                "A scroll bar reaching the end of the laid-out slice erased the reading place.")
        let after = try stage.height()
        #expect(after < 60_000,
                "It jumped to the whole conversation: \(after) of 150,000 points laid out.")
    }

    @Test func nothingIsLaidOutBehindTheTasks() async throws {
        let session = try session("behind")
        // So much fits on this screen that it can't all be there before the tasks open.
        let stage = try Stage(session, rows: replies(1...500), size: CGSize(width: 466, height: 1_600)) { $0.readingPlace = place(100) }
        defer { stage.close() }
        try await stage.settle(6)
        stage.scene.isVisible = false
        try await stage.settle()
        let height = try stage.height(), looks = stage.scene.looks
        try await stage.settle(80)
        #expect(stage.scene.looks - looks <= 1, "It was put together \(stage.scene.looks - looks) more times out of sight.")
        #expect(try stage.height() == height)

        // Back in the conversation, there is soon enough to scroll on again.
        stage.scene.isVisible = true
        try await stage.settle(160)
        #expect(try stage.height() > height + 1_000)
    }

    @Test func aHardFlickUpwardFindsRowsThatAreAlreadyThere() async throws {
        let session = try session("upward"), stage = try Stage(session, rows: replies(1...500)) { $0.readingPlace = place(300) }
        defer { stage.close() }
        try await stage.settle()
        let start = try await stage.settledOrigin()
        // The first swipe leaves less above than the next one can cover.
        try await stage.swipe(by: 1_600 - start)
        try await stage.settle(60)
        let room = try await stage.settledOrigin()
        #expect(room > 4_000, "Only \(room) points are above, though more messages are on this device.")
    }

    @Test func theNewestMessageIsOneTapAwayFromFarBack() async throws {
        let session = try session("newest"), rows = try replies(1...500)
        let gap: CGFloat
        do {
            let reference = try Stage(session, rows: Array(rows.suffix(60)))
            defer { reference.close() }
            try await reference.settle()
            gap = try reference.gap()
        }
        let stage = try Stage(session, rows: rows) { $0.readingPlace = place(100) }
        defer { stage.close() }
        try await stage.settle()
        stage.app.showLatest()
        try await stage.settle()
        #expect(try abs(stage.gap() - gap) <= 1, "At the end \(gap) points are left below.")
        #expect(try stage.height() < 20_000)
        #expect(stage.thread.readingPlace == nil)
        stage.thread.rows = rows + (try replies(501...501, paragraphs: 1))
        try await stage.settle()
        #expect(try abs(stage.gap() - gap) <= 1)
    }

    /// A quote of the project's plan names the plan, not a message that can be found in the chat.
    @Test func aPlanQuoteIsNotOfferedAsAMessageLink() async throws {
        let session = try session("planquote")
        let quote = OCReplyTo(messageID: "plan:L1", partID: "plan:L1", mine: false, text: "Garden shed", date: nil)
        let ask = try row("ask", "user", at: 1, ["text": .string(quote.prompt("Start later.")),
                                                   "metadata": [OCReplyTo.key: quote.metadata]])
        let stage = try Stage(session, rows: [ask], canBePressed: true)
        defer { stage.close() }
        try await stage.settle()
        try #require(stage.exists("message.quote.ask"), "The plan quote is missing.")
        #expect(try !stage.performsPress("message.quote.ask"), "Tapping the plan quote tries to find a message.")
    }

    @Test func openingOnePartDoesNotInvalidateEveryBubble() async throws {
        let session = try session("equality")
        let reply = try row("reply", "assistant", at: 1, ["finish": "stop", "content": [["type": "text", "text": "Reading marker."]]])
        let stage = try Stage(session, rows: [reply])
        defer { stage.close() }
        let child = OCTranscriptChildIndex(messages: [reply], children: [], parentID: session.id)
        let reads = OCTranscriptDecisionReads()
        func bubble(_ expanded: Set<String>, _ selected: String?) -> OCMessageView {
            OCMessageView(inspect: { _ in }, message: reply, expanded: .constant(expanded), selecting: .constant(selected),
                          expandedKeys: expanded, selectedKey: selected, reading: {}, taskIndex: child,
                          workspace: stage.workspace, thread: stage.thread, reads: reads, activeChildren: [],
                          connected: true, archived: false, isVisible: true, writing: false, followUps: [],
                          onFollowUp: { _ in }, openChild: { _ in })
        }
        let partID = try #require(reply.parts.first).id
        let plain = bubble([], nil)
        #expect(plain == bubble(["another-message"], nil), "Opening another message rebuilt this bubble.")
        #expect(plain == bubble([], "another-message"), "Selecting text in another message rebuilt this bubble.")
        #expect(plain != bubble([partID], nil))
        #expect(plain != bubble([], partID))
    }

    @Test func everyBubbleDisclosureBelongsToItsOwnBubble() async throws {
        let session = try session("disclosures")
        let user = try row("user", "user", at: 1, ["text": .string("Hello.")])
        let reply = try row("reply", "assistant", at: 2, ["finish": "stop", "content": [["type": "text", "text": .string("Reading marker.")]]])
        let folded = try row("folded", "assistant", at: 3, ["finish": "stop", "content": [["type": "text",
            "text": .string(String(repeating: "Old words on the page. ", count: 12))]]])
        let switched = try row("switched", "model-switched", at: 4, ["model": ["providerID": "p", "id": "spare"]])
        let handoff = try row("handoff", "assistant", at: 5, ["finish": "stop", "content": [["type": "text", "text": "The worker finished."]]])
        let handoffAnchor = "tool-anchor-7"
        let handoffPart = try #require(handoff.parts.first)
        let notes = [OCInternalMessages.Note(id: handoffPart.id, sourceMessage: handoff.id,
                                            text: "Handoff text", position: 0, offset: 0, handoff: handoffAnchor)]
        let updates = [OCMessageUpdate(words: "", now: "Now replaced.", all: true)]
        let fallback = try #require(OCFallbackChange(["at": .number(Decimal(10)), "from": ["providerID": "p", "id": "old"],
            "fromName": "Old", "to": ["providerID": "p", "id": "spare"], "toName": "Spare", "reason": "limit"]))
        let stage = try Stage(session, rows: [user, reply, folded, switched, handoff])
        defer { stage.close() }
        let reads = OCTranscriptDecisionReads()
        func bubble(_ message: OCMessage, _ expanded: Set<String> = [], _ selected: String? = nil,
                    updates: [OCMessageUpdate] = [], fallback: OCFallbackChange? = nil,
                    notes: [OCInternalMessages.Note] = []) -> OCMessageView {
            let child = OCTranscriptChildIndex(messages: [message], children: [], parentID: session.id)
            return OCMessageView(inspect: { _ in }, message: message, expanded: .constant(expanded), selecting: .constant(selected),
                                 expandedKeys: expanded, selectedKey: selected, reading: {}, taskIndex: child,
                                 workspace: stage.workspace, thread: stage.thread, reads: reads, activeChildren: [],
                                 connected: true, archived: false, isVisible: true, writing: false, updates: updates,
                                 fallback: fallback, followUps: [], onFollowUp: { _ in }, openChild: { _ in },
                                 handoffNotes: notes)
        }
        #expect(bubble(user) != bubble(user, [user.id]), "A user row's own disclosure was missed.")
        let replyPart = try #require(reply.parts.first).id
        #expect(bubble(reply) != bubble(reply, [replyPart]))
        #expect(bubble(reply) != bubble(reply, [], replyPart))
        let foldedPart = try #require(folded.parts.first).id
        #expect(bubble(folded, updates: updates) != bubble(folded, ["earlier-" + foldedPart], updates: updates),
                "A folded update's disclosure was missed.")
        #expect(bubble(switched, fallback: fallback) != bubble(switched, ["switch-" + switched.id], fallback: fallback),
                "A model switch disclosure was missed.")
        #expect(bubble(handoff, notes: notes) != bubble(handoff, ["handoff-" + handoffAnchor], notes: notes),
                "A handoff disclosure anchored to its tool part was missed.")
        #expect(bubble(handoff, notes: notes) == bubble(handoff, ["handoff-somewhere-else", "another-message"], notes: notes))
        #expect(bubble(folded, updates: updates) == bubble(folded, ["earlier-other"], updates: updates))
    }

    @Test func aQuoteLeadsToItsMessageWhenThatIsNotLaidOut() async throws {
        let session = try session("quote")
        var rows = try replies(1...500)
        let quote = OCReplyTo(messageID: "reply_50", partID: "reply_50-0", mine: false, text: "Section 1 of day 50.", date: nil)
        rows.insert(try row("ask", "user", at: 300, ["text": .string(quote.prompt("Does that still hold?")),
                                                     "metadata": [OCReplyTo.key: quote.metadata]]), at: 300)
        let stage = try Stage(session, rows: rows, canBePressed: true) {
            $0.readingPlace = .init(lines: [.init(row: "ask", offset: -200, height: 80)], width: 466)
        }
        defer { stage.close() }
        try await stage.settle()
        try #require(stage.height() < 20_000, "The quoted message must not be laid out yet.")
        try stage.press("message.quote.ask")
        try await stage.settle(160)
        let messages = try #require(stage.thread.readingPlace?.messages)
        #expect(messages.contains("reply_50"), "It went to \(messages).")
    }

    @Test func quotingABackgroundReplyDoesNotHideItsArtifactCard() async throws {
        let received = try quoteHandoff()
        let text = "I’ll make a sample."
        let receipt = try row("delivery", "assistant", at: 2, ["finish": "tool-calls", "content": [
            ["type": "text", "text": .string(text)],
            ["type": "tool", "name": "opencode_artifact_create", "id": "publish", "state": [
                "status": "completed", "metadata": ["unboundArtifact": ["id": "art_sample", "title": "Sample"]],
            ]],
        ]])
        let reply = try row("answer", "assistant", at: 3, ["finish": "stop", "content": [
            ["type": "text", "text": "The sample is ready."],
        ]])
        let rows = [received, receipt, reply]
        let stage = try Stage(session("quote_delivery"), rows: rows, canBePressed: true)
        defer { stage.close() }
        try await stage.settle()
        try #require(stage.count("message.artifact.art_sample") == 1)

        stage.thread.rows = rows + [try quoteAnswer(to: receipt, partID: receipt.parts[0].id, text: text)]
        try await stage.settle()
        #expect(stage.count("message.quote.ask") == 1)
        #expect(stage.count("message.artifact.art_sample") == 1)
    }

    @Test func quotingAFoldedQuietNoteDoesNotTurnItIntoAReplyBubble() async throws {
        let received = try quoteHandoff()
        let text = "I checked the sample."
        let quiet = try row("quiet", "assistant", at: 2, ["finish": "stop", "content": [
            ["type": "text", "text": .string(text + "\n\n<quiet>No update.</quiet>")],
        ]])
        let idle = try row("idle", "idle", at: 3, ["outcome": "succeeded"])
        let rows = [received, quiet, idle]
        let stage = try Stage(session("quote_quiet"), rows: rows, canBePressed: true)
        defer { stage.close() }
        try await stage.settle()
        let bubble = "message.bubble." + quiet.parts[0].id
        try #require(stage.count("message.agent.received") == 1)
        try #require(stage.count(bubble) == 0)

        stage.thread.rows = rows + [try quoteAnswer(to: quiet, partID: quiet.parts[0].id, text: text)]
        try await stage.settle()
        #expect(stage.count("message.quote.ask") == 1)
        #expect(stage.count(bubble) == 0)
    }

    @Test func quotingAFoldedHandoffDoesNotShowASecondCopy() async throws {
        let received = try quoteHandoff()
        let step = try row("step", "assistant", at: 2, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "I’ll read the receipt."],
            ["type": "tool", "name": "read", "id": "read", "state": ["status": "completed"]],
        ]])
        let reply = try row("answer", "assistant", at: 3, ["finish": "stop", "content": [
            ["type": "text", "text": "The sample passed."],
        ]])
        let rows = [received, step, reply]
        let stage = try Stage(session("quote_handoff"), rows: rows, canBePressed: true)
        defer { stage.close() }
        try await stage.settle()
        try #require(stage.count("message.agent.received") == 1)

        stage.thread.rows = rows + [try quoteAnswer(to: received, partID: received.id, text: "The sample is ready.")]
        try await stage.settle()
        #expect(stage.count("message.quote.ask") == 1)
        #expect(stage.count("message.agent.received") == 1)

        try stage.press("message.quote.ask")
        try await stage.settle()
        #expect(stage.count("message.agent.received") == 1)
    }

    private func quoteHandoff() throws -> OCMessage {
        try row("received", "user", at: 1, ["text": "The sample is ready.",
                                           "metadata": ["sessionOrigin": ["sessionID": "ses_worker"]]])
    }

    private func quoteAnswer(to message: OCMessage, partID: String, text: String) throws -> OCMessage {
        let quote = OCReplyTo(messageID: message.id, partID: partID, mine: false, text: text, date: nil)
        return try row("ask", "user", at: 20, ["text": .string(quote.prompt("Thanks.")),
                                               "metadata": [OCSessionClient.ownerKey: true, OCReplyTo.key: quote.metadata]])
    }

    @Test func aPlaceFarBackInAHeavyConversationIsThereAfterARestart() async throws {
        let session = try session("heavy"), rows = try replies(1...300, weight: 12_000)
        let stage = try Stage(session, rows: rows) { $0.readingPlace = place(60) }
        defer { stage.close() }
        try await stage.settle()
        stage.workspace.saveSnapshot(waiting: true)
        let snapshot = try #require(await OCLaunchSnapshot.load(profile: stage.workspace.profile))
        #expect(snapshot.messages.contains { $0["id"].string == "reply_60" })

        let reopened = try Stage(session, rows: [], snapshot: snapshot)
        defer { reopened.close() }
        try await reopened.settle()
        #expect(try await reopened.settledOrigin() > 1_000)
        #expect(try reopened.gap() > 1_500, "It must open at the line, not at the end.")
    }

    enum Beginning: CaseIterable { case newest, messageBox }

    @Test(arguments: Beginning.allCases)
    func aPlaceThatIsFoundTooLateMovesNobody(_ beginning: Beginning) async throws {
        let session = try session("late"), rows = try replies(1...80)
        let stage = try Stage(session, rows: Array(rows.suffix(30))) {
            $0.older = "earlier"
            $0.connected = false
            $0.readingPlace = place(20)
        }
        defer { stage.close() }
        try await stage.settle()
        let gap = try stage.gap()
        switch beginning {
        case .newest: stage.app.showLatest()
        case .messageBox:
            stage.window.makeKeyAndOrderFront(nil)
            stage.thread.composer.replyTo = .init(messageID: "reply_80", partID: "reply_80-0", mine: false, text: "Section 1", date: nil)
        }
        try await stage.settle()
        #expect(stage.thread.readingPlace == nil)
        stage.thread.rows = rows
        try await stage.settle()
        #expect(try await abs(stage.settledGap() - gap) <= 100, "It left the end for the old line.")
    }

    /// The server can answer before the copy on this device has been read, and nothing is shown until then.
    @Test(arguments: [false, true])
    func theLineIsFoundWhenTheServerAnswersBeforeTheCopyIsRead(placeIsInTheCopy: Bool) async throws {
        let session = try session("copy"), rows = try replies(1...300)
        let stage = try Stage(session, rows: []) { $0.connected = false }
        defer { stage.close() }
        // The workspace has read its own copy by now, and there is none.
        for _ in 0..<200 where !stage.thread.historyVisibilityReady { try await stage.settle(1) }
        try #require(stage.thread.historyVisibilityReady)
        OCConversationCopy.save(session.id, profile: stage.workspace.profile, messages: Array(rows.suffix(20)), children: [],
                                readingPlace: placeIsInTheCopy ? place(100) : nil)
        let copy = try #require(await OCConversationCopy.load(session.id, profile: stage.workspace.profile))
        defer { OCLaunchSnapshot.remove(profile: stage.workspace.profile) }

        stage.thread.beginLoadingConversationCopy()
        stage.thread.readingPlace = placeIsInTheCopy ? nil : place(100)
        stage.thread.rows = rows
        stage.thread.connected = true
        try await stage.settle(60)
        #expect(stage.thread.timelineRows.isEmpty)
        stage.thread.finishLoadingConversationCopy(copy)
        try await stage.settle()
        _ = try await stage.settledOrigin()
        #expect(stage.thread.readingPlace?.message == "reply_100")
        #expect(try stage.gap() > 1_000, "It must open at the line, not at the end.")
    }

    @Test func aDeletedLineLeavesTheNextOneInItsPlace() async throws {
        let session = try session("deleted"), rows = try replies(1...60).filter { $0.id != "reply_20" }
        let stage = try Stage(session, rows: rows) { $0.readingPlace = place(20, next: true) }
        defer { stage.close() }
        try await stage.settle()
        let line = try await stage.settledOrigin()
        #expect(try stage.gap() > 1_500, "It must be at the next reply, not at the end.")

        // The same distance above that reply as when it was left.
        let reference = try Stage(session, rows: rows) {
            $0.readingPlace = .init(lines: [.init(row: "reply_21", offset: -200, height: 400)], width: 466)
        }
        defer { reference.close() }
        try await reference.settle()
        #expect(try await abs(reference.settledOrigin() - line) <= 1)
    }

    /// The short lines are as tall at any width, so the one being read can't move at all. Only the prose below them does.
    @Test func aLineOfTheReadersOwnLongMessageStaysWhenTheScreenTurns() async throws {
        let session = try session("own")
        let short = (1...40).map { "- Buoy \($0): calm" }
        let prose = Array(repeating: "A field recorder checked the quiet bay, wrote down the tide and walked back along the shore.", count: 40)
        let own = try row("own", "user", at: 0, ["text": .string((short + [prose.joined(separator: " ")]).joined(separator: "\n"))])
        let upright = CGSize(width: 466, height: 678), stage = try Stage(session, rows: [own] + replies(1...12), size: upright) {
            $0.readingPlace = .init(lines: [.init(row: "own", part: "own.0.29", offset: 5, height: 16), .init(row: "own", offset: 480, height: 1_400)], width: 466)
        }
        defer { stage.close() }
        try await stage.settle()
        let line = try await stage.settledOrigin()
        try #require(line > 300)
        try await stage.resize(to: CGSize(width: 844, height: 420))
        let turned = try await stage.settledOrigin()
        #expect(abs(turned - line) <= 2, "It moved by \(turned - line).")
        try await stage.resize(to: upright)
        #expect(try await abs(stage.settledOrigin() - line) <= 1)
    }

    /// On a phone, a picture or artifact over the whole screen takes the conversation out of the window for a while.
    @Test func theLineStaysAfterSomethingCoveredTheWholeScreen() async throws {
        let session = try session("covered")
        var rows = try replies(1...60)
        let stage = try Stage(session, rows: rows) { $0.readingPlace = place(30) }
        defer { stage.close() }
        try await stage.settle()
        let line = try await stage.settledOrigin(), height = try stage.height()
        let chat = stage.window.contentView
        stage.window.contentView = NSView()
        try await stage.settle()
        stage.window.contentView = chat
        try await stage.settle()
        #expect(try await abs(stage.settledOrigin() - line) <= 1)

        // The line is still known: something above it grows, and it stays where it is.
        rows[4] = try replies(5...5, paragraphs: 12)[0]
        stage.thread.rows = rows
        try await stage.settle()
        let growth = try stage.height() - height
        try #require(growth > 200)
        #expect(try await abs(stage.settledOrigin() - line - growth) <= 1)
        stage.scene.phase = .background
        try await stage.settle()
        #expect(stage.thread.readingPlace?.row == "reply_30")
    }

    /// The Chat button leaves a covering or beside artifact without moving the line being read or the draft.
    @Test(arguments: [true, false])
    func theConversationButtonLeavesTheArtifactAtTheSameLine(covered: Bool) async throws {
        let session = try session("conversation_button")
        var rows = try replies(1...60)
        let stage = try Stage(session, rows: rows)
        defer { stage.close() }
        stage.thread.readingPlace = place(30)
        try await stage.settle()
        let line = try await stage.settledOrigin(), height = try stage.height()
        stage.thread.composer.text = "Half a thought"
        let item = OCArtifactItem(location: .init(directory: "/fixture", title: "Project"),
                                  file: .init(path: "Artifacts/Note.md", isDirectory: false))
        stage.app.workspace = stage.workspace
        stage.app.open(.artifact(item))
        let chat = stage.window.contentView
        if covered {
            stage.window.contentView = NSView()
            try await stage.settle()
        }
        stage.app.choose(.chat, room: .init(hasSideRoom: !covered))
        #expect(stage.app.windowPresentation(in: nil)?.artifact == nil && stage.app.latestRequests == 0)
        if covered {
            stage.window.contentView = chat
            try await stage.settle()
        }
        #expect(try await abs(stage.settledOrigin() - line) <= 1)
        #expect(stage.thread.composer.text == "Half a thought")
        #expect(stage.thread.readingPlace?.row == "reply_30")

        rows[4] = try replies(5...5, paragraphs: 12)[0]
        stage.thread.rows = rows
        try await stage.settle()
        let growth = try stage.height() - height
        try #require(growth > 200)
        #expect(try await abs(stage.settledOrigin() - line - growth) <= 1)
    }

    private func reports(_ count: Int, after start: Int) throws -> [OCMessage] {
        try (1...count).map { index in
            try row("report_\(start + index)", "synthetic", at: start + index,
                    ["text": .string("Checked sample \(index)."),
                     "metadata": ["source": "subagent", "childID": "ses_other", "state": "completed"]])
        }
    }

    private func taskFixture() throws -> (OCSession, [OCSession], OCMessage) {
        let session = try OCSession(raw: ["id": "ses_chat", "title": "Tide log",
                                        "location": ["directory": "/fixture"]])
        let children = try (1...7).map { index in
            try OCSession(raw: ["id": .string("ses_task_\(index)"), "parentID": "ses_chat",
                                "title": .string("Sample \(index)")])
        }
        let tasks: [OCValue] = [["type": "text", "text": "<tool-call-note></tool-call-note>"]]
            + children.enumerated().map { index, child in
                ["type": "tool", "name": "subagent", "id": .string("task_\(index)"),
                 "state": ["input": .object([:]), "metadata": ["sessionID": .string(child.id)], "status": "completed"]]
            }
        let taskLine = try row("taskLine", "assistant", at: 2000, ["finish": "tool-calls", "content": .array(tasks)])
        return (session, children, taskLine)
    }

    private func row(_ id: String, _ type: String, at time: Int, _ data: OCValue) throws -> OCMessage {
        var raw = data
        raw["id"] = .string(id)
        raw["type"] = .string(type)
        raw["time"] = ["created": .number(Decimal(time)), "completed": .number(Decimal(time))]
        return try OCMessage(raw: raw)
    }

    private struct Chat: View {
        let stage: Stage

        var body: some View {
            OCChat(app: stage.app, workspace: stage.workspace, thread: stage.thread, showMenu: true,
                   toggleSidebar: {}, editorFocused: Binding(get: { stage.scene.looks += 1; return false }, set: { _ in }),
                   isVisible: stage.scene.isVisible)
                .environment(\.scenePhase, stage.scene.phase)
                .environment(\.accessibilityEnabled, stage.scene.canBePressed)
                .frame(width: stage.scene.size.width, height: stage.scene.size.height)
        }
    }

    @MainActor private final class Stage {
        let scene = ChatReturnScene()
        let app = OpenCodeApplication()
        let workspace: OCWorkspace
        let thread: OCThread
        let window: NSWindow

        init(_ session: OCSession, rows: [OCMessage], children: [OCSession] = [],
             snapshot: OCLaunchSnapshot? = nil, size: CGSize = CGSize(width: 466, height: 678), canBePressed: Bool = false,
             prepare: (OCThread) -> Void = { _ in }) throws {
            _ = NSApplication.shared
            (scene.size, scene.canBePressed) = (size, canBePressed)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [Offline.self]
            let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                                transport: URLSession(configuration: config))
            workspace = OCWorkspace(api: api, profile: "chat-return-" + UUID().uuidString, snapshot: snapshot)
            if snapshot == nil {
                workspace.sessions = [session]
                workspace.select(session)
            }
            thread = try #require(workspace.thread)
            if snapshot == nil {
                thread.rows = rows
                thread.childSessions = children
                thread.loaded = true
                thread.connected = true
            }
            // The window can draw as soon as it is there, and a conversation that was shown at its end stays there.
            prepare(thread)
            window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -6_000, y: 0), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: Chat(stage: self))
            window.orderFrontRegardless()
            // The real app always holds the workspace it renders a chat for.
            app.workspace = workspace
        }

        func settle(_ frames: Int = 28) async throws {
            for _ in 0..<frames {
                try await layoutFrame()
            }
        }

        func settledOrigin(_ description: String = "settle", when ready: (CGFloat) -> Bool = { _ in true }) async throws -> CGFloat {
            var stable = 0
            var previous = try origin()
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                try await layoutFrame()
                let next = try origin()
                stable = ready(next) && abs(next - previous) < 0.25 ? stable + 1 : 0
                if stable == 5 { return next }
                previous = next
            }
            throw OCError("The transcript did not \(description); last offset \(previous).")
        }

        private func layoutFrame() async throws {
            window.contentView?.layoutSubtreeIfNeeded()
            window.contentView?.displayIfNeeded()
            CATransaction.flush()
            try await Task.sleep(for: .milliseconds(12))
        }

        func resize(to size: CGSize, frames: Int = 28) async throws {
            window.setContentSize(size)
            scene.size = size
            try await settle(frames)
        }

        func origin() throws -> CGFloat { try transcript().contentView.bounds.minY }

        func height() throws -> CGFloat { try #require(transcript().documentView).frame.height }

        /// How much of the page is below the screen.
        func gap() throws -> CGFloat {
            let scroll = try transcript()
            return try #require(scroll.documentView).frame.height - scroll.contentView.bounds.maxY
        }

        func settledGap() async throws -> CGFloat {
            _ = try await settledOrigin()
            return try gap()
        }

        func scroll(by distance: CGFloat) throws {
            let scroll = try transcript(), clip = scroll.contentView
            let end = try #require(scroll.documentView).frame.height - clip.bounds.height
            clip.scroll(to: CGPoint(x: clip.bounds.minX, y: min(end, clip.bounds.minY + distance)))
            scroll.reflectScrolledClipView(clip)
        }

        /// Scrolls like a reader, whose swipe begins and ends.
        func swipe(by distance: CGFloat) async throws {
            let scroll = try transcript()
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            try await settle(2)
            try self.scroll(by: distance)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            try await settle(2)
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        }

        private func element(_ id: String) -> AnyObject? {
            let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:"), app = NSApplication.shared
            _ = app.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
            defer { _ = app.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
            var seen = Set<ObjectIdentifier>()
            func find(_ node: Any) -> AnyObject? {
                let element = node as AnyObject
                guard seen.insert(ObjectIdentifier(element)).inserted else { return nil }
                if element.accessibilityIdentifier?() == id { return element }
                for child in (element.accessibilityChildren?() ?? nil) ?? [] {
                    if let found = find(child) { return found }
                }
                return nil
            }
            return window.contentView.flatMap(find)
        }

        func exists(_ id: String) -> Bool {
            element(id) != nil
        }

        /// Whether a control would act when activated by VoiceOver or a press helper.
        func performsPress(_ id: String) throws -> Bool {
            let found = try #require(element(id), "\(id) isn't on screen.")
            return found.accessibilityPerformPress?() == true
        }

        /// Presses a button by its accessibility identifier.
        func press(_ id: String) throws {
            try withElements(id) { elements in
                let button = try #require(elements.first, "\(id) isn't on screen.")
                #expect(button.accessibilityPerformPress?() == true)
            }
        }

        func count(_ id: String) -> Int { withElements(id) { $0.count } }

        private func withElements<T>(_ id: String, _ use: ([AnyObject]) throws -> T) rethrows -> T {
            // Without this, the Mac leaves the buttons in a scrolling page out.
            let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:"), app = NSApplication.shared
            _ = app.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
            defer { _ = app.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
            var seen = Set<ObjectIdentifier>()
            func find(_ node: Any) -> [AnyObject] {
                let element = node as AnyObject
                guard seen.insert(ObjectIdentifier(element)).inserted else { return [] }
                if element.accessibilityIdentifier?() == id { return [element] }
                return ((element.accessibilityChildren?() ?? nil) ?? []).flatMap(find)
            }
            return try use(window.contentView.map(find) ?? [])
        }

        private func transcript() throws -> NSScrollView {
            func transcript(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView, scroll.frame.height > 300 { return scroll }
                return view.subviews.lazy.compactMap(transcript).first
            }
            return try #require(window.contentView.flatMap(transcript))
        }

        func close() {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            workspace.deactivate()
            OCLaunchSnapshot.remove(profile: workspace.profile)
        }
    }

    private final class Offline: URLProtocol {
        override static func canInit(with request: URLRequest) -> Bool { true }
        override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
        override func stopLoading() {}
    }
}
#endif
