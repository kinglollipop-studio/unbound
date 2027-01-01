import Foundation
import Testing
@testable import OpenCodeKit

@MainActor
struct OCWatchTranscriptTests {
    private func message(_ id: String, _ type: String, _ content: OCValue = [:]) throws -> OCMessage {
        var raw = content
        raw["id"] = .string(id)
        raw["type"] = .string(type)
        return try OCMessage(raw: raw)
    }

    private func say(_ id: String, _ text: String..., finish: String? = "stop") throws -> OCMessage {
        try message(id, "assistant", ["finish": finish.map(OCValue.string) ?? .null,
            "content": .array(text.map { ["type": "text", "text": .string($0)] })])
    }

    /// What the previous Watch app rendered: join raw assistant text, then
    /// count lines. Keep it here only to prove the regression in one test build.
    private func legacyLines(_ rows: [OCMessage]) -> [String] {
        Array(rows.compactMap { row -> String? in
            let text: String?
            switch row.type {
            case "user": text = row.ownText
            case "assistant":
                text = row.parts.compactMap { $0.type == "text" ? $0.text : nil }.joined(separator: "\n\n")
            default: return nil
            }
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }.suffix(8))
    }

    private func openHistory(fetch: (String?) async throws -> OCHistoryPage) async throws -> WatchTranscript {
        var transcript = WatchTranscript(rows: [])
        try await WatchHistory().read(fetch: fetch) { transcript = $0 }
        return transcript
    }

