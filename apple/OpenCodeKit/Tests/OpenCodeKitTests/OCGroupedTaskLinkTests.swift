import Foundation
import Testing
@testable import OpenCodeKit

struct OCGroupedTaskLinkTests {
    private let movement = "<still-running>\nOther workers are still running.\n</still-running>"

    @Test func nativeMovementNoteLinksOnlyAnExactWorkingTitleInItsSettledReply() throws {
        let task = try child("work", "Run tests")
        let running = try note(items: [item("working", "work", "Run tests")], source: "unbound-movement", text: movement)
        let reply = try assistant("msg_work", "## Still working\n- Run tests: Two devices remain.")
        let links = rendered(try text(reply), index: index([running, reply], [task]), reply: reply)
        #expect(links.map(\.title) == ["Run tests"])
        #expect(links.map(\.childID) == ["ses_work"])

        let draft = try assistant("msg_streaming", "## Still working\n- Run tests: Two devices remain.", finish: .null)
        let draftPart = try #require(draft.parts.first)
        #expect(index([running, draft], [task]).replyLinks(for: draftPart.id).isEmpty)

        let owner = try OCMessage(raw: ["id": "msg_owner", "type": "user", "text": "Is it done?"])
        let part = try #require(reply.parts.first)
        #expect(index([running, owner, reply], [task]).replyLinks(for: part.id).isEmpty)
        let duplicate = try child("duplicate", "Run tests")
        #expect(index([running, reply], [task, duplicate]).replyLinks(for: part.id).isEmpty)
        let foreign = try child("work", "Run tests", parent: "ses_other")
        #expect(index([running, reply], [foreign]).replyLinks(for: part.id).isEmpty)
    }

    @Test func movementSourceCannotAuthorizeOtherSectionsOrUnframedNotes() throws {
        let task = try child("work", "Run tests")
        let running = item("working", "work", "Run tests")
        let wrongType = try note(items: [running], source: "unbound-movement", type: "user", text: movement)
        let spoof = try note(items: [running], source: "unbound-movement", text: "Other workers are still running.")
        let truncated = try note(items: [running], source: "unbound-movement", text: "<still-running>\nOther workers are still running.")
        let unsupported = try note(items: [running], source: "unbound-movement", version: 2, text: movement)
        let working = try assistant("msg_work", "## Still working\n- Run tests: Two devices remain.")
        let workingPart = try #require(working.parts.first)
        for row in [wrongType, spoof, truncated, unsupported] {
            #expect(index([row, working], [task]).replyLinks(for: workingPart.id).isEmpty)
        }

        for (section, heading) in [("done", "Done"), ("needs", "Needs you")] {
            let badItem = item(section, "work", "Run tests")
            let notes = try [
                note(items: [badItem], source: "unbound-movement", text: movement),
                note(items: [running, item(section, "other", "Check usage")], source: "unbound-movement", text: movement),
            ]
            let reply = try assistant("msg_wrong_section", "## \(heading)\n- Run tests: Two devices remain.")
            let part = try #require(reply.parts.first)
            #expect(index([notes[0], reply], [task]).replyLinks(for: part.id).isEmpty)
            let other = try child("other", "Check usage")
            #expect(index([notes[1], working], [task, other]).replyLinks(for: workingPart.id).isEmpty)
        }
    }

    @Test func groupedUpdateLinksOnlyTheTitleAtTheStartOfEachItem() throws {
        let tasks = try [child("ask", "Review access"), child("done", "Check usage"), child("work", "Run tests")]
        let update = try note(items: [item("needs", "ask", "Review access"), item("done", "done", "Check usage"),
                                      item("working", "work", "Run tests")], source: "unbound-updates")
        let reply = try assistant("msg_update", """
        Check usage was the focus today.

        ### Needs you
        - **Review access**: The existing card is open.
        ### Done
        - Check usage: The amounts match.
        ### Still working
        - Run tests: Two devices remain.
        """)
        let links = rendered(try text(reply), index: index([update, reply], tasks), reply: reply)
        #expect(links.map(\.title) == ["Review access", "Check usage", "Run tests"])
        #expect(links.map(\.childID) == ["ses_ask", "ses_done", "ses_work"])
    }

    @Test func aLaterWrapUpCanLinkAnEarlierCompletionAfterARename() throws {
        let task = try child("done", "Review spending")
        let native = try OCMessage(raw: ["id": "msg_finished", "type": "synthetic", "description": "Check usage",
                                        "metadata": ["source": "subagent", "childID": "ses_done", "state": "completed"]])
        let first = try assistant("msg_first", "The totals match.")
        let wrap = try note(items: [item("done", "done", "Check usage")])
        let reply = try assistant("msg_wrapup", "## Done\n- Check usage: Verified in the first report.")
        let links = rendered(try text(reply), index: index([native, first, wrap, reply], [task]), reply: reply)
        #expect(links.map(\.title) == ["Check usage"])
        #expect(links.map(\.childID) == ["ses_done"])
    }

