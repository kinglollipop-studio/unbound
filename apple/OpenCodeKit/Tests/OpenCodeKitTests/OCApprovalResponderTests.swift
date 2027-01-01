import Foundation
import Synchronization
import Testing
import UserNotifications
@testable import OpenCodeKit

private final class ApprovalWire: URLProtocol {
    struct State: Sendable {
        var pending: [String: [OCValue]] = [:]
        var replyStatus: [String: Int] = [:]
        var removeOnReply = true
        var removeOnReplyFailure = false
        /// Reads that fail before the connection is up.
        var failingReads = 0
        var readStatus = 200
        var reads = 0
        var replies: [(path: String, decision: String?, message: String?)] = []
    }

    static let state = Mutex(State())

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "approval-fixture.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let method = request.httpMethod ?? "GET"
        let path = url.path
        let body = readBody()
        let result: (Int, Data)? = Self.state.withLock { state in
            let parts = path.split(separator: "/").map(String.init)
            if method == "GET", parts.count == 4, parts[0] == "api", parts[1] == "session", parts[3] == "permission" {
                let owner = parts[2]
                state.reads += 1
                if state.reads <= state.failingReads { return nil }
                guard state.readStatus == 200 else { return (state.readStatus, Data()) }
                return (200, Self.json(["data": .array(state.pending[owner] ?? [])]))
            }
            if method == "POST", parts.count == 6, parts[0] == "api", parts[1] == "session",
               parts[3] == "permission", parts[5] == "reply" {
                let owner = parts[2]
                let requestID = parts[4]
                let value = body.flatMap { try? JSONDecoder().decode(OCValue.self, from: $0) }
                state.replies.append((path, value?["decision"].string, value?["message"].string))
                if let status = state.replyStatus[requestID], status != 204 {
                    if state.removeOnReplyFailure {
                        state.pending[owner]?.removeAll { $0["id"].string == requestID }
                    }
                    return (status, Data())
                }
                if state.removeOnReply {
                    state.pending[owner]?.removeAll { $0["id"].string == requestID }
                }
                return (204, Data())
            }
            return (404, Data())
        }
        guard let result else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: result.0, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !result.1.isEmpty { client?.urlProtocol(self, didLoad: result.1) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func json(_ value: OCValue) -> Data {
        (try? JSONEncoder().encode(value)) ?? Data()
    }

    private func readBody() -> Data? {
        if let bytes = request.httpBody { return bytes }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}

private func approvalClient() throws -> (OCSessionClient, URLSession) {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ApprovalWire.self]
    let session = URLSession(configuration: config)
    let api = try OCAPI(baseURL: #require(URL(string: "https://approval-fixture.invalid")),
                        token: "fixture-token", transport: session)
    return (OCSessionClient(api: api), session)
}

private func permissionRow(_ id: String, owner: String, action: String = "bash",
                           resources: [String] = ["npm publish"], save: [String] = []) -> OCValue {
    ["id": .string(id), "sessionID": .string(owner), "action": .string(action),
     "resources": .array(resources.map(OCValue.string)), "save": .array(save.map(OCValue.string))]
}

private func target(_ owner: String, _ id: String, conversation: String? = nil) -> OCApprovalTarget {
    OCApprovalTarget(conversationID: conversation ?? owner, sessionID: owner, requestID: id,
                     kind: .permission, directory: "/work/app")
}

@Suite(.serialized)
struct ApprovalResponderTests {
@Test func alertActionAnswersTheExactRequestAndLeavesTheOtherWaiting() async throws {
    ApprovalWire.state.withLock { state in
        state = .init(pending: ["ses_main": [permissionRow("per_other", owner: "ses_main"),
                                             permissionRow("per_exact", owner: "ses_main")]])
    }
    let (client, session) = try approvalClient()
    defer { session.retire() }
    let outcome = await OCApprovalResponder(client: client).answer(target: target("ses_main", "per_exact"), action: .allowOnce)
    #expect(outcome == .allowedOnce)
    let replies = ApprovalWire.state.withLock { $0.replies }
    #expect(replies.map(\.path) == ["/api/session/ses_main/permission/per_exact/reply"])
    #expect(replies.map(\.decision) == ["once"])
    let pending = ApprovalWire.state.withLock { $0.pending["ses_main"] ?? [] }
    #expect(pending.compactMap { $0["id"].string } == ["per_other"])
}

@Test func alertActionWithAlwaysAllowSavesWhenOpenCodeHasASavePattern() async throws {
    ApprovalWire.state.withLock { state in
        state = .init(pending: ["ses_main": [permissionRow("per_exact", owner: "ses_main", save: ["npm *"])]])
    }
    let (client, session) = try approvalClient()
    defer { session.retire() }
    let outcome = await OCApprovalResponder(client: client).answer(target: target("ses_main", "per_exact"), action: .alwaysAllow)
    #expect(outcome == .alwaysAllowed)
    let replies = ApprovalWire.state.withLock { $0.replies }
    #expect(replies.map(\.decision) == ["always"])
}

@Test func alreadyAnsweredAlertSaysSoWithoutSending() async throws {
    ApprovalWire.state.withLock { state in
        state = .init(pending: ["ses_main": []])
    }
    let (client, session) = try approvalClient()
    defer { session.retire() }
    let outcome = await OCApprovalResponder(client: client).answer(target: target("ses_main", "per_exact"), action: .allowOnce)
    #expect(outcome == .alreadyAnswered)
    #expect(ApprovalWire.state.withLock { $0.replies }.isEmpty)
}

@Test func answerThatLostARaceToAnotherDeviceSaysAlreadyAnswered() async throws {
    ApprovalWire.state.withLock { state in
        state = .init(pending: ["ses_main": [permissionRow("per_exact", owner: "ses_main")]],
                      replyStatus: ["per_exact": 404], removeOnReply: false, removeOnReplyFailure: true)
    }
    let (client, session) = try approvalClient()
    defer { session.retire() }
    let outcome = await OCApprovalResponder(client: client).answer(target: target("ses_main", "per_exact"), action: .allowOnce)
    #expect(outcome == .alreadyAnswered)
    #expect(ApprovalWire.state.withLock { $0.replies }.count == 1)
}

@Test func failedSendStillShowsTheRequestIsOpen() async throws {
    ApprovalWire.state.withLock { state in
        state = .init(pending: ["ses_main": [permissionRow("per_exact", owner: "ses_main")]],
                      replyStatus: ["per_exact": 503], removeOnReply: false)
    }
    let (client, session) = try approvalClient()
    defer { session.retire() }
    let outcome = await OCApprovalResponder(client: client).answer(target: target("ses_main", "per_exact"), action: .allowOnce)
    guard case .failed(let reason) = outcome else {
        Issue.record("expected failed outcome, got \(outcome)")
        return
    }
    #expect(!reason.isEmpty)
    #expect(outcome.stillOpen)
    let replies = ApprovalWire.state.withLock { $0.replies }
    #expect(replies.map(\.path) == ["/api/session/ses_main/permission/per_exact/reply"])
    let pending = ApprovalWire.state.withLock { $0.pending["ses_main"] ?? [] }
    #expect(pending.compactMap { $0["id"].string } == ["per_exact"])
}

@Test func taskAlertAnswersTheTaskRequestNotItsChat() async throws {
    ApprovalWire.state.withLock { state in
        state = .init(pending: ["ses_task": [permissionRow("per_task", owner: "ses_task")],
                                "ses_root": [permissionRow("per_root", owner: "ses_root")]])
    }
    let (client, session) = try approvalClient()
    defer { session.retire() }
    let outcome = await OCApprovalResponder(client: client)
        .answer(target: target("ses_task", "per_task", conversation: "ses_root"), action: .decline)
    #expect(outcome == .declined)
    let replies = ApprovalWire.state.withLock { $0.replies }
    #expect(replies.map(\.path) == ["/api/session/ses_task/permission/per_task/reply"])
    #expect(replies.map(\.decision) == ["reject"])
    #expect(ApprovalWire.state.withLock { $0.pending["ses_root"]?.compactMap { $0["id"].string } } == ["per_root"])
}

@Test func pushMessageNamesTheExactRequestAndFolderForTheAlert() {
    let message = OCPushMessage(
        version: 1, type: "permission", id: "per_req", sessionID: "ses_chat", directory: "/work/app",
        time: nil, ids: [], title: "Work", body: "Permission", attention: true,
        data: ["replySessionID": "ses_task", "requestID": "per_req"])
    #expect(message.approvalTarget == OCApprovalTarget(
        conversationID: "ses_chat", sessionID: "ses_task", requestID: "per_req",
        kind: .permission, directory: "/work/app"))
    let question = OCPushMessage(
        version: 1, type: "form", id: "frm_req", sessionID: "ses_chat", directory: nil,
        time: nil, ids: [], title: nil, body: "Question", attention: true,
        data: ["kind": "question", "replySessionID": "ses_task", "formID": "frm_req"])
    #expect(question.approvalTarget?.kind == .form)
}

