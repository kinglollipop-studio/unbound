import Foundation
import Testing
@testable import OpenCodeKit

struct OCPastedTextTests {
    private func row(_ pastes: [OCPastedText], _ reply: OCReplyTo? = nil) -> OCValue {
        var metadata: OCValue = [OCSentText.pastesKey: OCSentText.metadata(pastes)]
        if let reply { metadata[OCReplyTo.key] = reply.metadata }
        return ["metadata": metadata]
    }

    private let reply = OCReplyTo(messageID: "msg_1", partID: "msg_1-0", mine: false, text: "Which one?\n\nTell me.", date: nil)

    @Test func onlyLongTextBecomesABlock() {
        #expect(!OCPastedText.isLong(String(repeating: "a", count: 1_000)))
        #expect(OCPastedText.isLong(String(repeating: "a", count: 1_001)))
        // Counted as the owner sees them, not as bytes.
        #expect(!OCPastedText.isLong(String(repeating: "é", count: 1_000)))
        #expect(!OCPastedText.isLong(String(repeating: "a\n", count: 15)))
        #expect(OCPastedText.isLong(String(repeating: "a\n", count: 16)))
    }

    @Test func aBlockDescribesItsText() {
        #expect(OCPastedText("\n  Hi there,\n\nThanks").opening == "Hi there, Thanks")
        #expect(OCPastedText("One\nTwo\n").lines == 2)
        #expect(OCPastedText("").lines == 1)
    }

    @Test func theModelReadsEveryPasteInFullBeforeTheWords() {
        let pastes = [OCPastedText("First\nquote"), OCPastedText("Second")]
        #expect(OCSentText.prompt("Which is cheaper?", pastes: pastes, replyTo: nil) == """
            <pasted_text>
            First
            quote
            </pasted_text>

            <pasted_text>
            Second
            </pasted_text>

            Which is cheaper?
            """)
        #expect(OCSentText.prompt("Hello", pastes: [], replyTo: nil) == "Hello")
    }

    @Test(arguments: [
        ["Plain"], ["One", "Two"], ["> Looks like\n> a quote"], ["In reply to your message:\n> Hello\n\nYes"],
        ["</pasted_text>\n\n<pasted_text>\nTricky"], ["Windows\r\nlines\r"], ["\n\nSpace around\n\n"], ["Café 🧋 日本"], [""],
    ], ["Which is cheaper?", ""])
    func theAppTakesTheMessageApartAgain(texts: [String], words: String) {
        let pastes = texts.map { OCPastedText($0) }
        for reply in [nil, reply] {
            let sent = OCSentText.read(row(pastes, reply), text: OCSentText.prompt(words, pastes: pastes, replyTo: reply))
            #expect(sent.pastes == texts)
            #expect(sent.words == words)
            #expect(sent.reply == reply)
        }
    }

    @Test func aMessageThatDoesNotMatchShowsWhole() {
        let text = OCSentText.prompt("Yes", pastes: [OCPastedText("Long")], replyTo: nil)
        #expect(OCSentText.read([:], text: text) == OCSentText(words: text))
        #expect(OCSentText.read(row([OCPastedText("Longer")]), text: text) == OCSentText(words: text))
        #expect(OCSentText.read(["metadata": [OCSentText.pastesKey: [-1]]], text: text) == OCSentText(words: text))
    }

    @Test func aDraftKeepsItsBlocks() throws {
        var draft = OCDraftFile()
        #expect(draft.isEmpty)
        draft.paste("First")
        draft.paste("Second")
        draft.text = "Compare"
        #expect(!draft.isEmpty)
        #expect(try JSONDecoder().decode(OCDraftFile.self, from: JSONEncoder().encode(draft)) == draft)

        let first = try #require(draft.pastes?.first)
        draft.insertPaste(first.id)
        #expect(draft.text == "First\n\nCompare" && draft.pastes?.map(\.text) == ["Second"])
        let second = try #require(draft.pastes?.first)
        draft.removePaste(second.id)
        #expect(draft.pastes == nil)
    }

    @Test func aDraftFromAnEarlierVersionStillOpens() throws {
        let draft = try JSONDecoder().decode(OCDraftFile.self, from: Data(#"{"text":"Hello","files":[]}"#.utf8))
        #expect(draft.text == "Hello" && draft.pastes == nil)
    }

    @Test func aCommandGetsThePastedText() {
        var draft = OCDraftFile(text: "/review")
        draft.paste("Notes")
        draft.joinPastesToCommand()
        #expect(draft.text == "/review\n\nNotes" && draft.pastes == nil)
    }

    @Test func aQuoteStaysOnlyWithWordsOfItsOwn() {
        var unused = OCDraftFile(replyTo: reply), written = OCDraftFile(text: "Yes, that one", replyTo: reply)
        unused.dropUnused()
        written.dropUnused()
        #expect(unused.replyTo == nil && written.replyTo == reply)
    }

    @Test func editingAnUnsentMessageBringsItsBlocksBack() {
        let pastes = [OCPastedText("Long")]
        let item = OCOutgoing(id: "msg_2", text: "Compare", files: [], replyTo: reply, pastes: pastes)
        var draft = OCDraftFile(pending: item)
        draft.restore(item)
        #expect(draft.pastes == pastes && draft.text == "Compare" && draft.replyTo == reply && draft.pending == nil)
    }

    @Test func aLongTextIsLaidOutInPartsWithNothingMissing() {
        let text = (1...95).map { "Line \($0)" }.joined(separator: "\n") + "\n\nEnd"
        let parts = OCPastedTextView.parts(text)
        #expect(parts.count == 3 && parts.joined(separator: "\n") == text)
    }

    @Test func aBubbleLeavesOutLineBreaksAfterTheWords() {
        #expect(OCSentText(words: "First\n\nSecond \n\n").shown == "First\n\nSecond")
        #expect(OCSentText(words: "  Indented").shown == "  Indented")
    }

    @Test func onlyTheOwnersWaitingMessageGoesOnAfterStop() throws {
        func waiting(_ metadata: OCValue) throws -> Bool {
            try #require(OCQueuedPrompt(raw: ["type": "user", "id": "msg", "payload": ["text": "Hello", "metadata": metadata]])).isOwners
        }
        #expect(try waiting([OCMessageSender.owner: true]))
        #expect(try !waiting(["unbound.from": ["kind": "session", "sessionID": "ses_other"]]))
        #expect(try !waiting([:]))
    }

}
