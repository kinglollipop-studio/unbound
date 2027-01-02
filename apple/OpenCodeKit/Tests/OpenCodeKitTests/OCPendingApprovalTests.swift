import Foundation
import Network
import Synchronization
import Testing
@testable import OpenCodeKit

/// A loopback server that takes its time, like a real one that is busy or reloading.
private final class SlowServer: Sendable {
    struct Reply: Sendable {
        var status = 200
        var body: OCValue
        var delay: Double = 0
    }

    let port: NWEndpoint.Port
    private let listener: NWListener
    private let log: Log

    private final class Log: Sendable {
        let requests = Mutex<[String]>([])
    }

    /// "METHOD /path", in the order they came in.
    var requests: [String] { log.requests.withLock { $0 } }

    init(route: @escaping @Sendable (_ request: String, _ folder: String?) -> Reply) async throws {
        let log = Log()
        let running = try await OCLoopbackPorts.listen { listener in
            listener.newConnectionHandler = { conn in
                conn.start(queue: .global())
                Self.read(conn) { method, target in
                    let parts = URLComponents(string: target)
                    let request = method + " " + (parts?.path ?? target)
                    log.requests.withLock { $0.append(request) }
                    let reply = route(request, parts?.queryItems?.first { $0.name == "location[directory]" }?.value)
                    DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay) {
                        let body = (try? JSONEncoder().encode(reply.body)) ?? Data()
                        let head = "HTTP/1.1 \(reply.status) Fixture\r\nContent-Type: application/json\r\n"
                            + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                        conn.send(content: Data(head.utf8) + body, contentContext: .finalMessage, isComplete: true,
                                  completion: .contentProcessed { _ in conn.cancel() })
                    }
                }
            }
        }
        (port, listener, self.log) = (running.port, running.listener, log)
    }

    deinit { listener.cancel() }

    private static func read(_ conn: NWConnection, previous: Data = Data(),
                             received: @escaping @Sendable (String, String) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { bytes, _, complete, error in
            let data = previous + (bytes ?? Data())
            if let end = data.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: data[..<end.lowerBound], as: UTF8.self)
                let length = head.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
                if data.count - end.upperBound >= length {
                    let line = head.split(separator: " ", maxSplits: 2).map(String.init)
                    return received(line.first ?? "", line.count > 1 ? line[1] : "")
                }
            }
            if complete || error != nil { conn.cancel() } else { read(conn, previous: data, received: received) }
        }
    }
}

/// An approval has to be on screen and answerable about a second after the app opens, however slow the server is.
@Suite(.serialized) @MainActor
struct OCPendingApprovalTests {
    private nonisolated static let ask: OCValue = ["id": "per_ask", "sessionID": "ses_helper", "action": "shell",
                                       "resources": ["npm test"], "save": ["npm test *"]]

    private func session(_ id: String, parent: String? = nil, folder: String = "/channel") throws -> OCSession {
        var raw: OCValue = ["id": .string(id), "title": .string("Title of " + id), "projectID": "prj",
                            "location": ["directory": .string(folder)], "time": ["created": 1, "updated": 1]]
        if let parent { raw["parentID"] = .string(parent) }
        return try OCSession(raw: raw)
    }

    private func alert(_ data: OCValue, id: String = "per_ask", type: String = "permission") -> OCPushMessage {
        OCPushMessage(version: 1, type: type, id: id, sessionID: "ses_channel", directory: "/channel", time: .now, ids: [],
                      title: "Channel", body: "Needs permission", attention: true, data: data)
    }

    private func shellAlert(_ change: (inout OCValue) -> Void = { _ in }) -> OCPushMessage {
        var data: OCValue = ["requestID": "per_ask", "replySessionID": "ses_helper", "action": "shell",
                             "resources": ["npm test"], "save": ["npm test *"], "decisions": ["once", "always", "reject"]]
        change(&data)
        return alert(data)
    }

