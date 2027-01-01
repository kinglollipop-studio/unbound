import Foundation
import Testing
@testable import OpenCodeKit

struct OCReplyToTests {
    private func reply(_ text: String, mine: Bool = false) -> OCReplyTo {
        .init(messageID: "msg_ideas", partID: "msg_ideas-0", mine: mine, text: text, date: nil)
    }

    @Test func theModelReadsTheQuoteBeforeTheAnswer() {
        #expect(reply("First\n\nSecond").prompt("Skip this.")
                == "In reply to your message:\n> First\n> \n> Second\n\nSkip this.")
        #expect(reply("Hello", mine: true).prompt("").hasPrefix("In reply to my message:\n> Hello"))
    }

    @Test(arguments: ["Skip this.", "", "> A line that starts like a quote", "Two\n\nparts"])
    func theAppShowsTheQuoteAndTheWordsApart(words: String) throws {
        let quote = reply("> Already quoted\nPlain")
        let row: OCValue = ["metadata": [OCReplyTo.key: quote.metadata]]
        let found = try #require(OCReplyTo.read(row, text: quote.prompt(words)))
        #expect(found.words == words)
        #expect(found.reply == quote)
        let queued: OCValue = ["payload": ["metadata": [OCReplyTo.key: quote.metadata]]]
        #expect(OCReplyTo.read(queued, text: quote.prompt(words))?.words == words)
    }

    @Test(arguments: ["", " \n\t", "Thanks."])
    func textActionsUseTheSendersWords(words: String) throws {
        let quote = reply("See the attached note.")
        let raw: OCValue = ["id": "msg_reply", "type": "user", "text": .string(quote.prompt(words)),
                            "metadata": [OCReplyTo.key: quote.metadata],
                            "files": [["name": "note.txt", "uri": "data:text/plain,Example"]]]
        let message = try OCMessage(raw: raw)
        let sent = OCSentText.read(raw, text: try #require(message.text))
        #expect(message.files.count == 1 && sent.reply == quote)
        #expect(OCMessageView.hasBubble(message, sender: nil))
        #expect(OCMessageView.hasActionText(sent.shown) == (words == "Thanks."))
    }

    @Test func typedTextIsNeverTakenForAQuote() {
        #expect(OCReplyTo.read([:], text: reply("Hello").prompt("Yes")) == nil)
    }

    @Test func aLongMessageKeepsItsStartAndEnd() {
        let quote = reply("Start" + String(repeating: "a", count: 3_000) + "Should I?").quote
        #expect(quote.hasPrefix("Start"))
        #expect(quote.hasSuffix("Should I?"))
        #expect(quote.count < 1_250)
    }

    @Test func aSavedDraftKeepsItsQuote() throws {
        var draft = OCDraftFile()
        draft.text = "Skip this."
        draft.replyTo = reply("Hello")
        #expect(try JSONDecoder().decode(OCDraftFile.self, from: JSONEncoder().encode(draft)) == draft)
        #expect(OCOutgoing(id: "msg_1", text: "Yes", files: []).sentText == "Yes")
    }

    @Test func aFailedAttachmentOnlyMessageHasNoTextToCopy() {
        let file = OCComposeFile(name: "note.txt", mime: "text/plain", data: Data("fixture".utf8))
        let attachment = OCOutgoing(id: "msg_file", text: "", files: [file])
        let withPaste = OCOutgoing(id: "msg_paste", text: "Read this:", files: [file], pastes: [OCPastedText("Full note.")])
        #expect(attachment.copyableText == nil)
        #expect(withPaste.copyableText == "Read this:\n\nFull note.")
    }
}
