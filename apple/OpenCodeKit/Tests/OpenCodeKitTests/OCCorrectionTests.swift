import Foundation
import Testing
@testable import OpenCodeKit

struct OCCorrectionTests {
    private func sent(_ text: String, id: String = "msg_old", metadata: OCValue = [OCSessionClient.ownerKey: true],
                      files: [OCValue] = [], agents: [OCValue] = []) throws -> OCMessage {
        try OCMessage(raw: ["id": .string(id), "type": "user", "text": .string(text), "metadata": metadata,
                            "files": .array(files), "agents": .array(agents)])
    }

    private func editing(_ message: OCMessage, in draft: OCDraftFile = .init()) -> OCDraftFile {
        var draft = draft
        draft.edit(message)
        return draft
    }

    /// The message as OpenCode gives it back after it was sent.
    private func stored(_ item: OCOutgoing) throws -> OCMessage { try #require(item.localMessage) }

    private func outgoing(_ draft: OCDraftFile, id: String = "msg_new") -> OCOutgoing {
        OCOutgoing(id: id, text: draft.text, files: draft.files, replyTo: draft.replyTo, pastes: draft.pastes,
                   correction: draft.editing?.correction, kept: draft.editing?.kept)
    }

    @Test func theModelReadsWhichMessageIsReplacedBeforeTheNewWords() throws {
        let correction = OCCorrection(messageID: "msg_old", text: "Paint it red.\n\nToday.", date: nil)
        #expect(correction.prompt("Paint it blue.") == """
        Edited message. This replaces my earlier message, so follow this version and not the old one. The old one said:
        > Paint it red.
        > 
        > Today.

        Paint it blue.
        """)
        let dated = OCCorrection(messageID: "msg_old", text: "Red", date: Date(timeIntervalSince1970: 1_798_000_000))
        #expect(dated.prompt("Blue").hasPrefix("Edited message. This replaces my message from Dec"))
    }

    @Test(arguments: ["Paint it blue.", "> A line that starts like a quote", "Two\n\nparts", "In reply to nobody"])
    func theAppShowsOnlyTheCorrectedWords(words: String) throws {
        var draft = editing(try sent("> Quoted\nPaint it red."))
        draft.text = words
        let message = try stored(outgoing(draft))
        let shown = OCSentText.read(message.raw, text: try #require(message.text))
        #expect(shown.words == words && shown.reply == nil && shown.own == words)
        #expect(message.ownText == words)
        #expect(OCCorrection.replaced(by: message.raw) == "msg_old")
        let queued: OCValue = ["type": "user", "payload": ["text": message.raw["text"], "metadata": message.raw["metadata"]]]
        #expect(OCSentText.read(queued, text: try #require(message.text)).words == words)
        #expect(OCCorrection.replaced(by: queued) == "msg_old")
    }

    @Test func wordsTypedLikeACorrectionStayAsTheyWereTyped() throws {
        let text = OCCorrection(messageID: "msg_old", text: "Red", date: nil).prompt("Blue")
        #expect(OCSentText.read(try sent(text).raw, text: text).words == text)
    }

    @Test func aCorrectionKeepsTheQuoteThePastesAndTheFiles() throws {
        let quote = OCReplyTo(messageID: "msg_question", partID: "msg_question-0", mine: false, text: "Which color?", date: nil)
        let paste = OCPastedText("Line one\n\nLine two")
        let media = "media:" + String(repeating: "a", count: 64)
        let picture: OCValue = ["uri": .string(media), "mime": "image/png", "name": "wall.png"]
        let note: OCValue = ["data": "aGVsbG8=", "mime": "text/plain", "name": "note.txt"]
        let original = try sent(OCSentText.prompt("Red, please.", pastes: [paste], replyTo: quote),
                                metadata: [OCSessionClient.ownerKey: true, OCReplyTo.key: quote.metadata,
                                           OCSentText.pastesKey: OCSentText.metadata([paste])],
                                files: [picture, note], agents: [["name": "explore"]])
        var draft = editing(original)
        #expect(draft.text == "Red, please." && draft.pastes?.map(\.text) == [paste.text] && draft.replyTo?.messageID == "msg_question")
        #expect(draft.mentionedAgents == ["explore"])
        draft.text = "Blue, please."
        let item = outgoing(draft)
        #expect(item.kept?.map(\.uri) == [media, "data:text/plain;base64,aGVsbG8="])
        let shown = try stored(item)
        let words = OCSentText.read(shown.raw, text: try #require(shown.text))
        #expect(words.words == "Blue, please." && words.pastes == [paste.text] && words.reply?.quote == "Which color?")
        #expect(shown.files.map(\.name) == ["wall.png", "note.txt"] && shown.files.map(\.mimeType) == ["image/png", "text/plain"])
    }

    @Test func cancellingGivesTheEarlierDraftBack() throws {
        var before = OCDraftFile()
        before.text = "Half a thought"
        before.files = [OCComposeFile(name: "a.txt", mime: "text/plain", data: Data("a".utf8))]
        before.paste("A long paste")
        before.replyTo = OCReplyTo(messageID: "msg_other", partID: "msg_other", mine: false, text: "Hello", date: nil)
        var draft = editing(try sent("Paint it red."), in: before)
        #expect(draft.text == "Paint it red." && draft.files.isEmpty && draft.pastes == nil && draft.replyTo == nil)
        draft.text = "Paint it blue."
        // Closing the app in between changes nothing.
        draft = try JSONDecoder().decode(OCDraftFile.self, from: JSONEncoder().encode(draft))
        #expect(draft.text == "Paint it blue." && draft.editing?.correction.messageID == "msg_old")
        // Editing another message first doesn't make the first edit the draft.
        draft = editing(try sent("Water the plants.", id: "msg_plants"), in: draft)
        #expect(draft.text == "Water the plants." && draft.editing?.correction.messageID == "msg_plants")
        draft.endEditing()
        #expect(draft == before)
    }

    @Test func anEditNobodyChangedEndsByItself() throws {
        var draft = OCDraftFile()
        draft.text = "Half a thought"
        let before = draft
        var untouched = editing(try sent("Paint it red."), in: draft)
        untouched.dropUnused()
        #expect(untouched == before)
        var emptied = editing(try sent("Paint it red."), in: draft)
        emptied.text = " "
        emptied.dropUnused()
        #expect(emptied == before)
        var changed = editing(try sent("Paint it red."), in: draft)
        changed.text = "Paint it blue."
        let kept = changed
        changed.dropUnused()
        #expect(changed == kept)
    }

    @Test func anUnsentCorrectionCanBeEditedAgain() throws {
        let file: OCValue = ["uri": "data:text/plain,x", "mime": "text/plain", "name": "x.txt"]
        var draft = editing(try sent("Paint it red.", files: [file]))
        draft.text = "Paint it blue."
        let item = outgoing(draft)
        var restored = OCDraftFile(pending: item)
        restored.restore(item)
        #expect(restored.text == "Paint it blue." && restored.pending == nil)
        #expect(restored.editing?.correction == item.correction && restored.editing?.kept == item.kept)
        #expect(restored.editing?.isUnchanged(in: restored) == false)
        restored.endEditing()
        #expect(restored == OCDraftFile())
    }

    @Test func aMessageThatWaitsOpensWithItsFilesAndMentions() throws {
        let row: OCValue = ["id": "msg_waits", "sessionID": "ses_1", "type": "user", "payload": [
            "text": "Ask @explore", "metadata": [OCSessionClient.ownerKey: true], "agents": [["name": "explore"]],
            "files": [["data": "aGVsbG8=", "mime": "text/plain", "name": "note.txt"]]]]
        let draft = editing(try #require(OCQueuedPrompt(raw: row)?.ownerMessage))
        #expect(draft.text == "Ask @explore" && draft.mentionedAgents == ["explore"] && draft.editing?.kept.map(\.name) == ["note.txt"])
    }

    @Test func aCorrectionIsNeverACommand() throws {
        var draft = editing(try sent("Paint it red."))
        draft.text = "/compact"
        let item = outgoing(draft)
        #expect(!item.isCommand && item.standaloneCommand == nil)
        #expect(OCOutgoing(id: "msg_1", text: "/compact", files: []).isCommand)
    }

    @Test func onlyTheOwnersWordsCanBeEdited() throws {
        let mine = try sent("Paint it red.")
        #expect(mine.isEditable(sender: nil, inTask: false) && mine.isEditable(sender: nil, inTask: true))
        #expect(!mine.isEditable(sender: "From the coordinator", inTask: true))
        #expect(!(try sent("", files: [["uri": "data:text/plain,x"]])).isEditable(sender: nil, inTask: false))
        // Another app of the owner doesn't sign its messages. In a task they could be the coordinator's.
        let unsigned = try sent("Paint it red.", metadata: .null)
        #expect(unsigned.isEditable(sender: nil, inTask: false) && !unsigned.isEditable(sender: nil, inTask: true))
        let reply = try OCMessage(raw: ["id": "msg_reply", "type": "assistant", "content": [["type": "text", "text": "Done."]]])
        #expect(!reply.isEditable(sender: nil, inTask: false))
        let reaction = try OCMessage(raw: ["id": "msg_r", "type": "synthetic", "text": "👍", "metadata": ["source": "unbound-reaction"]])
        #expect(!reaction.isEditable(sender: nil, inTask: false))
        let comments = OCSentComments.key
        #expect(!(try sent("Comments", metadata: [OCSessionClient.ownerKey: true, comments: ["title": "x"]])).isEditable(sender: nil, inTask: false))
    }
}
