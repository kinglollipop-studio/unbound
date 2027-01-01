import Foundation
import Testing
@testable import OpenCodeKit

@Suite("Starting a task from a conversation")
@MainActor
struct OCTaskStartsTests {
    private final class Count { var value = 0 }

    private func start(_ id: String = "ses_child", at seconds: Double = 2_000) -> OCTaskStarts.Start {
        .init(id: id, parentID: "ses_root", title: "Compare the photos", at: Date(timeIntervalSince1970: seconds), replyID: "msg_offer")
    }

    private func message(_ id: String, at created: Double, _ more: OCValue = .object([:])) throws -> OCMessage {
        var raw: OCValue = ["id": .string(id), "type": "user", "text": "Hello",
                            "time": ["created": .number(Decimal(created * 1_000))]]
        for (key, value) in more.object { raw[key] = value }
        return try OCMessage(raw: raw)
    }

    private func child(_ id: String = "ses_child", at created: Double = 2_000, mark: String? = "ses_child",
                       outcome: String? = nil, idle: Double? = nil, archived: Bool = false) throws -> OCSession {
        var raw: OCValue = ["id": .string(id), "parentID": "ses_root", "title": "Compare the photos",
                            "time": ["created": .number(Decimal(created * 1_000))]]
        if let mark { raw["metadata"] = ["unbound.ownerStart": .string(mark)] }
        if let outcome { raw["outcome"] = .string(outcome) }
        if let idle { raw["time"]["idle"] = .number(Decimal(idle * 1_000)) }
        if archived { raw["time"]["archived"] = 1 }
        return try OCSession(raw: raw)
    }

    private let fromChild: OCValue = ["metadata": ["unbound.from": ["kind": "agent", "sessionID": "ses_child", "name": "Compare the photos"]]]
    private let finished: OCValue = ["type": "synthetic", "metadata": ["source": "subagent", "childID": "ses_child", "state": "completed"]]

    @Test("The task is there before OpenCode answers")
    func showsAtOnce() async {
        let starts = OCTaskStarts()
        let seen = Count()
        let started = await starts.run(start()) { seen.value = starts.shown(in: "ses_root", children: []).count }
        #expect(started)
        #expect(seen.value == 1)
        #expect(starts.offered(by: "msg_offer"))
        #expect(starts.shown(in: "ses_other", children: []).isEmpty)
    }

    @Test("A failed start says why and can be tried again")
    func triesAgain() async {
        let starts = OCTaskStarts()
        let tries = Count()
        let first = await starts.run(start()) {
            tries.value += 1
            if tries.value == 1 { throw OCError("The server is restarting.") }
        }
        #expect(!first)
        #expect(starts.all.first?.problem?.isEmpty == false)
        let second = await starts.retry("ses_child")
        #expect(second)
        #expect(tries.value == 2)
        #expect(starts.all.count == 1)
        #expect(starts.all.first?.problem == nil)
        starts.forget("ses_child")
        #expect(starts.all.isEmpty)
    }

    @Test("A failed start keeps the server's typed error for the task draft")
    func keepsTypedFailure() async {
        let starts = OCTaskStarts()
        let tries = Count()
        let first = await starts.run(start()) {
            tries.value += 1
            if tries.value == 1 { throw OCError("OpenCode refused this task.", status: 422) }
        }
        #expect(!first)
        let firstFailure: any Error? = starts.failure(for: "ses_child")
        #expect((firstFailure as? OCError)?.status == 422)
        let second = await starts.retry("ses_child")
        #expect(second && starts.failure(for: "ses_child") == nil)
    }

    @Test("A task that was deleted later doesn’t come back")
    func forgetsDeleted() async throws {
        let starts = OCTaskStarts()
        await starts.run(start()) {}
        let children = [try child()]
        starts.note(children)
        #expect(starts.shown(in: "ses_root", children: children).count == 1)
        #expect(starts.shown(in: "ses_root", children: []).isEmpty)
    }

    @Test("One row stands for the start, the task’s first message and its finished line")
    func oneRow() throws {
        let messages = try [message("before", at: 1_000), message("asked", at: 2_010, fromChild),
                            message("report", at: 2_020, finished), message("after", at: 2_030)]
        let tasks = OCStartedTasks(starts: [start()], children: [try child()], messages: messages, hasEarlier: false)
        #expect(tasks.rows[.after("before")]?.map(\.id) == ["ses_child"])
        #expect(tasks.folded == ["asked", "report"])
    }

