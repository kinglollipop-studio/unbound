import SwiftUI
import Testing
@testable import OpenCodeKit

struct OCReplyRevealTests {
    @Test @MainActor func moreKeysDoNotRepublishTheActiveBurst() async throws {
        @MainActor final class Changes { var count = 0 }
        let changes = Changes()
        let typing = OCReplyTyping()
        typing.pressed()
        #expect(typing.active)
        withObservationTracking { _ = typing.active } onChange: {
            MainActor.assumeIsolated { changes.count += 1 }
        }
        typing.pressed()
        typing.pressed()
        #expect(changes.count == 0)
        let deadline = ContinuousClock.now + .seconds(3)
        while typing.active, .now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        #expect(!typing.active && changes.count == 1)
    }

    @Test func theRecentKeyOnlyChangesTheLiveRevealInterval() {
        let now = ContinuousClock.now
        #expect(OCReplyReveal.frameInterval(writing: true, lastKey: nil, now: now) == .milliseconds(16))
        #expect(OCReplyReveal.frameInterval(writing: true, lastKey: now - .milliseconds(125), now: now) == .milliseconds(32))
        #expect(OCReplyReveal.frameInterval(writing: true, lastKey: now - .milliseconds(250), now: now) == .milliseconds(32))
        #expect(OCReplyReveal.frameInterval(writing: true, lastKey: now - .milliseconds(999), now: now) == .milliseconds(32))
        #expect(OCReplyReveal.frameInterval(writing: true, lastKey: now - .seconds(1), now: now) == .milliseconds(16))
        #expect(OCReplyReveal.frameInterval(writing: true, lastKey: now + .milliseconds(1), now: now) == .milliseconds(16))
        #expect(OCReplyReveal.frameInterval(writing: false, lastKey: now, now: now) == .milliseconds(16))
    }

    @Test func theLastNativeWordDoesNotWaitForAnotherRevealFrame() throws {
        let layout = OCReplyLayout("The last **native** word is here.")
        let piece = try #require(layout.pieces.first)
        let early = OCReplyReveal(existing: 0)
        #expect(early.moving(piece, revealing: true, finalCount: layout.count) == early)
        #expect(early.moving(piece, revealing: false, finalCount: layout.count) == nil)
        var finished = early
        finished.finish(layout.count)
        #expect(finished.moving(piece, revealing: true, finalCount: layout.count) == nil)
    }

    @Test func aLongFinalNativeChunkDoesNotAppearAsOneBlock() throws {
        let prefix = "The chart is checked."
        let layout = OCReplyLayout(prefix + "\n\nThe lantern is off, the paper chart is filed, and the last ferry has cleared the harbor.")
        let last = try #require(layout.pieces.last)
        var reveal = OCReplyReveal(existing: 0)
        reveal.finish(OCReplyLayout(prefix).count)
        #expect(reveal.visible(of: last.count, from: last.start) < last.count)

        let finishing = try #require(reveal.moving(last, revealing: false, finalCount: layout.count))
        let start = finishing.visible(of: last.count, from: last.start)
        let halfway = finishing.finishing(layout.count, after: 0.12)
        let visible = halfway.visible(of: last.count, from: last.start)
        #expect(start < visible && visible < last.count)
        // A pause or disconnect isn't a successful finish. It shows what has arrived immediately.
        #expect(halfway.moving(last, revealing: false) == nil)
        let end = finishing.finishing(layout.count, after: 0.25)
        #expect(end.finished(layout.count) && end.opacity(at: layout.count - 1) == 1)
    }

    @Test func wordsAppearEvenlyWhileOpenCodeSendsThemInSteps() {
        var reveal = OCReplyReveal(existing: 10)
        var steps: [Double] = []
        // Forty letters every tenth of a second, drawn sixty times a second.
        for frame in 0..<240 {
            let received = 40 * (frame / 6 + 1)
            let before = reveal.edge
            reveal.advance(1.0 / 60, count: received)
            if frame > 60 { steps.append(reveal.edge - before) }
        }
        // Without this, one frame in six would show forty letters and the others none.
        #expect(steps.allSatisfy { $0 > 4 && $0 < 10 })
    }