    @Test func plainHeadingsStillLinkAfterTheNativeResultAndUnannotatedWaitingNote() throws {
        let task = try child("done", "Check usage")
        let wrap = try note(items: [item("done", "done", "Check usage")])
        let waiting = try OCMessage(raw: ["id": "msg_waiting", "type": "synthetic", "metadata": ["source": "unbound-updates"],
                                         "text": "<task-updates>\nStill waiting for the owner:\n- Review access\n</task-updates>"])
        let result = try OCMessage(raw: ["id": "msg_finished", "type": "synthetic", "description": "Check usage",
                                        "metadata": ["source": "subagent", "childID": "ses_done", "state": "completed"]])
        let reply = try assistant("msg_summary", "Done\nCheck usage: Compare [the report](https://example.com) at 10:30.")
        let links = rendered(try text(reply), index: index([wrap, waiting, result, reply], [task]), reply: reply)
        #expect(links.map(\.title) == ["Check usage"])
        #expect(links.map(\.childID) == ["ses_done"])
    }

    @Test func anotherNoteCannotBorrowTheSameReplyAndColonPrefixesDoNotGuess() throws {
        let one = try child("one", "Review")
        let two = try child("two", "Review: iOS")
        let wrap = try note(items: [item("done", "one", "Review")])
        let next = try note(items: [item("done", "two", "Review: iOS")], source: "unbound-updates", id: "msg_next")
        let reply = try assistant("msg_answer", "## Done\n- Review: iOS: Verified.")
        let part = try #require(reply.parts.first)
        #expect(index([wrap, next, reply], [one, two]).replyLinks(for: part.id).isEmpty)
        #expect(index([wrap, reply], [one, two]).replyLinks(for: part.id).isEmpty)
        #expect(index([next, reply], [one, two]).replyLinks(for: part.id).isEmpty)
    }

    @Test func invalidOrStaleNotesNeverFindALaterMatchingReply() throws {
        let task = try child("done", "Check usage")
        let items = [item("done", "done", "Check usage")]
        let wrap = try note(items: items)
        let owner = try OCMessage(raw: ["id": "msg_owner", "type": "user", "text": "Tell me what is done."])
        let idle = try OCMessage(raw: ["id": "msg_idle", "type": "idle"])
        let otherNote = try OCMessage(raw: ["id": "msg_other", "type": "synthetic", "metadata": ["source": "unbound-updates"],
                                           "text": "<task-updates>\nA different update\n</task-updates>"])
        let anotherReply = try assistant("msg_first", "I have a different update.")
        let noLinks: [[OCMessage]] = try [
            [note(items: items, source: "subagent")],
            [note(items: items, version: 2)],
            [note(items: items, type: "user")],
            [wrap, owner], [wrap, idle], [wrap, anotherReply], [wrap, otherNote],
        ]
        let reply = try assistant("msg_answer", "## Done\n- Check usage: Verified.")
        let part = try #require(reply.parts.first)
        for rows in noLinks {
            #expect(index(rows + [reply], [task]).replyLinks(for: part.id).isEmpty)
        }
        let stale = try assistant("msg_stale", "## Done\n- Check usage: Verified.", created: 900)
        let stalePart = try #require(stale.parts.first)
        #expect(index([wrap, stale], [task]).replyLinks(for: stalePart.id).isEmpty)
        #expect(index([wrap, owner], [task]).replyLinks(for: owner.id).isEmpty)
    }

    @Test func duplicateTitlesRepeatedLinesAndUnverifiedChildrenStayPlain() throws {
        let done = try child("done", "Check usage")
        let duplicate = try child("other", "Check usage")
        let archived = try child("gone", "Check alerts", time: ["archived": 2])
        let future = try child("future", "Check quotas", time: ["created": 2000])
        let foreign = try child("foreign", "Check files", parent: "ses_foreign")
        let moved = try child("moved", "Check metrics", project: "project_other")
        let extra = try child("known", "Check logs")
        let tasks = [done, duplicate, archived, future, foreign, moved, extra]
        let wrap = try note(items: [item("done", "done", "Check usage"), item("done", "gone", "Check alerts"),
                                    item("done", "foreign", "Check files"), item("done", "missing", "Check cache"),
                                    item("done", "future", "Check quotas"), item("done", "moved", "Check metrics"),
                                    item("done", "known", "Check logs")])
        let reply = try assistant("msg_answer", """
        ## Done
        - Check usage: Verified.
        - Check alerts: Verified.
        - Check files: Verified.
        - Check cache: Verified.
        - Check quotas: Verified.
        - Check metrics: Verified.
        - Check logs: Verified.
        - Check logs: The same label again.
        """)
        let part = try #require(reply.parts.first)
        #expect(index([wrap, reply], tasks).replyLinks(for: part.id).isEmpty)
    }

