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

/// A server this iPhone is paired with, as its alerts and its saved pairings name it.
private struct SavedPairing {
    let envelope = OCPushEnvelope(userInfo: ["oc": ["deviceID": "dev-1", "box": "box"]])
    let servers = ["https://elsewhere.invalid", "https://approval-fixture.invalid"].compactMap { URL(string: $0) }
    let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ApprovalWire.self]
        session = URLSession(configuration: config)
    }

    @MainActor func responder(owner: String? = "https://approval-fixture.invalid", envelope: OCPushEnvelope?,
                              locked: Bool = false) throws -> OCApprovalResponder? {
        try OCApprovalConnection.saved(for: envelope, owner: { $0 == "dev-1" ? owner : nil }, servers: servers, token: { server in
            if locked { throw OCKeychain.Locked() }
            return server.host() == "elsewhere.invalid" ? "other-token" : "fixture-token"
        }, transport: session).map { OCApprovalResponder(client: OCSessionClient(api: $0)) }
    }
}

/// iOS can start the app for an alert's button before, or without, any window. Nothing here opens a server,
/// a workspace or a view: the answer goes out from the saved pairing alone.
@Test @MainActor func anAnswerNeedsNoWindowAndGoesToTheAlertsOwnServer() async throws {
    ApprovalWire.state.withLock { state in
        state = .init(pending: ["ses_main": [permissionRow("per_exact", owner: "ses_main")]])
    }
    let pairing = SavedPairing()
    defer { pairing.session.retire() }
    var tries = 0
    // The pairing can't be read until the iPhone has unlocked.
    let outcome = await OCApprovalQueue().answer(target("ses_main", "per_exact"), .allowOnce) {
        tries += 1
        return try pairing.responder(envelope: pairing.envelope, locked: tries < 3)
    } finish: { _ in }.value
    #expect(outcome == .allowedOnce)
    #expect(ApprovalWire.state.withLock { $0.replies }.map(\.decision) == ["once"])
}

@Test @MainActor func pairedServersAreReadableBeforeAnythingOpens() throws {
    let name = "approval-pairings-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    #expect(OCServerSelection.savedServers(defaults).isEmpty)
    defaults.set(["https://a.example", "not a server"], forKey: "unbound.openCode.origins")
    #expect(OCServerSelection.savedServers(defaults).map(\.absoluteString) == ["https://a.example"])
}

@Test @MainActor func anAnswerNeverGoesToAServerThatIsNotProvenToBeTheAlerts() async throws {
    ApprovalWire.state.withLock { state in
        state = .init(pending: ["ses_main": [permissionRow("per_exact", owner: "ses_main")]])
    }
    let pairing = SavedPairing()
    defer { pairing.session.retire() }
    let queue = OCApprovalQueue()
    // The alert's key is unknown, its server was forgotten, or the alert names no key at all.
    for (owner, envelope) in [(nil, pairing.envelope), ("https://forgotten.invalid", pairing.envelope),
                              ("https://approval-fixture.invalid", nil)] as [(String?, OCPushEnvelope?)] {
        let outcome = await queue.answer(target("ses_main", "per_exact"), .allowOnce) {
            try pairing.responder(owner: owner, envelope: envelope)
        } finish: { _ in }.value
        #expect(outcome == .notHere)
        #expect(outcome.stillOpen)
    }
    #expect(ApprovalWire.state.withLock { $0.reads } == 0)
    #expect(ApprovalWire.state.withLock { $0.replies }.isEmpty)
}

@Test @MainActor func eachAnswerGetsItsOwnTimeOnceItsTurnComes() async throws {
    // The second answer's own first read fails, so it needs time of its own to try again.
    ApprovalWire.state.withLock { state in
        state = .init(pending: ["ses_main": [permissionRow("per_b", owner: "ses_main")]], failingReads: 1)
    }
    let (client, session) = try approvalClient()
    defer { session.retire() }
    let queue = OCApprovalQueue(limit: .seconds(1))
    let first = queue.answer(target("ses_main", "per_a"), .allowOnce) { throw OCKeychain.Locked() } finish: { _ in }
    let second = queue.answer(target("ses_main", "per_b"), .decline) { OCApprovalResponder(client: client) } finish: { _ in }
    #expect(await first.value.stillOpen)
    #expect(await second.value == .declined)
}

