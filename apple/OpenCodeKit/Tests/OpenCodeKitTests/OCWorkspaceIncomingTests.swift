import Foundation
import SwiftUI
import Synchronization
import Testing
#if os(macOS)
import AppKit
#endif
@testable import OpenCodeKit

@Suite(.serialized) @MainActor
struct OCWorkspaceIncomingTests {
    @Test func workerBurstKeepsVisibleWordsAndHiddenRequestsInStreamOrderAcrossReconnect() async throws {
        let (workspace, thread, profile) = try await readyWorkspace(.init(
            active: ["ses_1": ["status": "running"]],
            recent: [assistant("msg_2", ""), user("msg_1", "Start")], keepEventStreamOpen: true))
        let follower = Task { await workspace.follow() }
        defer {
            follower.cancel()
            workspace.deactivate()
            workspace.api.transport.retire()
            cleanUp(profile)
        }
        let revision = workspace.taskRevision
        try await eventually("the stream's initial frame", within: .seconds(8)) { workspace.taskRevision > revision }
        let stream = try #require(FixtureProtocol.eventStream.withLock { $0 })

        func frame(_ type: String, _ data: OCValue) throws -> String {
            "data: " + (try (["type": .string(type), "data": data] as OCValue).json()) + "\n\n"
        }
        let start: OCValue = ["sessionID": "ses_1", "assistantMessageID": "msg_2", "ordinal": 0]
        var burst = try frame("session.text.started", start)
        let output = String(repeating: "invented output\n", count: 1_600)
        for worker in 0..<20 {
            let id = OCValue.string("ses_worker_\(worker)")
            let request = OCValue.string("form_\(worker)")
            burst += try frame("session.tool.success", ["sessionID": id, "name": "read",
                                                       "content": [["type": "text", "text": .string(output)]]])
            burst += try frame("form.created", ["form": ["sessionID": id, "id": request]])
            if worker != 19 { burst += try frame("form.replied", ["sessionID": id, "id": request]) }
            var delta = start
            delta["delta"] = .string("\(worker) ")
            burst += try frame("session.text.delta", delta)
        }
        stream.send(burst)
        let ordered = (0..<20).map { "\($0) " }.joined()
        try await eventually("the burst's ordered words and last form", within: .seconds(8)) { workspace.taskDecisionOwners == ["ses_worker_19"]
            && thread.transcriptRows.last?.parts.first?.text == ordered }
        FixtureProtocol.state.withLock { $0.recent[0] = assistant("msg_2", ordered + "after reconnect") }
        stream.close()
        try await eventually("the new stream after reconnect", within: .seconds(8)) {
            FixtureProtocol.state.withLock { $0.streamReads } == 2 && FixtureProtocol.eventStream.withLock { $0 != nil }
        }
        let next = try #require(FixtureProtocol.eventStream.withLock { $0 })
        next.send(try frame("form.created", ["form": ["id": "next", "sessionID": "ses_hidden"]]))
        try await eventually("the recovered words and new hidden form", within: .seconds(8)) { workspace.taskDecisionOwners == ["ses_hidden"]
            && thread.rows.last?.parts.first?.text == ordered + "after reconnect"
        }
    }

    @Test func reconciliationCanShowNewHistoryWhileTheChildListIsStillLoading() async throws {
        let (workspace, thread, profile) = try await readyWorkspace()
        defer {
            FixtureProtocol.release(FixtureProtocol.heldChildren)
            workspace.deactivate()
            workspace.api.transport.retire()
            cleanUp(profile)
        }
        FixtureProtocol.state.withLock {
            $0.holdChildren = true
            $0.recent.insert(assistant("msg_3", "New message"), at: 0)
            $0.active["ses_child"] = ["status": "running"]
            $0.child = ["id": "ses_child", "parentID": "ses_1", "title": "Worker",
                        "location": ["directory": "/fixture/home/Projects/alpha"]]
            $0.globalForms = [["id": "frm_service", "sessionID": "global", "metadata": ["kind": "mcp-elicitation"]]]
        }
        workspace.acceptEvent(["type": "server.connected"])
        try await eventually { FixtureProtocol.heldChildren.withLock { $0 != nil } }
        try await eventually { thread.rows.last?.id == "msg_3" && thread.connected }
        // The child and its form must become visible even though the old list
        // is still held and the helper works in the parent's own folder.
        workspace.acceptEvent(["type": "session.created", "data": ["sessionID": "ses_child", "parentID": "ses_1"]])
        try await eventually { thread.childIDs == ["ses_child"] && thread.forms.contains { $0["id"] == "frm_service" } }
        #expect(FixtureProtocol.heldChildren.withLock { $0 != nil })
        FixtureProtocol.release(FixtureProtocol.heldChildren)
        try await eventually { !thread.reconcilingChildren }
        #expect(thread.childIDs == ["ses_child"])
    }

    @Test func aLateLocalCopyDoesNotRestoreChildrenAfterAnEmptyLiveList() async throws {
        let (workspace, _, profile) = try await readyWorkspace()
        let parent = try OCSession(raw: ["id": "ses_1", "title": "Release"])
        let thread = OCThread(client: workspace.client, session: parent, profile: profile)
        defer { thread.deactivate(); workspace.deactivate(); workspace.api.transport.retire(); cleanUp(profile) }
        let archivedCopy = try OCSession(raw: ["id": "ses_from_disk", "parentID": "ses_1"])
        thread.refreshChildren()
        try await eventually { !thread.reconcilingChildren }
        thread.restore(messages: [], children: [archivedCopy])
        #expect(thread.childSessions.isEmpty)
    }

    @Test func aChildUpdateReadsOnlyThatChildWithoutReopeningItsSiblings() async throws {
        let child: OCValue = ["id": "ses_child", "parentID": "ses_1", "title": "Starting"]
        let (workspace, thread, profile) = try await readyWorkspace(.init(child: child, listChildren: true))
        defer { workspace.deactivate(); workspace.api.transport.retire(); cleanUp(profile) }
        try await eventually { thread.childSessions.first?.sidebarTitle == "Starting" }
        let count = FixtureProtocol.state.withLock { state in
            state.child["title"] = "Finished"
            return state.childListReads
        }
        workspace.acceptEvent(["type": "session.updated", "data": ["sessionID": "ses_child", "parentID": "ses_1"]])
        try await eventually { thread.childSessions.first?.sidebarTitle == "Finished" }
        #expect(FixtureProtocol.state.withLock { $0.childListReads } == count)
        #expect(FixtureProtocol.state.withLock { $0.childReads } == 1)
    }

    @Test func aChildCounterUpdateDoesNotReprojectItsSiblings() async throws {
        let (workspace, thread, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); workspace.api.transport.retire(); cleanUp(profile) }
        try await eventually { !thread.reconcilingChildren }

        func worker(_ id: String, tokens: Int, idle: OCValue = .null) throws -> OCSession {
            try OCSession(raw: ["id": .string(id), "parentID": .string(thread.id), "title": "Worker",
                                "time": ["created": 1, "updated": .init(integerLiteral: tokens), "idle": idle],
                                "tokens": ["input": .init(integerLiteral: tokens)]])
        }
        let ids = (0..<100).map { "ses_worker_\($0)" }
        thread.childSessions = try ids.map { try worker($0, tokens: 1) }
        let unchanged = thread.transcriptChildren
        let updated = Array(ids.prefix(20))
        var incoming = try Dictionary(uniqueKeysWithValues: updated.map { ($0, try worker($0, tokens: 2)) })
        thread.cachedChild = { incoming[$0] }
        var confirmations: [String] = []
        thread.confirmChildView = { confirmations.append($0.id); return $0 }

        let start = ContinuousClock.now
        for id in updated { thread.childChanged(id) }
        try await eventually {
            thread.childSessions.filter { $0.raw["tokens"]["input"].int == 2 }.count == updated.count
        }
        if ProcessInfo.processInfo.environment["OC_RELEASE_CHILD_TIMING"] != nil {
            let time = start.duration(to: .now).components
            let milliseconds = time.seconds * 1_000 + time.attoseconds / 1_000_000_000_000_000
            print("CHILD_TIMING workers=\(ids.count) updates=\(updated.count) confirmations=\(confirmations.count) ms=\(milliseconds)")
        }
        let count = ProcessInfo.processInfo.environment["OC_RELEASE_CHILD_TIMING"] == "baseline"
            ? updated.count * ids.count : updated.count
        #expect(confirmations.count == count)
        #expect(Set(confirmations).isSuperset(of: updated))
        #expect(thread.transcriptChildren == unchanged)
        #expect(thread.childIDs.count == ids.count)

