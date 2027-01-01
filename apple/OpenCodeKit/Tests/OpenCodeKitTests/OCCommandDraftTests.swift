import Foundation
import Testing
@testable import OpenCodeKit

struct OCCommandDraftTests {
    @Test func choosingAnotherCommandReplacesThePreviousBareCommand() {
        var draft = OCDraftFile()
        draft.insert("/review")
        draft.insert("/inspect")
        #expect(draft.text == "/inspect ")

        draft.text = "describe what changed"
        draft.insert("/review")
        #expect(draft.text == "/review describe what changed")
    }

    @Test func replacingASelectedSkillUsesItsExactIDAndRetainsUserText() throws {
        var draft = OCDraftFile()
        draft.insert("/skills release notes")
        let disk = try JSONEncoder().encode(draft)
        draft = try JSONDecoder().decode(OCDraftFile.self, from: disk)
        draft.insert("/skills weekly report")
        #expect(draft.text == "/skills weekly report")
        #expect(draft.selectedSkillHasDraft == nil)
        draft.insert("/compact")
        #expect(draft.text == "/compact ")

        draft.text = "  Keep these words\n  "
        draft.insert("/skills release notes")
        draft.insert("/skills weekly report")
        #expect(draft.text == "/skills weekly report   Keep these words\n  ")
        #expect(draft.selectedSkillHasDraft == true)
        draft.text = "/skills weekly report"
        #expect(draft.selectedSkillHasDraft == nil)
    }

    @Test func choosingAnAgentKeepsGenericCommands() {
        var draft = OCDraftFile(text: "/")
        draft.insert("@planner ")
        #expect(draft.text == "@planner " && draft.mentionsInText == ["planner"])

        for command in ["/review", "/review ", "/review main branch"] {
            var draft = OCDraftFile(text: command)
            #expect(draft.canInsertAgent)
            let inserted = draft.insert("@planner ")
            #expect(inserted)
            #expect(draft.text == command + (command.hasSuffix(" ") ? "" : " ") + "@planner ")
            #expect(draft.mentionsInText == ["planner"])
        }
    }

    @Test func standaloneCommandsBlockAgentInsertion() {
        for command in ["/skills release notes", "/compact ", "/stop"] {
            var draft = OCDraftFile(text: command)
            #expect(!draft.canInsertAgent)
            let inserted = draft.insert("@planner ")
            #expect(!inserted && draft.text == command && draft.mentionsInText == nil)
        }
    }

    @Test func selectingACommandDoesNotDropAManuallyTypedPathOrItsWhitespace() {
        var draft = OCDraftFile(text: "/fixture/local.txt")
        draft.insert("/review")
        #expect(draft.text == "/review /fixture/local.txt")
        draft.insert("/inspect")
        #expect(draft.text == "/inspect /fixture/local.txt")

        draft.text = "/review main"
        draft.insert("/review")
        #expect(draft.text == "/review main")
        draft.text = "/rev"
        draft.insert("/review")
        #expect(draft.text == "/review ")
    }

    @Test func punctuationPreservesOnlyTheSelectedExactAgent() {
        var draft = OCDraftFile(mentionedAgents: ["worker", "worker.qa"])
        draft.text = "@worker.qa: check with @unselected"
        #expect(draft.mentionsInText == ["worker.qa"])
        draft.text = "mail@worker, `@worker`, quoted \"@worker:\", and @worker.dev"
        #expect(draft.mentionsInText == nil)
        draft.text = "@worker? @worker.qa."
        #expect(draft.mentionsInText == ["worker", "worker.qa"])
    }

    @Test func clearingAMentionRemovesTheEmptyDraftAndKeepsPendingDelivery() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "draft-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var draft = OCDraftFile()
        draft.insert("@planner")
        try draft.store(at: file)
        #expect(FileManager.default.fileExists(atPath: file.path))
        draft.text = ""
        try draft.store(at: file)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        draft.text = "@planner a plain greeting"
        #expect(draft.mentionsInText == nil)

        let receipt = OCOutgoing(id: "msg_pending", text: "@planner Check", files: [],
                                 mentionedAgents: ["planner"])
        draft.pending = receipt
        draft.text = ""
        try draft.store(at: file)
        let saved = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: file))
        #expect(saved.pending == receipt && saved.mentionedAgents == nil)
    }
}
