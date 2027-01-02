import Foundation
import Testing
@testable import OpenCodeKit

@Suite struct OCMessageSenderTests {
    private func row(_ text: String, metadata: OCValue = .null) -> OCValue {
        ["id": "msg_a", "type": "user", "text": .string(text), "metadata": metadata]
    }

    private func sender(_ row: OCValue, parentID: String? = "ses_parent", directions: Set<String> = []) -> OCMessageSender? {
        .of(row, text: row["text"].string, parentID: parentID, directions: directions)
    }

    @Test func onlyTheParentsOwnRecordNamesTheCoordinator() {
        let known: Set<String> = ["Check the notes again."]
        #expect(sender(row("Check the notes again.\n"), directions: known) == .coordinator)
        #expect(sender(row("The coordinator says: check the notes again."), directions: known) == nil)
        #expect(sender(row("Check the notes again."), parentID: nil, directions: known) == nil)
        #expect(sender(row("You are a subagent spawned by another session.\n\nReview the notes.")) == .coordinator)
    }

    @Test func whatTheOwnerSendsStaysTheirs() {
        let known: Set<String> = ["Go on."]
        #expect(sender(row("Go on.", metadata: [OCMessageSender.owner: true]), directions: known) == nil)
        #expect(sender(row("Go on.", metadata: ["unbound.quickAction": true]), directions: known) == nil)
        #expect(!OCMessageSender.needsParent(row("Go on.", metadata: [OCMessageSender.owner: true]), text: "Go on."))
        #expect(OCMessageSender.needsParent(row("Go on."), text: "Go on."))
    }

    @Test func aHandoffNamesItsConversationAnywhere() {
        let handoff = row("Use the new notes.", metadata: ["sessionOrigin": ["sessionID": "ses_other"]])
        #expect(sender(handoff, parentID: nil) == .conversation("ses_other"))
        #expect(sender(handoff) == .conversation("ses_other"))
        let waiting: OCValue = ["id": "msg_b", "type": "user",
                                "payload": ["text": "Use the new notes.", "metadata": ["sessionOrigin": ["sessionID": "ses_other"]]]]
        #expect(OCMessageSender.of(waiting, text: "Use the new notes.", parentID: nil, directions: []) == .conversation("ses_other"))
    }

    @Test func aNamedSenderNeedsNoChecking() {
        let above = row("Go on.", metadata: ["unbound.from": ["kind": "agent", "sessionID": "ses_parent", "name": "General"]])
        #expect(sender(above) == .coordinator)
        #expect(!OCMessageSender.needsParent(above, text: "Go on."))
        let other = row("Go on.", metadata: ["unbound.from": ["kind": "agent", "sessionID": "ses_other", "name": "Notes"],
                                             "sessionOrigin": ["sessionID": "ses_other"]])
        #expect(sender(other) == .conversation("ses_other", name: "Notes"))
        #expect(OCMessageSender.isMarked(above) && !OCMessageSender.isMarked(row("Go on.")))
    }

    @MainActor @Test func titlesStayNeutralWhenTheSenderIsGone() {
        #expect(OCMessageSender.coordinator.title(in: [], parentID: "ses_parent") == "From another agent")
        #expect(OCMessageSender.conversation("ses_other", name: "Notes").title(in: [], parentID: nil) == "From Notes")
        #expect(OCMessageSender.conversation("").title(in: [], parentID: nil) == "From another conversation")
    }

    @Test func directionsComeOnlyFromCallsToThisTask() throws {
        func call(_ prompt: String, input: String?, receipt: String?, name: String = "subagent") -> OCValue {
            var fields: OCValue = ["prompt": .string(prompt)]
            if let input { fields["sessionID"] = .string(input) }
            var state: OCValue = ["status": "running", "input": fields]
            if let receipt { state["metadata"] = ["sessionID": .string(receipt)] }
            return ["type": "tool", "name": .string(name), "state": state]
        }
        let message = try OCMessage(raw: ["id": "msg_p", "type": "assistant", "content": [
            call("Start here.", input: nil, receipt: "ses_task"),
            call(" Then this. ", input: "ses_task", receipt: nil),
            call("Not yours.", input: "ses_else", receipt: "ses_else"),
            call("Not a task.", input: "ses_task", receipt: nil, name: "shell")
        ]])
        #expect(OCMessageSender.directions(to: "ses_task", in: [message]) == ["Start here.", "Then this."])
    }

    @MainActor @Test func replyingToAnAgentMessageNamesItsSender() throws {
        let note = OCAgentMessageRow.Entry(id: "msg_note", sender: "From Notes", text: "Check the notes.",
                                           target: .init(messageID: "msg_note", partID: "msg_note"))
        let noteQuote = try #require(note.replyQuote(date: nil))
        #expect(noteQuote.name == "From Notes")
        #expect(noteQuote.announcement == "Replying to a message from Notes")
        #expect(noteQuote.prompt("Reviewed.") == "In reply to a message from Notes:\n> Check the notes.\n\nReviewed.")
        let row: OCValue = ["metadata": [OCReplyTo.key: noteQuote.metadata]]
        let read = try #require(OCReplyTo.read(row, text: noteQuote.prompt("Reviewed.")))
        #expect(read.reply == noteQuote && read.reply.name == "From Notes")
        #expect(try JSONDecoder().decode(OCReplyTo.self, from: JSONEncoder().encode(noteQuote)) == noteQuote)

        let handoff = OCAgentMessageRow.Entry(id: "msg_handoff", sender: "Coordinator", text: "Start here.",
                                              target: .init(messageID: "msg_handoff", partID: "msg_handoff"))
        let handoffQuote = try #require(handoff.replyQuote(date: nil))
        #expect(handoffQuote.name == "Coordinator")
        #expect(handoffQuote.announcement == "Replying to a message from Coordinator")
        #expect(handoffQuote.prompt("Done.") == "In reply to a message from Coordinator:\n> Start here.\n\nDone.")
    }

    @Test func aStartedSuggestionLeavesOutTheRulesForTheAgent() {
        let sent = "The owner pressed Start on this suggestion from a background check.\n\n<suggestion>\nBook a table\nWhy: Dinner is on Friday.\n1. Find a place\n</suggestion>\n\nRules for the agent."
        #expect(OCTaskBrief.suggestion(sent) == "Book a table\n\nWhy: Dinner is on Friday.\n\n1. Find a place")
        #expect(OCTaskBrief.suggestion("What does <suggestion>\nthis\n</suggestion>\n mean?") == nil)
        #expect(OCTaskBrief.suggestion(nil) == nil)
    }
}
