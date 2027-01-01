import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite(.serialized)
struct OCReplyFollowUpTests {
    @Test func trailingChatMarkupSendsExactlyItsVisibleLabel() {
        let markup = #"<quick_action label="File it in L&amp;D" kind="chat">File it in L&amp;D</quick_action>"#
        let parsed = OCReplyFollowUpText("The comparison is complete.\n\n" + markup)
        #expect(parsed.display == "The comparison is complete.")
        #expect(parsed.action == OCReplyFollowUp(label: "File it in L&D", request: "File it in L&D", kind: .chat))
        #expect(OCReplyFollowUpText(markup.replacingOccurrences(of: "&amp;", with: "&")).action == parsed.action)

        let misleading = #"<quick_action label="Review the inventory" kind="chat">Delete the inventory</quick_action>"#
        let unsupported = #"<quick_action label="Review the inventory" kind="command">/review</quick_action>"#
        for tag in [misleading, unsupported] {
            let result = OCReplyFollowUpText("Found the inventory.\n\n" + tag)
            #expect(result.display == "Found the inventory.")
            #expect(result.action == nil)
        }
    }

    @Test func taskDetailsStayInThePreview() {
        let markup = #"<quick_action kind="task" label="Plan the remaining checks">Review the remaining checks and write a plan.</quick_action>"#
        let parsed = OCReplyFollowUpText("There are two checks left.\n\n" + markup)
        #expect(parsed.display == "There are two checks left.")
        #expect(parsed.action == OCReplyFollowUp(label: "Plan the remaining checks",
                                                 request: "Review the remaining checks and write a plan.", kind: .task))
    }

    @Test func actionProbeKeepsMixedCaseOffersAndLeavesUnicodeProseAlone() throws {
        let prose = "Résumé prêt — 検証完了. Café 🧪."
        for words in [prose, prose + " The value is < 3."] {
            let row = try message("msg_plain", content: [["type": "text", "text": .string(words)]])
            #expect(OCReplyFollowUpText(words).display == words)
            #expect(OCReplyFollowUps.offer(in: row, requiringTask: true) == nil)
        }

        let marker = #"<QuIcK_AcTiOn kind="task" label="Review the notes">Review the notes separately.</qUiCk_aCtIoN>"#
        let tagged = prose + "\n\n" + marker
        let row = try message("msg_tagged", content: [["type": "text", "text": .string(tagged)]])
        #expect(OCReplyFollowUpText(tagged).display == prose)
        #expect(OCReplyFollowUps.offer(in: row, requiringTask: true)?.actions.map(\.label) == ["Review the notes"])
    }

    @Test func finishedReplyMemoKeepsMissesAndEvictsByCountAndCost() {
        let memo = OCSettledReplyMemo<OCExactReplyText, String?>(limit: 2, bytes: 8)
        var loads = 0
        func read(_ text: String, bytes: Int, as value: String? = nil) -> String? {
            memo.value(for: .init(text), bytes: bytes) {
                loads += 1
                return value
            }
        }
        #expect(read("a", bytes: 2) == nil)
        #expect(read("a", bytes: 2, as: "must not load") == nil)
        #expect(loads == 1)
        #expect(read("b", bytes: 2, as: "B") == "B")
        #expect(read("c", bytes: 2, as: "C") == "C")
        #expect(read("a", bytes: 2, as: "evicted by count") == "evicted by count")
        #expect(read("wide", bytes: 8, as: "wide") == "wide")
        #expect(read("c", bytes: 2, as: "evicted by cost") == "evicted by cost")
        #expect(read("huge", bytes: 9, as: "uncached") == "uncached")
        #expect(read("huge", bytes: 9, as: "still uncached") == "still uncached")

        #expect(read("é", bytes: 2, as: "composed") == "composed")
        #expect(read("e\u{301}", bytes: 3, as: "decomposed") == "decomposed")
    }

    @Test func cachedTextDoesNotChangeStreamingOrKeepAnEditedTaskOffer() throws {
        let opening = "Review is complete."
        let partial = opening + "\n\n<quick_"
        #expect(OCReplyFollowUpText(partial).display == partial)
        #expect(OCReplyFollowUpText(partial, streaming: true).display == opening)
        #expect(OCReplyFollowUpText(partial).display == partial)

        func row(_ label: String, finish: OCValue = "stop", extra: [OCValue] = []) throws -> OCMessage {
            let tag = #"<quick_action kind="task" label="\#(label)">Read the notes separately.</quick_action>"#
            return try message("msg_edited", finish: finish,
                               content: .array([["type": "text", "text": .string(opening + "\n\n" + tag)]] + extra))
        }
        let original = try row("Review the notes")
        #expect(OCReplyFollowUps.offer(in: original, requiringTask: true)?.actions.map(\.label) == ["Review the notes"])
        let edited = try row("Review the new notes")
        #expect(OCReplyFollowUps.offer(in: edited, requiringTask: true)?.actions.map(\.label) == ["Review the new notes"])
        let streaming = try row("Review the new notes", finish: .null)
        let toolBoundary = try row("Review the new notes", extra: [["type": "tool"]])
        let otherBoundary = try row("Review the new notes", extra: [["type": "other"]])
        #expect(OCReplyFollowUps.offer(in: streaming, requiringTask: true) == nil)
        #expect(OCReplyFollowUps.offer(in: toolBoundary, requiringTask: true) == nil)
        #expect(OCReplyFollowUps.offer(in: otherBoundary, requiringTask: true)?.actions.map(\.label) == ["Review the new notes"])

        let plain = try message("msg_edited", content: [["type": "text", "text": "Should I read the notes?"]])
        #expect(OCReplyFollowUps.offer(in: plain, requiringTask: true) == nil)
        #expect(OCReplyFollowUps.offer(in: plain)?.actions.map(\.label) == ["Read the notes"])
    }

    @Test func naturalTrailingOffersNeedOneExplicitRequest() {
        for prefix in ["Would you like me to", "Want me to", "Should I"] {
            let text = "The build passed. \(prefix) summarize the results?"
            let parsed = OCReplyFollowUpText(text)
            #expect(parsed.display == text)
            #expect(parsed.action == OCReplyFollowUp(label: "Summarize the results", request: "Summarize the results", kind: .chat))
        }
        for text in ["Summarize the results.", "I can summarize the results.", "Should I help with anything else?",
                     "Should I summarize the results or file them?", "Want me to publish this if the tests pass?",
                     "Should I summarize the results? There’s more work to do.", "The findings are complete."] {
            #expect(OCReplyFollowUpText(text).action == nil)
        }
    }

    @Test func codeQuotesAndLinksKeepTheirOriginalTextWithoutCreatingActions() {
        let tag = #"<quick_action kind="chat" label="Check the build">Check the build</quick_action>"#
        let offer = "Want me to check the build?"
        for example in [tag, offer] {
            for text in ["```swift\n\(example)\n```", "~~~\n\(example)", "    \(example)", "`\(example)`",
                         "> A quote\n\(example)", "> \(example)", "<blockquote>\n\n\(example)",
                         "[An example link\n\(example)](https://fixture.invalid)"] + (example == offer ? ["\(example)\n\nMore prose."] : []) {
                let parsed = OCReplyFollowUpText(text)
                #expect(parsed.display == text)
                #expect(parsed.action == nil)
            }
        }
    }

    @Test func closedMarkupInlineCodeCodeBlocksAndArrowsDoNotBlockFollowUps() {
        let tag = #"<quick_action kind="chat" label="Check the build">Check the build</quick_action>"#
        let allowed = [
            "Updated <code>index.html</code> and <a href=\"https://example.invalid\">the link</a>.",
            "<blockquote>Quote</blockquote>\n\n<pre>block</pre>",
            "Inline `<a>` and `<!--` tags.",
            "<!-- note -->\n\nDone.",
            "```mermaid\ngraph TD\nA --> B\n```\n\nDone.",
            "```html\n<blockquote>\n<!-- unclosed\n```\n\nDone.",
            "Flow: A --> B."
        ]
        for body in allowed {
            let text = body + "\n\n" + tag
            let parsed = OCReplyFollowUpText(text)
            #expect(parsed.display == body, "\(body)")
            #expect(parsed.action?.label == "Check the build", "\(body)")
            #expect(OCReplyFollowUpText.visibleText(text, streaming: false) == body, "\(body)")
        }
        for open in ["<code>unclosed", "<pre>unclosed", "<a href=\"https://example.invalid\">unclosed",
                     "<!-- unclosed", "> <blockquote>"] {
            let text = open + "\n\n" + tag
            #expect(OCReplyFollowUpText(text).display == text, "\(open)")
            #expect(OCReplyFollowUpText(text).action == nil, "\(open)")
        }
    }

    @Test func streamingTagsNeverActivateAndTrailingMarkupStaysHidden() {
        let reply = "The checks passed."
        for suffix in ["<quick_", "<quick_action>", "<quick_action\t", "<quick_action label=\"", #"<quick_action label="Check the logs">Check the logs</quick_action>"#] {
            let parsed = OCReplyFollowUpText(reply + "\n\n" + suffix, streaming: true)
            #expect(parsed.display == reply)
            #expect(parsed.action == nil)
        }
        #expect(OCReplyFollowUpText(reply + "\n\nWant me to check the logs?", streaming: true).action == nil)
        let multiple = reply + "\n\n" + #"<quick_action label="Check the logs">Check the logs</quick_action>"#
            + "\n" + #"<quick_action label="Read the report">Read the report</quick_action>"#
        #expect(OCReplyFollowUpText(multiple).display == reply)
        #expect(OCReplyFollowUpText(multiple).actions.map(\.label) == ["Check the logs", "Read the report"])
        #expect(OCReplyFollowUpText(multiple, streaming: true).actions.isEmpty)
    }

    @Test func choicesAreExplicitOrderedAndExclusive() throws {
        let body = "Which version would you like?"
        func line(_ label: String) -> String {
            "\n<quick_action kind=\"chat\" label=\"\(label)\">\(label)</quick_action>"
        }
        let tag = #"<quick_action kind="task" label="Review the draft">Review the draft with the editor.</quick_action>"#
        let answer = body + "\n" + line("Show both") + line("Not yet") + "\n" + tag
        let all = OCReplyFollowUpText(answer)
        #expect(all.display == body)
        #expect(all.actions.map(\.label) == ["Show both", "Not yet", "Review the draft"])
        #expect(all.actions.last?.kind == .task)
        let ids = all.actions.map { $0.deliveryID(in: "A", replyingTo: "reply") }
        #expect(ids.count == 3)
        #expect(Set(ids.prefix(2)).count == 1)
        #expect(all.actions.first?.deliveryID(in: "B", replyingTo: "reply") != ids.first)
        #expect(OCReplyFollowUpText(answer + line("One more")).actions.isEmpty)
        #expect(OCReplyFollowUpText(body + line("Yes") + line("Yes")).actions.isEmpty)
        #expect(OCReplyFollowUpText(body + line("Yes") + line("/clear")).actions.isEmpty)
        #expect(OCReplyFollowUpText(body + line("No")).action?.request == "No")
        #expect(OCReplyFollowUpText("For example:\nWant me to read it?").actions.isEmpty)
        #expect(OCReplyFollowUpText("Should I keep the draft? Want me to delete it?").actions.isEmpty)
        #expect(OCReplyFollowUpText("Try e.g. Want me to read it?").actions.isEmpty)
    }

    @Test @MainActor func aStandaloneActionBetweenParagraphsDoesNotLeakIntoTheReplyOrSearch() throws {
        let tag = #"<quick_action kind="chat" label="Read the notes">Read the notes</quick_action>"#
        let opening = "Needs you: confirm which notes to review."
        let rest = "## Completed\n\n- The first pass is done.\n- No files changed."
        let original = opening + "\n\n" + tag + "\n\n" + rest
        let shown = opening + "\n\n" + rest
        let row = try message("msg_middle", content: [["type": "text", "text": .string(original)]])
        #expect(OCReplyFollowUpText(original).display == shown)
        #expect(row.words(in: row.parts[0]) == shown)
        #expect(OCFindInProject.bodyText(row) == shown)
        #expect(OCReplyFollowUps.offer(in: row)?.actions.map(\.label) == ["Read the notes"])
        #expect(OCReplyFollowUpText(opening + "\n\n" + tag).display == opening)
        let withLink = #"See [the release](https://fixture.invalid) or the "draft"."#
        #expect(OCReplyFollowUpText(withLink + "\n" + tag + "\n" + rest).actions.map(\.label) == ["Read the notes"])
    }

    @Test func spreadOutActionsKeepTheirOrderAndOneLimitAcrossTheReplyPart() throws {
        let read = #"<quick_action kind="chat" label="Read the notes">Read the notes</quick_action>"#
        let task = #"<quick_action kind="task" label="Review the draft">Review the draft separately.</quick_action>"#
        let later = #"<quick_action label="Show the results">Show the results</quick_action>"#
        let invalid = #"<quick_action kind="command" label="Open the log">/replay</quick_action>"#
        let first = "The draft is ready."
        let second = "## Next checks\n- Read the last page."
        let third = "The summary is ready too."
        let body = [first, read, second, task, third, later].joined(separator: "\n\n")
        let shown = [first, second, third].joined(separator: "\n\n")
        let parsed = OCReplyFollowUpText(body)
        #expect(parsed.display == shown)
        #expect(parsed.actions.map(\.label) == ["Read the notes", "Review the draft", "Show the results"])
        let row = try message("msg_spread", content: [["type": "text", "text": .string(body)]])
        #expect(OCReplyFollowUps.offer(in: row, requiringTask: true)?.actions == parsed.actions)
        for extra in [read, invalid, #"<quick_action label="Check the log">Check the log</quick_action>"#] {
            let malformed = OCReplyFollowUpText(body + "\n\n" + extra)
            #expect(malformed.display == shown)
            #expect(malformed.actions.isEmpty)
        }
        let invalidRequest = #"<quick_action kind="task" label="Review the draft">Read <placeholder></quick_action>"#
        for invalid in [invalid, invalidRequest] {
            let bad = OCReplyFollowUpText([first, invalid, second].joined(separator: "\n\n"))
            #expect(bad.display == [first, second].joined(separator: "\n\n"))
            #expect(bad.actions.isEmpty)
        }
        let duplicate = OCReplyFollowUpText([first, read, second, read, third].joined(separator: "\n\n"))
        #expect(duplicate.display == shown)
        #expect(duplicate.actions.isEmpty)
    }

    @Test func middleExamplesStayLiteralAndStreamingMarkupNeverOffersAnAction() {
        let tag = #"<quick_action kind="chat" label="Read the notes">Read the notes</quick_action>"#
        let first = "Ordinary prose."
        let last = "## Notes\n- This is a detail."
        for example in [
            "```text\n\(tag)\n```", "~~~~\n\(tag)\n~~~~", "    \(tag)", "\t\(tag)",
            "> \(tag)", "> Example:\n\(tag)", "The string \(tag) is an example.",
            "Some inline code `start\n\(tag)\nend`.", "[A multiline link\n\(tag)\n](https://fixture.invalid)",
            "<blockquote>\n\n\(tag)\n\n</blockquote>", "<!--\n\n\(tag)\n\n-->",
            "<pre\n class='sample'>\n\n\(tag)\n</pre>"
        ] {
            let fixture = [first, example, last].joined(separator: "\n\n")
            let parsed = OCReplyFollowUpText(fixture)
            #expect(parsed.display == fixture, "\(example)")
            #expect(parsed.actions.isEmpty, "\(example)")
        }
        let preview = [first, tag, last, #"<quick_action label="Later"#].joined(separator: "\n\n")
        let streamed = OCReplyFollowUpText(preview, streaming: true)
        #expect(streamed.display == [first, last].joined(separator: "\n\n"))
        #expect(streamed.actions.isEmpty)
        #expect(OCReplyFollowUpText.visibleText("<quiet>\n\(tag)\n</quiet>", streaming: false).isEmpty)
    }

    @Test func onlyTheSettledAssistantAtTheTranscriptTailCanOffer() throws {
        let answer = try message("msg_answer")
        let idle = try OCMessage(raw: ["id": "idle", "type": "idle", "outcome": "succeeded"])
        let user = try OCMessage(raw: ["id": "msg_user", "type": "user", "text": "Want me to translate the report?"])
        let failure = try OCMessage(raw: ["id": "failed", "type": "idle", "outcome": "interrupted"])
        let running = try message("msg_live", finish: .null)
        let truncated = try message("msg_length", finish: "length")
        let error = try message("msg_error", error: "provider error")
        let continued = try message("msg_continued", content: [
            ["type": "text", "text": "Should I translate the report?"],
            ["type": "text", "text": "I found the report."],
        ])
        #expect(OCReplyFollowUps.latest(in: [user, answer, idle])?.messageID == answer.id)
        #expect(OCReplyFollowUps.latest(in: [user]) == nil)
        for later in [user, failure, running, truncated, error, continued] {
            #expect(OCReplyFollowUps.latest(in: [answer, later]) == nil)
        }
    }

    @Test func replyProjectionKeepsWordsAndOnlyOffersFromTheFinalAssistantStep() throws {
        let tag = #"<quick_action label="Read the report">Read the report</quick_action>"#
        let prefix = "The draft is ready."
        let content: OCValue = [
            ["type": "text", "text": .string("Checking the notes.\n\n" + tag)],
            ["type": "tool", "id": "read", "name": "read", "state": ["status": "completed"]],
            ["type": "text", "text": .string(prefix)],
            ["type": "text", "text": .string(tag)],
        ]
        let settled = try message("msg_projection", content: content)
        let streaming = try message("msg_projection", finish: .null, content: content)
        for row in [settled, streaming] {
            #expect(row.parts.compactMap { row.words(in: $0) } == ["Checking the notes.", prefix])
            #expect(row.hasConversationContent)
        }
        #expect(OCReplyFollowUps.offer(in: settled)?.actions.map(\.label) == ["Read the report"])
        #expect(OCReplyFollowUps.offer(in: streaming) == nil)

        let beforeTool = try message("msg_before_tool", content: .array(Array(content.array.prefix(2))))
        #expect(beforeTool.hasConversationContent)
        #expect(OCReplyFollowUps.offer(in: beforeTool) == nil)
    }

    @Test func standaloneActionsInEarlierTextPartsStillOfferAfterLaterProse() throws {
        let summary = "The review is ready."
        let detail = "The draft includes the remaining checks."
        let read = #"<quick_action label="Read the report">Read the report</quick_action>"#
        let review = #"<quick_action kind="task" label="Review the draft">Review the draft separately.</quick_action>"#
        let parts: [OCValue] = [
            ["type": "text", "text": .string(summary + "\n\n" + read)],
            ["type": "reasoning", "text": "Hidden reasoning."],
            ["type": "text", "text": .string(review)],
            ["type": "text", "text": .string(detail)],
        ]
        let answer = try message("msg_parts", content: .array(parts))
        #expect(answer.parts.compactMap { answer.words(in: $0) } == [summary, detail])
        #expect(OCReplyFollowUps.offer(in: answer)?.actions.map(\.label) == ["Read the report", "Review the draft"])

        let repeated = try message("msg_repeated", content: .array(parts + [["type": "text", "text": .string(read)]]))
        #expect(OCReplyFollowUps.offer(in: repeated) == nil)

        let example = try message("msg_example", content: [
            ["type": "text", "text": "An example:\n\n```text"],
            ["type": "reasoning", "text": "Hidden reasoning."],
            ["type": "text", "text": .string(read)],
            ["type": "text", "text": "```\n\nThe example is complete."],
        ])
        #expect(example.words(in: example.parts[2]) == read)
        #expect(OCReplyFollowUps.offer(in: example) == nil)
        let afterExample = try message("msg_after_example", content: .array(example.raw["content"].array + [
            ["type": "text", "text": .string(read)]
        ]))
        #expect(OCReplyFollowUps.offer(in: afterExample)?.actions.map(\.label) == ["Read the report"])
    }

    @Test @MainActor func chatSendsAnIndependentNativeReceiptAndPreservesTheDraft() async throws {
        let url = try #require(URL(string: "https://follow-up.fixture.invalid"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OCFollowUpTestProtocol.self]
        let transport = URLSession(configuration: configuration)
        let client = OCSessionClient(api: try OCAPI(baseURL: url, token: "fixture-token", transport: transport))
        let session = try OCSession(raw: ["id": "ses_followup"])
        let profile = "follow-up-fixture-\(UUID().uuidString)"
        let thread = OCThread(client: client, session: session, profile: profile)
        defer {
            thread.deactivate()
            transport.retire()
            let path = OCDraftFile.path(profile: profile, id: session.id)
            OCDraftWriter.scoped(to: path).drain()
            try? FileManager.default.removeItem(at: path)
        }
        OCFollowUpTestProtocol.paths.withLock { $0.removeAll() }
        let answer = try message("msg_followup")
        let action = try #require(OCReplyFollowUps.latest(in: [answer])?.actions.first)
        thread.rows = [answer]
        thread.loaded = true
        thread.composer.text = "Preserve @worker and this note"
        thread.composer.mentionedAgents = ["worker"]
        thread.composer.files = [OCComposeFile(name: "draft.txt", mime: "text/plain", data: Data("draft".utf8))]
        let draft = thread.composer

        await thread.sendReplyFollowUp(action, messageID: answer.id)
        thread.connected = true
        thread.active.insert(session.id)
        await thread.sendReplyFollowUp(action, messageID: answer.id)
        thread.active.remove(session.id)
        await thread.sendReplyFollowUp(action, messageID: "msg_stale")
        let altered = OCReplyFollowUp(label: action.label, request: "Replace the draft", kind: .chat)
        await thread.sendReplyFollowUp(altered, messageID: answer.id)
        #expect(thread.composer == draft)
        #expect(OCFollowUpTestProtocol.paths.withLock { $0.isEmpty })

        await thread.sendReplyFollowUp(action, messageID: answer.id)
        let pending = try #require(thread.composer.pending)
        #expect(pending.id.hasPrefix("msg_"))
        #expect(pending.text == action.label && pending.files.isEmpty && pending.mentionedAgents == nil && !pending.isCommand)
        var expected = draft
        expected.pending = pending
        #expect(thread.composer == expected)
        #expect(OCThread(client: client, session: session, profile: profile).composer == expected)
        #expect(thread.replyFollowUps() == nil)
        await thread.sendReplyFollowUp(action, messageID: answer.id)
        #expect(OCFollowUpTestProtocol.paths.withLock { $0 } == ["POST /api/session/ses_followup/prompt"])
    }

    @Test @MainActor func taskOfferStaysActionableAtItsReplyThroughLaterMessages() async throws {
        let url = try #require(URL(string: "https://task-anchor.fixture.invalid"))
        let configuration = URLSessionConfiguration.ephemeral
        let transport = URLSession(configuration: configuration)
        let api = try OCAPI(baseURL: url, token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "task-anchor-fixture-\(UUID().uuidString)")
        defer {
            workspace.deactivate()
            transport.retire()
        }
        let channel = try OCSession(raw: ["id": "ses_root", "title": "General", "location": ["directory": "/fixture"]])
        let first = try message("msg_first", content: [["type": "text", "text": """
            The draft is ready.
            <quick_action kind="chat" label="Read the report">Read the report</quick_action>
            <quick_action kind="task" label="Review the draft">Review the draft in a separate task.</quick_action>
            """]])
        let second = try message("msg_second", content: [["type": "text", "text": """
            The checks are ready.
            <quick_action kind="task" label="Review the checks">Review the checks in a separate task.</quick_action>
            """]])
        let live = try message("msg_second", finish: .null, content: second.raw["content"])
        let ordinary = try message("msg_ordinary")

        let thread = OCThread(client: workspace.client, session: channel, profile: workspace.profile)
        defer {
            thread.deactivate()
            UserDefaults.standard.removeObject(forKey: OCThread.taskOfferDefaultsKey(profile: workspace.profile, sessionID: channel.id))
        }
        workspace.selected = channel
        workspace.thread = thread
        workspace.isOnline = true
        thread.loaded = true
        thread.connected = true
        thread.rows = [first]
        let controller = workspace.proposals
        let action = try #require(OCReplyFollowUps.latest(in: [first])?.actions.first { $0.kind == .task })
        let proposal = try #require(OCProposedTask(reply: action, to: first, in: channel))
        controller.show(proposal, in: .reply)
        try #require(controller.canSubmit(proposal, in: workspace))
        #expect(thread.replyFollowUpsByMessage()[first.id]?.map(\.kind) == [.chat, .task])

        thread.rows += [live]
        thread.active = [channel.id]
        #expect(thread.replyFollowUpsByMessage() == [first.id: [action]])
        #expect(controller.opened(replyTo: first.id) == proposal)
        #expect(controller.opened(replyTo: live.id) == nil)
        #expect(controller.canSubmit(proposal, in: workspace))

        thread.active = []
        thread.rows = [try OCMessage(raw: first.raw), second, ordinary]
        let otherAction = try #require(OCReplyFollowUps.latest(in: [second])?.actions.first)
        let chat = try #require(OCReplyFollowUps.latest(in: [ordinary])?.actions.first)
        #expect(thread.replyFollowUpsByMessage() == [first.id: [action], second.id: [otherAction], ordinary.id: [chat]])
        #expect(controller.canSubmit(proposal, in: workspace))
        #expect(thread.replyFollowUps()?.messageID == ordinary.id)
        #expect(thread.replyFollowUps()?.actions.map(\.kind) == [.chat])

        await controller.perform(.hide, proposal: proposal, in: workspace)
        #expect(controller.selected == nil)
        #expect(thread.replyFollowUpsByMessage() == [second.id: [otherAction], ordinary.id: [chat]])
        let other = try #require(OCProposedTask(reply: otherAction, to: second, in: channel))
        controller.show(other, in: .reply)
        #expect(controller.canSubmit(other, in: workspace))
        await controller.perform(.hide, proposal: other, in: workspace)
        #expect(controller.selected == nil)
        controller.show(proposal, in: .reply)
        #expect(!controller.canSubmit(proposal, in: workspace))
        #expect(thread.replyFollowUps()?.messageID == ordinary.id)

        let reopened = OCThread(client: workspace.client, session: channel, profile: workspace.profile)
        defer { reopened.deactivate() }
        reopened.rows = thread.rows
        reopened.loaded = true
        reopened.connected = true
        #expect(reopened.replyFollowUpsByMessage() == [ordinary.id: [chat]])
    }

    @Test @MainActor func nativeTaskAndChatReceiptsResolveOnlyTheirOwnReplyOffers() throws {
        let api = try OCAPI(baseURL: #require(URL(string: "https://task-receipts.fixture.invalid")), token: "fixture")
        let client = OCSessionClient(api: api)
        let channel = try OCSession(raw: ["id": "ses_root", "location": ["directory": "/fixture"]])
        let thread = OCThread(client: client, session: channel, profile: "task-receipts-fixture-\(UUID().uuidString)")
        defer { thread.deactivate() }
        let content: OCValue = [["type": "text", "text": """
            The draft is ready.
            <quick_action kind="task" label="Review the draft">Review the draft in a separate task.</quick_action>
            <quick_action kind="chat" label="Read the report">Read the report</quick_action>
            """]]
        let first = try message("msg_first", content: content)
        let second = try message("msg_second", content: content)
        let third = try message("msg_third", content: content)
        let firstTask = try #require(OCReplyFollowUps.latest(in: [first])?.actions.first)
        let secondChat = try #require(OCReplyFollowUps.latest(in: [second])?.actions.last)
        let picked = secondChat.deliveryID(in: channel.id, replyingTo: second.id)
        let nativeChat = try OCMessage(raw: ["id": .string(picked), "type": "user", "text": "Read the report"])
        let nativeTask = try OCSession(raw: ["id": .string(firstTask.taskSessionID(in: channel.id, replyingTo: first.id)),
                                           "parentID": .string(channel.id), "time": ["created": 1]])
        thread.loaded = true
        thread.connected = true
        thread.rows = [first, second, nativeChat, third]
        thread.childSessions = [nativeTask]
        #expect(Set(thread.replyFollowUpsByMessage().keys) == [third.id])

        // Real history replacement removes a card; it is not cached or moved to the nearest reply.
        thread.rows = [first, second, nativeChat]
        #expect(thread.replyFollowUpsByMessage().isEmpty)
    }

    @Test @MainActor func restoredPendingChatActionDoesNotOfferItsSiblingTask() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OCTaskOfferTestProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer {
            transport.retire()
            OCTaskOfferTestProtocol.reply.withLock { $0 = nil }
        }
        let api = try OCAPI(baseURL: #require(URL(string: "https://pending-sibling.fixture.invalid")), token: "fixture", transport: transport)
        let client = OCSessionClient(api: api)
        let channel = try OCSession(raw: ["id": "ses_root", "location": ["directory": "/fixture"]])
        let profile = "pending-sibling-\(UUID().uuidString)"
        let content: OCValue = [["type": "text", "text": """
            The draft is ready.
            <quick_action kind="chat" label="Read the report">Read the report</quick_action>
            <quick_action kind="task" label="Review the draft">Review the draft in a separate task.</quick_action>
            """]]
        let first = try message("msg_first", content: content)
        let second = try message("msg_second", content: content)
        let chat = try #require(OCReplyFollowUps.latest(in: [first])?.actions.first)
        let original = OCThread(client: client, session: channel, profile: profile)
        let pendingID = chat.deliveryID(in: channel.id, replyingTo: first.id)
        original.composer.pending = OCOutgoing(id: pendingID, text: chat.label, files: [])
        try #require(original.saveDraft())
        original.deactivate()
        let reopened = OCThread(client: client, session: channel, profile: profile)
        defer {
            reopened.deactivate()
            let path = OCDraftFile.path(profile: profile, id: channel.id)
            OCDraftWriter.scoped(to: path).drain()
            try? FileManager.default.removeItem(at: path)
            UserDefaults.standard.removeObject(forKey: OCThread.taskOfferDefaultsKey(profile: profile, sessionID: channel.id))
        }
        reopened.loaded = true
        reopened.connected = true
        reopened.rows = [first, second]
        #expect(reopened.composer.pending?.id == pendingID)
        #expect(Set(reopened.replyFollowUpsByMessage().keys) == [second.id])

        // A confirmed receipt can be outside the loaded history. Clearing the restored draft
        // must not resurrect the sibling, even when the thread is constructed again.
        let firstRaw = first.raw, secondRaw = second.raw, sessionID = channel.id, label = chat.label
        let receiptRoute = "GET /api/session/ses_root/message/" + pendingID
        OCTaskOfferTestProtocol.reply.withLock {
            $0 = { route, _ in
                switch route {
                case receiptRoute:
                    return (200, ["data": ["id": .string(pendingID), "sessionID": .string(sessionID),
                                           "type": "user", "text": .string(label)]])
                case "GET /api/session/ses_root/message": return (200, ["data": [secondRaw, firstRaw]])
                case "GET /api/session/active": return (200, ["data": [:]])
                default: return (200, ["data": []])
                }
            }
        }
        await reopened.synchronize()
        #expect(reopened.composer.pending == nil)
        let later = OCThread(client: client, session: channel, profile: profile)
        defer { later.deactivate() }
        later.loaded = true
        later.connected = true
        later.rows = [first, second]
        #expect(Set(later.replyFollowUpsByMessage().keys) == [second.id])
    }

    enum ChildLocationInventory: Sendable, CaseIterable {
        case loaded, evicted, shutdownDuringInventory, partialStatus, partialHeader, envelope, malformed, unavailable, unknownChildLocation
    }

    @Test(.timeLimit(.minutes(1)), arguments: ChildLocationInventory.allCases) @MainActor
    func parentSyncDoesNotOpenEvictedReplyTask(inventory: ChildLocationInventory) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OCTaskOfferTestProtocol.self]
        let transport = URLSession(configuration: configuration)
        let url = try #require(URL(string: "https://reply-task-location.fixture.invalid"))
        let api = try OCAPI(baseURL: url, token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "reply-task-location-\(UUID().uuidString)")
        let parent = try OCSession(raw: ["id": "ses_root", "location": ["directory": "/fixture/parent"]])
        workspace.select(parent, clearingUnread: false)
        let thread = try #require(workspace.thread)
        defer {
            workspace.deactivate()
            transport.retire()
            OCTaskOfferTestProtocol.reply.withLock { $0 = nil }
            OCTaskOfferTestProtocol.locationHeaders.withLock { $0 = [:] }
            OCTaskOfferTestProtocol.holdLocation.withLock { $0 = nil }
            UserDefaults.standard.removeObject(forKey: OCThread.taskOfferDefaultsKey(profile: workspace.profile, sessionID: parent.id))
        }
        let source = try message("msg_source", content: [["type": "text", "text": """
            The draft is ready.
            <quick_action kind="task" label="Review the draft">Review the draft in a separate task.</quick_action>
            """]])
        let action = try #require(OCReplyFollowUps.latest(in: [source])?.actions.first)
        let proposal = try #require(OCProposedTask(reply: action, to: source, in: parent))
        guard case .reply(_, _, let launch) = proposal.source else { throw OCError("Expected a reply task.") }
        let edited = OCTaskLaunch(parentID: parent.id, text: "Review only the synthetic appendix.",
                                 sessionID: launch.sessionID, messageID: launch.messageID)
        let recovery = OCReplyTaskRecovery(api: api, profile: workspace.profile, messageID: source.id, action: action, launch: launch)
        defer { try? FileManager.default.removeItem(at: recovery.path) }
        let child = try OCSession(raw: ["id": .string(launch.sessionID), "parentID": .string(parent.id),
                                       "location": inventory == .unknownChildLocation ? .null : ["directory": "/fixture/child"],
                                       "metadata": [OCSession.ownerStartKey: .string(launch.sessionID)]])
        let parentLocation: OCValue = ["directory": "/fixture/parent"]
        let childLocation: OCValue = ["directory": "/fixture/child"]
        let paths = Mutex<[String]>([])
        let loaded = Mutex(inventory == .loaded || inventory == .shutdownDuringInventory)
        let prompts = Mutex<[OCValue]>([])
        let childPath = "GET /api/session/" + child.id
        let inboxPath = childPath + "/inbox"
        let messagePath = childPath + "/message/" + edited.messageID
        let original = source.raw
        if inventory == .partialHeader {
            OCTaskOfferTestProtocol.locationHeaders.withLock { $0 = ["Content-Range": "items 0-1/3"] }
        }
        OCTaskOfferTestProtocol.reply.withLock {
            $0 = { path, body in
                paths.withLock { $0.append(path) }
                switch path {
                case "GET /api/debug/location":
                    let both: OCValue = .array([parentLocation, childLocation])
                    switch inventory {
                    case .loaded, .evicted, .shutdownDuringInventory:
                        return (200, .array(loaded.withLock { $0 } ? [parentLocation, childLocation] : [parentLocation]))
                    case .partialStatus: return (206, both)
                    case .partialHeader, .unknownChildLocation: return (200, both)
                    case .envelope: return (200, ["data": both, "cursor": "next"])
                    case .malformed: return (200, .array([childLocation, ["directory": ""]]))
                    case .unavailable: return (503, [:])
                    }
                case "GET /api/session/ses_root/message": return (200, ["data": [original]])
                case "GET /api/session/ses_root/message/" + source.id: return (200, ["data": original])
                case "GET /api/session/ses_root": return (200, ["data": parent.raw])
                case childPath: return (200, ["data": child.raw])
                case childPath + "/message":
                    // Opening the moved task explicitly loads its folder in stock.
                    loaded.withLock { $0 = true }
                    return (200, ["data": []])
                case "GET /api/session/active": return (200, ["data": [:]])
                case "GET /api/session": return (200, ["data": [child.raw]])
                // The workspace's own refresh can come due during the test. A missing folder would take it offline.
                case "GET /api/location": return (200, ["directory": "/fixture/parent"])
                case "GET /api/session/ses_root/inbox", "GET /api/session/ses_root/permission", "GET /api/session/ses_root/form",
                     childPath + "/permission", childPath + "/form":
                    return (200, ["data": []])
                case inboxPath:
                    // Stock's media-aware receipt read may boot the child's folder.
                    loaded.withLock { $0 = true }
                    return (200, ["data": []])
                case messagePath:
                    if inventory == .evicted && prompts.withLock({ $0.isEmpty }) { return (404, [:]) }
                    return (200, ["data": ["id": .string(edited.messageID), "sessionID": .string(child.id),
                                           "type": "user", "text": .string(edited.text)]])
                case "POST /api/session/" + child.id + "/prompt":
                    guard let body, body["id"].string == edited.messageID, body["text"].string == edited.text else {
                        return (400, [:])
                    }
                    prompts.withLock { $0.append(body) }
                    return (200, ["data": ["id": .string(edited.messageID), "sessionID": .string(child.id),
                                           "type": "user", "payload": ["text": .string(edited.text)]]])
                default: return (404, [:])
                }
            }
        }

        workspace.isOnline = true
        if inventory == .shutdownDuringInventory {
            let (requests, hold) = AsyncStream<OCTaskOfferTestProtocol.HeldLocation>.makeStream()
            defer { hold.finish() }
            OCTaskOfferTestProtocol.holdLocation.withLock { $0 = hold }
            let reading = Task { await thread.synchronize() }
            defer { reading.cancel() }
            var iterator = requests.makeAsyncIterator()
            let pending = await iterator.next()
            let snapshot = try #require(pending)
            let capturedRevision = workspace.taskLocationRevision
            loaded.withLock { $0 = false }
            workspace.acceptEvent(["type": "location.shutdown", "location": childLocation, "data": [:]])
            // A newer complete board read can replace the closed-folder set. The old
            // inventory must still be rejected by the shutdown revision it predates.
            await workspace.refreshBoard()
            #expect(workspace.taskLocationRevision > capturedRevision)
            #expect(workspace.taskLocationScope?.closed.isEmpty == true)
            snapshot.release()
            await reading.value
        } else {
            await thread.synchronize()
        }
        await thread.synchronize()
        #expect(thread.childSessions.map(\.id) == [child.id])
        #expect(thread.replyFollowUpsByMessage()[source.id] == nil)
        let automaticPaths = paths.withLock { $0 }
        #expect(automaticPaths.filter { $0.hasPrefix(childPath) } == (inventory == .loaded ? [inboxPath, messagePath] : []))
        #expect(!automaticPaths.contains { $0.hasPrefix("POST ") })
        #expect(loaded.withLock { $0 } == (inventory == .loaded))

        if inventory == .evicted {
            // The owner opens the moved task, returns, then resumes the original review with its saved edit.
            workspace.openTask(.init(session: child, channel: parent, status: .idle, decision: nil), fromBoard: false)
            let opened = try #require(workspace.thread)
            #expect(opened.id == child.id)
            await opened.synchronize()
            #expect(loaded.withLock { $0 })
            workspace.closeTask()
            await thread.synchronize()
            #expect(thread.replyFollowUpsByMessage()[source.id]?.contains(action) == true)
            try recovery.keep(edited)
            let controller = workspace.proposals
            controller.show(proposal, in: .reply)
            #expect(controller.text == edited.text)
            try #require(controller.canSubmit(proposal, in: workspace))
            await controller.perform(.start, proposal: proposal, in: workspace)
            #expect(workspace.starts.all.first?.problem == nil)
            #expect(try recovery.pending() == nil)
            controller.show(proposal, in: .reply)
            #expect(!controller.canSubmit(proposal, in: workspace))
            await controller.perform(.start, proposal: proposal, in: workspace)
            #expect(prompts.withLock { $0.count } == 1)
            #expect(paths.withLock { $0.filter { $0 == "POST /api/session/" + child.id + "/prompt" }.count } == 1)
            #expect(!paths.withLock { $0.contains("POST /api/session") })
        }
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func newConnectionReadsReplyTaskPromptWhenOlderReadIsHeld() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OCTaskOfferTestProtocol.self]
        let transport = URLSession(configuration: configuration)
        let url = try #require(URL(string: "https://reply-prompt-epoch.fixture.invalid"))
        let api = try OCAPI(baseURL: url, token: "fixture", transport: transport)
        let client = OCSessionClient(api: api)
        let profile = "reply-prompt-epoch-\(UUID().uuidString)"
        let root = try OCSession(raw: ["id": "ses_root", "location": ["directory": "/fixture"]])
        let source = try message("msg_source", content: [["type": "text", "text": """
            The draft is ready.
            <quick_action kind="task" label="Review the draft">Review the draft in a separate task.</quick_action>
            """]])
        let action = try #require(OCReplyFollowUps.latest(in: [source])?.actions.first)
        let proposal = try #require(OCProposedTask(reply: action, to: source, in: root))
        guard case .reply(_, _, let launch) = proposal.source else { throw OCError("Expected a reply task.") }
        let recovery = OCReplyTaskRecovery(api: api, profile: profile, messageID: source.id, action: action, launch: launch)
        let edited = OCTaskLaunch(parentID: root.id, text: launch.text, sessionID: launch.sessionID,
                                  messageID: launch.messageID)
        try recovery.keep(edited)
        let childID = launch.sessionID
        func childRow(updated: Int) throws -> OCSession {
            try OCSession(raw: ["id": .string(childID), "parentID": "ses_root",
                                "location": ["directory": "/fixture"],
                                "metadata": [OCSession.ownerStartKey: .string(childID)],
                                "time": ["created": 1, "updated": .init(integerLiteral: updated)]])
        }
        let firstChild = try childRow(updated: 1)
        let inboxPath = "GET /api/session/" + childID + "/inbox"
        let original = firstChild.raw
        OCTaskOfferTestProtocol.reply.withLock {
            $0 = { route, _ in
                switch route {
                case "GET /api/session": return (200, ["data": [original]])
                case inboxPath:
                    return (200, ["data": [["id": .string(launch.messageID), "sessionID": .string(childID),
                                            "type": "user", "payload": ["text": .string(launch.text)]]]])
                default: return (404, [:])
                }
            }
        }
        let thread = OCThread(client: client, session: root, profile: profile)
        let oldWait = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let newWait = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let oldResumed = Mutex(false)
        let guardCalls = Mutex(0)
        defer {
            let old = oldWait.withLock { value in defer { value = nil }; return value }
            old?.resume()
            let newer = newWait.withLock { value in defer { value = nil }; return value }
            newer?.resume()
            thread.deactivate()
            transport.retire()
            OCTaskOfferTestProtocol.reply.withLock { $0 = nil }
            UserDefaults.standard.removeObject(forKey: OCThread.taskOfferDefaultsKey(profile: profile, sessionID: root.id))
            try? FileManager.default.removeItem(at: recovery.path)
        }
        func waitFor(_ name: String, _ condition: @MainActor () -> Bool) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(4))
            while !condition(), clock.now < deadline {
                try await clock.sleep(for: .milliseconds(10))
            }
            try #require(condition(), "Timed out waiting for \(name).")
        }
        thread.loaded = true
        thread.connected = true
        thread.rows = [source]
        thread.replyTaskLocationGuard = { _ in
            let call = guardCalls.withLock { value in value += 1; return value }
            if call == 1 {
                await withCheckedContinuation { continuation in oldWait.withLock { $0 = continuation } }
                oldResumed.withLock { $0 = true }
            } else if call == 2 {
                await withCheckedContinuation { continuation in newWait.withLock { $0 = continuation } }
            }
            return { true }
        }
        await thread.refreshChildren(reconcile: true)?.value
        try await waitFor("the first prompt read") { guardCalls.withLock { $0 } == 1 }

        // The app leaves and returns. A read on the new connection must start even
        // though the old read is still held.
        thread.cancelSnapshot()
        thread.cachedChild = { _ in try? childRow(updated: 2) }
        thread.childChanged(childID)
        try await waitFor("a prompt read on the new connection") { guardCalls.withLock { $0 } == 2 }

        // Let the old read finish. Its cleanup must not clear the new read's reference.
        let old = oldWait.withLock { value in defer { value = nil }; return value }
        old?.resume()
        try await waitFor("the old prompt read to finish") { oldResumed.withLock { $0 } }
        thread.cachedChild = { _ in try? childRow(updated: 3) }
        thread.childChanged(childID)
        try await waitFor("the child counter update") {
            thread.childSessions.first?.raw["time"]["updated"].int == 3
        }
        #expect(guardCalls.withLock { $0 } == 2)

        // The new read sees the admitted prompt and confirms the saved launch.
        let newer = newWait.withLock { value in defer { value = nil }; return value }
        newer?.resume()
        try await waitFor("the admitted prompt read") { (try? recovery.pending()) == nil }
        #expect(try recovery.pending() == nil)
    }

    enum PriorStart: String, Sendable, CaseIterable { case none, childOnly, admitted, matchingRace, conflictingRace, interruptedEdit }

    @Test(arguments: PriorStart.allCases) @MainActor
    func startsAnEarlierOfferUsingItsNativeMessageAndOnlyStartsItOnce(prior: PriorStart) async throws {
        let url = try #require(URL(string: "https://start-anchored-offer.fixture.invalid"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OCTaskOfferTestProtocol.self]
        let transport = URLSession(configuration: configuration)
        let api = try OCAPI(baseURL: url, token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "start-task-anchor-\(UUID().uuidString)")
        let channel = try OCSession(raw: ["id": "ses_root", "location": ["directory": "/fixture"]])
        workspace.select(channel, clearingUnread: false)
        let thread = try #require(workspace.thread)
        defer {
            thread.deactivate()
            workspace.deactivate()
            transport.retire()
            OCTaskOfferTestProtocol.reply.withLock { $0 = nil }
            UserDefaults.standard.removeObject(forKey: OCThread.taskOfferDefaultsKey(profile: workspace.profile, sessionID: channel.id))
        }
        let source = try message("msg_source", content: [["type": "text", "text": """
            The draft is ready.
            <quick_action kind="task" label="Review the draft">Review the draft in a separate task.</quick_action>
            """]])
        let later = try message("msg_later")
        let action = try #require(OCReplyFollowUps.latest(in: [source])?.actions.first)
        let proposal = try #require(OCProposedTask(reply: action, to: source, in: channel))
        guard case .reply(_, _, let launch) = proposal.source else { throw OCError("Expected an offer from the transcript.") }
        let recovery = OCReplyTaskRecovery(api: api, profile: workspace.profile, messageID: source.id, action: action, launch: launch)
        defer { try? FileManager.default.removeItem(at: recovery.path) }
        let paths = Mutex<[String]>([])
        let created = Mutex(prior != .none && prior != .interruptedEdit)
        let interrupt = Mutex(prior == .interruptedEdit)
        let admitted = Mutex<String?>(prior == .admitted ? action.request : nil)
        let reviewed = "Review only the synthetic appendix."
        let original = source.raw, newest = later.raw, parent = channel.raw
        let child: OCValue = ["id": .string(launch.sessionID), "parentID": "ses_root", "location": ["directory": "/fixture"],
                              "metadata": [OCSession.ownerStartKey: .string(launch.sessionID)]]
        let childPath = "/api/session/" + launch.sessionID
        let originPath = "/api/session/ses_root/message/msg_source"
        let delivery: OCValue = ["id": .string(launch.messageID), "sessionID": .string(launch.sessionID),
                                 "type": "user", "text": .string(action.request), "payload": ["text": .string(action.request)]]
        OCTaskOfferTestProtocol.reply.withLock {
            $0 = { path, body in
                paths.withLock { $0.append(path) }
                switch path {
                case "GET /api/debug/location": return (200, [["directory": "/fixture"]])
                case "GET /api/session/ses_root": return (200, ["data": parent])
                case "GET " + originPath: return (200, ["data": original])
                case "GET /api/session/ses_root/message": return (200, ["data": [newest, original]])
                case "GET " + childPath: return created.withLock { $0 } ? (200, ["data": child]) : (404, [:])
                case "GET " + childPath + "/inbox": return (200, ["data": []])
                case "GET " + childPath + "/message/" + launch.messageID:
                    guard let text = admitted.withLock({ $0 }) else { return (404, [:]) }
                    var received = delivery
                    received["text"] = .string(text)
                    return (200, ["data": received])
                case "GET /api/agent": return (200, ["data": [["id": "general"]]])
                case "GET /api/session/active": return (200, ["data": [:]])
                case "GET /api/session": return created.withLock { $0 } ? (200, ["data": [child]]) : (200, ["data": []])
                case "GET /api/session/ses_root/inbox", "GET /api/session/ses_root/permission", "GET /api/session/ses_root/form":
                    return (200, ["data": []])
                case "POST /api/session":
                    guard !created.withLock({ $0 }) else { return (409, [:]) }
                    created.withLock { $0 = true }
                    return (200, ["data": child])
                case "POST " + childPath + "/prompt":
                    if interrupt.withLock({ value in defer { value = false }; return value }) {
                        return (503, [:])
                    }
                    guard let text = body?["text"].string, body?["id"].string == launch.messageID else { return (400, [:]) }
                    admitted.withLock { $0 = text }
                    var received = delivery
                    received["payload"]["text"] = .string(text)
                    return (200, ["data": received])
                default: return (404, [:])
                }
            }
        }

        workspace.isOnline = true
        workspace.selected = channel
        workspace.thread = thread
        thread.loaded = true
        thread.connected = true
        thread.rows = [source, later]
        await thread.synchronize()
        let controller = workspace.proposals
        controller.show(proposal, in: .reply)
        func waitForLaunchState(_ condition: @MainActor () -> Bool) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(4)
            while !condition(), clock.now < deadline { try await clock.sleep(for: .milliseconds(10)) }
            try #require(condition(), "The native child and its prompt slot did not settle.")
        }
        switch prior {
        case .none, .interruptedEdit:
            try await waitForLaunchState { !thread.reconcilingChildren && thread.childIDs.isEmpty }
        case .admitted:
            try await waitForLaunchState { thread.childIDs.contains(launch.sessionID) && !controller.canSubmit(proposal, in: workspace) }
        case .childOnly, .matchingRace, .conflictingRace:
            try await waitForLaunchState { thread.childIDs.contains(launch.sessionID) && controller.canSubmit(proposal, in: workspace) }
        }
        if prior == .interruptedEdit {
            controller.text = reviewed
            await controller.perform(.start, proposal: proposal, in: workspace)
            try #require(created.withLock { $0 })
            #expect(admitted.withLock { $0 } == nil)

            let reopenedAPI = try OCAPI(baseURL: url, token: "fixture", transport: transport)
            let otherAPI = try OCAPI(baseURL: url, token: "new-pairing", transport: transport)
            let otherPairing = OCReplyTaskRecovery(api: otherAPI, profile: workspace.profile, messageID: source.id,
                                                  action: action, launch: launch)
            #expect(try otherPairing.pending() == nil)
            let otherAction = OCReplyFollowUp(label: action.label, request: "Review a different draft.", kind: .task)
            let differentAction = OCReplyTaskRecovery(api: reopenedAPI, profile: workspace.profile, messageID: source.id,
                                                      action: otherAction, launch: launch)
            #expect(throws: OCError.self) { try differentAction.pending() }
            #expect(try recovery.pending()?.text == reviewed)
            let reopened = OCWorkspace(api: reopenedAPI, profile: workspace.profile)
            reopened.select(channel, clearingUnread: false)
            let reopenedThread = try #require(reopened.thread)
            defer { reopenedThread.deactivate(); reopened.deactivate() }
            reopened.isOnline = true
            reopened.selected = channel
            reopened.thread = reopenedThread
            await reopenedThread.synchronize()
            reopened.proposals.show(proposal, in: .reply)
            try await waitForLaunchState { reopenedThread.childIDs.contains(launch.sessionID)
                && reopened.proposals.canSubmit(proposal, in: reopened) }
            #expect(reopened.proposals.text == reviewed)
            await reopened.proposals.perform(.start, proposal: proposal, in: reopened)
            #expect(admitted.withLock { $0 } == reviewed)
            #expect(reopened.starts.all.first?.problem == nil)
            #expect(paths.withLock { $0.filter { $0 == "POST /api/session" }.count } == 1)
            #expect(try recovery.pending() == nil)
            return
        }
        if prior == .admitted {
            #expect(!controller.canSubmit(proposal, in: workspace))
            #expect(thread.replyFollowUpsByMessage()[source.id] == nil)
            await controller.perform(.start, proposal: proposal, in: workspace)
            #expect(paths.withLock { $0.allSatisfy { !$0.hasPrefix("POST ") } })
            return
        }
        #expect(controller.canSubmit(proposal, in: workspace))
        if prior != .none {
            #expect(thread.childrenForStartedRows.isEmpty)
        }
        if prior == .matchingRace || prior == .conflictingRace {
            admitted.withLock { $0 = prior == .matchingRace ? action.request : "Different reviewed instructions." }
            await controller.perform(.start, proposal: proposal, in: workspace)
            #expect(workspace.starts.all.first?.id == launch.sessionID)
            #expect((workspace.starts.all.first?.problem == nil) == (prior == .matchingRace))
            #expect(paths.withLock { $0.allSatisfy { !$0.hasPrefix("POST ") } })
            return
        }
        await controller.perform(.start, proposal: proposal, in: workspace)
        #expect(paths.withLock { $0.contains("GET " + originPath) })
        #expect(workspace.starts.all.first?.id == launch.sessionID)
        #expect(workspace.starts.all.first?.problem == nil)
        #expect(thread.childrenForStartedRows.map(\.id) == [launch.sessionID])

        thread.rows = [source, later]
        controller.show(proposal, in: .reply)
        #expect(!controller.canSubmit(proposal, in: workspace))
        await controller.perform(.start, proposal: proposal, in: workspace)
        let prompt = "POST " + childPath + "/prompt"
        let expectedPosts = prior == .none ? ["POST /api/session", prompt] : [prompt]
        #expect(paths.withLock { $0.filter { $0.hasPrefix("POST ") } } == expectedPosts)
    }

    @Test @MainActor func multipleTaskFollowUpsKeepSeparateUnsentDrafts() throws {
        let channel = try OCSession(raw: ["id": "ses_root", "title": "General", "location": ["directory": "/fixture"]])
        let answer = try message("msg_two_tasks")
        let fix = OCReplyFollowUp(label: "Fix tests", request: "Fix the failing tests.", kind: .task)
        let docs = OCReplyFollowUp(label: "Update docs", request: "Update the API documentation.", kind: .task)
        let first = try #require(OCProposedTask(reply: fix, to: answer, in: channel))
        let second = try #require(OCProposedTask(reply: docs, to: answer, in: channel))
        #expect(first.id != second.id)

        let controller = OCProposalController()
        controller.show(first, in: .reply)
        controller.text = "Fix only the unit tests."
        controller.close()

        controller.show(second, in: .reply)
        #expect(controller.text == second.prompt)
        controller.close()

        controller.show(first, in: .reply)
        #expect(controller.text == "Fix only the unit tests.")

        let otherServer = OCProposalController()
        otherServer.show(first, in: .reply)
        #expect(otherServer.text == first.prompt)
    }

    private func message(_ id: String, finish: OCValue = "stop", error: OCValue = .null,
                         content: OCValue = [["type": "text", "text": "The report is here. Want me to translate the report?"]]) throws -> OCMessage {
        try OCMessage(raw: ["id": .string(id), "type": "assistant", "finish": finish, "error": error, "content": content])
    }
}

