import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite(.serialized) struct OCTaskTests {
    @Test func offlineTaskBoardPaintsOnlyTheStandardEmptySnapshot() {
        typealias Notice = OCProjectWork.OfflineNotice
        let empty = OCTaskDirectory(sessions: [], active: [])
        #expect(Notice(online: false, directory: empty, showsEmptyState: true) == .empty)
        #expect(Notice(online: false, directory: empty, showsEmptyState: false) == .lastKnown)
        #expect(Notice(online: false, directory: nil, showsEmptyState: true) == .noSnapshot)
        #expect(Notice(online: true, directory: empty, showsEmptyState: true) == nil)
    }

    @Test func offlineTaskBoardDoesNotTreatSavedWorkOutsideTheFilterAsEmpty() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let research = try row("ses_research")
        let design = try row("ses_design")
        let old = try row("ses_old", parent: research.id, outcome: "succeeded",
                          idle: now.addingTimeInterval(-2 * 24 * 60 * 60), viewed: now)
        let saved = OCTaskDirectory(sessions: [research, design, old], active: [])
        let rows = saved.visibleRows(channelID: design.id, all: false, query: "",
                                     now: now, calendar: Calendar(identifier: .gregorian))
        #expect(rows.open.isEmpty && rows.resolved.isEmpty && !rows.hasOlderResolved)
        #expect(OCProjectWork.OfflineNotice(online: false, directory: saved, showsEmptyState: true) == .lastKnown)
    }

    @Test @MainActor func draftFollowsItsChannelAcrossFilterSwitchesAndReopening() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let research = OCTaskDraftScope(profile: "fixture", parentID: "ses_research")
        let design = OCTaskDraftScope(profile: "fixture", parentID: "ses_design")
        let otherServer = OCTaskDraftScope(profile: "other-fixture", parentID: research.parentID)
        do {
            let first = OCTaskDraftState.open(research, draftDirectory: directory)
            first.text = "Read the research notes"
            let second = OCTaskDraftState.open(design, draftDirectory: directory)
            #expect(second.text.isEmpty)
            second.text = "Review the design"
        }
        #expect(OCTaskDraftState.open(research, draftDirectory: directory).text == "Read the research notes")
        #expect(OCTaskDraftState.open(design, draftDirectory: directory).text == "Review the design")
        #expect(OCTaskDraftState.open(otherServer, draftDirectory: directory).text.isEmpty)
    }

    @Test(arguments: [false, true])
    @MainActor func lateSubmissionAndRetryOnlySettleTheirOriginalDestination(initialFailure: Bool) async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let research = OCTaskDraftScope(profile: "fixture", parentID: "ses_research")
        let design = OCTaskDraftScope(profile: "fixture", parentID: "ses_design")
        let (started, startedWriter) = AsyncStream<OCTaskLaunch>.makeStream()
        let (release, releaseWriter) = AsyncStream<Void>.makeStream()
        let launchTask = Task { @MainActor in
            defer { startedWriter.finish() }
            let first = OCTaskDraftState.open(research, draftDirectory: directory)
            first.text = "Read the research notes"
            return await first.submit { request in
                startedWriter.yield(request)
                for await _ in release { break }
                if initialFailure { throw OCError("Fixture response was lost") }
            }
        }
        defer { releaseWriter.finish() }
        var startup = started.makeAsyncIterator()
        let original = try #require(await startup.next())
        let second = OCTaskDraftState.open(design, draftDirectory: directory)
        second.text = "Review the design"
        do {
            let reopened = OCTaskDraftState.open(research, draftDirectory: directory)
            #expect(reopened.submitting)
            #expect(reopened.draft.pending == original)
            let duplicate = await reopened.submit { _ in Issue.record("Already sending") }
            #expect(!duplicate)
        }
        releaseWriter.yield(())
        let submitted = await launchTask.value
        #expect(submitted == !initialFailure)
        let restored = OCTaskDraftState.open(research, draftDirectory: directory)
        if initialFailure {
            #expect(restored.draft.pending == original)
            let success = await restored.submit { request in
                #expect(request == original)
                #expect(request.parentID == research.parentID)
            }
            #expect(success)
        }
        #expect(restored.text.isEmpty && restored.draft.pending == nil)
        #expect(OCTaskDraftState.open(design, draftDirectory: directory).text == "Review the design")
    }

    @Test @MainActor func aRefusedTaskLaunchReturnsItsWordsToTheEditableDraft() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let scope = OCTaskDraftScope(profile: "fixture", parentID: "ses_research")
        let state = OCTaskDraftState.open(scope, draftDirectory: directory)
        state.text = "Read the research notes"
        let sent = await state.submit { _ in
            throw OCError("OpenCode refused this task.", status: 400, promptRejected: true)
        }
        #expect(!sent)
        #expect(state.draft.pending == nil)
        #expect(state.text == "Read the research notes")
        #expect(state.issue != nil)
        state.text = "Read the research notes again"
        #expect(state.text == "Read the research notes again")
        let reopened = OCTaskDraftState.open(scope, draftDirectory: directory)
        #expect(reopened.draft.pending == nil && reopened.text == "Read the research notes again")
    }

    @Test @MainActor func aRefusalWhileRetryingAnUncertainTaskLaunchKeepsItsIdentity() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let scope = OCTaskDraftScope(profile: "fixture", parentID: "ses_research")
        let state = OCTaskDraftState.open(scope, draftDirectory: directory)
        state.text = "Read the research notes"
        let sent = await state.submit { _ in throw URLError(.timedOut) }
        #expect(!sent)
        let pending = try #require(state.draft.pending)
        let retried = await state.submit { request in
            #expect(request == pending)
            throw OCError("Unauthorized", status: 401)
        }
        #expect(!retried)
        #expect(state.draft.pending == pending)
        #expect(state.issue != nil)
    }

    @Test @MainActor func aTaskLaunchCannotAcknowledgeWordsItsDraftCannotAccept() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let scope = OCTaskDraftScope(profile: "fixture", parentID: "ses_research")
        let state = OCTaskDraftState.open(scope, draftDirectory: directory)
        let destination = state.dictationDestination(start: { _ in })
        let words = "  First task\n"
        state.text = words
        let sent = await state.submit { _ in
            #expect(destination.text.wrappedValue == words)
            destination.text.wrappedValue = "Kept words"
            #expect(!destination.save(), "An in-flight launch cannot store these words.")
            throw URLError(.timedOut)
        }
        #expect(!sent)
        let pending = try #require(state.draft.pending)
        destination.text.wrappedValue = "Kept words"
        #expect(!destination.save(), "An unconfirmed launch cannot store these words either.")
        #expect(state.text == words && pending.text == words && state.draft.pending == pending)
        let confirmed = await state.submit { #expect($0 == pending) }
        #expect(confirmed)
        destination.text.wrappedValue = "Kept words"
        #expect(destination.save() && state.text == "Kept words")
    }

    @Test @MainActor func aFirstAttemptOfflineTaskReturnsItsWordsToTheEditableDraft() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let scope = OCTaskDraftScope(profile: "fixture", parentID: "ses_research")
        let state = OCTaskDraftState.open(scope, draftDirectory: directory)
        state.text = "Read the research notes"
        let sent = await state.submit { _ in throw URLError(.notConnectedToInternet) }
        #expect(!sent)
        #expect(state.draft.pending == nil)
        #expect(state.text == "Read the research notes")
        #expect(state.issue != nil)
        let reopened = OCTaskDraftState.open(scope, draftDirectory: directory)
        #expect(reopened.draft.pending == nil && reopened.text == "Read the research notes")
    }

    @Test @MainActor func aRefusedSessionCreationReturnsTheWordsToTheEditableDraft() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let scope = OCTaskDraftScope(profile: "fixture", parentID: "ses_research")
        let state = OCTaskDraftState.open(scope, draftDirectory: directory)
        state.text = "Read the research notes"
        let sent = await state.submit { _ in
            throw OCError("OpenCode refused this task.", status: 422, sessionCreationRefused: true)
        }
        #expect(!sent)
        #expect(state.draft.pending == nil)
        #expect(state.text == "Read the research notes")
        #expect(state.issue != nil)
    }

    @Test @MainActor func aPromptRefusalWhileRetryingAnUncertainTaskKeepsItsIdentity() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let scope = OCTaskDraftScope(profile: "fixture", parentID: "ses_research")
        let state = OCTaskDraftState.open(scope, draftDirectory: directory)
        state.text = "Read the research notes"
        let sent = await state.submit { _ in throw URLError(.networkConnectionLost) }
        #expect(!sent)
        let pending = try #require(state.draft.pending)
        let retried = await state.submit { request in
            #expect(request == pending)
            throw OCError("This conversation is read-only.", status: 409, promptRejected: true,
                          promptRequestFailed: true)
        }
        #expect(!retried)
        #expect(state.draft.pending == pending)
        #expect(state.issue != nil)
    }

    @Test @MainActor func aRefusalFromANonPromptCallKeepsTheSavedTaskIdentity() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let scope = OCTaskDraftScope(profile: "fixture", parentID: "ses_research")
        let state = OCTaskDraftState.open(scope, draftDirectory: directory)
        state.text = "Read the research notes"
        var original: OCTaskLaunch?
        let sent = await state.submit { launch in
            original = launch
            throw OCError("The session read was refused.", status: 401)
        }
        #expect(!sent)
        let pending = try #require(state.draft.pending)
        #expect(pending == original)
        #expect(state.issue != nil)
        #expect(OCTaskDraftState.open(scope, draftDirectory: directory).draft.pending == pending)
    }

    @Test @MainActor func aRefusedPromptReusesTheChildAlreadyCreatedForTheTask() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let scope = OCTaskDraftScope(profile: "fixture", parentID: "ses_research")
        var created: OCTaskLaunch?
        do {
            let state = OCTaskDraftState.open(scope, draftDirectory: directory)
            state.text = "Read the research notes"
            let refused = await state.submit { launch in
                created = launch
                throw OCError("OpenCode refused this task.", status: 400, promptRejected: true,
                              promptRequestFailed: true)
            }
            #expect(!refused)
            #expect(state.draft.pending == nil)
            #expect(state.text == "Read the research notes")
        }
        let first = try #require(created)
        let restored = OCTaskDraftState.open(scope, draftDirectory: directory)
        #expect(restored.draft.pending == nil)
        #expect(restored.text == "Read the research notes")
        restored.text = "Read the published notes"
        var launches: [OCTaskLaunch] = []
        let sent = await restored.submit { launch in launches.append(launch) }
        #expect(sent)
        #expect(launches.count == 1)
        #expect(launches.first?.sessionID == first.sessionID)
        #expect(launches.first?.parentID == first.parentID)
        #expect(launches.first?.messageID != first.messageID)
        #expect(launches.first?.text == "Read the published notes")

        let legacy = directory.appending(component: "legacy-task-draft.json")
        try Data(#"{"text":"Saved before this field existed"}"#.utf8).write(to: legacy)
        let old = try OCTaskDraft.read(at: legacy)
        #expect(old.text == "Saved before this field existed" && old.pending == nil)
    }

    @Test func reusingACreatedChildUpdatesItsTitleAndSendsTheEditedPrompt() async throws {
        OCTaskWire.state.withLock {
            $0 = .init()
            $0.promptStatuses = [400, 200]
        }
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let client = OCSessionClient(api: api)
        let first = OCTaskLaunch(parentID: "ses_parent", text: "Review the fixture")
        await #expect(throws: OCError.self) { try await first.submit(client) }
        #expect(OCTaskWire.state.withLock { $0.createdSessions[first.sessionID]?["title"].string } == "Review the fixture")

        let second = OCTaskLaunch(parentID: "ses_parent", text: "Review the updated fixture",
                                  sessionID: first.sessionID, messageID: OCSessionClient.newMessageID())
        try await second.submit(client)
        let snapshot = OCTaskWire.state.withLock { $0 }
        #expect(snapshot.creates.count == 2)
        #expect(snapshot.creates.allSatisfy { $0["id"].string == first.sessionID })
        #expect(snapshot.prompts.count == 2)
        #expect(snapshot.prompts[1]["id"].string == second.messageID)
        #expect(snapshot.prompts[1]["text"].string == "Review the updated fixture")
        #expect(snapshot.createdSessions[first.sessionID]?["title"].string == "Review the updated fixture")
        #expect(snapshot.renameTitles == ["Review the updated fixture"])
    }

    @Test @MainActor func unwritableDraftSurvivesReopeningAndCanBeSavedAfterRecovery() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let blocked = directory.appending(component: "drafts")
        try Data().write(to: blocked)
        let scope = OCTaskDraftScope(profile: "fixture", parentID: "ses_research")
        do {
            let state = OCTaskDraftState.open(scope, draftDirectory: blocked)
            state.text = "Keep this while storage is unavailable"
            #expect(state.saveFailed)
        }
        try FileManager.default.removeItem(at: blocked)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        let restored = OCTaskDraftState.open(scope, draftDirectory: blocked)
        #expect(restored.text == "Keep this while storage is unavailable")
        restored.save()
        #expect(!restored.saveFailed)
        let saved = try OCTaskDraft.read(at: blocked.appending(component: scope.path.lastPathComponent))
        #expect(saved.text == restored.text)
    }

    @Test func taskDirectoryGroupsNativeDescendantsAndKeepsArchivedWorkOut() throws {
        let root = try row("ses_main")
        let project = try row("ses_other")
        let idle = try row("ses_idle", parent: root.id)
        let child = try row("ses_child", parent: idle.id, outcome: "succeeded")
        let done = try row("ses_done", parent: project.id, outcome: "succeeded")
        let archived = try row("ses_archived", archived: true)
        let archivedChild = try row("ses_archive_child", parent: archived.id, outcome: "succeeded")
        let orphan = try row("ses_orphan", parent: "ses_missing")
        let cycle = try row("ses_cycle", parent: "ses_cycle")
        let question = try #require(OCTaskDecision(sessionID: project.id, kind: .form,
                                                  raw: ["id": "form_1", "sessionID": .string(project.id), "title": "Choose a date"]))
        let directory = OCTaskDirectory(sessions: [root, project, child, idle, done, archived, archivedChild, orphan, cycle, child],
                                        active: [child.id], decisions: [project.id: [question]])
        #expect(directory.channels.map(\.id) == [root.id, project.id])
        #expect(directory.tasks.map(\.id) == [project.id, child.id, idle.id, done.id])
        #expect(directory.tasks.map(\.status) == [.needsYou, .working, .idle, .done])
        #expect(directory.tasks[1].channel.id == root.id)
        #expect(directory.tasks[3].status.finished)
        #expect(OCTaskDecision(sessionID: root.id, kind: .form, raw: question.raw) == nil)
    }

    @Test func sidebarSearchIncludesEveryMatchingTaskAndItsChannel() throws {
        let design = try row("Design"), research = try row("Research")
        let tasks = try (0..<25).map { index in
            try OCSession(raw: ["id": .string("ses_\(index)"), "title": "Recurring check",
                                "parentID": .string(index == 24 ? research.id : design.id)])
        }
        let directory = OCTaskDirectory(sessions: [design, research] + tasks, active: [])
        #expect(Set(directory.sidebarMatches("recurring check").map(\.id)) == Set(tasks.map(\.id)))
        #expect(directory.sidebarMatches("research").map(\.id) == [tasks[24].id])
        #expect(directory.sidebarMatches("").isEmpty)
    }

    @Test func taskFiltersUseTheLocalResolutionDateAndCanonicalChannel() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let clock = ISO8601DateFormatter()
        let now = try #require(clock.date(from: "2026-12-22T08:15:00Z"))
        let justBeforeMidnight = try #require(clock.date(from: "2026-12-22T07:55:00Z"))
        let justAfterMidnight = try #require(clock.date(from: "2026-12-22T08:05:00Z"))
        let root = try row("ses_research")
        let otherRoot = try row("ses_design")
        let active = try row("ses_working", parent: root.id, outcome: "succeeded", idle: justBeforeMidnight)
        let idle = try row("ses_idle", parent: root.id, updated: justBeforeMidnight)
        let done = try row("ses_done", parent: active.id, outcome: "succeeded", idle: justAfterMidnight, viewed: now)
        let stopped = try row("ses_stopped", parent: root.id, outcome: "interrupted", updated: justAfterMidnight)
        let old = try row("ses_historical", parent: root.id, outcome: "succeeded",
                          idle: justBeforeMidnight, updated: now, viewed: now)
        let other = try row("ses_foreign", parent: otherRoot.id, outcome: "succeeded", idle: justAfterMidnight, viewed: now)
        let question = try #require(OCTaskDecision(sessionID: idle.id, kind: .form,
                                                  raw: ["id": "form_1", "sessionID": .string(idle.id), "title": "Choose a date"]))
        let directory = OCTaskDirectory(sessions: [root, otherRoot, active, idle, done, stopped, old, other],
                                        active: [active.id], decisions: [idle.id: [question]])
        let today = directory.visibleRows(channelID: root.id, all: false, query: "", now: now, calendar: calendar)
        #expect(today.important.map(\.id) == [idle.id, active.id, stopped.id])
        #expect(today.resolved.map(\.id) == [done.id])
        #expect(today.hasOlderResolved)
        #expect(directory.channel(for: done.id)?.id == root.id)

        let all = directory.visibleRows(channelID: nil, all: true, query: "", now: now, calendar: calendar)
        #expect(Set(all.resolved.map(\.id)) == [done.id, old.id, other.id])
        #expect(all.canWait.isEmpty)
        #expect(all.important.first?.status.title == "Needs you")
        #expect(!all.hasOlderResolved)
        let normal = OCTaskDirectory(sessions: [root, idle, done, active, stopped], active: [active.id])
        let view = normal.visibleRows(channelID: root.id, all: true, query: "", now: now, calendar: calendar)
        #expect(view.important.map(\.id) == [active.id, stopped.id])
        #expect(view.canWait.map(\.id) == [idle.id])
        #expect(view.resolved.map(\.id) == [done.id])
        let search = directory.visibleRows(channelID: root.id, all: false, query: "historical", now: now, calendar: calendar)
        #expect(search.resolved.map(\.id) == [old.id])
        let unrelated = directory.visibleRows(channelID: root.id, all: true, query: "foreign", now: now, calendar: calendar)
        #expect(unrelated.resolved.isEmpty)
        let requests = directory.visibleRows(channelID: root.id, all: false, query: "choose a date", now: now, calendar: calendar)
        #expect(requests.open.map(\.id) == [idle.id])
    }

    @Test func progressNavigationKeepsGroupPositionAndFollowsVisibleRowOrder() throws {
        let channel = try row("ses_channel")
        let one = try row("ses_one", parent: channel.id)
        let two = try row("ses_two", parent: channel.id)
        let waiting = try row("ses_waiting", parent: channel.id)
        let done = try row("ses_done", parent: channel.id, outcome: "succeeded")
        let directory = OCTaskDirectory(sessions: [channel, one, two, waiting, done], active: [one.id, two.id])
        let rows = directory.visibleRows(channelID: channel.id, all: true, query: "", now: .now, calendar: .current)
        let sections = OCTaskSection.groups(rows, mode: .priority, byChannel: false, now: .now, calendar: .current)
        let navigation = OCTaskProgressNavigation(boardSections: sections, selectedID: two.id)
        #expect(navigation.section?.title == "Important")
        #expect(navigation.position == 2)
        #expect(navigation.neighbor(-1)?.task.id == one.id)
        #expect(navigation.neighbor(1)?.task.id == waiting.id)
        let end = OCTaskProgressNavigation(boardSections: sections, selectedID: done.id)
        #expect(end.position == 1)
        #expect(end.neighbor(1) == nil)
    }

    @Test func allTasksMenuCountIncludesResolvedTasksOutsideProgressNavigation() throws {
        let channel = try row("ses_channel")
        let open = OCTaskRecord(session: try row("ses_open", parent: channel.id), channel: channel, status: .idle, decision: nil)
        let done = OCTaskRecord(session: try row("ses_done", parent: channel.id), channel: channel, status: .done, decision: nil)
        let navigation = OCTaskProgressNavigation(boardSections: [
            .init(id: "canWait", title: "Can wait", rows: [open]),
            .init(id: "resolved", title: "Done", rows: [done])
        ], selectedID: open.id)

        #expect(navigation.sections.map(\.id) == ["canWait"])
        #expect(navigation.taskCount == 2)
    }

    @Test func discoveredQuestionMovesTheExistingSessionAndClearsWhenAnswered() throws {
        let channel = try row("ses_release")
        let task = try row("ses_launch", parent: channel.id)
        let question = try #require(OCTaskDecision(sessionID: task.id, kind: .form,
            raw: ["id": "form_day", "sessionID": .string(task.id), "title": "Which day should the review start?"]))
        func entry(_ requests: [OCTaskDecision]) throws -> OCTaskSection.Entry {
            let directory = OCTaskDirectory(sessions: [channel, task], active: [], decisions: [task.id: requests])
            let rows = directory.visibleRows(channelID: channel.id, all: true, query: "", now: .now, calendar: .current)
            let entries = OCTaskSection.groups(rows, mode: .status, byChannel: false, now: .now, calendar: .current)
                .flatMap(\.entries)
            #expect(entries.count == 1)
            return try #require(entries.first)
        }
        let initial = try entry([])
        let waiting = try entry([question])
        let answered = try entry([])
        #expect(initial.task.decision == nil && initial.task.status == .idle)
        #expect(waiting.id != initial.id && waiting.task.id == initial.task.id)
        #expect(waiting.id.section == "input" && waiting.task.status == .needsYou)
        #expect(waiting.task.decision?.title == "Which day should the review start?")
        #expect(answered.id == initial.id && answered.task.decision == nil)
    }

    @Test func sectionsGroupProjectWorkByStatusAndPriorityAndEverythingByChannelAndDate() throws {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let clock = ISO8601DateFormatter()
        let now = try #require(clock.date(from: "2026-12-22T08:15:00Z"))
        let yesterday = try #require(clock.date(from: "2026-12-22T07:55:00Z"))
        let lastWeek = try #require(clock.date(from: "2026-12-19T23:59:00Z"))
        let research = try row("ses_research")
        let design = try row("ses_design")
        let pending = try row("ses_pending", parent: research.id, updated: lastWeek)
        let review = try row("ses_review", parent: pending.id, outcome: "succeeded", idle: yesterday, updated: now)
        let resolved = try row("ses_resolved", parent: research.id, outcome: "succeeded", idle: now, viewed: now)
        let idle = try row("ses_idle", parent: research.id)
        let running = try row("ses_running", parent: design.id, updated: now)
        let form = try #require(OCTaskDecision(sessionID: pending.id, kind: .form,
                                               raw: ["id": "form_1", "sessionID": .string(pending.id)]))
        let directory = OCTaskDirectory(sessions: [research, design, pending, review, resolved, idle, running, review],
                                        active: [running.id], decisions: [pending.id: [form]])

        let project = directory.visibleRows(channelID: research.id, all: true, query: "", now: now, calendar: calendar)
        let status = OCTaskSection.groups(project, mode: .status, byChannel: false, now: now, calendar: calendar)
        #expect(status.map(\.id) == ["input", "review", "idle", "resolved"])
        #expect(status.map { $0.rows.map(\.id) } == [[pending.id], [review.id], [idle.id], [resolved.id]])
        for (query, match) in [("Needs input", pending), ("Ready for review", review), ("Done", resolved)] {
            let filtered = directory.visibleRows(channelID: research.id, all: false, query: query,
                                                 now: now, calendar: calendar)
            #expect((filtered.open + filtered.resolved).map(\.id) == [match.id])
        }
        let priority = OCTaskSection.groups(project, mode: .priority, byChannel: false, now: now, calendar: calendar)
        #expect(priority.map(\.id) == ["important", "canWait", "resolved"])
        #expect(priority.map { $0.rows.map(\.id) } == [[pending.id, review.id], [idle.id], [resolved.id]])

        let today = directory.visibleRows(channelID: nil, all: false, query: "", now: now, calendar: calendar)
        let byChannel = OCTaskSection.groups(today, mode: .date, byChannel: true, now: now, calendar: calendar)
        #expect(byChannel.map { $0.channel?.id } == [research.id, design.id, nil])
        #expect(byChannel.map { $0.rows.map(\.id) } == [[pending.id, idle.id, review.id], [running.id], [resolved.id]])

        let all = directory.visibleRows(channelID: nil, all: true, query: "", now: now, calendar: calendar)
        let byDate = OCTaskSection.groups(all, mode: .date, byChannel: false, now: now, calendar: calendar)
        #expect(byDate.map(\.title) == ["Today", "Yesterday", "Last week", "Earlier", "Done"])
        #expect(byDate.map { Set($0.rows.map(\.id)) } == [[running.id], [review.id], [pending.id], [idle.id], [resolved.id]])
    }

    @Test func onlyEverythingTodayWithoutSearchForcesChannelGrouping() {
        #expect(OCTaskSection.groupsByChannel(channelID: nil, all: false, search: ""))
        #expect(!OCTaskSection.groupsByChannel(channelID: nil, all: false, search: "research"))
        #expect(!OCTaskSection.groupsByChannel(channelID: nil, all: true, search: ""))
        #expect(!OCTaskSection.groupsByChannel(channelID: "ses_project", all: false, search: ""))
    }

    @Test @MainActor func inventoryRefreshRequiresAnActiveConnection() {
        #expect(!OCWorkspaceTaskReader.canRead(phase: .active, online: false))
        #expect(!OCWorkspaceTaskReader.canRead(phase: .inactive, online: true))
        #expect(OCWorkspaceTaskReader.canRead(phase: .active, online: true))
    }

    @Test @MainActor func taskActionsUseBoardActivityUntilDetailsAreRead() throws {
        let channel = try OCSession(raw: ["id": "ses_channel"])
        let session = try OCSession(raw: ["id": "ses_task", "parentID": "ses_channel"])
        let board = OCTaskDirectory(sessions: [channel, session], active: [session.id])
        let task = try #require(board.tasks.first { $0.id == session.id })
        #expect(OCTaskDetail.blocksRemoval(task, activity: nil, running: false))
        #expect(!OCTaskDetail.blocksRemoval(task, activity: false, running: false))
    }

    @Test @MainActor func failedDecisionReadDoesNotBlockContinueAfterTheTaskRefreshes() {
        var issues = OCTaskDetail.ReadIssues(task: "Task unavailable", decisions: "Questions unavailable")
        #expect(issues.blocksAction(online: true, continuing: true))
        issues.task = nil
        #expect(!issues.blocksAction(online: true, continuing: true))
        #expect(issues.blocksAction(online: true, continuing: false))
        #expect(issues.blocksAction(online: false, continuing: true))
    }

    @Test @MainActor func taskPullWaitsForItsSnapshotProgressAndArtifacts() async {
        let (stream, completion) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(0))
        defer { completion.finish() }
        var pull = OCTaskDetail.PullRefresh(revision: 2, completion: completion)
        pull.finish(.task, revision: 1)
        #expect(pull.pending == [.task, .progress, .artifacts, .decisions])
        #expect(!pull.canReadProgress(revision: 2))
        pull.finish(.progress, revision: 2)
        pull.finish(.artifacts, revision: 2)
        pull.finish(.decisions, revision: 2)
        #expect(pull.pending == [.task, .progress])

        // A later invalidation can replace the queued read for the pull.
        pull.finish(.task, revision: 3)
        #expect(pull.pending == [.progress] && pull.canReadProgress(revision: 3))
        if case .terminated = completion.yield(()) { Issue.record("The pull ended before reading progress for its session.") }
        pull.finish(.progress, revision: 3)
        #expect(pull.pending.isEmpty)
        guard case .terminated = completion.yield(()) else {
            Issue.record("The pull refresh did not finish when its reads settled.")
            return
        }
        var reader = stream.makeAsyncIterator()
        if await reader.next() != nil { Issue.record("Expected the refresh stream to end.") }
    }

    @Test @MainActor func taskArtifactShelfReportsFailuresAndKeepsTheLastRead() throws {
        let item = try #require(OCArtifactItem(published: [
            "id": "art_report", "title": "Report", "entry": "report.md", "sessionID": "ses_task"
        ], workspace: nil))
        var shelf = OCTaskDetail.ArtifactShelf()
        shelf.finish(nil)
        #expect(shelf.failed && shelf.items.isEmpty)
        shelf.finish([item])
        #expect(!shelf.failed && shelf.items == [item])
        shelf.finish(nil)
        #expect(shelf.failed && shelf.items == [item])
        shelf.finish([])
        #expect(!shelf.failed && shelf.items.isEmpty)
    }

    @Test @MainActor func aFailedShelfRefreshDoesNotRestoreADeletedArtifact() throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let profile = UUID().uuidString
        let workspace = OCWorkspace(api: api, profile: profile)
        defer {
            workspace.deactivate()
            UserDefaults.standard.removeObject(forKey: OCArtifactPins.key(profile))
        }
        let item = try #require(OCArtifactItem(published: [
            "id": "art_report", "title": "Report", "entry": "report.md", "sessionID": "ses_task"
        ], workspace: nil))
        var shelf = OCTaskDetail.ArtifactShelf()
        shelf.finish([item])
        workspace.artifactsChanged(deleting: item)
        shelf.finish(nil)
        #expect(shelf.failed && workspace.availableArtifacts(shelf.items).isEmpty)
    }

    @Test @MainActor func dockCountsOpenTasksAcrossAllRootsOnceIncludingUnreadReviews() throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let all = try row("ses_all", primary: true)
        let a = try row("ses_a", channel: true)
        let b = try row("ses_b", channel: true)
        let working = try row("ses_work", parent: a.id)
        let nested = try row("ses_nested", parent: working.id, outcome: "succeeded", idle: now)
        let idle = try row("ses_idle", parent: b.id)
        let stopped = try row("ses_stop", parent: b.id, outcome: "interrupted")
        let pending = try row("ses_ask", parent: all.id, outcome: "succeeded")
        let closed = try row("ses_done", parent: a.id, outcome: "succeeded", idle: now, viewed: now)
        let archived = try row("ses_hidden", parent: b.id, archived: true)
        let decision = try #require(OCTaskDecision(sessionID: pending.id, kind: .form,
                                                   raw: ["id":"form_1","sessionID":.string(pending.id)]))
        workspace.taskDirectory = OCTaskDirectory(sessions: [a, b, all, working, idle, nested, stopped, pending, closed, archived, working],
                                                   active: [working.id], decisions: [pending.id:[decision]])
        workspace.isOnline = true
        #expect(workspace.openTaskCount(for: all) == 5)
        #expect(workspace.openTaskCount(for: a) == 2)
        #expect(workspace.openTaskCount(for: nested) == 2)
        #expect(workspace.openTaskCount(for: b) == 2)
        #expect(workspace.openTaskCount(for: archived) == 0)
        #expect(workspace.attentionCount(for: all) == 1)
        #expect(DuetFloatingTabBar.openTaskText(1) == "1 open task")
        #expect(DuetFloatingTabBar.openTaskText(123) == "123 open tasks")
        #expect(DuetFloatingTabBar.openTaskText(0).isEmpty)
    }

    @Test @MainActor func attentionBadgesFollowTheRootOfANestedTask() throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let everything = try row("ses_all", primary: true)
        let research = try row("ses_research")
        let design = try row("ses_design")
        let parent = try row("ses_parent", parent: research.id, idle: now, viewed: now)
        let reply = try row("ses_reply", parent: parent.id, outcome: "succeeded", idle: now)
        let running = try row("ses_running", parent: design.id, idle: now)
        let asks = try [reply, design].map { session in
            try #require(OCTaskDecision(sessionID: session.id, kind: .form,
                                        raw: ["id": "form_1", "sessionID": .string(session.id)]))
        }
        let permission = try #require(OCTaskDecision(sessionID: reply.id, kind: .permission,
                                                     raw: ["id": "permission_1", "sessionID": .string(reply.id)]))
        workspace.taskDirectory = OCTaskDirectory(sessions: [everything, research, design, parent, reply, running],
                                                  active: [running.id], decisions: [reply.id: [asks[0], permission],
                                                                                   design.id: [asks[1]]])
        workspace.isOnline = true
        workspace.selected = everything
        #expect(workspace.attentionCount(for: everything) == 2)
        #expect(workspace.attentionCount(for: research) == 1)
        #expect(workspace.attentionCount(for: design) == 1)
        #expect(!workspace.hasUnreadWork(in: everything))
        #expect(!workspace.hasUnreadWork(in: research))
        #expect(!workspace.hasUnreadWork(in: design))

        workspace.selected = reply
        #expect(workspace.selectedChannelID == research.id)
        #expect(workspace.attentionCount(for: reply) == 1)
        #expect(!workspace.hasUnreadWork(in: research))
        workspace.selected = everything
        workspace.isOnline = false
        #expect(workspace.attentionCount(for: everything) == 0)
        #expect(!workspace.hasUnreadWork(in: everything))
    }

    @Test @MainActor func aChannelIsUnreadOnlyWhenItsOwnChatHasNews() throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        let read = Date(timeIntervalSince1970: 1_800_000_000), later = read.addingTimeInterval(60)
        let everything = try row("ses_all", idle: read, viewed: read, primary: true)
        let research = try row("ses_research", idle: read, viewed: read)
        // A silent check-in, a finished worker, a failed one and a worker's own helper: none wrote in the channel.
        let check = try row("ses_check", parent: everything.id, outcome: "succeeded", idle: later)
        let done = try row("ses_done", parent: research.id, outcome: "succeeded", idle: later)
        let failed = try row("ses_failed", parent: research.id, outcome: "failed", idle: later)
        let helper = try row("ses_helper", parent: done.id, outcome: "succeeded", idle: later)
        let tasks = [check, done, failed, helper]
        workspace.isOnline = true
        workspace.taskDirectory = OCTaskDirectory(sessions: [everything, research] + tasks, active: [])
        #expect(!workspace.hasUnreadWork(in: everything))
        #expect(!workspace.hasUnreadWork(in: research))
        // The tasks keep their own dots.
        #expect(tasks.allSatisfy { $0.hasUnseenReply })

        // The coordinator passes the result on.
        let told = try row("ses_research", idle: later, viewed: read)
        #expect(workspace.hasUnreadWork(in: told))
        workspace.selected = told
        #expect(!workspace.hasUnreadWork(in: told))

        // The owner marks a task unread to come back to it. Only its own channel shows that.
        workspace.selected = nil
        var raw = done.raw.object
        raw["metadata"] = done.metadata(markedUnread: true)
        let marked = try OCSession(raw: .object(raw))
        workspace.taskDirectory = OCTaskDirectory(sessions: [everything, research, check, marked], active: [])
        #expect(workspace.hasUnreadWork(in: research))
        #expect(!workspace.hasUnreadWork(in: everything))
    }

    @Test @MainActor func boardDiscoveryWaitsForNewWorktreesAndClearsVerifiedHints() async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        let directory = "/fixture/project"
        let worktree = "/fixture/worktree"
        let root = try OCSession(raw: ["id": "ses_root", "location": ["directory": .string(directory)]])
        let child = try row("ses_child", parent: root.id, directory: worktree)
        let idle = try row("ses_unrelated", parent: root.id, directory: directory)
        let form: OCValue = ["id": "frm_fixture", "sessionID": .string(child.id)]
        OCTaskWire.state.withLock {
            $0 = .init(boardSessions: [root.raw, idle.raw])
        }
        workspace.selected = root
        workspace.isOnline = true

        // Establish the normal connected snapshot before delivering form events.
        // Otherwise discovery races the workspace’s initial directory recovery.
        await workspace.refresh()
        #expect(workspace.isOnline && workspace.home == directory)
        await workspace.refreshBoard()
        #expect(workspace.taskDirectory?.channel(for: child.id) == nil)
        OCTaskWire.state.withLock { $0.boardSessions.append(child.raw); $0.forms = [form] }
        workspace.reloadTasks()
        let refresh = workspace.taskRevision
        let epoch = workspace.taskConnectionEpoch
        let stale = await workspace.discoverBoardDecisions(channelID: root.id, epoch: epoch, minimumRevision: refresh)
        #expect(stale == nil)
        #expect(OCTaskWire.state.withLock { $0.locationReads.isEmpty })

        await workspace.refreshBoard()
        #expect(workspace.taskDirectory?.tasks.first(where: { $0.id == child.id })?.status == .idle)
        #expect(OCTaskWire.state.withLock { $0.locationReads.isEmpty })
        let scanIncomplete = await workspace.discoverBoardDecisions(channelID: root.id, epoch: epoch, minimumRevision: refresh)
        #expect(scanIncomplete == false)
        #expect(workspace.attentionCount(for: root) == 0)
        await workspace.refreshBoard()
        #expect(workspace.taskDirectory?.tasks.first(where: { $0.id == child.id })?.status == .needsYou)
        #expect(workspace.attentionCount(for: root) == 1)
        let discoveredLocations = OCTaskWire.state.withLock { $0.locationReads.sorted() }
        #expect(discoveredLocations == [directory, directory, worktree, worktree])
        let initialReads = OCTaskWire.state.withLock { $0.decisionReads }
        // The complete worktree replies already verified the child's request.
        #expect(Set(initialReads) == [root.id])

        workspace.acceptEvent(["type": "form.created", "data": ["form": form]])
        OCTaskWire.state.withLock { $0.forms = []; $0.failedFormSession = child.id }
        await workspace.refreshBoard()
        #expect(workspace.taskDecisionOwners == [child.id])
        #expect(workspace.taskDirectory?.decisionsUnavailable == true)
        // One failed read is asked again before the board says anything.
        #expect(!workspace.missesDecisions && workspace.decisionRecheck != nil)
        #expect(workspace.attentionCount(for: root) == 1)

        OCTaskWire.state.withLock { $0.failedFormSession = nil }
        await workspace.refreshBoard()
        #expect(workspace.taskDecisionOwners.isEmpty)
        #expect(workspace.attentionCount(for: root) == 0)
        #expect(workspace.taskDirectory?.decisionsUnavailable == false)
        #expect(workspace.decisionRecheck == nil)
        #expect(OCTaskWire.state.withLock { $0.locationReads.sorted() } == discoveredLocations)

        func scan() async -> Bool? {
            await workspace.discoverBoardDecisions(channelID: root.id, epoch: epoch, minimumRevision: refresh,
                                                   retries: [.milliseconds(1), .milliseconds(1)])
        }
        OCTaskWire.state.withLock { $0.failedLocation = directory }
        #expect(await scan() == true)
        // A read that works the second time leaves nothing to report.
        OCTaskWire.state.withLock { $0.locationFailures = 1 }
        #expect(await scan() == false)
        // A finished task's folder is often removed. Nothing can be waiting there.
        OCTaskWire.state.withLock { $0.failedLocation = nil; $0.removedLocation = worktree }
        #expect(await scan() == false)
        #expect(workspace.attentionCount(for: root) == 0)
    }

    @Test @MainActor func needsYouKeepsCachedFormsReadOnlyUntilCheckedAfterReconnect() async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        let home = try row("ses_all", primary: true, directory: "/fixture/main")
        let project = try row("ses_project", channel: true, directory: "/fixture/project")
        let form: OCValue = ["id": "frm_old", "sessionID": .string(project.id),
                             "fields": [["key": "day", "type": "string", "title": "Which day?"]]]
        OCTaskWire.state.withLock { $0 = .init(boardSessions: [home.raw, project.raw], forms: [form]) }
        workspace.selected = home
        await workspace.refresh()
        workspace.acceptEvent(["type": "form.created", "data": ["form": form]])
        await workspace.refreshBoard()
        let cached = try #require(OCNeed.all(in: workspace.taskDirectory).first?.decision)
        #expect(workspace.canAnswerTaskDecision(cached))

        workspace.markDisconnected()
        OCTaskWire.state.withLock { $0.forms = []; $0.failBoardList = true }
        await workspace.refresh()
        #expect(workspace.isOnline && !workspace.canAnswerTaskDecision(cached))
        await workspace.refreshBoard()
        #expect(workspace.taskIssue != nil)
        #expect(OCNeed.all(in: workspace.taskDirectory).first?.decision == cached)
        #expect(!workspace.canAnswerTaskDecision(cached))

        OCTaskWire.state.withLock { $0.failBoardList = false; $0.failedFormSession = project.id }
        await workspace.refreshBoard()
        #expect(workspace.taskIssue == nil)
        #expect(OCNeed.all(in: workspace.taskDirectory).first?.decision == cached)
        #expect(!workspace.canAnswerTaskDecision(cached))

        var pending = form
        pending["id"] = "frm_current"
        OCTaskWire.state.withLock { $0.failedFormSession = nil; $0.forms = [pending] }
        await workspace.refreshBoard()
        let current = try #require(OCNeed.all(in: workspace.taskDirectory).first?.decision)
        #expect(current.requestID == "frm_current" && workspace.canAnswerTaskDecision(current))
        #expect(!workspace.canAnswerTaskDecision(cached))
    }

    @Test(arguments: [false, true])
    @MainActor func aFailedWorkerReadLeavesItsCachedRequestReadOnly(reconnect: Bool) async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        let root = try row("ses_root", channel: true, directory: "/fixture/main")
        let child = try row("ses_child", parent: root.id, directory: "/fixture/worktree")
        let form: OCValue = ["id": "frm_old", "sessionID": .string(child.id),
                             "fields": [["key": "day", "type": "string", "title": "Which day?"]]]
        OCTaskWire.state.withLock { $0 = .init(boardSessions: [root.raw, child.raw], forms: [form]) }
        workspace.selected = root
        await workspace.refresh()
        workspace.acceptEvent(["type": "form.created", "data": ["form": form]])
        await workspace.refreshBoard()
        let cached = try #require(OCNeed.all(in: workspace.taskDirectory).first?.decision)
        #expect(workspace.canAnswerTaskDecision(cached))
        #expect(workspace.answerableTaskDecisions(under: root).first?.decision == cached)

        OCTaskWire.state.withLock { $0.forms = []; $0.failedFormSession = child.id }
        if reconnect {
            workspace.markDisconnected()
            await workspace.refresh()
        } else {
            workspace.acceptEvent(["type": "form.replied", "data": ["sessionID": .string(child.id), "requestID": "frm_old"]])
            #expect(workspace.taskDecisionOwners.isEmpty)
        }
        await workspace.refreshBoard()
        #expect(workspace.isOnline && workspace.taskDirectory?.decisionsUnavailable == true)
        #expect(OCNeed.all(in: workspace.taskDirectory).first?.decision == cached)
        #expect(!workspace.canAnswerTaskDecision(cached))
        #expect(workspace.answerableTaskDecisions(under: root).isEmpty)

        var pending = form
        pending["id"] = "frm_current"
        OCTaskWire.state.withLock { $0.failedFormSession = nil; $0.forms = [pending] }
        await workspace.refreshBoard()
        let current = try #require(workspace.answerableTaskDecisions(under: root).first?.decision)
        #expect(current.requestID == "frm_current" && workspace.canAnswerTaskDecision(current))
        #expect(!workspace.canAnswerTaskDecision(cached))
    }

    @Test(arguments: [true, false])
    @MainActor func onlyAnEverythingScanThatChecksTheFailedLocationClearsTheSharedWarning(marked: Bool) async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let home = try row("ses_all", updated: now, primary: true, directory: "/fixture/main")
        let project = try row("ses_project", updated: now, channel: marked, directory: "/fixture/project")
        OCTaskWire.state.withLock { $0 = .init(boardSessions: [home.raw, project.raw], failedLocation: project.directory) }
        workspace.selected = home
        workspace.isOnline = true
        await workspace.refreshBoard()
        let epoch = workspace.taskConnectionEpoch
        let revision = workspace.taskRevision
        let since = now.addingTimeInterval(-86_400)
        let recent = await workspace.discoverBoardDecisions(channelID: nil, epoch: epoch, minimumRevision: revision,
                                                            since: since, retries: [])
        #expect(recent == true && workspace.recentDecisionsIncomplete == true)

        let single = await workspace.discoverBoardDecisions(channelID: home.id, epoch: epoch, minimumRevision: revision, retries: [])
        #expect(single == false && workspace.incompleteDecisionDiscovery)
        let everything = await workspace.discoverBoardDecisions(channelID: nil, epoch: epoch, minimumRevision: revision, retries: [])
        #expect(everything == marked && workspace.recentDecisionsIncomplete == true)

        OCTaskWire.state.withLock { $0.failedLocation = nil }
        let recovered = await workspace.discoverBoardDecisions(channelID: nil, epoch: epoch, minimumRevision: revision,
                                                               since: marked ? nil : since, retries: [])
        #expect(recovered == false && workspace.recentDecisionsIncomplete == false)
        #expect(!workspace.incompleteDecisionDiscovery)
    }

    @Test @MainActor func everythingDiscoveryDeduplicatesLocationsAndStopsOnDisconnect() async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        let everything = try row("ses_all", primary: true, directory: "/fixture/main")
        let project = try row("ses_project", channel: true, directory: "/fixture/project")
        let shared = try row("ses_shared", channel: true, directory: "/fixture/project")
        let worker = try row("ses_worker", parent: project.id, directory: "/fixture/worktree")
        let archived = try row("ses_archived", parent: project.id, archived: true, directory: "/fixture/archived")
        let unmarked = try row("ses_unmarked", directory: "/fixture/unmarked")
        let sameLocation = try row("ses_unmarked_worker", parent: unmarked.id, directory: "/fixture/worktree")
        let rows = [everything, project, shared, worker, archived, unmarked, sameLocation]
        let form: OCValue = ["id": "frm_worker", "sessionID": .string(worker.id)]
        let unrelatedForm: OCValue = ["id": "frm_unrelated", "sessionID": .string(sameLocation.id)]
        OCTaskWire.state.withLock {
            $0 = .init(boardSessions: rows.map(\.raw), forms: [form, unrelatedForm], holdLocations: true)
        }
        workspace.selected = everything
        workspace.isOnline = true
        await workspace.refreshBoard()
        let originalEpoch = workspace.taskConnectionEpoch
        let scan = Task {
            await workspace.discoverBoardDecisions(channelID: nil, epoch: originalEpoch, minimumRevision: workspace.taskRevision)
        }
        defer { scan.cancel() }
        for _ in 0..<100 {
            if OCTaskWire.state.withLock({ $0.locationReads.count }) >= 4 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(OCTaskWire.state.withLock { $0.locationReads.sorted() } == ["/fixture/main", "/fixture/main", "/fixture/project", "/fixture/project"])
        workspace.markDisconnected()
        #expect(await scan.value == nil)
        #expect(workspace.scannedTaskDecisionOwners.isEmpty)

        OCTaskWire.state.withLock { $0.holdLocations = false; $0.locationReads = [] }
        workspace.isOnline = true
        await workspace.discoverBoardDecisions(channelID: nil, epoch: originalEpoch, minimumRevision: workspace.taskRevision)
        #expect(OCTaskWire.state.withLock { $0.locationReads.isEmpty })
        await workspace.refreshBoard()
        await workspace.discoverBoardDecisions(channelID: nil, epoch: workspace.taskConnectionEpoch, minimumRevision: workspace.taskRevision)
        let locations = ["/fixture/main", "/fixture/main", "/fixture/project", "/fixture/project", "/fixture/worktree", "/fixture/worktree"]
        #expect(OCTaskWire.state.withLock { $0.locationReads.sorted() } == locations)
        #expect(Set(workspace.scannedTaskDecisionOwners.keys) == [worker.id])
        await workspace.refreshBoard()
        await workspace.refreshBoard()
        #expect(workspace.attentionCount(for: everything) == 1)
        #expect(workspace.scannedTaskDecisionOwners.isEmpty)
        #expect(OCTaskWire.state.withLock { $0.locationReads.sorted() } == locations)
    }

    @Test @MainActor func boardHistoryReadsStayInsideLoadedFoldersAndDoNotMarkRead() async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "automatic-history-fixture")
        defer { workspace.deactivate() }
        let recent = Date.now
        let root = try row("ses_root", channel: true, directory: "/fixture/root")
        let warm = try row("ses_warm", parent: root.id, updated: recent, directory: "/fixture/warm")
        let cold = try row("ses_cold", parent: root.id, updated: recent, directory: "/fixture/cold")
        OCTaskWire.state.withLock {
            $0 = .init(boardSessions: [root.raw, warm.raw, cold.raw])
            $0.loadedLocations = [["directory": "/fixture/warm"]]
        }
        workspace.selected = root
        workspace.isOnline = true
        await workspace.refreshBoard()

        let first = OCTaskWire.state.withLock { $0.historyRequests }
        #expect(first == [.init(path: "/api/session/ses_warm/message",
                                query: "limit=10&order=desc&type=assistant", capability: "experimental-media-uri")])
        #expect(workspace.taskSteps[warm.id] != nil)
        #expect(workspace.taskSteps[cold.id] == nil)

        workspace.markDisconnected()
        OCTaskWire.state.withLock {
            $0.loadedLocations = [["directory": "/fixture/cold"]]
            $0.historyRequests = []
        }
        workspace.isOnline = true
        await workspace.refreshBoard()
        #expect(OCTaskWire.state.withLock { $0.historyRequests.map(\.path) } == ["/api/session/ses_cold/message"])

        _ = try await workspace.client.history(warm.id, limit: 4)
        #expect(OCTaskWire.state.withLock { $0.historyRequests.last?.path } == "/api/session/ses_warm/message")
        #expect(OCTaskWire.state.withLock { $0.readMarks.isEmpty })
    }

    @Test @MainActor func scrollingAnUncachedRowAfterNativeShutdownDoesNotReopenIt() async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "shutdown-preview-fixture")
        defer { workspace.deactivate() }
        let root = try row("ses_root", channel: true, directory: "/fixture/root")
        let task = try row("ses_evicted", parent: root.id, directory: "/fixture/evicted")
        OCTaskWire.state.withLock {
            $0 = .init(boardSessions: [root.raw, task.raw])
            $0.loadedLocations = [["directory": "/fixture/root"], ["directory": "/fixture/evicted"]]
        }
        workspace.selected = root
        workspace.isOnline = true
        await workspace.refreshBoard()
        let epoch = workspace.taskConnectionEpoch
        #expect(workspace.taskLocationScope?.mayRead(task.directory) == true)
        OCTaskWire.state.withLock { $0.loadedLocations = [["directory": "/fixture/root"]] }
        workspace.acceptEvent(["id": "evt_shutdown", "type": "location.shutdown", "data": [:],
                               "location": ["directory": "/fixture/evicted"]])
        // Scrolling into view is not an open: the row asks for preview only.
        let reader = OCTaskRowReader()
        let key = OCTaskRowReadKey(server: api.scopeID, session: task)
        let scope = try #require(workspace.taskLocationScope)
        let preview = try await reader.read(workspace.client, key: key) { directory in
            workspace.canReadTaskPreview(in: directory)
        }
        #expect(preview == nil)
        #expect(OCTaskWire.state.withLock { $0.historyRequests.isEmpty })
        #expect(scope.mayRead(root.directory) && workspace.taskConnectionEpoch == epoch)
        #expect(OCTaskWire.state.withLock { $0.loadedLocationQueries == [[]] })

        OCTaskWire.state.withLock { $0.loadedLocations = nil }
        await workspace.refreshBoard()
        #expect(!workspace.canReadTaskPreview(in: task.directory))
        #expect(workspace.canReadTaskPreview(in: root.directory))

        OCTaskWire.state.withLock {
            $0.loadedLocations = [["directory": "/fixture/root"], ["directory": "/fixture/evicted"]]
        }
        await workspace.refreshBoard()
        #expect(workspace.canReadTaskPreview(in: task.directory))
    }

    @Test @MainActor func cachedDecisionDoesNotWarmAnEvictedTaskOnReconnect() async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "decision-reconnect-fixture")
        defer { workspace.deactivate() }
        let root = try row("ses_root", channel: true, directory: "/fixture/root")
        let child = try row("ses_child", parent: root.id, directory: "/fixture/child")
        OCTaskWire.state.withLock {
            $0 = .init(boardSessions: [root.raw, child.raw])
            $0.loadedLocations = [["directory": "/fixture/child"]]
            $0.forms = [["id": "frm_current", "sessionID": .string(child.id)]]
        }
        workspace.selected = root
        workspace.isOnline = true
        workspace.scannedTaskDecisionOwners[child.id] = UUID()
        await workspace.refreshBoard()
        #expect(OCNeed.all(in: workspace.taskDirectory).map(\.decision.requestID) == ["frm_current"])

        workspace.markDisconnected()
        OCTaskWire.state.withLock {
            $0.loadedLocations = []
            $0.forms = []
            $0.decisionReads = []
        }
        workspace.isOnline = true
        await workspace.refreshBoard()
        #expect(!OCTaskWire.state.withLock { $0.decisionReads.contains(child.id) })
        #expect(OCNeed.all(in: workspace.taskDirectory).isEmpty)
    }
    @Test(arguments: [1.0, 4.0])
    @MainActor func connectingFindsLoadedRequestsWithoutOpeningClosedTaskFolders(daysAgo: Double) async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func dated(_ session: OCSession, daysAgo: Double) throws -> OCValue {
            guard case var .object(fields) = session.raw else { throw OCError("Invalid fixture.") }
            var time: [String: OCValue] = [:]
            if case let .object(existing) = session.raw["time"] { time = existing }
            time["updated"] = .number(Decimal((now.timeIntervalSince1970 - daysAgo * 86_400) * 1_000))
            fields["time"] = .object(time)
            return .object(fields)
        }
        let everything = try row("ses_all", primary: true, directory: "/fixture/main")
        let project = try row("ses_project", channel: true, directory: "/fixture/project")
        let worker = try row("ses_worker", parent: project.id, directory: "/fixture/worktree")
        let approval = try row("ses_approval", parent: project.id, directory: "/fixture/approval")
        let closed = try row("ses_closed", parent: project.id, directory: "/fixture/closed")
        let quiet = try row("ses_quiet", channel: true, directory: "/fixture/quiet")
        let form: OCValue = ["id": "frm_worker", "sessionID": .string(worker.id)]
        let permission: OCValue = ["id": "per_worker", "sessionID": .string(approval.id)]
        let rows = [try dated(everything, daysAgo: 0), try dated(project, daysAgo: daysAgo),
                    try dated(worker, daysAgo: daysAgo), try dated(approval, daysAgo: daysAgo),
                    try dated(closed, daysAgo: daysAgo), try dated(quiet, daysAgo: 30)]
        OCTaskWire.state.withLock {
            $0 = .init(boardSessions: rows, forms: [form], permissions: [permission])
            $0.loadedLocations = [["directory": "/fixture/worktree"], ["directory": "/fixture/approval"],
                                  ["directory": "/fixture/quiet"]]
        }
        workspace.selected = everything
        workspace.isOnline = true
        await workspace.refreshBoard()
        #expect(workspace.checkingRecentDecisions)
        #expect(workspace.attentionCount(for: project) == 0)
        await workspace.discoverRecentDecisions(epoch: workspace.taskConnectionEpoch, now: now)
        #expect(workspace.recentDecisionsIncomplete == false && workspace.checkingRecentDecisions)
        await workspace.refreshBoard()
        #expect(!workspace.checkingRecentDecisions)
        #expect(workspace.attentionCount(for: project) == 2)
        #expect(Set(OCNeed.all(in: workspace.taskDirectory).map(\.decision.requestID)) == ["frm_worker", "per_worker"])
        let reads = OCTaskWire.state.withLock { Set($0.locationReads) }
        #expect(reads == ["/fixture/worktree", "/fixture/approval"])
        #expect(OCTaskWire.state.withLock { $0.loadedLocationQueries } == [[], [], []])
    }

    @Test @MainActor func emptyLoadedListSkipsStartupReadsWithoutPreventingAnExplicitTaskOpen() async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let profile = UUID().uuidString
        let workspace = OCWorkspace(api: api, profile: profile)
        defer {
            workspace.deactivate()
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let project = try row("ses_project", updated: now, channel: true, directory: "/fixture/project")
        let child = try row("ses_child", parent: project.id, updated: now, directory: "/fixture/child")
        OCTaskWire.state.withLock {
            $0 = .init(boardSessions: [project.raw, child.raw])
            $0.loadedLocations = []
        }
        workspace.select(project, clearingUnread: false)
        workspace.isOnline = true
        await workspace.refreshBoard()
        let epoch = workspace.taskConnectionEpoch
        await workspace.discoverRecentDecisions(epoch: epoch, now: now)
        #expect(workspace.recentDecisionsIncomplete == false)
        #expect(OCTaskWire.state.withLock { $0.locationReads.isEmpty })

        let task = try #require(workspace.taskDirectory?.tasks.first { $0.id == child.id })
        workspace.openTask(task, fromBoard: true)
        #expect(workspace.thread?.id == child.id && workspace.boardThread?.id == project.id)
        OCTaskWire.state.withLock {
            $0.forms = [["id": "frm_open", "sessionID": .string(child.id)]]
            $0.permissions = [["id": "per_open", "sessionID": .string(child.id)]]
        }
        await workspace.refreshBoard()
        #expect(Set(OCNeed.all(in: workspace.taskDirectory).map(\.decision.requestID)) == ["frm_open", "per_open"])
        #expect(OCTaskWire.state.withLock { $0.locationReads.isEmpty })
        #expect(OCTaskWire.state.withLock { $0.loadedLocationQueries } == [[], [], []])
    }

    @Test(arguments: [true, false])
    @MainActor func visibleTasksPanelScansOnlyLoadedFoldersAtLaunchAndReconnect(allChannels: Bool) async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        let project = try row("ses_project", channel: true, directory: "/fixture/project")
        let other = try row("ses_other", channel: true, directory: "/fixture/other")
        let older = Date(timeIntervalSince1970: 1_000_000)
        func worker(_ path: String, in root: OCSession) throws -> OCSession {
            try row("ses_" + path, parent: root.id, updated: older, directory: "/fixture/" + path)
        }
        let first = [try worker("project_first", in: project), try worker("other_first", in: other)]
        let second = [try worker("project_second", in: project), try worker("other_second", in: other)]
        let rows = ([project, other] + first + second).map(\.raw)
        let scope = allChannels ? nil : project.id
        workspace.selected = project
        var previousEpoch: UInt64?

        for (round, loaded) in [first, second].enumerated() {
            if round > 0 { workspace.markDisconnected() }
            OCTaskWire.state.withLock {
                $0 = .init(boardSessions: rows)
                $0.loadedLocations = .array(loaded.map { ["directory": $0.raw["location"]["directory"]] })
                $0.forms = loaded.map { ["id": .string("frm_" + $0.id), "sessionID": .string($0.id)] }
                $0.permissions = loaded.map { ["id": .string("per_" + $0.id), "sessionID": .string($0.id)] }
            }
            workspace.isOnline = true
            await workspace.refreshBoard()
            let epoch = workspace.taskConnectionEpoch
            #expect(previousEpoch != epoch)
            previousEpoch = epoch

            // OCProjectWork issues this scan when the wide Tasks panel mounts or reconnects.
            let result = await workspace.discoverBoardDecisions(channelID: scope, epoch: epoch,
                                                                minimumRevision: workspace.taskRevision, retries: [])
            #expect(result == false)
            await workspace.refreshBoard()

            let expected = allChannels ? loaded : [loaded[0]]
            let expectedReads = expected.compactMap(\.directory).flatMap { [$0, $0] }.sorted()
            let expectedRequests = Set(expected.flatMap { ["frm_" + $0.id, "per_" + $0.id] })
            #expect(OCTaskWire.state.withLock { $0.locationReads.sorted() } == expectedReads)
            #expect(OCTaskWire.state.withLock { $0.loadedLocationQueries } == [[], [], []])
            #expect(Set(OCNeed.all(in: workspace.taskDirectory).map(\.decision.requestID)) == expectedRequests)
        }
    }

    @Test(arguments: ["malformed", "envelope", "partial-status", "partial-header", "next-link", "error"])
    @MainActor func reconnectOpensNoFolderWhileTheListOfOpenFoldersFails(response: String) async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let project = try row("ses_project", updated: now, channel: true, directory: "/fixture/project")
        let child = try row("ses_child", parent: project.id, updated: now, directory: "/fixture/child")
        let form: OCValue = ["id": "frm_child", "sessionID": .string(child.id)]
        let subset: OCValue = [["directory": "/fixture/project"]]
        OCTaskWire.state.withLock {
            $0 = .init(boardSessions: [project.raw, child.raw], forms: [form])
            $0.loadedLocations = subset
            switch response {
            case "malformed": $0.loadedLocations = [["directory": "/fixture/project"], ["directory": ""]]
            case "envelope": $0.loadedLocations = ["data": subset, "cursor": "next"]
            case "partial-status": $0.loadedLocationStatus = 206
            case "partial-header": $0.loadedLocationHeaders = ["Content-Range": "items 0-0/2"]
            case "next-link": $0.loadedLocationHeaders = ["Link": "<https://tasks.invalid/next>; rel=\"next\""]
            default: $0.loadedLocationStatus = 503
            }
        }
        workspace.selected = project
        workspace.isOnline = true
        await workspace.refreshBoard()
        let epoch = workspace.taskConnectionEpoch
        let missed = await workspace.discoverBoardDecisions(channelID: nil, epoch: epoch, minimumRevision: 0, since: now, retries: [.zero])
        #expect(missed == true && workspace.incompleteDecisionDiscovery)
        #expect(OCTaskWire.state.withLock { $0.locationReads.isEmpty && $0.historyRequests.isEmpty })
        #expect(!workspace.canReadTaskPreview(in: child.directory))

        // The list comes back while retrying. Only the open folder is asked, and its question shows up.
        OCTaskWire.state.withLock {
            $0.loadedLocations = [["directory": "/fixture/child"]]
            $0.loadedLocationStatus = 200
            $0.loadedLocationHeaders = [:]
        }
        await workspace.discoverRecentDecisions(epoch: epoch, now: now)
        await workspace.refreshBoard()
        #expect(workspace.recentDecisionsIncomplete == false)
        #expect(OCTaskWire.state.withLock { Set($0.locationReads) } == ["/fixture/child"])
        #expect(OCNeed.all(in: workspace.taskDirectory).map(\.decision.requestID) == ["frm_child"])
    }

    @Test @MainActor func aServerWithoutTheListOfOpenFoldersIsStillAskedForRequests() async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let project = try row("ses_project", updated: now, channel: true, directory: "/fixture/project")
        let child = try row("ses_child", parent: project.id, updated: now, directory: "/fixture/child")
        OCTaskWire.state.withLock {
            $0 = .init(boardSessions: [project.raw, child.raw], forms: [["id": "frm_child", "sessionID": .string(child.id)]])
        }
        workspace.selected = project
        workspace.isOnline = true
        await workspace.refreshBoard()
        await workspace.discoverRecentDecisions(epoch: workspace.taskConnectionEpoch, now: now)
        await workspace.refreshBoard()
        #expect(OCTaskWire.state.withLock { Set($0.locationReads) } == ["/fixture/project", "/fixture/child"])
        #expect(OCNeed.all(in: workspace.taskDirectory).map(\.decision.requestID) == ["frm_child"])
    }

    @Test @MainActor func reconnectChecksTheNewLoadedFoldersInsteadOfReusingThePreviousSnapshot() async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let project = try row("ses_project", updated: now, channel: true, directory: "/fixture/project")
        let child = try row("ses_child", parent: project.id, updated: now, directory: "/fixture/child")
        OCTaskWire.state.withLock {
            $0 = .init(boardSessions: [project.raw, child.raw])
            $0.loadedLocations = [["directory": "/fixture/project"]]
        }
        workspace.selected = project
        workspace.isOnline = true
        await workspace.refreshBoard()
        let firstEpoch = workspace.taskConnectionEpoch
        await workspace.discoverRecentDecisions(epoch: firstEpoch, now: now)
        #expect(OCTaskWire.state.withLock { Set($0.locationReads) } == ["/fixture/project"])

        workspace.markDisconnected()
        OCTaskWire.state.withLock {
            $0.locationReads.removeAll()
            $0.loadedLocations = [["directory": "/fixture/child"]]
            $0.forms = [["id": "frm_after", "sessionID": .string(child.id)]]
        }
        workspace.isOnline = true
        await workspace.refreshBoard()
        let nextEpoch = workspace.taskConnectionEpoch
        #expect(firstEpoch != nextEpoch)
        await workspace.discoverRecentDecisions(epoch: nextEpoch, now: now)
        await workspace.refreshBoard()
        #expect(OCTaskWire.state.withLock { Set($0.locationReads) } == ["/fixture/child"])
        #expect(OCTaskWire.state.withLock { $0.loadedLocationQueries } == [[], [], [], [], []])
        #expect(OCNeed.all(in: workspace.taskDirectory).map(\.decision.requestID) == ["frm_after"])
    }

    @Test @MainActor func startupRetryDoesNotReopenAFolderThatHasClosed() async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let project = try row("ses_project", updated: now, channel: true, directory: "/fixture/project")
        let child = try row("ses_child", parent: project.id, updated: now, directory: "/fixture/child")
        OCTaskWire.state.withLock {
            $0 = .init(boardSessions: [project.raw, child.raw], failedLocation: child.directory)
            $0.loadedLocations = [["directory": "/fixture/child"]]
        }
        workspace.selected = project
        workspace.isOnline = true
        await workspace.refreshBoard()
        OCTaskWire.state.withLock {
            $0.loadedLocationQueries = []
            $0.loadedLocationsOnRetry = []
        }
        await workspace.discoverBoardDecisions(channelID: nil, epoch: workspace.taskConnectionEpoch, minimumRevision: 0,
                                                since: now, retries: [.zero])
        #expect(workspace.recentDecisionsIncomplete == false)
        #expect(OCTaskWire.state.withLock { $0.locationReads } == ["/fixture/child", "/fixture/child"])
        #expect(OCTaskWire.state.withLock { $0.loadedLocationQueries.count } == 2)
    }

    @Test @MainActor func aQueuedDecisionFolderThatShutsDownDoesNotHideItsLoadedNeighbor() async throws {
        let root = try row("ses_root", channel: true, directory: "/a")
        let hold = try row("ses_hold", parent: root.id, directory: "/b")
        let evicted = try row("ses_evicted", parent: root.id, directory: "/c")
        let next = try row("ses_next", parent: root.id, directory: "/d")
        let sessions = [root, hold, evicted, next].map(\.raw)
        let loaded: OCValue = [["directory": "/a"], ["directory": "/b"],
                               ["directory": "/c"], ["directory": "/d"]]
        let (requests, receipt) = AsyncStream<String>.makeStream()
        let server = try await OCQueuedTaskRowServer(started: receipt) { request in
            let parts = URLComponents(string: request)
            let path = parts?.path ?? request
            let location = parts?.queryItems?.first { $0.name == "location[directory]" }?.value
            if let location, path == "/api/form" || path == "/api/permission/request" {
                let decision: OCValue = ["id": path == "/api/form" ? "frm_fixture" : "per_fixture",
                                         "sessionID": location == "/c" ? "ses_evicted" : "ses_next"]
                return (["location": ["directory": .string(location)],
                         "data": location == "/c" || location == "/d" ? [decision] : []],
                        location == "/a" || location == "/b")
            }
            switch path {
            case "/api/session": return (["data": .array(sessions)], false)
            case "/api/session/active": return (["data": [:]], false)
            case "/api/debug/location": return (loaded, false)
            case "/api/session/ses_next/form": return (["data": [["id": "frm_fixture", "sessionID": "ses_next"]]], false)
            case "/api/session/ses_next/permission": return (["data": [["id": "per_fixture", "sessionID": "ses_next"]]], false)
            default: return (["data": []], false)
            }
        }
        defer { receipt.finish(); server.release() }
        let transport = URLSession(configuration: .ephemeral)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:\(server.port.rawValue)")),
                            token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "queued-decision-fixture")
        defer { workspace.deactivate() }
        workspace.selected = root
        workspace.isOnline = true
        await workspace.refreshBoard()
        let scan = Task {
            await workspace.discoverBoardDecisions(channelID: root.id, epoch: workspace.taskConnectionEpoch,
                                                   minimumRevision: workspace.taskRevision, retries: [])
        }
        defer { scan.cancel() }
        let held = try await server.waitForHeld(4, requests: requests, receipt: receipt,
                                                label: "folder", connectionLimit: transport.configuration.httpMaximumConnectionsPerHost)
        #expect(Set(held).count == 4)
        workspace.acceptEvent(["type": "location.shutdown", "location": ["directory": "/c"], "data": [:]])
        server.release()
        #expect(await scan.value == false)
        await workspace.refreshBoard()
        let scannedLocations = server.paths.compactMap {
            URLComponents(string: $0)?.queryItems?.first { $0.name == "location[directory]" }?.value
        }
        #expect(!scannedLocations.contains("/c"))
        #expect(scannedLocations.filter { $0 == "/d" }.count == 2)
        #expect(Set(OCNeed.all(in: workspace.taskDirectory).map(\.decision.requestID)) == ["frm_fixture", "per_fixture"])

        let task = try #require(workspace.taskDirectory?.tasks.first { $0.id == evicted.id })
        workspace.select(root, clearingUnread: false)
        workspace.openTask(task, fromBoard: true)
        #expect(workspace.thread?.id == evicted.id)
        _ = try await workspace.client.history(evicted.id, limit: 4)
        #expect(server.paths.contains { $0.hasPrefix("/api/session/ses_evicted/message?") })
    }

    enum CountScopeChange: Sendable, CaseIterable { case unchanged, shutdown, reply }

    @Test(arguments: CountScopeChange.allCases)
    @MainActor func taskControlsAreReadyWhileAnotherFolderIsStillBeingCounted(change: CountScopeChange) async throws {
        let root = try row("ses_root", channel: true, directory: "/board")
        let worker = try row("ses_worker", parent: root.id, directory: "/board")
        let unrelated = try row("ses_unrelated", channel: true, directory: "/widget-only")
        let sessions = [root, worker, unrelated].map(\.raw)
        let form: OCValue = ["id": "frm_board", "sessionID": "ses_worker"]
        let (requests, receipt) = AsyncStream<String>.makeStream()
        let server = try await OCQueuedTaskRowServer(started: receipt) { request in
            let parts = URLComponents(string: request)
            let path = parts?.path ?? request
            let location = parts?.queryItems?.first { $0.name == "location[directory]" }?.value
            switch path {
            case "/api/session": return (["data": .array(sessions)], false)
            case "/api/session/active": return (["data": ["ses_worker": ["status": "running"]]], false)
            case "/api/debug/location": return ([["directory": "/board"], ["directory": "/widget-only"]], false)
            case "/api/form", "/api/permission/request":
                guard let location else { return (["data": []], false) }
                return (["location": ["directory": .string(location)],
                         "data": path == "/api/form" && location == "/board" ? [form] : []],
                        location == "/widget-only")
            case "/api/session/ses_worker/form": return (["data": [form]], false)
            default: return (["data": []], false)
            }
        }
        defer { receipt.finish(); server.release() }
        let transport = URLSession(configuration: .ephemeral)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:\(server.port.rawValue)")), token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "board-first-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        workspace.selected = root
        workspace.isOnline = true

        let date = Date.now
        let refresh = Task { await workspace.refreshBoard(countsAt: date) }
        defer { refresh.cancel() }
        let held = try await server.waitForHeld(2, requests: requests, receipt: receipt, label: "widget-only",
                                                connectionLimit: transport.configuration.httpMaximumConnectionsPerHost)
        #expect(held.count == 2)
        #expect(workspace.answerableTaskDecisions(under: root).map(\.decision.requestID) == ["frm_board"],
                "The loaded task must be answerable before the unrelated widget reads are released.")
        if change == .shutdown {
            workspace.acceptEvent(["type": "location.shutdown", "location": ["directory": "/board"], "data": [:]])
            #expect(workspace.answerableTaskDecisions(under: root).isEmpty)
        } else if change == .reply {
            workspace.acceptEvent(["type": "form.replied", "data": ["sessionID": "ses_worker", "id": "frm_board"]])
            #expect(workspace.answerableTaskDecisions(under: root).isEmpty)
        }
        server.release()
        let counts = await refresh.value
        if change != .unchanged {
            #expect(counts == nil, "An earlier board receipt must not turn into a stale widget total.")
            #expect(workspace.answerableTaskDecisions(under: root).isEmpty)
        } else {
            #expect(counts?.needs?.current(at: date) == 1)
            #expect(counts?.activity?.current(at: date) == 0)
            #expect(workspace.answerableTaskDecisions(under: root).map(\.decision.requestID) == ["frm_board"])
        }
        let paths = server.paths.compactMap { URLComponents(string: $0) }
        #expect(paths.filter { $0.path == "/api/session" }.count == 1)
        #expect(paths.filter { $0.path == "/api/form" }.count == 2)
        #expect(paths.filter { $0.path == "/api/permission/request" }.count == 2)
        #expect(!paths.contains { $0.path == "/api/session/ses_worker/form" })
    }

    @Test @MainActor func foregroundFindsOnlyTheVisibleChatsWorkersBeforeTheBoard() async throws {
        let root = try row("ses_root", channel: true, directory: "/board")
        let sibling = try row("ses_sibling", channel: true, directory: "/board")
        let worker = try row("ses_worker", parent: root.id, directory: "/worktree")
        let foreign = try row("ses_foreign", parent: sibling.id, directory: "/board")
        let (requests, receipt) = AsyncStream<String>.makeStream()
        let server = try await OCQueuedTaskRowServer(started: receipt) { request in
            let url = URLComponents(string: request)
            let directory = url?.queryItems?.first { $0.name == "location[directory]" }?.value ?? ""
            switch url?.path {
            case "/api/session" where url?.queryItems?.contains(where: { $0.name == "parentID" && $0.value == "ses_root" }) == true:
                return (["data": [worker.raw]], false)
            case "/api/session/ses_worker": return (["data": worker.raw], false)
            case "/api/session/ses_worker/permission":
                return (["data": [["id": "perm_worker", "sessionID": "ses_worker", "action": "shell"]]], false)
            case "/api/session/ses_foreign": return (["data": foreign.raw], false)
            case "/api/session/ses_sibling": return (["data": sibling.raw], false)
            case "/api/debug/location": return ([["directory": "/board"], ["directory": "/worktree"]], false)
            case "/api/permission/request":
                let ask: OCValue = directory == "/board"
                    ? ["id": "perm_foreign", "sessionID": "ses_foreign", "action": "shell"]
                    : ["id": "perm_worker", "sessionID": "ses_worker", "action": "shell"]
                return (["location": ["directory": .string(directory)], "data": [ask]], false)
            default: return (["data": []], false)
            }
        }
        defer { receipt.finish(); server.release() }
        _ = requests
        let transport = URLSession(configuration: .ephemeral)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:\(server.port.rawValue)")),
                            token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "foreground-worker-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        workspace.select(root)
        workspace.refreshVisibleWorkerDecisions()
        await workspace.visibleDecisionScan?.value
        #expect(workspace.taskDirectory == nil && !workspace.isOnline)
        #expect(workspace.answerableTaskDecisions(under: root).map(\.decision.requestID) == ["perm_worker"])
        #expect(workspace.answerableTaskDecisions(under: sibling).isEmpty)
        workspace.acceptEvent(["type": "permission.replied", "data": ["sessionID": "ses_worker", "requestID": "perm_worker"]])
        #expect(workspace.answerableTaskDecisions(under: root).isEmpty)
    }

    @Test @MainActor func ordinaryBoardRefreshDropsAnAnsweredEarlyWorkerCardForAnIdleWorker() async throws {
        let root = try row("ses_root", channel: true, directory: "/board")
        let worker = try row("ses_worker", parent: root.id, directory: "/board")
        let idleWorker = try row("ses_worker", parent: root.id, outcome: "succeeded",
                                  idle: Date(timeIntervalSince1970: 1_800_000_000), directory: "/board")
        let permission: OCValue = ["id": "perm_worker", "sessionID": "ses_worker",
                                   "action": "shell", "resources": ["ls"]]
        let permissionPending = Mutex(true)
        let workerIdle = Mutex(false)
        let (requests, receipt) = AsyncStream<String>.makeStream()
        let server = try await OCQueuedTaskRowServer(started: receipt) { request in
            let parts = URLComponents(string: request)
            let path = parts?.path ?? request
            let currentWorker = workerIdle.withLock { $0 } ? idleWorker : worker
            switch path {
            case "/api/session":
                if parts?.queryItems?.contains(where: { $0.name == "parentID" && $0.value == root.id }) == true {
                    return (["data": [currentWorker.raw]], false)
                }
                return (["data": [root.raw, currentWorker.raw]], false)
            case "/api/session/active":
                return (["data": [:]], false)
            case "/api/debug/location":
                return ([["directory": "/board"]], false)
            case "/api/session/ses_worker":
                return (["data": currentWorker.raw], false)
            case "/api/session/ses_worker/permission":
                let rows: [OCValue] = permissionPending.withLock { $0 } ? [permission] : []
                return (["data": .array(rows)], false)
            case "/api/form":
                return (["location": ["directory": .string("/board")], "data": []], false)
            case "/api/permission/request":
                let rows: [OCValue] = permissionPending.withLock { $0 } ? [permission] : []
                return (["location": ["directory": .string("/board")], "data": .array(rows)], false)
            default:
                return (["data": []], false)
            }
        }
        defer { receipt.finish(); server.release() }
        _ = requests
        let transport = URLSession(configuration: .ephemeral)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:\(server.port.rawValue)")),
                            token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "early-card-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        workspace.select(root)
        workspace.refreshVisibleWorkerDecisions()
        await workspace.visibleDecisionScan?.value
        #expect(workspace.taskDirectory == nil)
        #expect(workspace.answerableTaskDecisions(under: root).map(\.decision.requestID) == ["perm_worker"])

        permissionPending.withLock { $0 = false }
        workerIdle.withLock { $0 = true }
        workspace.isOnline = true
        await workspace.refreshBoard()
        #expect(workspace.taskIssue == nil)
        #expect(workspace.taskDirectory?.tasks.contains { $0.id == worker.id } == true)
        #expect(workspace.answerableTaskDecisions(under: root).isEmpty)
    }

    @Test @MainActor func aVerifiedWorkerApprovalDoesNotWaitForTheTaskPreview() async throws {
        let root = try row("ses_root", channel: true, directory: "/board")
        let worker = try row("ses_worker", parent: root.id, directory: "/board")
        let permission: OCValue = ["id": "perm_worker", "sessionID": "ses_worker", "action": "shell", "resources": ["ls"]]
        let sessions = [root, worker].map(\.raw)
        let (requests, receipt) = AsyncStream<String>.makeStream()
        let server = try await OCQueuedTaskRowServer(started: receipt) { request in
            let path = URLComponents(string: request)?.path ?? request
            switch path {
            case "/api/session": return (["data": .array(sessions)], false)
            case "/api/session/active": return (["data": ["ses_worker": ["status": "running"]]], false)
            case "/api/debug/location": return ([["directory": "/board"]], false)
            case "/api/session/ses_worker/permission": return (["data": [permission]], false)
            case "/api/session/ses_worker/message": return (["data": []], true)
            default: return (["data": []], false)
            }
        }
        defer { receipt.finish(); server.release() }
        let transport = URLSession(configuration: .ephemeral)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:\(server.port.rawValue)")),
                            token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "pending-worker-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        workspace.isOnline = true
        let refresh = Task { await workspace.refreshBoard() }
        defer { refresh.cancel() }
        _ = try await server.waitForHeld(1, requests: requests, receipt: receipt, label: "task preview",
                                         connectionLimit: transport.configuration.httpMaximumConnectionsPerHost)
        let deadline = ContinuousClock.now + .seconds(2)
        while workspace.answerableTaskDecisions(under: root).isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(workspace.answerableTaskDecisions(under: root).map(\.decision.requestID) == ["perm_worker"])
        workspace.acceptEvent(["type": "permission.replied", "data": ["sessionID": "ses_worker", "requestID": "perm_worker"]])
        #expect(workspace.answerableTaskDecisions(under: root).isEmpty)
        server.release()
        await refresh.value
        #expect(workspace.answerableTaskDecisions(under: root).isEmpty)
    }

    @Test(arguments: [false, true])
    @MainActor func anOldDecisionReadCannotRestoreAnAnsweredForm(folderScan: Bool) async throws {
        let root = try row("ses_root", channel: true, directory: "/board")
        let worker = try row("ses_worker", parent: root.id, directory: "/board")
        let sessions = [root, worker].map(\.raw)
        let form: OCValue = ["id": "frm_old", "sessionID": "ses_worker"]
        let formState = Mutex((present: true, hold: false))
        let (requests, receipt) = AsyncStream<String>.makeStream()
        let server = try await OCQueuedTaskRowServer(started: receipt) { request in
            let path = URLComponents(string: request)?.path ?? request
            switch path {
            case "/api/session": return (["data": .array(sessions)], false)
            case "/api/session/active": return (["data": ["ses_worker": ["status": "running"]]], false)
            case "/api/debug/location": return ([["directory": "/board"]], false)
            case "/api/permission/request": return (["location": ["directory": "/board"], "data": []], false)
            case "/api/form", "/api/session/ses_worker/form":
                let state = formState.withLock { $0 }
                return (["location": ["directory": "/board"], "data": state.present ? [form] : []],
                        state.hold && (path == "/api/form") == folderScan)
            default: return (["data": []], false)
            }
        }
        defer { receipt.finish(); server.release() }
        let transport = URLSession(configuration: .ephemeral)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:\(server.port.rawValue)")), token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "stale-decision-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        workspace.isOnline = true
        await workspace.refreshBoard()
        #expect(workspace.answerableTaskDecisions(under: root).map(\.decision.requestID) == ["frm_old"])

        formState.withLock { $0.hold = true }
        let older = Task {
            if folderScan {
                _ = await workspace.discoverBoardDecisions(channelID: root.id, epoch: workspace.taskConnectionEpoch,
                                                           minimumRevision: workspace.taskDirectoryRevision, retries: [])
            } else {
                await workspace.refreshBoard()
            }
        }
        defer { older.cancel() }
        _ = try await server.waitForHeld(1, requests: requests, receipt: receipt, label: "older-decision",
                                         connectionLimit: transport.configuration.httpMaximumConnectionsPerHost)
        formState.withLock { $0 = (false, false) }
        if folderScan {
            // The server already accepted the answer, but its event hasn't
            // reached the app. Only the newer session read knows that.
            await workspace.refreshBoard()
            #expect(workspace.answerableTaskDecisions(under: root).isEmpty)
        } else {
            workspace.acceptEvent(["type": "form.cancelled", "data": ["id": "frm_old", "sessionID": "ses_worker"]])
            #expect(workspace.answerableTaskDecisions(under: root).isEmpty)
        }
        server.release()
        await older.value
        if folderScan { await workspace.refreshBoard() }
        #expect(workspace.answerableTaskDecisions(under: root).isEmpty)
    }

    enum BoardDecisionChange: Sendable, CaseIterable { case answer, reconnect }

    @Test(arguments: BoardDecisionChange.allCases)
    @MainActor func waitingRequestsStayListedWhenDecisionEvidenceChanges(change: BoardDecisionChange) async throws {
        let root = try row("ses_root", channel: true, directory: "/board")
        let worker = try row("ses_worker", parent: root.id, directory: "/board")
        let sessions = [root, worker].map(\.raw)
        let answered: OCValue = ["id": "frm_answered", "sessionID": "ses_worker"]
        let waiting: OCValue = ["id": "frm_waiting", "sessionID": "ses_worker"]
        let formState = Mutex((rows: [answered, waiting], hold: false))
        let (requests, receipt) = AsyncStream<String>.makeStream()
        let server = try await OCQueuedTaskRowServer(started: receipt) { request in
            switch URLComponents(string: request)?.path ?? request {
            case "/api/session": return (["data": .array(sessions)], false)
            case "/api/session/active": return (["data": [:]], false)
            case "/api/debug/location": return ([["directory": "/board"]], false)
            case "/api/session/ses_worker/form":
                let state = formState.withLock { $0 }
                return (["data": .array(state.rows)], state.hold)
            default: return (["data": []], false)
            }
        }
        defer { receipt.finish(); server.release() }
        let transport = URLSession(configuration: .ephemeral)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:\(server.port.rawValue)")),
                            token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "waiting-requests-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        workspace.isOnline = true
        workspace.scannedTaskDecisionOwners[worker.id] = UUID()
        await workspace.refreshBoard()
        #expect(Set(workspace.answerableTaskDecisions(under: root).map(\.decision.requestID)) == ["frm_answered", "frm_waiting"])
        #expect(workspace.scannedTaskDecisionOwners.isEmpty && workspace.taskDecisionOwners.isEmpty)

        formState.withLock { $0.hold = true }
        let older = Task { await workspace.refreshBoard() }
        defer { older.cancel() }
        _ = try await server.waitForHeld(1, requests: requests, receipt: receipt, label: "waiting-requests",
                                         connectionLimit: transport.configuration.httpMaximumConnectionsPerHost)
        let expected: Set<String>
        switch change {
        case .answer:
            expected = ["frm_waiting"]
            formState.withLock { $0 = ([waiting], false) }
            workspace.acceptEvent(["type": "form.replied", "data": ["id": "frm_answered", "sessionID": "ses_worker"]])
        case .reconnect:
            expected = ["frm_answered", "frm_waiting"]
            formState.withLock { $0.hold = false }
            workspace.acceptEvent(["type": "server.connected"])
        }
        #expect(workspace.answerableTaskDecisions(under: root).isEmpty)
        server.release()
        await older.value
        #expect(Set(OCNeed.all(in: workspace.taskDirectory).map(\.decision.requestID)) == expected)
        #expect(workspace.answerableTaskDecisions(under: root).isEmpty)
        await workspace.refreshBoard()
        #expect(Set(workspace.answerableTaskDecisions(under: root).map(\.decision.requestID)) == expected)
    }

    @Test @MainActor func boardDecisionBatchRechecksShutdownBeforeCallingTheNextSession() async throws {
        let root = try row("ses_root", channel: true, directory: "/root")
        let waiting = try (0..<4).map { try row("ses_0\($0)", parent: root.id, directory: "/busy\($0)") }
        let cold = try row("ses_10_cold", parent: root.id, directory: "/cold")
        let neighbor = try row("ses_11_neighbor", parent: root.id, directory: "/neighbor")
        let candidates = waiting + [cold, neighbor]
        let sessions = ([root] + candidates).map(\.raw)
        let loaded = OCValue.array(candidates.compactMap { session in
            session.directory.map { ["directory": .string($0)] }
        })
        let heldIDs = Set(waiting.map(\.id))
        let (requests, receipt) = AsyncStream<String>.makeStream()
        let server = try await OCQueuedTaskRowServer(started: receipt) { request in
            let path = URLComponents(string: request)?.path ?? request
            switch path {
            case "/api/session": return (["data": .array(sessions)], false)
            case "/api/session/active": return (["data": [:]], false)
            case "/api/debug/location": return (loaded, false)
            default:
                let parts = path.split(separator: "/")
                guard parts.count == 4, parts[1] == "session", parts[3] == "permission" || parts[3] == "form" else {
                    return (["data": []], false)
                }
                let id = String(parts[2])
                let isNeighbor = id == neighbor.id
                let decision: OCValue = ["id": parts[3] == "form" ? "frm_neighbor" : "per_neighbor",
                                         "sessionID": .string(id)]
                return (["data": isNeighbor ? [decision] : []], heldIDs.contains(id))
            }
        }
        defer { receipt.finish(); server.release() }
        let configuration = URLSessionConfiguration.ephemeral
        // This fixture deliberately holds all eight HTTP/1.1 requests in the first batch.
        // Match the production transport; the diagnostic control keeps the platform default.
        if ProcessInfo.processInfo.environment["OC_TEST_QUEUE_DEFAULT_CONNECTION_LIMIT"] != "1" {
            configuration.httpMaximumConnectionsPerHost = 12
        }
        let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:\(server.port.rawValue)")),
                            token: "fixture", transport: URLSession(configuration: configuration))
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "queued-session-decisions-fixture")
        defer { workspace.deactivate() }
        for row in candidates { workspace.scannedTaskDecisionOwners[row.id] = UUID() }
        workspace.isOnline = true

        let read = Task { await workspace.refreshBoard() }
        defer { read.cancel() }
        _ = try await server.waitForHeld(8, requests: requests, receipt: receipt,
                                          label: "session-batch", connectionLimit: configuration.httpMaximumConnectionsPerHost)
        workspace.acceptEvent(["type": "location.shutdown", "location": ["directory": "/cold"], "data": [:]])
        server.release()
        await read.value

        #expect(!server.paths.contains { $0.hasPrefix("/api/session/ses_10_cold/") })
        #expect(Set(OCNeed.all(in: workspace.taskDirectory).map(\.decision.requestID)) == ["frm_neighbor", "per_neighbor"])
    }

    @Test @MainActor func aCompletedDecisionIsNotPublishedAfterShutdownWhileANeighborWaits() async throws {
        let root = try row("ses_root", channel: true, directory: "/root")
        let closing = try row("ses_00_closing", parent: root.id, directory: "/closing")
        let firstBatch = try (1...3).map { try row("ses_0\($0)", parent: root.id, directory: "/other\($0)") }
        let neighbor = try row("ses_10_neighbor", parent: root.id, directory: "/neighbor")
        let candidates = [closing] + firstBatch + [neighbor]
        let sessions = ([root] + candidates).map(\.raw)
        let loaded = OCValue.array(candidates.compactMap { session in
            session.directory.map { ["directory": .string($0)] }
        })
        let (requests, receipt) = AsyncStream<String>.makeStream()
        let server = try await OCQueuedTaskRowServer(started: receipt) { request in
            let path = URLComponents(string: request)?.path ?? request
            switch path {
            case "/api/session": return (["data": .array(sessions)], false)
            case "/api/session/active": return (["data": [:]], false)
            case "/api/debug/location": return (loaded, false)
            case "/api/session/ses_00_closing/form":
                return (["data": [["id": "frm_old", "sessionID": "ses_00_closing"]]], false)
            case "/api/session/ses_10_neighbor/form":
                return (["data": [["id": "frm_neighbor", "sessionID": "ses_10_neighbor"]]], true)
            case "/api/session/ses_10_neighbor/permission":
                return (["data": []], true)
            default: return (["data": []], false)
            }
        }
        defer { receipt.finish(); server.release() }
        let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:\(server.port.rawValue)")),
                            token: "fixture", transport: URLSession(configuration: .ephemeral))
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "decision-publication-fixture")
        defer { workspace.deactivate() }
        let stale = try #require(OCTaskDecision(sessionID: closing.id, kind: .form,
                                                raw: ["id": "frm_old", "sessionID": .string(closing.id)]))
        workspace.taskDirectory = OCTaskDirectory(sessions: [root] + candidates, active: [],
                                                  decisions: [closing.id: [stale]])
        workspace.verifiedTaskDecisionOwners = [closing.id]
        for row in candidates { workspace.scannedTaskDecisionOwners[row.id] = UUID() }
        workspace.isOnline = true
        func hint(_ id: String) {
            workspace.acceptEvent(["type": "form.created", "data": ["form": ["id": .string(id),
                                                                            "sessionID": .string(closing.id)]]])
        }
        hint("frm_old")

        let read = Task { await workspace.refreshBoard() }
        defer { read.cancel() }
        let arrived = try await server.waitForHeld(2, requests: requests, receipt: receipt,
                                                   label: "publication", connectionLimit: api.transport.configuration.httpMaximumConnectionsPerHost)
        for path in arrived {
            // The next batch cannot begin until the old form has already returned.
            #expect(path.contains("ses_10_neighbor"))
        }
        #expect(workspace.canAnswerTaskDecision(stale))
        workspace.acceptEvent(["type": "location.shutdown", "location": ["directory": "/closing"], "data": [:]])
        #expect(!workspace.canAnswerTaskDecision(stale))
        hint("frm_later")
        server.release()
        await read.value

        #expect(!workspace.canAnswerTaskDecision(stale))
        #expect(workspace.requestOwners["frm_old"] == nil)
        #expect(workspace.requestOwners["frm_later"]?.sessionID == closing.id)
        let live = try #require(workspace.answerableTaskDecisions(under: root).first?.decision)
        #expect(live.requestID == "frm_neighbor")
        #expect(OCNeed.all(in: workspace.taskDirectory).map(\.decision.requestID) == ["frm_neighbor"])
    }

    @Test @MainActor func slowLocationDoesNotHoldUpQuestionsFromOtherProjects() async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        let slow = try row("ses_slow", primary: true, directory: "/a")
        let root = try row("ses_root", channel: true, directory: "/b")
        let child = try row("ses_worker", parent: root.id, directory: "/c")
        let question: OCValue = ["id": "frm_question", "sessionID": .string(child.id)]
        OCTaskWire.state.withLock {
            $0 = .init(boardSessions: [slow.raw, root.raw, child.raw], forms: [question], heldLocation: slow.directory)
        }
        workspace.selected = slow
        workspace.isOnline = true
        await workspace.refreshBoard()
        let scopes = try #require(workspace.taskDirectory?.decisionLocations(channelID: root.id))
        #expect(scopes == ["/b": [root.id], "/c": [child.id]])
        let scan = Task {
            await workspace.discoverBoardDecisions(channelID: nil, epoch: workspace.taskConnectionEpoch, minimumRevision: workspace.taskRevision)
        }
        defer { scan.cancel() }
        for _ in 0..<150 {
            if workspace.scannedTaskDecisionOwners[child.id] != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(workspace.scannedTaskDecisionOwners[child.id] != nil)
        await workspace.refreshBoard()
        #expect(workspace.attentionCount(for: root) == 1)
        scan.cancel()
        #expect(await scan.value == nil)
    }

    @Test @MainActor func aVisibleCaptionScansNewChildrenAndIgnoresAnOldConnection() throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        workspace.isOnline = true
        let reads = OCTranscriptDecisionReads()
        let first = try row("ses_first", parent: "root"), second = try row("ses_second", parent: "root")
        let epoch = workspace.taskConnectionEpoch
        let initial = OCTranscriptDecisionReads.Scan(epoch: epoch, tasks: [first])
        let expanded = OCTranscriptDecisionReads.Scan(epoch: epoch, tasks: [first, second])
        reads.include(initial, in: workspace)
        let original = try #require(workspace.scannedTaskDecisionOwners[first.id])
        #expect(expanded != initial)
        reads.include(expanded, in: workspace)
        #expect(workspace.scannedTaskDecisionOwners[first.id] == original)
        #expect(workspace.scannedTaskDecisionOwners[second.id] != nil)

        workspace.markDisconnected()
        workspace.isOnline = true
        reads.include(expanded, in: workspace)
        #expect(workspace.scannedTaskDecisionOwners.isEmpty)
        reads.include(.init(epoch: workspace.taskConnectionEpoch, tasks: [first, second]), in: workspace)
        #expect(Set(workspace.scannedTaskDecisionOwners.keys) == [first.id, second.id])
    }

    @Test @MainActor func offlineTaskLinksDoNotResurfaceAnEarlierSuccess() throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        workspace.isOnline = true
        workspace.active = ["busy"]
        workspace.taskJobs["job"] = [try #require(OCTaskJob(["id": "job_1", "sessionID": "job", "status": "running"]))]
        workspace.acceptEvent(["type": "permission.asked", "data": ["id": "req", "sessionID": "waiting"]])
        workspace.markDisconnected()
        workspace.markDisconnected()
        for id in ["busy", "job", "waiting", "finished"] {
            let task = try row(id, parent: "root", outcome: "succeeded")
            let status = workspace.transcriptStatus(for: task, active: false, connected: false, work: workspace.taskWork(task))
            #expect(status == (id == "finished" ? .done : nil))
        }
    }

    @Test @MainActor func aResumedTaskDoesNotShowItsEarlierSuccessWhileDisconnected() throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        let task = try row("busy", parent: "root", outcome: "succeeded")
        let start = OCStartedTasks.Row(id: task.id, title: task.title, session: task, start: nil)
        workspace.isOnline = true
        workspace.active = [task.id]
        for online in [true, false] {
            if !online { workspace.markDisconnected() }
            let work = workspace.taskWork(task)
            let active = workspace.transcriptTaskActive(task.id, active: false, connected: false)
            let status = OCStartedTaskRow.status(start, active: active, hasDecision: false, work: work)
            #expect(OCStartedTaskRow.state(start, status: status, work: work, connected: false) == "Waiting for OpenCode")
            #expect(OCStartedTaskRow.ringStatus(start, status: status, connected: false) == .idle)
            #expect(workspace.transcriptStatus(for: task, active: false, connected: false, work: work) == nil)
        }
    }

    @Test @MainActor func decisionReconciliationKeepsHintsReceivedDuringTheSnapshot() throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        let old: OCValue = ["type": "permission.asked", "data": ["id": "req_old", "sessionID": "ses_old"]]
        let pending: OCValue = ["type": "permission.asked", "data": ["id": "req_pending", "sessionID": "ses_new"]]
        workspace.acceptEvent(old)
        workspace.acceptEvent(pending)
        let observed = workspace.requestOwners
        workspace.acceptEvent(pending)
        workspace.reconcileTaskDecisionHints(observed, valid: ["ses_old", "ses_new"],
                                             verified: ["ses_old", "ses_new"], decisions: [:])
        #expect(workspace.taskDecisionOwners == ["ses_new"])
        workspace.acceptEvent(["type": "session.archived", "data": ["sessionID": "ses_new"]])
        #expect(workspace.taskDecisionOwners.isEmpty)
    }

    @Test @MainActor func viewedObservationStartsOnThreadReconnectAndIdentifiesTheSession() throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = try row("ses_first", idle: now)
        let second = try row("ses_second", idle: now)
        let thread = OCThread(client: workspace.client, session: first, profile: "fixture-" + UUID().uuidString)
        let displayed = try [
            OCMessage(raw: ["id": "msg_reply", "type": "assistant", "finish": "stop",
                            "content": [["type": "text", "text": "The result is ready."]]]),
            OCMessage(raw: ["id": "msg_idle", "type": "idle", "outcome": "succeeded"]),
        ]
        thread.rows = displayed
        workspace.selected = first
        workspace.isOnline = true
        thread.loaded = true
        #expect(OCViewedReply.Observation(workspace: workspace, thread: thread) == nil)

        thread.connected = true
        let beforeSwitch = try #require(OCViewedReply.Observation(workspace: workspace, thread: thread))
        let next = OCThread(client: workspace.client, session: second, profile: "fixture-" + UUID().uuidString)
        next.rows = displayed
        next.loaded = true
        next.connected = true
        workspace.selected = second
        let afterSwitch = try #require(OCViewedReply.Observation(workspace: workspace, thread: next))
        #expect(beforeSwitch.idle == afterSwitch.idle)
        #expect(beforeSwitch != afterSwitch)
    }

    @Test func nativeLaunchRetriesExistingSessionAndMessageWithoutChangingAgentOrModel() async throws {
        OCTaskWire.state.withLock { $0 = .init() }
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let launch = OCTaskLaunch(parentID: "ses_parent", text: "Review the fixture\nKeep both versions.")
        let client = OCSessionClient(api: api)
        await #expect(throws: OCError.self) { try await launch.submit(client) }
        try await launch.submit(client)
        let snapshot = OCTaskWire.state.withLock { $0 }
        #expect(snapshot.creates.count == 2)
        #expect(snapshot.prompts.count == 2)
        #expect(snapshot.creates.allSatisfy {
            $0["id"].string == launch.sessionID && $0["parentID"].string == launch.parentID
                && $0["title"].string == "Review the fixture"
                && $0.object["model"] == nil && $0.object["agent"] == nil
        })
        #expect(snapshot.prompts.allSatisfy { $0["id"].string == launch.messageID && $0["text"].string == launch.text })
    }

    @Test func aNewTaskRunsAsAWorkerWithTheWorkersOwnModel() async throws {
        OCTaskWire.state.withLock { $0 = .init(agents: ["build", "general"]) }
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let launch = OCTaskLaunch(parentID: "ses_parent", text: "Review the fixture")
        await #expect(throws: OCError.self) { try await launch.submit(OCSessionClient(api: api)) }
        let created = try #require(OCTaskWire.state.withLock { $0 }.creates.first)
        #expect(created["agent"] == "general")
        #expect(created["model"] == .null)
        #expect(created["metadata"]["unbound.ownerStart"].string == launch.sessionID)
    }

    @Test func taskProgressResolvesRewindBoundaryOnAnOlderPage() async throws {
        let newer: [OCValue] = [checklist("msg_newer", "Discarded")] + (1..<100).map {
            ["id": .string("msg_recent_\($0)"), "type": "user"]
        }
        OCTaskWire.state.withLock {
            $0 = .init(history: [
                ["data": .array(newer), "cursor": ["next": "older"]],
                ["data": [checklist("msg_boundary", "Reverted"), checklist("msg_older", "Retained")]],
            ])
        }
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let session = try OCSession(raw: ["id": "ses_rewind", "revert": ["messageID": "msg_boundary"]])
        let progress = try await OCTaskProgress.read(OCSessionClient(api: api), session: session)
        #expect(progress.checklist.map(\.content) == ["Retained"])
        #expect(progress.recentTools.map(\.name) == ["todowrite"])
    }

    @Test func taskProgressUsesRewoundModelNotDiscardedSteps() async throws {
        var discarded = checklist("msg_discarded", "Discarded")
        discarded["model"] = ["providerID": "openai", "id": "gpt-6.2-sol"]
        var boundary = checklist("msg_boundary", "Reverted")
        boundary["model"] = ["providerID": "openai", "id": "gpt-6.2-sol"]
        var kept = checklist("msg_kept", "Retained")
        kept["model"] = ["providerID": "openscale", "id": "deepseek/deepseek-v4.1-flash"]
        OCTaskWire.state.withLock {
            $0 = .init(history: [["data": .array([discarded, boundary, kept])]])
        }
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let session = try OCSession(raw: ["id": "ses_rewind_model", "revert": ["messageID": "msg_boundary"]])
        let progress = try await OCTaskProgress.read(OCSessionClient(api: api), session: session)
        #expect(progress.checklist.map(\.content) == ["Retained"])
        #expect(progress.observedModel?.model ==
                OCModelReference(providerID: "openscale", modelID: "deepseek/deepseek-v4.1-flash"))
    }

    @Test(arguments: ["Inventory unchanged.", "No update."])
    func taskProgressReadsOlderReplyWithoutReplacingLatestChecklist(_ tail: String) async throws {
        let newer: [OCValue] = [
            ["id": "msg_quiet", "type": "assistant", "finish": "stop", "content": [
                ["id": "part_quiet_open", "type": "text", "text": "<qui"],
                ["id": "part_quiet_close", "type": "text", "text": "et>No update.</quiet>"],
            ]],
            checklist("msg_newer", "Latest item"),
        ] + (2..<100).map {
            ["id": .string("msg_recent_\($0)"), "type": "user"]
        }
        let older: [OCValue] = [
            checklist("msg_older_checklist", "Earlier item"),
            ["id": "msg_reply", "type": "assistant", "content": [
                ["id": "part_reply", "type": "text", "text": "The last reply: https://github.com/acme/project/pull/12\n\n<qui"],
                ["id": "part_tail", "type": "text", "text": .string("et>\(tail)</quiet>")],
            ]],
            ["id": "msg_earlier_reply", "type": "assistant", "content": [
                ["id": "part_earlier_reply", "type": "text", "text": "The superseded reply"],
            ]],
        ]
        OCTaskWire.state.withLock {
            $0 = .init(history: [
                ["data": .array(newer), "cursor": ["next": "older"]],
                ["data": .array(older)],
            ])
        }
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let session = try row("ses_progress")
        let progress = try await OCTaskProgress.read(OCSessionClient(api: api), session: session)
        #expect(progress.checklist.map(\.content) == ["Latest item"])
        let prose = "The last reply: https://github.com/acme/project/pull/12"
        #expect(progress.lastReply == (tail == "No update." ? prose : prose + "\n\n" + tail))
        #expect(progress.pulls.compactMap { $0.destination?.absoluteString } ==
                ["https://github.com/acme/project/pull/12"])
        #expect(OCTaskWire.state.withLock { $0.history.count } == 0)
    }

    @Test func taskProgressStopsAfterBoundedPagesWhenNoChecklistExists() async throws {
        let reply: OCValue = ["id": "msg_reply", "type": "assistant", "content": [
            ["id": "part_reply", "type": "text", "text": "Latest update"],
        ]]
        let firstPage: [OCValue] = [reply] + (1..<100).map {
            ["id": .string("msg_p0_\($0)"), "type": "user"]
        }
        let fillerPages: [[OCValue]] = (1..<5).map { page in
            (0..<100).map { ["id": .string("msg_p\(page)_\($0)"), "type": "user"] }
        }
        OCTaskWire.state.withLock {
            $0 = .init(history: [
                ["data": .array(firstPage), "cursor": ["next": "p1"]],
                ["data": .array(fillerPages[0]), "cursor": ["next": "p2"]],
                ["data": .array(fillerPages[1]), "cursor": ["next": "p3"]],
                ["data": .array(fillerPages[2]), "cursor": ["next": "p4"]],
                ["data": .array(fillerPages[3])],
            ])
        }
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let progress = try await OCTaskProgress.read(OCSessionClient(api: api), session: try row("ses_long"))
        #expect(progress.checklist.isEmpty)
        #expect(progress.lastReply == "Latest update")
        #expect(OCTaskWire.state.withLock { $0.history.count } == 2)
    }

    @Test func decisionLocationsScansUnmarkedChannelsWhenServerHasNoSidebarMetadata() throws {
        let first = try row("ses_first", directory: "/fixture/first")
        let second = try row("ses_second", directory: "/fixture/second")
        let child = try row("ses_child", parent: first.id, directory: "/fixture/worktree")
        let archived = try row("ses_archived", archived: true, directory: "/fixture/archived")
        let stock = OCTaskDirectory(sessions: [first, second, child, archived], active: [])
        #expect(stock.decisionLocations(channelID: nil) == [
            "/fixture/first": [first.id],
            "/fixture/second": [second.id],
            "/fixture/worktree": [child.id],
        ])
        let marked = try row("ses_marked", channel: true, directory: "/fixture/marked")
        let curated = OCTaskDirectory(sessions: [marked, first, child], active: [])
        #expect(curated.decisionLocations(channelID: nil) == ["/fixture/marked": [marked.id]])
    }

    @Test func theTitleCountsTheStepUnderWay() {
        func position(_ states: [String]) -> OCStepPosition? {
            OCStepPosition(states.enumerated().map { .init(id: $0.offset, content: "Step", status: $0.element) })
        }
        #expect(position(["completed", "cancelled", "in_progress", "pending"])?.current == 2)
        #expect(position(["completed", "cancelled", "in_progress", "pending"])?.total == 3)
        #expect(position(["completed", "pending"])?.current == 2)
        #expect(position(["completed", "completed"]) == nil)
        #expect(position([]) == nil)
    }

    @Test @MainActor func stepWatcherCountsCompletedTodoWritesInsideRunningExecute() throws {
        func executeMessage(innerCalls: [OCValue], status: String = "running") throws -> OCMessage {
            try OCMessage(raw: ["id": "msg_exec", "type": "assistant", "content": [
                ["id": "part_exec", "type": "tool", "name": "execute", "state": [
                    "status": .string(status),
                    "metadata": ["toolCalls": .array(innerCalls)],
                ]],
            ]])
        }
        let empty = try executeMessage(innerCalls: [["tool": "bash", "status": "completed"]])
        #expect(OCStepWatcher.finishedCount(in: empty) == 0)

        let runningTodo = try executeMessage(innerCalls: [["tool": "todowrite", "status": "running"]])
        #expect(OCStepWatcher.finishedCount(in: runningTodo) == 0)

        let firstTodo = try executeMessage(innerCalls: [["tool": "todowrite", "status": "completed"]])
        #expect(OCStepWatcher.finishedCount(in: firstTodo) == 1)

        let secondTodo = try executeMessage(innerCalls: [
            ["tool": "todowrite", "status": "completed"],
            ["tool": "todowrite"],
        ])
        #expect(OCStepWatcher.finishedCount(in: secondTodo) == 2)

        let erroredWithTodo = try executeMessage(innerCalls: [["tool": "todowrite", "status": "completed"]], status: "error")
        #expect(OCStepWatcher.finishedCount(in: erroredWithTodo) == 1)
    }

    @Test(arguments: [false, true]) @MainActor func failedRenameKeepsTheTypedNameUntilRetryOrCancel(cancel: Bool) async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        let session = try row("ses_task")
        let other = try row("ses_other")
        OCTaskWire.state.withLock {
            $0 = .init()
            $0.renameSession = session.raw
            $0.renameStatus = 503
        }

        let typed = "  New name  "
        await #expect(throws: OCError.self) { try await workspace.renameFromAlert(session, to: typed) }
        let retry = workspace.renameText(for: session)
        #expect(retry == typed)
        #expect(workspace.renameText(for: other) == other.displayName)

        if cancel {
            workspace.discardRenameDraft(for: session)
            #expect(workspace.renameText(for: session) == session.displayName)
        } else {
            OCTaskWire.state.withLock { $0.renameStatus = 200 }
            try await workspace.renameFromAlert(session, to: retry)
            let renamed = try await workspace.client.session(session.id)
            #expect(renamed.displayName == "New name")
            #expect(workspace.renameText(for: renamed) == "New name")
        }
    }

    @Test @MainActor func pendingRenameBlocksOtherSavesAndKeepsTheDraft() async throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        let session = try row("ses_task")
        OCTaskWire.state.withLock {
            $0 = .init()
            $0.renameSession = session.raw
            $0.holdRename = true
        }

        let first = Task { try await workspace.renameFromAlert(session, to: "First name") }
        defer { first.cancel() }
        for _ in 0..<100 {
            if OCTaskWire.state.withLock({ !$0.renameTitles.isEmpty }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(OCTaskWire.state.withLock { $0.renameTitles } == ["First name"])

        await #expect(throws: OCError.self) { try await workspace.renameFromAlert(session, to: "Second name") }
        await #expect(throws: OCError.self) { try await workspace.rename(session, to: "Third name") }
        workspace.discardRenameDraft(for: session)
        #expect(workspace.renameText(for: session) == "First name")
        #expect(OCTaskWire.state.withLock { $0.renameTitles } == ["First name"])

        first.cancel()
        await #expect(throws: (any Error).self) { try await first.value }
        #expect(workspace.renameText(for: session) == "First name")
        try await workspace.renameFromAlert(session, to: "Second name")
        #expect(OCTaskWire.state.withLock { $0.renameTitles } == ["First name", "Second name"])
        let renamed = try await workspace.client.session(session.id)
        #expect(renamed.displayName == "Second name")
    }

    @Test @MainActor func stopTaskCanPreserveMediaJobs() async throws {
        OCTaskWire.state.withLock { $0 = .init() }
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        let session = try row("ses_chat")
        let jobs = [
            job("job_shell", session.id, kind: "shell"),
            job("job_image", session.id, kind: "image"),
            job("job_video", session.id, kind: "video"),
        ].compactMap(OCTaskJob.init)
        workspace.taskJobs[session.id] = jobs

        try await workspace.stopTask(session, includeMedia: false)
        let withoutMedia = OCTaskWire.state.withLock { ($0.cancelledJobs, $0.interrupted) }
        #expect(withoutMedia.0 == ["job_shell"])
        #expect(withoutMedia.1 == ["ses_chat"])

        OCTaskWire.state.withLock { $0 = .init() }
        workspace.taskJobs[session.id] = jobs
        try await workspace.stopTask(session)
        let withMedia = OCTaskWire.state.withLock { ($0.cancelledJobs, $0.interrupted) }
        #expect(withMedia.0 == ["job_shell", "job_image", "job_video"])
        #expect(withMedia.1 == ["ses_chat"])
    }

    @Test func aPendingDecisionKeepsRunningTaskActionsSeparateFromItsStatus() throws {
        let task = try row("ses_task", parent: "ses_project")
        let runningJob = try #require(OCTaskJob(job("job_shell", task.id)))
        for (active, work, running) in [(true, OCTaskWork(), true),
                                        (false, OCTaskWork(jobs: [runningJob]), true),
                                        (false, OCTaskWork(), false)] {
            let status = OCTaskStatus(session: task, active: active, hasDecision: true, work: work)
            #expect(status == .needsYou)
            #expect(work.isRunning(active: active) == running)
        }
    }

    @Test @MainActor func stoppingATaskSendsOneInterruptThatLetsAWaitingMessageGoOn() async throws {
        OCTaskWire.state.withLock { $0 = .init() }
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        let session = try row("ses_chat")

        try await workspace.stopTask(session, goesOn: true)
        try await workspace.stopTask(session)
        #expect(OCTaskWire.state.withLock { $0.interrupted } == ["ses_chat", "ses_chat"])
        #expect(OCTaskWire.state.withLock { $0.interruptResumes } == ["true", nil])
    }

    @Test(arguments: [200, 503]) @MainActor func stopTaskAttemptsEveryOperationAndReportsFailures(interruptStatus: Int) async throws {
        OCTaskWire.state.withLock {
            $0 = .init()
            $0.jobCancelStatus = ["job_failed": 503, "job_ended": 404]
            $0.interruptStatus = interruptStatus
        }
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        let session = try row("ses_chat")
        let ids = ["job_failed", "job_ended", "job_last"]
        workspace.taskJobs[session.id] = ids.compactMap { OCTaskJob(job($0, session.id)) }

        do {
            try await workspace.stopTask(session)
            Issue.record("Expected Stop task to report the failed job cancellation.")
        } catch let error as OCError {
            #expect(error.localizedDescription.contains("Couldn’t confirm all background work stopped. OpenCode returned HTTP 503."))
            #expect(error.localizedDescription.contains("Couldn’t confirm the reply stopped.") == (interruptStatus == 503))
            #expect(!error.localizedDescription.contains("job_"))
        }
        #expect(OCTaskWire.state.withLock { $0.cancelledJobs } == ids)
        #expect(OCTaskWire.state.withLock { $0.interrupted } == [session.id])
    }

    private func job(_ id: String, _ session: String, kind: String = "shell", status: String = "running",
                     started: Date? = nil, more: OCValue = .object([:])) -> OCValue {
        var raw: OCValue = ["id": .string(id), "sessionID": .string(session), "kind": .string(kind), "status": .string(status)]
        if let started { raw["time"] = ["started": .number(Decimal(Int(started.timeIntervalSince1970 * 1_000)))] }
        for (key, value) in more.object { raw[key] = value }
        return raw
    }

    private func steps(_ states: String...) -> [OCSessionTodo] {
        states.enumerated().map { .init(id: $0.offset, content: "Step \($0.offset + 1)", status: $0.element) }
    }

    @Test @MainActor func backgroundWorkBelongsToItsChatAndToTheHelperItRuns() throws {
        let jobs = [
            job("one", "main"), job("two", "main", kind: "subagent", more: ["childSessionID": "helper"]),
            job("old", "main", status: "completed"), job("preview", "main", more: ["persistent": true]),
        ].compactMap(OCTaskJob.init)
        let grouped = OCTaskJob.grouped(jobs)
        #expect(grouped["main"]?.map(\.id) == ["one", "two"])
        #expect(grouped["helper"]?.map(\.id) == ["two"])

        // A project's helpers are its tasks, so they aren't also its own work.
        let work = OCTaskWork(jobs: grouped["main"] ?? [])
        #expect(try work.own(of: row("main")).jobs.map(\.id) == ["one"])
        #expect(try work.own(of: row("task", parent: "main")).jobs.count == 2)
        #expect(try OCTaskLiveRow.state(row("main"), work: OCTaskWork(jobs: Array(jobs.prefix(1)))) == .running)
        #expect(try OCTaskLiveRow.state(row("main", outcome: "interrupted"), work: OCTaskWork()) == nil)
    }

    @Test func anEntryLeftBehindByACrashIsNotWork() throws {
        let start = Date(timeIntervalSince1970: 1_798_075_473)
        let now = start.addingTimeInterval(13 * 3_600)
        func helper(_ id: String, _ parent: String = "main", started: Date? = nil) throws -> OCTaskJob {
            try #require(OCTaskJob(job(id, parent, kind: "subagent", started: started ?? start, more: ["childSessionID": .string(id)])))
        }
        func settled(_ jobs: [OCTaskJob], _ sessions: [OCSession], active: Set<String> = []) -> (jobs: [String: [OCTaskJob]], cutOff: Set<String>) {
            OCTaskJob.settled(OCTaskJob.grouped(jobs), sessions: sessions, active: active, now: now)
        }
        let finished = try row("task", parent: "main", outcome: "succeeded", idle: start.addingTimeInterval(5_700))
        let before = try row("task", parent: "main", outcome: "succeeded", idle: start.addingTimeInterval(-60))

        // It was given out again after the crash and finished, but the first entry stayed.
        let stale = try settled([helper("task")], [finished])
        #expect(stale.jobs.isEmpty && stale.cutOff.isEmpty)
        // A new round counts from its own start, not from the leftover.
        let again = now.addingTimeInterval(-120)
        #expect(try settled([helper("task"), helper("task", started: again)], [finished], active: ["task"])
            .jobs["task"]?.map(\.started) == [again])
        // Nobody picked it up again: not working, and not done either.
        let cut = try settled([helper("task")], [before])
        #expect(cut.jobs.isEmpty && cut.cutOff == ["task"])
        #expect(OCTaskStatus(session: before, active: false, hasDecision: false, work: OCTaskWork(cutOff: true)) == .stopped)
        // Running, only just started, and waiting for its own command all count.
        #expect(try settled([helper("task")], [before], active: ["task"]).jobs["task"]?.count == 1)
        #expect(try settled([helper("task", started: now.addingTimeInterval(-5))], [before]).jobs["task"]?.count == 1)
        let command = try #require(OCTaskJob(job("shell", "task", started: start)))
        #expect(try settled([helper("task"), command], [finished]).jobs["task"]?.count == 2)
        // A helper of the helper that was left behind doesn't keep it working.
        let nested = try row("nested", parent: "task", outcome: "succeeded", idle: start.addingTimeInterval(60))
        #expect(try settled([helper("task"), helper("nested", "task")], [finished, nested]).jobs.isEmpty)
    }

    @Test func aTaskWorksWhileSomethingRunsAndIsDoneWhenItEndedByItself() throws {
        let main = try row("main")
        let running = try #require(OCTaskJob(job("one", "task")))
        func status(_ outcome: String, active: Bool = false, _ work: OCTaskWork) throws -> OCTaskStatus {
            OCTaskStatus(session: try row("task", parent: main.id, outcome: outcome), active: active, hasDecision: false, work: work)
        }
        let left = OCTaskWork(steps: steps("completed", "in_progress", "pending", "cancelled"))
        let all = OCTaskWork(steps: steps("completed", "cancelled", "completed"))
        #expect(try status("succeeded", OCTaskWork(jobs: [running])) == .working)
        // It delivered its result and only forgot to tick off its list.
        #expect(try status("succeeded", left) == .done)
        #expect(try status("succeeded", OCTaskWork(steps: left.steps, cutOff: true)) == .stopped)
        #expect(try status("interrupted", left) == .stopped)
        #expect(try status("failed", left) == .failed)
        #expect(try status("succeeded", all) == .done)
        #expect(try status("succeeded", OCTaskWork()) == .done)
        #expect(try status("succeeded", active: true, all) == .working)
        #expect(left.stoppedNote == "1 of 3 steps done, nothing is running")

        // It is in the list as working, and says which step it is on.
        let task = try row("task", parent: main.id, outcome: "succeeded")
        let directory = OCTaskDirectory(sessions: [main, task], active: [],
                                        work: [task.id: OCTaskWork(steps: left.steps, jobs: [running])])
        #expect(directory.tasks.first?.stateLabel == "Working, step 2 of 3")
        #expect(directory.tasks.first?.line(reply: "A long answer.") == "Step 2")
    }

    @Test func theOwnerCanCloseATaskThatHasStepsLeft() throws {
        func task(idle: Int, metadata: OCValue) throws -> OCSession {
            try OCSession(raw: ["id": "task", "title": "Task", "parentID": "main", "outcome": "interrupted", "metadata": metadata,
                                "time": ["idle": .number(Decimal(idle)), "viewed": .number(Decimal(idle))]])
        }
        let left = OCTaskWork(steps: steps("completed", "pending"))
        let open = try task(idle: 5, metadata: ["unbound.keepOpen": 5, "other": "stays"])
        let closed = try task(idle: 5, metadata: open.metadataMarkedDone)
        #expect(OCTaskStatus(session: closed, active: false, hasDecision: false, work: left) == .done)
        #expect(!closed.needsReview)
        #expect(closed.canKeepOpen)
        #expect(closed.raw["metadata"]["other"].string == "stays")
        #expect(closed.raw["metadata"].object.count == 2)
        // It ran again after the mark, and reopening it takes the mark away.
        #expect(try OCTaskStatus(session: task(idle: 9, metadata: closed.raw["metadata"]), active: false,
                                 hasDecision: false, work: left) == .stopped)
        #expect(try !task(idle: 5, metadata: closed.metadata(keptOpen: true)).isMarkedDone)
    }

    @Test func theOwnerCanReopenATaskThatNeverRan() throws {
        func task(_ metadata: OCValue) throws -> OCSession {
            try OCSession(raw: ["id": "task", "title": "Task", "parentID": "main", "metadata": metadata, "time": ["created": 3]])
        }
        let closed = try task(task([:]).metadataMarkedDone)
        #expect(closed.isMarkedDone && closed.canKeepOpen)
        let open = try task(closed.metadata(keptOpen: true))
        #expect(!open.isMarkedDone && !open.canKeepOpen && open.raw["metadata"].object.isEmpty)
    }

    @Test func aResultThatHasBeenReadyForADayCanWait() throws {
        let main = try row("main")
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let fresh = try row("fresh", parent: main.id, outcome: "succeeded", idle: now.addingTimeInterval(-3_600))
        let old = try row("old", parent: main.id, outcome: "succeeded", idle: now.addingTimeInterval(-100_000))
        let rows = OCTaskDirectory(sessions: [main, fresh, old], active: [])
            .visibleRows(channelID: main.id, all: true, query: "", now: now, calendar: .current)
        #expect(rows.important.map(\.id) == [fresh.id])
        #expect(rows.canWait.map(\.id) == [old.id])
    }

    @Test func aRowSaysOneSentence() {
        #expect(OCTaskRecord.firstSentence("The list is sorted. It has 3 parts.") == "The list is sorted.")
        #expect(OCTaskRecord.firstSentence("No full stop") == "No full stop")
        #expect(OCTaskRecord.firstSentence(nil) == nil)
    }

    @Test func stepsAreReadForRecentAndRunningTasksOnce() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let main = try row("main", updated: now)
        let recent = try row("recent", parent: main.id, updated: now.addingTimeInterval(-60))
        let quiet = try row("quiet", parent: main.id, updated: now.addingTimeInterval(-600_000))
        let running = try row("running", parent: main.id, updated: now.addingTimeInterval(-700_000))
        let all = [main, recent, quiet, running]
        #expect(OCTaskStepsRead.wanted(all, running: [running.id], known: [:], now: now).map(\.id) == [recent.id, running.id])
        let known = [recent.id: OCTaskStepsRead(key: .init(recent), steps: [])]
        #expect(OCTaskStepsRead.wanted(all, running: [running.id], known: known, now: now).map(\.id) == [running.id])
        let changed = try row("recent", parent: main.id, updated: now)
        #expect(OCTaskStepsRead.wanted([main, changed], running: [], known: known, now: now).map(\.id) == [recent.id])
    }

    @Test @MainActor func theProjectChatShowsItsCurrentTasksAndCounts() throws {
        let main = try row("main"), other = try row("other")
        let busy = try row("busy", parent: main.id), asks = try row("asks", parent: main.id)
        let elsewhere = try row("elsewhere", parent: other.id)
        let question = try #require(OCTaskDecision(sessionID: asks.id, kind: .form, raw: ["id": "form", "sessionID": .string(asks.id)]))
        let directory = OCTaskDirectory(sessions: [main, other, busy, asks, elsewhere], active: [busy.id, elsewhere.id],
                                        decisions: [asks.id: [question]])
        // The one that waits for the owner comes first, and other projects stay out.
        #expect(OCCurrentTasks.tasks(in: directory, channelID: main.id).map(\.id) == [asks.id, busy.id])
        #expect(OCCurrentTasks.tasks(in: nil, channelID: main.id).isEmpty)
        #expect(OCChatHeader.counts(directory.tasks.filter { $0.channel.id == main.id }) == "1 working, 1 needs you")
        #expect(OCChatHeader.counts([]) == nil)
    }

    @Test @MainActor func theCurrentTasksPopoverOnlyReportsAnEmptyListWhileOnline() {
        #expect(OCCurrentTasks.emptyMessage(isOnline: true, hasCurrentTasks: false) == String(localized: "Nothing is running"))
        #expect(OCCurrentTasks.emptyMessage(isOnline: false, hasCurrentTasks: false) == String(localized: "Offline"))
        #expect(OCCurrentTasks.emptyMessage(isOnline: false, hasCurrentTasks: true) == String(localized: "Offline"))
        #expect(OCCurrentTasks.emptyMessage(isOnline: true, hasCurrentTasks: true) == nil)
    }

    @Test func theClickThatClosesAPopUpDoesNotOpenItAgain() {
        var popUp = OCPopUp()
        popUp.toggle()
        #expect(popUp.isShown)
        popUp.isShown = false
        popUp.toggle()
        #if os(macOS)
        #expect(!popUp.isShown)
        #else
        #expect(popUp.isShown)
        #endif
    }

    @Test @MainActor func thePopUpListsWhatFinishedToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_790_000_000) // Early afternoon in UTC
        let main = try row("main"), other = try row("other")
        let hours: [Double] = [1, 2, 3, 4, 30]
        let done = try hours.map { try row("done\(Int($0))", parent: main.id, outcome: "succeeded", updated: now.addingTimeInterval(-$0 * 3600)) }
        let elsewhere = try row("elsewhere", parent: other.id, outcome: "succeeded", updated: now)
        let busy = try row("busy", parent: main.id, updated: now)
        let records = OCTaskDirectory(sessions: [main, other, elsewhere, busy] + done.reversed(), active: [busy.id])
        let finished = records.tasks.filter { $0.status == .done }.map(\.id)
        let shown = OCCurrentTasks.finished(in: records, channelID: main.id, now: now, calendar: calendar).map(\.id)
        #expect(finished.contains("done30"))
        #expect(shown == ["done1", "done2", "done3"])
        #expect(OCCurrentTasks.finished(in: nil, channelID: main.id).isEmpty)
    }

    @Test func thePageShowsNineTasksAroundThisOne() throws {
        let main = try row("main")
        let tasks = try (0..<14).map { try row("task\($0)", parent: main.id) }
        let records = tasks.map { OCTaskRecord(session: $0, channel: main, status: .idle, decision: nil) }
        func bars(_ index: Int) -> [String] {
            OCTaskProgressNavigation(boardSections: [.init(id: "canWait", title: "Can wait", rows: records)], selectedID: tasks[index].id)
                .bars().map(\.task.id)
        }
        #expect(bars(0) == tasks[0..<9].map(\.id))
        #expect(bars(7) == tasks[3..<12].map(\.id))
        #expect(bars(13) == tasks[5..<14].map(\.id))
        #expect(OCTaskProgressNavigation(boardSections: [.init(id: "canWait", title: "Can wait", rows: records)],
                                         selectedID: "ses_missing").bars().isEmpty)
    }

    @Test(arguments: ["succeeded", "interrupted", "failed"])
    func theCoordinatorSettlesFinishedTasks(outcome: String) throws {
        func task(_ outcome: String, idle: Int, settled: Int?, parent: String? = "main", decision: Bool = false) throws -> OCTaskRecord {
            var raw: OCValue = ["id": "task", "title": "Task", "outcome": .string(outcome),
                                "time": ["idle": .number(Decimal(idle)), "viewed": 1]]
            if let parent { raw["parentID"] = .string(parent) }
            if let settled { raw["metadata"] = ["unbound.resolved": .number(Decimal(settled))] }
            let session = try OCSession(raw: raw)
            return OCTaskRecord(session: session, channel: session,
                                status: .init(session: session, active: false, hasDecision: decision), decision: nil)
        }
        let unmarked: OCTaskStatus = switch outcome {
        case "succeeded": .done
        case "interrupted": .stopped
        default: .failed
        }
        #expect(try task(outcome, idle: 5, settled: nil).status == unmarked)
        #expect(try task(outcome, idle: 5, settled: nil).isOpen)
        // The list never disagrees with the coordinator, whatever the outcome or the steps say.
        // Only a task that was stopped still says so, and can go on.
        let end: OCTaskStatus = outcome == "interrupted" ? .stopped : .done
        #expect(try task(outcome, idle: 5, settled: 5).status == end)
        #expect(try !task(outcome, idle: 5, settled: 5).isOpen)
        let settled = try task(outcome, idle: 5, settled: 5).session
        #expect(end.displayTitle(for: settled) == (outcome == "interrupted" ? "Stopped" : "Done"))
        #expect(OCTaskStatus(session: settled, active: false, hasDecision: false,
                             work: OCTaskWork(steps: steps("completed", "pending"))) == end)
        // It ran again after the mark.
        #expect(try task(outcome, idle: 9, settled: 5).status == unmarked)
        #expect(try task(outcome, idle: 9, settled: 5).isOpen)
        #expect(try task(outcome, idle: 5, settled: 5, decision: true).status == .needsYou)
        #expect(try task(outcome, idle: 5, settled: 5, decision: true).isOpen)
        // Only tasks can be settled. A project's own replies stay unread until they are read.
        #expect(try task("succeeded", idle: 5, settled: 5, parent: nil).session.hasUnseenReply)
    }

    @Test func aStoppedTaskTheCoordinatorSettledRestsWithTheFinishedOnes() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let main = try row("main")
        let session = try OCSession(raw: ["id": "task", "title": "Task", "parentID": "main", "outcome": "interrupted",
                                          "metadata": ["unbound.resolved": 1_800_000_000_000],
                                          "time": ["idle": 1_800_000_000_000, "updated": 1_800_000_000_000]])
        let rows = OCTaskDirectory(sessions: [main, session], active: [])
            .visibleRows(channelID: nil, all: true, query: "", now: now, calendar: .current)
        #expect(rows.open.isEmpty && rows.resolved.map(\.id) == ["task"])
        #expect(OCTaskSection.groups(rows, mode: .status, byChannel: false, now: now, calendar: .current).map(\.id) == ["resolved"])
        // The server cut this one off, so it still needs someone.
        let cut = OCTaskDirectory(sessions: [main, session], active: [], work: ["task": OCTaskWork(cutOff: true)])
        #expect(cut.tasks.first?.isOpen == true)
    }

    @Test func renamingOrReadingATaskKeepsItsTimeAndPlace() throws {
        let main = try row("main")
        let early = Date(timeIntervalSince1970: 1_700_000_000), late = Date(timeIntervalSince1970: 1_700_003_600)
        let touched = Date(timeIntervalSince1970: 1_800_000_000)
        for outcome in ["succeeded", "failed", "interrupted"] {
            let older = try row("older", parent: "main", outcome: outcome, idle: early, updated: touched)
            let newer = try row("newer", parent: "main", outcome: outcome, idle: late, updated: late)
            let directory = OCTaskDirectory(sessions: [main, older, newer], active: [])
            #expect(directory.tasks.map(\.id) == ["newer", "older"])
            #expect(directory.tasks.last?.changedAt == early)
        }
        let working = try row("busy", parent: "main", idle: early, updated: touched)
        #expect(OCTaskDirectory(sessions: [main, working], active: ["busy"]).tasks.first?.changedAt == touched)
    }

    @Test @MainActor func aConversationMarkedUnreadStaysUnreadWhileItIsOpen() throws {
        let api = try fixtureAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        func chat(idle: Int?, metadata: OCValue, parent: String? = nil) throws -> OCSession {
            var time: OCValue = ["created": 1, "viewed": 5]
            if let idle { time["idle"] = .number(Decimal(idle)) }
            var raw: OCValue = ["id": "chat", "title": "Chat", "outcome": "succeeded", "metadata": metadata, "time": time]
            if let parent { raw["parentID"] = .string(parent) }
            return try OCSession(raw: raw)
        }
        let read = try chat(idle: 5, metadata: ["other": "stays"])
        #expect(!read.hasUnseenReply)
        let marked = try chat(idle: 5, metadata: read.metadata(markedUnread: true))
        #expect(marked.isMarkedUnread && marked.hasUnseenReply && !marked.hasNewReply)
        #expect(marked.raw["metadata"]["other"].string == "stays")
        #expect(OCUnreadDivider.boundary(session: marked, messages: []) == nil)

        // An open conversation shows its dot only when the owner asked for it.
        workspace.isOnline = true
        workspace.selected = marked
        #expect(workspace.hasUnreadWork(in: marked))
        #expect(try !workspace.hasUnreadWork(in: chat(idle: 9, metadata: .null)))

        // A conversation without a reply can be marked, and a later reply is judged on its own.
        #expect(try chat(idle: nil, metadata: chat(idle: nil, metadata: .null).metadata(markedUnread: true)).isMarkedUnread)
        #expect(try !chat(idle: 9, metadata: marked.raw["metadata"]).isMarkedUnread)
        #expect(marked.metadata(markedUnread: false).object.count == 1)

        // A task the coordinator settled waits for review again, until it is marked as done.
        let task = try chat(idle: 5, metadata: ["unbound.resolved": 5, "unbound.unread": 5], parent: "main")
        #expect(task.needsReview)
        let done = try chat(idle: 5, metadata: task.metadataMarkedDone, parent: "main")
        #expect(done.isMarkedDone && !done.hasUnseenReply && !done.needsReview)

        // Marked unread after that, it is up for review and still done once it is read.
        let again = try chat(idle: 5, metadata: done.metadata(markedUnread: true), parent: "main")
        #expect(again.needsReview)
        #expect(OCTaskStatus(session: again, active: false, hasDecision: false) == .done)
        let reread = try chat(idle: 5, metadata: again.metadata(markedUnread: false), parent: "main")
        #expect(reread.isMarkedDone && !reread.needsReview)
    }

    @Test func theOwnerKeepsAFinishedTaskOpen() throws {
        func task(idle: Int, metadata: OCValue, parent: String? = "main") throws -> OCSession {
            var raw: OCValue = ["id": "task", "title": "Task", "outcome": "succeeded", "metadata": metadata,
                                "time": ["idle": .number(Decimal(idle)), "viewed": .number(Decimal(idle))]]
            if let parent { raw["parentID"] = .string(parent) }
            return try OCSession(raw: raw)
        }
        let resolved = try task(idle: 5, metadata: ["unbound.resolved": 5, "other": "stays"])
        #expect(!resolved.needsReview)
        #expect(resolved.canKeepOpen)

        // The owner's mark wins over the coordinator's, and nothing else is lost.
        let kept = try task(idle: 5, metadata: resolved.metadata(keptOpen: true))
        #expect(kept.needsReview)
        #expect(!kept.hasUnseenReply)
        #expect(!kept.canKeepOpen)
        #expect(kept.raw["metadata"]["other"].string == "stays")
        #expect(OCTaskRecord(session: kept, channel: kept, status: .done, decision: nil).isOpen)

        let done = try task(idle: 5, metadata: kept.metadata(keptOpen: false))
        #expect(!done.needsReview)
        #expect(done.raw["metadata"].object.count == 2)

        // It ran again after the mark, so the new result stands on its own.
        #expect(try !task(idle: 9, metadata: kept.raw["metadata"]).isKeptOpen)
        // A project's own conversation is not a task.
        #expect(try !task(idle: 5, metadata: kept.raw["metadata"], parent: nil).isKeptOpen)
    }

    private func checklist(_ id: String, _ title: String) -> OCValue {
        ["id": .string(id), "type": "assistant", "content": [
            ["id": .string("tool_" + id), "type": "tool", "name": "todowrite", "state": [
                "status": "completed", "input": ["todos": [["content": .string(title), "status": "completed"]]]
            ]],
        ]]
    }

    private func fixtureAPI() throws -> OCAPI {
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [OCTaskWire.self]
        return try OCAPI(baseURL: #require(URL(string: "https://tasks.invalid")), token: "fixture",
                         transport: URLSession(configuration: transport))
    }

    private func scratchDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }

    private func row(_ id: String, parent: String? = nil, outcome: String? = nil, archived: Bool = false,
                     idle: Date? = nil, updated: Date? = nil, viewed: Date? = nil, primary: Bool = false,
                     channel: Bool = false, directory: String? = nil) throws -> OCSession {
        var raw: OCValue = ["id": .string(id), "title": .string(id)]
        if let parent { raw["parentID"] = .string(parent) }
        if let outcome { raw["outcome"] = .string(outcome) }
        var time: [String: OCValue] = [:]
        if archived { time["archived"] = 1 }
        time["idle"] = idle.map { .number(Decimal(Int($0.timeIntervalSince1970 * 1_000))) }
        time["updated"] = updated.map { .number(Decimal(Int($0.timeIntervalSince1970 * 1_000))) }
        time["viewed"] = viewed.map { .number(Decimal(Int($0.timeIntervalSince1970 * 1_000))) }
        raw["time"] = .object(time)
        if primary || channel { raw["metadata"] = OCSidebarPresentation(primary: primary).metadata() }
        if let directory { raw["location"] = ["directory": .string(directory)] }
        return try OCSession(raw: raw)
    }
}