    @Test("Later news from the task, and anyone else’s message, stays")
    func keepsNews() throws {
        let late = try [message("before", at: 1_000), message("news", at: 2_000 + 3_600, fromChild)]
        #expect(OCStartedTasks(starts: [start()], children: [], messages: late, hasEarlier: false).folded.isEmpty)
        let apart = try [message("before", at: 1_000), message("mine", at: 2_005), message("asked", at: 2_010, fromChild)]
        #expect(OCStartedTasks(starts: [start()], children: [], messages: apart, hasEarlier: false).folded.isEmpty)
    }

    @Test func finishedStartStaysUntilTheParentReplyLinksToIt() throws {
        let session = try child(outcome: "succeeded")
        let report = try message("report", at: 2_020, finished)
        let reply = try OCMessage(raw: ["id": "msg_reply", "type": "assistant",
                                        "content": [["type": "text", "text": "The photos are ready."]]])
        for rows in [[report], [report, reply]] {
            let index = OCTranscriptChildIndex(messages: rows, children: [session], parentID: "ses_root")
            let visible = OCConversationRows.visible(rows, links: index)
            let linked = index.linkedTasks(in: visible).contains(session.id)
            #expect(OCStartedTaskRow.showsStart(status: .done, connected: true, linked: linked) == (rows.count == 1))
        }
    }

    @Test("A question, or work handed back right away, stays in view")
    func keepsHandoffs() throws {
        func folded(_ session: OCSession, _ text: String = "Compare the photos.") throws -> Set<String> {
            var words = fromChild
            words["text"] = .string(text)
            let messages = try [message("before", at: 1_000), message("asked", at: 2_010, words)]
            return OCStartedTasks(starts: [start()], children: [session], messages: messages, hasEarlier: false).folded
        }
        #expect(try folded(child()) == ["asked"])
        #expect(try folded(child(outcome: "succeeded", idle: 5_000)) == ["asked"])
        #expect(try folded(child(outcome: "succeeded", idle: 2_015)).isEmpty)
        #expect(try folded(child(outcome: "failed", idle: 5_000)).isEmpty)
        #expect(try folded(child(), "Which photos should I use?").isEmpty)
    }

    @Test("A message still waiting its turn is judged like one that arrived")
    func queuedMessage() throws {
        let tasks = OCStartedTasks(starts: [start()], children: [], messages: [], hasEarlier: false)
        let sent = Date(timeIntervalSince1970: 2_010)
        #expect(tasks.echoes(["payload": fromChild], text: "Compare the photos.", sentAt: sent))
        #expect(!tasks.echoes(["payload": fromChild], text: "Which ones?", sentAt: sent))
        #expect(!tasks.echoes([:], text: "Hello", sentAt: sent))
    }

    @Test("After the app restarts the row is still there, but not for a helper of that task")
    func survivesRestart() throws {
        let messages = try [message("before", at: 1_000)]
        let tasks = OCStartedTasks(starts: [], children: [try child(), try child("ses_helper", mark: "ses_child"), try child("ses_model", mark: nil)],
                                   messages: messages, hasEarlier: false)
        #expect(tasks.rows[.after("before")]?.map(\.id) == ["ses_child"])
    }

    @Test("A task started right after a folded line keeps its place")
    func secondStart() throws {
        let messages = try [message("before", at: 1_000), message("asked", at: 2_010, fromChild)]
        let tasks = OCStartedTasks(starts: [start(), start("ses_second", at: 2_050)], children: [], messages: messages, hasEarlier: false)
        #expect(tasks.rows[.after("before")]?.map(\.id) == ["ses_child", "ses_second"])
    }

    @Test("It never says done or not running before it has begun")
    func liveState() throws {
        func state(_ session: OCSession?, active: Bool = false) -> OCTaskStatus? {
            let row = OCStartedTasks.Row(id: "ses_child", title: "Compare", session: session, start: start())
            return OCStartedTaskRow.status(row, active: active, hasDecision: false, work: OCTaskWork())
        }
        let created = try child(), done = try child(outcome: "succeeded")
        #expect(state(nil) == nil)
        #expect(state(created) == nil)
        #expect(state(created, active: true) == .working)
        #expect(state(done) == .done)
    }