        let id = try #require(updated.first)
        let settled = try worker(id, tokens: 3, idle: 3)
        incoming[id] = settled
        thread.childChanged(id)
        try await eventually { thread.transcriptChildren.first(where: { $0.id == id }) == settled }
        #expect(confirmations.count == count + (count == updated.count ? 1 : ids.count))
        #expect(confirmations.dropFirst(count).contains(id))
        #expect(thread.childIDs.count == ids.count)
    }

    @Test func anotherChildCanAppearWhileAFailedChildWaitsToRetry() async throws {
        let child: OCValue = ["id": "ses_child", "parentID": "ses_1", "title": "Recovers"]
        let (workspace, thread, profile) = try await readyWorkspace(.init(child: child, failNextChildReads: 2))
        defer { workspace.deactivate(); workspace.api.transport.retire(); cleanUp(profile) }
        func announce(_ id: String) {
            workspace.acceptEvent(["type": "session.created", "data": ["sessionID": .string(id), "parentID": "ses_1"]])
        }
        announce("ses_child")
        try await eventually("the first child's second failed read") { FixtureProtocol.state.withLock { $0.childReads == 2 } }
        announce("ses_sibling")
        try await eventually("the sibling before the failed child's next retry", within: .seconds(1)) {
            thread.childIDs.contains("ses_sibling")
        }
        #expect(!thread.childIDs.contains("ses_child"))
        try await eventually("the first child after recovery") { thread.childIDs == ["ses_child", "ses_sibling"] }
    }

    @Test func activeUpdatesClearAfterInterruptionsDespiteAssistantText() async throws {
        let (workspace, thread, profile) = try await readyWorkspace(.init(
            active: ["ses_1": ["status": "running"]], recent: [assistant("msg_2", "Running checks"), user("msg_1", "Start")]))
        defer { cleanUp(profile) }
        #expect(workspace.isOnline && workspace.busy && thread.connected && thread.working)
        FixtureProtocol.state.withLock { $0.offline = true }
        await workspace.synchronize()
        #expect(!workspace.isOnline && !workspace.busy && workspace.active.isEmpty && workspace.error != nil)
        #expect(!thread.connected && !thread.working && thread.active.isEmpty && thread.error != nil)
        FixtureProtocol.state.withLock { $0.offline = false }
        await workspace.synchronize()
        #expect(workspace.isOnline && workspace.busy && thread.connected && thread.working && workspace.error == nil)
        await thread.stop()
        #expect(FixtureProtocol.state.withLock { $0.interruptResumes } == [nil])
        #expect(thread.connected && !thread.working && thread.active.isEmpty)
        #expect(thread.rows.last?.parts.first?.text == "Still running checks")
        await workspace.refresh()
        #expect(workspace.isOnline && !workspace.busy && workspace.active.isEmpty)
    }

    @Test func stopDropsOnlyTheSamePendingInterruptAndCanRetryAfterFailure() async throws {
        let (workspace, thread, profile) = try await readyWorkspace(.init(
            active: ["ses_1": ["status": "running"]], holdInterrupt: true))
        defer {
            FixtureProtocol.release(FixtureProtocol.heldInterrupt)
            workspace.deactivate()
            workspace.api.transport.retire()
            cleanUp(profile)
        }
        let queued: OCValue = ["id": "msg_queued", "type": "user", "delivery": "steer",
                               "payload": ["text": "Next", "metadata": [OCSessionClient.ownerKey: true]]]
        FixtureProtocol.state.withLock { $0.promptInbox = [queued] }
        thread.inbox = [queued]
        let first = Task { await thread.stop() }
        try await eventually { FixtureProtocol.heldInterrupt.withLock { $0 != nil } }

        await thread.stop()
        #expect(FixtureProtocol.state.withLock { $0.interruptResumes } == ["true"])

        FixtureProtocol.state.withLock { $0.promptInbox = [] }
        thread.inbox = []
        await thread.stop()
        #expect(FixtureProtocol.state.withLock { $0.interruptResumes } == ["true", nil])

        FixtureProtocol.release(FixtureProtocol.heldInterrupt)
        await first.value
        #expect(thread.error != nil)

        FixtureProtocol.state.withLock { $0.promptInbox = [queued] }
        thread.inbox = [queued]
        await thread.stop()
        #expect(FixtureProtocol.state.withLock { $0.interruptResumes } == ["true", nil, "true"])
        #expect(thread.error == nil)
    }

    @Test(arguments: [false, true])
    func stockHeartbeatRecoversFailedHistoryWithoutPollingHealthySnapshots(timedOut: Bool) async throws {
        let (workspace, thread, profile) = try await readyWorkspace(.init(keepEventStreamOpen: true))
        let visible = thread.rows
        let startupRevision = workspace.taskRevision
        let follower = Task { await workspace.follow() }
        defer {
            follower.cancel()
            workspace.deactivate()
            workspace.api.transport.retire()
            cleanUp(profile)
        }
        // This revision changes only after the stream's data frame is processed.
        try await eventually { workspace.taskRevision > startupRevision }
        let stream = try #require(FixtureProtocol.eventStream.withLock { $0 })

        FixtureProtocol.state.withLock { $0.failHistory = !timedOut; $0.timeOutHistory = timedOut }
        await thread.synchronize()
        let stayedConnected = thread.connected
        let banner = thread.error ?? workspace.error
        #expect(stayedConnected == timedOut)
        #expect((banner == nil) == timedOut)
        #expect(thread.rows == visible)
        FixtureProtocol.state.withLock {
            $0.failHistory = false
            $0.timeOutHistory = false
            $0.recent.insert(assistant("msg_3", "Recovered"), at: 0)
        }

        stream.send(": heartbeat\n\n")
        try await eventually { thread.connected && thread.error == nil && thread.rows.last?.id == "msg_3" }
        #expect(thread.rows.dropLast().elementsEqual(visible))
        #expect(FixtureProtocol.state.withLock { $0.streamReads } == 1)

        let counts = FixtureProtocol.state.withLock { ($0.listReads, $0.historyReads) }
        // A following data frame for another session confirms the reader received the heartbeat.
        stream.send(": heartbeat\n\ndata: " + #"{"type":"form.created","data":{"form":{"id":"form_other","sessionID":"ses_other"}}}"# + "\n\n")
        try await eventually { workspace.taskDecisionOwners == ["ses_other"] }
        try await Task.sleep(for: .milliseconds(400))
        #expect(FixtureProtocol.state.withLock { ($0.listReads, $0.historyReads) } == counts)
    }

    @Test(arguments: [false, true])
    func stockHeartbeatRetriesAnIndividualWorkspaceTimeout(activity: Bool) async throws {
        let (workspace, thread, profile) = try await readyWorkspace(.init(keepEventStreamOpen: true))
        let startupRevision = workspace.taskRevision
        let follower = Task { await workspace.follow() }
        defer {
            follower.cancel()
            workspace.deactivate()
            workspace.api.transport.retire()
            cleanUp(profile)
        }
        try await eventually { workspace.taskRevision > startupRevision }
        let stream = try #require(FixtureProtocol.eventStream.withLock { $0 })

        FixtureProtocol.state.withLock {
            $0.timeOutActivity = activity
            $0.timeOutRootList = !activity
        }
        await workspace.synchronize()
        let keptConnection = workspace.isOnline && thread.connected
        let banner = thread.error ?? workspace.error
        #expect(keptConnection && banner == nil)

        FixtureProtocol.state.withLock {
            $0.timeOutActivity = false
            $0.timeOutRootList = false
            if activity { $0.active = ["ses_1": ["status": "running"]] }
            else {
                $0.root = ["id": "ses_1", "title": "Refreshed", "location": ["directory": "/fixture/home/Projects/alpha"]]
            }
        }
        stream.send(": heartbeat\n\n")
        if activity {
            try await eventually { thread.working }
        } else {
            try await eventually { workspace.sessions.first?.title == "Refreshed" }
        }
        #expect(FixtureProtocol.state.withLock { $0.streamReads } == 1)
    }

    @Test func unrelatedEventRecoversTheDirectoryAfterTheThreadReconnectsFirst() async throws {
        let (workspace, thread, profile) = try await readyWorkspace()
        defer {
            workspace.deactivate()
            cleanUp(profile)
        }
        FixtureProtocol.state.withLock { $0.failActivity = true }
        await workspace.refresh()
        #expect(!workspace.isOnline && !thread.connected && workspace.error != nil)
        FixtureProtocol.state.withLock {
            $0.failActivity = false
            $0.additionalRoots = [["id": "ses_new", "location": ["directory": "/fixture/new"]]]
        }
        await thread.synchronize()
        #expect(workspace.isOnline && thread.connected && thread.error == nil)
        #expect(workspace.error != nil && workspace.sessions.map(\.id) == ["ses_1"])
        let (listReads, historyReads) = FixtureProtocol.state.withLock { ($0.listReads, $0.historyReads) }

        workspace.acceptEvent(["type": "session.text.delta", "data": ["sessionID": "ses_other"]])
        try await eventually { workspace.error == nil && workspace.sessions.contains { $0.id == "ses_new" } }
        try await Task.sleep(for: .milliseconds(200))
        #expect(FixtureProtocol.state.withLock { $0.listReads == listReads + 1 && $0.historyReads == historyReads })
    }

    @Test func aPasswordRequestThatCouldntBeReadIsReadAgain() async throws {
        let (workspace, _, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        await workspace.refreshSecrets()
        #expect(workspace.secretRequests.isEmpty)
        FixtureProtocol.state.withLock {
            $0.secrets = [["id": "sec_1", "sessionID": "ses_1", "kind": "password", "service": "Example"]]
        }
        workspace.acceptEvent(["type": "session.text.delta", "data": ["sessionID": "ses_other"]])
        try await eventually { workspace.secretRequests.map(\.id) == ["sec_1"] }
        // What is typed in its card has to survive a short break in the connection.
        FixtureProtocol.state.withLock { $0.failActivity = true }
        await workspace.refresh()
        #expect(!workspace.isOnline)
        #expect(workspace.secrets(in: "ses_1").map(\.id) == ["sec_1"])
    }

    @Test func aReadThatKeepsFailingIsNotRepeatedForEveryEvent() async throws {
        let (workspace, _, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        // Keep the retry window well beyond this test's short real-time loop on a loaded runner.
        workspace.retryPause = .seconds(30)
        FixtureProtocol.state.withLock { $0.failActivity = true }
        await workspace.refresh()
        #expect(!workspace.isOnline)
        let reads = FixtureProtocol.state.withLock { $0.listReads }
        for _ in 0..<4 {
            workspace.acceptEvent(["type": "session.text.delta", "data": ["sessionID": "ses_other"]])
            try await Task.sleep(for: .milliseconds(210))
        }
        #expect(FixtureProtocol.state.withLock { $0.listReads } == reads + 1)
    }

    @Test func aPluginsOwnEventDoesntReadTheConversationAgain() async throws {
        let (workspace, _, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let reads = FixtureProtocol.state.withLock { $0.historyReads }
        workspace.acceptEvent(["type": "rpc.unbound.proactive.updated", "data": [:]])
        try await Task.sleep(for: .milliseconds(400))
        #expect(FixtureProtocol.state.withLock { $0.historyReads } == reads)
        workspace.acceptEvent(["type": "rpc.unbound.proactive.updated", "data": ["sessionID": "ses_1"]])
        try await eventually { FixtureProtocol.state.withLock { $0.historyReads } == reads + 1 }
    }

    @Test func shortNativePageSuppressesAnAnchorWithNoEarlierMessages() async throws {
        let (workspace, thread, profile) = try await readyWorkspace(.init(
            recent: [assistant("msg_4", "Draft"), user("msg_3", "Ask")], olderCursor: "stock-anchor"))
        defer { cleanUp(profile) }
        #expect(workspace.isOnline && thread.rows.map(\.id) == ["msg_3", "msg_4"] && thread.older == nil)
        await thread.loadOlder()
        #expect(FixtureProtocol.state.withLock { $0.olderReads == 0 })
        FixtureProtocol.state.withLock { $0.recent = [assistant("msg_5", "Next"), assistant("msg_4", "Final"), user("msg_3", "Ask")] }
        await thread.synchronize()
        #expect(thread.rows.map(\.id) == ["msg_3", "msg_4", "msg_5"] && thread.older == nil)
        #expect(thread.rows.first(where: { $0.id == "msg_4" })?.parts.first?.text == "Final")
    }

    @Test func permissionProjectUsesTheSessionNameBeforeTheTaskIndexLoads() async throws {
        let (workspace, thread, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        #expect(workspace.taskDirectory == nil)
        #expect(workspace.permissionProjectTitle(for: thread.id) == "Release check")
        let unnamed = try OCSession(raw: ["id": "ses_beta", "location": ["directory": "/fixture/home/Projects/beta"]])
        workspace.sessions.append(unnamed)
        #expect(workspace.permissionProjectTitle(for: unnamed.id) == nil)
        #expect(workspace.permissionProjectTitle(for: "ses_missing") == nil)
    }

    @Test func aFailedTaskPermissionSaveNamesTheTaskAndProjectAfterLeaving() async throws {
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_1", "title": "Check the draft"])
        let (workspace, thread, profile) = try await readyWorkspace(.init(child: child.raw))
        defer { workspace.deactivate(); cleanUp(profile) }
        let task = OCTaskRecord(session: child, channel: thread.session, status: .needsYou, decision: nil)
        let grant = OCPermissionGrant(sessionID: child.id, requestID: "per_fixture", action: "shell", resources: [])
        let answer = OCPermissionAnswer(sessionID: child.id, requestID: grant.requestID, decision: .always,
                                        action: "shell", grant: grant, place: "task." + child.id)
        let (waiting, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        workspace.permissionGrantTask = Task { for await _ in waiting {} }

        try await workspace.answer(answer, task: task)
        let save = try #require(workspace.permissionGrantTask)
        let other = try OCSession(raw: ["id": "ses_other", "title": "Other chat"])
        workspace.sessions = [other]
        workspace.selected = other
        workspace.thread = nil
        release.finish()
        await save.value

        let notice = try #require(workspace.permissionNotice)
        #expect(notice.hasPrefix("Allowed once for “Check the draft” in “Release check”, but not always."))
        #expect(workspace.permissionReceipts.isEmpty)
    }

    @Test func permissionAndFormStatesAndIdleActiveReset() async throws {
        let (workspace, thread, profile) = try await readyWorkspace(.init(active: ["ses_1": ["status": "running"]]))
        defer { cleanUp(profile) }
        #expect(!thread.waitingForUser && thread.permissions.isEmpty && thread.forms.isEmpty)
        FixtureProtocol.state.withLock { $0.permissions = [["id": "perm_1", "permission": "bash"]] }
        await thread.synchronize()
        #expect(thread.waitingForUser && thread.permissions.count == 1 && thread.forms.isEmpty)
        FixtureProtocol.state.withLock { $0.permissions = []; $0.forms = [["id": "form_1", "title": "Branch"]] }
        await thread.synchronize()
        #expect(thread.waitingForUser && thread.permissions.isEmpty && thread.forms.count == 1)
        FixtureProtocol.state.withLock { $0.forms = []; $0.active = [:]; $0.recent = [assistant("msg_3", "Continuing work"), user("msg_1", "Hello")] }
        await workspace.refresh()
        await thread.synchronize()
        #expect(!thread.waitingForUser && workspace.isOnline && !workspace.busy && thread.connected && !thread.working)
        #expect(thread.rows.last?.parts.first?.text == "Continuing work")
    }

    @Test func resumingReconcilesInPlaceWithoutAFalseDisconnectOrAnEmptyChat() async throws {
        let (workspace, thread, profile) = try await readyWorkspace(.init(
            active: ["ses_1": ["status":"running"]], forms: [["id":"form_1","title":"Branch"]]))
        defer { workspace.deactivate(); cleanUp(profile) }
        let rows = thread.rows
        let epoch = workspace.taskConnectionEpoch
        workspace.suspend()
        #expect(!rows.isEmpty && thread.rows == rows)
        #expect(workspace.taskConnectionEpoch != epoch)
        #expect(workspace.thread === thread && workspace.isOnline && thread.connected)
        #expect(thread.waitingForUser && thread.working && thread.error == nil)
        FixtureProtocol.state.withLock { state in
            state.forms = []
            state.active = [:]
            state.recent = [assistant("msg_3","Finished"), assistant("msg_2","Ready"), user("msg_1","Hello")]
        }
        await workspace.synchronize()
        #expect(workspace.thread === thread && workspace.isOnline && thread.connected)
        #expect(!thread.waitingForUser && !thread.working)
        #expect(thread.rows.map(\.id) == ["msg_1","msg_2","msg_3"])
    }

    @Test func visitingATaskPreservesTheOriginalTranscriptAndListScope() async throws {
        let (workspace, original, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let root = try OCSession(raw: ["id":"ses_elsewhere", "title":"Other project"])
        let child = try OCSession(raw: ["id":"ses_child","parentID":"ses_elsewhere","title":"Follow up"])
        let item = OCTaskRecord(session: child, channel: root, status: .idle, decision: nil)
        let rows = original.rows
        workspace.openTask(item, fromBoard: true)
        #expect(workspace.thread?.id == child.id && workspace.boardThread === original)
        #expect(workspace.taskVisit?.origin === original && workspace.activeID == child.id)
        #expect(workspace.taskVisit?.fromBoard == true)
        workspace.closeTask()
        #expect(workspace.thread === original && workspace.thread?.rows == rows)
        #expect(workspace.taskVisit == nil && workspace.boardThread === original)
        workspace.openTask(item, fromBoard: true)
        workspace.acceptEvent(["type":"session.deleted", "data":["sessionID":.string(child.id)]])
        #expect(workspace.thread === original && workspace.taskVisit == nil)
        workspace.openTask(item, fromBoard: true)
        workspace.select(root)
        #expect(workspace.taskVisit == nil && workspace.boardThread?.id == root.id)
    }

    @Test func returningFromTaskChatRestoresTheOriginBoardFilters() async throws {
        let (workspace, original, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let root = try OCSession(raw: ["id": "ses_elsewhere", "title": "Other project"])
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_elsewhere", "title": "Follow up"])
        let item = OCTaskRecord(session: child, channel: root, status: .idle, decision: nil)
        let filters = OCTaskBoardFilters(channelSelection: .channel(root.id), all: false, grouping: .date,
                                        search: true, query: "Follow up", requests: 1)

        workspace.openTask(item, fromBoard: true)
        original.taskBoardFilters = filters
        #expect(workspace.thread?.taskBoardFilters == nil)
        workspace.closeTask()

        let owner = try #require(workspace.boardThread)
        #expect(owner === original)
        #expect(OCTaskBoardFilters.opening(saved: owner.taskBoardFilters, requests: 1, showsToday: false) == filters)
        #expect(OCTaskBoardFilters.opening(saved: owner.taskBoardFilters, requests: 2, showsToday: false)
                == OCTaskBoardFilters(grouping: .date, requests: 2))
    }

    @Test func switchingTasksLayoutsKeepsFiltersBeforeTheOriginalBoardDisappears() throws {
        let (workspace, profile) = try makeWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let session = try OCSession(raw: ["id": "ses_1", "title": "Test project"])
        let thread = OCThread(client: workspace.client, session: session, profile: profile)
        let panel = OCProjectWork(workspace: workspace, thread: thread, panel: true, page: .constant(nil),
                                  requests: 1, onSettings: {}, onClose: {}, onOpenArtifact: { _ in })
        let filters = OCTaskBoardFilters(channelSelection: .channel(thread.id), grouping: .date,
                                         search: true, query: "Follow up", requests: 1)
        panel.boardFilters = filters

        let tab = OCProjectWork(workspace: workspace, thread: thread, page: .constant(nil),
                                requests: 1, onSettings: {}, onClose: {}, onOpenArtifact: { _ in })
        #expect(tab.boardFilters == filters)

        let reopened = OCProjectWork(workspace: workspace, thread: thread, page: .constant(nil),
                                     requests: 2, onSettings: {}, onClose: {}, onOpenArtifact: { _ in })
        #expect(reopened.boardFilters == OCTaskBoardFilters(grouping: .date, requests: 2))
        let latest = OCTaskBoardFilters(grouping: .date, search: true, query: "Latest", requests: 2)
        reopened.boardFilters = latest
        panel.boardFilters = filters
        #expect(thread.taskBoardFilters == latest)
    }

    @Test func theConversationBesideAnOpenTaskStaysCurrent() async throws {
        let (workspace, original, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let child = try OCSession(raw: ["id": "ses_child", "parentID": .string(original.id), "title": "Follow up"])
        workspace.openTask(OCTaskRecord(session: child, channel: original.session, status: .idle, decision: nil), fromBoard: false)
        workspace.showsOrigin = true
        FixtureProtocol.state.withLock { $0.recent = [assistant("msg_3", "Latest"), assistant("msg_2", "Ready"), user("msg_1", "Hello")] }
        workspace.acceptEvent(["type": "session.execution.succeeded", "data": ["sessionID": .string(original.id)]])
        try await eventually { original.rows.map(\.id) == ["msg_1", "msg_2", "msg_3"] }
        #expect(workspace.activeID == child.id && workspace.shownOrigin === original)
    }

    @Test func deletingAChannelTakesItsOpenTaskWithIt() async throws {
        let (workspace, original, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let child = try OCSession(raw: ["id": "ses_child", "parentID": .string(original.id), "title": "Follow up"])
        workspace.openTask(OCTaskRecord(session: child, channel: original.session, status: .idle, decision: nil), fromBoard: true)
        #expect(workspace.activeID == child.id)
        workspace.acceptEvent(["type": "session.deleted", "data": ["sessionID": .string(original.id)]])
        #expect(workspace.thread == nil && workspace.taskVisit == nil)
        #expect(!workspace.sessions.contains { $0.id == original.id })
    }

    @Test func aTaskOpenedFromAnotherChannelGoesOnlyWithItsOwn() async throws {
        let (workspace, original, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let root = try OCSession(raw: ["id": "ses_elsewhere", "title": "Other project"])
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_elsewhere", "title": "Follow up"])
        let item = OCTaskRecord(session: child, channel: root, status: .idle, decision: nil)
        workspace.openTask(item, fromBoard: true)
        workspace.acceptEvent(["type": "session.deleted", "data": ["sessionID": .string(root.id)]])
        #expect(workspace.thread === original && workspace.taskVisit == nil)
        workspace.openTask(item, fromBoard: true)
        workspace.acceptEvent(["type": "session.deleted", "data": ["sessionID": .string(original.id)]])
        #expect(workspace.activeID == child.id && workspace.taskVisit == nil)
    }

    @Test(arguments: [false, true]) func droppedEventStreamClearsKnownActivityBeforeReconnect(httpUnavailable: Bool) async throws {
        let (workspace, thread, profile) = try await readyWorkspace(.init(active: ["ses_1": ["status": "running"]], streamUnavailable: httpUnavailable))
        defer { workspace.deactivate(); cleanUp(profile) }
        #expect(workspace.busy && thread.working)
        let stream = Task { await workspace.follow() }
        defer { stream.cancel() }
        try await eventually {
            FixtureProtocol.state.withLock { $0.streamReads > 0 } && !workspace.isOnline
        }
        #expect(workspace.active.isEmpty && !workspace.busy)
        #expect(thread.active.isEmpty && !thread.working && !thread.connected)
        #expect(workspace.error != nil && thread.error == workspace.error)
        if httpUnavailable { #expect(workspace.error == "OpenCode event stream is unavailable.") }
        stream.cancel()
        await stream.value
    }

    @Test(arguments: [false, true])
    func admittedPromptDoesNotWaitForTheEventStream(reopen: Bool) async throws {
        let (workspace, thread, profile) = try await readyWorkspace(.init(
            active: ["ses_1": ["status": "running"]], keepEventStreamOpen: true))
        let revision = workspace.taskRevision
        let follower = Task { await workspace.follow() }
        defer {
            follower.cancel()
            workspace.deactivate()
            workspace.api.transport.invalidateAndCancel()
            cleanUp(profile)
        }
        try await eventually { workspace.taskRevision > revision && thread.working }
        let stream = try #require(FixtureProtocol.eventStream.withLock { $0 })

        // The fixture accepts the POST into its inbox without emitting any prompt events.
        thread.composer.text = "Accepted without an event"
        await thread.submit()
        let id = try #require(thread.visibleInbox.first?.id)
        #expect(thread.visibleInbox.first?.ownerMessage?.text == "Accepted without an event")
        #expect(thread.working && thread.composer.pending == nil && thread.deliveryError == nil)
        #expect(thread.error == nil && workspace.error == nil && !thread.rows.contains { $0.id == id })

        if reopen {
            stream.close()
            try await eventually { !workspace.isOnline }
            #expect(!thread.connected && thread.visibleInbox.map(\.id) == [id])
            #expect(thread.composer.pending == nil && thread.deliveryError == nil)
            try await eventually { FixtureProtocol.state.withLock { $0.streamReads } == 2 && thread.connected }
        }

        FixtureProtocol.state.withLock {
            $0.recent.insert(user(id, "Accepted without an event"), at: 0)
            $0.promptInbox = []
        }
        let current = try #require(FixtureProtocol.eventStream.withLock { $0 })
        // Deliver the delayed notification only after the ordinary bubble was already visible.
        current.send(#"data: {"type":"session.status","data":{"sessionID":"ses_1"}}"# + "\n\n")
        try await eventually { thread.rows.contains { $0.id == id } }
        #expect(thread.rows.count { $0.id == id } == 1 && thread.visibleInbox.isEmpty)
        #expect(thread.error == nil && workspace.error == nil)
        #expect(FixtureProtocol.state.withLock { $0.promptPosts } == [id])
    }

    @Test func nativeEventsCoalesceWithoutBlockingChatOnDirectoryRead() async throws {
        let (workspace, thread, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        defer { FixtureProtocol.release(FixtureProtocol.heldList) }
        FixtureProtocol.state.withLock { state in
            state.listReads = 0
            state.historyReads = 0
            state.holdList = true
            state.recent = [assistant("msg_3", "Latest"), user("msg_1", "Hello")]
        }
        for _ in 0..<12 {
            workspace.acceptEvent(["type": "session.text.delta", "data": ["sessionID": "ses_unrelated"]])
        }
        try await Task.sleep(for: .milliseconds(230))
        #expect(FixtureProtocol.state.withLock { $0.historyReads == 0 })

        for _ in 0..<12 {
            workspace.acceptEvent(["type": "session.renamed", "data": ["sessionID": "ses_unrelated"]])
            workspace.acceptEvent(["type": "session.text.delta", "data": ["sessionID": "ses_1"]])
        }
        try await eventually {
            FixtureProtocol.heldList.withLock { $0 != nil } && thread.rows.last?.id == "msg_3"
        }
        #expect(FixtureProtocol.state.withLock { $0.listReads == 1 && $0.historyReads == 1 })
        FixtureProtocol.release(FixtureProtocol.heldList)
    }

    @Test func returningFromInactiveRetriesAnUnreadDraft() throws {
        FixtureProtocol.state.withLock { $0 = .init() }
        let profile = "fixture-" + UUID().uuidString
        let workspace = try makeWorkspace(profile: profile)
        let app = OpenCodeApplication()
        app.workspace = workspace
        let draftPath = OCDraftFile.path(profile: profile, id: "ses_1")
        try FileManager.default.createDirectory(at: draftPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not readable".utf8).write(to: draftPath)
        defer {
            workspace.deactivate()
            workspace.api.transport.retire()
            cleanUp(profile)
            try? FileManager.default.removeItem(at: draftPath)
        }
        let session = try OCSession(raw: ["id": "ses_1", "title": "Release check",
                                          "location": ["directory": "/fixture/home/Projects/alpha"]])
        workspace.select(session)
        let thread = try #require(workspace.thread)
        try #require(thread.draftReadFailed)
        let scene = UUID()
        app.scenePhase(scene, .active)
        app.scenePhase(scene, .inactive)
        try OCDraftFile(text: "Stored before the app was active").store(at: draftPath)
        app.scenePhase(scene, .active)
        #expect(!thread.draftReadFailed)
        #expect(thread.composer.text == "Stored before the app was active")
    }

    @Test func aWindowThatStartsInTheBackgroundStartsTheWorkspaceBackgrounded() throws {
        FixtureProtocol.state.withLock { $0 = .init() }
        let profile = "fixture-" + UUID().uuidString
        let workspace = try makeWorkspace(profile: profile)
        let app = OpenCodeApplication()
        app.workspace = workspace
        defer {
            workspace.deactivate()
            workspace.api.transport.retire()
            cleanUp(profile)
        }
        app.scenePhase(UUID(), .background)
        #expect(workspace.sceneInBackground)
        #expect(workspace.eventReaderID(sceneOutsideBackground: true) == nil)
    }

    @Test func aWorkspaceSwappedInWhileBackgroundedStartsBackgrounded() throws {
        FixtureProtocol.state.withLock { $0 = .init() }
        let profile = "fixture-" + UUID().uuidString
        let workspace = try makeWorkspace(profile: profile)
        let app = OpenCodeApplication()
        app.workspace = workspace
        defer {
            app.workspace?.deactivate()
            workspace.api.transport.retire()
            cleanUp(profile)
        }
        let scene = UUID()
        app.scenePhase(scene, .active)
        app.scenePhase(scene, .background)
        #expect(workspace.sceneInBackground)
        app.synchronizeWorkspace(api: nil, profile: nil, restoredScope: nil)
        app.synchronizeWorkspace(api: workspace.api, profile: profile, restoredScope: nil)
        let next = try #require(app.workspace)
        #expect(next !== workspace)
        #expect(next.sceneInBackground)
        #expect(next.eventReaderID(sceneOutsideBackground: false) == nil)
    }

    #if os(macOS)
    @Test func closingAMacWindowWithoutABackgroundPhaseBackgroundsTheWorkspace() async throws {
        FixtureProtocol.state.withLock { $0 = .init() }
        let profile = "fixture-" + UUID().uuidString
        let workspace = try makeWorkspace(profile: profile)
        let app = OpenCodeApplication()
        app.server.selectServer = { _ in }
        app.server.resume(workspace.api, snapshot: nil)
        let serverProfile = try #require(app.server.selectedKey)
        app.workspace = workspace
        await workspace.synchronize()
        defer {
            workspace.deactivate()
            workspace.api.transport.retire()
            cleanUp(profile)
            cleanUp(serverProfile)
        }
        let host = NSHostingView(rootView: UnboundRoot(app: app)
            .environment(\.scenePhase, .active)
            .frame(width: 820, height: 560))
        let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 820, height: 560),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        try await eventually("mounting an active window returns to the foreground", within: .seconds(8)) {
            workspace.eventReaderID(sceneOutsideBackground: true) != nil && !workspace.sceneInBackground
        }
        window.contentView = nil
        window.close()
        try await eventually("closing the window backgrounds the workspace", within: .seconds(8)) {
            workspace.sceneInBackground && workspace.eventReaderID(sceneOutsideBackground: true) == nil
        }
        // The closed scene's ID must be gone, so a later window's background phase still counts.
        let reopened = UUID()
        app.scenePhase(reopened, .active)
        #expect(!workspace.sceneInBackground)
        app.scenePhase(reopened, .background)
        #expect(workspace.sceneInBackground)
    }
    #endif

    #if os(macOS)
    @Test(arguments: [false, true])
    func sharedChatSelectionKeepsThePaneAndFollowsTheNewChat(opensDrawing: Bool) async throws {
        let (workspace, original, profile) = try await readyWorkspace(.init())
        let app = OpenCodeApplication()
        app.workspace = workspace
        let wide = UUID(), compact = UUID()
        app.updateWindowRoom(.init(hasPaneRoom: true), for: compact)

        func mount(_ id: UUID, width: CGFloat) -> NSWindow {
            let bounds = CGRect(x: -6_000, y: 0, width: width, height: 620)
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: OCWorkbench(app: app, workspace: workspace, sceneID: id)
                .environment(workspace)
                .environment(workspace.catalogs)
                .environment(\.ocDecisionApp, app)
                .environment(\.scenePhase, .active))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            window.orderFrontRegardless()
            return window
        }
        let wideWindow = mount(wide, width: 1_160)
        let compactWindow = mount(compact, width: 700)
        defer {
            for window in [wideWindow, compactWindow] {
                window.contentView = nil
                window.close()
            }
            workspace.deactivate()
            workspace.api.transport.retire()
            cleanUp(profile)
        }
        try await eventually("both workbenches have reported room") {
            app.windowRoom(in: wide)?.hasPaneRoom == true && app.windowRoom(in: compact)?.hasPaneRoom == false
        }
        let wideRoom = app.windowRoom(in: wide)
        let compactRoom = app.windowRoom(in: compact)
        app.present(.connections, in: original, room: wideRoom)
        app.present(.connections, in: original, room: compactRoom)
        try #require(app.paneThread(in: wideRoom) === original)
        try #require(app.paneThread(in: compactRoom) === original)

        let drawing = OCOpened.drawing(.init(source: "<svg viewBox='0 0 40 40'></svg>", runs: false))
        if opensDrawing {
            app.open(drawing, room: compactRoom)
            #expect(app.windowPresentation(in: compactRoom)?.artifact?.item == drawing)
            #expect(app.shownPane(in: compactRoom) == nil)
            #expect(app.windowPresentation(in: wideRoom)?.pane == .connections && app.paneThread(in: wideRoom) === original)
        }

        let next = try OCSession(raw: ["id": "ses_next", "title": "Next", "location": ["directory": "/fixture/next"]])
        workspace.select(next)
        #expect(app.paneThread(in: wideRoom)?.id == original.id)
        if !opensDrawing { #expect(app.paneThread(in: compactRoom)?.id == original.id) }
        workspace.select(original.session)

        app.chooseSession(next, in: workspace, openingSettings: false, keepsTasksOpen: false, split: true, room: wideRoom)

        try await eventually("the open pane follows the new chat without closing") {
            app.windowPresentation(in: wideRoom)?.pane == .connections && app.paneThread(in: wideRoom)?.id == next.id
        }
        if opensDrawing {
            #expect(app.windowPresentation(in: compactRoom)?.artifact?.item == drawing && app.shownPane(in: compactRoom) == nil)
        } else {
            #expect(app.windowPresentation(in: compactRoom)?.pane == .connections && app.paneThread(in: compactRoom)?.id == original.id)
        }
        #expect(app.windowPresentation(in: wideRoom)?.artifact == nil)
    }

    @Test func closingTheSecondWindowDoesNotInterruptTheFirstWindowsStream() async throws {
        let (workspace, thread, profile) = try await readyWorkspace(.init(
            active: ["ses_1": ["status": "running"]],
            recent: [assistant("msg_2", ""), user("msg_1", "Start")], keepEventStreamOpen: true))
        let selection = OCServerSelection(loadToken: { _ in nil }, transport: nil, defaults: nil)
        let app = OpenCodeApplication(server: selection)
        selection.resume(workspace.api, snapshot: nil)
        selection.learn.finish()
        app.workspace = workspace

        var mounted = Set<Int>()
        var unmounted = Set<Int>()
        func mount(_ id: Int) -> NSWindow {
            let bounds = CGRect(x: -6_000, y: 0, width: 820, height: 560)
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: UnboundRoot(app: app).environment(\.scenePhase, .active)
                .onAppear { _ = mounted.insert(id) }
                .onDisappear { _ = unmounted.insert(id) })
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            window.orderFrontRegardless()
            return window
        }
        let first = mount(1)
        defer {
            first.contentView = nil
            first.close()
            workspace.deactivate()
            workspace.api.transport.retire()
            cleanUp(profile)
        }
        try await eventually("first window starts the event stream", within: .seconds(8)) {
            FixtureProtocol.eventStream.withLock { $0 != nil }
        }
        let firstStream = try #require(FixtureProtocol.eventStream.withLock { $0 })
        let second = mount(2)
        defer { second.contentView = nil; second.close() }
        try await eventually { mounted.contains(2) }
        second.contentView = nil
        second.close()
        try await eventually { unmounted.contains(2) }

        let start: OCValue = ["sessionID": "ses_1", "assistantMessageID": "msg_2", "ordinal": 0]
        var delta = start
        delta["delta"] = "Still live"
        let frames: [OCValue] = [
            ["type": "session.text.started", "data": start],
            ["type": "session.text.delta", "data": delta],
        ]
        for frame in frames { firstStream.send("data: " + (try frame.json()) + "\n\n") }
        try await eventually("the original stream still delivers text", within: .seconds(8)) {
            thread.transcriptRows.last?.parts.first?.text == "Still live"
        }
        #expect(FixtureProtocol.state.withLock { $0.streamReads } == 1)
    }

    @Test func leavingTheSetupTutorialForTheBackgroundSuspendsAndWakesTheWorkspace() async throws {
        let (workspace, _, profile) = try await readyWorkspace(.init(keepEventStreamOpen: true))
        let selection = OCServerSelection(loadToken: { _ in nil }, transport: nil, defaults: nil)
        let app = OpenCodeApplication(server: selection)
        selection.resume(workspace.api, snapshot: nil)
        selection.learn.update { $0.setupPage = "provider" }
        app.workspace = workspace
        try #require(app.learnSetupScreen == .tutorial)

        func content(_ phase: ScenePhase) -> some View {
            UnboundRoot(app: app).environment(\.scenePhase, phase)
        }
        let host = NSHostingView(rootView: content(.active))
        let bounds = CGRect(x: -6_000, y: 0, width: 820, height: 560)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.orderFrontRegardless()
        defer {
            window.contentView = nil
            window.close()
            workspace.deactivate()
            workspace.api.transport.retire()
            cleanUp(profile)
        }
        try await eventually("tutorial has a live connection", within: .seconds(8)) {
            FixtureProtocol.eventStream.withLock { $0 != nil }
        }
        let initialEpoch = workspace.connectionEpoch

        host.rootView = content(.background)
        try await eventually("tutorial suspends the workspace", within: .seconds(8)) {
            workspace.sceneInBackground && workspace.connectionEpoch > initialEpoch
        }
        host.rootView = content(.active)
        try await eventually("tutorial reconnects the workspace", within: .seconds(8)) {
            !workspace.sceneInBackground && FixtureProtocol.state.withLock { $0.streamReads } == 2
        }
    }
    #endif

    @Test func closingOneWindowLeavesAnotherWindowKeepingTheWorkspaceLive() throws {
        FixtureProtocol.state.withLock { $0 = .init() }
        let profile = "fixture-" + UUID().uuidString
        let workspace = try makeWorkspace(profile: profile)
        let app = OpenCodeApplication()
        app.workspace = workspace
        defer {
            workspace.deactivate()
            cleanUp(profile)
        }
        let first = UUID(), second = UUID()
        app.scenePhase(first, .active)
        app.scenePhase(second, .active)
        app.sceneClosed(first)
        #expect(!workspace.sceneInBackground)
        app.scenePhase(second, .background)
        #expect(workspace.sceneInBackground)
    }

    #if os(macOS)
    @Test func mountingAnActiveWindowReturnsTheWorkspaceToTheForeground() async throws {
        FixtureProtocol.state.withLock { $0 = .init() }
        let profile = "fixture-" + UUID().uuidString
        let workspace = try makeWorkspace(profile: profile)
        let app = OpenCodeApplication()
        app.server.selectServer = { _ in }
        app.server.resume(workspace.api, snapshot: nil)
        let serverProfile = try #require(app.server.selectedKey)
        app.workspace = workspace
        await workspace.synchronize()
        defer {
            workspace.deactivate()
            workspace.api.transport.retire()
            cleanUp(profile)
            cleanUp(serverProfile)
        }
        workspace.enterBackground(requiresVoiceStopControl: false)
        #expect(workspace.eventReaderID(sceneOutsideBackground: true) == nil)

        let host = NSHostingView(rootView: UnboundRoot(app: app)
            .environment(\.scenePhase, .active)
            .frame(width: 820, height: 560))
        let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 820, height: 560),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }

        try await eventually("mounting an active window returns to the foreground", within: .seconds(8)) {
            workspace.eventReaderID(sceneOutsideBackground: true) != nil
        }
    }
    #endif

    @Test func oneBackgroundedWindowKeepsAnotherWindowLive() throws {
        FixtureProtocol.state.withLock { $0 = .init() }
        let profile = "fixture-" + UUID().uuidString
        let workspace = try makeWorkspace(profile: profile)
        let app = OpenCodeApplication()
        app.workspace = workspace
        defer {
            workspace.deactivate()
            cleanUp(profile)
        }
        let first = UUID(), second = UUID()
        app.scenePhase(first, .active)
        app.scenePhase(second, .active)
        app.scenePhase(first, .background)
        #expect(workspace.eventReaderID(sceneOutsideBackground: true) != nil)
        app.scenePhase(second, .background)
        #expect(workspace.eventReaderID(sceneOutsideBackground: true) == nil)
        app.scenePhase(second, .active)
        #expect(workspace.eventReaderID(sceneOutsideBackground: true) != nil)
    }

    @Test func aTransientReadFailureKeepsTheOpenStreamAcceptingReceipts() async throws {
        let root: OCValue = ["id": "ses_1", "title": "Release check",
                             "location": ["directory": "/fixture/home/Projects/alpha"],
                             "time": ["created": 1, "idle": 10, "viewed": 10]]
        let (workspace, thread, profile) = try await readyWorkspace(.init(
            active: ["ses_1": ["status": "running"]],
            recent: [assistant("msg_2", ""), user("msg_1", "Start")],
            keepEventStreamOpen: true, root: root))
        let follower = Task { await workspace.follow() }
        defer {
            follower.cancel()
            workspace.deactivate()
            workspace.api.transport.retire()
            cleanUp(profile)
        }
        let revision = workspace.taskRevision
        try await eventually("the stream's initial frame", within: .seconds(8)) { workspace.taskRevision > revision }
        let stream = try #require(FixtureProtocol.eventStream.withLock { $0 })

        FixtureProtocol.state.withLock { $0.failActivity = true }
        await #expect(throws: (any Error).self) { try await workspace.readActivity() }
        #expect(!workspace.isOnline)
        FixtureProtocol.state.withLock { $0.failActivity = false }

        let data: OCValue = ["sessionID": .string(thread.id), "idle": 20]
        let event: OCValue = ["type": "session.viewed", "data": data, "durable": [
            "aggregateID": .string(thread.id), "seq": 2, "version": 1,
        ]]
        stream.send("data: " + (try event.json()) + "\n\n")
        try await eventually("the receipt on the surviving stream") {
            workspace.selected?.raw["time"]["viewed"].int == 20
        }
    }

    @Test func confirmedReadReceiptsDoNotReloadHistoryButUnconfirmedHintsCan() async throws {
        let (workspace, thread, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        try await Task.sleep(for: .milliseconds(230))
        let historyReads = FixtureProtocol.state.withLock { $0.historyReads }
        let data: OCValue = ["sessionID": .string(thread.id), "idle": 20]
        workspace.acceptEvent(["type": "session.viewed", "data": data, "durable": [
            "aggregateID": .string(thread.id), "seq": 2, "version": 1,
        ]])
        #expect(thread.session.raw["time"]["viewed"].int == 20)
        try await Task.sleep(for: .milliseconds(400))
        #expect(FixtureProtocol.state.withLock { $0.historyReads } == historyReads)

        workspace.acceptEvent(["type": "session.viewed", "data": data])
        try await eventually { FixtureProtocol.state.withLock { $0.historyReads } > historyReads }
    }

    @Test(arguments: [20, 15])
    func aReceiptAfterTheTaskDirectorySnapshotReconcilesTheMountedChat(_ receiptIdle: Int) async throws {
        let root: OCValue = ["id": "ses_1", "title": "Review", "outcome": "succeeded",
                             "time": ["idle": 30, "viewed": 10], "metadata": ["unbound.unread": 30]]
        let permission: OCValue = ["id": "per_fixture", "sessionID": "ses_1"]
        let form: OCValue = ["id": "form_fixture", "sessionID": "ses_1"]
        let (workspace, thread, profile) = try await readyWorkspace(.init(permissions: [permission], forms: [form], root: root))
        defer { workspace.deactivate(); cleanUp(profile) }
        FixtureProtocol.state.withLock { state in state.root?["time"]["viewed"] = 20 }
        await workspace.refreshBoard()

        #expect(workspace.taskDirectory?.channel(for: thread.id)?.raw["time"]["viewed"].int == 20)
        #expect(workspace.selected?.raw["time"]["viewed"].int == 10)
        #expect(thread.session.raw["time"]["viewed"].int == 10)
        let historyReads = FixtureProtocol.state.withLock { $0.historyReads }

        func deliver(_ idle: Int) {
            workspace.acceptEvent(["type": "session.viewed", "data": [
                "sessionID": .string(thread.id), "idle": .number(Decimal(idle)),
            ], "durable": ["aggregateID": .string(thread.id), "seq": 2, "version": 1]])
        }
        for idle in [receiptIdle, receiptIdle, 10] {
            deliver(idle)
            let sidebar = try #require(workspace.sessions.first(where: { $0.id == thread.id }))
            #expect(sidebar.raw["time"]["viewed"].int == 20)
            #expect(workspace.selected?.raw["time"]["viewed"].int == 20)
            #expect(thread.session.raw["time"]["viewed"].int == 20)
            #expect(sidebar.hasNewReply && sidebar.isMarkedUnread)
            #expect(thread.permissions == [permission])
            #expect(thread.forms == [form])
        }
        try await Task.sleep(for: .milliseconds(400))
        #expect(FixtureProtocol.state.withLock { $0.historyReads } == historyReads)
    }

    @Test func theStepsOfATaskDontReadTheConversationAgain() async throws {
        let child: OCValue = ["id": "ses_child", "parentID": "ses_1", "location": ["directory": "/fixture/alpha"]]
        let (workspace, thread, profile) = try await readyWorkspace(.init(child: child))
        defer { workspace.deactivate(); cleanUp(profile) }
        thread.childSessions = [try OCSession(raw: child)]
        FixtureProtocol.state.withLock { $0.historyReads = 0 }
        for kind in ["session.step.started", "session.tool.input.started", "session.tool.success", "session.text.ended", "session.step.ended"] {
            workspace.acceptEvent(["type": .string(kind), "data": ["sessionID": "ses_child"]])
        }
        try await Task.sleep(for: .milliseconds(400))
        #expect(FixtureProtocol.state.withLock { $0.historyReads == 0 })

        thread.childSessions = [try OCSession(raw: child)]
        workspace.acceptEvent(["type": "session.execution.succeeded", "data": ["sessionID": "ses_child"]])
        try await eventually { FixtureProtocol.state.withLock { $0.historyReads == 1 } }
    }

    @Test func wordsAppearAsTheyArriveWithoutReadingTheConversationAgain() async throws {
        let (workspace, thread, profile) = try await readyWorkspace(.init(active: ["ses_1": ["status": "running"]]))
        defer { workspace.deactivate(); cleanUp(profile) }
        func text(_ kind: String, _ field: String? = nil, _ words: String = "") -> OCValue {
            var data: OCValue = ["sessionID": "ses_1", "assistantMessageID": "msg_3", "ordinal": 0]
            if let field { data[field] = .string(words) }
            return ["type": .string("session.text." + kind), "data": data]
        }
        FixtureProtocol.state.withLock { $0.recent = [assistant("msg_3", "Check"), assistant("msg_2", "Ready"), user("msg_1", "Hello")] }
        workspace.acceptEvent(text("started"))
        workspace.acceptEvent(text("delta", "delta", "Check"))
        try await eventually { thread.rows.last?.id == "msg_3" }
        try await Task.sleep(for: .milliseconds(400))
        let reads = FixtureProtocol.state.withLock { $0.historyReads }

        workspace.acceptEvent(text("delta", "delta", "ing the"))
        workspace.acceptEvent(text("delta", "delta", " build"))
        workspace.acceptEvent(["type": "session.reasoning.delta", "data": ["sessionID": "ses_1", "delta": "Hm"]])
        #expect(thread.rows.last?.parts.last?.text == "Checking the build")
        try await Task.sleep(for: .milliseconds(400))
        #expect(FixtureProtocol.state.withLock { $0.historyReads } == reads)

        // A read that is behind never takes words away, and the finished reply always wins.
        await thread.synchronize()
        #expect(thread.rows.last?.parts.last?.text == "Checking the build")
        FixtureProtocol.state.withLock {
            var done = assistant("msg_3", "Checked.")
            done["finish"] = "stop"
            $0.recent[0] = done
        }
        await thread.synchronize()
        #expect(thread.rows.last?.parts.last?.text == "Checked.")
    }

    @Test func comingBackToAConversationShowsItWhileItLoads() async throws {
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_1", "location": ["directory": "/fixture/alpha"]])
        let (workspace, original, profile) = try await readyWorkspace(.init(child: child.raw))
        defer { workspace.deactivate(); cleanUp(profile) }
        try await eventually { original.historyVisibilityReady }
        workspace.select(child)
        workspace.select(original.session)
        let back = try #require(workspace.thread)
        #expect(back !== original && back.rows.map(\.id) == ["msg_1", "msg_2"])
        // These are a picture of the last visit until OpenCode answers.
        #expect(!back.loaded && !back.connected && !back.working)
        await workspace.synchronize()
        #expect(back.loaded && back.rows.map(\.id) == ["msg_1", "msg_2"])
    }

    /// Keep the native rows and the in-flight copy together across a fast switch.
    @Test func comingBackBeforeTheSavedCopyFinishesKeepsTheCachedRows() async throws {
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_1", "location": ["directory": "/fixture/alpha"]])
        let (workspace, original, profile) = try await readyWorkspace(.init(child: child.raw))
        defer { workspace.deactivate(); cleanUp(profile) }
        try await eventually { original.historyVisibilityReady }
        #expect(original.rows.map(\.id) == ["msg_1", "msg_2"])
        original.beginLoadingConversationCopy()
        #expect(!original.historyVisibilityReady, "The fixture must be mid-copy-load when leaving.")
        workspace.select(child)
        workspace.select(original.session)
        let back = try #require(workspace.thread)
        #expect(back === original, "Switching away discarded the in-flight copy and started over.")
        #expect(back.rows.map(\.id) == ["msg_1", "msg_2"], "Returning before the saved copy finished showed an empty chat.")
        #expect(back.timelineRows.isEmpty, "Do not show unfiltered rows before the deletion mask is known.")
        original.finishLoadingConversationCopy(nil)
        #expect(back.timelineRows.map(\.id) == ["msg_1", "msg_2"])

        workspace.select(child)
        workspace.select(original.session)
        let again = try #require(workspace.thread)
        #expect(again !== original && !again.loaded, "Only hold a loaded thread while its copy is pending.")
        #expect(again.timelineRows.map(\.id) == ["msg_1", "msg_2"], "A previously visible transcript must never go blank on return.")
    }

    @Test func comingBackBeforeTheServerAnswersKeepsTheVisibleCopyAndItsMask() async throws {
        let profile = "fixture-" + UUID().uuidString
        let chat = try OCSession(raw: ["id": "ses_1", "location": ["directory": "/fixture/alpha"]])
        let other = try OCSession(raw: ["id": "ses_other", "location": ["directory": "/fixture/alpha"]])
        let words = try [user("msg_1", "Hello"), assistant("msg_2", "Do not show")].map { try OCMessage(raw: $0) }
        OCConversationCopy.save(chat.id, profile: profile, messages: words, children: [],
                                deletedMessages: OCMessageDeletionCopy(session: chat, removedIDs: ["msg_2"]))
        let workspace = try makeWorkspace(profile: profile)
        defer { workspace.deactivate(); cleanUp(profile) }
        workspace.select(chat)
        let original = try #require(workspace.thread)
        try await eventually { original.timelineRows.map(\.id) == ["msg_1"] }
        #expect(!original.loaded)
        workspace.select(other)
        workspace.select(chat)
        let back = try #require(workspace.thread)
        #expect(back !== original && !back.loaded)
        #expect(back.timelineRows.map(\.id) == ["msg_1"], "Return must show the visible copy without the deleted reply.")
    }

    @Test func foregroundChatKeyedPluginReplyOnlyHidesInItsOwnOpenConversation() async throws {
        let (workspace, thread, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let screen = OCOnScreen(ownerIsHere: { _ in true }), window = UUID()
        let origin = try OCPushClient.origin(of: workspace.api.baseURL)
        let reply = OCAlertSubject(id: thread.id, type: "plugin", sessionID: thread.id, openID: nil)
        let workerHint = OCAlertSubject(id: thread.id, type: "plugin", sessionID: thread.id, openID: "ses_worker")

        #expect(!screen.showsForegroundAlert(reply, serverOrigin: origin))
        screen.show(thread.id, in: workspace, window: window)
        #expect(screen.showsForegroundAlert(reply, serverOrigin: origin))
        #expect(!screen.showsForegroundAlert(reply, serverOrigin: "https://other.invalid"))
        #expect(!screen.showsForegroundAlert(reply, serverOrigin: nil))
        let inactiveScreen = OCOnScreen(ownerIsHere: { _ in false })
        inactiveScreen.show(thread.id, in: workspace, window: window)
        #expect(!inactiveScreen.showsForegroundAlert(reply, serverOrigin: origin))
        // Covering the chat clears its visibility registration.
        screen.show(nil, in: workspace, window: window)
        #expect(!screen.showsForegroundAlert(reply, serverOrigin: origin))
        screen.show("ses_worker", in: workspace, window: window)
        #expect(!screen.showsForegroundAlert(workerHint, serverOrigin: origin))
        screen.show("ses_other_project", in: workspace, window: window)
        #expect(!screen.showsForegroundAlert(reply, serverOrigin: origin))
        screen.show(thread.id, in: workspace, window: window)
        workspace.isOnline = false
        #expect(!screen.showsForegroundAlert(reply, serverOrigin: origin))
    }

    @Test func foregroundRequestsAndUnrelatedPluginAlertsKeepTheirExistingClassification() async throws {
        let (workspace, thread, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let screen = OCOnScreen(ownerIsHere: { _ in true }), window = UUID()
        let id = thread.id
        let origin = try OCPushClient.origin(of: workspace.api.baseURL)
        screen.show(id, in: workspace, window: window)

        for unrelated in ["unbound.limits.openai.week", "unbound.proactive.watch", "", nil] as [String?] {
            let alert = OCAlertSubject(id: unrelated, type: "plugin", sessionID: id, openID: id)
            #expect(!screen.showsForegroundAlert(alert, serverOrigin: origin))
        }
        let noKeys = OCAlertSubject(id: nil, type: "plugin", sessionID: nil, openID: id)
        let emptyKeys = OCAlertSubject(id: "", type: "plugin", sessionID: "", openID: id)
        #expect(!screen.showsForegroundAlert(noKeys, serverOrigin: origin))
        #expect(!screen.showsForegroundAlert(emptyKeys, serverOrigin: origin))
        let brief = OCAlertSubject(id: "unbound.proactive.brief", type: "plugin", sessionID: id, openID: nil)
        #expect(screen.showsForegroundAlert(brief, serverOrigin: nil))
        for type in ["form", "permission"] {
            let request = OCAlertSubject(id: "request", type: type, sessionID: "ses_parent", openID: id)
            #expect(request.needsAnswer && screen.showsForegroundAlert(request, serverOrigin: nil))
        }
        let turn = OCAlertSubject(id: id, type: "turn", sessionID: id, openID: nil)
        #expect(!turn.needsAnswer && screen.showsForegroundAlert(turn, serverOrigin: nil))
    }

    @Test func onlyTheConversationOnScreenAnswersTheServer() async throws {
        let (workspace, _, profile) = try await readyWorkspace()
        let screen = OCOnScreen(ownerIsHere: { _ in true }), window = UUID()
        defer { workspace.deactivate(); cleanUp(profile) }
        func ask(_ name: String, type: String = "turn", id: String = "id", session: String = "ses_1", open: String = "ses_1") {
            screen.answer(["type": "rpc.unbound.onscreen.asking", "location": ["directory": "/fixture/alpha"],
                           "data": ["ask": .string(name), "id": .string(id), "type": .string(type),
                                    "sessionID": .string(session), "openID": .string(open)]], from: workspace)
        }
        ask("closed")
        screen.show("ses_1", in: workspace, window: window)
        ask("open")
        ask("other", session: "ses_2", open: "ses_2")
        ask("question", type: "form", open: "ses_worker")
        ask("worker", type: "permission", session: "ses_2", open: "ses_1")
        ask("limit", type: "plugin", id: "unbound.limits.openai.week")
        ask("brief", type: "plugin", id: "unbound.proactive.brief")
        workspace.isOnline = false
        ask("offline")
        workspace.isOnline = true
        screen.show(nil, in: workspace, window: window)
        ask("left")
        screen.show("ses_1", in: workspace, window: window)
        screen.leave(window: window)
        ask("gone")
        try await eventually { FixtureProtocol.state.withLock { $0.seen.count } >= 4 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(FixtureProtocol.state.withLock { $0.seen.sorted() }
            == ["brief", "open", "question", "worker"].map { $0 + "@/fixture/alpha" })
    }

    @Test func aMacNobodyIsUsingLetsAlertsThrough() async throws {
        let (workspace, _, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let alert = OCAlertSubject(id: "ses_1", type: "turn", sessionID: "ses_1", openID: nil)
        for here in [true, false] {
            let screen = OCOnScreen(ownerIsHere: { _ in here })
            screen.show("ses_1", in: workspace, window: UUID())
            #expect(screen.shows(alert) == here)
        }
    }

    @Test func aConversationLeftUntouchedForFiveMinutesLetsAlertsThrough() async throws {
        let (workspace, _, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let alert = OCAlertSubject(id: "ses_1", type: "turn", sessionID: "ses_1", openID: nil), window = UUID()
        let screen = OCOnScreen(ownerIsHere: { OCOnScreen.isRecent($0) })
        screen.show("ses_1", in: workspace, window: window)
        #expect(screen.shows(alert))
        screen.used(at: ContinuousClock.now - .seconds(4 * 60))
        #expect(screen.shows(alert))
        screen.used(at: ContinuousClock.now - .seconds(5 * 60))
        #expect(!screen.shows(alert))
        screen.used()
        #expect(screen.shows(alert))
        // Coming back to the app counts too, even without another touch.
        screen.used(at: ContinuousClock.now - .seconds(5 * 60))
        screen.show(nil, in: workspace, window: window)
        screen.show("ses_1", in: workspace, window: window)
        #expect(screen.shows(alert))
    }

    @Test func pendingRequestsTrackOwnersUntilTheirIndividualReplies() async throws {
        let (workspace, _, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        workspace.acceptEvent(["type":"permission.asked","data":["sessionID":"ses_other","id":"req_one"]])
        workspace.acceptEvent(["type":"form.created","data":["form":["sessionID":"ses_other","id":"form_one"]]])
        workspace.acceptEvent(["type":"permission.replied","data":["sessionID":"ses_other","requestID":"req_one"]])
        #expect(workspace.taskDecisionOwners == ["ses_other"])
        workspace.acceptEvent(["type":"form.cancelled","data":["sessionID":"ses_wrong","id":"form_one"]])
        #expect(workspace.taskDecisionOwners == ["ses_other"])
        workspace.acceptEvent(["type":"form.replied","data":["sessionID":"ses_other","id":"form_one"]])
        #expect(workspace.taskDecisionOwners.isEmpty)
    }

    @Test func dockRefreshesOnlyOnRelevantNativeChanges() async throws {
        let (workspace, _, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let tasks = workspace.taskRevision, artifacts = workspace.artifactRevision
        let schedules = workspace.taskScheduleRevision
        for _ in 0..<8 {
            workspace.acceptEvent(["type":"session.text.delta","data":["sessionID":"ses_other"]])
        }
        try await Task.sleep(for:.milliseconds(240))
        #expect(workspace.taskRevision == tasks)
        #expect(workspace.artifactRevision == artifacts)
        #expect(workspace.taskScheduleRevision == schedules)
        for _ in 0..<8 {
            workspace.acceptEvent(["type":"permission.asked", "data":["sessionID":"ses_other"]])
            workspace.acceptEvent(["type":"form.replied", "data":["sessionID":"ses_other"]])
            workspace.acceptEvent(["type":"artifact.updated"])
        }
        try await eventually { workspace.taskRevision == tasks + 1 && workspace.artifactRevision == artifacts + 1 }
        #expect(workspace.taskScheduleRevision == schedules)
    }

    @Test func aNativeTaskChangeInvalidatesTheScheduleRead() async throws {
        let (workspace, _, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let before = try #require(OCProjectWork.ScheduleRead(workspace: workspace, enabled: true))
        let tasks = workspace.taskRevision
        workspace.acceptEvent(["type": "session.created", "data": ["sessionID": "ses_elsewhere"]])
        try await eventually { workspace.taskRevision > tasks && workspace.taskScheduleRevision > before.revision }
        let after = try #require(OCProjectWork.ScheduleRead(workspace: workspace, enabled: true))
        #expect(before != after)
        #expect(before.epoch == after.epoch)
        #expect(OCProjectWork.ScheduleRead(workspace: workspace, enabled: false) == nil)
    }

    @Test func nativeInventoriesRefreshInPlaceAndCoalesceWithinTheirProject() async throws {
        let (workspace, thread, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        thread.composer.text = "Still editing"
        let project = thread.directory
        let catalogs = workspace.catalogs
        let historyReads = FixtureProtocol.state.withLock { $0.historyReads }
        let selected = workspace.activeID
        for _ in 0..<12 {
            workspace.acceptEvent(["type": "mcp.status.changed", "location": ["directory": .string(project)]])
        }
        workspace.acceptEvent(["type": "agent.updated", "location": ["directory": "/sibling"]])
        workspace.acceptEvent(["type": "model.updated", "location": ["directory": "/global"]])
        try await eventually { catalogs.revision(.connections, in: project) > 0 }
        #expect(catalogs.revision(.connections, in: project) == 1)
        #expect(catalogs.revision(.connections, in: "/sibling") == 0)
        #expect(catalogs.revision(.models, in: project) == 0)
        #expect(catalogs.revision(.models, in: project, including: "/global") == 1)
        #expect(catalogs.revision(.commands, in: "/sibling") == 1)
        #expect(catalogs.revision(.plugins, in: project) == 0)
        #expect(workspace.activeID == selected && workspace.thread === thread)
        #expect(thread.composer.text == "Still editing")
        #expect(FixtureProtocol.state.withLock { $0.historyReads } == historyReads)
        thread.composer.text = ""
        workspace.acceptEvent(["type": "server.connected"])
        try await eventually { catalogs.revision(.plugins, in: project) > 1 }
        for surface in OCCatalogChanges.Screen.allCases {
            #expect(catalogs.revision(surface, in: project) == 2)
            #expect(catalogs.revision(surface, in: "/sibling") == 2)
        }
        workspace.acceptEvent(["type": "plugin.updated"])
        workspace.deactivate()
        workspace.acceptEvent(["type": "provider.updated"])
        catalogs.publish()
        #expect(catalogs.revision(.plugins, in: project) == 2)
        #expect(catalogs.revision(.models, in: project) == 2)
    }

    @Test func openSettingsFollowConfigBackgroundAndCoordinatorEvents() async throws {
        let (workspace, thread, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let catalogs = workspace.catalogs
        let proactive = workspace.proactiveRevision
        workspace.acceptEvent(["type": "config.updated", "location": ["directory": .string(thread.directory)]])
        workspace.acceptEvent(["type": "rpc.unbound.proactive.updated", "data": ["reason": "proposal"]])
        workspace.acceptEvent(["type": "session.instructions.updated",
                               "data": ["sessionID": .string(thread.id), "delta": ["api/other": "removed"]]])
        try await eventually { catalogs.revision(.options, in: thread.directory) > 0 && workspace.proactiveRevision > proactive }
        #expect(catalogs.revision(.options, in: "/other") == 0)
        #expect(catalogs.revision(.schedules, in: "/other") == 0)
        #expect(catalogs.revision(.coordinator, for: thread.id) == 0)

        workspace.acceptEvent(["type": "rpc.unbound.proactive.updated", "data": ["reason": "background_settings"]])
        workspace.acceptEvent(["type": "session.instructions.updated",
                               "data": ["sessionID": .string(thread.id), "delta": ["api/channel-coordinator": "removed"]]])
        try await eventually {
            catalogs.revision(.schedules, in: "/other") > 0 && catalogs.revision(.coordinator, for: thread.id) > 0
        }
        #expect(catalogs.revision(.coordinator, for: "ses_other") == 0)
    }

    @Test func nativeGoalEventRefreshesOnlyItsOwnEditor() async throws {
        let (workspace, thread, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let catalogs = workspace.catalogs
        workspace.acceptEvent(["type": "rpc.opencode.goal.changed",
                               "data": ["sessionID": .string(thread.id), "goal": .null]])
        try await eventually { catalogs.revision(.goal, for: thread.id) > 0 }
        #expect(catalogs.revision(.goal, for: "ses_other") == 0)
        #expect(catalogs.revision(.coordinator, for: thread.id) == 0)
    }

    @Test func listRefreshKeepsExplicitOpenAndDeactivationRejectsOldScopeWrites() async throws {
        let (workspace, oldThread, profile) = try await readyWorkspace()
        defer {
            workspace.deactivate()
            cleanUp(profile)
        }
        let opening = Task { await workspace.open("ses_delayed") }
        defer {
            opening.cancel()
            FixtureProtocol.release(FixtureProtocol.heldSession)
        }
        try await eventually { FixtureProtocol.heldSession.withLock { $0 != nil } }
        await workspace.refresh()
        FixtureProtocol.release(FixtureProtocol.heldSession)
        await opening.value
        #expect(workspace.activeID == "ses_delayed")
        workspace.select(oldThread.session)
        let stale = Task { await workspace.open("ses_delayed") }
        defer {
            stale.cancel()
            FixtureProtocol.release(FixtureProtocol.heldSession)
        }
        try await eventually { FixtureProtocol.heldSession.withLock { $0 != nil } }
        workspace.deactivate()
        FixtureProtocol.release(FixtureProtocol.heldSession)
        await stale.value
        #expect(workspace.activeID == "ses_1" && workspace.thread?.connected == false)
        await #expect(throws: CancellationError.self) {
            try await workspace.update(oldThread.session, fields: ["title": "Stale fixture"])
        }
        #expect(FixtureProtocol.state.withLock { $0.writes == 0 })
    }

    @Test(arguments: [true, false]) func tasksShowsTheListBeforeTheChannelOfADirectlyOpenedChildLoads(_ nested: Bool) async throws {
        FixtureProtocol.state.withLock {
            $0 = .init()
            if nested {
                $0.delayedSessionParent = "ses_1"
                $0.root = ["id": "ses_1", "title": "Channel", "location": ["directory": "/fixture/home/Projects/beta"]]
            }
        }
        let (workspace, profile) = try makeWorkspace()
        let app = OpenCodeApplication()
        app.workspace = workspace
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_delayed",
                                        "location": ["directory": "/fixture/home/Projects/beta"]])
        app.openSearchResult(child, in: workspace)
        defer {
            FixtureProtocol.release(FixtureProtocol.heldSession)
            workspace.deactivate()
            cleanUp(profile)
        }

        app.toggleTasks()

        #expect(app.tab == .tasks && app.showsTaskListWithoutChat)
        try await eventually { FixtureProtocol.heldSession.withLock { $0 != nil } }
        FixtureProtocol.release(FixtureProtocol.heldSession)
        try await eventually { workspace.activeID != child.id }
        #expect(workspace.activeID == (nested ? "ses_1" : "ses_delayed"))
        #expect(app.tab == .tasks && !app.showsTaskListWithoutChat)
    }

    @Test func aDelayedTaskChannelDoesNotReplaceANewerPlanOnTheList() async throws {
        FixtureProtocol.state.withLock { $0 = .init() }
        let (workspace, profile) = try makeWorkspace()
        let app = OpenCodeApplication()
        app.workspace = workspace
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_delayed",
                                        "location": ["directory": "/fixture/home/Projects/beta"]])
        app.openSearchResult(child, in: workspace)
        defer {
            FixtureProtocol.release(FixtureProtocol.heldSession)
            workspace.deactivate()
            cleanUp(profile)
        }
        app.toggleTasks()
        let lookup = try #require(app.taskChannelLookup)
        try await eventually { FixtureProtocol.heldSession.withLock { $0 != nil } }

        let board = try #require(workspace.boardThread)
        board.taskBoardFilters = .init(plan: true, requests: app.taskRequests)
        FixtureProtocol.release(FixtureProtocol.heldSession)
        await lookup.value

        #expect(app.tab == .tasks && workspace.activeID == child.id)
        #expect(workspace.boardThread === board && board.taskBoardFilters?.plan == true)
    }

    @Test func claudeProjectProofWaitsForAListStartedAfterTheChatModelChanged() async throws {
        let project: OCValue = ["id": "ses_project", "title": "Fixture project", "location": ["directory": "/fixture/project"],
                               "model": ["providerID": "claude-agent", "id": "original"], "time": ["updated": 1_000]]
        let (workspace, _, profile) = try await readyWorkspace(.init(additionalRoots: [project]))
        defer {
            FixtureProtocol.release(FixtureProtocol.heldList)
            workspace.deactivate()
            cleanUp(profile)
        }
        func model() -> String? {
            workspace.confirmedClaudeProjectSessions().first(where: { $0.id == "ses_project" })?.model["id"].string
        }
        #expect(model() == "original")
        FixtureProtocol.state.withLock { $0.holdList = true }
        let oldRead = Task { await workspace.refresh() }
        defer { oldRead.cancel() }
        try await eventually { FixtureProtocol.heldList.withLock { $0 != nil } }
        workspace.acceptEvent(["type": "session.model.selected", "data": ["sessionID": "ses_project"]])
        #expect(model() == nil)
        #expect(workspace.confirmedClaudeProjectSessions().contains { $0.id == "ses_1" })
        FixtureProtocol.state.withLock {
            var updated = project
            updated["model"] = ["providerID": "claude-agent", "id": "changed"]
            updated["time"] = ["updated": 2_000]
            $0.additionalRoots = [updated]
        }
        FixtureProtocol.release(FixtureProtocol.heldList)
        try await eventually { FixtureProtocol.heldList.withLock { $0 != nil } }
        #expect(model() == nil)
        FixtureProtocol.state.withLock { $0.holdList = false }
        FixtureProtocol.release(FixtureProtocol.heldList)
        await oldRead.value
        try await eventually { model() == "changed" }
    }

    @Test func nativeChildSelectionEventsRefreshMetadataAndKeepTheRootPreference() async throws {
        let root = try OCSession(raw: ["id": "ses_second", "location": ["directory": "/fixture/beta"]])
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_second", "title": "Worker",
                                      "location": ["directory": "/fixture/beta"]])
        let (workspace, _, profile) = try await readyWorkspace(.init(additionalRoots: [root.raw], child: child.raw))
        defer { workspace.deactivate(); cleanUp(profile) }
        workspace.select(root)
        workspace.select(child)
        let thread = try #require(workspace.thread)
        thread.composer.text = "Unsent child draft"
        defer { thread.composer.text = "" }
        let reads = FixtureProtocol.state.withLock { state in
            state.child = ["id": "ses_child", "parentID": "ses_second", "title": "Worker",
                           "location": ["directory": "/fixture/beta"], "agent": "plan",
                           "model": ["providerID": "demo", "id": "next"]]
            return state.listReads
        }
        workspace.acceptEvent(["type": "session.model.selected", "data": ["sessionID": "ses_child"]])
        workspace.acceptEvent(["type": "session.agent.selected", "data": ["sessionID": "ses_child"]])
        try await eventually { workspace.selected?.agent == "plan" && thread.session.model["id"].string == "next" }
        #expect(workspace.thread === thread && thread.composer.text == "Unsent child draft")
        #expect(FixtureProtocol.state.withLock { $0.childReads == 1 && $0.listReads == reads })

        let restarted = OCWorkspace(api: workspace.api, profile: profile)
        defer { restarted.deactivate() }
        await restarted.refresh()
        #expect(restarted.activeID == root.id)
    }

    @Test(arguments: ["succeeded", "failed", "interrupted"])
    func anOpenTaskLearnsHowItEnded(_ outcome: String) async throws {
        func record(_ outcome: String?, idle: Decimal) -> OCValue {
            var raw: OCValue = ["id": "ses_child", "parentID": "ses_1", "title": "Worker",
                                "location": ["directory": "/fixture/alpha"], "time": ["updated": 1, "idle": .number(idle)]]
            if let outcome { raw["outcome"] = .string(outcome) }
            return raw
        }
        let (workspace, _, profile) = try await readyWorkspace(.init(child: record(nil, idle: 1_000)))
        defer { workspace.deactivate(); cleanUp(profile) }
        workspace.select(try OCSession(raw: record(nil, idle: 1_000)))
        let thread = try #require(workspace.thread)
        // Opening a task reads it once by itself.
        try await eventually { FixtureProtocol.state.withLock { $0.childReads } == 1 }
        FixtureProtocol.state.withLock { $0.child = record(outcome, idle: 2_000) }
        workspace.acceptEvent(["type": .string("session.execution.\(outcome)"), "data": ["sessionID": "ses_child"]])
        try await eventually { thread.session.outcome == outcome && thread.session.idleAt == Date(timeIntervalSince1970: 2) }
        #expect(workspace.activeID == "ses_child")
    }

    @Test func selectedChildReflectsAnExternalArchiveAndLocalRestore() async throws {
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_1", "location": ["directory": "/fixture/alpha"]])
        let (workspace, _, profile) = try await readyWorkspace(.init(child: child.raw))
        defer { workspace.deactivate(); cleanUp(profile) }
        workspace.select(child)
        let thread = try #require(workspace.thread)
        FixtureProtocol.state.withLock { state in
            state.child = ["id": "ses_child", "parentID": "ses_1", "title": "Retitled child",
                           "location": ["directory": "/fixture/alpha"], "time": ["archived": 1_000, "updated": 1_000]]
        }
        workspace.acceptEvent(["type": "session.archived", "data": ["sessionID": "ses_child"]])
        try await eventually { thread.session.archivedAt != nil }
        #expect(workspace.selected?.title == "Retitled child" && workspace.selected == thread.session)
        FixtureProtocol.state.withLock { state in
            state.child = ["id": "ses_child", "parentID": "ses_1", "title": "Retitled child",
                           "location": ["directory": "/fixture/alpha"], "time": ["updated": 2_000]]
        }
        try await workspace.update(thread.session, fields: ["archived": false])
        #expect(workspace.thread === thread && workspace.selected == thread.session)
        #expect(thread.session.archivedAt == nil && FixtureProtocol.state.withLock { $0.writes } == 1)
    }

    @Test func archiveListsTasksAndRefreshRemovesARestoredTask() async throws {
        let child: OCValue = ["id": "ses_child", "parentID": "ses_1", "title": "Archived worker",
                              "location": ["directory": "/fixture/alpha"], "time": ["archived": 1_000]]
        let (workspace, _, profile) = try await readyWorkspace(.init(child: child))
        defer { workspace.deactivate(); cleanUp(profile) }
        #expect(workspace.sessions.map(\.id) == ["ses_1"])

        workspace.showArchived = true
        await workspace.refresh()
        let archived = try #require(OCSidebarSections(workspace.sessions, search: "worker").archivedTasks.first)
        #expect(archived.id == "ses_child")

        try await workspace.update(archived, fields: ["archived": false])
        #expect(OCSidebarSections(workspace.sessions).archivedTasks.isEmpty)
        #expect(FixtureProtocol.state.withLock { $0.child["time"]["archived"] } == .null)
    }

    @Test func aServiceQuestionKeepsItsWarningWhileTheSidebarShowsArchivedChats() async throws {
        let folder = "/fixture/home/Projects/alpha"
        let other = try OCSession(raw: ["id": "ses_other", "location": ["directory": .string(folder)]])
        let (workspace, thread, profile) = try await readyWorkspace(.init(
            active: [other.id: ["status": "running"]], additionalRoots: [other.raw]))
        defer { workspace.deactivate(); cleanUp(profile) }
        workspace.taskDirectory = OCTaskDirectory(sessions: [thread.session, other], active: workspace.active)
        let form: OCValue = ["sessionID": "global", "location": ["directory": .string(folder)]]
        #expect(workspace.serviceQuestionMayBelongElsewhere(form, in: thread))

        workspace.showArchived = true
        await workspace.refresh()
        #expect(workspace.sidebarSessions?.isEmpty == true && workspace.active.contains(other.id))
        #expect(workspace.serviceQuestionMayBelongElsewhere(form, in: thread))
        let elsewhere: OCValue = ["sessionID": "global", "location": ["directory": "/fixture/elsewhere"]]
        #expect(!workspace.serviceQuestionMayBelongElsewhere(elsewhere, in: thread))
    }

    @Test func aServiceQuestionCanBelongToAnotherChatsHelper() async throws {
        let folder = "/fixture/shared"
        let other = try OCSession(raw: ["id": "ses_other", "location": ["directory": "/fixture/other"]])
        let helper = try OCSession(raw: ["id": "ses_helper", "parentID": "ses_1", "location": ["directory": .string(folder)]])
        let competitor = try OCSession(raw: ["id": "ses_competing", "parentID": "ses_other", "location": ["directory": .string(folder)]])
        let (workspace, thread, profile) = try await readyWorkspace(.init(
            active: [helper.id: ["status": "running"], competitor.id: ["status": "running"]],
            additionalRoots: [other.raw]))
        defer { workspace.deactivate(); cleanUp(profile) }
        thread.childSessions = [helper]
        workspace.taskDirectory = OCTaskDirectory(sessions: [thread.session, other, helper, competitor], active: workspace.active)
        let form: OCValue = ["sessionID": "global", "location": ["directory": .string(folder)]]
        #expect(workspace.serviceQuestionMayBelongElsewhere(form, in: thread))
        let elsewhere: OCValue = ["sessionID": "global", "location": ["directory": "/fixture/elsewhere"]]
        #expect(!workspace.serviceQuestionMayBelongElsewhere(elsewhere, in: thread))

        workspace.taskDirectory = nil
        #expect(workspace.serviceQuestionMayBelongElsewhere(form, in: thread))
        workspace.active = [helper.id]
        #expect(!workspace.serviceQuestionMayBelongElsewhere(form, in: thread))
    }

    @Test func sidebarHidesTheOtherModesRowsWhileLoadingAndAfterFailure() async throws {
        let child: OCValue = ["id": "ses_child", "parentID": "ses_1", "time": ["archived": 1_000]]
        let (workspace, _, profile) = try await readyWorkspace(.init(child: child))
        defer { workspace.deactivate(); cleanUp(profile) }
        #expect(workspace.sidebarSessions?.map(\.id) == ["ses_1"])

        FixtureProtocol.state.withLock { $0.offline = true }
        workspace.showArchived = true
        #expect(workspace.sidebarSessions == nil)
        await workspace.refresh()
        #expect(workspace.sidebarSessions == nil && workspace.error != nil)

        FixtureProtocol.state.withLock { $0.offline = false }
        await workspace.refresh()
        #expect(workspace.sidebarSessions?.map(\.id) == ["ses_child"])

        FixtureProtocol.state.withLock { $0.offline = true }
        workspace.showArchived = false
        #expect(workspace.sidebarSessions == nil)
        await workspace.refresh()
        #expect(workspace.sidebarSessions == nil && workspace.error != nil)
    }

    @Test(arguments: [false, true])
    func restoringKeepsArchiveModeUntilChannelsLoad(listFails: Bool) async throws {
        let child: OCValue = ["id": "ses_child", "parentID": "ses_1", "title": "Archived worker",
                              "location": ["directory": "/fixture/alpha"], "time": ["archived": 1_000]]
        let (workspace, _, profile) = try await readyWorkspace(.init(child: child))
        defer { workspace.deactivate(); cleanUp(profile) }
        defer { FixtureProtocol.release(FixtureProtocol.heldList) }
        workspace.showArchived = true
        await workspace.refresh()
        let archived = try #require(workspace.sidebarSessions?.first)
        workspace.select(archived)

        FixtureProtocol.state.withLock { $0.offline = true }
        await #expect(throws: (any Error).self) { try await workspace.update(archived, fields: ["archived": false]) }
        #expect(workspace.showArchived && workspace.sidebarSessions == [archived])

        FixtureProtocol.state.withLock {
            $0.offline = false
            $0.failRoots = listFails
            $0.holdList = !listFails
        }
        let restore = Task { try await workspace.update(archived, fields: ["archived": false]) }
        if !listFails {
            try await eventually { FixtureProtocol.heldList.withLock { $0 != nil } }
            #expect(workspace.showArchived && workspace.sidebarSessions?.isEmpty == true)
            FixtureProtocol.state.withLock { $0.holdList = false }
            FixtureProtocol.release(FixtureProtocol.heldList)
        }
        try await restore.value

        #expect(workspace.thread?.session.archivedAt == nil)
        if listFails {
            #expect(workspace.showArchived && workspace.sidebarSessions?.isEmpty == true && workspace.error != nil)
            FixtureProtocol.state.withLock { $0.failRoots = false }
            await workspace.refresh()
        }
        #expect(!workspace.showArchived && workspace.sidebarSessions?.map(\.id) == ["ses_1"])
        #expect(workspace.error == nil)
    }

    @Test func sidebarRefreshInvalidatesTaskSearchAfterATaskReadFails() async throws {
        let child: OCValue = ["id": "ses_child", "parentID": "ses_1", "title": "Worker",
                              "location": ["directory": "/fixture/alpha"]]
        let root: OCValue = ["id": "ses_1", "title": "Everything", "location": ["directory": "/fixture/alpha"],
                             "metadata": OCSidebarPresentation(primary: true).metadata()]
        let (workspace, thread, profile) = try await readyWorkspace(.init(child: child, failTaskDirectory: true, root: root))
        defer { workspace.deactivate(); cleanUp(profile) }
        await workspace.refreshBoard()
        #expect(workspace.isOnline && workspace.taskIssue != nil && workspace.taskDirectory == nil)
        #expect(workspace.recentDecisionsIncomplete != true && !workspace.missesDecisions)
        let app = OpenCodeApplication()
        app.workspace = workspace
        let pill = OCTaskPill(app: app, thread: thread, step: nil, wide: false)
        #expect(pill.missesRequests)
        let revision = workspace.taskRevision
        FixtureProtocol.state.withLock { $0.failTaskDirectory = false }

        await workspace.refreshSidebar()
        #expect(workspace.taskRevision > revision)
        // The workspace task reader consumes the new revision.
        await workspace.refreshBoard()
        #expect(workspace.taskIssue == nil && workspace.taskDirectory?.tasks.map(\.id) == ["ses_child"])
        #expect(!pill.missesRequests)
    }

    @Test func deletingAnActiveChildOnTheServerReturnsToTheRootAndRetainsItsMessages() async throws {
        let record: OCValue = ["id": "ses_child", "parentID": "ses_1", "title": "Worker",
                               "location": ["directory": "/fixture/home/Projects/alpha"]]
        let (workspace, original, profile) = try await readyWorkspace(.init(child: record))
        defer {
            workspace.deactivate()
            cleanUp(profile)
        }
        let expected = original.rows.map(\.id)
        workspace.acceptEvent(["type": "session.deleted", "data": ["sessionID": "ses_other"]])
        #expect(workspace.thread === original)
        workspace.select(try OCSession(raw: record))
        workspace.acceptEvent(["type": "session.deleted", "data": ["sessionID": "ses_child"]])
        #expect(workspace.selected == nil && workspace.thread == nil)
        try await eventually { workspace.activeID == "ses_1" }
        await workspace.synchronize()
        #expect(workspace.thread?.rows.map(\.id) == expected)
    }

    @Test func newProjectsGoBesideTheMainConversation() async throws {
        let (workspace, _, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        #expect(workspace.home == "/fixture/home")
        let look: OCValue = ["unbound.sidebar": ["icon": "sparkles", "color": "gray", "primary": true]]
        FixtureProtocol.state.withLock {
            $0.additionalRoots = [["id": "ses_main", "title": "Everything", "location": ["directory": "/fixture/files"], "metadata": look]]
        }
        await workspace.refresh()
        #expect(workspace.home == "/fixture/files")
        workspace.showArchived = true
        await workspace.refresh()
        #expect(workspace.home == "/fixture/files")
    }

    @Test func newProjectsNeverGoInsideAnotherProject() async throws {
        let (workspace, _, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        let look: OCValue = ["unbound.sidebar": ["icon": "sparkles", "color": "gray", "primary": true]]
        FixtureProtocol.state.withLock {
            $0.additionalRoots = [["id": "ses_main", "title": "Everything", "metadata": look,
                                   "location": ["directory": "/fixture/files/Projects/ebae5b7a"]]]
        }
        await workspace.refresh()
        #expect(workspace.home == "/fixture/files")
        #expect(OCWorkspace.projectsParent(of: "/fixture/Projects") == "/fixture/Projects")
        #expect(OCWorkspace.projectsParent(of: "/fixture/Projects/a/b") == "/fixture/Projects/a/b")
        #expect(OCWorkspace.projectsParent(of: "") == "")
    }

    @Test func initialDirectoryReadDoesNotCancelExplicitCreation() async throws {
        FixtureProtocol.state.withLock { $0 = .init(holdList: true, holdCreate: true) }
        let (workspace, profile) = try makeWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        defer {
            FixtureProtocol.release(FixtureProtocol.heldList)
            FixtureProtocol.release(FixtureProtocol.heldCreate)
        }
        workspace.home = "/fixture/home"
        workspace.isOnline = true
        let refresh = Task { await workspace.refresh() }
        try await eventually { FixtureProtocol.heldList.withLock { $0 != nil } }
        let creation = Task { try await workspace.create(title: "New conversation", folder: "/fixture/new") }
        try await eventually { FixtureProtocol.heldCreate.withLock { $0 != nil } }
        FixtureProtocol.state.withLock { $0.holdList = false }
        FixtureProtocol.release(FixtureProtocol.heldList)
        await refresh.value
        #expect(workspace.selected == nil)
        FixtureProtocol.release(FixtureProtocol.heldCreate)
        try await creation.value
        #expect(workspace.selected?.title == "New conversation" && workspace.thread?.directory == "/fixture/new")
    }

    @Test(arguments: [false, true])
    func creationReusesTheSessionAndFolderAfterALostReply(existing: Bool) async throws {
        let (workspace, _, profile) = try await readyWorkspace(.init(loseCreateReply: true))
        defer { workspace.deactivate(); cleanUp(profile) }
        let folder = existing ? "/fixture/existing" : nil
        let attempt = try workspace.creationAttempt(folder: folder)
        await #expect(throws: URLError.self) {
            try await workspace.create(title: "Release notes", attempt: attempt)
        }
        workspace.home = "/fixture/other-home"
        try await workspace.create(title: "Release notes", attempt: attempt)

        let (requests, sessions, writes) = FixtureProtocol.state.withLock { ($0.creates, $0.createdSessions, $0.folderWrites) }
        let directory = folder ?? "/fixture/home/Projects/" + String(attempt.id.dropFirst(4))
        #expect(requests.map { $0["id"].string } == [attempt.id, attempt.id])
        #expect(requests.map { $0["location"]["directory"].string } == [directory, directory])
        #expect(sessions.count == 1)
        #expect(writes == (existing ? [] : [directory + "/AGENTS.md"]))
        #expect(workspace.selected?.id == attempt.id && workspace.selected?.directory == directory)
    }

    @Test func aSuccessfulPermissionSaveKeepsTheNewChatRepositoryWarning() async throws {
        let child: OCValue = ["id": "ses_child", "parentID": "ses_1", "location": ["directory": "/fixture/permissions"]]
        let (workspace, _, profile) = try await readyWorkspace(.init(child: child))
        defer { workspace.deactivate(); cleanUp(profile) }
        let repository = try #require(OCRepository(owner: "fixture", name: "notes"))
        // The fixture can’t read the project’s settings, so adding the repository fails.
        try await workspace.create(title: "Release notes", folder: "/fixture/existing", repositories: [repository])

        let (requests, writes) = FixtureProtocol.state.withLock { ($0.creates, $0.folderWrites) }
        #expect(requests.count == 1 && writes.isEmpty)
        #expect(workspace.selected?.directory == "/fixture/existing")
        let id = try #require(workspace.selected?.id)
        #expect(workspace.repositoryNotices[id]?.contains("repositories") == true)

        // Enable the fixture's project configuration reads and writes for the permission save.
        FixtureProtocol.state.withLock { $0.failRepositoryCopies = true }
        let grant = OCPermissionGrant(sessionID: "ses_child", requestID: "per_fixture", action: "shell", resources: [])
        try await workspace.answer(OCPermissionAnswer(sessionID: grant.sessionID, requestID: grant.requestID,
                                                      decision: .always, action: grant.action, grant: grant, place: "task.ses_child"))
        await workspace.permissionGrantTask?.value
        #expect(workspace.permissionReceipts.count == 1 && workspace.permissionNotice == nil)
        #expect(workspace.repositoryNotices[id]?.contains("repositories") == true)
    }

    @Test(arguments: [false, true])
    func creationWarnsAboutUnconfirmedCopiesAfterALostReply(existing: Bool) async throws {
        let (workspace, _, profile) = try await readyWorkspace(.init(loseCreateReply: true, failRepositoryCopies: true))
        defer { workspace.deactivate(); cleanUp(profile) }
        let repository = try #require(OCRepository(owner: "fixture", name: "notes"))
        let attempt = try workspace.creationAttempt(folder: existing ? "/fixture/existing" : nil)
        await #expect(throws: URLError.self) {
            try await workspace.create(title: "Release notes", repositories: [repository], attempt: attempt)
        }
        let savedBeforeRetry = FixtureProtocol.state.withLock { $0.repositoryConfig != nil }
        #expect(savedBeforeRetry == !existing)
        #expect(workspace.repositoryNotices[attempt.id] == nil)

        try await workspace.create(title: "Release notes", repositories: [repository], attempt: attempt)

        let (requests, sessions, bytes, writes) = FixtureProtocol.state.withLock {
            ($0.creates, $0.createdSessions, $0.repositoryConfig, $0.folderWrites)
        }
        let document = try OCJSONDocument(#require(bytes))
        #expect(OCProjectRepositories.rows(in: document).map(\.id) == [repository.id])
        #expect(requests.map { $0["id"].string } == [attempt.id, attempt.id] && sessions.count == 1)
        #expect(writes == (existing ? ["opencode.jsonc"] : [attempt.directory + "/AGENTS.md", "opencode.jsonc"]))
        #expect(workspace.selected?.id == attempt.id)
        #expect(workspace.repositoryNotices[attempt.id]?.contains("adding its repositories didn’t finish") == true)
    }

    @Test func creationRechecksSavedCopiesAfterALostReply() async throws {
        let (workspace, _, profile) = try await readyWorkspace(.init(loseCreateReply: true, failRepositoryCopies: true))
        defer { workspace.deactivate(); cleanUp(profile) }
        let repository = try #require(OCRepository(owner: "fixture", name: "notes"))
        let attempt = try workspace.creationAttempt(folder: nil)
        let copyFolder = repository.folder(home: try #require(workspace.home))
        await #expect(throws: URLError.self) {
            try await workspace.create(title: "Release notes", repositories: [repository], attempt: attempt)
        }
        let saved = try #require(FixtureProtocol.state.withLock { $0.repositoryConfig })
        FixtureProtocol.state.withLock {
            $0.failRepositoryCopies = false
            $0.repositoryCopyFolder = copyFolder
        }

        try await workspace.create(title: "Release notes", repositories: [repository], attempt: attempt)

        #expect(workspace.selected?.id == attempt.id && workspace.repositoryNotices[attempt.id] == nil)
        let (config, writes) = FixtureProtocol.state.withLock { ($0.repositoryConfig, $0.folderWrites) }
        #expect(config == saved && writes == [attempt.directory + "/AGENTS.md", "opencode.jsonc"])
    }

    @Test func continuingWaitsForANewTaskReadAndReusesAnUnconfirmedMessageID() async throws {
        let id = "ses_child"
        let child: OCValue = ["id": .string(id), "parentID": "ses_1", "outcome": "interrupted",
                              "location": ["directory": "/fixture/home/Projects/alpha"]]
        let (workspace, _, profile) = try await readyWorkspace(.init(child: child, loseContinueReply: true))
        defer { workspace.deactivate(); cleanUp(profile) }
        await #expect(throws: URLError.self) { try await workspace.continueTask(id) }

        #expect(workspace.isContinuingTask(id))
        try await workspace.continueTask(id)
        let first = try #require(FixtureProtocol.state.withLock { $0.continues.first })
        #expect(FixtureProtocol.state.withLock { $0.continues } == [first])

        let ticket = try #require(workspace.continuationRead(for: id))
        _ = try await workspace.readContinuation(for: id, retryDelay: .zero)?.value
        try await workspace.continueTask(id)

        #expect(workspace.isContinuingTask(id))
        #expect(workspace.continuationRead(for: id) != ticket)
        try await workspace.continueTask(id)
        #expect(FixtureProtocol.state.withLock { $0.continues } == [first, first])

        _ = try await workspace.readContinuation(for: id, retryDelay: .zero)?.value
        #expect(!workspace.isContinuingTask(id))
    }

    @Test(arguments: [false, true])
    func chatAndDetailsShareAReadAndDoNotReuseAnAdmittedContinueID(finished: Bool) async throws {
        let id = "ses_child"
        let child: OCValue = ["id": .string(id), "parentID": "ses_1", "outcome": "interrupted"]
        let (workspace, _, profile) = try await readyWorkspace(.init(child: child, loseContinueReply: true))
        defer { workspace.deactivate(); cleanUp(profile) }
        await #expect(throws: URLError.self) { try await workspace.continueTask(id) }
        let first = try #require(FixtureProtocol.state.withLock { $0.continues.first })
        let reads = FixtureProtocol.state.withLock { $0.childReads }
        FixtureProtocol.state.withLock {
            if finished { $0.continuedMessage = user(first, "Continue.") }
            else { $0.active[id] = ["status": "running"] }
        }
        let chatRead = try #require(workspace.readContinuation(for: id, retryDelay: .zero))
        let detailRead = try #require(workspace.readContinuation(for: id, retryDelay: .zero))
        #expect(chatRead == detailRead)
        let detail = try await workspace.readTaskRun(id)
        let chat = try await chatRead.value
        #expect(detail.session == chat.session && detail.session.id == id && detail.active == !finished)
        let refreshed = try await workspace.readTaskRun(id, confirmationRevision: workspace.taskRevision)
        #expect(refreshed.session == detail.session)
        #expect(FixtureProtocol.state.withLock { $0.childReads } == reads + 1)
        #expect(!workspace.isContinuingTask(id))

        // Reopening Details, even at the same board revision, must fetch the current task.
        FixtureProtocol.state.withLock { $0.child["title"] = "Changed elsewhere" }
        let reopened = try await workspace.readTaskRun(id)
        #expect(reopened.session.title == "Changed elsewhere")

        if !finished {
            try await workspace.continueTask(id)
            #expect(FixtureProtocol.state.withLock { $0.continues } == [first])
            FixtureProtocol.state.withLock { $0.active = [:] }
            _ = try await workspace.readActivity()
        }
        try await workspace.continueTask(id)
        let prompts = FixtureProtocol.state.withLock { $0.continues }
        #expect(prompts.count == 2 && Set(prompts).count == 2)
    }

    @Test(arguments: [false, true])
    func checksForLateContinueAdmissionBeforeSendingAgain(queued: Bool) async throws {
        let id = "ses_child"
        let (workspace, _, profile) = try await readyWorkspace(.init(
            child: ["id": .string(id), "parentID": "ses_1"], loseContinueReply: true))
        defer { workspace.deactivate(); cleanUp(profile) }
        await #expect(throws: URLError.self) { try await workspace.continueTask(id) }
        let first = try #require(FixtureProtocol.state.withLock { $0.continues.first })
        _ = try await workspace.readContinuation(for: id, retryDelay: .zero)?.value
        FixtureProtocol.state.withLock {
            if queued { $0.continueInbox = [["id": .string(first), "type": "user", "payload": ["text": "Continue."]]] }
            else { $0.continuedMessage = user(first, "Continue.") }
        }

        if queued {
            await #expect(throws: OCError.self) { try await workspace.continueTask(id) }
        } else {
            // The earlier Continue was admitted. This tap settles it rather than sending a duplicate.
            try await workspace.continueTask(id)
            #expect(FixtureProtocol.state.withLock { $0.continues } == [first])
            #expect(workspace.taskContinuations[id] == nil)
            try await workspace.continueTask(id)
        }

        let prompts = FixtureProtocol.state.withLock { $0.continues }
        #expect(prompts.count == (queued ? 1 : 2) && Set(prompts).count == prompts.count)
    }

    @Test func aQueuedContinuePromotedAfterARetryReadIsNotSentTwice() async throws {
        let id = "ses_child"
        let (workspace, _, profile) = try await readyWorkspace(.init(
            child: ["id": .string(id), "parentID": "ses_1"], loseContinueReply: true))
        defer { workspace.deactivate(); cleanUp(profile) }
        await #expect(throws: URLError.self) { try await workspace.continueTask(id) }
        let first = try #require(FixtureProtocol.state.withLock { $0.continues.first })
        FixtureProtocol.state.withLock {
            $0.active[id] = ["status": "running"]
            $0.continueInbox = [["id": .string(first), "type": "user", "payload": ["text": "Continue."]]]
        }
        _ = try await workspace.readContinuation(for: id, retryDelay: .zero)?.value
        #expect(workspace.taskContinuations[id] == .retry(first))

        // The queued prompt is promoted into history as the task finishes.
        FixtureProtocol.state.withLock {
            $0.continueInbox = []
            $0.continuedMessage = user(first, "Continue.")
            $0.active = [:]
        }
        _ = try await workspace.readActivity()
        try await workspace.continueTask(id)
        #expect(FixtureProtocol.state.withLock { $0.continues } == [first])
        #expect(workspace.taskContinuations[id] == nil)
    }

    @Test func aQueuedContinueIsNotSentAgainAfterOtherActivityStops() async throws {
        let id = "ses_child"
        let (workspace, _, profile) = try await readyWorkspace(.init(child: ["id": .string(id), "parentID": "ses_1"]))
        defer { workspace.deactivate(); cleanUp(profile) }
        try await workspace.continueTask(id)
        let first = try #require(FixtureProtocol.state.withLock { $0.continues.first })
        FixtureProtocol.state.withLock {
            $0.active[id] = ["status": "running"]
            $0.continueInbox = [["id": .string(first), "type": "user", "payload": ["text": "Continue."]]]
        }
        _ = try await workspace.readContinuation(for: id, retryDelay: .zero)?.value
        FixtureProtocol.state.withLock { $0.active = [:] }
        _ = try await workspace.readActivity()

        await #expect(throws: OCError.self) { try await workspace.continueTask(id) }
        #expect(!workspace.isContinuingTask(id))
        #expect(FixtureProtocol.state.withLock { $0.continues } == [first])
    }

    @Test func aMissingTaskClearsItsContinueTicketWithoutADeletionEvent() async throws {
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_1", "outcome": "interrupted"])
        let (workspace, _, profile) = try await readyWorkspace(.init(child: child.raw, loseContinueReply: true))
        defer { workspace.deactivate(); cleanUp(profile) }
        await #expect(throws: URLError.self) { try await workspace.continueTask(child.id) }
        #expect(workspace.isContinuingTask(child.id))

        FixtureProtocol.state.withLock { $0.child = .null }
        await #expect(throws: OCError.self) {
            _ = try await workspace.readContinuation(for: child.id, retryDelay: .zero)?.value
        }
        #expect(workspace.isOnline && !workspace.isContinuingTask(child.id))
        #expect(workspace.taskContinuations[child.id] == nil)
        #expect(FixtureProtocol.state.withLock { $0.continues.count } == 1)
    }

    @Test func chatRetriesAContinueReadBeforeReusingThePromptID() async throws {
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_1", "outcome": "interrupted"])
        let (workspace, _, profile) = try await readyWorkspace(.init(child: child.raw, loseContinueReply: true))
        defer { workspace.deactivate(); cleanUp(profile) }
        let thread = OCThread(client: workspace.client, session: child, profile: profile)
        workspace.thread = thread
        await #expect(throws: URLError.self) { try await workspace.continueTask(child.id) }
        let first = try #require(FixtureProtocol.state.withLock { $0.continues.first })
        let reads = FixtureProtocol.state.withLock { $0.childReads }
        FixtureProtocol.state.withLock { $0.failNextChildReads = 1 }

        _ = try await workspace.readContinuation(for: child.id, retryDelay: .zero)?.value
        #expect(FixtureProtocol.state.withLock { $0.childReads } == reads + 2)
        #expect(!workspace.isContinuingTask(child.id) && thread.error == nil)
        try await workspace.continueTask(child.id)
        #expect(FixtureProtocol.state.withLock { $0.continues } == [first, first])
    }

    @Test func confirmationStopsRetryingAndKeepsAnUnconfirmedPrompt() async throws {
        let id = "ses_child"
        let (workspace, _, profile) = try await readyWorkspace(.init(
            child: ["id": .string(id), "parentID": "ses_1"], loseContinueReply: true))
        defer { workspace.deactivate(); cleanUp(profile) }
        await #expect(throws: URLError.self) { try await workspace.continueTask(id) }
        let first = try #require(FixtureProtocol.state.withLock { $0.continues.first })
        let reads = FixtureProtocol.state.withLock { $0.failNextChildReads = 2; return $0.childReads }

        await #expect(throws: OCError.self) {
            _ = try await workspace.readContinuation(for: id, retryDelay: .zero)?.value
        }

        #expect(FixtureProtocol.state.withLock { $0.childReads } == reads + 2)
        #expect(workspace.isOnline && !workspace.isContinuingTask(id))
        try await workspace.continueTask(id)
        #expect(FixtureProtocol.state.withLock { $0.continues } == [first, first])
    }

    private func eventually(_ conditionName: String = "the isolated fixture", within: Duration = .seconds(3),
                            _ condition: @MainActor () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: within)
        while !condition() {
            guard clock.now < deadline else { throw OCError("Timed out waiting for \(conditionName).") }
            try await clock.sleep(for: .milliseconds(15))
        }
    }

    private func tutorialApp(profile: String) throws -> (OpenCodeApplication, OCWorkspace, UserDefaults, String) {
        let suite = "Unbound.learn-decision." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        let selection = OCServerSelection(loadToken: { _ in nil }, transport: nil, defaults: store)
        let app = OpenCodeApplication(server: selection)
        let api = try makeWorkspace(profile: profile).api
        app.synchronizeWorkspace(api: api, profile: profile, restoredScope: nil)
        return (app, try #require(app.workspace), store, suite)
    }

    @Test func emptyServerPairedByLinkStaysInTutorialThroughADisconnectAndReconnect() async throws {
        FixtureProtocol.state.withLock { $0 = .init(emptyRoots: true) }
        let profile = "learn-empty-" + UUID().uuidString
        defer { cleanUp(profile) }
        let (app, workspace, store, suite) = try tutorialApp(profile: profile)
        defer { store.removePersistentDomain(forName: suite); workspace.deactivate() }
        #expect(app.server.learn.showsSetup && app.server.learn.isUntouchedSetup)

        // A pairing link keeps the normal app up while the first read runs.
        app.reviewPairing(try OCPairingReview("https://fixture.invalid/#pair=fixture"))
        #expect(app.incomingLink != nil && app.learnSetupScreen == .app)
        app.dismissPanel()
        app.panelClosed(in: workspace.api.scopeID)
        #expect(app.incomingLink == nil)
        #expect(app.learnSetupScreen == .app && !app.coversChat(in: nil))

        // The empty server's first finished read decides the tutorial once.
        await workspace.synchronize()
        #expect(workspace.hasDirectorySnapshot && workspace.isOnline && !workspace.hasChats)
        #expect(app.learnSetupScreen == .tutorial)
        #expect(app.coversChat(in: nil))

        // A dropped connection resets transient read state, but not the choice.
        workspace.markDisconnected(reason: "fixture dropped")
        #expect(!workspace.hasDirectorySnapshot && !workspace.isOnline)
        #expect(app.learnSetupScreen == .tutorial)
        #expect(app.coversChat(in: nil))

        await workspace.synchronize()
        #expect(workspace.hasDirectorySnapshot && workspace.isOnline)
        #expect(app.learnSetupScreen == .tutorial)
        app.settleLearnSetup()
        #expect(app.server.learn.showsSetup && app.server.learn.isUntouchedSetup)
    }

    @Test func existingChatsNeverSeeTheTutorialIncludingAcrossADisconnect() async throws {
        FixtureProtocol.state.withLock { $0 = .init() }
        let profile = "learn-chats-" + UUID().uuidString
        defer { cleanUp(profile) }
        let (app, workspace, store, suite) = try tutorialApp(profile: profile)
        defer { store.removePersistentDomain(forName: suite); workspace.deactivate() }
        #expect(app.learnSetupScreen == .app)

        await workspace.synchronize()
        #expect(workspace.hasDirectorySnapshot && workspace.thread != nil && workspace.hasChats)
        #expect(app.learnSetupScreen == .finishOutsideTutorial)
        #expect(!app.coversChat(in: nil))

        // The decision found chats and stays held across a dropped connection.
        workspace.markDisconnected(reason: "fixture dropped")
        #expect(!workspace.hasDirectorySnapshot)
        #expect(app.learnSetupScreen == .finishOutsideTutorial)
        #expect(!app.coversChat(in: nil))

        await workspace.synchronize()
        #expect(app.learnSetupScreen == .finishOutsideTutorial)
        app.settleLearnSetup()
        #expect(!app.server.learn.showsSetup && app.server.learn.progress.finished)
        #expect(app.learnSetupScreen == .app)
        workspace.markDisconnected(reason: "fixture dropped")
        #expect(app.learnSetupScreen == .app)
        #expect(!app.coversChat(in: nil))
    }

    @Test func launchShowsTheSavedConversationBeforeOpenCodeAnswers() async throws {
        let (first, _, profile) = try await readyWorkspace()
        defer { cleanUp(profile) }
        first.saveSnapshot(waiting: true)
        first.deactivate()

        FixtureProtocol.state.withLock { $0.offline = true }
        let workspace = try makeWorkspace(profile: profile, snapshot: await OCLaunchSnapshot.load(profile: profile))
        defer { workspace.deactivate() }
        let thread = try #require(workspace.thread)
        #expect(!workspace.checking && workspace.home == "/fixture/home" && workspace.sessions.map(\.id) == ["ses_1"])
        #expect(thread.rows.map(\.id) == ["msg_1", "msg_2"])
        // Saved text is not a live state. Nothing here may claim a connection.
        #expect(!thread.loaded && !thread.connected && !workspace.isOnline && !workspace.busy)

        await workspace.synchronize()
        #expect(thread.rows.map(\.id) == ["msg_1", "msg_2"] && !thread.loaded && workspace.error != nil)

        FixtureProtocol.state.withLock {
            $0.offline = false
            $0.recent = [assistant("msg_3", "While you were away"), assistant("msg_2", "Ready"), user("msg_1", "Hello")]
        }
        await workspace.synchronize()
        #expect(workspace.thread === thread && thread.loaded && thread.connected && workspace.isOnline)
        #expect(thread.rows.map(\.id) == ["msg_1", "msg_2", "msg_3"] && workspace.error == nil)
    }

    @Test(arguments: [false, true])
    func openArtifactSurvivesReaderReconnectAndIsSavedForProcessRelaunch(presentedInAnotherChat: Bool) async throws {
        let another: OCValue = ["id": "ses_other", "title": "Other channel", "location": ["directory": "/fixture/other"]]
        let (fixture, _, profile) = try await readyWorkspace(.init(additionalRoots: presentedInAnotherChat ? [another] : []))
        let api = fixture.api
        fixture.deactivate()
        let app = OpenCodeApplication()
        app.synchronizeWorkspace(api: api, profile: profile, restoredScope: nil)
        let workspace = try #require(app.workspace)
        defer { workspace.deactivate(); cleanUp(profile) }
        await workspace.synchronize()
        #expect(workspace.isOnline && workspace.thread?.loaded == true)
        let tab: DuetTab = presentedInAnotherChat ? .chat : .make
        app.tab = tab
        let file = try #require(OCArtifactItem(link: "Artifacts/Plan.md", directory: "/fixture/home/Projects/alpha", title: "Alpha"))
        let item = presentedInAnotherChat ? file.shown(in: "ses_other") : file
        app.open(.artifact(item))
        let presentation = try #require(app.windowPresentation(in: nil))
        presentation.artifact?.expanded = true
        let reading = try #require(presentation.artifact?.reading)
        reading.select("Artifacts/Versions/Plan - 123456789a/Revision 1.md")
        reading.source = true
        reading.place.sourceScroll = 740

        workspace.suspend()
        await workspace.synchronize()
        #expect(presentation.artifact?.item == .artifact(item) && presentation.artifact?.expanded == true)
        workspace.suspend()
        FixtureProtocol.state.withLock { $0.offline = true }
        await workspace.synchronize()
        #expect(!workspace.isOnline && presentation.artifact?.item == .artifact(item))
        FixtureProtocol.state.withLock { $0.offline = false }
        await workspace.synchronize()
        #expect(workspace.isOnline && presentation.artifact?.item == .artifact(item))

        // End the original workspace. Only the snapshot is available to the next process.
        app.stop()
        workspace.deactivate()
        let saved = try #require(await OCLaunchSnapshot.load(profile: profile))
        let newAPI = try makeWorkspace(profile: profile).api
        let next = OpenCodeApplication()
        next.synchronizeWorkspace(api: newAPI, profile: profile, restoredScope: newAPI.scopeID, snapshot: saved)
        let reconnected = try #require(next.workspace)
        defer { reconnected.deactivate() }
        let reconnectedPresentation = next.windowPresentation(in: nil)
        #expect(reconnected.thread != nil && reconnectedPresentation?.artifact == nil, "The saved chat must be available before the server answers.")
        #expect(reconnected.thread?.loaded == false)

        await reconnected.synchronize()
        await next.restoreArtifact(in: reconnected)
        #expect(reconnectedPresentation?.artifact?.item == .artifact(item) && reconnectedPresentation?.artifact?.expanded == true && next.tab == tab)
        if presentedInAnotherChat, case .artifact(let restored)? = reconnectedPresentation?.artifact?.item {
            #expect(try await reconnected.chat(of: restored, presentedIn: restored.presentingChat) == "ses_other")
        }
        #expect(reconnectedPresentation?.artifact?.reading?.saved == .init(path: "Artifacts/Versions/Plan - 123456789a/Revision 1.md",
                                                                           source: true, sourceScroll: 740))
        next.closeArtifact()
        #expect(next.tab == tab)
        #expect(await OCLaunchSnapshot.load(profile: profile)?.artifact == nil)
    }

    @Test(arguments: ["deleted", "new destination", "different scope", "unlisted Make project", "stale direct task"])
    func artifactReturnDoesNotReplaceTheChatInANewContext(scenario: String) async throws {
        let staleDirect = scenario == "stale direct task"
        let foreign: OCValue = ["id": "ses_other", "title": "Other channel", "location": ["directory": "/fixture/other"]]
        let child: OCValue = ["id": "ses_child", "parentID": "ses_other"]
        let (fixture, thread, profile) = try await readyWorkspace(.init(additionalRoots: staleDirect ? [foreign] : [], child: staleDirect ? child : .null))
        defer { fixture.deactivate(); cleanUp(profile) }
        let directory = scenario == "unlisted Make project" ? "/fixture/archived" : "/fixture/home/Projects/alpha"
        let item = try #require(OCArtifactItem(link: "Artifacts/Plan.md", directory: directory, title: "Alpha"))
        var snapshot = OCLaunchSnapshot(home: fixture.home, sessions: fixture.sessions, conversationID: thread.id,
                                        messages: thread.rows, children: [])
        let visit: OCArtifactReturn.Visit? = staleDirect ? .init(id: "ses_child", channelID: "ses_other", fromBoard: false, direct: true) : nil
        snapshot.artifact = OCArtifactReturn(item: .init(item), originID: staleDirect ? "ses_other" : thread.id, tab: "make",
                                            task: visit, taskPage: nil, lastRootID: staleDirect ? "ses_b" : nil)
        if scenario == "deleted" { FixtureProtocol.state.withLock { $0.artifactDeleted = true } }
        let app = OpenCodeApplication()
        let restoredScope = scenario == "different scope" ? UUID() : fixture.api.scopeID
        app.synchronizeWorkspace(api: fixture.api, profile: profile, restoredScope: restoredScope, snapshot: snapshot)
        let workspace = try #require(app.workspace)
        defer { workspace.deactivate() }
        app.tab = .chat
        if scenario == "new destination" { app.cancelArtifactReturn() }
        await workspace.synchronize()
        await app.restoreArtifact(in: workspace)
        #expect(app.windowPresentation(in: nil)?.artifact == nil && app.tab == .chat)
        #expect(workspace.activeID == "ses_1")
        #expect(workspace.artifactCheckpoint == nil)
    }

    @Test func aWaitingVoiceTapDoesNotOpenOrDiscardTheSavedArtifact() async throws {
        let (fixture, thread, profile) = try await readyWorkspace()
        defer { fixture.deactivate(); cleanUp(profile) }
        let item = try #require(OCArtifactItem(link: "Artifacts/Plan.md", directory: "/fixture/home/Projects/alpha", title: "Alpha"))
        var snapshot = OCLaunchSnapshot(home: fixture.home, sessions: fixture.sessions, conversationID: thread.id,
                                        messages: thread.rows, children: [])
        snapshot.artifact = OCArtifactReturn(item: .init(item), originID: thread.id, tab: "chat", task: nil, taskPage: nil)
        let launch = OCVoiceShortcutLaunch()
        let app = OpenCodeApplication(server: OCServerSelection(), voiceShortcutLaunch: launch)
        app.synchronizeWorkspace(api: fixture.api, profile: profile, restoredScope: fixture.api.scopeID, snapshot: snapshot)
        let workspace = try #require(app.workspace)
        defer { workspace.deactivate() }
        await workspace.synchronize()

        launch.submit(profile: profile)
        await app.restoreArtifact(in: workspace)
        #expect(app.windowPresentation(in: nil)?.artifact == nil)
        #expect(workspace.artifactCheckpoint == snapshot.artifact)

        launch.cancel()
        await app.restoreArtifact(in: workspace)
        #expect(app.windowPresentation(in: nil)?.artifact?.item == .artifact(item))
    }

    @Test func artifactReturnKeepsTheBoardBehindATaskFromAnotherChannel() async throws {
        let foreign: OCValue = ["id": "ses_other", "title": "Other channel", "location": ["directory": "/fixture/other"]]
        let (fixture, thread, profile) = try await readyWorkspace(.init(additionalRoots: [foreign]))
        defer { fixture.deactivate(); cleanUp(profile) }
        let app = OpenCodeApplication()
        app.synchronizeWorkspace(api: fixture.api, profile: profile, restoredScope: nil)
        let first = try #require(app.workspace)
        defer { first.deactivate() }
        await first.synchronize()
        let other = try OCSession(raw: foreign)
        first.openTask(.init(session: other, channel: other, status: .idle, decision: nil), fromBoard: true)
        app.tab = .tasks
        app.taskPage = other.id
        let item = try #require(OCArtifactItem(link: "Artifacts/Plan.md", directory: "/fixture/other", title: "Other channel"))
        app.open(.artifact(item))
        app.stop()

        let api = try makeWorkspace(profile: profile).api
        let next = OpenCodeApplication()
        next.synchronizeWorkspace(api: api, profile: profile, restoredScope: api.scopeID, snapshot: await OCLaunchSnapshot.load(profile: profile))
        let workspace = try #require(next.workspace)
        defer { workspace.deactivate() }
        #expect(workspace.activeID == other.id)
        await workspace.synchronize()
        await next.restoreArtifact(in: workspace)
        #expect(next.windowPresentation(in: nil)?.artifact?.item == .artifact(item) && next.tab == .tasks && next.taskPage == other.id)
        next.closeArtifact()
        #expect(workspace.taskVisit?.item.id == other.id && workspace.taskVisit?.fromBoard == true)
        #expect(workspace.boardThread?.id == thread.id)
    }

    @Test func anotherConversationOpensOnItsWordsAfterTheAppWasClosed() async throws {
        let (first, _, profile) = try await readyWorkspace()
        defer { cleanUp(profile) }
        let row = try #require(first.sessions.first)
        // Leaving a conversation keeps its last page.
        first.select(try OCSession(raw: ["id": "ses_other", "title": "Another"]))
        first.deactivate()

        FixtureProtocol.state.withLock { $0.offline = true }
        let workspace = try makeWorkspace(profile: profile)
        defer { workspace.deactivate() }
        workspace.select(row)
        let thread = try #require(workspace.thread)
        try await eventually { !thread.rows.isEmpty }
        #expect(thread.rows.map(\.id) == ["msg_1", "msg_2"] && !thread.loaded && !thread.connected)

        FixtureProtocol.state.withLock {
            $0.offline = false
            $0.recent = [assistant("msg_3", "While you were away"), assistant("msg_2", "Ready"), user("msg_1", "Hello")]
        }
        await workspace.synchronize()
        #expect(thread.loaded && thread.rows.map(\.id) == ["msg_1", "msg_2", "msg_3"])

        // Forgetting the server takes the copies with it.
        #expect(await OCConversationCopy.load(row.id, profile: profile) != nil)
        OCLaunchSnapshot.remove(profile: profile)
        #expect(await OCConversationCopy.load(row.id, profile: profile) == nil)
    }

    @Test func onlyTheConversationsLeftLastKeepACopy() async throws {
        let profile = "fixture-" + UUID().uuidString
        defer { OCLaunchSnapshot.remove(profile: profile) }
        let words = [try OCMessage(raw: user("msg_1", "Hello"))]
        for number in 0...OCConversationCopy.limit {
            OCConversationCopy.save("ses_\(number)", profile: profile, messages: words, children: [])
        }
        #expect(await OCConversationCopy.load("ses_0", profile: profile) == nil)
        #expect(await OCConversationCopy.load("ses_1", profile: profile) != nil)
        OCConversationCopy.remove("ses_1", profile: profile)
        #expect(await OCConversationCopy.load("ses_1", profile: profile) == nil)
        // Deleted while this app was closed.
        OCConversationCopy.keepOnly(["ses_3"], profile: profile)
        #expect(await OCConversationCopy.load("ses_2", profile: profile) == nil)
        #expect(await OCConversationCopy.load("ses_3", profile: profile) != nil)
    }

    @Test func aQuoteOutsideTheLaunchSnapshotReportsThatTheOriginalIsUnavailable() async throws {
        FixtureProtocol.state.withLock { $0 = .init(offline: true) }
        let profile = "fixture-" + UUID().uuidString
        let session = try OCSession(raw: ["id": "ses_1", "title": "Release check"])
        let original = try OCMessage(raw: assistant("msg_original", "Check the build."))
        let quote = OCReplyTo(messageID: original.id, partID: "msg_original-0", mine: false,
                              text: "Check the build.", date: nil)
        var raw = user("msg_answer", quote.prompt("I will."))
        raw["metadata"] = [OCReplyTo.key: quote.metadata]
        let answer = try OCMessage(raw: raw)
        let between = try (1...59).map { try OCMessage(raw: user("msg_\($0)", "Message \($0)")) }
        let snapshot = OCLaunchSnapshot(home: nil, sessions: [session], conversationID: session.id,
                                        messages: [original] + between + [answer], children: [])
        let workspace = try makeWorkspace(profile: profile, snapshot: snapshot)
        defer { workspace.deactivate(); cleanUp(profile) }
        let thread = try #require(workspace.thread)
        let cached = try #require(thread.rows.last)
        let shown = try #require(OCReplyTo.read(cached.raw, text: cached.text))
        #expect(thread.older == nil && !thread.rows.contains(original))

        let issue = await #expect(throws: OCError.self) {
            try await thread.loadQuotedMessage(shown.reply.messageID)
        }
        #expect(issue?.errorDescription == "The original message isn’t available.")
        #expect(thread.rows.last == cached && shown.reply.quote == "Check the build.")
    }

    @Test func firstLiveReadRetainsSavedRowsWithoutWaitingForTheGap() async throws {
        let (first, _, profile) = try await readyWorkspace()
        defer { cleanUp(profile) }
        first.saveSnapshot(waiting: true)
        first.deactivate()

        // A full page with no overlap. Keep the saved rows behind a gap,
        // and show the new page without a synchronous read across that gap.
        let page = (100..<160).reversed().map { assistant("msg_\($0)", "Update \($0)") }
        FixtureProtocol.state.withLock { $0 = .init(recent: page, olderCursor: "earlier") }
        let workspace = try makeWorkspace(profile: profile, snapshot: await OCLaunchSnapshot.load(profile: profile))
        defer { workspace.deactivate() }
        let thread = try #require(workspace.thread)
        let savedIDs = thread.rows.map(\.id)
        try #require(!savedIDs.isEmpty)
        await workspace.synchronize()
        #expect(thread.rows.map(\.id) == savedIDs + (100..<160).map { "msg_\($0)" })
        #expect(thread.historyGaps.map(\.before) == ["msg_100"] && thread.older == "earlier")
        #expect(FixtureProtocol.state.withLock { $0.olderReads } == 0)
    }

    @Test func offlineLaunchKeepsTheSavedChatWhenTheNewSelectionWasNotSaved() async throws {
        let (first, _, profile) = try await readyWorkspace()
        defer { cleanUp(profile) }
        first.saveSnapshot(waiting: true)
        let newlyOpened = try OCSession(raw: ["id": "ses_new", "title": "New chat"])
        first.select(newlyOpened)
        #expect(first.lastSelectedRootID == newlyOpened.id)
        first.deactivate()

        let saved = try #require(await OCLaunchSnapshot.load(profile: profile))
        FixtureProtocol.state.withLock { $0 = .init(offline: true) }
        let workspace = try makeWorkspace(profile: profile, snapshot: saved)
        defer { workspace.deactivate() }
        await workspace.synchronize()

        #expect(!workspace.isOnline)
        #expect(workspace.sessions.map(\.id).contains("ses_1"))
        #expect(workspace.activeID == "ses_1")
        #expect(workspace.thread?.rows.last?.id == "msg_2")
    }

    @Test(arguments: [false, true])
    func theLiveDirectoryFindsTheLastSelectionUnlessTheOwnerChoosesTheFallback(choosesFallback: Bool) async throws {
        let (first, _, profile) = try await readyWorkspace()
        defer { cleanUp(profile) }
        first.saveSnapshot(waiting: true)
        let newer = try OCSession(raw: ["id": "ses_new", "title": "New chat"])
        first.select(newer)
        first.deactivate()

        let saved = try #require(await OCLaunchSnapshot.load(profile: profile))
        let workspace = try makeWorkspace(profile: profile, snapshot: saved)
        defer { workspace.deactivate() }
        let fallback = try #require(workspace.sessions.first { $0.id == "ses_1" })
        #expect(workspace.activeID == fallback.id)
        #expect(workspace.lastSelectedRootID == newer.id)
        if choosesFallback { workspace.select(fallback) }

        FixtureProtocol.state.withLock { $0 = .init(additionalRoots: [newer.raw]) }
        await workspace.synchronize()
        #expect(workspace.activeID == (choosesFallback ? fallback.id : newer.id))
    }

    @Test func launchLeavesASavedConversationThatNoLongerExists() async throws {
        let (first, _, profile) = try await readyWorkspace()
        defer { cleanUp(profile) }
        first.saveSnapshot(waiting: true)
        first.deactivate()
        let saved = try #require(await OCLaunchSnapshot.load(profile: profile))
        let gone = OCLaunchSnapshot(home: saved.home, sessions: [try OCSession(raw: ["id": "ses_child", "title": "Gone"])],
                                    conversationID: "ses_child", messages: [], children: [])
        UserDefaults.standard.set("ses_child", forKey: "unbound.selected." + profile)
        let workspace = try makeWorkspace(profile: profile, snapshot: gone)
        defer { workspace.deactivate() }
        #expect(workspace.activeID == "ses_child")
        await workspace.synchronize()
        #expect(workspace.activeID == "ses_1" && workspace.thread?.id == "ses_1")
    }

    @Test func launchLeavesAnotherSavedConversationThatNoLongerExists() async throws {
        let (first, _, profile) = try await readyWorkspace()
        defer { cleanUp(profile) }
        first.saveSnapshot(waiting: true)
        first.deactivate()
        let saved = try #require(await OCLaunchSnapshot.load(profile: profile))
        let gone = try OCSession(raw: ["id": "ses_gone", "title": "Gone"])
        let snapshot = OCLaunchSnapshot(home: saved.home, sessions: try saved.sessions.map(OCSession.init) + [gone],
                                        conversationID: "ses_1", messages: [], children: [])
        let workspace = try makeWorkspace(profile: profile, snapshot: snapshot)
        defer { workspace.deactivate() }
        // The saved list stays usable while OpenCode is unreachable.
        await workspace.open("ses_gone")
        #expect(workspace.activeID == "ses_gone" && !workspace.isOnline)
        await workspace.synchronize()
        #expect(workspace.activeID == "ses_1")
    }

    @Test func openingArchivedChannelsKeepsTheSavedConversation() async throws {
        let (first, _, profile) = try await readyWorkspace()
        defer { cleanUp(profile) }
        first.saveSnapshot(waiting: true)
        first.deactivate()
        let workspace = try makeWorkspace(profile: profile, snapshot: await OCLaunchSnapshot.load(profile: profile))
        defer { workspace.deactivate() }
        workspace.showArchived = true
        await workspace.synchronize()
        #expect(workspace.sessions.isEmpty && workspace.activeID == "ses_1" && workspace.thread?.loaded == true)
    }

    @Test func removingAPairingRemovesItsSavedConversation() async throws {
        FixtureProtocol.state.withLock { $0 = .init() }
        let app = OpenCodeApplication()
        let api = try makeWorkspace(profile: "fixture-unused").api
        app.server.selectServer = { _ in }
        app.server.resume(api, snapshot: nil)
        let profile = try #require(app.server.selectedKey)
        defer { cleanUp(profile) }
        app.synchronizeWorkspace(api: api, profile: profile, restoredScope: api.scopeID)
        let workspace = try #require(app.workspace)
        await workspace.synchronize()
        workspace.saveSnapshot()
        #expect(await OCLaunchSnapshot.load(profile: profile) != nil)
        app.server.disconnect()
        // The workspace can still save until the app notices the disconnect.
        workspace.suspend()
        app.synchronizeWorkspace(api: app.server.api, profile: app.server.selectedKey, restoredScope: app.server.restoredScope)
        workspace.saveSnapshot()
        #expect(app.workspace == nil)
        #expect(await OCLaunchSnapshot.load(profile: profile) == nil)
    }

    @Test func connectingFromALinkEndsTheOpeningScreen() async throws {
        FixtureProtocol.state.withLock { $0 = .init(info: ["version": "2.6.6"]) }
        let defaults = UserDefaults.standard, origins = "unbound.openCode.origins", selected = "unbound.openCode.selected"
        let previous = (defaults.object(forKey: origins), defaults.object(forKey: selected))
        defer { defaults.set(previous.0, forKey: origins); defaults.set(previous.1, forKey: selected) }
        let api = try makeWorkspace(profile: "fixture-unused").api
        defaults.set([api.baseURL.absoluteString], forKey: origins)
        defaults.set(api.baseURL.absoluteString, forKey: selected)
        let selection = OCServerSelection()
        selection.selectServer = { _ in }
        #expect(selection.opening)
        // A pairing link skips restore, so connecting has to finish opening.
        try await selection.activate(api, onMac: false)
        selection.disconnect()
        #expect(selection.api == nil && !selection.opening)
    }

    #if os(macOS)
    @Test(arguments: [false, true])
    func firstMacLaunchFromPairingLinkKeepsRemoteOnRelaunch(restoreBeforeLink: Bool) async throws {
        FixtureProtocol.state.withLock { $0 = .init(info: ["version": "2.6.6", "hostname": "Remote fixture"]) }
        let suite = "Unbound.remote-first-launch." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        let transport = URLSession(configuration: config)
        defer { transport.invalidateAndCancel() }
        var tokens: [URL: String] = [:]
        var tokenReads: [URL] = []
        func makeApp(defaults: UserDefaults) -> OpenCodeApplication {
            // If a regression tries to start the Mac, it must never run a real executable.
            let host = OCMacServer(root: root, executable: root.appending(path: "missing-helper"))
            let selection = OCServerSelection(host: host, loadToken: {
                tokenReads.append($0)
                return tokens[$0]
            }, transport: transport, defaults: defaults)
            selection.writeToken = { tokens[$1] = $0 }
            return OpenCodeApplication(server: selection)
        }

        let app = makeApp(defaults: defaults)
        let pairing = try OCPairing(link: "https://fixture.invalid:54321/auth/connect/once")
        let link = try #require(pairing.appLink)
        #expect(app.server.api == nil && app.server.servers.isEmpty && app.server.isNewMacProfile)
        #expect(app.showsMacWelcome(choosesComputer: false))

        // SwiftUI can deliver the launch task before or after the URL.
        if restoreBeforeLink { await app.restoreServer() }
        try #require(app.openPairingLink(link))
        if !restoreBeforeLink { await app.restoreServer() }
        let review = try #require(app.link)
        #expect(review.server == pairing.server && review.code == pairing.code)
        #expect(!app.showsMacWelcome(choosesComputer: false))
        #expect(app.server.api == nil && app.server.error == nil)
        #expect(!app.server.settingUp, "A start attempt sets this even if the helper fails to launch")

        try #require(await app.server.connect(review.server, review: review))
        let firstAPI = try #require(app.server.api)
        #expect(app.server.selectedKey == pairing.server.absoluteString && !app.server.local)
        #expect(tokens == [pairing.server: "fixture"] && tokenReads.isEmpty)
        #expect(!app.server.settingUp && app.server.isNewMacProfile)

        let relaunched = makeApp(defaults: try #require(UserDefaults(suiteName: suite)))
        #expect(relaunched.incomingLink == nil && relaunched.server.opening)
        await relaunched.restoreServer()
        let restoredAPI = try #require(relaunched.server.api)
        #expect(restoredAPI.baseURL == pairing.server && restoredAPI.scopeID != firstAPI.scopeID)
        #expect(relaunched.server.selectedKey == pairing.server.absoluteString && !relaunched.server.local)
        #expect(relaunched.server.name == "Remote fixture" && relaunched.server.error == nil && !relaunched.server.opening)
        #expect(!relaunched.server.settingUp && relaunched.server.isNewMacProfile)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(tokenReads == [pairing.server])
        #expect(FixtureProtocol.state.withLock { $0.redemptions == 1 && $0.infoReads == 2 })
    }

    @Test func anUnfinishedSetupOpensSettingsAndSurvivesLeaving() async throws {
        FixtureProtocol.state.withLock { $0 = .init(info: ["version": "2.6.6"]) }
        let defaults = UserDefaults.standard, setup = "unbound.openCode.settingUp", selected = "unbound.openCode.selected"
        let previous = (defaults.object(forKey: setup), defaults.object(forKey: selected))
        defer { defaults.set(previous.0, forKey: setup); defaults.set(previous.1, forKey: selected) }
        defaults.set(true, forKey: setup)
        let api = try makeWorkspace(profile: "fixture-unused").api
        let app = OpenCodeApplication()
        try await app.server.activate(api, onMac: true)
        app.synchronizeWorkspace(api: api, profile: "fixture-unused", restoredScope: nil)
        #expect(app.server.isSettingUp && !app.canCreate && !app.canToggleSidebar && app.canOpenSettings)
        app.newProject()
        #expect(app.sheet == nil)
        app.settings()
        #expect(app.sheet == .settings)
        app.dismissPanel()
        // Choosing another computer leaves the setup for later.
        app.server.disconnect()
        #expect(app.server.settingUp && !app.server.isSettingUp && app.server.api == nil)
        try await app.server.activate(api, onMac: true)
        #expect(app.server.isSettingUp)
        app.server.finishSetup()
        #expect(app.canCreate && app.canToggleSidebar)
        app.newProject()
        #expect(app.sheet == .project)
    }
    #endif

    @Test func startingWhileLockedOpensTheSavedServerOnceUnlocked() async throws {
        // Port 1 refuses at once: opening a saved server must not need its answer.
        let server = try #require(URL(string: "http://127.0.0.1:1"))
        let defaults = UserDefaults.standard, origins = "unbound.openCode.origins", selected = "unbound.openCode.selected"
        let previous = (defaults.object(forKey: origins), defaults.object(forKey: selected))
        defer { defaults.set(previous.0, forKey: origins); defaults.set(previous.1, forKey: selected) }
        defaults.set([server.absoluteString], forKey: origins)
        defaults.set(server.absoluteString, forKey: selected)
        var locked = true
        let selection = OCServerSelection(loadToken: { _ in
            if locked { throw OCKeychain.Locked() }
            return "fixture"
        })
        selection.selectServer = { _ in }
        await selection.restore()
        // Still opening, so the server list never appears.
        #expect(selection.api == nil && selection.opening && selection.error == nil)
        locked = false
        await selection.restore()
        #expect(selection.api?.baseURL == server && !selection.opening && selection.error == nil)
    }

    private func pairing(_ state: FixtureProtocol.State) throws -> (OCServerSelection, OCPairingReview, () -> String?) {
        FixtureProtocol.state.withLock { $0 = state }
        // HTTP loopback skips the push Keychain even if Forget runs too early.
        let review = try OCPairingReview("http://127.0.0.1:54321/#pair=once")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        var tokens = [URL: String]()
        let selection = OCServerSelection(loadToken: { tokens[$0] }, transport: URLSession(configuration: config), defaults: nil)
        selection.writeToken = { tokens[$1] = $0 }
        selection.removeToken = { tokens[$0] = nil }
        selection.removeSnapshot = { _ in }
        selection.selectServer = { _ in }
        return (selection, review, { tokens[review.server] })
    }

    private func waitForPairing(_ opening: Task<Bool, Never>) async throws {
        do {
            try await eventually { FixtureProtocol.state.withLock { $0.heldPairing != nil } }
        } catch {
            FixtureProtocol.releasePairing()
            _ = await opening.value
            throw error
        }
    }

    @Test(arguments: ["saved", "pair", "disconnect"])
    func leavingDuringInfoRejectsTheLateAnswer(action: String) async throws {
        let (selection, review, _) = try pairing(.init(info: ["version": "2.6.6"], holdPath: "/api/info"))
        let api = try makeWorkspace(profile: "fixture-unused").api
        selection.resume(api, snapshot: nil)
        try selection.writeToken("fixture", review.server)
        let list = UUID()
        let opening = Task.immediate {
            if action == "saved" { return await selection.connect(review.server) }
            return await selection.connect(review.server, review: review, owner: list)
        }
        try await waitForPairing(opening)
        selection.stay(in: UUID())
        #expect(selection.loading == (action != "saved"))
        if action == "disconnect" { selection.disconnect() }
        else if action == "pair" { selection.stay(in: list) }
        #expect(!selection.loading)
        FixtureProtocol.releasePairing()
        #expect(await opening.value == false)
        #expect(selection.api?.scopeID == (action == "disconnect" ? nil : api.scopeID))
        #expect(selection.error == nil)
    }

    @Test func leavingDuringRedemptionKeepsForgetBlockedUntilSave() async throws {
        let (selection, review, saved) = try pairing(.init(holdPath: "/auth/connect/once"))
        selection.resume(try makeWorkspace(profile: "fixture-unused").api, snapshot: nil)
        try selection.writeToken("previous", review.server)
        let list = UUID()
        let opening = Task.immediate { await selection.connect(review.server, review: review, owner: list) }
        #expect(selection.loading)
        try await waitForPairing(opening)
        selection.stay(in: list)
        selection.forget(review.server, deletingDictation: false)
        #expect(selection.loading && saved() == "previous")
        FixtureProtocol.releasePairing()
        #expect(await opening.value == false)
        #expect(!selection.loading && selection.error == nil && saved() == "fixture")
        #expect(FixtureProtocol.state.withLock { $0.infoReads == 0 })
        #expect(selection.servers.contains(review.server) && selection.currentReview(review) === review)
        selection.forget(review.server, deletingDictation: false)
        #expect(saved() == nil && selection.currentReview(review) == nil)
        #expect(await selection.connect(review.server, review: review) == false)
    }

    @Test(arguments: [401, 503])
    func retryAfterFailedInfoUsesOnlyThisReviewsSavedToken(status: Int) async throws {
        let (selection, review, _) = try pairing(.init(info: ["version": "2.6.6"], infoStatus: status))
        #expect(await selection.connect(review.server, review: review) == false)
        #expect(review.code == nil && !selection.loading)
        FixtureProtocol.state.withLock { $0.infoStatus = 200 }
        let retry = await selection.connect(review.server, review: review)
        #expect(retry == (status == 503))
        #expect(selection.currentReview(review) == nil)
        #expect(FixtureProtocol.state.withLock { $0.redemptions == 1 && $0.infoReads == (status == 503 ? 2 : 1) })
    }

    @Test func reviewChecksOriginAndExactKeychainBytes() async throws {
        let (selection, review, _) = try pairing(.init(pairingToken: "é"))
        let other = try #require(URL(string: "https://fixture.invalid"))
        #expect(await selection.connect(other, review: review) == false)
        #expect(FixtureProtocol.state.withLock { $0.redemptions == 0 && $0.infoReads == 0 })
        #expect(await selection.connect(review.server, review: review) == false)
        // Simulate replacement outside this selection. Swift strings compare equal here.
        try selection.writeToken("e\u{301}", review.server)
        FixtureProtocol.state.withLock { $0.info = ["version": "2.6.6"] }
        #expect(await selection.connect(review.server, review: review) == false)
        #expect(selection.currentReview(review) == nil && selection.api == nil)
        #expect(FixtureProtocol.state.withLock { $0.redemptions == 1 && $0.infoReads == 1 })
    }

    @Test func anotherSaveInvalidatesTheReviewEvenForIdenticalTokens() async throws {
        let (selection, review, _) = try pairing(.init())
        #expect(await selection.connect(review.server, review: review) == false)
        let next = try OCPairingReview("http://127.0.0.1:54321/#pair=next")
        #expect(await selection.connect(next.server, review: next) == false)
        #expect(selection.currentReview(review) == nil && selection.currentReview(next) === next)
        #expect(await selection.connect(review.server, review: review) == false)
        #expect(FixtureProtocol.state.withLock { $0.redemptions == 2 && $0.infoReads == 2 })
    }

    @Test(arguments: ["", "bad\ntoken", "fixture"])
    func failedPairingKeepsTheWorkingCredentialAndDropsTheCode(token: String) async throws {
        let (selection, review, saved) = try pairing(.init(pairingToken: token))
        try selection.writeToken("working", review.server)
        selection.writeToken = { _, _ in
            #expect(review.code == nil && token == "fixture")
            throw OCError("Couldn’t save the pairing.")
        }
        #expect(await selection.connect(review.server, review: review) == false)
        #expect(review.code == nil && selection.currentReview(review) == nil)
        let message = try #require(selection.error)
        #expect(message.hasSuffix(" Get a new pairing link."))
        #expect(!selection.loading && selection.api == nil)
        #expect(await selection.connect(review.server, review: review) == false)
        #expect(selection.error == message && saved() == "working")
        #expect(FixtureProtocol.state.withLock { $0.redemptions == 1 && $0.infoReads == 0 })
    }

    @Test func aMissingPairingAsksToPairAgain() async throws {
        let server = try #require(URL(string: "http://127.0.0.1:1"))
        let defaults = UserDefaults.standard, origins = "unbound.openCode.origins", selected = "unbound.openCode.selected"
        let previous = (defaults.object(forKey: origins), defaults.object(forKey: selected))
        defer { defaults.set(previous.0, forKey: origins); defaults.set(previous.1, forKey: selected) }
        defaults.set([server.absoluteString], forKey: origins)
        defaults.set(server.absoluteString, forKey: selected)
        let selection = OCServerSelection(loadToken: { _ in nil })
        await selection.restore()
        #expect(selection.api == nil && !selection.opening && selection.error != nil)
    }

    @Test func aSavedCopyOpensOnlyOnTheServerItCameFrom() async throws {
        let api = try makeWorkspace(profile: "fixture-unused").api
        let selection = OCServerSelection()
        selection.selectServer = { _ in }
        selection.resume(api, snapshot: .init(home: "/fixture/home", sessions: [], conversationID: nil, messages: [], children: []))
        FixtureProtocol.state.withLock { $0 = .init(info: ["version": "1.0.0"]) }
        selection.error = "Earlier failure"
        await selection.confirm(api)
        #expect(selection.api == nil && selection.takeLaunchSnapshot() == nil)
        #expect(selection.error == "This server didn’t report OpenCode 2.")
    }

    @Test func reconnectingRetriesADeadConnectionSoonThenAllowsASlowServerLonger() async throws {
        let (workspace, _, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        // An ordinary refresh keeps the usual allowance.
        #expect(FixtureProtocol.state.withLock { $0.listTimeouts } == [60])
        FixtureProtocol.state.withLock { $0.listTimeouts = []; $0.holdStream = true }
        workspace.reconnectTimeout = 0.3
        let stream = Task { await workspace.follow() }
        defer { stream.cancel() }
        // The first stream request never answers, so only its own limit can end it.
        try await eventually { FixtureProtocol.state.withLock { $0.streamReads >= 2 } }
        #expect(FixtureProtocol.state.withLock { Array($0.listTimeouts.prefix(2)) } == [0.3, 0.6])
        stream.cancel()
        await stream.value
    }

    @Test func reconnectingNeverAllowsMoreThanTheUsualTime() async throws {
        let (workspace, _, profile) = try await readyWorkspace()
        defer { workspace.deactivate(); cleanUp(profile) }
        FixtureProtocol.state.withLock { $0.listTimeouts = []; $0.streamUnavailable = true }
        workspace.reconnectTimeout = 30
        let stream = Task { await workspace.follow() }
        defer { stream.cancel() }
        try await eventually { FixtureProtocol.state.withLock { $0.listTimeouts.count >= 2 } }
        #expect(FixtureProtocol.state.withLock { Array($0.listTimeouts.prefix(2)) } == [30, 40])
        stream.cancel()
        await stream.value
    }

    @Test func savedTranscriptIsBoundedToRecentReadableMessages() throws {
        let tool: OCValue = ["type": "tool", "id": "call", "name": "read", "state": ["status": "completed"]]
        let messages = try [OCMessage(raw: assistant("msg_old", "Earlier")), OCMessage(raw: assistant("msg_reply", "Readable"))]
            + (0..<80).map { try OCMessage(raw: ["id": .string("msg_\($0)"), "type": "assistant", "content": [tool]]) }
        let kept = OCLaunchSnapshot.recent(messages)
        #expect(kept.first?.id == "msg_old" && kept.count == 82)
        #expect(OCLaunchSnapshot.recent(messages, maximumBytes: 1).isEmpty)
    }

    @Test func savedPairingOpensWithoutWaitingAndStillChecksTheVersion() async throws {
        FixtureProtocol.state.withLock { $0 = .init(offline: true) }
        let api = try makeWorkspace(profile: "fixture-unused").api
        let selection = OCServerSelection()
        selection.selectServer = { _ in }
        selection.resume(api, snapshot: nil)
        #expect(selection.api?.scopeID == api.scopeID && selection.restoredScope == api.scopeID && !selection.opening)
        await selection.confirm(api)
        #expect(selection.api?.scopeID == api.scopeID && selection.error == nil)
        FixtureProtocol.state.withLock { $0 = .init(info: ["version": "2.6.6", "hostname": "fixture-host"]) }
        await selection.confirm(api)
        #expect(selection.name == "fixture-host")
        FixtureProtocol.state.withLock { $0.info = ["version": "1.0.0"] }
        await selection.confirm(api)
        #expect(selection.api == nil && selection.error != nil)
    }

    private func cleanUp(_ profile: String) {
        OCLaunchSnapshot.remove(profile: profile)
        UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
    }

    @Test func aMarkedChatStaysUnreadUntilItIsOpenedAgain() async throws {
        let root: OCValue = ["id": "ses_1", "title": "Release check", "metadata": ["other": "stays"],
                             "location": ["directory": "/fixture/home/Projects/alpha"],
                             "time": ["created": 1, "idle": 5, "viewed": 5]]
        let (workspace, _, profile) = try await readyWorkspace(.init(root: root))
        defer { workspace.deactivate(); cleanUp(profile) }
        try await workspace.markUnread(#require(workspace.sessions.first)).value
        #expect(FixtureProtocol.state.withLock { $0.root?["metadata"] } == ["other": "stays", "unbound.unread": 5])
        let marked = try #require(workspace.sessions.first)
        #expect(workspace.activeID == marked.id && workspace.hasUnreadWork(in: marked))

        // Reading the list again doesn't open it. Choosing it does, also when it is already on screen.
        await workspace.synchronize()
        #expect(FixtureProtocol.state.withLock { $0.writes } == 1)
        workspace.select(marked)
        try await eventually { workspace.sessions.first?.isMarkedUnread == false }
        #expect(FixtureProtocol.state.withLock { $0.root?["metadata"] } == ["other": "stays"])
    }

    @Test(arguments: [false, true])
    func unreadMarksFollowTheLastTapWhileAWriteIsPending(markAgain: Bool) async throws {
        let root: OCValue = ["id": "ses_1", "title": "Release check", "metadata": ["other": "stays"],
                             "location": ["directory": "/fixture/home/Projects/alpha"],
                             "time": ["created": 1, "idle": 5, "viewed": 5]]
        let (workspace, _, profile) = try await readyWorkspace(.init(root: root))
        defer { workspace.deactivate(); cleanUp(profile) }
        defer { FixtureProtocol.release(FixtureProtocol.heldPatch) }
        let chat = try #require(workspace.sessions.first)
        FixtureProtocol.state.withLock { $0.holdPatch = true }
        let first = workspace.markUnread(chat)
        try await eventually { FixtureProtocol.heldPatch.withLock { $0 != nil } }
        #expect(workspace.sessions.first?.isMarkedUnread == false)
        workspace.select(chat)
        let last = markAgain ? workspace.markUnread(chat) : nil

        FixtureProtocol.state.withLock { $0.holdPatch = false }
        FixtureProtocol.release(FixtureProtocol.heldPatch)
        try await first.value
        if let last { try await last.value }
        try await eventually {
            FixtureProtocol.state.withLock { $0.writes } == (markAgain ? 3 : 2)
                && workspace.sessions.first?.isMarkedUnread == markAgain
        }
        #expect(FixtureProtocol.state.withLock { $0.root?["metadata"]["other"].string } == "stays")
    }

    @Test func markingEverythingReadClearsItsDirectTaskMarks() async throws {
        let root: OCValue = ["id": "ses_1", "title": "Everything", "metadata": OCSidebarPresentation(primary: true).metadata(),
                             "location": ["directory": "/fixture/home/Projects/alpha"],
                             "time": ["created": 1, "idle": 5, "viewed": 5]]
        let child: OCValue = ["id": "ses_child", "parentID": "ses_1", "title": "Direct task",
                              "metadata": ["unbound.unread": 20], "location": ["directory": "/fixture/home/Projects/alpha"],
                              "time": ["created": 1, "idle": 20, "viewed": 10]]
        let (workspace, _, profile) = try await readyWorkspace(.init(child: child, root: root))
        defer { workspace.deactivate(); cleanUp(profile) }
        let everything = try #require(workspace.sessions.first { $0.id == "ses_1" })
        let task = try OCSession(raw: child)
        workspace.taskDirectory = OCTaskDirectory(sessions: [everything, task], active: [])
        workspace.isOnline = true
        #expect(workspace.hasUnreadWork(in: everything))
        #expect(workspace.canMarkChannelRead(everything, main: true))
        try await workspace.markChannelRead(everything)
        try await eventually {
            let saved = FixtureProtocol.state.withLock { $0.child }
            return saved != .null && (try? OCSession(raw: saved))?.isMarkedUnread == false
        }
    }

    @Test func switchingFromTasksToChatClearsAManuallyMarkedConversation() async throws {
        let root: OCValue = ["id": "ses_1", "title": "Release check", "metadata": ["other": "stays"],
                             "location": ["directory": "/fixture/home/Projects/alpha"],
                             "time": ["created": 1, "idle": 5, "viewed": 5]]
        let (workspace, _, profile) = try await readyWorkspace(.init(root: root))
        defer { workspace.deactivate(); cleanUp(profile) }
        let chat = try #require(workspace.sessions.first)
        try await workspace.markUnread(chat).value
        let marked = try #require(workspace.sessions.first)
        workspace.select(marked, clearingUnread: false)
        let app = OpenCodeApplication()
        app.workspace = workspace
        app.tab = .tasks
        #expect(workspace.hasUnreadWork(in: marked) && workspace.unreadWrites[marked.id] == nil)

        app.choose(.chat)
        try await eventually { workspace.sessions.first?.isMarkedUnread == false }
        #expect(FixtureProtocol.state.withLock { $0.root?["metadata"] } == ["other": "stays"])
    }

    @Test func openingRowSettingsKeepsItsUnreadMark() async throws {
        let root: OCValue = ["id": "ses_1", "title": "Release check", "metadata": ["unbound.unread": 5],
                             "location": ["directory": "/fixture/home/Projects/alpha"],
                             "time": ["created": 1, "idle": 5, "viewed": 5]]
        let (workspace, _, profile) = try await readyWorkspace(.init(root: root))
        defer { workspace.deactivate(); cleanUp(profile) }
        let marked = try #require(workspace.sessions.first)
        let other = try OCSession(raw: ["id": "ses_other", "title": "Other chat"])
        workspace.select(other)
        let app = OpenCodeApplication()
        app.workspace = workspace

        app.presentChannelSettings(for: marked)
        #expect(app.sheet == .channel && workspace.thread?.id == marked.id)
        app.dismissPanel()
        await workspace.synchronize()

        let current = try #require(workspace.sessions.first)
        #expect(workspace.hasUnreadWork(in: current))
        #expect(FixtureProtocol.state.withLock { $0.writes } == 0)
    }

    @Test func rowSettingsKeepTheirConversationWhenItIsDeleted() async throws {
        let row: OCValue = ["id": "ses_other", "title": "Other chat", "location": ["directory": "/fixture/other"]]
        let (workspace, _, profile) = try await readyWorkspace(.init(additionalRoots: [row]))
        defer { workspace.deactivate(); cleanUp(profile) }
        let other = try #require(workspace.sessions.first { $0.id == "ses_other" })
        let app = OpenCodeApplication()
        app.workspace = workspace
        app.presentChannelSettings(for: other)
        let target = try #require(workspace.thread)
        #expect(app.sheet == .channel && target.id == other.id)

        FixtureProtocol.state.withLock { $0.additionalRoots = [] }
        workspace.acceptEvent(["type": "session.deleted", "data": ["sessionID": .string(other.id)]])
        try await eventually { workspace.activeID == "ses_1" }

        #expect(app.sheet == .channel && app.panelThread === target)
    }

    @Test func markingUnreadWhilePinningKeepsBoth() async throws {
        let root: OCValue = ["id": "ses_1", "title": "Release check", "metadata": ["other": "stays"],
                             "location": ["directory": "/fixture/home/Projects/alpha"],
                             "time": ["created": 1, "idle": 5, "viewed": 5]]
        let (workspace, _, profile) = try await readyWorkspace(.init(root: root))
        defer { workspace.deactivate(); cleanUp(profile) }
        let chat = try #require(workspace.sessions.first)
        var look = chat.appearance
        look.pinned = true
        let pinned = look
        let marking = workspace.markUnread(chat)
        async let pinning: Void = workspace.style(chat, as: pinned)
        _ = try await (marking.value, pinning)
        let saved = try OCSession(raw: #require(FixtureProtocol.state.withLock { $0.root }))
        #expect(saved.isMarkedUnread && saved.appearance.pinned)
        #expect(saved.raw["metadata"]["other"].string == "stays")
    }

    private func readyWorkspace(_ initial: FixtureProtocol.State = .init()) async throws -> (OCWorkspace, OCThread, String) {
        FixtureProtocol.state.withLock { $0 = initial }
        let (workspace, profile) = try makeWorkspace()
        await workspace.synchronize()
        return (workspace, try #require(workspace.thread), profile)
    }

    private func makeWorkspace() throws -> (OCWorkspace, String) {
        let profile = "fixture-" + UUID().uuidString
        return (try makeWorkspace(profile: profile), profile)
    }

    private func makeWorkspace(profile: String, snapshot: OCLaunchSnapshot? = nil) throws -> OCWorkspace {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only", transport: URLSession(configuration: config))
        return OCWorkspace(api: api, profile: profile, snapshot: snapshot)
    }

    @Test func textStartedWhileDisconnectedDoesNotDropLeadingDeltas() async throws {
        let (workspace, thread, profile) = try await readyWorkspace(.init(active: ["ses_1": ["status": "running"]]))
        defer { workspace.deactivate(); cleanUp(profile) }
        func text(_ kind: String, _ field: String? = nil, _ words: String = "") -> OCValue {
            var data: OCValue = ["sessionID": "ses_1", "assistantMessageID": "msg_3", "ordinal": 0]
            if let field { data[field] = .string(words) }
            return ["type": .string("session.text." + kind), "data": data]
        }

        FixtureProtocol.state.withLock { $0.failHistory = true }
        await thread.synchronize()
        #expect(!thread.connected)

        // The text starts and sends its first delta while the thread is still reconnecting.
        workspace.acceptEvent(text("started"))
        workspace.acceptEvent(text("delta", "delta", "Hello "))

        FixtureProtocol.state.withLock {
            $0.failHistory = false
            $0.recent = [assistant("msg_3", ""), assistant("msg_2", "Ready"), user("msg_1", "Hello")]
        }
        await thread.synchronize()
        #expect(thread.connected && thread.rows.last?.id == "msg_3")

        FixtureProtocol.state.withLock {
            $0.recent = [assistant("msg_3", "Hello world"), assistant("msg_2", "Ready"), user("msg_1", "Hello")]
        }
        workspace.acceptEvent(text("delta", "delta", "world"))
        #expect(thread.rows.last?.parts.last?.text != "world")
        try await eventually { thread.rows.last?.parts.last?.text == "Hello world" }
    }

    @Test func aFileFinishingAfterAChannelSwitchJoinsTheNewerDraft() throws {
        let (workspace, profile) = try makeWorkspace()
        let session = try OCSession(raw: ["id": "ses_1", "title": "Release check"])
        let other = try OCSession(raw: ["id": "ses_other", "title": "Other"])
        let path = OCDraftFile.path(profile: profile, id: session.id)
        defer {
            workspace.deactivate()
            cleanUp(profile)
            OCDraftWriter.scoped(to: path).drain()
            try? FileManager.default.removeItem(at: path)
        }
        workspace.select(session)
        let original = try #require(workspace.thread)
        original.composer.text = "Before leaving"
        original.beginAttachment()
        workspace.select(other)
        workspace.select(session)
        let reopened = try #require(workspace.thread)
        #expect(reopened === original)
        reopened.composer.text = "New draft"
        try #require(reopened.saveDraft())

        let file = OCComposeFile(name: "note.txt", mime: "text/plain", data: Data("note".utf8))
        original.attach([file])
        original.finishAttachment()
        #expect(reopened.composer.text == "New draft" && reopened.composer.files == [file])
        let saved = try OCDraftWriter.scoped(to: path).load()
        #expect(saved == reopened.composer)
    }

    @Test func refreshingTheParentChatWhileATaskIsOpenReadsTheParent() async throws {
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_1", "title": "Worker"])
        let (workspace, parent, profile) = try await readyWorkspace(.init(child: child.raw))
        defer { workspace.deactivate(); cleanUp(profile) }
        workspace.openTask(OCTaskRecord(session: child, channel: parent.session, status: .idle, decision: nil),
                           fromBoard: true)
        try #require(workspace.thread?.id == child.id)
        FixtureProtocol.state.withLock { $0.failHistory = true }
        await parent.synchronize()
        #expect(parent.error != nil)
        FixtureProtocol.state.withLock {
            $0.failHistory = false
            $0.recent.insert(assistant("msg_3", "New parent reply"), at: 0)
        }

        await workspace.synchronize(chat: parent)
        #expect(parent.error == nil && parent.rows.last?.id == "msg_3")
        #expect(workspace.thread?.id == child.id)
    }

    @Test func returningFromATaskVisitDoesNotSpliceOutMissedLiveDeltas() async throws {
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_1", "title": "Worker",
                                        "location": ["directory": "/fixture/alpha"]])
        let (workspace, original, profile) = try await readyWorkspace(.init(
            active: ["ses_1": ["status": "running"]], child: child.raw))
        defer { workspace.deactivate(); cleanUp(profile) }
        func text(_ kind: String, _ field: String? = nil, _ words: String = "") -> OCValue {
            var data: OCValue = ["sessionID": "ses_1", "assistantMessageID": "msg_3", "ordinal": 0]
            if let field { data[field] = .string(words) }
            return ["type": .string("session.text." + kind), "data": data]
        }

        FixtureProtocol.state.withLock {
            $0.recent = [assistant("msg_3", "Hello "), assistant("msg_2", "Ready"), user("msg_1", "Hello")]
        }
        workspace.acceptEvent(text("started"))
        workspace.acceptEvent(text("delta", "delta", "Hello "))
        try await eventually { original.rows.last?.id == "msg_3" && original.rows.last?.parts.last?.text == "Hello " }

        let item = OCTaskRecord(session: child, channel: original.session, status: .idle, decision: nil)
        workspace.openTask(item, fromBoard: true)
        #expect(workspace.thread?.id == child.id)

        // The conversation behind the task keeps its own words.
        workspace.acceptEvent(text("delta", "delta", "beautiful "))
        FixtureProtocol.state.withLock {
            $0.recent = [assistant("msg_3", "Hello beautiful world!"), assistant("msg_2", "Ready"), user("msg_1", "Hello")]
        }
        workspace.closeTask()
        #expect(workspace.thread === original)

        // The next delta after returning must never splice across the missed words.
        workspace.acceptEvent(text("delta", "delta", "world!"))
        #expect(original.rows.last?.parts.last?.text != "Hello world!")
        try await eventually { original.rows.last?.parts.last?.text == "Hello beautiful world!" }
    }

    @Test func twoTextsInOneMessageStreamAtTheirOwnOrdinals() async throws {
        let (workspace, thread, profile) = try await readyWorkspace(.init(active: ["ses_1": ["status": "running"]]))
        defer { workspace.deactivate(); cleanUp(profile) }
        func text(_ kind: String, ordinal: OCValue, _ field: String? = nil, _ words: String = "") -> OCValue {
            var data: OCValue = ["sessionID": "ses_1", "assistantMessageID": "msg_3", "ordinal": ordinal]
            if let field { data[field] = .string(words) }
            return ["type": .string("session.text." + kind), "data": data]
        }
        let multiPart: OCValue = ["id": "msg_3", "type": "assistant", "content": [
            ["type": "text", "text": "First"],
            ["type": "tool", "id": "call_1", "name": "read", "state": ["status": "completed"]],
            ["type": "text", "text": "Second"],
        ]]
        FixtureProtocol.state.withLock { $0.recent = [multiPart, assistant("msg_2", "Ready"), user("msg_1", "Hello")] }

        workspace.acceptEvent(text("started", ordinal: 0))
        workspace.acceptEvent(text("delta", ordinal: 0, "delta", "First"))
        workspace.acceptEvent(text("ended", ordinal: 0, "text", "First done"))
        workspace.acceptEvent(text("started", ordinal: 1))
        workspace.acceptEvent(text("delta", ordinal: 1, "delta", "Second"))
        try await eventually { thread.rows.last?.id == "msg_3" }
        try await Task.sleep(for: .milliseconds(400))
        let reads = FixtureProtocol.state.withLock { $0.historyReads }

        workspace.acceptEvent(text("delta", ordinal: 1, "delta", " part"))
        #expect(thread.rows.last?.parts.count == 3)
        #expect(thread.rows.last?.parts[0].text == "First done")
        #expect(thread.rows.last?.parts[1].type == "tool")
        #expect(thread.rows.last?.parts[2].text == "Second part")
        try await Task.sleep(for: .milliseconds(400))
        #expect(FixtureProtocol.state.withLock { $0.historyReads } == reads)
    }

    @Test func textBegunBeforeConnectingAndAfterSuspendFallsBackToHistory() async throws {
        let (workspace, thread, profile) = try await readyWorkspace(.init(
            active: ["ses_1": ["status": "running"]],
            recent: [assistant("msg_3", "Already "), user("msg_1", "Hello")]))
        defer { workspace.deactivate(); cleanUp(profile) }
        func text(_ messageID: String, _ kind: String, _ field: String? = nil, _ words: String = "") -> OCValue {
            var data: OCValue = ["sessionID": "ses_1", "assistantMessageID": .string(messageID), "ordinal": 0]
            if let field { data[field] = .string(words) }
            return ["type": .string("session.text." + kind), "data": data]
        }

        // No session.text.started was received for msg_3, so a delta reads history instead of overwriting.
        FixtureProtocol.state.withLock { $0.recent = [assistant("msg_3", "Already running"), user("msg_1", "Hello")] }
        workspace.acceptEvent(text("msg_3", "delta", "delta", "running"))
        try await eventually { thread.rows.last?.parts.last?.text == "Already running" }

        // Suspending clears in-flight delta tracking so missed words are recovered from history.
        FixtureProtocol.state.withLock {
            $0.recent = [assistant("msg_4", "Start "), assistant("msg_3", "Already running"), user("msg_1", "Hello")]
        }
        workspace.acceptEvent(text("msg_4", "started"))
        workspace.acceptEvent(text("msg_4", "delta", "delta", "Start "))
        try await eventually { thread.rows.last?.id == "msg_4" }

        workspace.suspend()
        FixtureProtocol.state.withLock {
            $0.recent = [assistant("msg_4", "Start middle end"), assistant("msg_3", "Already running"), user("msg_1", "Hello")]
        }
        workspace.acceptEvent(text("msg_4", "delta", "delta", "end"))
        #expect(thread.rows.last?.parts.last?.text == "Start ")
        try await eventually { thread.rows.last?.parts.last?.text == "Start middle end" }
    }

    @Test func recentRowsReachesBackToReadableMessagesAndDeletionClearsCache() async throws {
        let tool: OCValue = ["type": "tool", "id": "call", "name": "read", "state": ["status": "completed"]]
        let messages = try [OCMessage(raw: assistant("msg_old", "Earlier")), OCMessage(raw: assistant("msg_reply", "Readable"))]
            + (0..<70).map { try OCMessage(raw: ["id": .string("msg_\($0)"), "type": "assistant", "content": [tool]]) }
        let kept = OCWorkspace.recentRows(messages)
        #expect(kept == messages)
        #expect(OCWorkspace.recentRows([]).isEmpty)

        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_1", "location": ["directory": "/fixture/alpha"]])
        let (workspace, original, profile) = try await readyWorkspace(.init(child: child.raw))
        defer { workspace.deactivate(); cleanUp(profile) }
        workspace.select(child)
        workspace.acceptEvent(["type": "session.deleted", "data": ["sessionID": "ses_1"]])
        workspace.select(original.session)
        #expect(workspace.thread?.rows.isEmpty == true && workspace.thread?.loaded == false)
    }
}

private func user(_ id: String, _ text: String) -> OCValue { ["id": .string(id), "type": "user", "text": .string(text)] }
private func assistant(_ id: String, _ text: String) -> OCValue { ["id": .string(id), "type": "assistant", "content": [["type": "text", "text": .string(text)]]] }

private final class FixtureProtocol: URLProtocol {
    struct State: Sendable {
        var timeOutHistory = false, timeOutActivity = false, timeOutRootList = false
        var offline = false, holdList = false, olderReads = 0
        var streamReads = 0, listReads = 0, historyReads = 0, writes = 0, childReads = 0
        var active: [String: OCValue] = [:], recent: [OCValue] = [assistant("msg_2", "Ready"), user("msg_1", "Hello")]
        var older: [OCValue] = [], olderCursor: String?
        var permissions: [OCValue] = [], forms: [OCValue] = [], globalForms: [OCValue] = []
        var additionalRoots: [OCValue] = [], child: OCValue = .null
        var holdCreate = false, holdPatch = false, streamUnavailable = false, keepEventStreamOpen = false
        var loseCreateReply = false, loseContinueReply = false
        var creates: [OCValue] = [], createdSessions: [String: OCValue] = [:], folderWrites: [String] = []
        var failRepositoryCopies = false, repositoryConfig: Data?
        var repositoryCopyFolder: String?
        var continues: [String] = [], continuedMessage: OCValue = .null, continueInbox: [OCValue] = []
        var promptInbox: [OCValue] = [], promptPosts: [String] = []
        var holdInterrupt = false, interruptResumes: [String?] = []
        var failActivity = false, failHistory = false, failTaskDirectory = false, failRoots = false
        var failNextChildReads = 0, holdChildren = false, listChildren = false, childListReads = 0
        var artifactDeleted = false
        /// Nil while the list of passwords can't be read.
        var secrets: [OCValue]?
        var info: OCValue = .null
        var pairingToken = "fixture", redemptions = 0, infoReads = 0, infoStatus = 200
        var holdPath: String?
        var heldPairing: HeldResponse?
        var holdStream = false, listTimeouts: [TimeInterval] = []
        var seen: [String] = []
        var delayedSessionParent: String?
        /// Stands in for ses_1 where a test changes it.
        var root: OCValue?
        /// An empty server's directory list.
        var emptyRoots = false
    }
    static let state = Mutex(State())
    // A URLProtocol delivers its response once, after the test releases the gate.
    struct HeldResponse: @unchecked Sendable {
        let source: FixtureProtocol
        let result: Result<OCValue, URLError>
        let url: URL

        func release() { source.respond(result, at: url) }
    }

    struct EventStream: @unchecked Sendable {
        let source: FixtureProtocol

        func send(_ frame: String) {
            source.client?.urlProtocol(source, didLoad: Data(frame.utf8))
        }

        func close() { source.client?.urlProtocolDidFinishLoading(source) }
    }

    static let eventStream = Mutex<EventStream?>(nil)
    static let heldList = Mutex<HeldResponse?>(nil)
    static let heldChildren = Mutex<HeldResponse?>(nil)
    static let heldSession = Mutex<HeldResponse?>(nil)
    static let heldCreate = Mutex<HeldResponse?>(nil)
    static let heldInterrupt = Mutex<HeldResponse?>(nil)
    static let heldPatch = Mutex<HeldResponse?>(nil)

    static func releasePairing() {
        // A late request must pass through even if waiting for it timed out.
        let response = state.withLock { state in
            state.holdPath = nil
            defer { state.heldPairing = nil }
            return state.heldPairing
        }
        response?.release()
    }

    static func release(_ held: borrowing Mutex<HeldResponse?>) {
        let response = held.withLock { current in
            let response = current
            current = nil
            return response
        }
        response?.release()
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {
        Self.eventStream.withLock { stream in
            if stream?.source === self { stream = nil }
        }
    }

    override func startLoading() {
        let authorization = request.value(forHTTPHeaderField: "Authorization")
        guard let url = request.url, let method = request.httpMethod,
              url.host == "fixture.invalid" || (url.host == "127.0.0.1" && url.port == 54321),
              (authorization == nil) == url.path.hasPrefix("/auth/connect/") else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        let query = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        if method == "GET", url.path == "/api/event",
           Self.state.withLock({ $0.keepEventStreamOpen }) {
            openEventStream(at: url)
            return
        }
        if method == "GET", url.path == "/api/event", Self.state.withLock({ $0.holdStream }) {
            Self.state.withLock { $0.streamReads += 1 }
            return
        }
        if method == "GET", url.path == "/api/fs/read/opencode.jsonc",
           let config = Self.state.withLock({ $0.offline ? nil : $0.repositoryConfig }) {
            respond(config, at: url, status: 200)
            return
        }
        let timeout = request.timeoutInterval
        var status = 200
        var holdInterrupt = false
        let result: Result<OCValue, URLError> = Self.state.withLock { s in
            if s.offline { return .failure(URLError(.networkConnectionLost)) }
            switch (method, url.path) {
            case ("GET", "/auth/connect/once"), ("GET", "/auth/connect/next"):
                s.redemptions += 1
                return .success(["token": .string(s.pairingToken)])
            case ("GET", "/api/info"):
                s.infoReads += 1
                if url.host == "127.0.0.1" {
                    let expected = "Basic " + Data("opencode:\(s.pairingToken)".utf8).base64EncodedString()
                    guard authorization == expected else { return .failure(URLError(.badURL)) }
                }
                status = s.infoStatus
                return .success(s.info)
            case ("GET", "/api/location"): return .success(["directory": "/fixture/home"])
            case ("GET", "/api/fs/list") where query["path"] == "Artifacts":
                return .success(["data": s.artifactDeleted ? [] : [["type": "file", "path": "Artifacts/Plan.md"]]])
            case ("GET", "/api/session/active"):
                if s.timeOutActivity { return .failure(URLError(.timedOut)) }
                if s.failActivity { status = 503; return .success(.null) }
                return .success(["data": .object(s.active)])
            case ("GET", "/api/session"):
                let rootsOnly = query["parentID"] == "null"
                if rootsOnly || query["archived"] == "true" {
                    s.listReads += 1
                    s.listTimeouts.append(timeout)
                }
                if query["archived"] == "true" {
                    let children = query["parentID"] == nil && s.child["time"]["archived"] != .null ? [s.child] : []
                    return .success(["data": .array(children)])
                }
                let root = s.root ?? ["id": "ses_1", "title": "Release check", "location": ["directory": "/fixture/home/Projects/alpha"]]
                if rootsOnly {
                    if s.timeOutRootList { return .failure(URLError(.timedOut)) }
                    if s.failRoots { status = 503; return .success(.null) }
                    if s.emptyRoots { return .success(["data": []]) }
                    return .success(["data": .array([root] + s.additionalRoots)])
                }
                if query["parentID"] == nil, query["archived"] == "false" {
                    if s.failTaskDirectory { status = 503; return .success(.null) }
                    let children = s.child != .null && s.child["time"]["archived"] == .null ? [s.child] : []
                    return .success(["data": .array([root] + s.additionalRoots + children)])
                }
                if let parent = query["parentID"] {
                    s.childListReads += 1
                    if s.listChildren, s.child["parentID"].string == parent { return .success(["data": .array([s.child])]) }
                }
                return .success(["data": []])
            case ("GET", "/api/session/ses_1") where s.root != nil:
                return .success(["data": s.root ?? .null])
            case ("POST", "/api/session"):
                guard let body = readBody(), let id = body["id"].string else { return .failure(URLError(.cannotDecodeContentData)) }
                s.creates.append(body)
                let admitted = s.createdSessions[id] ?? body
                s.createdSessions[id] = admitted
                if s.loseCreateReply {
                    s.loseCreateReply = false
                    return .failure(URLError(.timedOut))
                }
                return .success(["data": admitted])
            case ("GET", "/api/config") where s.failRepositoryCopies || s.repositoryConfig != nil:
                return .success([])
            case ("GET", "/api/fs/read/opencode.jsonc"), ("GET", "/api/fs/read/opencode.json"):
                status = 404
                return .success(.null)
            case ("GET", "/api/shell") where s.failRepositoryCopies:
                status = 503
                return .success(.null)
            case ("GET", "/api/shell") where s.repositoryCopyFolder != nil:
                return .success(["data": []])
            case ("POST", "/api/shell") where s.repositoryCopyFolder != nil:
                guard let folder = s.repositoryCopyFolder,
                      readBody()?["command"].string == OCProjectRepositories.checkCommand([folder]) else {
                    return .failure(URLError(.unsupportedURL))
                }
                return .success(["data": ["id": "sh_check", "status": "exited", "exit": 0]])
            case ("GET", "/api/shell/sh_check/output"):
                guard let folder = s.repositoryCopyFolder else { return .failure(URLError(.unsupportedURL)) }
                return .success(["data": ["output": .string("0 \(folder)\n")]])
            case ("DELETE", "/api/shell/sh_check"):
                return .success([:])
            case ("POST", "/api/experimental/fs/write"):
                guard let path = query["path"] else { return .failure(URLError(.badURL)) }
                if path == "opencode.jsonc", s.failRepositoryCopies {
                    guard let bytes = requestBody() else { return .failure(URLError(.cannotDecodeContentData)) }
                    s.repositoryConfig = bytes
                }
                s.folderWrites.append(path)
                return .success(["data": ["path": .string(path)]])
            case ("GET", "/api/session/ses_child"):
                s.childReads += 1
                if s.failNextChildReads > 0 {
                    s.failNextChildReads -= 1
                    status = 503
                    return .success(.null)
                }
                if s.child == .null { status = 404; return .success(.null) }
                return .success(["data": s.child])
            case ("GET", "/api/session/ses_sibling"):
                return .success(["data": ["id": "ses_sibling", "parentID": "ses_1", "title": "Independent"]])
            case ("POST", "/api/session/ses_child/prompt"):
                guard let body = readBody(), let id = body["id"].string, let text = body["text"].string else {
                    return .failure(URLError(.cannotDecodeContentData))
                }
                s.continues.append(id)
                if s.loseContinueReply {
                    s.loseContinueReply = false
                    return .failure(URLError(.timedOut))
                }
                return .success(["data": ["id": .string(id), "sessionID": "ses_child", "type": "user",
                                          "payload": ["text": .string(text)]]])
            case ("POST", "/api/session/ses_1/prompt"):
                guard let body = readBody(), let id = body["id"].string, let text = body["text"].string else {
                    return .failure(URLError(.cannotDecodeContentData))
                }
                let receipt: OCValue = ["id": .string(id), "sessionID": "ses_1", "type": "user",
                                        "payload": ["text": .string(text), "metadata": body["metadata"]]]
                s.promptPosts.append(id)
                s.promptInbox.append(receipt)
                return .success(["data": receipt])
            case ("POST", "/api/session/ses_child/permission/per_fixture/reply"):
                guard readBody()?["decision"] == "once" else { return .failure(URLError(.cannotDecodeContentData)) }
                return .success([:])
            case ("GET", "/api/session/ses_child/inbox"):
                return .success(["data": .array(s.continueInbox)])
            case ("GET", "/api/session/ses_child/permission"), ("GET", "/api/session/ses_child/form"),
                 ("GET", "/api/session/ses_child/message"):
                return .success(["data": []])
            case ("GET", let path) where path.hasPrefix("/api/session/ses_child/message/"):
                if s.continuedMessage["id"].string == url.lastPathComponent { return .success(["data": s.continuedMessage]) }
                status = 404
                return .success(.null)
            case ("GET", "/api/session/ses_delayed"):
                var delayed: OCValue = ["id": "ses_delayed", "title": "Explicit target", "location": ["directory": "/fixture/home/Projects/beta"]]
                if let parent = s.delayedSessionParent { delayed["parentID"] = .string(parent) }
                return .success(["data": delayed])
            case ("GET", "/api/event"):
                s.streamReads += 1
                if s.streamUnavailable {
                    status = 503
                    return .success(.null)
                }
                return .failure(URLError(.networkConnectionLost))
            case ("POST", "/api/rpc/unbound.secret/pending"):
                guard let secrets = s.secrets else { status = 503; return .success(.null) }
                return .success(["output": ["items": .array(secrets)]])
            case ("POST", "/api/rpc/unbound.onscreen/seen"):
                s.seen.append((readBody()?["input"]["ask"].string ?? "") + "@" + (query["location[directory]"] ?? ""))
                return .success(["output": ["ok": true]])
            case ("PATCH", _):
                s.writes += 1
                if let body = readBody() {
                    if url.path == "/api/session/ses_1", s.root != nil { s.root?["metadata"] = body["metadata"] }
                    if url.path == "/api/session/ses_child" {
                        if body["archived"] == false { s.child["time"]["archived"] = .null }
                        if body["metadata"] != .null { s.child["metadata"] = body["metadata"] }
                    }
                }
                return .success([:])
            case ("POST", "/api/session/ses_child/view"):
                status = 204
                return .success(.null)
            case ("GET", "/api/session/ses_1/message"):
                s.historyReads += 1
                if s.timeOutHistory { return .failure(URLError(.timedOut)) }
                if s.failHistory { status = 503; return .success(.null) }
                if let cursor = query["cursor"] {
                    s.olderReads += 1
                    return cursor == s.olderCursor ? .success(["data": .array(s.older), "cursor": [:]]) : .failure(URLError(.badURL))
                }
                return .success(["data": .array(s.recent), "cursor": s.olderCursor.map { OCValue.object(["next": .string($0)]) } ?? [:]])
            case ("GET", "/api/session/ses_1/inbox"): return .success(["data": .array(s.promptInbox)])
            case ("GET", "/api/session/ses_1/permission"): return .success(["data": .array(s.permissions)])
            case ("GET", "/api/session/ses_1/form"): return .success(["data": .array(s.forms)])
            case ("GET", "/api/form"):
                return .success(["data": .array(s.globalForms)])
            case ("GET", "/api/session/ses_other/permission"), ("GET", "/api/session/ses_other/form"):
                return .success(["data": []])
            case ("POST", "/api/session/ses_1/view"):
                status = 204
                return .success(.null)
            case ("POST", "/api/session/ses_1/interrupt"):
                s.interruptResumes.append(query["resume"])
                if s.holdInterrupt {
                    s.holdInterrupt = false
                    holdInterrupt = true
                    return .failure(URLError(.cannotConnectToHost))
                }
                s.active = [:]; s.recent = [assistant("msg_2", "Still running checks"), user("msg_1", "Start")]
                return .success(["interrupted": true])
            default: return .failure(URLError(.unsupportedURL))
            }
        }
        let held = Self.state.withLock { state in
            guard state.holdPath == url.path else { return false }
            state.heldPairing = HeldResponse(source: self, result: result, url: url)
            return true
        }
        if held { return }
        if method == "GET", url.path == "/api/session", query["parentID"] == "null",
           Self.state.withLock({ $0.holdList }) {
            Self.heldList.withLock { $0 = HeldResponse(source: self, result: result, url: url) }
            return
        }
        if method == "GET", url.path == "/api/session", query["parentID"] == "ses_1",
           Self.state.withLock({ $0.holdChildren }) {
            Self.heldChildren.withLock { $0 = HeldResponse(source: self, result: result, url: url) }
            return
        }
        if method == "GET", url.path == "/api/session/ses_delayed" {
            Self.heldSession.withLock { $0 = HeldResponse(source: self, result: result, url: url) }
            return
        }
        if method == "POST", url.path == "/api/session", Self.state.withLock({ $0.holdCreate }) {
            Self.heldCreate.withLock { $0 = HeldResponse(source: self, result: result, url: url) }
            return
        }
        if holdInterrupt {
            Self.heldInterrupt.withLock { $0 = HeldResponse(source: self, result: result, url: url) }
            return
        }
        if method == "PATCH", Self.state.withLock({ $0.holdPatch }) {
            Self.heldPatch.withLock { $0 = HeldResponse(source: self, result: result, url: url) }
            return
        }
        respond(result, at: url, status: status)
    }

    private func openEventStream(at url: URL) {
        guard request.value(forHTTPHeaderField: "Accept") == "text/event-stream",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "text/event-stream"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        Self.state.withLock { $0.streamReads += 1 }
        let stream = EventStream(source: self)
        Self.eventStream.withLock { $0 = stream }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        stream.send(#"data: {"id":"evt_fixture","type":"server.connected","data":{"stream":"fixture"}}"# + "\n\n")
    }

    private func readBody() -> OCValue? {
        requestBody().flatMap { try? JSONDecoder().decode(OCValue.self, from: $0) }
    }

    private func requestBody() -> Data? {
        if let bytes = request.httpBody { return bytes }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        return bytes
    }

    private func respond(_ result: Result<OCValue, URLError>, at url: URL, status: Int = 200) {
        switch result {
        case .failure(let error): client?.urlProtocol(self, didFailWithError: error)
        case .success(let payload):
            guard let data = try? JSONEncoder().encode(payload) else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotDecodeContentData)); return
            }
            respond(data, at: url, status: status)
        }
    }

    private func respond(_ data: Data, at url: URL, status: Int) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
    }
}