    @Test func theLastWordsFinishAndAnUnderwayReplyIsShownAtOnce() {
        var reveal = OCReplyReveal(existing: 0)
        for _ in 0..<60 { reveal.advance(1.0 / 60, count: 40) }
        #expect(reveal.finished(40) && reveal.opacity(at: 39) == 1)
        #expect(OCReplyReveal(existing: 900).finished(900))
        #expect(!OCReplyReveal(existing: 12).finished(12))
    }

    @Test func aShortReplyStaysVisibleAfterTheAppWasAway() {
        var reveal = OCReplyReveal(existing: 0)
        reveal.finish(40)
        reveal.advance(1.0 / 60, count: 60)
        #expect(reveal.opacity(at: 39) == 1 && !reveal.finished(60))
    }

    @Test func onlyTheNewestLettersAreFaint() throws {
        let layout = OCReplyLayout("One **bold** paragraph.\n\n```sh\nls\n```\nAnother one.")
        #expect(layout.pieces.map(\.count) == [19, 2, 12] && layout.count == 33)
        var reveal = OCReplyReveal(existing: 0)
        while reveal.edge < 10 { reveal.advance(1.0 / 120, count: layout.count) }
        let first = try #require(layout.pieces.first)
        let shown = try #require(first.words(at: reveal, ink: .black))
        #expect(shown.characters.count >= 10 && shown.characters.count < first.count)
        #expect(String(shown.characters) == String("One bold paragraph.".prefix(shown.characters.count)))
        #expect(shown.runs.contains { $0.foregroundColor != nil })
        #expect(reveal.visible(of: 12, from: 21) == 0)
    }

    @Test(arguments: [
        ("A **bol", "A **bol**"), ("A **bold*", "A **bold**"), ("A **bold**", "A **bold**"), ("A **", "A "),
        ("Run `ls -", "Run `ls -`"), ("Run `", "Run "), ("See [the notes](https://exa", "See the notes"),
        ("See [the notes](https://example.com)", "See [the notes](https://example.com)"), ("Plain words", "Plain words"),
        ("**Done**\nNext `ste", "**Done**\nNext `ste`"), ("Compared:\n| Name | Co", "Compared:"),
        ("Compared:\n| Name | Cost |\n| --", "Compared:"),
    ])
    func unfinishedMarksStayOutOfSight(_ text: String, _ shown: String) {
        #expect(OCReplyLayout.closingMarks(text) == shown)
    }

    @Test func newWordsExtendOnlyTheTextTheyBelongTo() throws {
        let reply = try OCMessage(raw: ["id": "msg_1", "type": "assistant", "content": [
            ["type": "reasoning", "text": ""], ["type": "text", "text": "Hello"],
        ]])
        #expect(reply.showing("Hello there", at: 0)?.parts.last?.text == "Hello there")
        #expect(reply.showing("Hel", at: 0) == reply)
        #expect(reply.showing("Another try", at: 0) == nil)
        #expect(reply.showing("Hello there", at: 1) == nil)
    }