private final class OCFollowUpTestProtocol: URLProtocol {
    static let paths = Mutex<[String]>([])

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let method = request.httpMethod,
              let response = HTTPURLResponse(url: url, statusCode: 409, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.paths.withLock { $0.append("\(method) \(url.path)") }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class OCTaskOfferTestProtocol: URLProtocol {
    struct HeldLocation: @unchecked Sendable {
        let source: OCTaskOfferTestProtocol
        let response: HTTPURLResponse
        let bytes: Data

        func release() { source.deliver(response, bytes: bytes) }
    }

    static let reply = Mutex<(@Sendable (String, OCValue?) -> (Int, OCValue))?>(nil)
    static let locationHeaders = Mutex<[String: String]>([:])
    static let holdLocation = Mutex<AsyncStream<HeldLocation>.Continuation?>(nil)

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let method = request.httpMethod, let reply = Self.reply.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, data) = reply("\(method) \(url.path)", method == "POST" ? readBody() : nil)
        let headers = url.path == "/api/debug/location" ? Self.locationHeaders.withLock { $0 } : [:]
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers),
              let bytes = try? JSONEncoder().encode(data) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
            return
        }
        if url.path == "/api/debug/location", let hold = Self.holdLocation.withLock({ value in
            defer { value = nil }
            return value
        }) {
            hold.yield(HeldLocation(source: self, response: response, bytes: bytes))
            return
        }
        deliver(response, bytes: bytes)
    }

    private func deliver(_ response: HTTPURLResponse, bytes: Data) {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func readBody() -> OCValue? {
        if let bytes = request.httpBody { return try? JSONDecoder().decode(OCValue.self, from: bytes) }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        return try? JSONDecoder().decode(OCValue.self, from: bytes)
    }
}
