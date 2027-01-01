import Foundation
import Testing
@testable import OpenCodeKit

struct OCReactionsTests {
    private let target = OCReactionTarget(messageID: "msg_reply", partID: "msg_reply-0")

    private func note(_ id: String, _ emoji: String, removed: Bool = false) -> OCValue {
        ["id": .string(id), "type": "synthetic", "text": "The owner reacted", "metadata": [
            "source": "unbound-reaction",
            "unbound.reaction": ["messageID": "msg_reply", "partID": "msg_reply-0", "emoji": .string(emoji), "removed": .bool(removed)],
        ]]
    }

    private func waiting(_ id: String, _ emoji: String) -> OCValue {
        ["id": .string(id), "type": "synthetic", "payload": ["text": "", "metadata": note(id, emoji)["metadata"]]]
    }

    private func reply(_ text: String, finish: String? = "stop") throws -> OCMessage {
        var raw: OCValue = ["id": "msg_reply", "type": "assistant", "content": [["type": "text", "text": .string(text)]]]
        raw["finish"] = finish.map(OCValue.string) ?? .null
        return try OCMessage(raw: raw)
    }

    @Test func theLatestEmojiWins() throws {
        let rows = try [reply("Done."), OCMessage(raw: note("msg_1", "👍")), OCMessage(raw: note("msg_2", "❤️"))]
        #expect(OCReactions(rows: rows)[target] == "❤️")
        #expect(try OCReactions(rows: rows + [OCMessage(raw: note("msg_3", "❤️", removed: true))])[target] == nil)
        // The inbox read can still hold one that is already in the conversation.
        #expect(OCReactions(rows: rows, waiting: [waiting("msg_1", "👍")])[target] == "❤️")
        #expect(OCReactions(rows: rows, waiting: [waiting("msg_4", "🎉")])[target] == "🎉")
        #expect(OCReactions(rows: rows, choosing: [target: nil])[target] == nil)
    }

    @Test func theAgentsEmojiComesFromItsFinishedToolCall() throws {
        func call(_ status: String) throws -> OCMessage {
            try OCMessage(raw: ["id": "msg_work", "type": "assistant", "content": [[
                "type": "tool", "id": "call_1", "name": "react",
                "state": ["status": .string(status), "metadata": ["unbound.reaction": ["messageID": "msg_ask", "emoji": "👀"]]],
            ]]])
        }
        #expect(try OCReactions(rows: [call("completed")])["msg_ask"] == .init(agent: "👀"))
        #expect(try OCReactions(rows: [call("running")])["msg_ask"] == .init())
        #expect(try !call("completed").hasConversationContent)
    }

    @Test(arguments: ["Shall I publish it?", "It works.\n\n**Shall I publish it?**\n"])
    func aThumbAnswersOnlyTheLatestQuestion(text: String) throws {
        let question = try reply(text)
        let idle = try OCMessage(raw: ["id": "msg_idle", "type": "idle", "outcome": "succeeded"])
        #expect(OCReactions.answers("👎", to: target, in: [question, idle]))
        #expect(!OCReactions.answers("🎉", to: target, in: [question, idle]))
        #expect(try !OCReactions.answers("👍", to: target, in: [reply("Done.")]))
        #expect(try !OCReactions.answers("👍", to: target, in: [reply(text, finish: nil)]))
        let next = try OCMessage(raw: ["id": "msg_next", "type": "user", "text": "Yes"])
        #expect(!OCReactions.answers("👍", to: target, in: [question, idle, next]))
    }

    @Test func theRowStartsWithWhatWasUsedLast() throws {
        var recent = OCRecentReactions()
        #expect(recent.row(5, question: false) == ["👍", "👎", "❤️", "😂", "🎉"])
        recent.use("🔥", at: Date(timeIntervalSince1970: 100))
        recent.use("👀", at: Date(timeIntervalSince1970: 200))
        recent.use("🔥", at: Date(timeIntervalSince1970: 50))
        #expect(recent.row(5, question: false) == ["👀", "🔥", "👍", "👎", "❤️"])
        #expect(OCRecentReactions(rawValue: recent.rawValue) == recent)
        for (n, emoji) in ["🚀", "👎", "💡"].enumerated() { recent.use(emoji, at: Date(timeIntervalSince1970: 300 + Double(n))) }
        #expect(recent.row(5, question: false) == ["💡", "👎", "🚀", "👀", "🔥"])
        // Both thumbs answer a question, so they are always there for one.
        #expect(recent.row(5, question: true) == ["💡", "👎", "🚀", "👀", "👍"])
        #expect(recent.row(4, question: true) == ["💡", "👎", "🚀", "👍"])
    }

    @Test func anotherDevicesEmojiComeFromTheConversation() throws {
        func dated(_ id: String, _ emoji: String, at time: Int, removed: Bool = false) throws -> OCMessage {
            var raw = note(id, emoji, removed: removed)
            raw["time"] = ["created": .number(Decimal(time) * 1000)]
            return try OCMessage(raw: raw)
        }
        var recent = OCRecentReactions()
        recent.use("🎉", at: Date(timeIntervalSince1970: 150))
        try recent.learn(from: [reply("Done."), dated("msg_1", "🙏", at: 100), dated("msg_2", "👀", at: 200), dated("msg_3", "👀", at: 900, removed: true)])
        #expect(recent.used["👀"] == Date(timeIntervalSince1970: 200))
        #expect(recent.row(4, question: false) == ["👀", "🎉", "🙏", "👍"])
    }

    @Test func anEmojiKeepsATasksReportJoinedToItsAnswer() throws {
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_parent", "title": "Check", "location": ["directory": "/fixture"]])
        let report = try OCMessage(raw: ["id": "msg_report", "type": "synthetic", "metadata": ["source": "subagent", "childID": "ses_child"]])
        let rows = try [report, OCMessage(raw: note("msg_1", "👍")), reply("It passed.")]
        let answer = try #require(rows.last?.parts.first)
        #expect(OCTranscriptChildIndex(messages: rows, children: [child], parentID: "ses_parent").tasks(for: answer.id) == [child])
    }

    @Test func agentMessagesHaveNoBubbleSoAgentReactionsStayVisible() throws {
        let user = try OCMessage(raw: ["id": "msg_u", "type": "user", "text": "Check the build."])
        let suggestion = try OCMessage(raw: [
            "id": "msg_s", "type": "user",
            "text": "The owner pressed Start on this suggestion.\n\n<suggestion>\nRun checks\n</suggestion>\n\nRules."
        ])
        let fileOnly = try OCMessage(raw: ["id": "msg_f", "type": "user", "files": [["name": "a.png"]]])
        let pasteOnly = try OCMessage(raw: [
            "id": "msg_p", "type": "user",
            "text": "<pasted_text>\nhello\n</pasted_text>",
            "metadata": [OCSentText.pastesKey: [5]]
        ])
        #expect(OCMessageView.hasBubble(user, sender: nil))
        #expect(!OCMessageView.hasBubble(user, sender: "From General"))
        #expect(!OCMessageView.hasBubble(suggestion, sender: nil))
        #expect(!OCMessageView.hasBubble(fileOnly, sender: nil))
        #expect(!OCMessageView.hasBubble(pasteOnly, sender: nil))
    }
}