    @Test("The working line has one set of dots")
    func workingWords() {
        #expect(OCActionWords("some_new_tool").working == "Working")
    }

    @Test("A failed check-in start does not retain its workspace")
    func failedCheckInStartReleasesWorkspace() async throws {
        let card = try #require(OCProactive.Suggestion([
            "id": "sug_fail",
            "projectDirectory": "/fixture",
            "channelID": "ses_root",
            "channelTitle": "Main",
            "title": "Compare the photos",
            "detail": "From todo",
            "evidence": "todowrite",
            "sourceKind": "todo_item",
            "actionPrompt": "Compare them",
            "childSessionID": "ses_child",
            "promptMessageID": "msg_prompt",
            "status": "open",
            "updatedAt": 1_700_000_000_000,
        ], fallbackDirectory: "/fixture"))
        let api = try failingAPI()
        defer { api.transport.retire() }
        weak var leaked: OCWorkspace?
        do {
            let workspace = OCWorkspace(api: api, profile: "fixture")
            workspace.isOnline = true
            leaked = workspace
            let started = await workspace.start(card)
            #expect(!started)
            #expect(workspace.starts.all.first?.problem != nil)
            workspace.deactivate()
        }
        #expect(leaked == nil)
    }

    @Test("A task started for another channel does not stick after it is deleted")
    func startedForAnotherChannelClearsWhenDeleted() async throws {
        let api = try failingAPI()
        defer { api.transport.retire() }
        let workspace = OCWorkspace(api: api, profile: "fixture")
        defer { workspace.deactivate() }
        let started = await workspace.start("ses_child", title: "Compare the photos", in: "ses_root") {}
        #expect(started)
        #expect(workspace.starts.shown(in: "ses_root", children: []).isEmpty)
        #expect(workspace.starts.shown(in: "ses_root", children: [try child()]).map(\.id) == ["ses_child"])
    }

    @Test("An archived owner-started task is hidden from its conversation")
    func hidesArchivedTask() async throws {
        let starts = OCTaskStarts()
        await starts.run(start()) {}
        let archived = try child(archived: true)
        #expect(starts.shown(in: "ses_root", children: [archived]).isEmpty)
        starts.note([archived])
        #expect(starts.shown(in: "ses_root", children: [archived]).isEmpty)
        let messages = try [message("before", at: 1_000)]
        let tasks = OCStartedTasks(starts: [start()], children: [archived], messages: messages, hasEarlier: false)
        #expect(tasks.rows.isEmpty)
    }

    @Test("Going offline waits for OpenCode instead of reverting to Starting")
    func offlineStateWaitsForOpenCode() throws {
        let created = try child()
        let done = try child(outcome: "succeeded")
        let activeRow = OCStartedTasks.Row(id: "ses_child", title: "Compare", session: created, start: start())
        let pendingRow = OCStartedTasks.Row(id: "ses_child", title: "Compare", session: nil, start: start())
        let doneRow = OCStartedTasks.Row(id: "ses_child", title: "Compare", session: done, start: start())
        #expect(OCStartedTaskRow.state(activeRow, status: nil, work: OCTaskWork(), connected: true) == "Starting…")
        #expect(OCStartedTaskRow.ringStatus(activeRow, status: nil, connected: true) == .working)
        #expect(OCStartedTaskRow.state(activeRow, status: nil, work: OCTaskWork(), connected: false) == "Waiting for OpenCode")
        #expect(OCStartedTaskRow.ringStatus(activeRow, status: nil, connected: false) == .idle)
        #expect(OCStartedTaskRow.state(pendingRow, status: nil, work: OCTaskWork(), connected: false) == "Starting…")
        #expect(OCStartedTaskRow.state(doneRow, status: .done, work: OCTaskWork(), connected: false) == "Done")
        #expect(OCStartedTaskRow.ringStatus(doneRow, status: .done, connected: false) == .done)
    }

    private func failingAPI() throws -> OCAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OCFailingStartsWire.self]
        return try OCAPI(baseURL: #require(URL(string: "https://starts-fail.invalid")), token: "fixture",
                         transport: URLSession(configuration: config))
    }
}

private final class OCFailingStartsWire: URLProtocol {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "starts-fail.invalid",
              let response = HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"message":"Unavailable"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