    @Test func watchLinesUseTheSameMarkupAsTheConversation() throws {
        let action = #"<quick_action label="Open the map">Open the map</quick_action>"#
        let owner = try message("owner", "user", ["text": "<quiet>I typed this.</quiet>"])
        let quiet = try say("quiet", "<quiet>No update.</quiet>")
        let split = try say("split", "<qui", "et>Still quiet.</quiet>")
        let empty = try say("empty", "<receipt></receipt>")
        let streamed = try say("streamed", "<qui", finish: nil)
        let answered = try say("answer", "The train leaves at six.\n\n" + action)
        let noButtonBubble = try say("button", action)
        let literal = try say("literal", "Use `<quiet>example</quiet>` as an example.")
        let rows = [owner, quiet, split, empty, streamed, answered, noButtonBubble, literal]
        #expect(legacyLines(rows).contains("<quiet>No update.</quiet>"))
        #expect(legacyLines(rows).contains(action))
        #expect(rows.compactMap(WatchLine.init).map(\.text) ==
            ["<quiet>I typed this.</quiet>", "The train leaves at six.", "Use `<quiet>example</quiet>` as an example."])
    }

    @Test func voiceNeverReturnsAQuietOrInternalReply() throws {
        let action = #"<quick_action label="Try the next one">Try the next one</quick_action>"#
        let rows = try [
            message("owner", "user", ["text": "Is it ready?"]),
            message("report", "synthetic", ["text": "Worker receipt.", "metadata": ["source": "subagent", "childID": "worker"]]),
            message("handoff", "user", ["text": "Send your notes.", "metadata": ["sessionOrigin": ["sessionID": "worker"]]]),
            say("answer", "Your sample is ready.\n\n" + action),
            say("quiet", "<quiet>No update.</quiet>"),
            message("idle", "idle", ["outcome": "succeeded"]),
        ]
        #expect(WatchTurn.answer(to: "owner", in: WatchTranscript(rows: rows)) == "Your sample is ready.")
    }

    @Test func onlyOwnerFacingWordsOfAQuietEndingReachTheWatch() throws {
        let handoff = try message("receipt", "user", ["text": "An inventory check.",
            "metadata": ["sessionOrigin": ["sessionID": "ses_inventory"]]])
        let owner = try message("owner", "user", ["text": "Where is the key?"])
        let answer = try say("answer", "The spare key is in the blue drawer.", "\n", "<qui", "et>No update.</quiet>")
        let streaming = try say("answer", "The spare key is in the blue drawer.", "\n", "<qui", finish: nil)
        let end = try message("idle", "idle", ["outcome": "succeeded"])
        #expect(WatchTranscript(rows: [handoff, answer, end]).lines.isEmpty)
        let steered = WatchTranscript(rows: [handoff, owner, answer, end])
        #expect(WatchTurn.answer(to: owner.id, in: steered) == "The spare key is in the blue drawer.")
        let masked = WatchTranscript(rows: [handoff, owner, answer, end], removedIDs: [owner.id])
        #expect(masked.lines.map(\.id) == [answer.id])
        #expect(WatchTranscript(rows: [owner, streaming]).lines.last?.text == "The spare key is in the blue drawer.")
    }

    @Test func reopeningOldWatchLinesDoesNotExposeQuietControlText() throws {
        let control = "<quiet>No update.</quiet>"
        let overlap = try message("overlap", "user", ["text": "Fresh message"])
        let cached = [
            WatchLine(id: "mine", mine: true, text: control),
            WatchLine(id: "assistant", mine: false, text: "The spare key is in the blue drawer.\n\n" + control),
            WatchLine(id: "example", mine: false, text: "`" + control + "`"),
            WatchLine(id: "removed", mine: false, text: "Deleted text"),
            WatchLine(id: overlap.id, mine: true, text: "Stale message"),
        ]
        let transcript = WatchTranscript(rows: [overlap], hasEarlier: true, removedIDs: ["removed"])
        #expect(transcript.lines(over: cached, visibilityConfirmed: true).map(\.text) ==
                [control, "The spare key is in the blue drawer.", "`" + control + "`", "Fresh message"])
        #expect(transcript.lines(over: cached, visibilityConfirmed: false).map(\.text) == ["Fresh message"])
    }

    @Test func reopeningWatchHistoryKeepsAnAlreadyVisibleQuietExample() throws {
        let example = "<quiet>No update.</quiet>"
        let explanation = " is how the tag is written."
        let reply = try say("answer", example, explanation)
        let answer = try #require(WatchLine(reply))
        let overlap = try message("overlap", "user", ["text": "Fresh message"])
        let chat = try OCSession(raw: ["id": "chat", "location": ["directory": "/fixture"]])
        var snapshot = OCWatchSnapshot()
        snapshot.save(lines: [answer, try #require(WatchLine(overlap))], in: chat)
        let bytes = try snapshot.encoded(upTo: 16_384)
        let encoded = try #require(bytes)
        let saved = try JSONDecoder().decode(OCWatchSnapshot.self, from: encoded)
        let transcript = WatchTranscript(rows: [overlap], hasEarlier: true)
        #expect(transcript.lines(over: saved.lines(in: chat), visibilityConfirmed: true).map(\.text) ==
                [example + "\n\n" + explanation, "Fresh message"])
    }

    @Test func theWatchShowsNoDisclosureButKeepsItsOwnerFacingAnswer() throws {
        let owner = try message("owner", "user", ["text": "When does the train leave?"])
        let handoff = try message("incoming", "user", [
            "text": "Private routing note.", "metadata": ["unbound.from": ["kind": "agent", "sessionID": "ses_worker"]],
        ])
        let check = try message("check", "user", ["text": "Private check.", "metadata": ["source": "unbound-check"]])
        let note = try message("note", "assistant", ["finish": "tool-calls", "content": [
            ["type": "text", "text": "I'll check the worker's note."],
            ["type": "tool", "name": "read", "id": "read", "state": ["status": "completed"]],
        ]])
        let background = try message("report", "synthetic", [
            "text": "Internal result.", "metadata": ["source": "subagent", "childID": "ses_worker"],
        ])
        let status = try message("status", "system", ["text": "System status."])
        let idle = try message("idle", "idle", ["outcome": "succeeded"])
        let quiet = try say("quiet", "<quiet>No update.</quiet>")
        let fresh = try say("fresh", "The platform changed to four.")
        let working = try say("working", "Checking a new private result.", finish: nil)
        let rows = [owner, try say("answer", "Six o’clock."), idle, handoff, note, background, status, quiet,
                    try message("end", "idle", ["outcome": "succeeded"]), check, fresh,
                    try message("done", "idle", ["outcome": "succeeded"]), handoff, working]
        let transcript = WatchTranscript(rows: Array(rows.dropLast(2)) + [
            try message("more", "user", handoff.raw), working,
        ])
        #expect(transcript.lines.map(\.id) == ["owner", "answer", "fresh"])
        #expect(WatchTurn.answer(to: owner.id, in: transcript) == "Six o’clock.")
    }

    @Test func theVisibleWindowPagesPastQuietAndToolRows() async throws {
        let newest = try (0..<40).map { try say("quiet-\($0)", "<quiet>No update.</quiet>") }
        let previous = try (0..<9).map { try message("line-\($0)", "user", ["text": .string("I sent \($0).")]) }
        #expect(legacyLines(Array((previous + newest).suffix(40))) == Array(repeating: "<quiet>No update.</quiet>", count: 8))
        var cursors: [String?] = []
        let transcript = try await openHistory { cursor in
            cursors.append(cursor)
            if cursor == nil { return OCHistoryPage(rows: newest, next: "earlier", previous: nil) }
            return OCHistoryPage(rows: previous, next: nil, previous: nil)
        }
        #expect(cursors == [nil, "earlier"])
        #expect(transcript.recent.map(\.id) == previous.suffix(8).map(\.id))
        #expect(transcript.rows.map(\.id) == (previous + newest).map(\.id))
    }

    @Test func deletedWatchRowsDoNotFillTheVisibleWindow() async throws {
        let deleted = try (0..<8).map { try message("msg_hidden_\($0)", "user", ["text": "Hidden"]) }
        let visible = try (0..<8).map { try message("msg_visible_\($0)", "user", ["text": "Keep"]) }
        var cursors: [String?] = []
        var transcript = WatchTranscript(rows: [])
        try await WatchHistory().read { cursor in
            cursors.append(cursor)
            if cursor == nil { return OCHistoryPage(rows: deleted, next: "earlier", previous: nil) }
            return OCHistoryPage(rows: visible, next: nil, previous: nil)
        } refreshVisibility: { WatchHistoryMask(removed: Set(deleted.map(\.id))) }
          publish: { transcript = $0 }
        #expect(cursors == [nil, "earlier"])
        #expect(transcript.recent.map(\.id) == visible.map(\.id))
        #expect(transcript.rows == visible + deleted)
    }

    @Test func reusedWatchRowsAreReprojectedBeforeTheNewestPageReturns() async throws {
        let history = WatchHistory()
        let keep = try message("msg_keep", "user", ["text": "Keep visible"])
        let hidden = try say("msg_hidden", "Deleted words")
        let page = OCHistoryPage(rows: [keep, hidden], next: nil, previous: nil)
        var shown = WatchTranscript(rows: [])
        try await history.read { _ in page } publish: { shown = $0 }
        #expect(shown.lines.map(\.id) == [keep.id, hidden.id])

        try await history.read { _ in
            #expect(shown.lines.map(\.id) == [keep.id], "Apply the confirmed mask before reusing a cached transcript.")
            return page
        } refreshVisibility: { WatchHistoryMask(removed: [hidden.id]) }
          publish: { shown = $0 }
        #expect(shown.rows == [keep, hidden])
        #expect(shown.lines.map(\.id) == [keep.id])

        try await history.read { _ in page }
          refreshVisibility: { WatchHistoryMask(restored: [hidden.id]) }
          publish: { shown = $0 }
        #expect(shown.lines.map(\.id) == [keep.id, hidden.id])
        #expect(WatchTurn.answer(to: keep.id, in: shown) == nil)
    }

    @Test func aQueuedMaskRefreshDoesNotPublishTheSupersededWatchFragment() async throws {
        let history = WatchHistory()
        let hidden = try message("msg_pending", "user", ["text": "Deleted during the fetch"])
        let started = AsyncStream<Void>.makeStream()
        var release: CheckedContinuation<Void, Never>?
        var currentMask = WatchHistoryMask()
        var publications: [[String]] = []
        var calls = 0
        let first = Task {
            try await history.read { _ in
                calls += 1
                if calls == 1 {
                    await withCheckedContinuation {
                        release = $0
                        started.continuation.yield(())
                    }
                }
                return OCHistoryPage(rows: [hidden], next: nil, previous: nil)
            } refreshVisibility: { currentMask }
              publish: { publications.append($0.lines.map(\.id)) }
        }
        for await _ in started.stream { break }
        currentMask.removed = [hidden.id]
        try await history.read { _ in
            Issue.record("An overlapping refresh should coalesce.")
            return OCHistoryPage(rows: [], next: nil, previous: nil)
        } publish: { _ in }
        release?.resume()
        started.continuation.finish()
        try await first.value
        #expect(calls == 2)
        #expect(publications == [[]])
    }

    @Test func aRestoredWatchLineDoesNotAnswerAnOutstandingVoiceRequest() throws {
        let owner = try message("msg_owner", "user", ["text": "What is ready?"])
        let answer = try say("msg_answer", "An old answer.")
        let idle = try message("msg_idle", "idle", ["outcome": "succeeded"])
        let rows = [owner, answer, idle]
        let hidden = WatchTranscript(rows: rows, removedIDs: [answer.id])
        #expect(hidden.lines.map(\.id) == [owner.id])
        #expect(WatchTurn.answer(to: owner.id, in: hidden) == "It’s done.")
        let restored = WatchTranscript(rows: rows, restoredIDs: [answer.id])
        #expect(restored.lines.map(\.id) == [owner.id, answer.id])
        #expect(WatchTurn.answer(to: owner.id, in: restored) == "It’s done.")
        #expect(WatchTurn.answer(to: owner.id, in: WatchTranscript(rows: rows)) == "An old answer.")
    }

    @Test func aFinishedWatchAnswerIsNotReplacedByAnInternalStep() throws {
        let first = try message("msg_first", "user", ["text": "The first question"])
        let next = try message("msg_next", "user", ["text": "The next question"])
        let answer = try say("msg_answer", "First answer")
        let note = try message("msg_note", "synthetic", ["text": "A memory update"])
        let unrelated = try say("msg_unrelated", "Not an answer to the first question")
        let second = try say("msg_second", "Second answer")
        let idle = try message("msg_idle", "idle", ["outcome": "succeeded"])
        let own: Set<String> = [first.id, next.id]
        let history = WatchTranscript(rows: [first, answer, note, unrelated, next, second, idle])
        #expect(WatchTurn.response(to: first.id, in: history, own: own)?.replyID == answer.id)
        #expect(WatchTurn.answer(to: next.id, in: history, own: own) == "Second answer")
    }

    @Test func queuedWatchVoiceAnswersOnlyReplayWithTheirStillVisibleReply() throws {
        let owner = try message("msg_owner", "user", ["text": "What is ready?"])
        let reply = try say("msg_reply", "The checkout is ready.")
        let idle = try message("idle", "idle", ["outcome": "succeeded"])
        let rows = [owner, reply, idle]
        let surviving = WatchTranscript(rows: rows)
        let answer = try #require(WatchTurn.response(to: owner.id, in: surviving))
        #expect(answer.canReplay(in: surviving))
        #expect(!answer.canReplay(in: nil))
        #expect(!answer.canReplay(in: WatchTranscript(rows: rows, removedIDs: [reply.id])))
        #expect(!answer.canReplay(in: WatchTranscript(rows: rows, restoredIDs: [reply.id])))
        #expect(WatchTurn.Response("The call ended first.").canReplay(in: nil))
    }

    @Test func pagingGetsContextBeforeCountingTheClippedTurn() async throws {
        let quiet = try say("quiet", "<quiet>No update.</quiet>")
        let notes = try (0..<8).map { i in
            try message("note-\(i)", "assistant", ["finish": "tool-calls", "content": [
                ["type": "text", "text": "Working on the agent handoff."],
                ["type": "tool", "name": "read", "id": "read", "state": ["status": "completed"]],
            ]])
        }
        let owner = try message("ask", "user", ["text": "What is my platform?"])
        let answer = try say("answer", "Four.")
        let idle = try message("idle", "idle", ["outcome": "succeeded"])
        let handoff = try message("handoff", "user", [
            "text": "Private note.", "metadata": ["sessionOrigin": ["sessionID": "ses_worker"]],
        ])
        var cursors: [String?] = []
        let transcript = try await openHistory { cursor in
            cursors.append(cursor)
            if cursor == nil { return OCHistoryPage(rows: notes + [quiet], next: "earlier", previous: nil) }
            return OCHistoryPage(rows: [owner, answer, idle, handoff], next: nil, previous: nil)
        }
        #expect(cursors == [nil, "earlier"])
        #expect(transcript.lines.map(\.id) == [owner.id, answer.id])
    }

    @Test func aRepeatedCursorDoesNotDuplicateRowsOrKeepPaging() async throws {
        let owner = try message("ask", "user", ["text": "Next time?"])
        var cursors: [String?] = []
        let transcript = try await openHistory { cursor in
            cursors.append(cursor)
            return OCHistoryPage(rows: [owner], next: "unchanged", previous: nil)
        }
        #expect(cursors == [nil, "unchanged"])
        #expect(transcript.rows == [owner])
        #expect(transcript.recent.map(\.id) == [owner.id])
    }

    @Test(arguments: [false, true])
    func aMarkedAgentInputStillHidesTheNotesBeforeItsReply(hasSenderID: Bool) throws {
        let idle = try message("idle", "idle", ["outcome": "succeeded"])
        let origin: OCValue = hasSenderID
            ? ["sessionOrigin": ["sessionID": "ses_worker"]] : ["unbound.from": ["kind": "agent"]]
        let handoff = try message("handoff", "user", [
            "text": "Check this privately.", "metadata": origin,
            "files": [["type": "file", "mime": "text/plain", "data": "fixture"]],
        ])
        let step = try message("step", "assistant", ["finish": "stop", "content": [
            ["type": "text", "text": "I’ll check the worker’s private figures."],
            ["type": "tool", "name": "read", "id": "read", "state": ["status": "completed"]],
            ["type": "text", "text": "The owner-facing total is 24."],
        ]])
        #expect(WatchTranscript(rows: [idle, handoff, step]).lines.map(\.text) == ["The owner-facing total is 24."])
    }

    @Test func aFileDeliveryKeepsTheFollowingOwnerFacingExplanation() throws {
        let handoff = try message("handoff", "user", [
            "text": "Review the file.", "metadata": ["sessionOrigin": ["sessionID": "ses_worker"]],
        ])
        let delivery = try message("delivery", "assistant", ["finish": "tool-calls", "content": [
            ["type": "tool", "name": "read", "id": "pdf", "state": ["status": "completed", "content": [
                ["type": "file", "name": "timetable.pdf", "mime": "application/pdf", "data": "fixture"],
            ]]],
        ]])
        let step = try message("step", "assistant", ["finish": "tool-calls", "content": [
            ["type": "text", "text": "Your timetable is attached."],
            ["type": "tool", "name": "read", "id": "later", "state": ["status": "completed"]],
        ]])
        #expect(WatchTranscript(rows: [handoff, delivery, step]).lines.map(\.text) == ["Your timetable is attached."])
    }

    @Test func thePageLimitDoesNotPublishAnUnverifiedPrefix() async throws {
        var reads = 0
        let transcript = try await openHistory { _ in
            reads += 1
            let step = try say("step-\(reads)", "Internal working note.")
            return OCHistoryPage(rows: [step], next: String(reads), previous: nil)
        }
        #expect(reads == 12)
        #expect(transcript.lines.isEmpty)
        #expect(transcript.rows.count == reads)
    }

    @Test func openingPublishesEarlyAndAnOverlappingPollMakesOneRequest() async throws {
        let history = WatchHistory()
        let owner = try message("owner", "user", ["text": "When is the train?"])
        let earlier = try say("earlier", "Check platform four.")
        let reply = try say("reply", "Six o’clock.")
        let edited = try say("reply", "Seven o’clock.")
        let quiet = try say("quiet", "<quiet>No update.</quiet>")
        var cursors: [String?] = []
        var visible: [[String]] = []
        try await history.read { cursor in
            cursors.append(cursor)
            if cursor == nil { return OCHistoryPage(rows: [owner, reply, quiet], next: "older", previous: nil) }
            #expect(visible == [["When is the train?", "Six o’clock."]])
            return OCHistoryPage(rows: [earlier], next: nil, previous: nil)
        } publish: { visible.append($0.recent.map(\.text)) }
        #expect(cursors == [nil, "older"])
        #expect(visible.last == ["Check platform four.", "When is the train?", "Six o’clock."])

        for _ in 0..<3 {
            cursors = []
            try await history.read { cursor in
                cursors.append(cursor)
                #expect(cursor == nil)
                return OCHistoryPage(rows: [edited, quiet], next: "older", previous: nil)
            } publish: { visible.append($0.recent.map(\.text)) }
            #expect(cursors == [nil])
            #expect(visible.last == ["Check platform four.", "When is the train?", "Seven o’clock."])
        }
    }

    @Test func aGapWalksBackOnlyAsFarAsAnOverlap() async throws {
        let history = WatchHistory()
        let owner = try message("owner", "user", ["text": "When is the train?"])
        let prior = try say("prior", "Six o’clock.")
        let middle = try say("middle", "Platform four.")
        let latest = try say("latest", "The train is here.")
        var visible: [WatchLine] = []
        try await history.read { _ in
            OCHistoryPage(rows: [owner, prior], next: nil, previous: nil)
        } publish: { visible = $0.recent }

        var cursors: [String?] = []
        try await history.read { cursor in
            cursors.append(cursor)
            if cursor == nil { return OCHistoryPage(rows: [latest], next: "bridge", previous: nil) }
            #expect(visible.map(\.id) == [owner.id, prior.id])
            return OCHistoryPage(rows: [prior, middle], next: "unused-older", previous: nil)
        } publish: { visible = $0.recent }
        #expect(cursors == [nil, "bridge"])
        #expect(visible.map(\.id) == [owner.id, prior.id, middle.id, latest.id])
    }

    @Test func aCompleteNewestPageRemovesRevertedLines() async throws {
        let history = WatchHistory()
        let owner = try message("owner", "user", ["text": "What about the train?"])
        let reverted = try say("reverted", "The train is cancelled.")
        var visible: [WatchLine] = []
        try await history.read { _ in
            OCHistoryPage(rows: [owner, reverted], next: nil, previous: nil)
        } publish: { visible = $0.recent }
        try await history.read { _ in
            OCHistoryPage(rows: [owner], next: nil, previous: nil)
        } publish: { visible = $0.recent }
        #expect(visible.map(\.id) == [owner.id])
    }

    @Test func anInterruptedOpeningContinuesWithoutDiscardingWhatIsVisible() async throws {
        let history = WatchHistory()
        let owner = try message("owner", "user", ["text": "New question."])
        let earlier = try say("earlier", "Earlier answer.")
        var visible: [WatchLine] = []
        let newest = OCHistoryPage(rows: [owner], next: "older", previous: nil)
        do {
            try await history.read { cursor in
                if cursor != nil { throw OCError("Temporary fixture failure.") }
                return newest
            } publish: { visible = $0.recent }
            Issue.record("Opening was supposed to fail while reading an older page.")
        } catch {
            #expect(visible.map(\.id) == [owner.id])
        }

        var cursors: [String?] = []
        try await history.read { cursor in
            cursors.append(cursor)
            return cursor == nil ? newest : OCHistoryPage(rows: [earlier], next: nil, previous: nil)
        } publish: { visible = $0.recent }
        #expect(cursors == [nil, "older"])
        #expect(visible.map(\.id) == [earlier.id, owner.id])
    }

    @Test(arguments: [false, true])
    func anEmptyOlderPageOnlyProvesTheBeginningWithALiveAnchor(anchorExists: Bool) async throws {
        let oldest = try say("oldest", "Words with no loaded audience yet.")
        let recent = try (0..<39).map { try say("quiet-\($0)", "<quiet>No update.</quiet>") }
        let history = WatchHistory()
        var visible: [[WatchLine]] = []
        var checked: [String] = []
        try await history.read { cursor in
            if cursor == nil { return OCHistoryPage(rows: [oldest] + recent, next: "oldest-cursor", previous: nil) }
            return OCHistoryPage(rows: [], next: nil, previous: nil)
        } confirmAnchor: {
            checked.append($0)
            return anchorExists
        } publish: { visible.append($0.recent) }
        #expect(checked == [oldest.id])
        #expect(visible.first?.isEmpty == true)
        #expect(visible.last?.map(\.id) == (anchorExists ? [oldest.id] : []))
    }

    @Test func rewindRebasesAnInterruptedOpeningOnTheNewEarlierCursor() async throws {
        let history = WatchHistory()
        let shared = try say("shared", "<quiet>No update.</quiet>")
        let discarded = try say("discarded", "<quiet>No update.</quiet>")
        let older = try say("older", "<quiet>No update.</quiet>")
        let owner = try message("owner", "user", ["text": "Where is the train?"])
        do {
            try await history.read { cursor in
                if cursor != nil { throw OCError("Temporary fixture failure.") }
                return OCHistoryPage(rows: [shared, discarded], next: "old-anchor", previous: nil)
            } publish: { _ in }
            Issue.record("Opening was supposed to fail while reading an older page.")
        } catch {}
        var cursors: [String?] = []
        var visible: [WatchLine] = []
        try await history.read { cursor in
            cursors.append(cursor)
            if cursor == nil { return OCHistoryPage(rows: [older, shared], next: "new-anchor", previous: nil) }
            return OCHistoryPage(rows: [owner], next: nil, previous: nil)
        } publish: { visible = $0.recent }
        #expect(cursors == [nil, "new-anchor"])
        #expect(visible.map(\.id) == [owner.id])
    }

    @Test func aCompetingRefreshFollowsTheInFlightRead() async throws {
        let history = WatchHistory()
        let before = try message("before", "user", ["text": "First question."])
        let after = try message("after", "user", ["text": "Another question."])
        let pages = AsyncStream<Void>.makeStream()
        var unblock: CheckedContinuation<Void, Never>?
        var requests = 0
        var visible: [WatchLine] = []
        let started = Task {
            try await history.read { _ in
                requests += 1
                if requests == 1 {
                    await withCheckedContinuation {
                        unblock = $0
                        pages.continuation.yield(())
                    }
                    return OCHistoryPage(rows: [before], next: nil, previous: nil)
                }
                return OCHistoryPage(rows: [before, after], next: nil, previous: nil)
            } publish: { visible = $0.recent }
        }
        for await _ in pages.stream { break }
        try await history.read { _ in
            Issue.record("Concurrent reads must not start a second request.")
            return OCHistoryPage(rows: [], next: nil, previous: nil)
        } publish: { _ in }
        unblock?.resume()
        pages.continuation.finish()
        try await started.value
        #expect(requests == 2)
        #expect(visible.map(\.id) == [before.id, after.id])
    }

    @Test func aDisjointTailStopsAtThePageBudgetWithoutSplicingOldRows() async throws {
        let history = WatchHistory()
        let owner = try message("owner", "user", ["text": "Old timeline."])
        var current = WatchTranscript(rows: [])
        try await history.read { _ in
            OCHistoryPage(rows: [owner], next: nil, previous: nil)
        } publish: { current = $0 }
        var requests = 0
        try await history.read { _ in
            requests += 1
            let row = try say("step-\(requests)", "<quiet>No update.</quiet>")
            return OCHistoryPage(rows: [row], next: String(requests), previous: nil)
        } publish: { current = $0 }
        #expect(requests == 13)
        #expect(current.rows.count == 13)
        #expect(!current.rows.contains(owner))
        #expect(current.recent.isEmpty)
    }

    @Test func aRewindThatErasesTheVisibleWindowRefillsItOnce() async throws {
        let history = WatchHistory()
        let shared = try say("shared", "<quiet>No update.</quiet>")
        let survivors = try (0..<8).map { try message("survivor-\($0)", "user", ["text": .string("Earlier \($0).")]) }
        let removed = try (0..<8).map { try message("removed-\($0)", "user", ["text": .string("Later \($0).")]) }
        var cursors: [String?] = []
        var visible: [WatchLine] = []
        try await history.read { cursor in
            cursors.append(cursor)
            return OCHistoryPage(rows: [shared] + removed, next: "not-needed", previous: nil)
        } publish: { visible = $0.recent }
        #expect(cursors == [nil])
        #expect(visible.map(\.id) == removed.map(\.id))

        cursors = []
        let rewound = OCHistoryPage(rows: [shared], next: "before-rewind", previous: nil)
        try await history.read { cursor in
            cursors.append(cursor)
            return cursor == nil ? rewound : OCHistoryPage(rows: survivors, next: nil, previous: nil)
        } publish: { visible = $0.recent }
        #expect(cursors == [nil, "before-rewind"])
        #expect(visible.map(\.id) == survivors.map(\.id))

        cursors = []
        try await history.read { cursor in
            cursors.append(cursor)
            return rewound
        } publish: { visible = $0.recent }
        #expect(cursors == [nil])
        #expect(visible.map(\.id) == survivors.map(\.id))
    }
}
