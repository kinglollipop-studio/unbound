import Foundation
import Testing
@testable import OpenCodeKit

/// An offline comparison of the transcript and historical offer work, without
/// SwiftUI layout or network I/O. Opt in with OC_REPLY_REPLAY=1.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OC_REPLY_REPLAY"] == "1"))
@MainActor struct OCReplyMarkupReplayTests {
    @Test func replayTaggedRepliesWithWorkerEvents() throws {
        var first: [Double] = []
        var totals: [Double] = []
        var warm: [Double] = []
        for round in 0..<5 {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ReplyReplayOffline.self]
            let transport = URLSession(configuration: config)
            let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only", transport: transport)
            let workspace = OCWorkspace(api: api, profile: "reply-replay-\(UUID().uuidString)")
            defer { workspace.deactivate(); transport.retire() }
            let parent = try OCSession(raw: ["id": "ses_replay", "title": "Synthetic release thread"])
            workspace.sessions.append(parent)
            workspace.select(parent)
            let thread = try #require(workspace.thread)
            thread.rows = try (0..<240).map { try Self.message($0, round: round) }
            thread.loaded = true
            thread.connected = true
            thread.offerStyle = { .standard }
            let children = try (0..<20).map {
                try OCSession(raw: ["id": .string("ses_worker_\($0)"), "parentID": "ses_replay", "title": .string("Worker \($0)")])
            }
            thread.childSessions = children
            workspace.isOnline = true
            let events: [OCValue] = (0..<100).map { index in
                let starting = (index / children.count).isMultiple(of: 2)
                return ["type": .string(starting ? "session.execution.started" : "session.execution.succeeded"),
                 "data": ["sessionID": .string(children[index % children.count].id)]]
            }
            var elapsed: [Double] = []
            var visibleCount = 0
            var offerCount = 0
            // Deliberately project once per event on the main actor. Real
            // event bursts can coalesce and need fewer projections.
            for event in events {
                let start = ContinuousClock.now
                workspace.acceptEvent(event)
                let rows = thread.transcriptRows
                let links = OCTranscriptChildIndex(messages: rows, children: children, parentID: thread.id)
                visibleCount += OCConversationRows.visible(rows, links: links).count
                offerCount += thread.replyFollowUpsByMessage().count
                let duration = start.duration(to: .now).components
                elapsed.append(Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15)
            }
            #expect(visibleCount == 24_000)
            #expect(offerCount == 12_000)
            first.append(elapsed[0])
            totals.append(elapsed.reduce(0, +))
            warm.append(contentsOf: elapsed.dropFirst())
        }
        let variant = ProcessInfo.processInfo.environment["OC_REPLY_REPLAY_VARIANT"] ?? "current"
        print("REPLY_REPLAY \(variant),240,120,100,5,\(Self.percentile(first, 50)),\(Self.percentile(totals, 50))," +
              "\(Self.percentile(warm, 50)),\(Self.percentile(warm, 95))")
    }

    private static func percentile(_ samples: [Double], _ percent: Int) -> String {
        String(format: "%.4f", samples.sorted()[(samples.count - 1) * percent / 100])
    }

    private static func message(_ index: Int, round: Int) throws -> OCMessage {
        let prose = "Run \(round), reply \(index).\n\n"
            + String(repeating: "The worker checked the remaining files. Résumé prêt — 検証完了.\n", count: 6)
        let parts: [OCValue]
        if index.isMultiple(of: 2) {
            let tag = #"<QuIcK_AcTiOn kind="task" label="Review the notes">Review the notes separately.</qUiCk_aCtIoN>"#
            parts = [["type": "text", "text": .string(prose + "\n" + tag)]]
        } else if index % 6 == 1 {
            parts = [["type": "text", "text": .string(prose)], ["type": "text", "text": "The value < 3 is mentioned literally."]]
        } else {
            parts = [["type": "text", "text": .string(prose)]]
        }
        return try OCMessage(raw: ["id": .string("msg_\(index)"), "type": "assistant", "finish": "stop", "content": .array(parts)])
    }
}

private final class ReplyReplayOffline: URLProtocol {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