/// iOS can pause the app while an answer waits. Coming back hours later must not send it then.
@Test @MainActor func anAnswerWhoseTimeRanOutIsNotSentLater() async throws {
    let waiting = ["ses_main": [permissionRow("per_exact", owner: "ses_main")]]
    let (client, session) = try approvalClient()
    defer { session.retire() }

    // The pairing becomes readable only after the time is up.
    ApprovalWire.state.withLock { state in state = .init(pending: waiting) }
    var tries = 0
    let locked = await OCApprovalQueue(limit: .milliseconds(50)).answer(target("ses_main", "per_exact"), .allowOnce) {
        tries += 1
        if tries == 1 { throw OCKeychain.Locked() }
        return OCApprovalResponder(client: client)
    } finish: { _ in }.value
    #expect(locked.stillOpen)

    // The server becomes reachable only after the time is up.
    ApprovalWire.state.withLock { state in state = .init(pending: waiting, failingReads: 1) }
    let unreachable = await OCApprovalResponder(client: client, limit: .milliseconds(300))
        .answer(target: target("ses_main", "per_exact"), action: .allowOnce)
    #expect(unreachable.stillOpen)

    // The server's reply to the check arrives only after the time is up, as when the app was paused meanwhile.
    ApprovalWire.state.withLock { state in state = .init(pending: waiting) }
    let paused = await OCApprovalResponder(client: client, limit: .seconds(-30))
        .answer(target: target("ses_main", "per_exact"), action: .allowOnce)
    #expect(paused.stillOpen)

    // The answer before it took so long that its own turn comes too late.
    ApprovalWire.state.withLock { state in state = .init(pending: waiting) }
    let queue = OCApprovalQueue(limit: .milliseconds(200), patience: .milliseconds(100))
    _ = queue.answer(target("ses_main", "per_other"), .allowOnce) { throw OCKeychain.Locked() } finish: { _ in }
    let late = await queue.answer(target("ses_main", "per_exact"), .allowOnce) {
        OCApprovalResponder(client: client)
    } finish: { _ in }.value
    #expect(late.stillOpen)

    // Reading the saved pairing took until the time was up.
    let slow = await OCApprovalQueue(limit: .milliseconds(50)).answer(target("ses_main", "per_exact"), .allowOnce) {
        let end = ContinuousClock.now + .milliseconds(80)
        while ContinuousClock.now < end {}
        return OCApprovalResponder(client: client)
    } finish: { _ in }.value
    #expect(slow.stillOpen)
    #expect(ApprovalWire.state.withLock { $0.replies }.isEmpty)
}

@Test func aLostAnswerIsReportedByTheSystemUnlessItsResultReplacesThat() throws {
    let id = UUID()
    let lost = OCApprovalNotifications.unconfirmed(id, after: 30)
    #expect(lost.content.title == "Answer not confirmed")
    #expect(lost.content.body.contains("Open Unbound"))
    #expect(try #require(lost.trigger as? UNTimeIntervalNotificationTrigger).timeInterval == 30)
    let result = OCApprovalNotifications.result(.allowedOnce, id: id)
    // The system replaces a waiting or shown notification that has the same identifier.
    #expect(result.identifier == lost.identifier)
    #expect(result.trigger == nil)
    #expect(OCApprovalNotifications.isOutcomeIdentifier(result.identifier))
    for outcome in [OCApprovalOutcome.failed("Offline."), .notHere] {
        #expect(outcome.title == "Not sent")
        #expect(outcome.detail.contains("Unbound"))
    }
}

/// Nobody should read that an answer got lost and then that it arrived.
@Test func noNoticeContradictsAnAnswerThatIsStillOnItsWay() {
    // 20 seconds to connect with a last 8-second read, 40 for the reply, then the same again to check a lost reply.
    #expect(OCApprovalNotifications.longestAnswer(queued: false) >= 28 + 40 + 28)
    #expect(OCApprovalNotifications.longestAnswer(queued: true) >= 60 + 28 + 40 + 28)
    for outcome in [OCApprovalOutcome.allowedOnce, .declined, .alreadyAnswered, .failed("Offline."), .notHere] {
        #expect(OCApprovalNotifications.ending(outcome, afterNotice: false) == .show)
        // An app that wakes up hours later tells nothing old. A success only takes the notice away.
        let later: OCApprovalNotifications.Ending = outcome.stillOpen ? .keepNotice : .withdrawNotice
        #expect(OCApprovalNotifications.ending(outcome, afterNotice: true) == later)
    }
}