    @Test func earlierNativeTitlesAndDuplicateEntriesMakeTheMatchAmbiguous() throws {
        let tasks = try [child("done", "Check usage"), child("other", "Review spending"), child("work", "Run tests")]
        let earlier = try OCMessage(raw: ["id": "msg_early", "type": "synthetic", "description": "Check usage",
                                          "metadata": ["source": "subagent", "childID": "ses_other", "state": "completed"]])
        let run = item("working", "work", "Run tests")
        let wrap = try note(items: [item("done", "done", "Check usage"), run, run])
        let reply = try assistant("msg_answer", "## Done\n- Check usage: Verified.\n## Still working\n- Run tests: Running.")
        let part = try #require(reply.parts.first)
        #expect(index([earlier, wrap, reply], tasks).replyLinks(for: part.id).isEmpty)
    }

    @Test func theTitleMustBeExactInTheRightSectionAndOutsideMarkdownLinksOrCode() throws {
        let task = try child("done", "Check usage")
        let wrap = try note(items: [item("done", "done", "Check usage")])
        let cases = [
            "## Still working\n- Check usage: Verified.",
            "## Done\n- We finished Check usage: Verified.",
            "## Done\n- Check usage report: Verified.",
            "## Done\n- check usage: Verified.",
            "## Done\n- `Check usage`: Verified.",
            "## Done\n- [Check usage](https://example.com): Verified.",
            "## Done\n> Check usage: Verified.",
            "## Done\n```\nCheck usage: Verified.\n```",
        ]
        for words in cases {
            let reply = try assistant("msg_answer", words)
            let part = try #require(reply.parts.first)
            #expect(index([wrap, reply], [task]).replyLinks(for: part.id).isEmpty, Comment(rawValue: words))
        }
    }

    private func index(_ messages: [OCMessage], _ children: [OCSession]) -> OCTranscriptChildIndex {
        .init(messages: messages, children: children, parentID: "ses_root", projectID: "project_here")
    }

    private func child(_ id: String, _ title: String, parent: String = "ses_root", project: String = "project_here",
                       time: OCValue = ["created": 500]) throws -> OCSession {
        try OCSession(raw: ["id": .string("ses_" + id), "title": .string(title), "parentID": .string(parent),
                            "projectID": .string(project), "time": time])
    }

    private func note(items: [OCValue], source: String = "unbound-wrap-up", version: Int = 1,
                      type: String = "synthetic", id: String = "msg_note", text: String = "Summarize these tasks.") throws -> OCMessage {
        try OCMessage(raw: ["id": .string(id), "type": .string(type), "time": ["created": 1000], "text": .string(text),
                            "metadata": ["source": .string(source),
                                         "unbound.taskLinks": ["version": .number(Decimal(version)), "items": .array(items)]]])
    }

    private func item(_ section: String, _ id: String, _ title: String) -> OCValue {
        ["section": .string(section), "childID": .string("ses_" + id), "titleAtReport": .string(title)]
    }

    private func assistant(_ id: String, _ text: String, created: Int = 1100, finish: OCValue = "stop") throws -> OCMessage {
        try OCMessage(raw: ["id": .string(id), "type": "assistant", "finish": finish, "time": ["created": .number(Decimal(created))],
                            "content": [["type": "text", "text": .string(text)]]])
    }

    private func text(_ reply: OCMessage) throws -> String { try #require(reply.parts.first?.text) }

    private func rendered(_ text: String, index: OCTranscriptChildIndex, reply: OCMessage) -> [(title: String, childID: String)] {
        guard let part = reply.parts.first else { return [] }
        let links = index.replyLinks(for: part.id)
        let layout = OCReplyLayout(text, taskLinks: links)
        return layout.pieces.flatMap { piece -> [(title: String, childID: String)] in
            guard let words = piece.words else { return [] }
            return words.runs.compactMap { run in
                guard let url = run.link, let link = links.first(where: { $0.url == url }) else { return nil }
                return (String(words[run.range].characters), link.child.id)
            }
        }
    }
}
