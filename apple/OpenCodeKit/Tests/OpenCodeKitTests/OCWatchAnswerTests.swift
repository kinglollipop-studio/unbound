import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@MainActor
struct OCWatchAnswerTests {
    private func message(_ id: String, _ type: String, _ content: OCValue = [:]) throws -> OCMessage {
        var raw = content
        raw["id"] = .string(id)
        raw["type"] = .string(type)
        return try OCMessage(raw: raw)
    }

    private func say(_ id: String, _ text: String, finish: String? = "stop") throws -> OCMessage {
        try message(id, "assistant", ["finish": finish.map(OCValue.string) ?? .null,
            "content": .array([["type": "text", "text": .string(text)]])])
    }

    private func session(_ id: String = "ses_call") throws -> OCSession {
        try OCSession(raw: ["id": .string(id), "location": ["directory": "/tmp/fixture"]])
    }

    private func mask(_ revision: Int, _ removed: [String]) -> OCValue {
        ["output": ["available": .bool(true), "revision": .number(Decimal(revision)),
                    "removedIDs": .array(removed.map(OCValue.string)),
                    "rootIDs": .array(removed.prefix(1).map(OCValue.string))]]
    }

    private func makeWire(_ respond: @escaping @Sendable (String, String, [String: String]) -> WatchAnswerWire.Reply) throws
        -> (api: OCAPI, calls: WatchAnswerWire.Calls) {
        let host = UUID().uuidString.lowercased() + ".fixture.invalid"
        let calls = WatchAnswerWire.Calls()
        WatchAnswerWire.fixtures.withLock { $0[host] = (calls, respond) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WatchAnswerWire.self]
        return (try OCAPI(baseURL: #require(URL(string: "https://" + host)), token: "fixture",
                          transport: URLSession(configuration: config)), calls)
    }

