import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

/// The task list reads what changed, not everything again, and shows what matters at once.
@Suite(.serialized) @MainActor
struct OCTaskInventoryTests {
    @Test func aChangeCostsOnePageAndStillShows() async throws {
        let workspace = try await workspace(tasks: 250)
        defer { workspace.deactivate() }
        // The first read has everything at once, and compressed: nobody waits for it, and other reads share its connection.
        #expect(OCTaskListWire.count("list") == 1 && OCTaskListWire.count("whole list") == 1)
        #expect(OCTaskListWire.count("plain list") == 0)
        #expect(workspace.taskDirectory?.tasks.count == 250)

        // Metadata and a new title move a conversation to the top.
        OCTaskListWire.change("ses_t249") { $0["title"] = "Renamed"; $0["metadata"] = ["unbound.summary": ["text": "Half done."]] }
        try await reads(workspace, after: ["type": "session.renamed", "data": ["sessionID": "ses_t249"]])
        #expect(OCTaskListWire.count("list") == 1 && OCTaskListWire.count("session") == 0)
        #expect(OCTaskListWire.count("whole list") == 0 && OCTaskListWire.count("plain list") == 0)
        #expect(task("ses_t249", in: workspace)?.title == "Renamed")
        #expect(task("ses_t249", in: workspace)?.session.summary == "Half done.")
        #expect(workspace.taskDirectory?.tasks.count == 250)
    }

    @Test func overlappingBoardLoadsReadOneInventory() async throws {
        let workspace = try await workspace(tasks: 3, active: ["ses_t1"])
        defer { workspace.deactivate() }
        OCTaskListWire.state.withLock {
            $0.log = []
            $0.delay = 0.15
            $0.forms = [["id": "frm_new", "sessionID": "ses_t1"]]
        }
        async let first: Void = workspace.refreshBoard()
        async let second: Void = workspace.refreshBoard()
        _ = await (first, second)

        #expect(OCTaskListWire.count("list") == 1)
        #expect(OCTaskListWire.count("active") == 1)
        #expect(OCTaskListWire.count("job") == 1)
        #expect(task("ses_t1", in: workspace)?.status == .needsYou)
    }

