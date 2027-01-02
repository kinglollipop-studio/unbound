import Foundation
import Testing
@testable import OpenCodeKit

struct OCMessageUpdateTests {
    private func updated(_ text: String, _ updates: OCMessageUpdate..., last: Bool = true) -> OCUpdatedText {
        .init(text, updates: updates, last: last)
    }

    @Test func onlyTheSentenceThatIsSettledIsCrossedOut() {
        let result = updated("I need your yes to send the guide. All 21 pages are checked.\n\nPrinting takes a week.",
                             .init(words: "need your yes", now: "Sent to the printer. It arrives on Friday."))
        #expect(result.now?.now == "Sent to the printer. It arrives on Friday.")
        #expect(result.text == "~~I need your yes to send the guide.~~ All 21 pages are checked.\n\nPrinting takes a week.")
        #expect(!result.folds)
    }

    @Test func aFewWordsChangeInTheirSentence() {
        let text = "It arrives on Friday, and I’ll check it."
        let result = updated(text, .init(words: "Friday", now: "Monday"))
        #expect(result.now == nil)
        #expect(result.text == "It arrives on ~~Friday~~ **Monday**, and I’ll check it.")
        // The newest word for the same place counts.
        #expect(updated(text, .init(words: "Friday", now: "Monday"), .init(words: "Friday", now: "Tuesday")).text
                == "It arrives on ~~Friday~~ **Tuesday**, and I’ll check it.")
    }

    @Test func marksNeverCutThroughEmphasisListsOrCode() {
        #expect(updated("**I need your yes. Is Friday fine?** The rest is done.", .init(words: "need your yes", now: "All of it is sent.")).text
                == "~~**I need your yes. Is Friday fine?** The rest is done.~~")
        #expect(updated("- Ask Lena\n- Ask Tom", .init(words: "Ask Tom", now: "Tom said yes to both days.")).text == "- Ask Lena\n- ~~Ask Tom~~")
        #expect(updated("Run it:\n```\nsend guide\n```", .init(words: "send guide", now: "It ran and the guide is out.")).text
                == "Run it:\n```\nsend guide\n```")
        #expect(updated("Version 2.6 e.g. the new one needs your yes. Then I go on.", .init(words: "needs your yes", now: "It’s approved.")).text
                == "~~Version 2.6 e.g. the new one needs your yes.~~ Then I go on.")
    }

    @Test func wordsOverSeveralLinesAreAllCrossedOut() {
        #expect(updated("Shall I:\n- ask Lena\n- ask Tom\n\nThe rest is done.", .init(words: "Shall I:\n- ask Lena\n- ask Tom", now: "Settled.")).text
                == "~~Shall I:~~\n- ~~ask Lena~~\n- ~~ask Tom~~\n\nThe rest is done.")
    }

    @Test func aLongOutdatedMessageFolds() {
        let short = updated("Shall I start on Monday?", .init(words: "", now: "It started.", all: true))
        #expect(!short.folds)
        #expect(short.text == "~~Shall I start on Monday?~~")
        let plan = "First the ten clubs nearby.\n\nThen the next thirty.\n\nShall I start?"
        let long = updated(plan, .init(words: "", now: "All clubs get it on Monday.", all: true))
        #expect(long.folds)
        #expect(long.text == plan)
        #expect(updated(plan, .init(words: "", now: "All clubs get it on Monday.", all: true), last: false).now == nil)
    }

    @Test func wordsThatAreGoneStillShowTheNewState() {
        let result = updated("The cover is blue.", .init(words: "something else entirely that isn’t here", now: "The cover is chosen."))
        #expect(result.now?.now == "The cover is chosen.")
        #expect(result.text == "The cover is blue.")
    }

    @Test func aMenuPreviewShowsTheWordingOnScreenNow() {
        let sentence = "I need your yes to send the guide. All 21 pages are checked."
        let changed = OCUpdatedText(sentence, updates: [.init(words: "need your yes", now: "Sent to the printer.")], last: true)
        #expect(OCMessageView.menuPreviewText(sentence, updated: changed).contains("Sent to the printer."))

        let original = "It arrives on Friday."
        let small = OCUpdatedText(original, updates: [.init(words: "Friday", now: "Monday")], last: true)
        #expect(OCMessageView.menuPreviewText(original, updated: small).contains("Monday"))

        let plan = "First the ten clubs nearby.\n\nThen the next thirty.\n\nShall I start?"
        let folded = OCUpdatedText(plan, updates: [.init(words: "", now: "All clubs get it on Monday.", all: true)], last: true)
        #expect(folded.folds)
        #expect(OCMessageView.menuPreviewText(plan, updated: folded) == "All clubs get it on Monday.")

        #expect(OCMessageView.menuPreviewText(sentence, updated: nil) == sentence)
    }

    @Test func aQuoteOnlyBubbleStillHasPreviewText() {
        let quote = OCReplyTo(messageID: "msg_previous", partID: "msg_previous", mine: false, text: "Check the guide.", date: nil)
        #expect(OCMessageView.menuPreviewText("", updated: nil, quote: quote) == "Unbound: Check the guide.")
        #expect(OCMessageView.menuPreviewText("Short note", updated: nil, quote: quote) == "Short note")
        #expect(OCMessageView.menuPreviewText("", updated: nil) == "")
    }

    @Test func onlyWhatAnUpdateChangedMoves() throws {
        let text = "It arrives on **Friday**, and Lena checks it. I need your yes. **The rest** is done."
        let first = OCMessageUpdate(words: "Friday", now: "Monday")
        let one = updated(text, first), two = updated(text, first, .init(words: "need your yes", now: "It’s approved."))
        let id = UUID()

        let small = try #require(OCCrossing(id, from: nil, to: one))
        #expect(small.crossed == ["Friday"] && small.added == ["Monday"])
        let parts = try #require(small.parts(of: OCTranscriptBlock.styled(one.text)))
        #expect(parts.map(\.words) == ["It arrives on ", "Friday", " ", "Monday", ", and Lena checks it. I need your yes. The rest is done."])

        // What the first one crossed out stays still, and bold words behind the old ones aren't new.
        let next = try #require(OCCrossing(id, from: one, to: two))
        #expect(next.crossed == ["I need your yes."] && next.added.isEmpty)
        let later = try #require(next.parts(of: OCTranscriptBlock.styled(two.text)))
        #expect(later.count { if case .crossed = $0 { true } else { false } } == 1)
        #expect(!later.contains { if case .added = $0 { true } else { false } })
        #expect(OCCrossing(id, from: two, to: two) == nil)
        #expect(next.parts(of: "Something else") == nil)
    }

    @Test func anUpdateMovesInOnceAndEndsAsItStays() {
        #expect(OCUpdateMovement.line(0.15) == 0 && OCUpdateMovement.line(0.71) == 1)
        #expect(OCUpdateMovement.opening(0.5) == 0 && OCUpdateMovement.opening(0.93) == 1)
        #expect(OCUpdateMovement.word(0.6) == 0 && OCUpdateMovement.word(1.01) == 1)
        #expect(OCUpdateMovement.check(0.75) == 0 && OCUpdateMovement.check(OCUpdateMovement.duration) == 1)
        let largest = stride(from: 0, through: OCUpdateMovement.duration, by: 0.01).map(OCUpdateMovement.check).max() ?? 0
        #expect(largest > 1.1 && largest <= 1.15)
    }

    @Test func aFinishedCallIsTheRecord() throws {
        func row(_ id: String, status: OCValue, message: OCValue = "msg_old", now: OCValue = "Sent.") throws -> OCMessage {
            try OCMessage(raw: ["id": .string(id), "type": "assistant", "content": [[
                "type": "tool", "id": "call", "name": "update_message",
                "state": ["status": status, "metadata": [OCMessageUpdate.key: [["messageID": message, "words": "your yes", "now": now, "by": "agent"],
                                                                                           ["messageID": "msg_other", "words": "a day", "now": now, "by": "L1"]]]]
            ]]])
        }
        let found = OCMessageUpdate.read([try row("msg_1", status: "completed"), try row("msg_2", status: "running"),
                                          try row("msg_3", status: "completed", now: "  "), try row("msg_4", status: "completed", now: "It arrived.")])
        #expect(found.keys.sorted() == ["msg_old", "msg_other"])
        #expect(found["msg_old"]?.map(\.now) == ["Sent.", "It arrived."])
        #expect(found["msg_old"]?.first?.words == "your yes")
    }
}

private extension OCCrossing.Part {
    var words: String {
        switch self {
        case .kept(let words), .crossed(let words), .added(let words): String(words.characters)
        }
    }
}