    @Test func aLongTurnFindsItsRequestAndAnswerOnOlderPages() async throws {
        let prompt = try message("msg_ask", "user", ["text": "What is ready?"])
        let reply = try say("msg_reply", "The order is ready.")
        let idle = try message("msg_idle", "idle", ["outcome": "succeeded"])
        let visible = mask(1, [])
        let wire = try makeWire { _, path, query in
            if path.hasSuffix("/rpc/unbound.message-delete/list") { return .json(200, visible) }
            if path.hasSuffix("/inbox") { return .json(200, ["data": []]) }
            if path.hasSuffix("/message") {
                if query["cursor"] == "older" { return .json(200, ["data": [prompt.raw]]) }
                return .json(200, ["data": [idle.raw, reply.raw], "cursor": ["next": "older"]])
            }
            return .json(404, [:])
        }
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility(),
                                     limit: 2, pageBudget: 4)
        poller.add(prompt.id)
        let outcomes = await poller.poll(session: try session(), own: [prompt.id])
        #expect(outcomes[prompt.id] == WatchTurn.Response("The order is ready.", requestID: prompt.id, replyID: reply.id))
    }

    @Test func aReplayCheckLoadsTheOlderPageThatHoldsItsRequest() async throws {
        let prompt = try message("msg_ask", "user", ["text": "What is ready?"])
        let reply = try say("msg_reply", "The order is ready.")
        let idle = try message("msg_idle", "idle", ["outcome": "succeeded"])
        let visible = mask(1, [])
        let wire = try makeWire { _, path, query in
            if path.hasSuffix("/rpc/unbound.message-delete/list") { return .json(200, visible) }
            if path.hasSuffix("/message") {
                if query["cursor"] == "older" { return .json(200, ["data": [prompt.raw]]) }
                return .json(200, ["data": [idle.raw, reply.raw], "cursor": ["next": "older"]])
            }
            return .json(404, [:])
        }
        let client = OCSessionClient(api: wire.api)
        let transcript = try await client.recentWatchTranscript(try session(), visibility: WatchHistoryVisibility(),
                                                               limit: 2, containing: [prompt.id])
        let answer = try #require(WatchTurn.response(to: prompt.id, in: transcript, own: [prompt.id]))
        #expect(answer == WatchTurn.Response("The order is ready.", requestID: prompt.id, replyID: reply.id))
        #expect(answer.canReplay(in: transcript, own: [prompt.id]))
    }

    @Test func aQueuedRequestWaitsWithoutReadingHistory() async throws {
        let earlier = try message("msg_earlier", "user", ["text": "Earlier question"])
        let wire = try makeWire { _, path, _ in
            if path.hasSuffix("/inbox") { return .json(200, ["data": [["id": .string("msg_queued")]]]) }
            if path.hasSuffix("/message") {
                return .json(200, ["data": [earlier.raw], "cursor": ["next": "older"]])
            }
            return .json(404, [:])
        }
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility())
        poller.add("msg_queued")
        let outcomes = await poller.poll(session: try session(), own: ["msg_queued"])
        #expect(outcomes.isEmpty)
        #expect(wire.calls.records.filter { $0.path.hasSuffix("/message") }.isEmpty)
        #expect(wire.calls.records.filter { $0.path.contains("/rpc/") }.isEmpty)
    }

    @Test func aRemovedRequestIsAnsweredEvenWhenItsRowIsOffThePage() async throws {
        let earlier = try message("msg_earlier", "user", ["text": "Earlier question"])
        let removedMask = mask(2, ["msg_removed"])
        let wire = try makeWire { _, path, _ in
            if path.hasSuffix("/inbox") { return .json(200, ["data": []]) }
            if path.hasSuffix("/message") { return .json(200, ["data": [earlier.raw]]) }
            if path.hasSuffix("/rpc/unbound.message-delete/list") { return .json(200, removedMask) }
            return .json(404, [:])
        }
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility(), limit: 2)
        poller.add("msg_removed")
        let outcomes = await poller.poll(session: try session(), own: ["msg_removed"])
        #expect(outcomes["msg_removed"] == WatchTurn.Response("That request was removed from the chat."))
    }

    @Test func aRequestOlderThanTheScannedPagesStopsWaitingWithWords() async throws {
        let earlier = try message("msg_earlier", "user", ["text": "Earlier question"])
        let visible = mask(1, [])
        let wire = try makeWire { _, path, _ in
            if path.hasSuffix("/inbox") { return .json(200, ["data": []]) }
            if path.hasSuffix("/message") { return .json(200, ["data": [earlier.raw], "cursor": ["next": "older"]]) }
            if path.hasSuffix("/rpc/unbound.message-delete/list") { return .json(200, visible) }
            return .json(404, [:])
        }
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility(),
                                     limit: 1, pageBudget: 1)
        poller.add("msg_old")
        let outcomes = await poller.poll(session: try session(), own: ["msg_old"])
        #expect(outcomes["msg_old"] == WatchTurn.Response("I couldn’t find that result in the recent conversation. Check it there."))
        #expect(wire.calls.records.filter { $0.path.hasSuffix("/message") }.count == 1)
    }

    @Test func aDeletedChatEndsThinkingInsteadOfPollingForever() async throws {
        let wire = try makeWire { _, path, _ in
            if path.hasSuffix("/message") { return .json(404, ["data": []]) }
            return .json(404, [:])
        }
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility())
        poller.add("msg_ask")
        let outcomes = await poller.poll(session: try session(), own: ["msg_ask"])
        #expect(outcomes["msg_ask"]?.text.contains("no longer there") == true)
    }

    @Test func repeatedReadFailuresStopThinkingWithWords() async throws {
        let wire = try makeWire { _, path, _ in
            if path.hasSuffix("/inbox") { return .json(200, ["data": []]) }
            if path.hasSuffix("/message") { return .json(500, ["data": []]) }
            return .json(404, [:])
        }
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility(),
                                     failureLimit: 3)
        poller.add("msg_ask")
        let session = try session()
        let first = await poller.poll(session: session, own: ["msg_ask"])
        let second = await poller.poll(session: session, own: ["msg_ask"])
        #expect(first.isEmpty && second.isEmpty)
        let third = await poller.poll(session: session, own: ["msg_ask"])
        #expect(third["msg_ask"]?.text.contains("couldn’t check the chat") == true)
    }

    @Test func oneRoundServesEveryWaitingRequestAndOlderPagesAreWalkedOnce() async throws {
        let prompt = try message("msg_ask", "user", ["text": "What is ready?"])
        let streaming = try say("msg_working", "Still working.", finish: nil)
        let visible = mask(1, [])
        let wire = try makeWire { _, path, query in
            if path.hasSuffix("/rpc/unbound.message-delete/list") { return .json(200, visible) }
            if path.hasSuffix("/inbox") { return .json(200, ["data": []]) }
            if path.hasSuffix("/message") {
                if query["cursor"] == "older" { return .json(200, ["data": [prompt.raw]]) }
                return .json(200, ["data": [streaming.raw], "cursor": ["next": "older"]])
            }
            return .json(404, [:])
        }
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility(),
                                     limit: 1, pageBudget: 4, maskRefreshRounds: 15)
        poller.add(prompt.id)
        poller.add("msg_second")
        poller.add("msg_third")
        for _ in 0..<20 {
            let outcomes = await poller.poll(session: try session(), own: [prompt.id, "msg_second", "msg_third"])
            #expect(outcomes[prompt.id] == nil)
        }
        let records = wire.calls.records
        #expect(records.filter { $0.path.hasSuffix("/message") && $0.query["cursor"] == nil }.count == 20)
        #expect(records.filter { $0.path.hasSuffix("/message") && $0.query["cursor"] == "older" }.count == 1)
    }

    @Test func aFiveMinuteWaitUsesOneHistoryReadPerRound() async throws {
        let prompt = try message("msg_ask", "user", ["text": "What is ready?"])
        let earlier = try message("msg_earlier", "user", ["text": "Older question"])
        let streaming = try say("msg_working", "Still working.", finish: nil)
        let visible = mask(1, [])
        let wire = try makeWire { _, path, _ in
            if path.hasSuffix("/rpc/unbound.message-delete/list") { return .json(200, visible) }
            if path.hasSuffix("/inbox") { return .json(200, ["data": []]) }
            if path.hasSuffix("/message") {
                return .json(200, ["data": [streaming.raw, prompt.raw, earlier.raw]])
            }
            return .json(404, [:])
        }
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility())
        poller.add(prompt.id)
        for _ in 0..<150 {
            let outcomes = await poller.poll(session: try session(), own: [prompt.id])
            if !outcomes.isEmpty { Issue.record("A waiting request should not finish.") }
        }
        let records = wire.calls.records
        #expect(records.filter { $0.path.hasSuffix("/message") }.count == 150)
        #expect(records.filter { $0.path.hasSuffix("/inbox") }.count == 1)
        #expect(records.filter { $0.path.hasSuffix("/rpc/unbound.message-delete/list") }.count == 10)
        #expect(records.count == 161)
    }

    @Test func oneInboxReadServesEveryQueuedRequest() async throws {
        let wire = try makeWire { _, path, _ in
            if path.hasSuffix("/inbox") {
                return .json(200, ["data": [["id": "msg_a"], ["id": "msg_b"], ["id": "msg_c"]]])
            }
            return .json(404, [:])
        }
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility())
        for id in ["msg_a", "msg_b", "msg_c"] { poller.add(id) }
        for _ in 0..<150 {
            let outcomes = await poller.poll(session: try session(), own: ["msg_a", "msg_b", "msg_c"])
            if !outcomes.isEmpty { Issue.record("Queued requests should keep waiting.") }
        }
        #expect(wire.calls.records.count == 150)
        #expect(wire.calls.records.allSatisfy { $0.path.hasSuffix("/inbox") })
    }

    @Test func aNewReplyRefreshesVisibilityBeforeItsAnswerIsSpoken() async throws {
        let prompt = try message("msg_ask", "user", ["text": "What is ready?"])
        let reply = try say("msg_reply", "The order is ready.")
        let idle = try message("msg_idle", "idle", ["outcome": "succeeded"])
        let streaming = try say("msg_working", "Still working.", finish: nil)
        let phase = Mutex(0)
        let visible = mask(1, [])
        let hidden = mask(2, [reply.id])
        let wire = try makeWire { _, path, _ in
            if path.hasSuffix("/rpc/unbound.message-delete/list") {
                return .json(200, phase.withLock { $0 == 0 } ? visible : hidden)
            }
            if path.hasSuffix("/inbox") { return .json(200, ["data": []]) }
            if path.hasSuffix("/message") {
                return .json(200, ["data": phase.withLock { $0 == 0 } ? [streaming.raw, prompt.raw] : [idle.raw, reply.raw, prompt.raw]])
            }
            return .json(404, [:])
        }
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility())
        poller.add(prompt.id)
        let waiting = await poller.poll(session: try session(), own: [prompt.id])
        #expect(waiting.isEmpty)
        phase.withLock { $0 = 1 }
        let outcomes = await poller.poll(session: try session(), own: [prompt.id])
        #expect(outcomes[prompt.id]?.text == "It’s done.")
    }

    @Test func reconnectingForcesAFreshVisibilityRead() async throws {
        let prompt = try message("msg_ask", "user", ["text": "What is ready?"])
        let streaming = try say("msg_working", "Still working.", finish: nil)
        let visible = mask(1, [])
        let wire = try makeWire { _, path, _ in
            if path.hasSuffix("/rpc/unbound.message-delete/list") { return .json(200, visible) }
            if path.hasSuffix("/inbox") { return .json(200, ["data": []]) }
            if path.hasSuffix("/message") { return .json(200, ["data": [streaming.raw, prompt.raw]]) }
            return .json(404, [:])
        }
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility())
        poller.add(prompt.id)
        _ = await poller.poll(session: try session(), own: [prompt.id])
        poller.reconnect()
        _ = await poller.poll(session: try session(), own: [prompt.id])
        #expect(wire.calls.records.filter { $0.path.hasSuffix("/rpc/unbound.message-delete/list") }.count == 2)
    }

    @Test func aRequestAddedDuringAPollWaitsForTheNextRound() async throws {
        let promptA = try message("msg_a", "user", ["text": "First question"])
        let promptB = try message("msg_b", "user", ["text": "Second question"])
        let streaming = try say("msg_working", "Still working.", finish: nil)
        let visible = mask(1, [])
        let gate = AsyncStream.makeStream(of: WatchAnswerWire.Release.self)
        let holdHistory = Mutex(false)
        let wire = try makeWire { _, path, _ in
            if path.hasSuffix("/rpc/unbound.message-delete/list") { return .json(200, visible) }
            if path.hasSuffix("/inbox") { return .json(200, ["data": []]) }
            if path.hasSuffix("/message") {
                if holdHistory.withLock({ $0 }) { return .hold(gate.continuation) }
                return .json(200, ["data": [streaming.raw, promptA.raw]])
            }
            return .json(404, [:])
        }
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility())
        poller.add(promptA.id)
        let first = await poller.poll(session: try session(), own: [promptA.id])
        #expect(first.isEmpty)
        holdHistory.withLock { $0 = true }
        let session = try session()
        let polling = Task { await poller.poll(session: session, own: [promptA.id, promptB.id]) }
        var waiting = gate.stream.makeAsyncIterator()
        let held = try #require(await waiting.next())
        poller.add(promptB.id)
        held.respond(200, ["data": [streaming.raw, promptA.raw]])
        let second = await polling.value
        #expect(second.isEmpty)
    }

    @Test func reconnectingDuringAnOlderPageKeepsTheFreshMask() async throws {
        let prompt = try message("msg_ask", "user", ["text": "What is ready?"])
        let reply = try say("msg_reply", "The order is ready.")
        let idle = try message("msg_idle", "idle", ["outcome": "succeeded"])
        let visible = mask(1, [])
        let hidden = mask(2, [reply.id])
        let maskCalls = Mutex(0)
        let olderCalls = Mutex(0)
        let gate = AsyncStream.makeStream(of: WatchAnswerWire.Release.self)
        let wire = try makeWire { _, path, query in
            if path.hasSuffix("/rpc/unbound.message-delete/list") {
                let count = maskCalls.withLock { value in value += 1; return value }
                return .json(200, count == 1 ? visible : hidden)
            }
            if path.hasSuffix("/inbox") { return .json(200, ["data": []]) }
            if path.hasSuffix("/message") {
                if query["cursor"] == "older" {
                    let count = olderCalls.withLock { value in value += 1; return value }
                    if count == 1 { return .hold(gate.continuation) }
                    return .json(200, ["data": [prompt.raw]])
                }
                return .json(200, ["data": [idle.raw, reply.raw], "cursor": ["next": "older"]])
            }
            return .json(404, [:])
        }
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility(),
                                     limit: 2, pageBudget: 4)
        poller.add(prompt.id)
        let session = try session()
        let polling = Task { await poller.poll(session: session, own: [prompt.id]) }
        var waiting = gate.stream.makeAsyncIterator()
        let held = try #require(await waiting.next())
        poller.reconnect()
        held.respond(200, ["data": [prompt.raw]])
        let outcomes = await polling.value
        #expect(outcomes[prompt.id]?.text == "It’s done.")
    }

    @Test func aReconnectDuringVisibilityReadRetriesWithoutFailure() async throws {
        let prompt = try message("msg_ask", "user", ["text": "What is ready?"])
        let streaming = try say("msg_working", "Still working.", finish: nil)
        let visible = mask(1, [])
        let gate = AsyncStream.makeStream(of: WatchAnswerWire.Release.self)
        let maskCalls = Mutex(0)
        let wire = try makeWire { _, path, _ in
            if path.hasSuffix("/rpc/unbound.message-delete/list") {
                let count = maskCalls.withLock { value in value += 1; return value }
                if count == 1 { return .hold(gate.continuation) }
                return .json(200, visible)
            }
            if path.hasSuffix("/inbox") { return .json(200, ["data": []]) }
            if path.hasSuffix("/message") { return .json(200, ["data": [streaming.raw, prompt.raw]]) }
            return .json(404, [:])
        }
        let visibility = WatchHistoryVisibility()
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: visibility, failureLimit: 1)
        poller.add(prompt.id)
        let session = try session()
        let polling = Task { await poller.poll(session: session, own: [prompt.id]) }
        var waiting = gate.stream.makeAsyncIterator()
        let held = try #require(await waiting.next())
        visibility.reconnect()
        poller.reconnect()
        held.respond(200, visible)
        let outcomes = await polling.value
        #expect(outcomes.isEmpty)
    }

    @Test func repeatedCancellationErrorsStopAfterThreeTriesAndTheNextRoundSucceeds() async throws {
        let prompt = try message("msg_ask", "user", ["text": "What is ready?"])
        let reply = try say("msg_reply", "The order is ready.")
        let idle = try message("msg_idle", "idle", ["outcome": "succeeded"])
        let visible = mask(1, [])
        let gate = AsyncStream.makeStream(of: WatchAnswerWire.Release.self)
        let maskCalls = Mutex(0)
        let wire = try makeWire { _, path, query in
            if path.hasSuffix("/rpc/unbound.message-delete/list") {
                let count = maskCalls.withLock { value in value += 1; return value }
                return count <= 3 ? .hold(gate.continuation) : .json(200, visible)
            }
            if path.hasSuffix("/inbox") { return .json(200, ["data": []]) }
            if path.hasSuffix("/message") {
                if query["cursor"] == "older" { return .json(200, ["data": [prompt.raw]]) }
                return .json(200, ["data": [idle.raw, reply.raw], "cursor": ["next": "older"]])
            }
            return .json(404, [:])
        }
        let visibility = WatchHistoryVisibility()
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: visibility,
                                     limit: 2, pageBudget: 4)
        poller.add(prompt.id)
        let session = try session()
        let polling = Task { await poller.poll(session: session, own: [prompt.id]) }
        var waiting = gate.stream.makeAsyncIterator()
        for _ in 0..<3 {
            let held = try #require(await waiting.next())
            // The sharing transcript invalidated visibility while this read was open. That is a
            // CancellationError without the call's task being cancelled, so the round retries.
            visibility.reconnect()
            held.respond(200, visible)
        }
        let first = await polling.value
        #expect(first.isEmpty)
        #expect(maskCalls.withLock { $0 } == 3)

        let outcomes = await poller.poll(session: try session(), own: [prompt.id])
        #expect(outcomes[prompt.id] == WatchTurn.Response("The order is ready.", requestID: prompt.id, replyID: reply.id))
    }

    @Test func cancellingTheCallTaskStopsWithoutRetrying() async throws {
        let prompt = try message("msg_ask", "user", ["text": "What is ready?"])
        let streaming = try say("msg_working", "Still working.", finish: nil)
        let visible = mask(1, [])
        let gate = AsyncStream.makeStream(of: WatchAnswerWire.Release.self)
        let historyCalls = Mutex(0)
        let wire = try makeWire { _, path, _ in
            if path.hasSuffix("/rpc/unbound.message-delete/list") { return .json(200, visible) }
            if path.hasSuffix("/inbox") { return .json(200, ["data": []]) }
            if path.hasSuffix("/message") {
                let count = historyCalls.withLock { value in value += 1; return value }
                if count == 1 { return .hold(gate.continuation) }
                return .json(200, ["data": [streaming.raw, prompt.raw]])
            }
            return .json(404, [:])
        }
        let poller = WatchCallPoller(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility())
        poller.add(prompt.id)
        let session = try session()
        let polling = Task { await poller.poll(session: session, own: [prompt.id]) }
        var waiting = gate.stream.makeAsyncIterator()
        let held = try #require(await waiting.next())
        polling.cancel()
        held.respond(200, ["data": [streaming.raw, prompt.raw]])
        let outcomes = await polling.value
        #expect(outcomes.isEmpty)
        #expect(historyCalls.withLock { $0 } == 1)
    }
}

