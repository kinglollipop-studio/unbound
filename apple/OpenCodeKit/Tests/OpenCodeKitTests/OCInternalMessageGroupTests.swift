import Foundation
import Testing
@testable import OpenCodeKit

private let quietRepliesFixture = (0..<5).reduce(URL(filePath: #filePath)) { url, _ in url.deletingLastPathComponent() }
    .appending(path: "apple/Tests/StockOpenCode/quiet-replies.json")

struct OCInternalMessageGroupTests {
    private func row(_ id: String, _ type: String, at: Int, _ content: OCValue = [:]) throws -> OCMessage {
        var raw = content
        raw["id"] = .string(id)
        raw["type"] = .string(type)
        raw["time"] = ["created": .number(Decimal(at))]
        return try OCMessage(raw: raw)
    }

    private func handoff(_ id: String, from sender: String, text: String, at: Int,
                         roleTag: Bool = false) throws -> OCMessage {
        let origin: OCValue = roleTag
            ? ["unbound.from": ["kind": "agent", "sessionID": .string(sender)]]
            : ["sessionOrigin": ["sessionID": .string(sender)]]
        return try row(id, "user", at: at, ["text": .string(text), "metadata": origin])
    }

    private func idle(_ id: String, at time: Int) throws -> OCMessage {
        try row(id, "idle", at: time, ["outcome": "succeeded"])
    }

    private func assistant(_ id: String, _ text: String, at time: Int) throws -> OCMessage {
        try row(id, "assistant", at: time, [
            "finish": "stop", "content": [["type": "text", "text": .string(text)]],
        ])
    }

    private func chat(_ id: String = "ses_channel", metadata: OCValue = [:], idle: Int = 20) throws -> OCSession {
        try OCSession(raw: ["id": .string(id), "title": "Fixture", "outcome": "succeeded", "metadata": metadata,
                            "time": ["created": 1, "viewed": 10, "idle": .number(Decimal(idle))]])
    }

    /// Run the same visible-row and native grouping projections as the chat.
    private func transcriptItems(_ rows: [OCMessage], children: [OCSession] = [], hasEarlier: Bool = false,
                                 keeping: Set<String> = [], unreadAnchor: String? = nil,
                                 quotedRows: Set<String> = [], quotedParts: Set<String> = []) -> [OCInternalMessages.Item] {
        let links = OCTranscriptChildIndex(messages: rows, children: children, parentID: "ses_channel")
        let shown = Set(OCConversationRows.visible(rows, links: links).map(\.id))
        return OCInternalMessages.project(in: rows, shown: shown, keeping: keeping, unreadAnchor: unreadAnchor, hasEarlier: hasEarlier,
                                          quotedParts: quotedParts, quotedRows: quotedRows).items
    }

    private func ids(_ items: [OCInternalMessages.Item]) -> [[String]] {
        items.map { $0.messages.map(\.id) }
    }

    @Test func heldDriveNoticeShowsItsTextOutsideInternalUpdates() throws {
        let first = try handoff("first", from: "ses_a", text: "First check.", at: 1)
        let ordinary = try row("ordinary", "synthetic", at: 2, [
            "description": "Google Drive upload needs attention", "text": "Internal check.", "metadata": ["source": "shell"],
        ])
        let warning = "This upload may already be in Google Drive. It won't be sent again automatically."
        let notice = try row("hold", "synthetic", at: 3, [
            "description": "Google Drive upload needs attention", "text": .string(warning), "metadata": ["source": "unbound.drive"],
        ])
        let last = try handoff("last", from: "ses_b", text: "Second check.", at: 4)
        let items = transcriptItems([first, ordinary, notice, last])

        #expect(ids(items) == [["first"], ["hold"], ["last"]])
        let visible = try #require(items.first { $0.id == notice.id })
        #expect(visible.showsMessage && !visible.compact && visible.first.text == warning)
        #expect(notice.isReadableHistoryAnchor && !ordinary.isReadableHistoryAnchor)
    }

    @Test func missingHistorySeparatesDisclosuresEvenWhenItsFirstRowIsHidden() throws {
        let left = try handoff("left", from: "ses_a", text: "First check.", at: 1)
        let right = try handoff("right", from: "ses_b", text: "Second check.", at: 4)
        let boundary = try idle("boundary", at: 3)
        let rows = [left, boundary, right]
        let joined = OCInternalMessages.project(in: rows, shown: [left.id, right.id])
        #expect(ids(joined.items) == [[left.id, right.id]])
        let split = OCInternalMessages.project(in: rows, shown: [left.id, right.id], gaps: [boundary.id: left.id])
        #expect(ids(split.items) == [[left.id], [right.id]])
        #expect(split.items.last?.gap == left.id)
    }
    @Test func aConfirmedDelegationFoldsAfterAnOwnerSteersIntoTheTurn() throws {
        let report = try row("report", "synthetic", at: 11, ["text": "The layout review is done.",
            "metadata": ["source": "subagent", "childID": "ses_review", "state": "completed"]])
        let owner = try row("owner", "user", at: 12, ["text": "Please check the captions too."])
        let step = try row("step", "assistant", at: 13, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "I’m sending the captions to the copy desk."],
            ["type": "tool", "name": "subagent", "id": "delegate", "state": [
                "status": "completed", "input": ["prompt": "Check the captions."],
                "metadata": ["sessionID": "ses_copy"],
            ]],
            ["type": "tool", "name": "ledger", "id": "ledger", "state": ["status": "completed"]],
        ]])
        let answer = try assistant("answer", "The captions are with the copy desk.", at: 14)
        let items = transcriptItems([try idle("prior", at: 10), report, owner, step, answer, try idle("end", at: 15)])

        #expect(items.map(\.id) == ["report", "owner", "step", "answer"])
        #expect(items.first { $0.id == "step" }?.notes.map(\.text) == ["I’m sending the captions to the copy desk."])
        #expect(items.first { $0.id == "step" }?.notes.map(\.sourceMessage) == [step.id])
        #expect(items.first { $0.id == "step" }?.first.words(in: step.parts[0]) == nil)
        #expect(items.last?.first.words(in: answer.parts[0]) == "The captions are with the copy desk.")
    }

    @Test func aDelegationStreamsThenFoldsOnlyWhenAReadableReplyFollows() throws {
        let owner = try row("owner", "user", at: 11, ["text": "Could you check the margins?"])
        let words: OCValue = ["type": "text", "text": "I’ll send the margins for review."]
        let writing = try row("step", "assistant", at: 12, ["content": [words]])
        let delegated = try row("step", "assistant", at: 12, ["finish": "tool-calls", "content": [
            words, ["type": "tool", "name": "subagent", "id": "delegate", "state": [
                "status": "completed", "input": ["prompt": "Check the margins."],
                "metadata": ["sessionID": "ses_review"],
            ]],
        ]])
        let ended = try row("failed", "idle", at: 15, ["outcome": "failed"])
        let quiet = try assistant("quiet", "<quiet>No update.</quiet>", at: 14)
        let unrelated = try row("next", "user", at: 15, ["text": "What time is it?"])
        let newReply = try assistant("next-reply", "It’s four o’clock.", at: 16)

        #expect(transcriptItems([owner, writing]).last?.first.words(in: writing.parts[0]) == "I’ll send the margins for review.")
        #expect(transcriptItems([owner, delegated]).last?.first.words(in: delegated.parts[0]) == "I’ll send the margins for review.")
        let closing = try assistant("closing", "The margins are with the reviewer.", at: 14)
        let folded = transcriptItems([owner, delegated, closing]).first { $0.id == delegated.id }
        #expect(folded?.notes.map(\.text) == ["I’ll send the margins for review."])
        #expect(folded?.first.words(in: delegated.parts[0]) == nil)
        let opening = OCInternalMessages.project(in: [owner, writing], shown: [owner.id, writing.id])
        let watched = opening.watchedHandoffParts(visibleTail: writing)
        let streaming = try row(closing.id, "assistant", at: 14, ["content": [["type": "text", "text": "The margins"]]])
        let shown: Set<String> = [owner.id, delegated.id, closing.id]
        let before = OCInternalMessages.project(in: [owner, delegated, streaming], shown: shown,
                                               watchingHandoff: watched)
        let after = OCInternalMessages.project(in: [owner, delegated, closing], shown: [owner.id, delegated.id, closing.id],
                                              watchingHandoff: before.watchedHandoffParts(visibleTail: streaming))
        let opened = OCInternalMessages.project(in: [owner, delegated, closing], shown: [owner.id, delegated.id, closing.id])
        let acrossGap = OCInternalMessages.project(in: [owner, delegated, closing], shown: shown,
                                                  gaps: [closing.id: "earlier"], watchingHandoff: watched)
        #expect(before.foldedWatchedHandoff.isEmpty)
        #expect(after.foldedWatchedHandoff == watched, "The streamed closing reply must not replace the watched note.")
        #expect(opened.foldedWatchedHandoff.isEmpty, "Opening already folded history must not imply live motion.")
        #expect(acrossGap.foldedWatchedHandoff.isEmpty, "A closing reply cannot complete a watched handoff across missing history.")
        #expect(acrossGap.items.last?.gap == "earlier")
        for tail in [[ended], [quiet, ended], [unrelated, newReply]] {
            let visible = transcriptItems([owner, delegated] + tail).first { $0.id == delegated.id }
            #expect(visible?.first.words(in: delegated.parts[0]) == "I’ll send the margins for review.")
            #expect(visible?.notes.isEmpty == true)
        }
    }

    @Test(arguments: [false, true])
    func plainOwnerRepliesShowEveryStreamingPrefix(afterTool: Bool) throws {
        let owner = try row("owner", "user", at: 11, ["text": "Can you tell me how it went?"])
        let tool = try row("read", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "tool", "name": "read", "id": "read", "state": ["status": "completed"]],
        ]])
        let start = afterTool ? [owner, tool] : [owner]
        for prefix in ["The", "The check", "The check passed."] {
            let writing = try row("stream", "assistant", at: 13, ["content": [["type": "text", "text": .string(prefix)]]])
            let visible = transcriptItems(start + [writing]).last
            #expect(visible?.id == writing.id)
            #expect(visible?.first.words(in: writing.parts[0]) == prefix)
        }
    }

    @Test func onlyStructuredCompletedPromptCallsFoldInAnOwnerTurn() throws {
        let owner = try row("owner", "user", at: 11, ["text": "Could you pass this on?"])
        let closing = try assistant("answer", "The design desk has your request.", at: 14)
        let end = try idle("end", at: 15)
        for (name, status, asCall, folds) in [
            ("opencode.session.prompt", "completed", true, true),
            ("opencode.session.prompt", "error", true, false),
            ("opencode.session.prompt", "running", true, false),
            ("opencode.session.prompt", "completed", false, false),
            ("opencode.session.search", "completed", true, false),
        ] {
            let trace: OCValue = ["tool": .string(name), "status": .string(status),
                "input": ["sessionID": "ses_design", "text": "Review the layout."]]
            let step = try row("step", "assistant", at: 13, ["sessionID": "ses_channel", "finish": "tool-calls", "content": [
                ["type": "text", "text": "I’m checking the design desk’s queue."],
                ["type": "tool", "name": "execute", "id": "script", "state": [
                    "status": "completed",
                    "input": ["code": "// tools.opencode.session.prompt({sessionID: 'ses_design'})"],
                    "metadata": ["toolCalls": .array(asCall ? [trace] : [])],
                ]],
            ]])
            let item = try #require(transcriptItems([owner, step, closing, end]).first { $0.id == step.id })
            #expect(item.notes.isEmpty == !folds)
            #expect((item.first.words(in: step.parts[0]) == nil) == folds)
        }
    }

    @Test func aNormalOwnerProgressNoteRemainsFullWithoutWaitingForTheClosingReply() throws {
        let owner = try row("owner", "user", at: 11, ["text": "Please check the proof."])
        let step = try row("step", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "I’ll read the proof first."],
            ["type": "tool", "name": "read", "id": "ordinary", "state": ["status": "completed"]],
        ]])
        let item = try #require(transcriptItems([owner, step]).last)
        #expect(item.first.words(in: step.parts[0]) == "I’ll read the proof first.")
        #expect(item.notes.isEmpty)
    }

    @Test func aSuccessfulBackgroundDelegationStaysCompactWithoutAClosingReply() throws {
        let start = try handoff("incoming", from: "ses_review", text: "The sample is ready.", at: 11)
        let step = try row("step", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "There was a problem with the second sample."],
            ["type": "tool", "name": "subagent", "id": "delegate", "state": [
                "status": "completed", "input": ["prompt": "Verify the second sample."],
                "metadata": ["sessionID": "ses_verify"],
            ]],
        ]])
        let quiet = try assistant("quiet", "<quiet>No update.</quiet>", at: 13)
        let final = try idle("end", at: 14)
        let items = transcriptItems([start, step, quiet, final])

        #expect(items.map(\.id) == ["incoming"])
        #expect(items.first?.notes.map(\.text) == ["There was a problem with the second sample."])
    }

    @Test(arguments: ["subagent", "execute"])
    func aFailedLaunchDoesNotHideItsOnlyExplanation(tool: String) throws {
        let start = try handoff("incoming", from: "ses_review", text: "The proof is ready.", at: 11)
        let words = "The second proof couldn't reach the reviewer."
        let trace: OCValue = ["tool": "opencode.session.prompt", "status": "error",
                              "input": ["sessionID": "ses_review"]]
        let step = try row("step", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "text", "text": .string(words)],
            ["type": "tool", "name": .string(tool), "id": "send", "time": ["ran": 12], "state": [
                "status": .string(tool == "subagent" ? "error" : "completed"), "metadata": ["toolCalls": [trace]],
            ]],
        ]])
        let end = try row("end", "idle", at: 13, ["outcome": "failed"])
        let items = transcriptItems([start, step, end])
        #expect(items.first?.notes.isEmpty == true)
        #expect(items.first { $0.id == step.id }?.first.words(in: step.parts[0]) == words)
    }
    @Test func aQuietEndingDoesNotHideAFailedHandoffExplanation() throws {
        let start = try row("wake", "synthetic", at: 11, ["metadata": ["source": "subagent"]])
        let words = "The handoff did not reach the other chat."
        let trace: OCValue = ["tool": "opencode.session.prompt", "status": "error",
                              "input": ["sessionID": "ses_other"]]
        let step = try row("step", "assistant", at: 12, ["sessionID": "ses_channel", "finish": "tool-calls", "content": [
            ["type": "text", "text": .string(words)],
            ["type": "tool", "name": "execute", "id": "send", "state": [
                "status": "completed", "metadata": ["toolCalls": [trace]],
            ]],
        ]])
        let reply = try assistant("closing", "I checked the logs.\n<quiet>No update.</quiet>", at: 13)
        let final = try idle("end", at: 14)

        let items = transcriptItems([start, step, reply, final])

        let visible = items.first { $0.id == step.id && $0.showsMessage }?.first
        #expect(visible?.words(in: step.parts[0]) == words)
        #expect(!items.contains { $0.id == reply.id && $0.showsMessage })
    }

    @Test func aProtectedWakeOnlyKeepsToolProseWrittenAfterIt() throws {
        func worker(_ id: String, _ at: Int) throws -> OCMessage {
            try row(id, "synthetic", at: at, ["metadata": ["source": "subagent"]])
        }
        func step(_ id: String, _ words: String, _ at: Int) throws -> OCMessage {
            try row(id, "assistant", at: at, ["finish": "tool-calls", "content": [
                ["type": "text", "text": .string(words)],
                ["type": "tool", "name": "read", "id": "read", "state": ["status": "completed"]],
            ]])
        }
        let report = try worker("wake", 10)
        let workBefore = try step("earlier", "I will check the original.", 11)
        let update = try row("update", "synthetic", at: 12, ["metadata": ["source": "unbound-updates"]])
        let protectedStep = try step("protected", "The copy is incomplete; retry from the original.", 13)
        let marker = try assistant("marker", "<quiet>No update.</quiet>", at: 14)
        let later = try worker("later", 20)
        let ordinaryStep = try step("ordinary", "I will inspect the logs.", 21)
        let ordinaryMarker = try assistant("ordinary-marker", "<quiet>No update.</quiet>", at: 22)
        let items = try transcriptItems([report, workBefore, update, protectedStep, marker, idle("end-one", at: 15),
                                         later, ordinaryStep, ordinaryMarker, idle("end-two", at: 23)])

        let unfoldedAssistants = items.filter { $0.showsMessage && $0.first.type == "assistant" }.map(\.id)
        #expect(unfoldedAssistants == [protectedStep.id])
        let folded = Set(items.flatMap(\.notes).map(\.sourceMessage))
        #expect(folded.isSuperset(of: [workBefore.id, ordinaryStep.id]))
    }

    @Test func theNewDividerKeepsItsRowWithoutUnfoldingTheHandoff() throws {
        let owner = try row("owner", "user", at: 11, ["text": "Send the new sample for review."])
        let mixed = try row("mixed", "assistant", at: 12, ["finish": "stop", "content": [
            ["type": "text", "text": "I’ll send the copy to the layout desk."],
            ["type": "tool", "name": "subagent", "id": "handoff", "state": [
                "status": "completed", "input": ["prompt": "Review the sample."],
                "metadata": ["sessionID": "ses_layout"],
            ]],
            ["type": "text", "text": "The layout desk has your sample."],
        ]])
        let rows = [try idle("prior", at: 10), owner, mixed, try idle("end", at: 20)]
        let boundary = try #require(OCUnreadDivider.boundary(session: chat(), messages: rows))
        #expect(boundary == mixed.id)
        let item = try #require(transcriptItems(rows, unreadAnchor: boundary).first { $0.id == boundary })

        #expect(item.showsMessage)
        #expect(item.notes.map(\.text) == ["I’ll send the copy to the layout desk."])
        #expect(item.first.parts.compactMap { item.first.words(in: $0) } == ["The layout desk has your sample."])

        let quoted = try #require(transcriptItems(rows, keeping: [boundary], unreadAnchor: boundary).first { $0.id == boundary })
        #expect(quoted.notes.isEmpty, "Being unread must not remove the normal protection for a quote target.")
        #expect(quoted.first.words(in: mixed.parts[0]) == "I’ll send the copy to the layout desk.")
    }

    @Test func closingProseAfterTheHandoffInTheSameStepStaysFull() throws {
        let owner = try row("owner", "user", at: 11, ["text": "Please send the sample to review."])
        let step = try row("step", "assistant", at: 12, ["finish": "stop", "content": [
            ["type": "text", "text": "I’ll send the newest copy."],
            ["type": "tool", "name": "subagent", "id": "delegate", "state": [
                "status": "completed", "input": ["prompt": "Review the sample."],
                "metadata": ["sessionID": "ses_review"],
            ]],
            ["type": "text", "text": "The reviewer has your copy."],
        ]])
        let item = try #require(transcriptItems([owner, step, try idle("end", at: 13)]).last)

        #expect(item.notes.map(\.text) == ["I’ll send the newest copy."])
        #expect(item.showsMessage)
        #expect(item.first.parts.compactMap { item.first.words(in: $0) } == ["The reviewer has your copy."])
    }

    @Test func aRunningLaunchKeepsItsProseUntilAReadableReply() throws {
        let owner = try row("owner", "user", at: 11, ["text": "Could you check the margins?"])
        let running = try row("step", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "I’ll send the margins for review."],
            ["type": "tool", "name": "subagent", "id": "delegate", "state": [
                "status": "running", "input": ["prompt": "Check the margins."],
                "metadata": ["sessionID": "ses_review"],
            ]],
        ]])
        let item = try #require(transcriptItems([owner, running]).last)
        #expect(item.id == running.id)
        #expect(item.first.words(in: running.parts[0]) == "I’ll send the margins for review.")
        #expect(item.notes.isEmpty)
    }

    @Test func earlierOrdinaryProgressOrFileDoesNotMoveIntoTheHandoff() throws {
        let owner = try row("owner", "user", at: 11, ["text": "Please check the proof."])
        let ordinary: OCValue = ["type": "text", "text": "I’ll open the proof first."]
        let note: OCValue = ["type": "text", "text": "I’ll send the new page to the copy desk."]
        let read: OCValue = ["type": "tool", "name": "read", "id": "read", "state": ["status": "running"]]
        let file: OCValue = ["type": "tool", "name": "read", "id": "file", "state": [
            "status": "completed", "content": [
                ["type": "file", "name": "proof.txt", "mime": "text/plain", "uri": "data:text/plain,proof"],
            ],
        ]]
        let handoff: OCValue = ["type": "tool", "name": "subagent", "id": "delegate", "state": [
            "status": "completed", "input": ["prompt": "Check the page."], "metadata": ["sessionID": "ses_copy"],
        ]]
        let initial = try row("step", "assistant", at: 12, ["content": [ordinary, read]])
        #expect(transcriptItems([owner, initial]).last?.first.words(in: initial.parts[0]) == "I’ll open the proof first.")
        let answer = try assistant("answer", "The copy desk has your proof.", at: 13)
        let combined = try row("step", "assistant", at: 12, ["finish": "tool-calls", "content": [ordinary, read, note, handoff]])
        let folded = try #require(transcriptItems([owner, combined, answer]).first { $0.id == "step" })
        #expect(folded.first.words(in: combined.parts[0]) == "I’ll open the proof first.")
        #expect(folded.notes.map(\.text) == ["I’ll send the new page to the copy desk."])

        let withFile = try row("step", "assistant", at: 12, ["finish": "tool-calls", "content": [file, note, handoff]])
        let kept = try #require(transcriptItems([owner, withFile, answer]).first { $0.id == "step" })
        #expect(kept.first.parts[0].tool?.files.first?.name == "proof.txt")
        #expect(kept.notes.map(\.id) == [withFile.parts[1].id])
        #expect(kept.notes.first?.handoff == withFile.parts[2].id)
    }

    @Test func anUnclassifiedTailDoesNotUnfoldAnEarlierAgentNote() throws {
        let start = try handoff("received", from: "ses_worker", text: "The sample is ready.", at: 11)
        let known: [OCValue] = [
            ["type": "text", "text": "I’ll read the first result."],
            ["type": "tool", "name": "read", "id": "read", "state": ["status": "completed"]],
        ]
        let tail: OCValue = ["type": "text", "text": "Now the other result."]
        let first = try row("step", "assistant", at: 12, ["content": .array(known)])
        let second = try row("step", "assistant", at: 12, ["content": .array(known + [tail])])
        let settled = try row("step", "assistant", at: 12, ["finish": "tool-calls", "content": .array(known + [tail,
            ["type": "tool", "name": "read", "id": "read_second", "state": ["status": "completed"]],
        ])])
        #expect(transcriptItems([start, first]).map(\.id) == ["received"])
        let streaming = transcriptItems([start, second])
        #expect(streaming.map(\.id) == ["received", "step"])
        #expect(streaming.first?.notes.map(\.text) == ["I’ll read the first result."])
        #expect(streaming.last?.first.words(in: second.parts[2]) == "Now the other result.")
        #expect(transcriptItems([start, settled]).first?.notes.map(\.text) ==
                ["I’ll read the first result.", "Now the other result."])
    }

    @Test func aCoordinatorWorkingNoteSharesItsHandoffAfterAToolCall() throws {
        let start = try handoff("received", from: "ses_worker", text: "The sample is ready to check.", at: 11)
        let note = try row("note", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "I’ll check the sample."],
            ["type": "tool", "name": "read", "id": "tool_read", "state": ["status": "completed"]],
        ]])
        let final = try assistant("final", "The sample passed.", at: 13)
        let rows = [start, note, final, try idle("done", at: 20)]
        let items = transcriptItems(rows)
        #expect(ids(items) == [["received"], ["final"]])
        #expect(items[0].notes.map(\.text) == ["I’ll check the sample."])
        #expect(items[0].notes.map(\.sourceMessage) == [note.id])
    }

    @Test func quotingAnInternalMessageKeepsTheTurnsNotesFolded() throws {
        let start = try handoff("received", from: "ses_worker", text: "The sample is ready to check.", at: 11)
        let note = try row("note", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "I’ll check the sample."],
            ["type": "tool", "name": "read", "id": "tool_read", "state": ["status": "completed"]],
        ]])
        let final = try assistant("final", "The sample passed.", at: 13)
        let rows = [start, note, final, try idle("done", at: 20)]
        let normal = transcriptItems(rows)
        #expect(ids(normal) == [["received"], ["final"]])
        #expect(normal[0].notes.map(\.id) == [note.parts[0].id])

        let quotedHandoff = transcriptItems(rows, keeping: [start.id], quotedRows: [start.id], quotedParts: [start.id])
        #expect(quotedHandoff[0].notes.map(\.id) == [note.parts[0].id])
        #expect(quotedHandoff.first { $0.id == note.id }?.showsMessage != true)

        let quotedNote = transcriptItems(rows, keeping: [note.id], quotedRows: [note.id], quotedParts: [note.parts[0].id])
        #expect(quotedNote.flatMap(\.notes).map(\.id).contains(note.parts[0].id))
        #expect(quotedNote.first { $0.id == note.id }?.showsMessage != true)

        let owner = try row("owner", "user", at: 11, ["text": "Please check the proof."])
        let workNote: OCValue = ["type": "text", "text": "I’ll send the new page to the copy desk."]
        let read: OCValue = ["type": "tool", "name": "read", "id": "read", "state": ["status": "running"]]
        let handoffTool: OCValue = ["type": "tool", "name": "subagent", "id": "delegate", "state": [
            "status": "completed", "input": ["prompt": "Check the page."], "metadata": ["sessionID": "ses_copy"],
        ]]
        let combined = try row("step", "assistant", at: 12, ["finish": "tool-calls", "content": [read, workNote, handoffTool]])
        let answer = try assistant("answer", "The copy desk has your proof.", at: 13)
        let outgoing = transcriptItems([owner, combined, answer], keeping: [combined.id], quotedRows: [combined.id],
                                       quotedParts: [combined.parts[1].id])
        #expect(outgoing.flatMap(\.notes).map(\.id).contains(combined.parts[1].id))
    }

    @Test(arguments: [false, true])
    func aSubstantiveQuietTailRemainsAVisibleMarkedReply(_ endsWithRoutineMarker: Bool) throws {
        let opener = try row("worker", "synthetic", at: 2, ["text": "I checked the backup.",
            "metadata": ["source": "subagent", "childID": "ses_backup", "state": "completed"]])
        let warning = "The backup needs attention.\n<quiet>The backup failed; renew the key.</quiet>"
        let answer = try assistant("backup", warning + (endsWithRoutineMarker ? "\n<quiet>No update.</quiet>" : ""), at: 3)
        let rows = [try idle("prior", at: 1), opener, answer, try idle("done", at: 4)]
        let visible = transcriptItems(rows).first { $0.id == answer.id && $0.showsMessage }?.first
        let words = visible.map { row in row.parts.compactMap { row.words(in: $0) }.joined() }
        #expect(words == "The backup needs attention.\nThe backup failed; renew the key.")
        #expect(OCNewReply.news(in: rows, marked: 4) == [answer.id])
        #expect(OCNewReply.delivered(in: rows, marked: 4).map(\.id) == [answer.id])
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: quietRepliesFixture.path),
                   "Needs repository fixture apple/Tests/StockOpenCode/quiet-replies.json"))
    func quietRepliesMatchTheSharedServerFixture() throws {
        struct Scenario: Decodable {
            enum Turn: String, Decodable { case owner, background }
            let id: String
            let turn: Turn
            let parts: [String]
            let visibleText: String
            let alert: Bool
        }
        let cases = try JSONDecoder().decode([Scenario].self, from: Data(contentsOf: quietRepliesFixture))
        try #require(!cases.isEmpty)
        for scenario in cases {
            let opener = switch scenario.turn {
            case .owner: try row("owner", "user", at: 2, ["text": "How did the backup go?"])
            case .background: try handoff("worker", from: "ses_backup", text: "Check the backup.", at: 2)
            }
            let content = scenario.parts.map { text -> OCValue in ["type": "text", "text": .string(text)] }
            let answer = try row(scenario.id, "assistant", at: 3, ["finish": "stop", "content": .array(content)])
            let rows = [try idle("prior", at: 1), opener, answer, try idle("done", at: 4)]
            let visible = transcriptItems(rows).first { $0.id == answer.id && $0.showsMessage }?.first
            let words = visible.map { message in
                // A native seam can occur inside a delimiter or even inside
                // a word. Compare the speech text before rendering bubbles.
                message.parts.compactMap { message.words(in: $0) }.joined()
            } ?? ""
            #expect(words.trimmingCharacters(in: .whitespacesAndNewlines) == scenario.visibleText, "\(scenario.id)")
            #expect(OCNewReply.news(in: rows, marked: 4) == (scenario.alert ? [answer.id] : []), "\(scenario.id)")
            #expect(OCNewReply.delivered(in: rows, marked: 4).map(\.id) == (scenario.alert ? [answer.id] : []), "\(scenario.id)")
        }
    }

    @Test(arguments: ["sp", "ps", "sr", "rs", "pr", "rp",
                      "spr", "srp", "psr", "prs", "rsp", "rps"], [false, true])
    func mixedQuietLinesKeepRealWordsInEitherAudience(_ order: String, split: Bool) throws {
        let words = "The backup failed; renew the key."
        let prose = "The backup needs attention."
        let routine = "<quiet>No update.</quiet>"
        let lines = order.map { $0 == "p" ? prose : $0 == "r" ? routine : "<quiet>\(words)</quiet>" }
        let expected = order.compactMap { $0 == "p" ? prose : $0 == "s" ? words : nil }
        let single = lines.joined(separator: "\n")
        let chunks = lines.enumerated().flatMap { index, line -> [String] in
            let separator = index == 0 ? "" : "\n"
            if line == prose { return [separator + line] }
            return [separator + String(line.prefix(4)), String(line.dropFirst(4).dropLast(3)), String(line.suffix(3))]
        }
        let parts: [OCValue] = (split ? chunks : [single]).map { ["type": "text", "text": .string($0)] }
        let prior = try idle("prior", at: 1)
        let done = try idle("done", at: 4)
        for owner in [false, true] {
            let opener = owner ? try row("owner", "user", at: 2, ["text": "How is the backup?"])
                : try handoff("worker", from: "ses_backup", text: "Check the backup.", at: 2)
            let streaming = try row("backup", "assistant", at: 3, ["content": .array(parts)])
            let answer = try row("backup", "assistant", at: 3, ["finish": "stop", "content": .array(parts)])
            let rows = [prior, opener, answer, done]
            let items = transcriptItems(rows)
            let contextual = "order \(order), split \(split), owner \(owner)"
            #expect(streaming.parts.compactMap { streaming.words(in: $0) }.joined(separator: "\n")
                    .split(whereSeparator: \.isNewline).map(String.init) == expected, "\(contextual)")
            let shouldFold = !owner && order == "pr"
            let visible = items.first { $0.id == answer.id && $0.showsMessage }?.first
            if shouldFold {
                #expect(visible == nil, "\(contextual)")
                let disclosure = try #require(items.first { $0.notes.contains { $0.id.hasPrefix(answer.id + "-") } })
                #expect(disclosure.isOpen(in: [disclosure.id]), "\(contextual)")
                #expect(disclosure.notes.map(\.text) == expected, "\(contextual)")
                #expect(OCNewReply.delivered(in: rows, marked: 4).isEmpty, "\(contextual)")
            } else {
                let reply = try #require(visible, "\(contextual)")
                let shown = reply.parts.compactMap { reply.words(in: $0) }.joined(separator: "\n")
                    .split(whereSeparator: \.isNewline).map(String.init)
                #expect(shown == expected, "\(contextual)")
                #expect(OCNewReply.delivered(in: rows, marked: 4).map(\.id) == [answer.id], "\(contextual)")
            }
        }
    }

    @Test(arguments: ["<quiet>No update.</quiet>", "<QUIET>No update.</quiet>", " <quiet>No update.</quiet>",
                      "<quiet>No update.</quiet> ", "<quiet>No Update.</quiet>"])
    func onlyTheExactLastNonblankRawQuietLineCanFold(_ marker: String) throws {
        let opener = try handoff("worker", from: "ses_backup", text: "Check the backup.", at: 2)
        let answer = try assistant("answer", "The backup was checked.\r\n" + marker + "\r\n \t\r\n", at: 3)
        let rows = [try idle("prior", at: 1), opener, answer, try idle("done", at: 4)]
        let exact = marker == "<quiet>No update.</quiet>"
        let turns = OCQuietTurns(in: rows)
        #expect(turns.replyIDs.contains(answer.id) == exact)
        #expect(transcriptItems(rows).contains { $0.id == answer.id && $0.showsMessage } == !exact)
        #expect(OCNewReply.delivered(in: rows, marked: 4, quietTurns: turns).map(\.id) == (exact ? [] : [answer.id]))
    }

    @Test(arguments: ["artifact_create", "artifact_update", "opencode_artifact_create", "opencode.artifact_update",
                      "execute-create", "execute-update", "artifact_delete"])
    func completedArtifactEditsKeepTheirFeedbackQuestionVisible(_ tool: String) throws {
        let opener = try handoff("worker", from: "ses_design", text: "Check the mockup.", at: 2)
        let nested = tool.hasPrefix("execute-")
        let receipt: OCValue = ["unboundArtifact": ["id": "art_mockup", "title": "Mockup"]]
        let name = nested ? "execute" : tool
        let metadata: OCValue = nested ? ["toolCalls": [
            ["tool": tool == "execute-create" ? "artifact_create" : "opencode.artifact_update",
             "status": "completed", "metadata": receipt],
        ]] : receipt
        let artifact = try row("artifact", "assistant", at: 3, ["finish": "tool-calls", "content": [
            ["type": "tool", "id": "call", "name": .string(name), "state": ["status": "completed", "metadata": metadata]],
        ]])
        let prose = "The mockup is ready. Which one do you prefer?"
        let answer = try assistant("answer", prose + "\n<quiet>No update.</quiet>", at: 4)
        let rows = [try idle("prior", at: 1), opener, artifact, answer, try idle("done", at: 5)]
        let keepsReply = tool != "artifact_delete"
        let visible = transcriptItems(rows).first { $0.id == answer.id && $0.showsMessage }?.first
        #expect(visible.map { row in row.parts.compactMap { row.words(in: $0) } } == (keepsReply ? [prose] : nil))
        #expect(OCNewReply.delivered(in: rows, marked: 5).map(\.id) == (keepsReply ? [answer.id] : []))
    }

    @Test func aQuietEndingFoldsTheWorkingStepsButNotAnIndependentReply() throws {
        let cause = try handoff("input", from: "ses_inventory", text: "Refresh the spare key list.", at: 1)
        let prior = try assistant("prior", "The front door has its own key.", at: 2)
        let work = try row("work", "assistant", at: 3, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "Checking the drawer."],
            ["type": "tool", "id": "read", "name": "read", "state": ["status": "completed"]],
            ["type": "text", "text": "The drawer has a combination lock."],
        ]])
        let answer = try assistant("answer", "The spare key is in the blue drawer.\n\n<quiet>No update.</quiet>", at: 4)
        let rows = [cause, prior, work, answer, try idle("idle", at: 5)]
        let items = transcriptItems(rows)
        #expect(items.filter(\.showsMessage).map(\.id) == [prior.id, work.id])
        let shownWork = try #require(items.first { $0.id == work.id && $0.showsMessage })
        #expect(shownWork.first.parts.compactMap { shownWork.first.words(in: $0) } == ["The drawer has a combination lock."])
        #expect(items.flatMap(\.notes).map(\.text) == ["Checking the drawer.", "The spare key is in the blue drawer."])
        #expect(OCNewReply.news(in: rows, marked: 5) == [])
        #expect(OCNewReply.delivered(in: rows, marked: 5).isEmpty)
    }

    @Test func aQuietEndingKeepsTheIncomingHandoffsAttachmentInTheConversation() throws {
        let intake = try row("intake", "user", at: 1, ["text": "Inventory list.",
            "metadata": ["sessionOrigin": ["sessionID": "ses_inventory"]],
            "files": [["mime": "text/plain", "name": "inventory.txt", "data": "VGVzdA=="]]])
        let answer = try assistant("answer", "The spare key is in the blue drawer.\n<quiet>No update.</quiet>", at: 2)
        let items = transcriptItems([intake, answer, try idle("idle", at: 3)])
        let visible = try #require(items.first { $0.id == intake.id && $0.showsMessage })
        #expect(visible.first.files.map(\.name) == ["inventory.txt"])
        #expect(items.filter(\.showsMessage).map(\.id) == [intake.id])
        #expect(items.flatMap(\.notes).map(\.text) == ["The spare key is in the blue drawer."])
    }

    @Test func deletingTheOwnersInterjectionDoesNotMakeTheirReplyBackgroundWork() throws {
        let intake = try handoff("intake", from: "ses_inventory", text: "Refresh the list.", at: 1)
        let owner = try row("owner", "user", at: 2, ["text": "Where is the key?"])
        let words = "The spare key is in the blue drawer."
        let answer = try assistant("answer", words + "\n<quiet>No update.</quiet>", at: 3)
        let end = try idle("idle", at: 4)
        let turns = OCQuietTurns(in: [intake, owner, answer, end])
        let items = OCInternalMessages.project(in: [intake, answer, end], shown: [intake.id, answer.id],
                                               quietTurns: turns, removed: [owner.id]).items
        let visible = try #require(items.first { $0.id == answer.id && $0.showsMessage })
        #expect(visible.first.parts.compactMap { visible.first.words(in: $0) } == [words])
        #expect(!items.flatMap(\.messages).contains { $0.id == owner.id })
    }

    @Test(arguments: ["error", "cancelled", "unbound-updates", "unbound-result-return", "unbound-wrap-up", "unbound-earlier"])
    func protectedSyntheticWakesKeepTheCurrentReplyButNotTheNextRoutineTurnVisible(_ wake: String) throws {
        let workerState = ["error", "cancelled"].contains(wake)
        let metadata: OCValue = workerState ? ["source": "subagent", "state": .string(wake)] : ["source": .string(wake)]
        let protectedWake = try row("protected", "synthetic", at: 3, ["text": "An owner-facing update.", "metadata": metadata])
        let routine = try row("routine", "synthetic", at: 2, ["text": "A routine worker result.",
            "metadata": ["source": "subagent", "state": "completed"]])
        let prose = "The latest backup needs attention."
        let marker = "\n<quiet>No update.</quiet>"
        let answer = try assistant("answer", prose + marker, at: 4)
        let done = try idle("done", at: 5)
        let next = try row("next", "synthetic", at: 6, ["text": "A routine worker result.",
            "metadata": ["source": "subagent", "state": "completed"]])
        let routineAnswer = try assistant("routine-answer", "The other backup is fine." + marker, at: 7)
        let end = try idle("end", at: 8)

        // The protection applies even when a valid internal opener came first,
        // and a fresh idle receipt ends its scope.
        for opening in [[protectedWake], [routine, protectedWake]] {
            let rows = opening + [answer, done, next, routineAnswer, end]
            let turns = OCQuietTurns(in: rows)
            #expect(turns.replyIDs == [routineAnswer.id])
            let visible = try #require(transcriptItems(rows).first { $0.id == answer.id && $0.showsMessage })
            #expect(visible.first.parts.compactMap { visible.first.words(in: $0) } == [prose])
            #expect(OCNewReply.delivered(in: rows, marked: 5, quietTurns: turns).map(\.id) == [answer.id])
        }
    }

    @Test func closedTurnClassificationIsReusedAcrossReadersAndAnOpenTail() throws {
        let prefix = try (0..<50).flatMap { index in
            let start = index * 10
            return try [
                handoff("input-\(index)", from: "ses_notes", text: "Check the sample.", at: start),
                assistant("reply-\(index)", "The sample is in the drawer.\n<quiet>No update.</quiet>", at: start + 1),
                idle("idle-\(index)", at: start + 2),
            ]
        }
        let intake = try handoff("next", from: "ses_notes", text: "Check the other sample.", at: 510)
        let draft = try assistant("draft", "Still checking.", at: 511)
        let final = try assistant("draft", "The other sample is here.\n<quiet>No update.</quiet>", at: 511)
        let end = try idle("done", at: 512)
        var index = OCQuietTurnIndex()
        let first = index.refresh(in: prefix + [intake, draft])
        #expect(index.classifications == 50)
        #expect(!first.replyIDs.contains(draft.id))
        let stillOpen = index.refresh(in: prefix + [intake, final])
        #expect(index.classifications == 50)
        #expect(!stillOpen.replyIDs.contains(final.id))

        let rows = prefix + [intake, final, end]
        let turns = index.refresh(in: rows)
        #expect(index.classifications == 51)
        #expect(turns.replyIDs.contains(final.id))
        #expect(OCNewReply.delivered(in: rows, marked: 512, quietTurns: turns).isEmpty)
        #expect(OCNewReply.news(in: rows, marked: 512, quietTurns: turns).isEmpty)
        let projection = OCInternalMessages.project(in: rows, shown: [final.id], quietTurns: turns)
        #expect(projection.items.flatMap(\.notes).map(\.text) == ["The other sample is here."])
        _ = index.refresh(in: rows)
        #expect(index.classifications == 51)
    }

    @Test func cachedQuietProseKeepsNativeOffsetsAndRespectsWorkingNotesAndPins() throws {
        let intake = try handoff("intake", from: "ses_notes", text: "Check the sample.", at: 1)
        let work = try row("work", "assistant", at: 2, ["finish": "tool-calls", "content": [
            ["type": "reasoning", "text": "Thinking"],
            ["type": "text", "text": "Checking the drawer."],
            ["type": "tool", "id": "read", "name": "read", "state": ["status": "completed"]],
            ["type": "text", "text": "The lock is painted blue."],
        ]])
        let answer = try row("answer", "assistant", at: 3, ["finish": "stop", "content": [
            ["type": "reasoning", "text": "Thinking"],
            ["type": "text", "text": "The sample is here.\n"],
            ["type": "text", "text": "<quiet>No update.</quiet>"],
        ]])
        let end = try idle("idle", at: 4)
        let rows = [intake, work, answer, end]
        let shown: Set<String> = [intake.id, work.id, answer.id]
        var index = OCQuietTurnIndex()
        let turns = index.refresh(in: rows)
        let projected = OCInternalMessages.project(in: rows, shown: shown, quietTurns: turns)
        let notes = projected.items.flatMap(\.notes)
        #expect(notes.map(\.id) == ["work-1", "answer-1"])
        #expect(notes.map(\.offset) == [1, 1])
        #expect(notes.map(\.text) == ["Checking the drawer.", "The sample is here."])
        #expect(projected.items.first { $0.id == work.id && $0.showsMessage }?.first.parts.last?.text ==
                "The lock is painted blue.")

        let pinned = OCInternalMessages.project(in: rows, shown: shown, keeping: [work.id], quietTurns: turns)
        #expect(pinned.items.flatMap(\.notes).map(\.id) == ["answer-1"])
        let visibleWork = try #require(pinned.items.first { $0.id == work.id && $0.showsMessage })
        #expect(visibleWork.first.parts[1].text == "Checking the drawer.")
        let removed = OCInternalMessages.project(in: [intake, end], shown: [intake.id], quietTurns: turns,
                                                 removed: [work.id, answer.id])
        #expect(removed.items.flatMap(\.notes).isEmpty)
        #expect(index.classifications == 1)
    }

    @Test func cachedClosedTurnsRecheckOnlyChangedProofAfterGapRepairAndReplacement() throws {
        let intake = try handoff("intake", from: "ses_notes", text: "Check the sample.", at: 1)
        let answer = try assistant("answer", "The sample is here.\n<quiet>No update.</quiet>", at: 2)
        let end = try idle("idle", at: 3)
        let next = try handoff("next", from: "ses_notes", text: "Check again.", at: 4)
        let second = try assistant("second", "Still here.\n<quiet>No update.</quiet>", at: 5)
        let done = try idle("done", at: 6)
        let rows = [intake, answer, end, next, second, done]
        var index = OCQuietTurnIndex()
        #expect(index.refresh(in: rows).replyIDs == [answer.id, second.id])
        #expect(index.refresh(in: rows, gaps: [answer.id]).replyIDs == [second.id])
        #expect(index.classifications == 3)
        #expect(index.refresh(in: rows).replyIDs == [answer.id, second.id])
        #expect(index.classifications == 4)

        let changed = try assistant(answer.id, "The sample was missing.", at: 2)
        let replaced = [intake, changed, end, next, second, done]
        #expect(index.refresh(in: replaced).replyIDs == [second.id])
        #expect(index.classifications == 5)
        #expect(index.refresh(in: [next, second, done], hasEarlier: true).replyIDs.isEmpty)
        #expect(index.classifications == 6)
        let reconnected = index.refresh(in: rows)
        #expect(reconnected.replyIDs == [answer.id, second.id])
        #expect(index.classifications == 8)
        #expect(reconnected.anchors(removed: [answer.id]) == [second.id: next.id])
        #expect(reconnected.anchors() == [answer.id: intake.id, second.id: next.id])
        #expect(index.classifications == 8)
    }

    @Test func latestReplyDoesNotClassifyOlderClosedTurns() throws {
        let quiet = try (0..<50).flatMap { index in
            try [handoff("input-\(index)", from: "ses_notes", text: "Check.", at: index * 10),
                 assistant("reply-\(index)", "Still here.\n<quiet>No update.</quiet>", at: index * 10 + 1),
                 idle("idle-\(index)", at: index * 10 + 2)]
        }
        let owner = try row("owner", "user", at: 510, ["text": "Where is the sample?"])
        let reply = try assistant("latest", "In the drawer.", at: 511)
        var classified = 0
        let latest = OCNewReply.latest(in: quiet + [owner, reply, try idle("done", at: 512)], marked: 500) {
            classified += 1
            return OCInternalMessages.quietTurn(in: $0)
        }
        #expect(latest == reply.id)
        #expect(classified == 1)
    }

    @Test(arguments: ["owner", "steered", "answered", "failed", "unknown"]) @MainActor
    func aQuietEndingKeepsOwnerUnknownAndFailedRepliesVisible(_ scenario: String) throws {
        let cause = try handoff("input", from: "ses_inventory", text: "Refresh the list.", at: 1)
        let owner = try row("owner", "user", at: 2, ["text": "Which drawer?"])
        let question = try row("question", "assistant", at: 2, ["finish": "tool-calls", "content": [
            ["type": "tool", "id": "question", "name": "question", "state": ["status": "completed"]],
        ]])
        let prefix = "The spare key is in the blue drawer."
        let answer = try assistant("answer", prefix + "\n\n<quiet>No update.</quiet>", at: 3)
        let end = try row("idle", "idle", at: 4, ["outcome": scenario == "failed" ? "failed" : "succeeded"])
        let start: [OCMessage] = switch scenario {
        case "owner": [owner, cause]
        case "steered": [cause, owner]
        case "answered": [cause, question]
        case "failed": [cause]
        default: [cause] // The previous page may contain the owner's prompt.
        }
        let items = transcriptItems(start + [answer, end], hasEarlier: scenario == "unknown")
        let result = try #require(items.first { $0.id == answer.id && $0.showsMessage })
        #expect(answer.parts.compactMap { result.first.words(in: $0) } == [prefix])
        #expect(OCFindInProject.bodyText(answer) == prefix)
    }

    @Test func anUnfinishedAgentReplyShowsItsWordsFromTheFirstPart() throws {
        let cause = try handoff("received", from: "ses_worker", text: "The sample is ready.", at: 11)
        let pending = try row("pending", "assistant", at: 12, ["content": [
            ["type": "text", "text": "Checking the sample."],
        ]])
        let working = transcriptItems([cause, pending])
        let stopped = transcriptItems([cause, pending, try row("stop", "idle", at: 13, ["outcome": "interrupted"])])

        #expect(working.map(\.id) == ["received", "pending"])
        #expect(working[0].notes.isEmpty)
        #expect(working.last?.first.words(in: pending.parts[0]) == "Checking the sample.")
        #expect(stopped.map(\.id) == ["received", "pending", "stop"])
        #expect(stopped[1].first.words(in: pending.parts[0]) == "Checking the sample.")
    }

    @Test func verifiedBackgroundNotesAndOwnerSteeringDoNotMix() throws {
        let report = try row("report", "synthetic", at: 11, ["text": "Fixture done.", "metadata": ["source": "subagent"]])
        let tool: OCValue = ["type": "tool", "name": "read", "id": "read", "state": ["status": "completed"]]
        let before = try row("before", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "Checking its receipt."], tool,
        ]])
        let owner = try row("owner", "user", at: 13, ["text": "Please check the timestamps too."])
        let nextReport = try row("another", "synthetic", at: 14, ["text": "Another result.", "metadata": ["source": "subagent"]])
        let after = try row("after", "assistant", at: 15, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "I’ll check those too."], tool,
        ]])
        let quiet = try assistant("quiet", "<quiet>No update.</quiet>", at: 16)
        let items = transcriptItems([try idle("prior", at: 10), report, before, owner, nextReport, after, quiet])

        #expect(items.map(\.id) == ["report", "owner", "after"])
        #expect(items[0].notes.map(\.text) == ["Checking its receipt."])
        #expect(items.last?.first.words(in: after.parts[0]) == "I’ll check those too.")
    }

    @Test @MainActor func onlyProseBeforeTheToolMovesWhenAnErrorOrClosingTextSharesTheStep() throws {
        let cause = try handoff("received", from: "ses_worker", text: "The sample is ready to check.", at: 11)
        let tool: OCValue = ["type": "tool", "name": "read", "id": "read", "time": ["ran": 12], "state": ["status": "error"]]
        let reply = try row("step", "assistant", at: 12, ["finish": "stop", "content": [
            ["type": "text", "text": "I’ll check its receipt."], tool,
            ["type": "text", "text": "I couldn't open the receipt."],
        ], "error": ["type": "provider", "message": "Fixture failure"]])
        let items = transcriptItems([cause, reply, try row("failed", "idle", at: 20, ["outcome": "failed"])])

        #expect(items.map(\.id) == ["received", "step"])
        #expect(items[0].notes.map(\.text) == ["I’ll check its receipt."])
        #expect(items[1].first.parts.map(\.id) == reply.parts.map(\.id))
        #expect(items[1].first.parts.compactMap { items[1].first.words(in: $0) } == ["I couldn't open the receipt."])
        #expect(items[1].first.raw["error"] == reply.raw["error"])
        #expect(OCFindInProject.bodyText(reply) == "I’ll check its receipt.\nI couldn't open the receipt.")
    }

    @Test func aQuotedLiveNoteDoesNotLeaveAnEmptyKeptRow() throws {
        let cause = try handoff("received", from: "ses_worker", text: "Check the sample.", at: 11)
        let tool: OCValue = ["type": "tool", "name": "read", "id": "read", "state": ["status": "running"]]
        let live = try row("live", "assistant", at: 12, ["content": [
            ["type": "text", "text": "Checking the sample."], tool,
        ]])
        let part = live.parts[0].id
        let projection = OCInternalMessages.project(in: [cause, live], shown: [cause.id, live.id],
                                                    keeping: [live.id], liveStep: live.id, quotedParts: [part])
        #expect(projection.items.map(\.id) == [cause.id])
        #expect(projection.items.first?.notes.map(\.id) == [part])
    }

    @Test func pagedOrUnmarkedOriginsAndAnchoredCardsFailOpen() throws {
        let unknown = try row("unknown", "synthetic", at: 10, ["text": "This note is not classified."])
        let cause = try handoff("received", from: "ses_worker", text: "A result.", at: 11)
        let note = try row("note", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "Here are details for a card."],
            ["type": "tool", "name": "read", "id": "read", "state": ["status": "completed"]],
        ]])
        #expect(transcriptItems([unknown, note]).map(\.id) == ["note"])
        let later = try row("later", "synthetic", at: 11, ["text": "A later report.", "metadata": ["source": "subagent"]])
        #expect(transcriptItems([unknown, later, note]).map(\.id) == ["note"])
        #expect(transcriptItems([cause, note], hasEarlier: true).map(\.id) == ["received", "note"])
        #expect(transcriptItems([cause, note], keeping: ["note"]).map(\.id) == ["received", "note"])
    }

    @Test func streamingToolInputAndAnUnstartedToolErrorDoNotProveWorkingNotes() throws {
        let start = try handoff("received", from: "ses_worker", text: "The sample is ready.", at: 11)
        let prose: OCValue = ["type": "text", "text": "I couldn't finish checking the sample."]
        let incomplete = try row("stream", "assistant", at: 12, ["content": [prose,
            ["type": "tool", "name": "read", "id": "read", "state": ["status": "streaming", "input": "{"]],
        ]])
        let failed = try row("failure", "assistant", at: 12, ["content": [prose,
            ["type": "tool", "name": "read", "id": "read", "executed": true, "state": ["status": "error"]],
        ], "error": ["type": "provider", "message": "Malformed call"]])

        #expect(transcriptItems([start, incomplete]).last?.first.words(in: incomplete.parts[0]) ==
                "I couldn't finish checking the sample.")
        let terminal = transcriptItems([start, failed, try row("failed", "idle", at: 15, ["outcome": "failed"])])
        #expect(terminal[0].notes.isEmpty)
        #expect(terminal[1].first.words(in: failed.parts[0]) == "I couldn't finish checking the sample.")
    }

    @Test func notesKeepAnExistingGroupOfAdjacentHandoffsTogether() throws {
        let one = try handoff("one", from: "ses_worker", text: "The first sample is ready.", at: 11)
        let two = try handoff("two", from: "ses_worker", text: "The second sample is ready.", at: 12)
        let check = try row("step", "assistant", at: 13, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "I’ll read both receipts."],
            ["type": "tool", "name": "read", "id": "read", "state": ["status": "running"]],
        ]])
        let items = transcriptItems([one, two, check])

        #expect(ids(items) == [["one", "two"]])
        #expect(items[0].notes.map(\.text) == ["I’ll read both receipts."])
        #expect(items[0].positions["two"] == 1)
        #expect(items[0].notes.first?.position == 2)
    }

    @Test func skippingAQuestionMakesTheRestOfTheTurnOwnerFacing() throws {
        let cause = try handoff("received", from: "ses_worker", text: "The sample needs a choice.", at: 11)
        let skipped = try row("question", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "tool", "name": "question", "id": "question", "time": ["ran": 12], "state": [
                "status": "error", "error": ["message": .string(OCSessionClient.skippedQuestion)],
            ]],
        ]])
        let step = try row("step", "assistant", at: 13, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "I’ll read the original instead."],
            ["type": "tool", "name": "read", "id": "read", "state": ["status": "completed"]],
        ]])
        let final = try assistant("final", "I left the sample unchanged.", at: 14)
        let rows = [try idle("prior", at: 10), cause, skipped, step, final]
        let items = transcriptItems(rows)

        #expect(items.map(\.id) == ["received", "step", "final"])
        #expect(items[0].notes.isEmpty)
        #expect(OCNewReply.latest(in: rows) == "final")
    }
    @Test(arguments: ["automation", "unbound-finish", "unbound-updates"])
    func anInternalWakeFoldsOnlyUnprotectedProgress(_ source: String) throws {
        let trigger = try row("wake", "synthetic", at: 11, ["text": "Check the sample.", "metadata": ["source": .string(source)]])
        let note = try row("step", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "Reading the sample now."],
            ["type": "tool", "name": "read", "id": "read", "state": ["status": "completed"]],
        ]])
        let answer = try assistant("result", "The latest sample passed.", at: 13)
        let rows = [try idle("prior", at: 10), trigger, note, answer, try idle("done", at: 20)]
        let items = transcriptItems(rows)

        if source == "unbound-updates" {
            #expect(items.map(\.id) == ["step", "result"])
            #expect(items.first?.first.words(in: note.parts[0]) == "Reading the sample now.")
        } else {
            #expect(items.map(\.id) == ["wake", "result"])
            #expect(items.first?.notes.map(\.text) == ["Reading the sample now."])
        }
        #expect(OCNewReply.news(in: rows, marked: 20) == ["result"])
        #expect(OCNewReply.delivered(in: rows, marked: 19).isEmpty)
        #expect(OCNewReply.delivered(in: Array(rows.dropLast()), marked: 20).isEmpty)
        #expect(try OCUnreadDivider.boundary(session: chat(metadata: ["unbound.news": 20]), messages: rows) == "result")
    }

    @Test func aTaskOnlyAnchorDoesNotSplitTheQuietStretch() throws {
        let children = try (1...7).map {
            try OCSession(raw: ["id": .string("ses_sample_\($0)"), "title": .string("Review \($0)"), "parentID": "ses_channel"])
        }
        let before = try assistant("visible-reply", "The review is ready.", at: 1)
        let updates = try (1...12).map { try handoff("update-\($0)", from: "ses_review", text: "Sample \($0) checked.", at: $0 + 2) }
        let launches: [OCValue] = children.enumerated().map { index, child in
            ["type": "tool", "name": "subagent", "id": .string("launch-\(index)"), "state": [
                "status": "completed", "input": ["prompt": "Check the sample."], "metadata": ["sessionID": .string(child.id)],
            ]]
        }
        let taskOnly = try row("task-anchor", "assistant", at: 11, ["finish": "tool-calls",
            "content": .array([["type": "text", "text": "<tool-call-note></tool-call-note>"]] + launches)])
        let rows = [before] + Array(updates.prefix(7)) + [taskOnly] + Array(updates.suffix(5))
        let links = OCTranscriptChildIndex(messages: rows, children: children, parentID: "ses_channel")
        let shown = Set(OCConversationRows.visible(rows, links: links).map(\.id))
        try #require(links.showsTasks(for: taskOnly))
        try #require(taskOnly.parts.allSatisfy { taskOnly.words(in: $0) == nil })
        let items = OCInternalMessages.project(in: rows, shown: shown, preserving: [taskOnly.id], taskLinks: links.taskLinks(in:)).items
        #expect(items.map(\.id) == [before.id, "update-1"])
        let group = try #require(items.last)
        #expect(group.messages.map(\.id) == Array(rows.dropFirst()).map(\.id))
        #expect(group.taskCount == 7)
        #expect(group.taskEntries.map(\.link.task.id) == children.map(\.id))
        #expect(group.taskEntries.compactMap(\.link.receipt?.id) == (0..<7).map { "launch-\($0)" })
        #expect(group.taskEntries.allSatisfy { $0.position == 8 })
        #expect(group.isOpen(in: ["update-1"]))
        #expect(group.isOpen(in: ["update-8"]), "An open right-hand group stays open after a merge.")
        #expect(!group.isOpen(in: [before.id]))

        let onlyTasks = try #require(OCInternalMessages.project(in: [taskOnly], shown: [taskOnly.id], preserving: [taskOnly.id],
                                                               taskLinks: links.taskLinks(in:)).items.first)
        #expect(onlyTasks.compact && !onlyTasks.showsMessage && onlyTasks.taskCount == 7)

        let target = try #require(children.first)
        let directed = try row("task-follow-up", "assistant", at: 20, ["finish": "tool-calls",
            "content": [["type": "text", "text": "<tool-call-note></tool-call-note>"],
                        ["type": "tool", "name": "subagent", "id": "directed", "state": [
                            "status": "completed", "input": ["sessionID": .string(target.id)],
                            "metadata": ["sessionID": .string(target.id)],
                        ]]]])
        let longer = rows + [directed]
        let more = OCTranscriptChildIndex(messages: longer, children: children, parentID: "ses_channel")
        let grown = try #require(OCInternalMessages.project(in: longer, shown: shown.union([directed.id]),
                                                           preserving: [taskOnly.id, directed.id],
                                                           taskLinks: more.taskLinks(in:)).items.last)
        #expect(grown.id == group.id && grown.isOpen(in: [group.id]))
        #expect(grown.taskCount == 7 && grown.taskEntries.count == 8)
        #expect(grown.taskEntries.last?.link.receipt?.id == "directed")
    }

    @Test func taskCaptionsWithAReadableMessageOrAnAnchorStayOutsideTheGroup() throws {
        let child = try OCSession(raw: ["id": "ses_child", "title": "Review", "parentID": "ses_channel"])
        let input = try handoff("left", from: "ses_worker", text: "First update.", at: 1)
        let end = try handoff("right", from: "ses_worker", text: "Last update.", at: 3)
        let launch: OCValue = ["type": "tool", "name": "subagent", "id": "launch", "state": [
            "status": "completed", "input": ["prompt": "Review."], "metadata": ["sessionID": "ses_child"],
        ]]
        let empty: OCValue = ["type": "text", "text": "<tool-call-note></tool-call-note>"]
        let reply: OCValue = ["type": "text", "text": "The review has started."]
        let question: OCValue = ["type": "tool", "name": "question", "id": "ask", "state": ["status": "completed"]]
        let failure: OCValue = ["message": "The check failed."]
        var failedTask = launch
        failedTask["state"]["status"] = "error"
        let file: OCValue = ["type": "tool", "name": "make", "id": "file", "state": [
            "status": "completed", "content": [["type": "file", "filename": "notes.txt", "mime": "text/plain", "url": "data:text/plain,hello"]],
        ]]
        for (content, error, keep, unread) in [
            ([empty, launch, reply], OCValue.null, false, false),
            ([empty, launch], .null, true, false),
            ([empty, launch], .null, false, true),
            ([empty, launch, question], .null, false, false),
            ([empty, failedTask], .null, false, false),
            ([empty, launch, file], .null, false, false),
            ([empty, launch], failure, false, false),
        ] {
            let task = try row("task", "assistant", at: 2, ["finish": "tool-calls", "content": .array(content), "error": error])
            let rows = [input, task, end]
            let links = OCTranscriptChildIndex(messages: rows, children: [child], parentID: "ses_channel")
            let shown = Set(OCConversationRows.visible(rows, links: links).map(\.id))
            try #require(links.showsTasks(for: task))
            let items = OCInternalMessages.project(in: rows, shown: shown, keeping: keep ? [task.id] : [],
                                                  preserving: [task.id], unreadAnchor: unread ? task.id : nil,
                                                  taskLinks: links.taskLinks(in:)).items
            #expect(items.map(\.id) == [input.id, task.id, end.id], "Fixture content: \(content)")
            let anchored = try #require(items.first { $0.id == task.id })
            #expect(anchored.showsMessage)
            #expect(anchored.taskEntries.isEmpty)
        }
    }

    @Test func aMockupDeliveryAndItsNativeReviewStayOutsideTheQuietTaskLine() throws {
        let target = try OCSession(raw: ["id": "ses_child", "title": "Check samples", "parentID": "ses_channel"])
        let update = try handoff("msg_update", from: target.id, text: "I checked the other samples.", at: 1)
        let launch = try row("msg_launch", "assistant", at: 2, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "<tool-call-note></tool-call-note>"],
            ["type": "tool", "name": "subagent", "id": "launch", "state": [
                "status": "completed", "input": ["prompt": "Check the samples."], "metadata": ["sessionID": .string(target.id)],
            ]],
        ]])
        let artifact = try row("msg_delivery", "assistant", at: 3, ["finish": "tool-calls", "content": [
            ["type": "tool", "name": "artifact_create", "id": "create", "state": [
                "status": "completed", "metadata": ["unboundArtifact": ["id": "art_map", "title": "Trail map"]],
            ]],
        ]])
        let handoff = try self.handoff("msg_handoff", from: target.id, text: "The map is ready for review", at: 5)
        let preamble = "[Open the mockup](/api/experimental/artifacts/art_map/view/)"
        let question = try row("msg_native_review", "assistant", at: 6, ["finish": "tool-calls", "content": [
            ["type": "text", "text": .string(preamble)],
            ["type": "tool", "name": "question", "id": "review-question", "state": [
                "status": "completed", "input": ["questions": [[
                    "header": "Mockup review", "question": "Build version 1 of Trail map as shown?\n\nOpen mockup: /api/experimental/artifacts/art_map/view/",
                ]]],
            ]],
        ]])
        let rows = [update, launch, artifact, try idle("msg_idle", at: 4), handoff, question]
        let links = OCTranscriptChildIndex(messages: rows, children: [target], parentID: "ses_channel")
        try #require(links.showsTasks(for: launch))
        let cards = OCTranscriptArtifact.placed(in: rows)
        let shown = Set(OCConversationRows.visible(rows, links: links).map(\.id)).union(cards.keys)
        let items = OCInternalMessages.project(in: rows, shown: shown, keeping: Set(cards.keys),
                                               preserving: [launch.id], taskLinks: links.taskLinks(in:)).items

        #expect(items.map(\.id) == [update.id, artifact.id, handoff.id, question.id])
        #expect(items.first?.messages.map(\.id) == [update.id, launch.id])
        #expect(items.first?.taskCount == 1)
        #expect(cards[artifact.id]?.map(\.id) == ["art_map"])
        #expect(items.last?.showsMessage == true && items.last?.compact == false)
        #expect(items.last?.first.words(in: question.parts[0]) == preamble)
        #expect(items.allSatisfy { $0.notes.allSatisfy { $0.sourceMessage != question.id } })
    }

    @Test(arguments: [
        (12, 7, "12 updates · 7 tasks"), (12, 0, "12 updates"), (0, 7, "7 tasks"),
        (1, 1, "1 update · 1 task"), (1, 0, "1 update"), (0, 1, "1 task"),
    ])
    func disclosureCountsUseTheSameQuietLabel(_ updates: Int, _ tasks: Int, _ expected: String) {
        #expect(OCInternalMessages.disclosureTitle(updates: updates, tasks: tasks) == expected)
    }

    @Test func silentTaskHandoffsAndPlainQuietTurnsShareOneStableDisclosure() throws {
        let worker = try OCSession(raw: ["id": "ses_worker", "title": "Review samples", "parentID": "ses_channel"])
        let child = try OCSession(raw: ["id": "ses_child", "title": "Check layout", "parentID": "ses_channel"])
        let first = try handoff("first", from: worker.id, text: "The first sample is ready.", at: 11)
        let second = try handoff("second", from: worker.id, text: "The other sample is ready.", at: 16)
        let third = try handoff("third", from: worker.id, text: "The last sample is ready.", at: 22)
        let before = try assistant("before", "I’ll send the final sample when it’s ready.", at: 9)
        let tool = try row("launch", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "tool", "name": "subagent", "id": "launch", "state": [
                "status": "completed", "input": ["prompt": "Check the layout."], "metadata": ["sessionID": "ses_child"],
            ]],
            ["type": "tool", "name": "ledger", "id": "record", "state": ["status": "completed"]],
        ]])
        let store = try row("store", "assistant", at: 23, ["finish": "tool-calls", "content": [
            ["type": "tool", "name": "update_message", "id": "edit", "state": [
                "status": "completed", "metadata": ["unbound.update": [
                    ["messageID": "second", "words": "other", "now": "revised"],
                ]],
            ]],
        ]])
        let report = try row("report", "synthetic", at: 19, ["text": "Layout checked.",
            "metadata": ["source": "subagent", "childID": "ses_child", "state": "completed"]])
        let rows = try [before, idle("prior", at: 10), first, tool,
                        assistant("quiet-1", "<quiet>No update.</quiet>", at: 14), idle("idle-1", at: 15), second,
                        assistant("quiet-2", "<quiet>No update.</quiet>", at: 17), idle("idle-2", at: 18), report,
                        row("summary", "compaction", at: 20, ["text": "Private recap", "status": "completed"]),
                        idle("idle-3", at: 21), third, store,
                        assistant("quiet-3", "<quiet>No update.</quiet>", at: 24), idle("idle-4", at: 25)]
        let children = [worker, child]
        let links = OCTranscriptChildIndex(messages: rows, children: children, parentID: "ses_channel")
        let updates = OCMessageUpdate.read(rows)
        #expect(links[first.id].map(\.id) == [child.id])
        #expect(updates[second.id]?.first?.now == "revised")
        for end in [first.id, tool.id, second.id, report.id, third.id, store.id, "idle-4"] {
            let last = try #require(rows.firstIndex { $0.id == end })
            let prefix = Array(rows[...last])
            let taskLinks = OCTranscriptChildIndex(messages: prefix, children: children, parentID: "ses_channel")
            let changes = OCMessageUpdate.read(prefix)
            let pins = Set(prefix.filter {
                OCInternalMessages.keepsMetadata(on: $0, updated: changes[$0.id] != nil, reacted: false,
                                                 linked: !taskLinks[$0.id].isEmpty, coordinator: true)
            }.map(\.id))
            let items = transcriptItems(prefix, children: children, keeping: pins)
            #expect(items.map(\.id) == [before.id, first.id])
            #expect(items.last?.compact == true)
        }
        let items = transcriptItems(rows, children: children)
        #expect(items.last?.messages.compactMap(\.text) ==
                ["The first sample is ready.", "The other sample is ready.", "Layout checked.", "The last sample is ready."])
    }
    @Test func aTaskChatKeepsReactionsBesideItsHandoffs() throws {
        let source = try handoff("report", from: "ses_worker", text: "The sample arrived.", at: 11)
        #expect(OCInternalMessages.keepsMetadata(on: source, updated: false, reacted: true, linked: false, coordinator: false))
        #expect(!OCInternalMessages.keepsMetadata(on: source, updated: false, reacted: true, linked: false, coordinator: true))
    }

    @Test func aVisibleDecisionAndAStreamingReplyEachEndTheQuietStretch() throws {
        let first = try handoff("first", from: "ses_worker", text: "The first sample is ready.", at: 11)
        let decision = try row("decision", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "tool", "name": "question", "id": "question", "state": ["status": "completed"]],
        ]])
        let second = try handoff("second", from: "ses_worker", text: "The second sample is ready.", at: 13)
        let streaming = try row("reply", "assistant", at: 14, ["content": [
            ["type": "text", "text": "Here is"],
        ]])
        let third = try handoff("third", from: "ses_worker", text: "The last sample is ready.", at: 15)
        let items = transcriptItems([first, decision, second, streaming, third], unreadAnchor: streaming.id)
        #expect(ids(items) == [[first.id], [second.id], [streaming.id], [third.id]])
        #expect(items.first { $0.id == streaming.id }?.first.words(in: streaming.parts[0]) == "Here is")
    }
    @Test func quietTurnsShareOneCompactLineWithoutIncludingOwnerMessagesOrCards() throws {
        var rows = [try assistant("answer", "The latest sample is ready.", at: 1), try idle("initial", at: 2)]
        for i in 0..<60 {
            rows += try [
                handoff("received-\(i)", from: "ses_worker-\(i % 3)", text: "Sample \(i) was checked.", at: 3 + i * 4),
                row("note-\(i)", "assistant", at: 4 + i * 4, ["finish": "tool-calls", "content": [
                    ["type": "text", "text": .string("Reading receipt \(i).")],
                    ["type": "tool", "name": "read", "id": "read", "state": ["status": "completed"]],
                ]]),
                assistant("quiet-\(i)", "<quiet>No update.</quiet>", at: 5 + i * 4),
                idle("end-\(i)", at: 6 + i * 4),
            ]
        }

        let initial = transcriptItems(Array(rows.dropLast(4)))
        let arrived = transcriptItems(rows)
        #expect(initial.map(\.id) == ["answer", "received-0"])
        #expect(arrived.map(\.id) == initial.map(\.id))
        #expect(arrived.last?.messages.count == 60)
        #expect(arrived.last?.notes.map(\.text) == (0..<60).map { "Reading receipt \($0)." })

        rows.append(try handoff("receipt", from: "ses_worker", text: "See the attached decision.", at: 243))
        rows.append(try handoff("next", from: "ses_worker", text: "Next sample is ready.", at: 244))
        rows.append(try row("owner", "user", at: 245, ["text": "Show me the latest one."]))
        rows.append(try handoff("after", from: "ses_worker", text: "I'll send it now.", at: 246))
        #expect(transcriptItems(rows, keeping: ["receipt"]).map(\.id) ==
                ["answer", "received-0", "receipt", "next", "owner", "after"])
    }

    @Test func visibleCardsEndAnInternalGroupAndLaterNotesStayBelowThem() throws {
        let start = try handoff("received", from: "ses_worker", text: "The sample is ready.", at: 11)
        let artifact = try assistant("artifact", "The sample is attached.", at: 12)
        let below = try row("below", "assistant", at: 13, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "I’ll verify the attachment."],
            ["type": "tool", "name": "read", "id": "read", "state": ["status": "completed"]],
        ]])
        let items = transcriptItems([start, artifact, below], keeping: ["artifact"])

        #expect(items.map(\.id) == ["received", "artifact", "below"])
        #expect(items[0].notes.isEmpty)
        #expect(transcriptItems([start, artifact, below]).map(\.id) == ["received", "artifact", "below"])
    }

    @Test func quietWorkerReportsGroupEvenWithNoCoordinatorNote() throws {
        func report(_ id: String, at: Int) throws -> OCMessage {
            try row(id, "synthetic", at: at, ["text": "Sample checked.",
                "metadata": ["source": "subagent", "childID": "ses_worker", "state": "completed"]])
        }
        let rows = [try report("first", at: 1), try assistant("quiet", "<quiet>No update.</quiet>", at: 2),
                    try idle("end", at: 3), try report("second", at: 4)]

        #expect(ids(transcriptItems(rows)) == [["first", "second"]])
    }

    @Test func consecutiveVerifiedHandoffsShareOneDisclosureAndKeepEveryWord() throws {
        let drafts = "Read the two drafts.\nLeave the old draft in place."
        let reply = "Two drafts are ready.\n\nSee the second paragraph for the change."
        let rows = try [
            handoff("first", from: "ses_notes", text: drafts, at: 11),
            handoff("second", from: "ses_notes", text: reply, at: 12, roleTag: true),
            handoff("third", from: "ses_review", text: "The review can begin.", at: 13),
        ]
        let items = transcriptItems(rows)

        #expect(ids(items) == [["first", "second", "third"]])
        let expanded = items.flatMap(\.messages)
        #expect(expanded.compactMap(\.text) == [drafts, reply, "The review can begin."])
        #expect(expanded.compactMap { OCMessageSender.origin($0.raw)?.id } == ["ses_notes", "ses_notes", "ses_review"])
    }

    @Test func ownerUnknownAndAssistantRowsBreakGroupsWithoutLosingAnyContent() throws {
        let rows = try [
            handoff("one", from: "ses_notes", text: "Start here.", at: 11),
            handoff("two", from: "ses_notes", text: "Also read the notes.", at: 12),
            row("owner", "user", at: 13, ["text": "Start here.", "metadata": ["unbound.owner": true]]),
            handoff("three", from: "ses_review", text: "Draft is ready.", at: 14),
            row("unknown", "user", at: 15, ["text": "Draft is ready."]),
            handoff("four", from: "ses_review", text: "See the draft.", at: 16),
            assistant("answer", "Here is the signed draft.", at: 17),
            handoff("five", from: "ses_notes", text: "Thanks.", at: 18),
        ]

        #expect(ids(transcriptItems(rows)) == [["one", "two"], ["owner"], ["three"], ["unknown"], ["four"], ["answer"], ["five"]])
    }

    @Test func explicitOwnerInputWinsEvenWhenItCarriesHandoffMetadata() throws {
        let conflicting = try row("owner", "user", at: 12, ["text": "Please check it.",
            "metadata": ["unbound.owner": true, "sessionOrigin": ["sessionID": "ses_notes"]],
        ])
        let rows = try [
            idle("prior", at: 10),
            handoff("before", from: "ses_notes", text: "Read the notes.", at: 11),
            conflicting,
            handoff("after", from: "ses_notes", text: "I added a note.", at: 13),
            assistant("answer", "I checked it.", at: 14),
            idle("settled", at: 20),
        ]

        #expect(OCMessageSender.of(conflicting.raw, text: conflicting.text, parentID: nil, directions: []) == nil)
        #expect(ids(transcriptItems(rows)) == [["before"], ["owner"], ["after"], ["answer"]])
        #expect(try OCUnreadDivider.boundary(session: chat(), messages: rows) == "answer")
    }

    @Test func aReplyThatFinishedWhileTheOwnerWasAwayIsStillNew() throws {
        let sent = try row("sent", "user", at: 11, ["text": "Is it signed?"])
        let writing = try row("answer", "assistant", at: 12)
        var ended = writing.raw
        ended["time"] = ["created": 12, "completed": 13]
        let done = try OCMessage(raw: ended)
        var awaited = false
        // Back before the reply has been read from OpenCode: the line waits for it.
        #expect(!OCUnreadDivider.ends(with: sent, leftAfter: "sent", awaited: &awaited) && awaited)
        #expect(!OCUnreadDivider.ends(with: done, leftAfter: "sent", awaited: &awaited))
        // One that is written while the owner looks needs no line.
        #expect(OCUnreadDivider.ends(with: writing, leftAfter: "sent", awaited: &awaited))
        // A message sent since then starts a new part of the conversation.
        #expect(OCUnreadDivider.ends(with: sent, leftAfter: "prior", awaited: &awaited) && !awaited)
        #expect(!OCUnreadDivider.ends(with: writing, leftAfter: "prior", awaited: &awaited))
    }

    @Test func inspectingPicturesDoesNotBreakTheInternalStretch() throws {
        let owner = try row("owner", "user", at: 10, ["text": "Check the samples.", "metadata": ["unbound.owner": true]])
        let first = try handoff("first", from: "ses_worker", text: "The samples are ready.", at: 11)
        let next = try handoff("next", from: "ses_worker", text: "The comparison is complete.", at: 13)
        let file: (String) -> OCValue = { name in
            ["type": "file", "mime": "image/png", "name": .string(name), "uri": "data:image/png;base64,AA=="]
        }
        let inspect = try row("inspect", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "tool", "name": "execute", "id": "script", "state": [
                "status": "completed", "content": [file("first.png"), file("second.png")],
                "metadata": ["toolCalls": [
                    ["tool": "shell", "status": "completed", "input": ["command": "make-samples"]],
                    ["tool": "read", "status": "completed", "input": ["path": "first.png"]],
                    ["tool": "read", "status": "completed", "input": ["path": "second.png"]],
                ]],
            ]],
        ]])
        let tool = try #require(inspect.parts.first?.tool)
        #expect(tool.conversationFiles.isEmpty)
        #expect(tool.files.map(\.name) == ["first.png", "second.png"])
        let items = transcriptItems([owner, first, inspect, next])
        #expect(ids(items) == [["owner"], ["first", "inspect", "next"]])
        #expect(items.last?.showsMessage == false)
        #expect(items.last?.inspections.first?.pictures == tool.files)
        #expect(items.last?.inspections.first?.id == "inspect-0")
        #expect(!inspect.isReadableHistoryAnchor)
        #expect(OCConversationRows.hasInspection(inspect))
    }

    @Test func aReadNamedPictureInACodeBatchIsAnInspectionBesideOtherCalls() throws {
        let picture: OCValue = ["type": "file", "mime": "image/png", "name": "sample.png", "uri": "data:image/png;base64,AA=="]
        let inspect = try row("inspect", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "tool", "name": "execute", "id": "script", "state": [
                "status": "completed", "content": [picture],
                "metadata": ["toolCalls": [
                    ["tool": "read", "status": "completed", "input": ["path": "sample.png"]],
                    ["tool": "opencode.session.prompt", "status": "completed", "input": ["sessionID": "ses_peer"]],
                ]],
            ]],
        ]])
        #expect(!inspect.hasConversationToolFiles)
        #expect(inspect.inspections.first?.pictures.map(\.name) == ["sample.png"])
        #expect(OCConversationRows.hasInspection(inspect))
    }

    @Test func aWaitingNoteForAnotherAgentFoldsItsPreToolNote() throws {
        let waiting = try row("waiting", "synthetic", at: 11, ["text": "Waiting on another chat.",
            "metadata": ["source": "unbound-updates", "unbound.repliesTo": ["ses_peer"]]])
        let work = try row("work", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "I will inspect the sample first."],
            ["type": "tool", "name": "read", "id": "read", "state": ["status": "completed"]],
        ]])
        let answer = try assistant("answer", "<quiet>No update.</quiet>", at: 13)
        let rows = [try idle("prior", at: 10), waiting, work, answer, try idle("end", at: 20)]
        let projection = OCInternalMessages.project(in: rows, shown: [work.id], quietTurns: OCQuietTurns(in: rows))
        #expect(projection.items.flatMap(\.notes).map(\.text) == ["I will inspect the sample first."])
        #expect(!projection.items.contains { $0.showsMessage && $0.id == work.id })
        let ownerUpdate = try row("owner-update", "synthetic", at: 11, ["text": "An owner-facing update.",
            "metadata": ["source": "unbound-updates"]])
        let ownerRows = [try idle("prior", at: 10), ownerUpdate, work, answer, try idle("end", at: 20)]
        let protected = OCInternalMessages.project(in: ownerRows, shown: [work.id], quietTurns: OCQuietTurns(in: ownerRows))
        #expect(protected.items.contains { $0.showsMessage && $0.id == work.id })
    }

    @Test func aGeneratedDeliveryDoesNotTakeOverTheNextWorkerTurn() throws {
        let closed = try idle("closed", at: 10)
        let made = try row("made", "synthetic", at: 11, [
            "text": "Image request finished. Saved image: /project/Pictures/sample.png (fixture/color).",
            "metadata": ["source": "generate_image", "state": "completed", "jobID": "sample"],
        ])
        let first = try handoff("first", from: "ses_worker", text: "The swatches are ready.", at: 12)
        let inspected = try row("inspected", "assistant", at: 13, ["finish": "tool-calls", "content": [
            ["type": "text", "text": "I’ll compare the swatches."],
            ["type": "tool", "name": "execute", "id": "script", "state": [
                "status": "completed",
                "content": [["type": "file", "mime": "image/png", "name": "swatch.png", "uri": "data:image/png;base64,AA=="]],
                "metadata": ["toolCalls": [["tool": "shell", "status": "completed"], ["tool": "read", "status": "completed"]]],
            ]],
        ]])
        let quiet = try assistant("quiet", "<quiet>No update.</quiet>", at: 14)
        let settled = try idle("settled", at: 15)
        let next = try handoff("next", from: "ses_worker", text: "The comparison is complete.", at: 16)
        let items = transcriptItems([closed, made, first, inspected, quiet, settled, next])
        #expect(ids(items) == [["made"], ["first", "inspected", "next"]])
        #expect(items.first?.showsMessage == true)
        #expect(items.last?.showsMessage == false)
        #expect(items.last?.notes.map(\.text) == ["I’ll compare the swatches."])
        #expect(items.last?.inspections.first?.pictures.count == 1)

        // A delivery that actually interrupts a turn is still a boundary.
        let interrupted = transcriptItems([closed, first, made, inspected])
        #expect(ids(interrupted) == [["first"], ["made"], ["inspected"]])
        #expect(interrupted.last?.showsMessage == true)
    }
    @Test func generatedAndOwnerPicturesStayVisibleAndSplitTheStretch() throws {
        let image: OCValue = ["type": "file", "mime": "image/png", "name": "sample.png", "uri": "data:image/png;base64,AA=="]
        let before = try handoff("before", from: "ses_worker", text: "The model is ready.", at: 10)
        let made = try row("made", "assistant", at: 11, ["finish": "tool-calls", "content": [
            ["type": "tool", "name": "generate_image", "id": "made", "state": ["status": "completed", "content": [image]]],
        ]])
        let middle = try handoff("middle", from: "ses_worker", text: "The sample is ready.", at: 12)
        let owner = try row("owner", "user", at: 13, ["metadata": ["unbound.owner": true], "files": [image]])
        let last = try handoff("after", from: "ses_worker", text: "I’ll check the sample.", at: 14)
        let items = transcriptItems([before, made, middle, owner, last])
        #expect(ids(items) == [["before"], ["made"], ["middle"], ["owner"], ["after"]])
        #expect(items[1].showsMessage && items[1].first.parts.first?.tool?.conversationFiles.count == 1)
        #expect(items[3].showsMessage && items[3].first.files.count == 1)
    }

    @Test func directInspectionKeepsTheReplyAndOtherFilesInView() throws {
        let inspect = try row("review", "assistant", at: 12, ["finish": "stop", "content": [
            ["type": "tool", "name": "server-chrome.browser_take_screenshot", "id": "browser", "state": [
                "status": "completed", "content": [
                    ["type": "file", "mime": "image/png", "name": "sample.png", "uri": "data:image/png;base64,AA=="],
                    ["type": "file", "mime": "text/plain", "name": "report.txt", "uri": "data:text/plain;base64,AA=="],
                ],
            ]],
            ["type": "text", "text": "The sample is ready."],
        ]])
        let items = transcriptItems([inspect])
        let item = try #require(items.first)
        #expect(item.showsMessage && item.compact)
        #expect(item.inspections.first?.pictures.map(\.name) == ["sample.png"])
        #expect(item.first.parts.first?.tool?.conversationFiles.map(\.name) == ["report.txt"])
        #expect(item.first.words(in: item.first.parts[1]) == "The sample is ready.")
    }

    @Test(arguments: ["noca_look", "noca-macbook_look", "peekaboo_mac_studio_see"])
    func aDecisionStillEndsTheQuietStretchWhenItsStepContainsAPicture(capture: String) throws {
        let first = try handoff("first", from: "ses_worker", text: "The sample is ready.", at: 11)
        let decision = try row("decision", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "tool", "name": "question", "id": "question", "state": ["status": "completed"]],
            ["type": "tool", "name": .string(capture), "id": "capture", "state": [
                "status": "completed", "content": [
                    ["type": "file", "mime": "image/jpeg", "name": "sample.jpg", "uri": "data:image/jpeg;base64,AA=="],
                ],
            ]],
        ]])
        let second = try handoff("second", from: "ses_worker", text: "The second sample is ready.", at: 13)
        let items = transcriptItems([first, decision, second])
        #expect(ids(items) == [[first.id], [decision.id], [second.id]])
        #expect(items.first { $0.id == decision.id }?.inspections.first?.pictures.map(\.name) == ["sample.jpg"])
    }

    @Test func anAmbiguousExecuteBatchDoesNotHideADeliverable() throws {
        let image: OCValue = ["type": "file", "mime": "image/png", "name": "sample.png", "uri": "data:image/png;base64,AA=="]
        let script = try #require(OCToolCard(raw: [
            "name": "execute", "id": "mixed", "state": ["status": "completed", "content": [image],
                 "metadata": ["toolCalls": [
                     ["tool": "read", "status": "completed"],
                     ["tool": "generate_image", "status": "completed"],
                 ]]],
        ]))
        #expect(script.conversationFiles == script.files)
    }
    @Test func aWorkerReportAndItsFileAreNotFoldedIntoInternalText() throws {
        let task = try OCSession(raw: ["id": "ses_child", "title": "Check drafts", "parentID": "ses_channel"])
        let report = try row("report", "synthetic", at: 13, [
            "text": "<background-result kind=\"subagent\">One draft could not be signed.</background-result>",
            "metadata": ["source": "subagent", "childID": "ses_child", "state": "error"],
        ])
        let attachment = try row("attachment", "assistant", at: 14, ["finish": "tool-calls", "content": [
            ["type": "tool", "name": "read", "id": "tool_read", "state": [
                "status": "completed", "content": [
                    ["type": "file", "name": "draft.txt", "mime": "text/plain", "uri": "data:text/plain,Draft"],
                ],
            ]],
        ]])
        let rows = try [
            handoff("one", from: task.id, text: "The draft is attached.", at: 11),
            handoff("two", from: task.id, text: "Check the signature.", at: 12),
            report, attachment,
            handoff("three", from: "ses_notes", text: "I found the notes.", at: 15),
        ]
        let items = transcriptItems(rows, children: [task])

        #expect(ids(items) == [["one", "two"], ["report"], ["attachment"], ["three"]])
        #expect(items.flatMap(\.messages).first(where: { $0.id == "attachment" })?.parts.first?.tool?.files.first?.name == "draft.txt")
    }

    @Test func theInternalTurnCannotEraseAPriorUnreadOwnerReply() throws {
        let rows = try [
            idle("prior", at: 10),
            row("owner", "user", at: 11, ["text": "What failed?", "metadata": ["unbound.owner": true]]),
            assistant("answer", "The preview failed to open.", at: 12),
            idle("middle", at: 13),
            handoff("handoff", from: "ses_notes", text: "Read the preview notes.", at: 14),
            idle("settled", at: 20),
        ]

        #expect(OCNewReply.latest(in: rows) == "answer")
        #expect(try OCUnreadDivider.boundary(session: chat(), messages: rows) == "answer")
    }

    @Test func aReplyToAnotherAgentIsShownWithoutCountingAsNews() throws {
        let rows = try [
            idle("prior", at: 10),
            handoff("handoff", from: "ses_notes", text: "The check is finished.", at: 11),
            assistant("answer", "Signing failed; please choose a different certificate.", at: 12),
            idle("settled", at: 20),
        ]

        #expect(ids(transcriptItems(rows)) == [["handoff"], ["answer"]])
        #expect(OCNewReply.latest(in: rows) == nil)
        #expect(try OCUnreadDivider.boundary(session: chat(), messages: rows) == nil)
    }

    @Test func anAcceptedQuestionKeepsTheFollowingReplyUnread() throws {
        let card = try row("card", "assistant", at: 12, ["finish": "tool-calls", "content": [
            ["type": "tool", "name": "question", "id": "tool_question", "state": [
                "status": "completed", "metadata": ["answers": [["Keep the draft"]]],
            ]],
        ]])
        let rows = try [
            idle("prior", at: 10),
            handoff("handoff", from: "ses_notes", text: "The draft awaits a choice.", at: 11),
            card, assistant("answer", "I left the draft in place.", at: 13),
            idle("settled", at: 20),
        ]

        #expect(OCNewReply.latest(in: rows) == "answer")
        #expect(try OCUnreadDivider.boundary(session: chat(), messages: rows) == "answer")
    }
}