@Test func alertAnswerWaitsForASlowStartAndIsSentOnce() async throws {
    ApprovalWire.state.withLock { state in
        state = .init(pending: ["ses_main": [permissionRow("per_exact", owner: "ses_main")]], failingReads: 2)
    }
    let (client, session) = try approvalClient()
    defer { session.retire() }
    let outcome = await OCApprovalResponder(client: client).answer(target: target("ses_main", "per_exact"), action: .allowOnce)
    #expect(outcome == .allowedOnce)
    #expect(ApprovalWire.state.withLock { $0.replies }.count == 1)
}

@Test func alertAnswerThatNeverReachesTheServerIsNotSent() async throws {
    ApprovalWire.state.withLock { state in
        state = .init(pending: ["ses_main": [permissionRow("per_exact", owner: "ses_main")]], failingReads: .max)
    }
    let (client, session) = try approvalClient()
    defer { session.retire() }
    let outcome = await OCApprovalResponder(client: client, limit: .milliseconds(100))
        .answer(target: target("ses_main", "per_exact"), action: .allowOnce)
    #expect(outcome.stillOpen)
    #expect(ApprovalWire.state.withLock { $0.replies }.isEmpty)
}

@Test func aRefusedSignInEndsTheWaitAtOnce() async throws {
    ApprovalWire.state.withLock { state in
        state = .init(pending: ["ses_main": [permissionRow("per_exact", owner: "ses_main")]], readStatus: 401)
    }
    let (client, session) = try approvalClient()
    defer { session.retire() }
    let outcome = await OCApprovalResponder(client: client).answer(target: target("ses_main", "per_exact"), action: .allowOnce)
    #expect(outcome.stillOpen)
    #expect(ApprovalWire.state.withLock { $0.reads } == 1)
}