private final class WatchAnswerWire: URLProtocol {
    final class Calls: Sendable {
        struct Call: Sendable { let method: String, path: String, query: [String: String] }
        private let log = Mutex<[Call]>([])
        var records: [Call] { log.withLock { $0 } }
        func record(_ call: Call) { log.withLock { $0.append(call) } }
    }
    struct Release: @unchecked Sendable {
        let wire: WatchAnswerWire
        func respond(_ status: Int, _ value: OCValue) {
            guard let url = wire.request.url else { return }
            wire.send(value, status: status, url: url)
        }
    }
    enum Reply: Sendable {
        case json(Int, OCValue)
        case hold(AsyncStream<Release>.Continuation)
    }
    static let fixtures = Mutex<[String: (Calls, @Sendable (String, String, [String: String]) -> Reply)]>([:])

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host, let fixture = Self.fixtures.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] { query[item.name] = item.value }
        let method = request.httpMethod ?? "GET"
        fixture.0.record(.init(method: method, path: url.path, query: query))
        switch fixture.1(method, url.path, query) {
        case let .json(status, value):
            send(value, status: status, url: url)
        case let .hold(gate):
            gate.yield(Release(wire: self))
        }
    }

    private func send(_ value: OCValue, status: Int, url: URL) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil),
              let bytes = try? JSONEncoder().encode(value) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
}
