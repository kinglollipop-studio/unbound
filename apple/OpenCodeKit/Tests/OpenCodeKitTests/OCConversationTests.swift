import Foundation
import Testing
@testable import OpenCodeKit

struct OCConversationTests {
    private func tool(_ id: String, _ name: String = "read", state: OCValue? = nil) -> OCValue {
        ["type": "tool", "id": .string(id), "name": .string(name),
         "state": state ?? ["status": "completed", "content": [], "input": [:]]]
    }

    private func response(_ id: String, _ parts: [OCValue]) throws -> OCMessage {
        try OCMessage(raw: ["id": .string(id), "type": "assistant", "content": .array(parts)])
    }

    private func channel(_ title: String, directory: String) throws -> OCSession {
        try OCSession(raw: [
            "id": .string(title), "title": .string(title),
            "location": ["directory": .string(directory)],
            "metadata": ["unbound.sidebar": ["icon": "folder"]]
        ])
    }

    @Test func conversationKeepsTheExchangeWhileBackgroundWorkStaysInActivity() throws {
        let rows = try [
            OCMessage(raw: ["id": "system", "type": "system", "description": "Instructions updated"]),
            OCMessage(raw: ["id": "location", "type": "location-switched"]),
            OCMessage(raw: ["id": "question", "type": "user", "text": "Where are we?"]),
            response("before", [tool("a", "execute")]),
            response("answer", [tool("b", "execute"), ["type": "text", "text": "I’ve prepared the drafts."]]),
            response("reasoning", [["type": "reasoning", "text": "Internal step"]]),
            response("streaming", [tool("c", "execute", state: ["status": "streaming", "input": "{"])]),
            response("running", [tool("d", "execute", state: ["status": "running"])]),
            response("handled", [tool("e", "read", state: ["status": "error", "error": ["status": 404]])]),
            OCMessage(raw: ["id": "skill", "type": "skill", "text": "Internal skill instructions"]),
            OCMessage(raw: ["id": "synthetic", "type": "synthetic", "text": "Internal handoff"]),
            response("complete", [["type": "text", "text": "I found the notes."]]),
            OCMessage(raw: ["id": "success", "type": "idle", "outcome": "succeeded"])
        ]
        let links = OCTranscriptChildIndex(messages: rows, children: [], parentID: "root")
        let visible = OCConversationRows.visible(rows, links: links)
        #expect(visible.map(\.id) == ["question", "answer", "complete"])
        #expect(OCConversationRows.visible(Array(rows.prefix(8)), links: links).map(\.id) == ["question", "answer"])
        #expect(OCConversationRows.visible(rows, links: links, captionsBefore: ["skill"]).map(\.id)
            == ["question", "answer", "skill", "complete"])
        let details = OCTranscriptActivity(rows, links: links)
        #expect(details.groups.values.flatMap { $0.compactMap(\.tool) }.count == 5)
    }

    @Test func keepAttachmentsAndOneHumanReadableFailureEvenWithoutProse() throws {
        let rows = try [
            response("file", [tool("image", "execute", state: [
                "status": "completed", "content": [["type": "file", "name": "photo.jpg"]]
            ])]),
            OCMessage(raw: ["id": "issue", "type": "assistant", "error": ["status": 429]]),
            OCMessage(raw: ["id": "receipt", "type": "idle", "outcome": "failed"]),
            OCMessage(raw: ["id": "next", "type": "user", "files": [["name": "report.md"]]]),
            OCMessage(raw: ["id": "stopped", "type": "idle", "outcome": "interrupted"])
        ]
        let links = OCTranscriptChildIndex(messages: rows, children: [], parentID: "root")
        #expect(OCConversationRows.visible(rows, links: links).map(\.id) == ["file", "issue", "next", "stopped"])
    }

    @Test func aVisibleQuoteJumpOffersLatestAndAHiddenQuoteReportsUnavailable() throws {
        let child = try OCSession(raw: ["id": "child", "parentID": "root", "outcome": "succeeded",
                                       "time": ["idle": 9, "archived": 10]])
        let start = try OCMessage(raw: ["id": "prior", "type": "idle", "outcome": "succeeded"])
        let end = try OCMessage(raw: ["id": "settled", "type": "idle", "outcome": "succeeded"])
        let report = try OCMessage(raw: ["id": "report", "type": "synthetic",
                                       "metadata": ["source": "subagent", "childID": "child", "state": "completed"]])
        let quiet = try OCMessage(raw: ["id": "quiet", "type": "assistant", "finish": "stop",
                                       "content": [["type": "text", "text": "<quiet>No update.</quiet>"]]])
        let rows = try [
            start, report, quiet, end,
            response("answer", [["type": "text", "text": "Here is what I found."]]),
        ]
        let shown = OCConversationRows.visible(rows, links: .init(messages: rows, children: [child], parentID: "root"))
        var departure = OCTranscriptDeparture()
        #expect(throws: OCError.self) { try departure.jump(to: "quiet", in: shown, nearBottom: false) }
        #expect(!departure.wentAway)
        try departure.jump(to: "answer", in: shown, nearBottom: true)
        #expect(!departure.wentAway)
        try departure.jump(to: "answer", in: shown, nearBottom: false)
        #expect(departure.wentAway)
    }

    @Test func toolStepsShareOneDisclosureUntilTheNextMessageOrCaption() throws {
        let rows = try [
            response("a", [tool("one")]),
            response("b", [["type": "reasoning", "text": "Check output"], tool("two")]),
            response("c", [tool("three"), ["type": "text", "text": "Ready"], tool("four")]),
            response("d", [tool("five")]),
            OCMessage(raw: ["id": "e", "type": "user", "text": "Next question"]),
            response("f", [tool("six")])
        ]
        let links = OCTranscriptChildIndex(messages: rows, children: [], parentID: "parent")
        let view = OCTranscriptActivity(rows, links: links)
        #expect(view.messages.map(\.id) == ["a", "c", "e", "f"])
        #expect(view.groups["a-0"]?.map(\.id) == ["a-0", "b-0", "b-1", "c-0"])
        #expect(view.groups["c-2"]?.compactMap(\.tool).map(\.id) == ["four", "five"])
        #expect(view.groups["f-0"]?.map(\.id) == ["f-0"])
        let captioned = OCTranscriptActivity(rows, links: links, captionsBefore: ["b"])
        #expect(captioned.messages.map(\.id) == ["a", "b", "c", "e", "f"])
        #expect(captioned.groups["a-0"]?.count == 1)
        #expect(captioned.groups["b-0"]?.count == 3)
    }

    @Test func filesAndFailedMessagesStayVisibleAfterToolGrouping() throws {
        let rows = try [
            response("first", [tool("one")]),
            response("second", [tool("two", state: [
                "status": "completed", "content": [["type": "file", "name": "draft.md", "mime": "text/markdown"]]
            ])]),
            response("third", [tool("three")]),
            OCMessage(raw: ["type": "assistant", "id": "failed", "error": ["message": "Interrupted"]]),
            response("next", [tool("four")])
        ]
        let view = OCTranscriptActivity(rows, links: .init(messages: rows, children: [], parentID: "x"))
        #expect(view.messages.map(\.id) == rows.map(\.id))
        #expect(view.groups["first-0"]?.count == 2)
        #expect(view.groups["third-0"]?.count == 1)
        #expect(view.messages[1].parts.first?.tool?.files.first?.name == "draft.md")
    }

    @Test func taskLaunchHasItsOwnLinkWithoutADuplicateToolRow() throws {
        let child = try OCSession(raw: ["id": "child", "parentID": "root", "title": "Review"])
        let rows = try [
            response("a", [["type": "text", "text": "I’ll check."]]),
            response("b", [tool("launch", "subagent", state: [
                "input": [:], "status": "completed", "metadata": ["sessionID": "child"], "content": []
            ])]),
            response("c", [tool("search")])
        ]
        let links = OCTranscriptChildIndex(messages: rows, children: [child], parentID: "root")
        let view = OCTranscriptActivity(rows, links: links)
        #expect(links["a-0"].map(\.id) == ["child"])
        #expect(view.messages.map(\.id) == ["a", "c"])
        #expect(view.groups["b-0"] == nil)
        #expect(links.receipts["a-0"]?["child"]?.id == "launch")
    }

    @Test func aTaskLineOutlivesAnEmptyAssistantTagBubble() throws {
        let child = try OCSession(raw: ["id": "child", "parentID": "root", "title": "Review"])
        let message = try response("reply", [
            ["type": "text", "text": "<tool-call-note></tool-call-note>"],
            tool("launch", "subagent", state: ["input": [:], "status": "completed", "metadata": ["sessionID": "child"]]),
        ])
        let part = try #require(message.parts.first)
        let links = OCTranscriptChildIndex(messages: [message], children: [child], parentID: "root")
        let presentation = links.assistantPart(part, in: message)
        #expect(presentation.words == nil)
        #expect(presentation.tasks.map(\.id) == ["child"])
        #expect(presentation.receipt?.id == "launch")
        #expect(OCConversationRows.visible([message], links: links).map(\.id) == [message.id])
        let withoutTask = OCTranscriptChildIndex(messages: [message], children: [], parentID: "root")
        #expect(OCConversationRows.visible([message], links: withoutTask).isEmpty)

        let quiet = try response("quiet", [
            ["type": "text", "text": "<quiet>"],
            ["type": "text", "text": "<tool-call-note></tool-call-note>"],
            ["type": "text", "text": "</quiet>"],
            tool("launch", "subagent", state: ["input": [:], "status": "completed", "metadata": ["sessionID": "child"]]),
        ])
        let quietLinks = OCTranscriptChildIndex(messages: [quiet], children: [child], parentID: "root")
        #expect(OCConversationRows.visible([quiet], links: quietLinks).isEmpty)
    }

    @Test func activityNamesTheTaskFromItsLaunchReceipt() throws {
        let child = try OCSession(raw: ["id": "child", "parentID": "root", "title": "Review the notes"])
        let launch = try #require(OCToolCard(raw: tool("launch", "subagent", state: [
            "status": "completed", "input": ["description": "Review"], "metadata": ["sessionID": "child"]
        ])))
        let check = try #require(OCToolCard(raw: tool("check", "subagent", state: [
            "status": "completed", "input": ["sessionID": "child"], "metadata": ["sessionID": "child"]
        ])))
        #expect(launch.activityTitle(tasks: [child]) == "Started Review the notes")
        #expect(launch.activityTitle == "Started Review")
        #expect(check.activityTitle(tasks: [child]) == "Checked on a task")
    }

    @Test func failedStepNamesTheActionWithoutPuttingCodeOrRawErrorInChat() throws {
        let card = try #require(OCToolCard(raw: tool("problem", "unbound_project_read_thread", state: [
            "status": "error", "error": ["message": "fixture-private-text", "status": 403]
        ])))
        #expect(card.activityTitle.contains("project conversation"))
        #expect(card.problem == "Access was denied.")
        #expect(!card.activityTitle.contains("fixture-private-text"))
        let nested = try #require(OCToolCard(raw: tool("code", "execute", state: [
            "status": "completed", "input": ["code": "test input"],
            "metadata": ["toolCalls": [["tool": "webfetch", "status": "error"]]]
        ])))
        #expect(nested.activityFailed)
        #expect(nested.activityTitle == "Couldn’t open a webpage")
    }

    @Test func aFailedStepCalmsDownOnceALaterStepInItsTurnWorks() throws {
        let broken: OCValue = ["status": "completed", "metadata": ["toolCalls": [], "error": true]]
        let running: OCValue = ["status": "running"]
        let rows = try [
            response("a", [tool("first", "execute", state: broken)]),
            response("b", [["type": "text", "text": "Trying another way."], tool("retry")]),
            response("c", [tool("second", "execute", state: broken), tool("busy", state: running)]),
            OCMessage(raw: ["id": "d", "type": "user", "text": "Go on"]),
            response("e", [tool("next turn")])
        ]
        // The second failure has only a running step after it, and the next turn is other work.
        let view = OCTranscriptActivity(rows, links: .init(messages: rows, children: [], parentID: "x"))
        #expect(view.recovered == ["first"])
        let steps = rows.prefix(3).flatMap(\.parts).compactMap(\.tool)
        #expect(OCToolCard.recovered(steps) == ["first"])
        #expect(OCToolCard.recovered(Array(steps.prefix(1))).isEmpty)
    }

    /// Shapes recorded from stock OpenCode 2.6.7 with full code mode on.
    private func script(_ calls: [OCValue], text: String = "1", stopped: Bool = false, status: String = "completed") throws -> OCToolCard {
        var metadata: [String: OCValue] = ["toolCalls": .array(calls)]
        if stopped { metadata["error"] = true }
        return try #require(OCToolCard(raw: tool("script", "execute", state: [
            "status": .string(status), "input": ["code": "return 1"], "metadata": .object(metadata),
            "content": [["type": "text", "text": .string(text)]]
        ])))
    }

    private func call(_ tool: String, _ input: OCValue, _ status: String = "completed") -> OCValue {
        ["tool": .string(tool), "status": .string(status), "input": input]
    }

    @Test func scriptSaysWhatItDid() throws {
        let card = try script([
            call("read", ["path": "a.txt"]), call("read", ["path": "a.txt"]), call("read", ["path": "b.txt"]),
            call("edit", ["path": "a.txt"]), call("shell", ["command": "swift test", "description": "Run the tests"])
        ])
        #expect(!card.activityFailed)
        #expect(card.activityTitle == "Read 2 files, applied changes and ran a command")
        #expect(card.innerCalls.map(\.subject) == ["a.txt", "a.txt", "b.txt", "a.txt", "Run the tests"])
        let live = try script([call("read", ["path": "a.txt"]), call("shell", ["command": "ls"], "running")], status: "running")
        #expect(live.activityTitle == "Running a command")
    }

    @Test func scriptShowsADeclineAndWhatRanBeforeIt() throws {
        let calls = [call("read", ["path": "a.txt"]), call("shell", ["command": "rm d.txt"], "error")]
        let stopped = try script(calls, text: "Error: Permission.DeclinedError\n    at <program>:1:41", stopped: true)
        #expect(stopped.activityFailed)
        #expect(stopped.activityTitle == "Read a file and couldn’t run a command")
        #expect(stopped.problem == "Permission was declined.")
        // The name inside returned text can come from anywhere, such as a file the script read.
        let quoted = try script(calls, text: "[\"Error: Permission.DeclinedError\"]")
        #expect(quoted.activityFailed)
        #expect(quoted.problem == nil)
    }

    @Test func scriptTheOwnerStoppedDoesNotClaimWhatNeverFinished() throws {
        let card = try script([call("read", ["path": "a.txt"]), call("webfetch", ["url": "https://example.com"], "interrupted")],
                              text: "", status: "error")
        #expect(card.activityFailed)
        #expect(card.activityTitle == "Read a file and couldn’t finish")
        #expect(card.innerCalls.map(\.title) == ["Read a file", "Didn’t open a webpage"])
    }

    @Test func scriptThatStoppedIsNeverShownAsDone() throws {
        let denied = try script([], text: "Error: Permission denied: edit\n    at <program>:1:7", stopped: true)
        #expect(denied.activityFailed)
        #expect(denied.activityTitle == "Couldn’t finish a step")
        #expect(denied.problem == "Your permission settings don’t allow this.")
        let late = try script([call("read", ["path": "a.txt"])], text: "Error: fixture-private-text", stopped: true)
        #expect(late.activityTitle == "Read a file and couldn’t finish")
        #expect(late.problem == nil)
    }

    @Test func checklistWrittenInsideAScriptCounts() throws {
        let row = try response("a", [tool("script", "execute", state: [
            "status": "running", "content": [], "input": ["code": "x"],
            "metadata": ["toolCalls": [
                ["tool": "todowrite", "status": "completed", "input": ["todos": [["content": "Old", "status": "pending"]]]],
                ["tool": "todowrite", "status": "completed", "input": ["todos": [["content": "Look", "status": "completed"],
                                                                                ["content": "Fix", "status": "in_progress"]]]]
            ]]
        ])])
        #expect(OCSessionTodo.latest([row], boundary: nil)?.map(\.content) == ["Look", "Fix"])
    }

    @Test func folderChangeUsesChannelAndPreviousFolderInsteadOfInternalID() throws {
        let name = UUID().uuidString
        let path = "/Files/Projects/" + name
        let message = try OCMessage(raw: [
            "id": "msg_internal", "type": "location-switched", "location": ["directory": .string(path)],
            "previous": ["location": ["directory": "/Files"]]
        ])
        let info = try #require(OCConversationUpdate(message, sessions: [channel("research", directory: path)]))
        #expect(info.title.contains("research"))
        #expect(!info.title.contains(name))
        #expect(!info.title.contains(message.id))
        #expect(info.fields.contains { $0.1.contains("Files") })
        let unknown = try #require(OCConversationUpdate(message, sessions: []))
        #expect(!unknown.title.contains(name))
        let duplicate = try #require(OCConversationUpdate(message, sessions: [
            channel("Private A", directory: path), channel("Private B", directory: path)
        ]))
        #expect(!duplicate.title.contains("Private"))
    }

    @Test func modelAndAgentUpdatesDistinguishEffortAndProvider() throws {
        let previous: OCValue = ["providerID": "host", "id": "first", "variant": "low"]
        let effort = try OCMessage(raw: ["id": "one", "type": "model-switched", "previous": previous,
                                         "model": ["providerID": "host", "id": "first", "variant": "high"]])
        let model = try OCMessage(raw: ["id": "two", "type": "model-switched", "previous": previous,
                                        "model": ["providerID": "other", "id": "second"]])
        let agent = try OCMessage(raw: ["id": "three", "type": "agent-switched", "agent": "plan", "previous": "build"])
        let update = try #require(OCConversationUpdate(effort, sessions: []))
        #expect(update.title.contains("effort"))
        #expect(update.title.contains("high"))
        #expect(OCConversationUpdate(model, sessions: [])?.title.contains("second") == true)
        #expect(OCConversationUpdate(agent, sessions: [])?.title.contains("Plan") == true)
        #expect(OCConversationUpdate(agent, sessions: [])?.fields.first?.1 == "Build")
        #expect(try OCConversationUpdate(response("normal", []), sessions: []) == nil)
    }

    @Test func overviewOnlyContainsOpenActionableTasksFromRealChannels() throws {
        let parent = try channel("Design", directory: "/project")
        let rows = try [parent, OCSession(raw: ["id": "other", "title": "Old"]),
                        OCSession(raw: ["id": "unrelated", "parentID": "other"]),
                        OCSession(raw: ["id": "reading", "parentID": "Design"]),
                        OCSession(raw: ["id": "idle", "parentID": "Design"]),
                        OCSession(raw: ["id": "seen", "parentID": "Design", "outcome": "succeeded",
                                        "time": ["idle": 3, "viewed": 4]]),
                        OCSession(raw: ["id": "ready", "parentID": "Design", "outcome": "succeeded",
                                        "time": ["idle": 3, "viewed": 1]])]
        let directory = OCTaskDirectory(sessions: rows, active: ["reading", "unrelated"])
        #expect(directory.highlights.map(\.id) == ["ready", "reading"])
    }

    @Test func activityWaitsForHistoryBeforeShowingAnEmptyPage() {
        #expect(OCConversationActivity.historyNotice(loaded: false, error: nil, empty: true, hasEarlier: false) == .loading)
        #expect(OCConversationActivity.historyNotice(loaded: false, error: "Offline", empty: true, hasEarlier: false) == .failed("Offline"))
        #expect(OCConversationActivity.historyNotice(loaded: true, error: nil, empty: true, hasEarlier: false) == .empty)
        #expect(OCConversationActivity.historyNotice(loaded: true, error: nil, empty: true, hasEarlier: true) == nil)
    }

    @Test func activityShowsConnectionFailuresWhileEarlierPagesAreAvailable() {
        let failure = "OpenCode returned HTTP 503."
        #expect(OCConversationActivity.historyNotice(loaded: true, error: failure, workspaceError: failure,
                                                     empty: false, hasEarlier: true) == .failed(failure))
        #expect(OCConversationActivity.historyNotice(loaded: true, error: nil, workspaceError: failure,
                                                     empty: false, hasEarlier: true) == .failed(failure))
    }

    @Test func activityLabelsIdentifyFailuresAndRetries() throws {
        let failedIdle = try OCMessage(raw: ["id": "m1", "type": "idle", "outcome": "failed"])
        let stoppedIdle = try OCMessage(raw: ["id": "m2", "type": "idle", "outcome": "interrupted"])
        let failedReply = try OCMessage(raw: ["id": "m3", "type": "assistant", "error": ["status": 429]])
        let retryingReply = try OCMessage(raw: ["id": "m4", "type": "assistant", "retry": ["attempt": 2]])
        let failedCompaction = try OCMessage(raw: ["id": "m5", "type": "compaction", "status": "failed", "error": ["message": "x"]])
        let child = try OCSession(raw: ["id": "ses_task", "parentID": "root", "title": "Review"])
        let notice = try OCMessage(raw: ["id": "m6", "type": "synthetic",
                                         "metadata": ["source": "subagent", "childID": "ses_task", "state": "completed"]])
        #expect(OCConversationActivity.label(failedIdle) == "Couldn’t finish the request")
        #expect(OCConversationActivity.label(stoppedIdle) == "Work stopped")
        #expect(OCConversationActivity.label(failedReply) == "Couldn’t finish the request")
        #expect(OCConversationActivity.label(retryingReply) == "Trying again…")
        #expect(OCConversationActivity.label(failedCompaction) == "Couldn’t summarize earlier messages")
        #expect(OCConversationActivity.label(notice, tasks: [child]) == "Review finished")
    }
}
