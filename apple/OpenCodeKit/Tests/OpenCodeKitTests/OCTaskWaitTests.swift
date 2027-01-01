import Foundation
import Testing
@testable import OpenCodeKit

struct OCTaskWaitTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let parent = "ses_parent"
    private let child = "ses_child"

    @Test func onlyAnActiveOneOffPromptToItsOwnTaskProvidesATime() throws {
        let later = now.addingTimeInterval(300)
        let earlier = now.addingTimeInterval(90)
        let rows = try [
            schedule("aut_later", due: later), schedule("aut_earlier", due: earlier),
            schedule("aut_repeat", trigger: "every", due: earlier), schedule("aut_cron", trigger: "cron", due: earlier),
            schedule("aut_event", trigger: "event", due: earlier), schedule("aut_shell", action: "shell", due: earlier),
            schedule("aut_return", target: parent, due: earlier), schedule("aut_parent", owner: parent, target: child, due: earlier),
            schedule("aut_done", status: "done", due: earlier), schedule("aut_paused", status: "paused", due: earlier),
            schedule("aut_missing"), schedule("aut_expired", due: now),
        ]
        var waits = OCTaskWaits()
        waits.accept(schedules: rows, now: now)
        #expect(waits.timers(at: now) == [child: earlier])
        #expect(waits.timers(at: earlier) == [child: later])
        #expect(waits.timers(at: later).isEmpty)
        #expect(waits.nextDeadline(after: now) == earlier)
        waits.accept(schedules: [], now: now)
        #expect(waits.timers(at: now).isEmpty)
    }

    @Test func failedReadsRetainOnlyAFutureTimeAndDoNotExtendGrace() throws {
        var waits = OCTaskWaits()
        let due = now.addingTimeInterval(12)
        let later = now.addingTimeInterval(120)
        try waits.accept(schedules: [schedule("aut_soon", due: due),
                                     schedule("aut_later", owner: "ses_later", target: "ses_later", due: later)], now: now)
        waits.accept(schedules: nil, now: now)
        let grace = try #require(waits.staleUntil)
        #expect(waits.timers(at: now) == [child: due, "ses_later": later])
        #expect(waits.timers(at: due) == ["ses_later": later])
        waits.accept(schedules: nil, now: now.addingTimeInterval(4))
        #expect(waits.staleUntil == grace)
        #expect(waits.timers(at: grace).isEmpty)
        try waits.accept(schedules: [schedule("aut_new", due: later)], now: grace)
        #expect(waits.staleUntil == nil)
        #expect(waits.timers(at: grace) == [child: later])
    }

    @Test func refreshesOnlyForAutomationMutationReceipts() {
        var events = OCTaskScheduleEvents()
        let start: OCValue = ["name": "automation_pause", "sessionID": "ses_task", "id": "call"]
        let stop: OCValue = ["sessionID": "ses_task", "id": "call", "executed": true]
        let started = events.changed("session.tool.input.started", start)
        #expect(!started)
        let succeeded = events.changed("session.tool.success", stop)
        #expect(succeeded)
        let duplicate = events.changed("session.tool.success", stop)
        #expect(!duplicate)
        let restarted = events.changed("session.tool.input.started", start)
        #expect(!restarted)
        let failed = events.changed("session.tool.failed", stop)
        #expect(!failed)
        let code: OCValue = ["metadata": ["toolCalls": [
            ["tool": "automation.update", "status": "completed"],
        ]]]
        let progress = events.changed("session.tool.progress", code)
        #expect(!progress)
        let completedCall = events.changed("session.tool.failed", code)
        #expect(completedCall)
    }

    @Test func waitingLosesToRequestsRunningUnreadResultsAndAnExplicitDoneMark() throws {
        let project = try OCSession(raw: ["id": .string(parent)])
        let read = try task(outcome: "succeeded", viewed: 100)
        let unread = try task(outcome: "succeeded", viewed: 0)
        let marked = try task(outcome: "succeeded", viewed: 100, metadata: ["unbound.done": 100])
        let request = try #require(OCTaskDecision(sessionID: child, kind: .form,
                                                raw: ["sessionID": .string(child), "id": "que_test"]))
        func directory(_ session: OCSession, active: Bool = false, decisions: [OCTaskDecision] = [],
                       wait: OCTaskWait? = .ledger(reason: "the server update", until: nil)) -> OCTaskDirectory {
            let waits = wait.map { [child: $0] } ?? [:]
            return OCTaskDirectory(sessions: [project, session], active: active ? [child] : [],
                                   decisions: [child: decisions]).applying(waits)
        }

        #expect(directory(read).tasks.first?.status == .waiting)
        #expect(directory(read).tasks.first?.isOpen == true)
        #expect(directory(read, active: true).tasks.first?.status == .working)
        #expect(directory(read, active: true, decisions: [request]).tasks.first?.status == .needsYou)
        #expect(directory(unread).tasks.first?.status == .done)
        #expect(directory(unread).viewed(child, through: 100)?.tasks.first?.status == .waiting)
        #expect(directory(marked).tasks.first?.status == .done)
        #expect(directory(marked).tasks.first?.isOpen == false)
        #expect(directory(read, wait: nil).tasks.first?.status == .done)
    }

    @Test func inventoryReusesAWaitingRowUntilNewEvidenceOrRealWorkChangesIt() async throws {
        let project = try OCSession(raw: ["id": .string(parent)])
        let read = try task(outcome: "succeeded", viewed: 100)
        let base = await OCTaskDirectory.prepare([project, read])
        let previous = OCTaskDirectory(sessions: [project, read], active: [])
            .applying([child: .schedule(now.addingTimeInterval(90))])
        let unchanged = await base.project(active: [], decisions: [:], work: [:], decisionsUnavailable: false, reusing: previous)
        #expect(unchanged == previous)
        #expect(unchanged.applying([:]).tasks.first?.status == .done)
        let resumed = await base.project(active: [child], decisions: [:], work: [:], decisionsUnavailable: false, reusing: previous)
        #expect(resumed.tasks.first?.status == .working)
    }

    @Test func onlyLinkedExternalLedgerStepsWaitAndTimerTakesPrecedence() throws {
        let plan = OCPlan(["ledgers": [["id": "plan", "title": "Plan", "milestones": [
            ["steps": [
                ["title": "Ship", "sessionID": .string(child), "state": "waiting", "reason": "tonight’s server update"],
                ["title": "Choose", "sessionID": "ses_owner", "state": "owner", "reason": "a decision"],
                ["title": "Missing link", "state": "waiting", "reason": "some event"],
                ["title": "Done", "sessionID": "ses_done", "state": "done", "reason": "obsolete"],
                ["title": "Stopped", "sessionID": "ses_stopped", "state": "waiting", "reason": "Its task stopped early."],
                ["title": "Unconfirmed", "sessionID": "ses_unconfirmed", "state": "waiting",
                 "reason": "confirmation that the assigned task stopped"],
            ]],
        ]]]])
        let due = now.addingTimeInterval(60)
        var waits = OCTaskWaits()
        waits.keepPlan(plan, in: "/project")
        try waits.accept(schedules: [schedule("aut_one", due: due)], now: now)
        #expect(waits.evidence(for: [child: "/project", "ses_owner": "/project", "ses_done": "/project",
                                    "ses_stopped": "/project", "ses_unconfirmed": "/project"],
                               at: now) == [child: .schedule(due)])
        #expect(waits.evidence(for: [child: "/elsewhere"], at: due).isEmpty)
        #expect(waits.evidence(for: [child: "/project"], at: due) == [child: .ledger(reason: "tonight’s server update", until: nil)])
        waits.keepPlan(nil, in: "/project")
        #expect(waits.evidence(for: [child: "/project"], at: due).isEmpty)
    }

    @Test func anExplicitMilestoneWaitAndCalendarLabelDoNotNeedAStockTimer() throws {
        let calendar = Calendar.autoupdatingCurrent
        let tomorrow = try #require(calendar.date(byAdding: .day, value: 1, to: now))
        let date = OCTaskWait.schedule(tomorrow)
        #expect(date.label(at: now).contains(tomorrow.formatted(date: .abbreviated, time: .omitted)))
        #expect(date.label(at: tomorrow) == "Waiting")
        let plan = OCPlan(["taskWaits": [["sessionID": .string(child), "reason": "tonight's server update"]]])
        #expect(plan.taskWaits[child]?.label(at: now) == "Waits for tonight's server update")
    }

    @Test @MainActor func reachingTheDeadlineUpdatesTheWorkspaceWithoutAnotherRead() throws {
        let api = try OCAPI(baseURL: #require(URL(string: "https://schedules.invalid")), token: "fixture-token")
        let workspace = OCWorkspace(api: api, profile: "deadline-fixture-" + UUID().uuidString)
        defer { workspace.deactivate() }
        let project = try OCSession(raw: ["id": .string(parent)])
        let finished = try task(outcome: "succeeded", viewed: 100)
        workspace.taskDirectory = .init(sessions: [project, finished], active: [])
        let due = now.addingTimeInterval(15)
        try workspace.taskWaits.accept(schedules: [schedule("aut_due", due: due)], now: now)
        workspace.refreshTaskWaits(now: now)
        #expect(workspace.taskWaitDeadline == due)
        #expect(workspace.taskDirectory?.tasks.first?.status == .waiting)

        workspace.refreshTaskWaits(now: due)
        #expect(workspace.taskWaitDeadline == nil)
        #expect(workspace.taskDirectory?.tasks.first?.status == .done)
    }

    @Test @MainActor func statusSectionsAndChatPillDoNotCountAWaitAsRunning() throws {
        let project = try OCSession(raw: ["id": .string(parent)])
        let waiting = try task(outcome: "succeeded", viewed: 100)
        let working = try OCSession(raw: ["id": "ses_working", "parentID": .string(parent)])
        let done = try OCSession(raw: ["id": "ses_done", "parentID": .string(parent), "outcome": "succeeded"])
        let tasks = OCTaskDirectory(sessions: [project, waiting, working, done], active: [working.id])
            .applying([child: .schedule(now.addingTimeInterval(60))])
        let rows = tasks.visibleRows(channelID: parent, all: true, query: "", now: now, calendar: .current)
        let groups = OCTaskSection.groups(rows, mode: .status, byChannel: false, now: now, calendar: .current)
        #expect(groups.map(\.title) == ["Working", "Waiting", "Done"])
        #expect(OCTaskBoardMotion.activeSections(in: groups, includeDone: true) == groups)
        #expect(OCChatHeader.counts(OCCurrentTasks.tasks(in: tasks, channelID: parent)) == "1 working")
        #expect(OCChatHeader.counts(tasks.tasks.filter { $0.id == child }) == "1 waiting")
    }

    private func task(outcome: String, viewed: Int, metadata: OCValue = [:]) throws -> OCSession {
        try OCSession(raw: ["id": .string(child), "parentID": .string(parent), "outcome": .string(outcome),
                           "time": ["created": 1, "idle": 100, "viewed": .number(Decimal(viewed))], "metadata": metadata])
    }

    private func schedule(_ id: String, owner: String? = nil, target: String? = nil, status: String = "active",
                          trigger: String = "at", action: String = "prompt", due: Date? = nil) throws -> OCScheduleItem {
        var raw: OCValue = ["id": .string(id), "sessionID": .string(owner ?? child), "name": "Continue",
                            "trigger": ["type": .string(trigger)], "status": .string(status),
                            "action": ["type": .string(action), "to": ["session": .string(target ?? child)]]]
        if let due { raw["nextDueAt"] = .number(Decimal(Int(due.timeIntervalSince1970 * 1000))) }
        return try OCScheduleItem(raw)
    }
}