@Test func anAlertWhoseConversationIsGoneIsSettled() async throws {
    ApprovalWire.state.withLock { state in state = .init(readStatus: 404) }
    let (client, session) = try approvalClient()
    defer { session.retire() }
    let responder = OCApprovalResponder(client: client)
    #expect(await responder.answer(target: target("ses_main", "per_exact"), action: .alwaysAllow) == .alreadyAnswered)
    #expect(await responder.isSettled(target("ses_main", "per_exact")))
    #expect(ApprovalWire.state.withLock { $0.replies }.isEmpty)
}
@Test func alertKnowsWhichServerItCameFrom() throws {
    let info: [AnyHashable: Any] = ["oc": ["deviceID": "dev-1", "box": "box"]]
    let envelope = OCPushEnvelope(userInfo: info)
    let api = try #require(URL(string: "https://a.example"))
    let origin: (URL) throws -> String = { $0.absoluteString }
    #expect(OCApprovalTarget.server(for: envelope, api: api, owner: { _ in "https://a.example" }, origin: origin) == .here)
    #expect(OCApprovalTarget.server(for: envelope, api: api, owner: { _ in "https://b.example" }, origin: origin)
        == .other("https://b.example"))
    #expect(OCApprovalTarget.server(for: envelope, api: api, owner: { _ in nil }, origin: origin) == .unknown)
    #expect(OCApprovalTarget.server(for: envelope, api: api, owner: { _ in throw OCError("locked") }, origin: origin)
        == .unknown)
    let local = try #require(URL(string: "http://127.0.0.1:4096"))
    #expect(OCApprovalTarget.server(for: envelope, api: local,
                                    owner: { _ in "https://b.example" }, origin: { try OCPushClient.origin(of: $0) })
        == .unknown)
    #expect(OCApprovalTarget.server(for: nil, api: api, owner: { _ in "https://b.example" }, origin: origin) == .here)
}

@Test func approvalTargetRoundTripsInNotificationUserInfo() {
    let original = target("ses_task", "per_task", conversation: "ses_root")
    let userInfo: [AnyHashable: Any] = [OCApprovalNotifications.targetKey: original.userInfo]
    #expect(OCApprovalTarget(userInfo: userInfo) == original)
    #expect(OCApprovalAction(notificationActionIdentifier: OCApprovalAction.allowOnce.rawValue) == .allowOnce)
    #expect(OCApprovalAction(notificationActionIdentifier: UNNotificationDefaultActionIdentifier) == nil)
}
}
