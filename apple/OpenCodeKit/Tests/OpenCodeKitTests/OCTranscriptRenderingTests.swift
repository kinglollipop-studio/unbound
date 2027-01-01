import Foundation
import Testing
@testable import OpenCodeKit

struct OCTranscriptRenderingTests {
    @Test func keepsEveryLineOfALongOwnerMessage() {
        #expect(OCPlainMessageText.parts("One\nTwo") == ["One\nTwo"])
        let long = (1...205).map { $0.isMultiple(of: 7) ? "" : "Line \($0)" }.joined(separator: "\n")
        let parts = OCPlainMessageText.parts(long)
        #expect(parts.count == 6)
        #expect(parts.joined(separator: "\n") == long)
    }

    @Test func separatedFencesKeepBodyAndLanguage() {
        let markdown = """
        # Notes
        - One item

        ````swift linenos
            let text = "```"
        ````
        Tail with `inline()`.
        ~~~
        unfinished
        """
        #expect(OCTranscriptBlock.parse(markdown) == [
            .heading(level: 1, text: "Notes"),
            .item(marker: "•", depth: 0, text: "One item"),
            .code(language: "swift", text: "    let text = \"```\""),
            .prose("Tail with `inline()`."),
            .code(language: nil, text: "unfinished"),
        ])
    }

    @Test func listsKeepTheirLevelsAndWhatBelongsToThem() {
        let markdown = """
        Before:
        1. First
           goes on

           and on
           - Inside
        2. Second
            ```sh
            ls
              -l
            ```
        10) Tenth
        - [x] Sent
        - [ ] Read
        After, with 3 * 4 and **bold**.
        """
        #expect(OCTranscriptBlock.parse(markdown) == [
            .prose("Before:"),
            .item(marker: "1.", depth: 0, text: "First\ngoes on\n\nand on"),
            .item(marker: "•", depth: 1, text: "Inside"),
            .item(marker: "2.", depth: 0, text: "Second"),
            .code(language: "sh", text: "ls\n  -l"),
            .item(marker: "10)", depth: 0, text: "Tenth"),
            .item(marker: "☑", depth: 0, text: "Sent"),
            .item(marker: "☐", depth: 0, text: "Read"),
            .prose("After, with 3 * 4 and **bold**."),
        ])
    }

    @Test func quotesAndRulesStandOnTheirOwn() {
        #expect(OCTranscriptBlock.parse("> Said **once**\n> - and again\n\n---\n**Bold** start\n2024. A year") == [
            .quote("Said **once**\n• and again"), .rule, .prose("**Bold** start\n2024. A year"),
        ])
        // A quoted paragraph goes on without its mark, until a blank line.
        #expect(OCTranscriptBlock.parse("> Said once\nand again\n\nMine\n> Theirs\n>\nMine again") == [
            .quote("Said once\nand again"), .prose("Mine"), .quote("Theirs"), .prose("Mine again"),
        ])
    }

    @Test func tablesKeepTheirColumns() throws {
        let markdown = """
        Compared:
        | Name | Cost | Notes |
        |:-----|-----:|:-----:|
        | One  | $1   | a \\| b |
        | Two  |
        Done | not
        That is all.
        """
        let blocks = OCTranscriptBlock.parse(markdown)
        #expect(blocks.count == 3 && blocks.first == .prose("Compared:") && blocks.last == .prose("That is all."))
        guard case .table(let table) = blocks[1] else { Issue.record("no table"); return }
        #expect(table.header == ["Name", "Cost", "Notes"])
        #expect(table.sides == [.leading, .trailing, .center])
        #expect(table.rows == [["One", "$1", "a | b"], ["Two", "", ""], ["Done", "not", ""]])
        #expect(table.prefix(table.count) == table)
        #expect(table.prefix(17).rows.count == 1 && table.prefix(1).rows.isEmpty)
        // Neither a pipe in a sentence nor a row of dashes with fewer columns makes a table.
        #expect(OCTranscriptBlock.parse("a | b\nc | d") == [.prose("a | b\nc | d")])
        #expect(OCTranscriptBlock.parse("a | b | c\n--- | ---") == [.prose("a | b | c\n--- | ---")])
    }

    /// Every state between the first and last letter, as it shows while the model writes it.
    @Test func aStatusTableNeverShowsItsBarsWhileItIsWritten() throws {
        let markdown = """
        Both jobs are confirmed.

        | Work | Current status |
        |---|---|
        | Page review | Completed — 22 findings |
        | [#12 — Page fixes](https://example.invalid/pull/12) | Implemented, still in **draft** |
        | 17 new notes | Written and checked against the source; seven corrections made |

        They still wait for approval.
        """
        for end in markdown.indices.dropFirst() {
            let layout = OCReplyLayout(String(markdown[..<end]), writing: true)
            for piece in layout.pieces {
                if case .table(let table) = piece.block {
                    #expect(table.header == ["Work", "Current status"])
                    #expect(table.rows.allSatisfy { $0.count == 2 })
                    for cell in table.rows.joined() where cell.contains("](") {
                        #expect(cell == "[#12 — Page fixes](https://example.invalid/pull/12)")
                    }
                } else {
                    #expect(!String((piece.words ?? "").characters).contains("|"))
                }
            }
        }
        let blocks = OCTranscriptBlock.parse(markdown)
        guard blocks.count == 3, case .table(let table) = blocks[1] else { Issue.record("no table"); return }
        #expect(table.rows.count == 3)
        #expect(OCTranscriptBlock.styled(table.rows[1][0]).runs.contains { $0.link?.host() == "example.invalid" })
    }

    @Test func styledTablePrecomputesCellsLinksAndLabels() {
        let markdown = """
        | **Topic** | Link |
        |---|---|
        | Alpha | [Docs](https://example.invalid/docs) |
        | *Beta* |  |
        """
        guard case .table(let table)? = OCTranscriptBlock.parse(markdown).first else {
            Issue.record("Expected table")
            return
        }
        let styled = table.styled()
        #expect(styled.header.map(\.plain) == ["Topic", "Link"])
        #expect(styled.rows[0][0].plain == "Alpha" && !styled.rows[0][0].hasLink)
        #expect(styled.rows[0][1].plain == "Docs" && styled.rows[0][1].hasLink)
        #expect(styled.rows[1][0].plain == "Beta" && !styled.rows[1][0].hasLink)
        #expect(styled.label(0, 0) == "Topic: Alpha")
        #expect(styled.label(0, 1) == "Link: Docs")
        #expect(styled.label(1, 1) == "Link")
    }

    @Test func twoWideColumnsFitAPhone() {
        let widths = OCTableLayout.widths([230, 520], space: 290, narrowest: 96, widest: 300)
        #expect(widths.reduce(0, +) <= 290 && widths.allSatisfy { $0 >= 96 })
    }

    @Test func aWideTableNarrowsItsWidestColumnsFirst() {
        #expect(OCTableLayout.widths([60, 90], space: 300, narrowest: 90, widest: 280) == [60, 90])
        let fitted = OCTableLayout.widths([60, 500, 200], space: 400, narrowest: 90, widest: 280)
        #expect(fitted[0] == 60 && fitted.reduce(0, +) <= 400 && fitted.reduce(0, +) > 396)
        #expect(OCTableLayout.widths([400, 400, 400], space: 200, narrowest: 90, widest: 280) == [90, 90, 90])
    }

    @MainActor @Test func aSelectedTableHasTabsBetweenItsCells() {
        let styled = OCMessageSelectionText.styled("| A | B |\n|---|---|\n| 1 | **2** |\n\n- One\n  - Two", verbatim: false, ink: .black,
                                                   codeFont: .monospacedSystemFont(ofSize: 11, weight: .regular))
        #expect(styled.string == "A\tB\n1\t2\n• One\n  • Two")
    }

    @MainActor @Test func aSelectionCrossesParagraphsAndCode() throws {
        let markdown = "# Notes\nRun **this** now:\n```sh\nls -l\n  pwd\n```\nDone."
        let code = OCPlatformFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let styled = OCMessageSelectionText.styled(markdown, verbatim: false, ink: .black, codeFont: code)
        #expect(styled.string == "Notes\nRun this now:\nls -l\n  pwd\nDone.")
        let command = (styled.string as NSString).range(of: "ls -l\n  pwd")
        var run = NSRange()
        let font = styled.attribute(.font, at: command.location, longestEffectiveRange: &run, in: command) as? OCPlatformFont
        #expect(font == code)
        #expect(run == command)
        // A background would hide what is selected.
        #expect(styled.attribute(.backgroundColor, at: command.location, effectiveRange: nil) == nil)
        let own = OCMessageSelectionText.styled(markdown, verbatim: true, ink: .black, codeFont: code)
        #expect(own.string == markdown)
    }

    @Test func linksOnlyOpenHTTPAndHTTPS() {
        let styled = OCTranscriptBlock.styled("[Public](https://example.invalid) [Local](file:///a) [Pair](unbound://pair)")
        #expect(String(styled.characters) == "Public Local Pair")
        #expect(styled.runs.compactMap(\.link?.scheme) == ["https"])
    }

    @Test @MainActor func settingsLinksAreTappableInChatOnly() throws {
        let text = "[General](unbound://settings/general) [Unknown](unbound://settings/no-such-page) [Pair](unbound://pair) [Web](https://example.invalid)"
        let document = OCTranscriptBlock.styled(text)
        #expect(String(document.characters) == "General Unknown Pair Web")
        #expect(document.runs.compactMap(\\.link?.absoluteString) == ["https://example.invalid"])
        let chat = OCReplyLayout.of(text, taskLinks: [], settingsLinks: true)
        let words = try #require(chat.pieces.first?.words)
        #expect(words.runs.compactMap(\\.link?.absoluteString) == [
            "unbound://settings/general", "unbound://settings/no-such-page", "https://example.invalid",
        ])
        let preview = OCReplyLayout.of(text, taskLinks: [])
        #expect(preview.pieces.first?.words?.runs.compactMap(\\.link?.absoluteString) == ["https://example.invalid"])
        let table = OCTranscriptTable(header: ["Setting"], sides: [.leading], rows: [[text]])
        #expect(table.styled().rows[0][0].words.runs.compactMap(\\.link?.absoluteString) == ["https://example.invalid"])
        #expect(table.styled(settingsLinks: true).rows[0][0].words.runs.compactMap(\\.link?.absoluteString).count == 3)
    }

    @Test func plainWebAddressesLinkWithoutChangingCodesOrMarkdownLabels() {
        let styled = OCTranscriptBlock.styled("Visit https://example.invalid/start?next=a_b, then enter `ZX-07_Q`.\n[Instructions](https://example.invalid/help)")
        #expect(String(styled.characters) == "Visit https://example.invalid/start?next=a_b, then enter ZX-07_Q.\nInstructions")
        #expect(styled.runs.compactMap(\.link?.absoluteString) == [
            "https://example.invalid/start?next=a_b", "https://example.invalid/help",
        ])
    }

    @Test func aBareArtifactReaderLinkUsesThePairedReaderWithoutLinkingCode() {
        let route = "/api/experimental/artifacts/art_fixture/view/"
        let styled = OCTranscriptBlock.styled("See \(route) or type `\(route)`.", files: true)
        #expect(String(styled.characters) == "See \(route) or type \(route).")
        #expect(styled.runs.compactMap(\.link?.absoluteString) == ["unbound-artifact://open" + route])
    }

    @Test func verbatimValuesKeepEveryCharacterAndDecisionLinksNeverGuessTheProject() {
        let value = "[prod](target) `ZX-07_Q` https://example.invalid/fixture"
        let literal = OCTranscriptLinks.literal(value)
        #expect(String(literal.characters) == value)
        #expect(literal.runs.compactMap(\.link?.absoluteString) == ["https://example.invalid/fixture"])
        let decision = OCTranscriptBlock.styled("[Artifact](/api/experimental/artifacts/art_fixture/view/) [File](docs/plan.md)",
                                                artifacts: true)
        #expect(decision.runs.compactMap(\.link?.absoluteString) == ["unbound-artifact://open/api/experimental/artifacts/art_fixture/view/"])
    }

    @Test func childLinksRequireNativeLaunchAndDirectParent() throws {
        let parent = "ses_parent"
        let children = try [
            OCSession(raw: ["id": "ses_real", "parentID": .string(parent)]),
            OCSession(raw: ["id": "ses_other", "parentID": "ses_elsewhere"]),
            OCSession(raw: ["id": "ses_manual", "parentID": .string(parent)]),
            OCSession(raw: ["id": "ses_resumed", "parentID": .string(parent)]),
        ]
        let early = try message("msg_first", parts: [
            launch(child: "ses_other"), launch(child: "ses_manual", executed: true),
            launch(child: "ses_resumed", input: ["sessionID": "ses_resumed"]),
        ])
        let later = try message("msg_second", parts: [launch(child: "ses_real"), launch(child: "ses_real")])
        let index = OCTranscriptChildIndex(messages: [early, later], children: children, parentID: parent)
        #expect(index[early.id].isEmpty)
        #expect(index[later.id].map(\.id) == ["ses_real"])
        #expect(index["msg_unknown"].isEmpty)
    }

    @Test func reopenedTaskLinksShowCachedOutcomesOffline() throws {
        let finished = try OCSession(raw: ["id": "done", "parentID": "root", "outcome": "succeeded"])
        let stopped = try OCSession(raw: ["id": "stopped", "parentID": "root", "outcome": "interrupted"])
        let done = OCTaskStatus(session: finished, active: false, hasDecision: false)
        let interrupted = OCTaskStatus(session: stopped, active: false, hasDecision: false)
        #expect(done.visibleInTranscript(connected: false) == .done)
        #expect(interrupted.visibleInTranscript(connected: false) == .stopped)
        #expect(OCTaskStatus.working.visibleInTranscript(connected: false) == nil)
        #expect(OCTaskStatus.needsYou.visibleInTranscript(connected: false) == nil)
    }

    @Test func simultaneousLaunchesAttachToTheLastPrecedingProse() throws {
        let first = try OCSession(raw: ["id": "ses_first", "parentID": "ses_root"])
        let second = try OCSession(raw: ["id": "ses_second", "parentID": "ses_root"])
        let request = try OCMessage(raw: ["id": "msg_request", "type": "user", "text": "Check both sources."])
        let announcement = try message("msg_announcement", parts: [
            ["type": "text", "text": "I’ll check the sources."],
            ["type": "text", "text": "I’ll ask two agents to review them."],
            ["type": "text", "text": " \n "],
        ])
        let work = try message("msg_work", parts: [
            launch(child: first.id, status: "running"),
            launch(child: second.id, status: "running"),
            ["type": "text", "text": "Both agents are working."],
        ])
        let index = OCTranscriptChildIndex(messages: [request, announcement, work],
                                           children: [second, first], parentID: "ses_root")
        let anchor = announcement.parts[1].id
        #expect(index[anchor] == [first, second])
        for id in [request.id, announcement.id, announcement.parts[0].id, announcement.parts[2].id,
                   work.id, work.parts[2].id] {
            #expect(index[id].isEmpty)
        }
    }

    @Test func theFirstTaskLinkRedrawsItsMessage() throws {
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_root"])
        let request = try OCMessage(raw: ["id": "msg_request", "type": "user", "text": "Check the source."])
        let work = try message("msg_work", parts: [
            ["type": "text", "text": "I’ll ask an agent."], launch(child: child.id, status: "running"),
        ])
        let before = OCTranscriptChildIndex(messages: [request, work], children: [], parentID: "ses_root")
        let after = OCTranscriptChildIndex(messages: [request, work], children: [child], parentID: "ses_root")
        #expect(after[work.parts[0].id] == [child])
        #expect(!before.matches(after, for: work) && !after.matches(before, for: work))
        #expect(before.matches(after, for: request) && after.matches(after, for: work))
    }

    @Test func shorteningTheChatMidTurnKeepsTaskLinks() throws {
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_root"])
        let request = try OCMessage(raw: ["id": "msg_request", "type": "user", "text": "Check the source."])
        let compaction = try OCMessage(raw: ["id": "msg_compaction", "type": "compaction", "status": "completed"])
        let work = try message("msg_work", parts: [launch(child: child.id)])
        let report = try OCMessage(raw: ["id": "msg_report", "type": "synthetic",
                                        "metadata": ["source": "subagent", "childID": .string(child.id)]])
        let reply = try message("msg_reply", parts: [["type": "text", "text": "The source checks out."]])
        let index = OCTranscriptChildIndex(messages: [request, compaction, work, report, compaction, reply],
                                           children: [child], parentID: "ses_root")
        #expect(index[request.id] == [child])
        #expect(index[work.id].isEmpty)
        #expect(index.tasks(for: reply.parts[0].id) == [child])
    }

    @Test func completionKeepsOneLaunchCaptionAndLinksTheReportToItsReply() throws {
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_root"])
        let request = try OCMessage(raw: ["id": "msg_request", "type": "user", "text": "Check the source."])
        let announcement: OCValue = ["type": "text", "text": "I’ll ask an agent to check it."]
        let running = try message("msg_work", parts: [announcement, launch(child: child.id, status: "running")])
        let completed = try message("msg_work", parts: [announcement, launch(child: child.id)])
        let repeated = try message("msg_repeat", parts: [launch(child: child.id)])
        let report = try OCMessage(raw: ["id": "msg_report", "type": "synthetic",
                                        "metadata": ["source": "subagent", "childID": .string(child.id)]])
        let reply = try message("msg_reply", parts: [["type": "text", "text": "The source checks out."]])

        let before = OCTranscriptChildIndex(messages: [request, running], children: [child], parentID: "ses_root")
        let after = OCTranscriptChildIndex(messages: [request, completed, repeated, report, reply],
                                           children: [child], parentID: "ses_root")
        let anchor = running.parts[0].id
        #expect(before[anchor] == [child])
        #expect(before.linkedParts.isEmpty)
        #expect(after[anchor] == [child])
        #expect(after[repeated.id].isEmpty)
        #expect(after[reply.parts[0].id].isEmpty)
        #expect(after.receipts[anchor]?[child.id]?.status == "completed")
        #expect(after.linkedParts == [completed.parts[1].id])
        #expect(after.report(report.id) == child)
        #expect(after.tasks(for: anchor) == [child] && after.tasks(for: reply.parts[0].id) == [child])
    }

    @Test @MainActor func workingDotsLiftWithinBoundsAndPeakInOrder() throws {
        let times = (-120...120).map { Double($0) / 100 }
        var peakTimes: [Double] = []
        for index in 0..<4 {
            let samples = times.map { (time: $0, lift: OCWorkingDots.lift(index: index, time: $0)) }
            #expect(samples.allSatisfy { (0...1).contains($0.lift) })
            #expect(samples.contains { $0.lift == 0 })
            let peak = try #require(samples.filter { $0.time >= 0 }.max { $0.lift < $1.lift })
            #expect(peak.lift > 0.9)
            peakTimes.append(peak.time)
        }
        #expect(zip(peakTimes, peakTimes.dropFirst()).allSatisfy { $0.0 < $0.1 })
    }

    @Test func launchesStayWithTheRequestAndReportsKeepTheirOwnNativeIdentities() throws {
        let child = try OCSession(raw: ["id":"ses_a", "title":"Review launch", "parentID":"ses_root"])
        let other = try OCSession(raw: ["id":"ses_b", "title":"Review launch", "parentID":"ses_root"])
        let request = try OCMessage(raw: ["id":"msg_request", "type":"user", "text":"Review this."])
        let launched = try message("msg_work", parts: [
            ["type": "text", "text": " \n "],
            launch(child: child.id), launch(child: child.id),
        ])
        func notice(_ id: String, task: OCSession) throws -> OCMessage {
            try OCMessage(raw: ["type":"synthetic", "id":.string(id), "description":"Review launch",
                                "metadata":["source":"subagent", "childID":.string(task.id), "state":"completed"]])
        }
        let first = try notice("msg_one", task:other)
        let again = try notice("msg_two", task:other)
        let noText = try message("msg_status", parts:[])
        let later = try message("msg_auto", parts:[launch(child:other.id)])
        let rows = OCTranscriptChildIndex(messages:[request, launched, first, noText, again, later],
                                          children:[child, other], parentID:"ses_root")
        #expect(rows[request.id] == [child])
        #expect(rows[launched.id].isEmpty)
        #expect(rows[launched.parts[0].id].isEmpty)
        #expect(rows.report(first.id) == other && rows.report(again.id) == other)
        #expect(rows[later.id] == [other])
        let answer = try message("msg_reply",parts:[["type":"text","text":"Reviewed."]])
        let multiple = OCTranscriptChildIndex(messages:[first,again,answer], children:[other], parentID:"ses_root")
        #expect(multiple.tasks(for: answer.parts[0].id) == [other])
        let followUp = try message("msg_resume", parts:[launch(child:child.id, input:["sessionID":.string(child.id)])])
        let directed = OCTranscriptChildIndex(messages:[request,followUp], children:[child], parentID:"ses_root")
        #expect(directed[request.id] == [child])
        #expect(directed.receipts[request.id]?[child.id]?.name == "subagent")
    }

    @Test func launchesRejectMalformedOrMismatchedSessionIDs() throws {
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_root"])
        let request = try OCMessage(raw: ["id": "msg_request", "type": "user", "text": "Check the source."])
        for id: OCValue in [.null, "", 42, "ses_other"] {
            let work = try message("msg_work", parts: [launch(child: child.id, input: ["sessionID": id])])
            let index = OCTranscriptChildIndex(messages: [request, work], children: [child], parentID: "ses_root")
            #expect(index[request.id].isEmpty, "Unexpected task link for \(id)")
            #expect(index.linkedParts.isEmpty)
        }
    }

    @Test func aReplyCarriesTheTaskThatReportedBeforeIt() throws {
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_root"])
        let report = try OCMessage(raw: ["id": "msg_report", "type": "synthetic",
                                        "metadata": ["source": "subagent", "childID": .string(child.id)]])
        let text: OCValue = ["type": "text", "text": "Reviewed."]
        let blank: OCValue = ["type": "text", "text": " \n "]
        let reasoning: OCValue = ["type": "reasoning", "text": "Checking the results."]
        let runningTool = launch(child: child.id, status: "running")
        let completedTool = launch(child: child.id)
        var toolWithFile = completedTool
        var state = toolWithFile["state"]
        state["content"] = [["type": "file", "mime": "text/plain"]]
        toolWithFile["state"] = state

        let cases: [[OCValue]] = [
            [], [blank, ["type": "reasoning", "text": ""]], [completedTool], [reasoning], [runningTool], [toolWithFile],
        ]
        let separate = try message("msg_wait", parts: [reasoning])
        let reply = try message("msg_after_wait", parts: [text])
        let joined = OCTranscriptChildIndex(messages: [report, separate, reply], children: [child], parentID: "ses_root")
        #expect(joined.tasks(for: reply.parts[0].id) == [child])
        for leading in cases {
            let answer = try message("msg_reply", parts: leading + [text])
            let index = OCTranscriptChildIndex(messages: [report, answer], children: [child], parentID: "ses_root")
            #expect(index.report(report.id) == child)
            #expect(index.tasks(for: try #require(answer.parts.last).id) == [child], "Leading parts: \(leading)")
        }
    }

    @Test func neverInfersAReportFromTheTitleOrTextOfAReply() throws {
        let child = try OCSession(raw: ["id":"ses_a", "parentID":"ses_root"])
        let removed = try OCSession(raw: ["id":"ses_gone", "parentID":"ses_root","time":["archived":1]])
        let foreign = try OCSession(raw: ["id":"ses_b", "parentID":"ses_other"])
        let text: OCValue = "<background-result kind=\"subagent\" sessionID=\"ses_a\">"
        let fake: [OCValue] = [
            ["id":"a","type":"synthetic","text":text],
            ["id":"b","type":"synthetic","metadata":["source":"job","childID":"ses_a"]],
            ["id":"c","type":"synthetic","metadata":["source":"subagent","childID":"ses_gone"]],
            ["id":"d","type":"synthetic","metadata":["source":"subagent","childID":"ses_b"]],
            ["id":"e","type":"user","text":text,"metadata":["source":"subagent","childID":"ses_a"]]
        ]
        let messages = try fake.map(OCMessage.init(raw:))
        let index = OCTranscriptChildIndex(messages:messages, children:[child, removed, foreign], parentID:"ses_root")
        #expect(messages.allSatisfy { index.report($0.id) == nil && index[$0.id].isEmpty })
    }

    @Test func aNativeReportLinksOnlyTheAdjacentAssistantProse() throws {
        let child = try OCSession(raw: ["id": "ses_child", "title": "File note in L&D", "parentID": "ses_root"])
        let report = try OCMessage(raw: ["id": "msg_report", "type": "synthetic",
                                        "metadata": ["source": "subagent", "childID": .string(child.id), "state": "completed"]])
        let quote = "> File note in L&D is the example.\nFile note in L&D is quoted too."
        let prose = "The `File note in L&D` command ran through **File note in L&D**."
        let reply = try message("msg_answer", parts: [
            ["type": "text", "text": .string(quote)], ["type": "text", "text": .string(prose)],
        ])
        let index = OCTranscriptChildIndex(messages: [report, reply], children: [child], parentID: "ses_root")
        let links = index.replyLinks(for: reply.parts[1].id)
        #expect(index.replyLinks(for: reply.parts[0].id).isEmpty)
        #expect(links.map(\.child.id) == [child.id])
        let rich = try #require(OCTranscriptBlock.linkedProse(OCTranscriptBlock.parse(prose), taskLinks: links)[0])
        let linked = rich.runs.filter { $0.link != nil }
        #expect(linked.count == 1)
        #expect(linked.map { String(rich[$0.range].characters) } == ["File note in L&D"])
        #expect(rich.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true && $0.link == nil })

        let unrelated = try OCMessage(raw: ["id": "msg_user", "type": "user", "text": "Thanks."])
        let separate = OCTranscriptChildIndex(messages: [report, unrelated, reply], children: [child], parentID: "ses_root")
        #expect(separate.tasks(for: reply.parts[0].id).isEmpty)
        #expect(separate.replyLinks(for: reply.parts[1].id).isEmpty)
    }

    @Test func ambiguousNativeTitlesKeepTheSeparateReceipts() throws {
        let children = try ["ses_one", "ses_two"].map { id in
            try OCSession(raw: ["id": .string(id), "title": "Review notes", "parentID": "ses_root"])
        }
        let reports = try children.map { child in
            try OCMessage(raw: ["id": .string("msg_" + child.id), "type": "synthetic",
                                "metadata": ["source": "subagent", "childID": .string(child.id), "state": "completed"]])
        }
        let reply = try message("msg_reply", parts: [["type": "text", "text": "Review notes finished."]])
        let index = OCTranscriptChildIndex(messages: reports + [reply], children: children, parentID: "ses_root")
        #expect(index.replyLinks(for: reply.parts[0].id).isEmpty)
        #expect(index.tasks(for: reply.parts[0].id) == children)
    }

    @Test func anOfferedActionDoesNotRemoveTheTaskChipOrLaunchReceiptAtItsAnchor() throws {
        let child = try OCSession(raw: ["id": "ses_signing", "title": "Signing", "parentID": "ses_root"])
        let action = #"<quick_action kind="task" label="Verify the certificate">Inspect the replacement certificate.</quick_action>"#
        let answer = try OCMessage(raw: ["id": "msg_answer", "type": "assistant", "finish": "stop", "content": [
            ["type": "text", "text": .string("The certificate has expired.\n" + action)],
            launch(child: child.id),
            ["type": "text", "text": .string("Upload the replacement certificate.\n" + action)],
        ]])
        let next = try message("msg_next", parts: [["type": "text", "text": "A different answer."]])
        let rows = [answer, next]
        let links = OCTranscriptChildIndex(messages: rows, children: [child], parentID: "ses_root")
        let shown = OCConversationRows.visible(rows, links: links)
        #expect(OCReplyFollowUps.offer(in: answer, requiringTask: true) != nil)
        let parts = answer.parts.map { links.assistantPart($0, in: answer) }
        #expect(shown.map(\.id) == [answer.id, next.id])
        #expect(parts[0].words == "The certificate has expired.")
        #expect(parts[0].tasks.map(\.id) == [child.id])
        #expect(parts[0].receipt?.name == "subagent")
        #expect(parts[0].receipt?.status == "completed")
        #expect(parts[2].words == "Upload the replacement certificate.")
        let remainingTasksAreEmpty = parts.dropFirst().allSatisfy(\.tasks.isEmpty)
        #expect(remainingTasksAreEmpty)
        #expect(!links.showsTasks(for: next))
    }

    @Test func tasksWaitForTheNextReplyThatSaysSomething() throws {
        let children = try ["a", "b", "c"].map { try OCSession(raw: ["id": .string($0), "title": .string("Task " + $0), "parentID": "root"]) }
        func report(_ child: String, _ state: String = "completed", id: String? = nil) throws -> OCMessage {
            try OCMessage(raw: ["id": .string(id ?? "msg_report_" + child), "type": "synthetic",
                                "metadata": ["source": "subagent", "childID": .string(child), "state": .string(state)]])
        }
        func reply(_ id: String, _ text: String) throws -> OCMessage {
            try OCMessage(raw: ["id": .string(id), "type": "assistant", "finish": "stop", "content": [["type": "text", "text": .string(text)]]])
        }
        let request = try OCMessage(raw: ["id": "msg_user", "type": "user", "text": "How far are we?"])
        let quiet = try reply("msg_quiet", "<quiet>Two checks are in.</quiet>")
        let empty = try reply("msg_empty", "<tool-call-note></tool-call-note>")
        let summary = try reply("msg_summary", "The first two checks passed.")
        let rows = try [report("a"), empty, quiet, report("b"), summary, report("c", "error")]
        let index = OCTranscriptChildIndex(messages: rows, children: children, parentID: "root")
        #expect(index.tasks(for: summary.parts[0].id).map(\.id) == ["a", "b"])
        #expect(index.tasks(for: quiet.parts[0].id).isEmpty)
        #expect(index.tasks(for: empty.parts[0].id).isEmpty)
        #expect(index.failure("msg_report_c") == .init(task: children[2], stopped: false))
        // Only the reply and the task that failed are left in the conversation.
        #expect(OCConversationRows.visible(rows, links: index).map(\.id) == ["msg_summary", "msg_report_c"])

        // The task got there in the end, so its earlier line goes.
        let again = try OCTranscriptChildIndex(messages: rows + [report("c", id: "msg_later")], children: children, parentID: "root")
        #expect(again.failure("msg_report_c") == nil)

        // An answer to the owner isn't about what came in before they asked.
        let asked = try OCTranscriptChildIndex(messages: [report("a"), request, summary], children: children, parentID: "root")
        #expect(asked.tasks(for: summary.parts[0].id).isEmpty)
    }

    private func launch(child: String, input: OCValue = [:], executed: Bool = false,
                        status: String = "completed") -> OCValue {
        ["type": "tool", "name": "subagent", "id":"tool_task", "executed": .bool(executed),
         "state": ["input": input, "metadata": ["sessionID": .string(child)], "status": .string(status)]]
    }

    private func message(_ id: String, parts: [OCValue]) throws -> OCMessage {
        try OCMessage(raw: ["id": .string(id), "type": "assistant", "content": .array(parts)])
    }
}