    @Test func emojiCombiningMarksAndRightToLeftTextRevealWithoutSplittingClusters() throws {
        let text = "Hi 👨‍👩‍👧‍👦🇺🇸👍🏽 e\u{0301} مَرْحَبًا\n\n```txt\n👨‍👩‍👧‍👦 مَرْحَبًا\n```"
        let layout = OCReplyLayout(text)
        let prose = try #require(layout.pieces.first)
        let proseText = String(try #require(prose.words).characters)
        var reveal = OCReplyReveal(existing: 0)
        for _ in 0..<400 where !reveal.finished(layout.count) {
            reveal.advance(1.0 / 120, count: layout.count)
            let shown = try #require(prose.words(at: reveal, ink: .black))
            let visible = reveal.visible(of: prose.count, from: prose.start)
            #expect(shown.characters.count == visible)
            #expect(String(shown.characters) == String(proseText.prefix(visible)))
        }
        #expect(reveal.finished(layout.count) && prose.words(at: reveal, ink: .black) == prose.words)

        // Combining marks and ZWJ emoji split across deltas still extend via UTF-8 prefix matching.
        let combining = try OCMessage(raw: ["id": "msg_u", "type": "assistant", "content": [
            ["type": "text", "text": "e"],
            ["type": "tool", "id": "call_1", "name": "read", "state": ["status": "completed"]],
            ["type": "text", "text": "👨"],
        ]])
        let accented = try #require(combining.showing("e\u{0301}", at: 0))
        #expect(accented.parts[0].text == "e\u{0301}" && accented.parts[2].text == "👨")
        let family = try #require(accented.showing("👨\u{200D}👩\u{200D}👧", at: 1))
        #expect(family.parts[0].text == "e\u{0301}" && family.parts[2].text == "👨\u{200D}👩\u{200D}👧")
        #expect(combining.showing("e\u{0301}", at: -1) == nil)
    }

    @Test(arguments: [
        ("A **bold   ", "A **bold**"),
        ("See [a](https://a.com) and [b](https://b", "See [a](https://a.com) and b"),
        ("Use `x` and **bol", "Use `x` and **bol**"),
        ("A *", "A "),
        ("**first\nsecond", "**first\nsecond"),
        ("", ""),
        ("Hi\n", "Hi\n"),
    ])
    func closingMarksHandlesTrailingSpacesLinksAndNewlines(_ text: String, _ shown: String) {
        #expect(OCReplyLayout.closingMarks(text) == shown)
    }

    @Test func revealHandlesClampedStepsShrinkingCountAndMultiplePieces() throws {
        var reveal = OCReplyReveal(existing: 0)
        reveal.advance(-1, count: 10)
        #expect(reveal.edge == 0)
        reveal.advance(10, count: 100)
        // A single step clamps elapsed time to 0.1 s instead of jumping to the end.
        #expect(reveal.edge > 0 && !reveal.finished(100))

        let layout = OCReplyLayout("First block\n\n```sh\necho hi\n```")
        let first = try #require(layout.pieces.first)
        let second = try #require(layout.pieces.last)
        var multi = OCReplyReveal(existing: 0)
        while multi.edge < 8 { multi.advance(1.0 / 120, count: layout.count) }
        #expect(multi.visible(of: second.count, from: second.start) == 0)
        while !multi.isSettled(first.count, from: first.start) { multi.advance(1.0 / 120, count: layout.count) }
        #expect(!multi.isSettled(second.count, from: second.start))

        // Shrinking the count (for example when closingMarks drops link syntax) stays in bounds and settles.
        var shrinking = OCReplyReveal(existing: 0)
        while shrinking.edge < 15 { shrinking.advance(1.0 / 120, count: 20) }
        #expect(shrinking.visible(of: 10, from: 0) == 10)
        for _ in 0..<120 { shrinking.advance(1.0 / 60, count: 10) }
        #expect(shrinking.finished(10))
        shrinking.finish(50)
        #expect(shrinking.finished(50) && shrinking.isSettled(50, from: 0))
    }

    @Test func childIndexMatchesDetectsTaskLinksAddedToAPart() throws {
        let child = try OCSession(raw: ["id": "child", "parentID": "root", "title": "Review"])
        let message = try OCMessage(raw: ["id": "msg_1", "type": "assistant", "content": [
            ["type": "text", "text": "I’ll check."],
        ]])
        let launch = try OCMessage(raw: ["id": "msg_2", "type": "assistant", "content": [[
            "type": "tool", "id": "call_1", "name": "subagent",
            "state": ["input": [:], "status": "completed", "metadata": ["sessionID": "child"], "content": []],
        ]]])
        let before = OCTranscriptChildIndex(messages: [message], children: [child], parentID: "root")
        let after = OCTranscriptChildIndex(messages: [message, launch], children: [child], parentID: "root")
        #expect(after["msg_1-0"].map(\.id) == ["child"])
        #expect(!before.matches(after, for: message))
        #expect(!after.matches(before, for: message))

        let report = try OCMessage(raw: [
            "id": "msg_r", "type": "synthetic",
            "metadata": ["source": "subagent", "childID": "child", "state": "completed"],
        ])
        let answer = try OCMessage(raw: ["id": "msg_3", "type": "assistant", "content": [
            ["type": "text", "text": "See Review for details."],
        ]])
        let unlinked = OCTranscriptChildIndex(messages: [report, answer], children: [], parentID: "root")
        let linked = OCTranscriptChildIndex(messages: [report, answer], children: [child], parentID: "root")
        #expect(linked.replyLinks(for: "msg_3-0").count == 1)
        #expect(!unlinked.matches(linked, for: answer))
        #expect(!linked.matches(unlinked, for: answer))
    }
}