    @Test(arguments: ["complete", "partial sessions", "partial activity", "partial jobs", "partial forms",
                      "wrong folder", "workspace only", "location changed", "verified zero", "only activity zero"])
    func boardAndWidgetsUseOneVerifiedInventory(reply: String) async throws {
        let idle = reply == "verified zero" || reply == "only activity zero"
        let workspace = try await workspace(tasks: 3, active: idle ? [] : ["ses_t0", "ses_t1"])
        defer { workspace.deactivate() }
        OCTaskListWire.change("ses_t2") { $0["location"]["directory"] = "/cold" }
        OCTaskListWire.state.withLock {
            $0.forms = idle ? [] : [["id": "frm_new", "sessionID": "ses_t1"]]
            $0.loaded = reply == "workspace only" ? [["directory": "/fixture", "workspaceID": "wrk_other"]] : [["directory": "/fixture"]]
            $0.inventoryReply = reply
            $0.locationReads = 0
            $0.log = []
        }
        workspace.taskInventory.expire()
        let date = Date.now
        let counts = try #require(await workspace.refreshBoard(countsAt: date))

        #expect(task("ses_t1", in: workspace)?.status == (idle ? .done : .needsYou))
        #expect(task("ses_t0", in: workspace)?.status == (idle ? .done : .working))
        #expect(OCTaskListWire.count("scoped form /cold") == 0)
        switch reply {
        case "complete":
            #expect(OCTaskListWire.count("list") == 1)
            #expect(OCTaskListWire.count("active") == 1)
            #expect(OCTaskListWire.count("job") == 1)
            #expect(OCTaskListWire.count("scoped form /fixture") == 1)
            #expect(OCTaskListWire.count("scoped permission /fixture") == 1)
            #expect(OCTaskListWire.count("form") == 0 && OCTaskListWire.count("permission") == 0)
            #expect(counts.needs?.current(at: date) == 1)
            #expect(counts.activity?.current(at: date) == 1)
        case "partial activity", "partial jobs":
            #expect(counts.needs?.current(at: date) == 1)
            #expect(counts.activity == nil)
        case "verified zero", "only activity zero":
            #expect(counts.needs?.current(at: date) == (reply == "verified zero" ? 0 : nil))
            #expect(counts.activity?.current(at: date) == 0)
        default:
            #expect(counts.needs == nil)
            #expect(counts.activity == nil)
            #expect(OCTaskListWire.count("form") > 0)
            if reply == "workspace only" { #expect(OCTaskListWire.count("scoped form /fixture") == 0) }
        }
    }

    @Test func startsEndsAndReadMarksArriveWithoutMovingInTheList() async throws {
        let workspace = try await workspace(tasks: 250)
        defer { workspace.deactivate() }
        OCTaskListWire.state.withLock { $0.active = ["ses_t200"] }
        try await reads(workspace, after: ["type": "session.execution.started", "data": ["sessionID": "ses_t200"]])
        #expect(task("ses_t200", in: workspace)?.status == .working)

        let idle = OCTaskListWire.now
        OCTaskListWire.change("ses_t200", moves: false) { $0["outcome"] = "succeeded"; $0["time"]["idle"] = .number(Decimal(idle)) }
        OCTaskListWire.state.withLock { $0.active = [] }
        try await reads(workspace, after: ["type": "session.execution.succeeded", "data": ["sessionID": "ses_t200"]])
        #expect(OCTaskListWire.count("list") == 1 && OCTaskListWire.count("session") == 1)
        #expect(task("ses_t200", in: workspace)?.session.hasNewReply == true)

        // Read on another device.
        OCTaskListWire.change("ses_t200", moves: false) { $0["time"]["viewed"] = .number(Decimal(idle)) }
        try await reads(workspace, after: ["type": "session.viewed", "data": ["sessionID": "ses_t200", "idle": .number(Decimal(idle))]])
        #expect(OCTaskListWire.count("list") == 1)
        #expect(task("ses_t200", in: workspace)?.session.hasNewReply == false)
    }

    @Test func archivedAndDeletedTasksLeave() async throws {
        let workspace = try await workspace(tasks: 250)
        defer { workspace.deactivate() }
        OCTaskListWire.change("ses_t210") { $0["time"]["archived"] = 1 }
        try await reads(workspace, after: ["type": "session.archived", "data": ["sessionID": "ses_t210"]])
        #expect(task("ses_t210", in: workspace) == nil && workspace.taskDirectory?.tasks.count == 249)
        OCTaskListWire.state.withLock { $0.rows["ses_t211"] = nil }
        try await reads(workspace, after: ["type": "session.deleted", "data": ["sessionID": "ses_t211"]])
        #expect(task("ses_t211", in: workspace) == nil && workspace.taskDirectory?.tasks.count == 248)
        #expect(OCTaskListWire.count("list") == 1)
    }

    @Test func theOwnersOwnChangesShowWithoutWaitingForAnEvent() async throws {
        let workspace = try await workspace(tasks: 250)
        defer { workspace.deactivate() }
        let session = try #require(task("ses_t220", in: workspace)?.session)
        OCTaskListWire.change("ses_t220") { $0["time"]["archived"] = 1 }
        try await workspace.update(session, fields: ["archived": true])
        await workspace.refreshBoard()
        #expect(task("ses_t220", in: workspace) == nil)

        // OpenCode deletes the conversation's own tasks with it.
        OCTaskListWire.add("ses_child", parent: "ses_t221", age: 60_000 * 400)
        let parent = try #require(task("ses_t221", in: workspace)?.session)
        workspace.taskInventory.expire()
        await workspace.refreshBoard()
        #expect(workspace.taskInventory.rows.contains { $0.id == "ses_child" })
        try await workspace.delete(parent)
        await workspace.refreshBoard()
        #expect(!workspace.taskInventory.rows.contains { $0.id == "ses_child" || $0.id == "ses_t221" })
    }

    @Test func aNewTaskAndMoreThanAPageOfChangesAreFound() async throws {
        let workspace = try await workspace(tasks: 450)
        defer { workspace.deactivate() }
        OCTaskListWire.add("ses_new", parent: "ses_root")
        for n in 200..<330 { OCTaskListWire.change("ses_t\(n)") { $0["title"] = "Changed" } }
        try await reads(workspace, after: ["type": "session.created", "data": ["sessionID": "ses_new", "parentID": "ses_root"]])
        #expect(OCTaskListWire.count("list") == 2)
        #expect(task("ses_new", in: workspace) != nil)
        #expect(workspace.taskDirectory?.tasks.count { $0.title == "Changed" } == 130)
    }

    @Test func aFailedReadKeepsTheRowAndIsRepeated() async throws {
        let workspace = try await workspace(tasks: 250)
        defer { workspace.deactivate() }
        OCTaskListWire.change("ses_t240", moves: false) { $0["outcome"] = "failed"; $0["time"]["idle"] = .number(Decimal(OCTaskListWire.now)) }
        OCTaskListWire.state.withLock { $0.failsSession = true }
        try await reads(workspace, after: ["type": "session.execution.failed", "data": ["sessionID": "ses_t240"]])
        #expect(task("ses_t240", in: workspace)?.session.outcome == "succeeded")
        OCTaskListWire.state.withLock { $0.failsSession = false }
        await workspace.refreshBoard()
        #expect(task("ses_t240", in: workspace)?.session.outcome == "failed")
    }

    @Test func aFailedReadIsRepeatedWithoutAnotherChange() async throws {
        let workspace = try await workspace(tasks: 250)
        defer { workspace.deactivate() }
        workspace.backgroundPause = .milliseconds(200)
        OCTaskListWire.change("ses_t240", moves: false) { $0["outcome"] = "failed"; $0["time"]["idle"] = .number(Decimal(OCTaskListWire.now)) }
        OCTaskListWire.state.withLock { $0.failsSession = true }
        try await reads(workspace, after: ["type": "session.execution.failed", "data": ["sessionID": "ses_t240"]])
        // The list itself can fail too before the server is back.
        OCTaskListWire.state.withLock { $0.failsList = true }
        for _ in 0..<2 {
            let revision = workspace.taskRevision
            try await eventually { workspace.taskRevision > revision }
            await workspace.refreshBoard()
        }
        OCTaskListWire.state.withLock { $0.failsList = false; $0.failsSession = false }
        let revision = workspace.taskRevision
        try await eventually { workspace.taskRevision > revision }
        await workspace.refreshBoard()
        #expect(task("ses_t240", in: workspace)?.session.outcome == "failed")
        // Then it stops asking.
        let settled = workspace.taskRevision
        try await Task.sleep(for: .seconds(2))
        #expect(workspace.taskRevision == settled)

        // A list that failed right away is asked for again just as soon.
        OCTaskListWire.state.withLock { $0.failsList = true }
        await workspace.refreshBoard()
        OCTaskListWire.state.withLock { $0.failsList = false }
        try await eventually(within: .seconds(1)) { workspace.taskRevision > settled }
    }

    @Test func aRefreshCutOffHalfwayStillFindsTheQuestion() async throws {
        let running = (0..<30).map { "ses_t\($0)" }
        let workspace = try await workspace(tasks: 250, active: Set(running))
        defer { workspace.deactivate() }
        await workspace.refreshBoard()
        OCTaskListWire.state.withLock {
            $0.forms = running.map { ["id": .string("frm_" + $0), "sessionID": .string($0), "fields": [["key": "day", "type": "string", "title": "Which day?"]]] }
            $0.log = []
            $0.delay = 0.05
        }
        workspace.acceptEvent(["type": "server.connected", "data": [:]])
        // The app becomes inactive after the list was read, but before the questions were.
        let refresh = Task { await workspace.refreshBoard() }
        try await eventually { OCTaskListWire.count("form") > 0 }
        refresh.cancel()
        await refresh.value
        OCTaskListWire.state.withLock { $0.delay = 0 }
        await workspace.refreshBoard()
        #expect(running.allSatisfy { task($0, in: workspace)?.status == .needsYou })
    }

    @Test func aQuestionAskedBeforeTheEventsArrivedIsFound() async throws {
        let workspace = try await workspace(tasks: 250, active: ["ses_t7"])
        defer { workspace.deactivate() }
        await workspace.refreshBoard()
        #expect(task("ses_t7", in: workspace)?.status == .working)
        OCTaskListWire.state.withLock {
            $0.forms = [["id": "frm_1", "sessionID": "ses_t7", "fields": [["key": "day", "type": "string", "title": "Which day?"]]]]
        }
        try await reads(workspace, after: ["type": "server.connected", "data": [:]])
        #expect(task("ses_t7", in: workspace)?.status == .needsYou)

        // A read that began before the connection doesn't stand in for the one after it.
        var inventory = workspace.taskInventory
        inventory.expire()
        let early = try await inventory.read(workspace.client, epoch: workspace.taskConnectionEpoch)
        inventory.expire()
        inventory.accept(early, epoch: workspace.taskConnectionEpoch)
        #expect(try await inventory.read(workspace.client, epoch: workspace.taskConnectionEpoch).complete)
    }

    @Test func aFinishedTasksStepsAreAskedForAgain() async throws {
        let workspace = try await workspace(tasks: 20, active: ["ses_t3"])
        defer { workspace.deactivate() }
        await workspace.refreshBoard()
        OCTaskListWire.change("ses_t3", moves: false) { $0["outcome"] = "interrupted"; $0["time"]["idle"] = .number(Decimal(OCTaskListWire.now)) }
        OCTaskListWire.state.withLock { $0.active = []; $0.failsMessages = true }
        try await reads(workspace, after: ["type": "session.execution.interrupted", "data": ["sessionID": "ses_t3"]])
        OCTaskListWire.state.withLock { $0.failsMessages = false; $0.log = [] }
        await workspace.refreshBoard()
        #expect(OCTaskListWire.count("message") == 1)
        OCTaskListWire.state.withLock { $0.log = [] }
        await workspace.refreshBoard()
        #expect(OCTaskListWire.count("message") == 0)
    }

    private func message(_ id: String, todos: [OCValue]? = nil) -> OCValue {
        let parts: [OCValue] = todos.map { [["type": "tool", "id": .string("call_" + id), "name": "todowrite",
                                             "state": ["status": "completed", "input": ["todos": .array($0)]]]] } ?? [["type": "text", "text": "Working."]]
        return ["id": .string(id), "type": "assistant", "time": ["created": 1, "completed": 2], "content": .array(parts)]
    }

    private func todo(_ status: String) -> OCValue { ["content": "Check the build", "status": .string(status)] }

    @Test func aWorkingTasksStepsComeWithItsEvents() async throws {
        let workspace = try await workspace(tasks: 250, active: ["ses_t0"])
        defer { workspace.deactivate() }
        OCTaskListWire.state.withLock { $0.messages["ses_t0"] = [message("msg_1", todos: [todo("pending")])] }
        OCTaskListWire.change("ses_t0") { $0["title"] = "Started" }
        try await reads(workspace, after: ["type": "server.connected"])
        #expect(task("ses_t0", in: workspace)?.work.steps.map(\.status) == ["pending"])
        OCTaskListWire.state.withLock { $0.log = [] }

        workspace.acceptEvent(["type": "session.tool.success", "data": ["sessionID": "ses_t0", "id": "call_2", "metadata": ["todos": [todo("in_progress")]]]])
        #expect(task("ses_t0", in: workspace)?.work.steps.map(\.status) == ["in_progress"])
        // A script says it again with everything else it reports. That must not undo a newer list.
        let script: (String) -> OCValue = { status in
            ["sessionID": "ses_t0", "id": "call_3", "metadata": ["toolCalls": [["tool": "todowrite", "status": "completed", "input": ["todos": [self.todo(status)]]]]]]
        }
        workspace.acceptEvent(["type": "session.tool.progress", "data": script("pending")])
        #expect(task("ses_t0", in: workspace)?.work.steps.map(\.status) == ["pending"])
        workspace.acceptEvent(["type": "session.tool.success", "data": ["sessionID": "ses_t0", "id": "call_4", "metadata": ["todos": [todo("completed")]]]])
        workspace.acceptEvent(["type": "session.tool.success", "data": script("pending")])
        #expect(task("ses_t0", in: workspace)?.work.steps.map(\.status) == ["completed"])

        OCTaskListWire.change("ses_t0") { $0["title"] = "Goes on" }
        try await reads(workspace, after: ["type": "session.renamed", "data": ["sessionID": "ses_t0"]])
        #expect(task("ses_t0", in: workspace)?.work.steps.map(\.status) == ["completed"])
        #expect(OCTaskListWire.count("message ses_t0") == 0)

        // How it ended is read once.
        OCTaskListWire.change("ses_t0", moves: false) { $0["time"]["idle"] = .number(Decimal(OCTaskListWire.now)) }
        OCTaskListWire.state.withLock { $0.messages["ses_t0"]?.append(message("msg_2", todos: [todo("completed")])) }
        try await reads(workspace, after: ["type": "session.execution.succeeded", "data": ["sessionID": "ses_t0"]])
        #expect(OCTaskListWire.count("message ses_t0") == 1)
        // OpenCode takes it off the running list a moment later.
        OCTaskListWire.state.withLock { $0.active = [] }
        await workspace.refreshBoard()
        #expect(task("ses_t0", in: workspace)?.work.steps.map(\.status) == ["completed"])
        #expect(OCTaskListWire.count("message ses_t0") == 1)

        // A rewind takes back what was announced.
        OCTaskListWire.state.withLock { _ = $0.messages["ses_t0"]?.popLast() }
        OCTaskListWire.change("ses_t0") { $0["title"] = "Rewound" }
        try await reads(workspace, after: ["type": "session.revert.committed", "data": ["sessionID": "ses_t0"]])
        await workspace.refreshBoard()
        #expect(task("ses_t0", in: workspace)?.work.steps.map(\.status) == ["pending"])
    }

    @Test func stepsAreLookedUpOnlyBackToTheLastRead() async throws {
        let workspace = try await workspace(tasks: 250)
        defer { workspace.deactivate() }
        var written = [message("msg_0", todos: [todo("in_progress")])] + (1...80).map { message("msg_\($0)") }
        OCTaskListWire.state.withLock { [written] in $0.messages["ses_t0"] = written }
        OCTaskListWire.change("ses_t0") { $0["title"] = "One" }
        try await reads(workspace, after: ["type": "session.renamed", "data": ["sessionID": "ses_t0"]])
        #expect(workspace.taskSteps["ses_t0"]?.steps.map(\.status) == ["in_progress"])
        #expect(OCTaskListWire.count("message ses_t0") == 3)

        written += (81...85).map { message("msg_\($0)") }
        OCTaskListWire.state.withLock { [written] in $0.messages["ses_t0"] = written; $0.log = [] }
        OCTaskListWire.change("ses_t0") { $0["title"] = "Two" }
        try await reads(workspace, after: ["type": "session.renamed", "data": ["sessionID": "ses_t0"]])
        #expect(workspace.taskSteps["ses_t0"]?.steps.map(\.status) == ["in_progress"])
        #expect(OCTaskListWire.count("message ses_t0") == 1)
    }

    @Test func aJobsEndShowsAtOnce() async throws {
        let workspace = try await workspace(tasks: 20, active: ["ses_t1"])
        defer { workspace.deactivate() }
        let job: OCValue = ["id": "job_1", "sessionID": "ses_t1", "status": "running", "kind": "codemode"]
        workspace.taskJobs = ["ses_t1": [try #require(OCTaskJob(job))]]
        workspace.reloadTasks()
        let before = workspace.taskRevision, sent = ContinuousClock.now
        workspace.acceptEvent(["type": "experimental.job.updated", "data": ["info": ["id": "job_1", "sessionID": "ses_t1", "status": "cancelled", "kind": "codemode"]]])
        try await eventually { workspace.taskRevision > before }
        #expect(ContinuousClock.now - sent < .seconds(1))
    }

    @Test func theWholeListIsReadAfterReconnectingOnRequestAndNowAndThen() async throws {
        let workspace = try await workspace(tasks: 250)
        defer { workspace.deactivate() }
        func readsAll() async -> Bool {
            OCTaskListWire.state.withLock { $0.log = [] }
            await workspace.refreshBoard()
            #expect(OCTaskListWire.count("list") == 1)
            return OCTaskListWire.count("whole list") == 1
        }
        #expect(await !readsAll())
        workspace.taskInventory.expire()
        #expect(await readsAll())
        #expect(await !readsAll())
        let later = try await workspace.taskInventory.read(workspace.client, epoch: workspace.taskConnectionEpoch,
                                                           now: .now + OCTaskInventory.completeEvery)
        #expect(later.complete)
        workspace.markDisconnected()
        await workspace.refresh()
        #expect(await readsAll())
    }

    @Test func anEventDuringAReadIsNotLost() async throws {
        let workspace = try await workspace(tasks: 250)
        defer { workspace.deactivate() }
        var inventory = workspace.taskInventory
        let epoch = workspace.taskConnectionEpoch
        inventory.changed(["ses_t230"])
        let read = try await inventory.read(workspace.client, epoch: epoch)
        OCTaskListWire.change("ses_t230", moves: false) { $0["outcome"] = "failed" }
        inventory.changed(["ses_t230"])
        inventory.accept(read, epoch: epoch)
        let next = try await inventory.read(workspace.client, epoch: epoch)
        #expect(next.rows.first { $0.id == "ses_t230" }?.outcome == "failed")
    }

    @Test func aRunningTaskIsAskedForQuestionsOnceAndThenWhenOneComes() async throws {
        let running = (0..<30).map { "ses_t\($0)" }
        let workspace = try await workspace(tasks: 250, active: Set(running))
        defer { workspace.deactivate() }
        #expect(OCTaskListWire.count("form") >= 30 && OCTaskListWire.count("permission") >= 30)
        await workspace.refreshBoard()
        OCTaskListWire.state.withLock { $0.log = [] }
        await workspace.refreshBoard()
        // Only the open conversation is looked at every time.
        #expect(OCTaskListWire.count("form") <= 1 && OCTaskListWire.count("permission") <= 1)

        let form: OCValue = ["id": "frm_1", "sessionID": "ses_t7", "fields": [["key": "day", "type": "string", "title": "Which day?"]]]
        OCTaskListWire.state.withLock { $0.forms = [form] }
        try await reads(workspace, after: ["type": "form.created", "data": ["form": form]])
        #expect(task("ses_t7", in: workspace)?.status == .needsYou)
        #expect(workspace.taskDirectory?.decisions["ses_t7"]?.first.map(workspace.canAnswerTaskDecision) == true)
        // The others can still be answered later without another look.
        #expect(workspace.verifiedTaskDecisionOwners.isSuperset(of: running))

        OCTaskListWire.state.withLock { $0.forms = [] }
        try await reads(workspace, after: ["type": "form.replied", "data": ["sessionID": "ses_t7", "id": "frm_1"]])
        #expect(task("ses_t7", in: workspace)?.status == .working)
    }

    @Test func backgroundChangesWaitTogetherAndNewsDoesNot() async throws {
        let workspace = try await workspace(tasks: 20, active: ["ses_t1"])
        defer { workspace.deactivate() }
        workspace.backgroundPause = .seconds(2)
        workspace.reloadTasks()
        let start = workspace.taskRevision
        for n in 0..<10 {
            workspace.acceptEvent(["type": "session.inbox.enqueued", "data": ["sessionID": .string("ses_t\(n)")]])
            workspace.acceptEvent(["type": "session.metadata.updated", "data": ["sessionID": "ses_t1", "metadata": ["unbound.summary": ["text": "Going on."]]]])
            workspace.acceptEvent(["type": "experimental.job.updated", "data": ["info": ["id": .string("job_\(n)"), "sessionID": "ses_t1", "status": "running", "kind": "codemode"]]])
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(workspace.taskRevision == start)

        // A start, an end, a question and the owner's own mark show at once, and take the rest along.
        let news: [OCValue] = [
            ["type": "session.execution.started", "data": ["sessionID": "ses_t3"]],
            ["type": "session.execution.succeeded", "data": ["sessionID": "ses_t1"]],
            ["type": "permission.asked", "data": ["sessionID": "ses_t1", "id": "per_1"]],
            ["type": "session.metadata.updated", "data": ["sessionID": "ses_t1", "metadata": ["unbound.done": 1]]],
        ]
        for event in news {
            let before = workspace.taskRevision, sent = ContinuousClock.now
            workspace.acceptEvent(event)
            try await eventually { workspace.taskRevision > before }
            #expect(ContinuousClock.now - sent < .seconds(1))
        }
        let settled = workspace.taskRevision
        try await Task.sleep(for: .milliseconds(400))
        #expect(workspace.taskRevision == settled)

        workspace.acceptEvent(["type": "session.inbox.enqueued", "data": ["sessionID": "ses_t2"]])
        try await Task.sleep(for: .milliseconds(300))
        #expect(workspace.taskRevision == settled)
        try await eventually(within: .seconds(4)) { workspace.taskRevision == settled + 1 }
        // After a quiet moment even this shows right away.
        try await Task.sleep(for: .seconds(2))
        let quiet = ContinuousClock.now
        workspace.acceptEvent(["type": "session.inbox.enqueued", "data": ["sessionID": "ses_t2"]])
        try await eventually { workspace.taskRevision == settled + 2 }
        #expect(ContinuousClock.now - quiet < .seconds(1))
    }

    @Test func aTasksChangeLeavesTheSidebarListAlone() async throws {
        let workspace = try await workspace(tasks: 20)
        defer { workspace.deactivate() }
        OCTaskListWire.state.withLock { $0.log = [] }
        workspace.acceptEvent(["type": "session.inbox.enqueued", "data": ["sessionID": "ses_t2"]])
        workspace.acceptEvent(["type": "session.created", "data": ["sessionID": "ses_unknown", "parentID": "ses_root"]])
        try await Task.sleep(for: .milliseconds(400))
        #expect(OCTaskListWire.count("roots") == 0)
        workspace.acceptEvent(["type": "session.renamed", "data": ["sessionID": "ses_root"]])
        try await eventually { OCTaskListWire.count("roots") == 1 }
        // OpenCode names the original as a fork's parent, but the fork is a conversation of its own.
        workspace.acceptEvent(["type": "session.forked", "data": ["sessionID": "ses_fork", "parentID": "ses_root"]])
        try await eventually { OCTaskListWire.count("roots") == 2 }
    }

    /// Counts what one device asks for while a recorded stretch of real events plays. Set UNBOUND_REPLAY to the recording.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["UNBOUND_REPLAY"] != nil))
    func replay() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["UNBOUND_REPLAY"])
        let events = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
            .map { try JSONDecoder().decode(OCValue.self, from: Data($0.utf8)) }
        let running = Set(events.compactMap { $0["running"].string })
        let workspace = try await workspace(tasks: 1_000, roots: 121, active: running, extra: Set(events.compactMap { $0["s"].string }).union(running))
        defer { workspace.deactivate() }
        let reader = Task { @MainActor in
            var read = workspace.taskRevision
            while !Task.isCancelled {
                if workspace.taskRevision == read { try? await Task.sleep(for: .milliseconds(20)); continue }
                read = workspace.taskRevision
                await workspace.refreshBoard()
                OCTaskListWire.note("round")
            }
        }
        OCTaskListWire.state.withLock { $0.log = []; $0.delay = 0.02 }
        let start = ContinuousClock.now
        for item in events {
            guard case .number(let at) = item["t"] else { continue }
            let event = item["event"]
            try await Task.sleep(until: start + .seconds(NSDecimalNumber(decimal: at).doubleValue), clock: .continuous)
            let kind = event["type"].string ?? "", id = item["s"].string ?? ""
            OCTaskListWire.change(id, moves: !kind.hasPrefix("session.execution") && kind != "session.viewed") {
                if kind.hasPrefix("session.execution."), kind != "session.execution.started" { $0["time"]["idle"] = .number(Decimal(OCTaskListWire.now)) }
            }
            if kind == "session.execution.started" { OCTaskListWire.state.withLock { _ = $0.active.insert(id) } }
            else if kind.hasPrefix("session.execution.") { OCTaskListWire.state.withLock { _ = $0.active.remove(id) } }
            workspace.acceptEvent(event)
        }
        reader.cancel()
        let minutes = Double((ContinuousClock.now - start).components.seconds) / 60
        let counts = Dictionary(grouping: OCTaskListWire.state.withLock { $0.log }) { $0 }.mapValues { Double($0.count) / minutes }
        for (name, count) in counts.sorted(by: { $0.key < $1.key }) { print("REPLAY \(name) \(String(format: "%.1f", count)) a minute") }
        print("REPLAY total \(Int(counts.filter { $0.key != "round" }.values.reduce(0, +))) a minute")
    }

    // MARK: - Helpers

    private func workspace(tasks: Int, roots: Int = 1, active: Set<String> = [], extra: Set<String> = []) async throws -> OCWorkspace {
        OCTaskListWire.state.withLock { $0 = .init(active: active) }
        OCTaskListWire.add("ses_root", parent: nil, metadata: OCSidebarPresentation(primary: true).metadata())
        for n in 1..<max(roots, 1) { OCTaskListWire.add("ses_r\(n)", parent: nil) }
        for n in 0..<tasks { OCTaskListWire.add("ses_t\(n)", parent: "ses_root", age: 60_000 * (n + 1)) }
        for id in extra where id != "ses_root" { OCTaskListWire.add(id, parent: "ses_root", age: 60_000) }
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [OCTaskListWire.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://inventory.invalid")), token: "fixture",
                            transport: URLSession(configuration: transport))
        let workspace = OCWorkspace(api: api, profile: "inventory-\(UUID().uuidString)")
        await workspace.refresh()
        #expect(workspace.isOnline)
        OCTaskListWire.state.withLock { $0.log = [] }
        await workspace.refreshBoard()
        return workspace
    }

    private func task(_ id: String, in workspace: OCWorkspace) -> OCTaskRecord? {
        workspace.taskDirectory?.tasks.first { $0.id == id }
    }

    /// What the visible task list does: it reads as soon as the revision goes up.
    private func reads(_ workspace: OCWorkspace, after event: OCValue) async throws {
        let revision = workspace.taskRevision, sent = ContinuousClock.now
        workspace.acceptEvent(event)
        try await eventually { workspace.taskRevision > revision }
        #expect(ContinuousClock.now - sent < .seconds(1), "shows at once")
        OCTaskListWire.state.withLock { $0.log = [] }
        await workspace.refreshBoard()
    }

    private func eventually(within limit: Duration = .seconds(3), _ check: () -> Bool) async throws {
        let end = ContinuousClock.now + limit
        while !check() {
            guard ContinuousClock.now < end else { Issue.record("It didn't happen in time."); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// A server that lists conversations the way OpenCode does: newest change first, a hundred to a page.
final class OCTaskListWire: URLProtocol {
    struct State: Sendable {
        var rows: [String: OCValue] = [:]
        var active: Set<String> = []
        var forms: [OCValue] = []
        /// The newest message comes last.
        var messages: [String: [OCValue]] = [:]
        var log: [String] = []
        var failsSession = false
        var failsMessages = false
        var failsList = false
        var delay: TimeInterval = 0
        var last = 0
        var loaded: [OCValue]?
        var inventoryReply = "complete"
        var locationReads = 0
    }

    static let state = Mutex(State())
    static var now: Int { Int(Date().timeIntervalSince1970 * 1_000) }
    static func count(_ name: String) -> Int { state.withLock { $0.log.count { $0 == name } } }
    static func note(_ name: String) { state.withLock { $0.log.append(name) } }

    static func add(_ id: String, parent: String?, age: Int = 0, metadata: OCValue = .object([:])) {
        let at = now - age
        var row: OCValue = ["id": .string(id), "title": .string(id), "location": ["directory": "/fixture"], "outcome": "succeeded",
                            "metadata": metadata,
                            "time": ["created": .number(Decimal(at)), "updated": .number(Decimal(at)), "idle": .number(Decimal(at)), "viewed": .number(Decimal(at))]]
        if let parent { row["parentID"] = .string(parent) }
        state.withLock { $0.rows[id] = row }
    }

    static func change(_ id: String, moves: Bool = true, _ edit: (inout OCValue) -> Void) {
        state.withLock {
            guard var row = $0.rows[id] else { return }
            edit(&row)
            if moves {
                $0.last = max($0.last + 1, now)
                row["time"]["updated"] = .number(Decimal($0.last))
            }
            $0.rows[id] = row
        }
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let delay = Self.state.withLock { $0.delay }
        guard delay > 0 else { return answer() }
        nonisolated(unsafe) let source = self
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { source.answer() }
    }

    private func answer() {
        guard let url = request.url else { return }
        let parts = url.path.split(separator: "/").map(String.init)
        let query = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { first, _ in first }
        let (name, status, body): (String, Int, OCValue) = Self.state.withLock { state in
            switch parts.dropFirst().joined(separator: "/") {
            case "session" where request.httpMethod == "GET" && state.failsList: return ("list", 503, ["message": "Busy"])
            case "session" where request.httpMethod == "GET":
                let cursor = query["cursor"]?.split(separator: "|").map(String.init)
                let roots = query["parentID"] == "null" || cursor?.first == "roots"
                // The open conversation reads its own tasks.
                let children = cursor?.first == "children" || !roots && query["parentID"] != nil
                let time = { (row: OCValue) in row["time"]["updated"].int ?? 0 }
                var rows = state.rows.values.filter { $0["time"]["archived"] == .null && (!roots || $0["parentID"].string == nil) && (!children || $0["parentID"].string == "ses_root") }
                    .sorted { time($0) == time($1) ? $0["id"].string! > $1["id"].string! : time($0) > time($1) }
                if let cursor, let at = Int(cursor[1]) { rows = rows.filter { time($0) < at || time($0) == at && $0["id"].string! < cursor[2] } }
                let page = Array(rows.prefix(query["limit"].flatMap(Int.init) ?? 50))
                let name = roots ? "roots" : children ? "children" : "list"
                let next: OCValue = rows.count > page.count ? page.last.map { .string("\(name)|\(time($0))|\($0["id"].string!)") } ?? .null : .null
                let status = name == "list" && state.inventoryReply == "partial sessions" ? 206 : 200
                return (name, status, ["data": .array(page), "cursor": ["next": next]])
            case "session/active":
                return ("active", state.inventoryReply == "partial activity" ? 206 : 200,
                        ["data": .object(Dictionary(uniqueKeysWithValues: state.active.map { ($0, ["status": "running"]) }))])
            case "experimental/job": return ("job", state.inventoryReply == "partial jobs" ? 206 : 200, ["data": []])
            case "location": return ("location", 200, ["directory": "/fixture"])
            case "debug/location":
                if let loaded = state.loaded {
                    state.locationReads += 1
                    if state.inventoryReply == "location changed", state.locationReads > 1 {
                        return ("loaded", 200, .array(loaded + [["directory": "/newly loaded"]]))
                    }
                    return ("loaded", 200, .array(loaded))
                }
            case "form", "permission/request":
                if let path = query["location[directory]"], state.loaded != nil {
                    let form = parts[1] == "form"
                    let partial = state.inventoryReply == "partial forms" || state.inventoryReply == "only activity zero"
                    let status = form && partial ? 206 : 200
                    let folder = state.inventoryReply == "wrong folder" ? "/elsewhere" : path
                    let rows = form && path == "/fixture" ? state.forms : []
                    return ("scoped \(parts[1]) \(path)", status, ["location": ["directory": .string(folder)], "data": .array(rows)])
                }
            default: break
            }
            guard parts.count >= 3, parts[1] == "session" else { return ("other", 404, ["message": "Not here"]) }
            switch parts.dropFirst(3).first {
            case nil:
                if request.httpMethod == "DELETE" {
                    state.rows = state.rows.filter { $0.key != parts[2] && $0.value["parentID"].string != parts[2] }
                    return ("delete", 200, [:])
                }
                if state.failsSession { return ("session", 503, ["message": "Busy"]) }
                guard let row = state.rows[parts[2]] else { return ("session", 404, ["message": "Gone"]) }
                return ("session", 200, ["data": row])
            case "form": return ("form", 200, ["data": .array(state.forms.filter { $0["sessionID"].string == parts[2] })])
            case "permission": return ("permission", 200, ["data": .array([])])
            case "message" where state.failsMessages: return ("message", 503, ["message": "Busy"])
            case "message":
                let all = Array((state.messages[parts[2]] ?? []).reversed())
                let start = query["cursor"].flatMap { cursor in all.firstIndex { $0["id"].string == cursor } }.map { $0 + 1 } ?? 0
                let page = Array(all[start...].prefix(query["limit"].flatMap(Int.init) ?? 50))
                return ("message", 200, ["data": .array(page), "cursor": ["next": page.last?["id"] ?? .null]])
            default: return ("other", 200, ["data": .array([])])
            }
        }
        Self.note(name)
        if name == "list", query["limit"] == String(OCSessionClient.wholeList) { Self.note("whole list") }
        if name == "list", request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" { Self.note("plain list") }
        // The open conversation reads its own messages too.
        if name == "message" { Self.note("message " + parts[2]) }
        guard let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]),
              let data = try? JSONEncoder().encode(body) else { return }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