final class OCTaskWire: URLProtocol {
    struct HistoryRequest: Equatable, Sendable {
        let path, query: String
        let capability: String?
    }

    struct State: Sendable {
        var historyRequests: [HistoryRequest] = []
        var readMarks: [String] = []
        var creates: [OCValue] = []
        var createdSessions: [String: OCValue] = [:]
        var prompts: [OCValue] = []
        var promptStatuses: [Int] = []
        var history: [OCValue] = []
        var boardSessions: [OCValue] = []
        var failBoardList = false
        var forms: [OCValue] = []
        var permissions: [OCValue] = []
        var failedFormSession: String?
        var locationReads: [String] = []
        var loadedLocations: OCValue?
        var loadedLocationsOnRetry: OCValue?
        var loadedLocationStatus = 200
        var loadedLocationHeaders: [String: String] = [:]
        var loadedLocationQueries: [[String]] = []
        var holdLocations = false
        var heldLocation: String?
        var failedLocation: String?
        /// How often `failedLocation` still fails. Nil means always.
        var locationFailures: Int?
        var removedLocation: String?
        var decisionReads: [String] = []
        var agents: [String] = []
        var cancelledJobs: [String] = []
        var jobCancelStatus: [String: Int] = [:]
        var interrupted: [String] = [], interruptResumes: [String?] = []
        var interruptStatus = 200
        var renameSession: OCValue?
        var renameStatus = 200
        var holdRename = false
        var renameTitles: [OCValue] = []
    }