/// A Watch whose link changed while an answer waited its turn must not send it, nor keep trying.
@Test @MainActor func aStoppedAnswerEndsAtOnceWithItsReason() async {
    var tries = 0
    let outcome = await OCApprovalQueue(limit: .milliseconds(400)).answer(target("ses_main", "per_exact"), .allowOnce) {
        tries += 1
        throw OCApprovalQueue.Stop(reason: "The link changed.")
    } finish: { _ in }.value
    #expect(outcome == .failed("The link changed."))
    #expect(tries == 1)
}

/// After a restart nothing in Keychain can be read until the first unlock.
@Test @MainActor func anAnswerBeforeTheFirstUnlockSaysWhatToDo() async throws {
    let envelope = OCPushEnvelope(userInfo: ["oc": ["deviceID": "dev-1", "box": "box"]])
    let outcome = await OCApprovalQueue(limit: .milliseconds(50)).answer(target("ses_main", "per_exact"), .allowOnce) {
        try OCApprovalConnection.saved(for: envelope, owner: { _ in throw OCError("unreadable") }, servers: [], token: { _ in nil })
            .map { OCApprovalResponder(client: OCSessionClient(api: $0)) }
    } finish: { _ in }.value
    #expect(outcome.stillOpen)
    #expect(outcome.detail.contains("Unlock this device"))
}

@Test @MainActor func twoAnswersToOneRequestTakeTurnsAndOnlyTheFirstCounts() async throws {
    ApprovalWire.state.withLock { state in
        state = .init(pending: ["ses_main": [permissionRow("per_exact", owner: "ses_main")]])
    }
    let (client, session) = try approvalClient()
    defer { session.retire() }
    let queue = OCApprovalQueue()
    var shown: [String] = []
    _ = queue.answer(target("ses_main", "per_exact"), .allowOnce) {
        shown.append("sending first")
        return OCApprovalResponder(client: client)
    } finish: { shown.append($0.title) }
    _ = await queue.answer(target("ses_main", "per_exact"), .decline) {
        shown.append("sending second")
        return OCApprovalResponder(client: client)
    } finish: { shown.append($0.title) }.value
    // An older result can't land on top of a newer one.
    #expect(shown == ["sending first", "Allowed once", "sending second", "Already answered"])
    #expect(ApprovalWire.state.withLock { $0.replies }.map(\.decision) == ["once"])
}

/// A Watch linked long ago can't tell which server sent an alert until its iPhone says so.
@Test func anOldWatchLinkCallsARequestAnsweredOnlyWhenItsServerKnowsTheChat() async throws {
    let (client, session) = try approvalClient()
    defer { session.retire() }
    let old = OCWatchLink(address: try #require(URL(string: "https://abc.opentunnel.xyz")), token: "fixture-token", name: "Server")
    let alert = OCApprovalTarget(conversationID: "ses_main", sessionID: "ses_main", requestID: "per_exact",
                                 kind: .permission, origin: "https://host.tail.ts.net")
    let responder = OCApprovalResponder(client: client, isAlertsServer: old.server(for: alert) == .here)

    ApprovalWire.state.withLock { state in state = .init(readStatus: 404) }
    let elsewhere = await responder.answer(target: alert, action: .allowOnce)
    #expect(elsewhere == .notHere)
    #expect(elsewhere.stillOpen, "The alert stays, because its request may still wait on another server.")
    await #expect(throws: OCApprovalResponder.NotHere.self) { try await responder.waiting(alert) }

    // This server knows the chat and nothing waits there, so the request really was answered.
    ApprovalWire.state.withLock { state in state = .init(pending: ["ses_main": []]) }
    #expect(await responder.answer(target: alert, action: .allowOnce) == .alreadyAnswered)
    #expect(ApprovalWire.state.withLock { $0.replies }.isEmpty)
}
@Test func approvalTargetRoundTripsInNotificationUserInfo() {
    let original = target("ses_task", "per_task", conversation: "ses_root")
    let userInfo: [AnyHashable: Any] = [OCApprovalNotifications.targetKey: original.userInfo]
    #expect(OCApprovalTarget(userInfo: userInfo) == original)
    #expect(OCApprovalAction(notificationActionIdentifier: OCApprovalAction.allowOnce.rawValue) == .allowOnce)
    #expect(OCApprovalAction(notificationActionIdentifier: UNNotificationDefaultActionIdentifier) == nil)
}
}
