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
        let client = OCSessionClient(api: wire.api)
        let visibility = WatchHistoryVisibility()
        let outcome = try await client.watchAnswer(to: prompt.id, session: try session(), visibility: visibility,
                                                   own: [prompt.id], limit: 2, pageBudget: 4)
        #expect(outcome == .response(WatchTurn.Response("The order is ready.", requestID: prompt.id, replyID: reply.id)))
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

    @Test func aQueuedRequestWaitsWithoutWalkingBack() async throws {
        let earlier = try message("msg_earlier", "user", ["text": "Earlier question"])
        let wire = try makeWire { _, path, _ in
            if path.hasSuffix("/inbox") { return .json(200, ["data": [["id": .string("msg_queued")]]]) }
            if path.hasSuffix("/message") {
                return .json(200, ["data": [earlier.raw], "cursor": ["next": "older"]])
            }
            return .json(404, [:])
        }
        let outcome = try await OCSessionClient(api: wire.api).watchAnswer(
            to: "msg_queued", session: try session(), visibility: WatchHistoryVisibility(),
            own: ["msg_queued"], limit: 1, pageBudget: 4)
        #expect(outcome == .waiting)
        #expect(wire.calls.records.filter { $0.path.hasSuffix("/message") }.isEmpty)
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
        let outcome = try await OCSessionClient(api: wire.api).watchAnswer(
            to: "msg_removed", session: try session(), visibility: WatchHistoryVisibility(),
            own: ["msg_removed"], limit: 2, pageBudget: 4)
        #expect(outcome == .response(WatchTurn.Response("That request was removed from the chat.")))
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
        let outcome = try await OCSessionClient(api: wire.api).watchAnswer(
            to: "msg_old", session: try session(), visibility: WatchHistoryVisibility(),
            own: ["msg_old"], limit: 1, pageBudget: 1)
        #expect(outcome == .response(WatchTurn.Response("I couldn’t find that result in the recent conversation. Check it there.")))
        #expect(wire.calls.records.filter { $0.path.hasSuffix("/message") }.count == 1)
    }

    @Test func aDeletedChatEndsThinkingInsteadOfPollingForever() async throws {
        let wire = try makeWire { _, path, _ in
            if path.hasSuffix("/message") { return .json(404, ["data": []]) }
            return .json(404, [:])
        }
        var poll = WatchAnswerPoll(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility(),
                                   requestID: "msg_ask", limit: 2, pageBudget: 2, failureLimit: 3)
        let response = await poll.check(session: try session(), own: ["msg_ask"])
        #expect(response?.text.contains("no longer there") == true)
    }

    @Test func repeatedReadFailuresStopThinkingWithWords() async throws {
        let wire = try makeWire { _, path, _ in
            if path.hasSuffix("/inbox") { return .json(200, ["data": []]) }
            if path.hasSuffix("/message") { return .json(500, ["data": []]) }
            return .json(404, [:])
        }
        var poll = WatchAnswerPoll(client: OCSessionClient(api: wire.api), visibility: WatchHistoryVisibility(),
                                   requestID: "msg_ask", limit: 2, pageBudget: 2, failureLimit: 3)
        let session = try session()
        let first = await poll.check(session: session, own: ["msg_ask"])
        let second = await poll.check(session: session, own: ["msg_ask"])
        #expect(first == nil && second == nil)
        let response = await poll.check(session: session, own: ["msg_ask"])
        #expect(response?.text.contains("couldn’t check the chat") == true)
    }
}

private final class WatchAnswerWire: URLProtocol {
    final class Calls: Sendable {
        struct Call: Sendable { let method: String, path: String, query: [String: String] }
        private let log = Mutex<[Call]>([])
        var records: [Call] { log.withLock { $0 } }
        func record(_ call: Call) { log.withLock { $0.append(call) } }
    }
    enum Reply: Sendable {
        case json(Int, OCValue)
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
}