    static let state = Mutex(State())

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "tasks.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let status: Int
        let response: OCValue
        var headers = ["Content-Type": "application/json"]
        if request.httpMethod == "POST", url.path == "/api/rpc/unbound.quiet-view/unread", let body,
           body["input"]["sessions"].array.count <= 32 {
            status = 200
            var output: [String: OCValue] = [:]
            for request in body["input"]["sessions"].array {
                guard let id = request["id"].string, request["viewed"] == 5 else { continue }
                if id.hasPrefix("rpc-quiet-"), request["idle"] == 30 { output[id] = "quiet" }
                if id == "rpc-visible", request["idle"] == 30 { output[id] = "visible" }
                if id == "rpc-pending", request["idle"] == 5 { output[id] = "visible" }
            }
            response = ["output": .object(output)]
        } else if request.httpMethod == "POST", request.url?.path == "/api/session", let body {
            response = Self.state.withLock { state in
                state.creates.append(body)
                let id = body["id"].string ?? ""
                if let existing = state.createdSessions[id] { return ["data": existing] }
                let created: OCValue = ["id": body["id"], "parentID": body["parentID"], "title": body["title"]]
                state.createdSessions[id] = created
                return ["data": created]
            }
            status = 200
        } else if request.httpMethod == "POST", url.path.hasSuffix("/prompt"), let body {
            status = Self.state.withLock { state in
                state.prompts.append(body)
                let count = state.prompts.count
                return state.promptStatuses.isEmpty ? (count == 1 ? 503 : 409)
                    : state.promptStatuses[min(count - 1, state.promptStatuses.count - 1)]
            }
            if status == 200 {
                let sessionID = url.deletingLastPathComponent().lastPathComponent
                response = ["data": ["id": body["id"], "sessionID": .string(sessionID), "type": "user",
                                     "payload": ["text": body["text"]]]]
            } else {
                response = ["message": "No prompt receipt"]
            }
        } else if url.path == "/api/agent" {
            status = 200
            response = ["data": .array(Self.state.withLock { $0.agents }.map { ["id": .string($0)] })]
        } else if request.httpMethod == "GET", url.path == "/api/session/ses_parent", !Self.state.withLock({ $0.agents }).isEmpty {
            status = 200
            response = ["data": ["id": "ses_parent", "location": ["directory": "/fixture"]]]
        } else if url.path == "/api/location" {
            status = 200
            response = Self.state.withLock { ["directory": $0.boardSessions.first?["location"]["directory"] ?? .null] }
        } else if request.httpMethod == "GET", url.path == "/api/session" {
            let rootsOnly = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .contains { $0.name == "parentID" && $0.value == "null" } == true
            (status, response) = Self.state.withLock {
                if $0.failBoardList, !rootsOnly { return (503, ["message": "Fixture task inventory unavailable"]) }
                return (200, ["data": .array($0.boardSessions)])
            }
        } else if url.path == "/api/session/active" {
            status = 200
            response = ["data": .object([:])]
        } else if url.path == "/api/debug/location" {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name) ?? []
            let snapshot = Self.state.withLock {
                $0.loadedLocationQueries.append(query)
                let loaded = $0.loadedLocationQueries.count == 1 ? $0.loadedLocations : ($0.loadedLocationsOnRetry ?? $0.loadedLocations)
                return ($0.loadedLocationStatus, loaded, $0.loadedLocationHeaders)
            }
            status = snapshot.1 == nil ? 404 : snapshot.0
            response = snapshot.1 ?? ["message": "No loaded-location inventory"]
            headers.merge(snapshot.2) { _, value in value }
        } else if url.path == "/api/form" || url.path == "/api/permission/request" {
            let directory = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "location[directory]" }?.value ?? ""
            let hold = Self.state.withLock {
                $0.locationReads.append(directory)
                return $0.holdLocations || $0.heldLocation == directory
            }
            if hold { return }
            (status, response) = Self.state.withLock {
                if $0.removedLocation == directory { return (404, ["_tag": "LocationNotFoundError", "message": "Location not found"]) }
                if $0.failedLocation == directory, url.path == "/api/form", $0.locationFailures != 0 {
                    $0.locationFailures = $0.locationFailures.map { $0 - 1 }
                    return (503, ["message": "Fixture location unavailable"])
                }
                let requests = url.path == "/api/form" ? $0.forms : $0.permissions
                return (200, ["location": ["directory": .string(directory)], "data": .array(requests)])
            }
        } else if url.path.hasSuffix("/form") || url.path.hasSuffix("/permission") {
            let id = url.deletingLastPathComponent().lastPathComponent
            (status, response) = Self.state.withLock {
                $0.decisionReads.append(id)
                let isForm = url.path.hasSuffix("/form")
                if isForm, $0.failedFormSession == id { return (503, ["message": "Fixture form read unavailable"]) }
                let requests = isForm ? $0.forms : $0.permissions
                return (200, ["data": .array(requests.filter { $0["sessionID"].string == id })])
            }
        } else if request.httpMethod == "POST", url.path.hasPrefix("/api/experimental/job/"), url.path.hasSuffix("/cancel") {
            let id = url.deletingLastPathComponent().lastPathComponent
            status = Self.state.withLock {
                $0.cancelledJobs.append(id)
                return $0.jobCancelStatus[id] ?? 200
            }
            response = [:]
        } else if request.httpMethod == "POST", url.path.hasSuffix("/interrupt") {
            let id = url.deletingLastPathComponent().lastPathComponent
            status = Self.state.withLock {
                $0.interrupted.append(id)
                $0.interruptResumes.append(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first { $0.name == "resume" }?.value)
                return $0.interruptStatus
            }
            response = ["interrupted": true]
        } else if request.httpMethod == "PATCH", url.deletingLastPathComponent().path == "/api/session", let body {
            let hold = Self.state.withLock {
                $0.renameTitles.append(body["title"])
                return $0.holdRename && $0.renameTitles.count == 1
            }
            if hold { return }
            status = Self.state.withLock {
                if var created = $0.createdSessions[url.lastPathComponent] {
                    guard $0.renameStatus == 200 else { return $0.renameStatus }
                    created["title"] = body["title"]
                    $0.createdSessions[url.lastPathComponent] = created
                    return 200
                }
                guard var session = $0.renameSession, session["id"].string == url.lastPathComponent else { return 404 }
                guard $0.renameStatus == 200 else { return $0.renameStatus }
                session["title"] = body["title"]
                $0.renameSession = session
                return 200
            }
            response = [:]
        } else if request.httpMethod == "GET", url.deletingLastPathComponent().path == "/api/session",
                  let row = Self.state.withLock({ $0.renameSession }), row["id"].string == url.lastPathComponent {
            status = 200
            response = ["data": row]
        } else if url.path.hasSuffix("/view"), request.httpMethod != "GET" {
            Self.state.withLock { $0.readMarks.append(url.path) }
            status = 204
            response = [:]
        } else if url.path.hasSuffix("/message") {
            status = 200
            let history = HistoryRequest(path: url.path, query: url.query ?? "",
                                         capability: request.value(forHTTPHeaderField: "X-OpenCode-Capabilities"))
            response = Self.state.withLock {
                $0.historyRequests.append(history)
                return $0.history.isEmpty ? ["data": []] : $0.history.removeFirst()
            }
        } else if url.path.hasSuffix("/inbox") {
            let snapshot = Self.state.withLock { $0 }
            let entry = snapshot.prompts.count == 2 ? snapshot.prompts.last.map { prompt in
                OCValue.object(["id": prompt["id"], "sessionID": snapshot.creates[0]["id"],
                                "type": "user", "payload": ["text": prompt["text"]]])
            } : nil
            status = 200
            response = ["data": .array([entry].compactMap { $0 })]
        } else {
            status = 404
            response = ["message": "No message yet"]
        }
        guard let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                         headerFields: headers),
              let payload = try? JSONEncoder().encode(response) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }

    private var body: OCValue? {
        if let data = request.httpBody { return try? JSONDecoder().decode(OCValue.self, from: data) }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        return try? JSONDecoder().decode(OCValue.self, from: bytes)
    }
}