    private func open(_ server: SlowServer) throws -> (OCWorkspace, URLSession) {
        // The app's own limit for a request.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 40
        let transport = URLSession(configuration: configuration)
        let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:\(server.port.rawValue)")),
                            token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "pending-approval-\(UUID().uuidString)")
        workspace.select(try session("ses_channel"))
        return (workspace, transport)
    }

    private func close(_ workspace: OCWorkspace, _ transport: URLSession) {
        workspace.deactivate()
        transport.retire()
    }

    @discardableResult
    private func wait(_ limit: Duration, until done: () -> Bool) async throws -> Duration? {
        let start = ContinuousClock.now
        while !done() {
            guard ContinuousClock.now - start < limit else { return nil }
            try await Task.sleep(for: .milliseconds(10))
        }
        return ContinuousClock.now - start
    }

    private func allow(_ request: String = "per_ask", _ decision: OCPermissionDecision = .once) -> OCPermissionAnswer {
        OCPermissionAnswer(sessionID: "ses_helper", requestID: request, decision: decision, action: "shell",
                           patterns: ["npm test *"], subject: "npm test", place: "ses_channel", after: "msg_last")
    }

    // MARK: From the alert

    @Test(arguments: [10.0, 40.0])
    func anAlertShowsItsApprovalAndItsAnswerArrivesWhenTheServerNeeds(seconds: Double) async throws {
        let server = try await SlowServer { request, _ in
            if request == "GET /api/session/ses_helper/permission" { return .init(body: ["data": [Self.ask]], delay: seconds) }
            if request.hasPrefix("POST ") { return .init(body: .null, delay: seconds) }
            return .init(body: ["data": []], delay: seconds)
        }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        let approval = try #require(OCPendingApproval(shellAlert()))

        workspace.show([approval])
        #expect(try await wait(.seconds(1)) { !workspace.pendingApprovals(in: "ses_channel").isEmpty } != nil)
        let card = try #require(workspace.pendingApprovals(in: "ses_channel").first)
        #expect(card.state == .readable && card.raw["resources"] == ["npm test"] && card.raw["save"] == ["npm test *"])

        #expect(try await workspace.answer(allow()))
        #expect(workspace.pendingApprovals(in: "ses_channel").isEmpty)
        #expect(server.requests.filter { $0.hasPrefix("POST ") } == ["POST /api/session/ses_helper/permission/per_ask/reply"])
        // The alert can still be in Notification Center.
        workspace.show([approval])
        #expect(workspace.pendingApprovals(in: "ses_channel").isEmpty)
    }

    @Test(arguments: [false, true])
    func anAlertForARequestThatIsGoneDoesNotStayAnswerable(tapped: Bool) async throws {
        let server = try await SlowServer { _, _ in .init(body: ["data": []], delay: 0.3) }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.show([try #require(OCPendingApproval(shellAlert(), tapped: tapped))])
        #expect(workspace.pendingApprovals(in: "ses_channel").count == 1)
        #expect(try await wait(.seconds(5)) { workspace.pendingApprovals(in: "ses_channel").isEmpty } != nil)
        // Who tapped the alert reads why nothing is there. Anyone else didn't ask.
        #expect(workspace.permissionReceipts.map(\.outcome) == (tapped ? [.settled] : []))
    }

    @Test func anAnswerToARequestThatIsGoneSaysSo() async throws {
        let server = try await SlowServer { request, _ in
            if request.hasPrefix("POST ") {
                return .init(status: 404, body: ["_tag": "PermissionNotFoundError", "requestID": "per_ask", "message": "Gone"])
            }
            return .init(body: ["data": []], delay: 20)
        }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.show([try #require(OCPendingApproval(shellAlert()))])
        #expect(try await !workspace.answer(allow()))
        await workspace.permissionGrantTask?.value
        #expect(workspace.permissionReceipts.map(\.outcome) == [.settled])
        #expect(workspace.pendingApprovals(in: "ses_channel").isEmpty)
    }

    @Test func aMissingPageIsNotASettledRequest() async throws {
        let server = try await SlowServer { request, _ in
            request.hasPrefix("POST ") ? .init(status: 404, body: ["message": "No such page"]) : .init(body: ["data": [Self.ask]])
        }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.show([try #require(OCPendingApproval(shellAlert()))])
        await #expect(throws: OCError.self) { try await workspace.answer(allow()) }
        #expect(workspace.permissionReceipts.isEmpty)
        #expect(workspace.pendingApprovals(in: "ses_channel").count == 1)
    }

    @Test func aShortenedAlertWaitsForTheWholeRequest() async throws {
        let server = try await SlowServer { _, _ in
            var whole = Self.ask
            whole["resources"] = ["npm test", "rm -rf build"]
            return .init(body: ["data": [whole]], delay: 0.3)
        }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.show([try #require(OCPendingApproval(shellAlert { $0["truncated"] = true }))])
        #expect(workspace.pendingApprovals(in: "ses_channel").map(\.state) == [.partial])
        #expect(try await wait(.seconds(5)) { workspace.pendingApprovals(in: "ses_channel").first?.state == .confirmed } != nil)
        #expect(workspace.pendingApprovals(in: "ses_channel").first?.raw["resources"] == ["npm test", "rm -rf build"])
    }

    @Test func onlyAnAlertThatSaysEverythingCanBeAllowedAtOnce() throws {
        #expect(OCPendingApproval(shellAlert())?.state == .readable)
        #expect(OCPendingApproval(shellAlert { $0["truncated"] = true })?.state == .partial)
        #expect(OCPendingApproval(shellAlert { $0["resourceCount"] = 3 })?.state == .partial)
        #expect(OCPendingApproval(shellAlert { $0["resourceCount"] = 1 })?.state == .readable)
        // The server adds why it can't save this command, or which change an edit makes.
        #expect(OCPendingApproval(shellAlert { $0["save"] = .null })?.state == .partial)
        #expect(OCPendingApproval(shellAlert { $0["action"] = "edit" })?.state == .partial)
        #expect(OCPendingApproval(shellAlert { $0["action"] = "mail_send" })?.state == .partial)
        // Without these it can't be told what is asked, or by whom.
        #expect(OCPendingApproval(shellAlert { $0["action"] = .null }) == nil)
        #expect(OCPendingApproval(shellAlert { $0["requestID"] = "per_other" }) == nil)
        #expect(OCPendingApproval(shellAlert { $0["replySessionID"] = .null }) == nil)
        #expect(OCPendingApproval(alert(["formID": "per_ask", "replySessionID": "ses_helper", "kind": "question"], type: "form")) == nil)
    }

    @Test func anAnswerElsewhereClosesItAndItsAlertCannotBringItBack() async throws {
        let server = try await SlowServer { _, _ in .init(body: ["data": [Self.ask]], delay: 0.2) }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        let approval = try #require(OCPendingApproval(shellAlert()))
        workspace.show([approval])
        workspace.acceptEvent(["type": "server.connected"])
        #expect(workspace.pendingApprovals(in: "ses_channel").count == 1)
        workspace.acceptEvent(["type": "permission.replied", "data": ["sessionID": "ses_other", "requestID": "per_other"]])
        #expect(workspace.pendingApprovals(in: "ses_channel").count == 1)
        workspace.acceptEvent(["type": "permission.replied", "data": ["sessionID": "ses_helper", "requestID": "per_ask"]])
        #expect(workspace.pendingApprovals(in: "ses_channel").isEmpty)
        // A list that was read before the answer arrives after it.
        try await Task.sleep(for: .milliseconds(500))
        workspace.show([approval])
        #expect(workspace.pendingApprovals(in: "ses_channel").isEmpty)
    }

    @Test func anApprovalForAnotherChatIsInWhatNeedsYouBeforeTheListLoads() async throws {
        let server = try await SlowServer { _, _ in .init(body: ["data": []], delay: 30) }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        let channel = try session("ses_channel"), other = try session("ses_other")
        workspace.sessions = [channel, other]
        workspace.select(other)
        workspace.show([try #require(OCPendingApproval(shellAlert()))])
        #expect(!workspace.isOnline && workspace.pendingApprovals(in: "ses_other").isEmpty)
        let need = try #require(OCNeed.visible(in: workspace).first)
        #expect(need.channel.id == "ses_channel" && need.decision.requestID == "per_ask" && need.pending == .readable)
    }

    // MARK: Without an alert

    @Test func whatWasOpenBeforeLeavingShowsAgainAtOnce() async throws {
        let server = try await SlowServer { _, _ in .init(body: ["data": []], delay: 30) }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        let channel = try session("ses_channel"), helper = try session("ses_helper", parent: "ses_channel", folder: "/worktree")
        let decision = try #require(OCTaskDecision(sessionID: helper.id, kind: .permission, raw: Self.ask))
        let task = OCTaskRecord(session: helper, channel: channel, status: .needsYou, decision: decision)
        workspace.earlyTaskDecisions[decision.id] = .init(task: task, decisions: [decision], parents: [channel.id])
        workspace.enterBackground(requiresVoiceStopControl: false)
        workspace.enterForeground()
        #expect(workspace.pendingApprovals(in: "ses_channel").map(\.raw) == [Self.ask])
        #expect(workspace.pendingApprovals(in: "ses_channel").map(\.state) == [.readable])
    }

    @Test(arguments: [false, true])
    func aReaderOnlyChatAndTaskOriginKeepTheirApprovalsThroughABreak(disconnect: Bool) async throws {
        let server = try await SlowServer { _, _ in .init(body: ["data": []], delay: 30) }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        let channel = try session("ses_channel"), helper = try session("ses_helper", parent: "ses_channel", folder: "/worktree")
        let other = try session("ses_other"), reader = try session("ses_reader")
        workspace.sessions = [channel, helper, other, reader]

        workspace.select(reader)
        let readerChat = try #require(workspace.thread)
        workspace.keepReaderChat(readerChat, in: UUID())
        workspace.select(channel)
        let decision = try #require(OCTaskDecision(sessionID: helper.id, kind: .permission, raw: Self.ask))
        let task = OCTaskRecord(session: helper, channel: channel, status: .needsYou, decision: decision)
        workspace.openTask(task, fromBoard: true)
        let origin = try #require(workspace.taskVisit?.origin)
        let taskChat = try #require(workspace.thread)
        workspace.keepReaderChat(taskChat, visit: workspace.taskVisit, in: UUID())
        workspace.select(other)
        #expect(workspace.thread?.id == other.id && workspace.shownOrigin == nil)

        let readerAsk: OCValue = ["id": "per_reader", "sessionID": .string(reader.id), "action": "shell",
                                  "resources": ["npm test"], "save": ["npm test *"]]
        let upgradeRow: OCValue = ["id": "per_upgrade", "sessionID": .string(reader.id), "action": "shell",
                                   "resources": ["npm test", "rm -rf build"], "save": ["npm test *"]]
        readerChat.permissions = [readerAsk, upgradeRow]
        let upgradeRequest = OCPushRequest(conversationID: reader.id, sessionID: reader.id, requestID: "per_upgrade", kind: .permission)
        let partialRequest = OCPushRequest(conversationID: reader.id, sessionID: reader.id, requestID: "per_partial", kind: .permission)
        let partialAlert: OCValue = ["id": "per_partial", "sessionID": .string(reader.id), "action": "shell",
                                     "resources": ["npm test"], "save": ["npm test *"]]
        workspace.show([
            OCPendingApproval(request: upgradeRequest, raw: ["id": "per_upgrade", "sessionID": .string(reader.id),
                                                             "action": "shell", "resources": ["npm test"]], state: .partial),
            OCPendingApproval(request: partialRequest, raw: partialAlert, state: .partial)
        ])
        workspace.earlyTaskDecisions[decision.id] = .init(task: task, decisions: [decision], parents: [origin.id])

        if disconnect {
            workspace.markDisconnected()
        } else {
            workspace.enterBackground(requiresVoiceStopControl: false)
            workspace.enterForeground()
        }

        #expect(readerChat.permissions.isEmpty && workspace.earlyTaskDecisions.isEmpty)
        #expect(workspace.pendingApprovals.count == 4)
        let readerApprovals = workspace.pendingApprovals(in: reader.id)
        #expect(readerApprovals.count == 3)
        let keptReader = try #require(readerApprovals.first { $0.request.requestID == "per_reader" })
        #expect(keptReader.raw == readerAsk && keptReader.state == .readable)
        #expect(!workspace.isSettled(reader.id, "per_reader"))
        #expect(!workspace.permissionSlot(sessionID: reader.id, requestID: "per_reader").submission.isBusy)
        let upgraded = try #require(readerApprovals.first { $0.request.requestID == "per_upgrade" })
        #expect(upgraded.raw == upgradeRow && upgraded.state == .readable)
        let stillPartial = try #require(readerApprovals.first { $0.request.requestID == "per_partial" })
        #expect(stillPartial.raw == partialAlert && stillPartial.state == .partial)
        #expect(!workspace.isSettled(reader.id, "per_partial"))

        let keptTask = try #require(workspace.pendingApprovals(in: channel.id).first)
        #expect(workspace.pendingApprovals(in: channel.id).count == 1)
        #expect(keptTask.request.sessionID == helper.id && keptTask.request.requestID == "per_ask")
        #expect(keptTask.raw == Self.ask && keptTask.state == .readable)
        #expect(!workspace.isSettled(helper.id, "per_ask"))
    }

    @Test(arguments: [false, true])
    func aBreakLeavesSettledAndHiddenApprovalsUnchanged(disconnect: Bool) async throws {
        let server = try await SlowServer { _, _ in .init(body: ["data": []], delay: 30) }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        let channel = try session("ses_channel"), helper = try session("ses_helper", parent: "ses_channel", folder: "/worktree")
        let reader = try session("ses_reader")
        workspace.sessions = [channel, helper, reader]

        workspace.select(reader)
        let readerChat = try #require(workspace.thread)
        workspace.keepReaderChat(readerChat, in: UUID())
        let settledRow: OCValue = ["id": "per_settled", "sessionID": .string(reader.id), "action": "shell",
                                   "resources": ["npm test"], "save": ["npm test *"]]
        readerChat.permissions = [settledRow]
        workspace.settleApproval(reader.id, requestID: "per_settled")

        workspace.select(channel)
        let channelChat = try #require(workspace.thread)
        let hiddenRow: OCValue = ["id": "per_hidden", "sessionID": .string(channel.id), "action": "shell",
                                  "resources": ["npm test"], "save": ["npm test *"]]
        channelChat.permissions = [hiddenRow]
        let decision = try #require(OCTaskDecision(sessionID: helper.id, kind: .permission, raw: Self.ask))
        let task = OCTaskRecord(session: helper, channel: channel, status: .needsYou, decision: decision)
        workspace.openTask(task, fromBoard: true)
        #expect(workspace.shownOrigin == nil)

        if disconnect { workspace.markDisconnected() } else { workspace.enterBackground(requiresVoiceStopControl: false) }

        #expect(workspace.pendingApprovals.isEmpty)
        #expect(workspace.isSettled(reader.id, "per_settled"))
        #expect(!workspace.isSettled(channel.id, "per_hidden"))
        #expect(readerChat.permissions.isEmpty && channelChat.permissions.isEmpty)
    }

    /// Every answer takes a second. Before, a helper's request took six or more of them in a row.
    @Test(arguments: [false, true])
    func aKnownHelpersRequestTakesTwoAnswersAlsoWhenTheStreamOpensMeanwhile(connects: Bool) async throws {
        let folders = ["/worktree", "/earlier-1", "/earlier-2", "/earlier-3"]
        let server = try await SlowServer { request, folder in
            switch request {
            case "GET /api/debug/location":
                return .init(body: .array((["/channel"] + folders).map { ["directory": .string($0)] }), delay: 1)
            case "GET /api/permission/request":
                return .init(body: ["location": ["directory": .string(folder ?? "")],
                                    "data": folder == "/worktree" ? [Self.ask] : []], delay: 1)
            case "GET /api/form":
                return .init(body: ["location": ["directory": .string(folder ?? "")], "data": []], delay: 1)
            default: return .init(body: ["data": []], delay: 1)
            }
        }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.cancelVisibleDecisionScan()
        let channel = try session("ses_channel")
        let worker = try session("ses_worker", parent: channel.id, folder: "/earlier-1")
        let helper = try session("ses_helper", parent: worker.id, folder: "/worktree")
        let earlier = try (2...3).map { try session("ses_\($0)", parent: channel.id, folder: "/earlier-\($0)") }
        workspace.thread?.childSessions = [worker] + earlier
        workspace.taskDirectory = .init(sessions: [channel, worker, helper] + earlier, active: [])

        workspace.refreshVisibleWorkerDecisions()
        if connects {
            try await Task.sleep(for: .milliseconds(1_500))
            workspace.acceptEvent(["type": "server.connected"])
        }
        let left: Duration = connects ? .milliseconds(1_900) : .milliseconds(3_400)
        #expect(try await wait(left) { !workspace.answerableTaskDecisions(under: channel).isEmpty } != nil)
        #expect(workspace.answerableTaskDecisions(under: channel).map(\.decision.requestID) == ["per_ask"])
        #expect(!server.requests.contains { $0 == "GET /api/session/ses_helper" || $0 == "GET /api/session/ses_helper/permission" })
    }

    @Test func aTappedRequestAnsweredElsewhereSaysSoOnce() async throws {
        let server = try await SlowServer { _, _ in .init(body: ["data": []], delay: 0.3) }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.show([try #require(OCPendingApproval(shellAlert(), tapped: true))])
        workspace.acceptEvent(["type": "permission.replied", "data": ["sessionID": "ses_helper", "requestID": "per_ask"]])
        #expect(workspace.pendingApprovals(in: "ses_channel").isEmpty)
        try await Task.sleep(for: .milliseconds(800))
        #expect(workspace.permissionReceipts.map(\.outcome) == [.settled])
    }

    /// The alert can be tapped after somebody else already answered.
    @Test func aLateTapOnASettledRequestSaysSoOnce() async throws {
        let server = try await SlowServer { _, _ in .init(body: ["data": []]) }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.acceptEvent(["type": "permission.replied", "data": ["sessionID": "ses_helper", "requestID": "per_ask"]])
        let approval = try #require(OCPendingApproval(shellAlert(), tapped: true))
        workspace.show([approval])
        workspace.show([approval])
        #expect(workspace.pendingApprovals(in: "ses_channel").isEmpty)
        #expect(workspace.permissionReceipts.map(\.outcome) == [.settled])
    }

    /// Somebody answered while this device's own answer was on its way, and that one got lost.
    @Test func aLostAnswerToAClosedRequestStillSaysSo() async throws {
        let server = try await SlowServer { request, _ in
            request.hasPrefix("POST ") ? .init(status: 502, body: ["message": "Bad gateway"], delay: 1) : .init(body: ["data": []], delay: 20)
        }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.show([try #require(OCPendingApproval(shellAlert()))])
        let answer = Task { try await workspace.answer(allow()) }
        try await Task.sleep(for: .milliseconds(300))
        workspace.acceptEvent(["type": "permission.replied", "data": ["sessionID": "ses_helper", "requestID": "per_ask"]])
        await #expect(throws: (any Error).self) { try await answer.value }
        #expect(workspace.permissionNotice?.contains("npm test") == true)
    }
    /// A folder's list that was read before the answer can arrive after it.
    @Test func anOldListCannotBringBackASettledRequest() async throws {
        let server = try await SlowServer { request, folder in
            switch request {
            case "GET /api/debug/location": .init(body: [["directory": "/channel"], ["directory": "/worktree"]])
            case "GET /api/permission/request":
                .init(body: ["location": ["directory": .string(folder ?? "")], "data": folder == "/worktree" ? [Self.ask] : []], delay: 1)
            case "GET /api/form": .init(body: ["location": ["directory": .string(folder ?? "")], "data": []])
            default: .init(body: ["data": []])
            }
        }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.cancelVisibleDecisionScan()
        let channel = try session("ses_channel"), helper = try session("ses_helper", parent: "ses_channel", folder: "/worktree")
        workspace.thread?.childSessions = [helper]
        workspace.taskDirectory = .init(sessions: [channel, helper], active: [])
        workspace.show([try #require(OCPendingApproval(shellAlert()))])
        workspace.refreshVisibleWorkerDecisions()
        #expect(try await wait(.seconds(5)) { workspace.pendingApprovals(in: "ses_channel").isEmpty } != nil)
        #expect(try await wait(.seconds(6)) { workspace.visibleDecisionScan == nil } != nil)
        #expect(server.requests.contains("GET /api/permission/request"))
        #expect(workspace.answerableTaskDecisions(under: channel).isEmpty)
    }

    /// The tap comes from a chat this device hasn't listed yet, and the first read takes longer than the usual limit.
    @Test func aTapWaitsForAChatThatTheServerNeedsLongFor() async throws {
        let other = try session("ses_elsewhere").raw
        let server = try await SlowServer { request, _ in
            request == "GET /api/session/ses_elsewhere" ? .init(body: ["data": other], delay: 3) : .init(body: ["data": []])
        }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.reconnectTimeout = 1
        #expect(await workspace.openForDecision("ses_elsewhere"))
        #expect(workspace.activeID == "ses_elsewhere")
    }

    @Test func aTapForAChatThatIsGoneStopsAtOnce() async throws {
        let server = try await SlowServer { _, _ in
            .init(status: 404, body: ["_tag": "SessionNotFoundError", "sessionID": "ses_elsewhere", "message": "Gone"])
        }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        let start = ContinuousClock.now
        _ = await workspace.openForDecision("ses_elsewhere")
        #expect(workspace.activeID == "ses_channel" && ContinuousClock.now - start < .seconds(1))
    }

    // MARK: Afterwards

    @Test(arguments: [nil, Set(["psv_old"])])
    func undoTakesBackOnlyWhatThisAnswerSurelyAdded(known: Set<String>?) async throws {
        func saved(_ id: String) -> OCValue {
            ["id": .string(id), "projectID": "prj", "action": "shell", "resource": "npm test *", "time": ["created": 1, "updated": 1]]
        }
        let rows: OCValue = ["data": [saved("psv_old"), saved("psv_new")]]
        let helper = try session("ses_helper", parent: "ses_channel").raw
        let server = try await SlowServer { request, _ in
            switch request {
            case "GET /api/permission/saved": .init(body: rows)
            case "GET /api/session/ses_helper": .init(body: ["data": helper])
            default: .init(body: ["data": []])
            }
        }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        var answer = allow("per_ask", .always)
        answer.known = known
        #expect(try await workspace.answer(answer))
        await workspace.permissionGrantTask?.value
        let outcome = try #require(workspace.permissionReceipts.last?.outcome)
        if known == nil {
            // Somebody else can have saved either of them.
            #expect(outcome == .alreadySaved)
        } else if case .saved(_, let added) = outcome {
            #expect(added.map(\.id) == ["psv_new"])
        } else {
            Issue.record("Always allow can't be undone")
        }
    }

    // MARK: One state for a request, whoever changes it

    /// The alert's button sends the answer. Meanwhile the card can't send a second one.
    @Test func aCardFollowsTheAnswerFromItsAlert() async throws {
        let server = try await SlowServer { _, _ in .init(body: ["data": [Self.ask]]) }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.show([try #require(OCPendingApproval(shellAlert()))])
        let target = OCApprovalTarget(conversationID: "ses_channel", sessionID: "ses_helper", requestID: "per_ask",
                                      kind: .permission, directory: nil, origin: nil)
        func send(_ outcome: OCApprovalOutcome) -> OCAlertAnswer {
            OCAlertAnswer(id: UUID(), target: target, action: .allowOnce, outcome: Task {
                try? await Task.sleep(for: .milliseconds(300))
                return outcome
            })
        }
        let slot = workspace.permissionSlot(sessionID: "ses_helper", requestID: "per_ask")
        workspace.follow(send(.failed("The server didn’t answer.")))
        #expect(slot.submission.action == .once)
        let second = slot.submission.start(.always, operation: {}, onSuccess: {})
        #expect(second == nil)
        #expect(try await wait(.seconds(3)) { !slot.submission.isBusy } != nil)
        #expect(slot.submission.error == "The server didn’t answer.")
        #expect(workspace.pendingApprovals(in: "ses_channel").count == 1)

        workspace.follow(send(.allowedOnce))
        #expect(slot.submission.isBusy)
        #expect(try await wait(.seconds(3)) { workspace.pendingApprovals.isEmpty } != nil)
        #expect(slot.answered && workspace.permissionReceipts.isEmpty)
    }

    /// It can be tapped just as the server withdraws it. Only the server's own list can still allow it.
    @Test func anAlertThatWasWithdrawnCannotBeAllowedAtOnce() throws {
        #expect(OCPendingApproval(shellAlert(), tapped: true, cleared: true)?.state == .partial)
    }

    /// A route whose first answer to one path differs from the later ones.
    private final class Turns: Sendable {
        private let seen = Mutex<[String: Int]>([:])
        func next(_ key: String) -> Int { seen.withLock { $0[key, default: 0] += 1; return $0[key, default: 0] } }
        func count(_ key: String) -> Int { seen.withLock { $0[key, default: 0] } }
    }

    @Test(arguments: [true, false])
    func aListFromBeforeAChangeDoesNotConfirm(connects: Bool) async throws {
        let turns = Turns()
        let server = try await SlowServer { request, _ in
            guard request == "GET /api/session/ses_helper/permission" else { return .init(body: ["data": []]) }
            return turns.next(request) == 1 ? .init(body: ["data": [Self.ask]], delay: 0.6) : .init(body: ["data": []], delay: 2)
        }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.show([try #require(OCPendingApproval(shellAlert { $0["truncated"] = true }))])
        try await Task.sleep(for: .milliseconds(200))
        // A reply that names nothing can be about this request. A new connection says nothing about it.
        workspace.acceptEvent(connects ? ["type": "server.connected"] : ["type": "permission.replied", "data": [:]])
        try await Task.sleep(for: .seconds(1))
        #expect(workspace.pendingApprovals(in: "ses_channel").map(\.state) == [connects ? .readable : .partial])
        #expect(try await wait(.seconds(5)) { workspace.pendingApprovals(in: "ses_channel").isEmpty } != nil)
    }

    /// The read from before went to a connection that stopped working.
    @Test func comingBackChecksAgainWithoutWaitingForAnOlderCheck() async throws {
        let turns = Turns()
        let server = try await SlowServer { request, _ in
            guard request == "GET /api/session/ses_helper/permission" else { return .init(body: ["data": []]) }
            return .init(body: ["data": [Self.ask]], delay: turns.next(request) == 1 ? 20 : 0.1)
        }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.show([try #require(OCPendingApproval(shellAlert { $0["truncated"] = true }))])
        try await Task.sleep(for: .milliseconds(200))
        workspace.enterBackground(requiresVoiceStopControl: false)
        workspace.enterForeground()
        #expect(try await wait(.seconds(3)) { workspace.pendingApprovals(in: "ses_channel").first?.state == .confirmed } != nil)
    }

    @Test(arguments: ["session.archived", "session.deleted"], ["ses_helper", "ses_channel"])
    func anArchivedOrDeletedConversationTakesItsApprovalsAlong(event: String, id: String) async throws {
        let server = try await SlowServer { _, _ in .init(body: ["data": [Self.ask]], delay: 0.1) }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.show([try #require(OCPendingApproval(shellAlert()))])
        workspace.acceptEvent(["type": "server.connected"])
        #expect(try await wait(.seconds(3)) { workspace.pendingApprovals(in: "ses_channel").first?.state == .confirmed } != nil)
        workspace.acceptEvent(["type": .string(event), "data": ["sessionID": .string(id)]])
        #expect(workspace.pendingApprovals.isEmpty)
    }

    @Test func anAlertOfAnArchivedTaskShowsNoCard() async throws {
        let server = try await SlowServer { _, _ in .init(body: ["data": [Self.ask]]) }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        var helper = try session("ses_helper", parent: "ses_channel").raw
        helper["time"]["archived"] = 2
        workspace.sessions = [try session("ses_channel"), try OCSession(raw: helper)]
        workspace.show([try #require(OCPendingApproval(shellAlert()))])
        #expect(workspace.pendingApprovals.isEmpty)
    }

    @Test(arguments: [
        ["type": "session.moved", "data": ["sessionID": "ses_helper"]],
        ["type": "location.shutdown", "location": ["directory": "/worktree"], "data": [:]]
    ] as [OCValue])
    func aMovedTaskOrClosedFolderIsCheckedAgain(event: OCValue) async throws {
        let turns = Turns()
        let server = try await SlowServer { request, _ in
            guard request == "GET /api/session/ses_helper/permission" else { return .init(body: ["data": []]) }
            return turns.next(request) == 1 ? .init(body: ["data": [Self.ask]]) : .init(body: ["data": []], delay: 0.5)
        }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.show([try #require(OCPendingApproval(shellAlert()))])
        #expect(try await wait(.seconds(3)) { workspace.pendingApprovals(in: "ses_channel").first?.state == .confirmed } != nil)
        workspace.acceptEvent(event)
        #expect(workspace.pendingApprovals(in: "ses_channel").map(\.state) == [.readable])
        #expect(try await wait(.seconds(3)) { workspace.pendingApprovals.isEmpty } != nil)
    }

    /// Another device settled it while this one was connecting, so no event tells.
    @Test func theListAfterConnectingTakesBackWhatTheOneBeforeShowed() async throws {
        let turns = Turns()
        let server = try await SlowServer { request, folder in
            switch request {
            case "GET /api/debug/location": return .init(body: [["directory": "/channel"], ["directory": "/worktree"]])
            case "GET /api/permission/request":
                let first = folder == "/worktree" && turns.next(request) == 1
                return .init(body: ["location": ["directory": .string(folder ?? "")], "data": first ? [Self.ask] : []],
                             delay: folder == "/worktree" ? (first ? 1 : 2) : 0)
            case "GET /api/form": return .init(body: ["location": ["directory": .string(folder ?? "")], "data": []])
            default: return .init(body: ["data": []], delay: 30)
            }
        }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        workspace.cancelVisibleDecisionScan()
        let channel = try session("ses_channel"), helper = try session("ses_helper", parent: "ses_channel", folder: "/worktree")
        workspace.thread?.childSessions = [helper]
        workspace.taskDirectory = .init(sessions: [channel, helper], active: [])
        workspace.refreshVisibleWorkerDecisions()
        #expect(try await wait(.seconds(3)) { turns.count("GET /api/permission/request") == 1 } != nil)
        workspace.acceptEvent(["type": "server.connected"])
        #expect(try await wait(.seconds(3)) { !workspace.answerableTaskDecisions(under: channel).isEmpty } != nil)
        #expect(try await wait(.seconds(4)) { workspace.answerableTaskDecisions(under: channel).isEmpty } != nil)
    }

    /// The task's own page was open. Its alert leads to the channel it works for.
    @Test func anApprovalShowsInItsTaskAndInTheChatItsAlertOpens() async throws {
        let server = try await SlowServer { _, _ in .init(body: ["data": []], delay: 30) }
        let (workspace, transport) = try open(server)
        defer { close(workspace, transport) }
        let channel = try session("ses_channel"), helper = try session("ses_helper", parent: "ses_channel", folder: "/worktree")
        workspace.sessions = [channel, helper]
        workspace.select(helper)
        workspace.thread?.permissions = [Self.ask]
        workspace.enterBackground(requiresVoiceStopControl: false)
        workspace.enterForeground()
        #expect(workspace.pendingApprovals(in: "ses_helper").count == 1)
        #expect(workspace.pendingApprovals(in: "ses_channel").count == 1)
        workspace.show([try #require(OCPendingApproval(shellAlert(), tapped: true))])
        #expect(workspace.pendingApprovals(in: "ses_helper").count == 1)
        #expect(workspace.pendingApprovals(in: "ses_channel").count == 1)
        workspace.acceptEvent(["type": "permission.replied", "data": ["sessionID": "ses_helper", "requestID": "per_ask"]])
        #expect(workspace.permissionReceipts.map(\.place) == ["ses_channel"])
    }
}