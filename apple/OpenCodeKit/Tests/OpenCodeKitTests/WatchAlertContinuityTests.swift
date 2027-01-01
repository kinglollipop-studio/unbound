import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite
struct WatchAlertContinuityTests {
    private let address = URL(string: "https://abc.opentunnel.xyz")!
    private let privateOrigin = "https://host.tail.ts.net"

    private func alert(origin: String?, id: String = "per_task") -> OCApprovalTarget {
        OCApprovalTarget(conversationID: "ses_root", sessionID: "ses_task", requestID: id,
                         kind: .permission, directory: "/work/app", origin: origin)
    }

    // MARK: A Watch linked before origins were carried

    @Test func oldWatchLinkAdoptsTheOriginItsIPhoneHandsOver() throws {
        let old = try JSONDecoder().decode(
            OCWatchLink.self, from: Data(#"{"address":"https://abc.opentunnel.xyz","token":"fixture-token","name":"Server"}"#.utf8))
        #expect(old.origin == nil)
        let handoff = OCWatchOriginHandoff(address: "https://ABC.opentunnel.xyz/", origin: privateOrigin)
        let updated = try #require(old.adopting(handoff))
        #expect(updated == OCWatchLink(address: old.address, token: old.token, name: old.name, origin: privateOrigin))
        // The same handoff needs no rewrite once the origin is known.
        #expect(updated.adopting(handoff) == nil)
        // The iPhone moved the same server to another origin since this Watch was linked.
        let moved = OCWatchLink(address: old.address, token: old.token, name: old.name, origin: "https://abc.opentunnel.xyz")
        #expect(moved.adopting(handoff)?.origin == privateOrigin)
        // An iPhone that uses another server can't vouch for this one.
        #expect(old.adopting(.init(address: "https://other.opentunnel.xyz", origin: "https://other.tail.ts.net")) == nil)
        #expect(old.adopting(.init(address: "https://abc.opentunnel.xyz", origin: "")) == nil)
    }

    @Test func watchNamesAnotherServerOnlyWhenItKnows() {
        let old = OCWatchLink(address: address, token: "fixture-token", name: "Server")
        let ours = alert(origin: privateOrigin), elsewhere = alert(origin: "https://elsewhere.example")
        // Before the iPhone hands over the origin, nothing tells the two apart.
        #expect(old.server(for: ours) == .unknown)
        #expect(old.server(for: elsewhere) == .unknown)
        #expect(old.server(for: alert(origin: nil)) == .here)
        #expect(old.server(for: alert(origin: "https://abc.opentunnel.xyz")) == .here)
        // The iPhone moved to the alert's server, and this Watch is linked elsewhere.
        let moved = OCWatchOriginHandoff(address: "https://moved.opentunnel.xyz", origin: "https://elsewhere.example")
        #expect(old.server(for: elsewhere, handoff: moved) == .other("https://elsewhere.example"))
        let linked = OCWatchLink(address: address, token: "fixture-token", name: "Server", origin: privateOrigin)
        #expect(linked.server(for: ours) == .here)
        #expect(linked.server(for: elsewhere) == .other("https://elsewhere.example"))
    }

    // MARK: Answers tapped on an iPhone alert

    private func item(_ id: String) -> OCPendingApproval {
        OCPendingApproval(target: alert(origin: nil, id: id), action: .allowOnce, notificationID: id, envelope: nil)
    }

    private func api() throws -> OCAPI {
        try OCAPI(baseURL: #require(URL(string: "https://approval-queue.invalid")), token: "fixture-token")
    }

    @Test @MainActor func answerTappedDuringStartUpWaitsAndIsSentOnce() async throws {
        let queue = OCApprovalQueue(limit: .seconds(5)), api = try api()
        var checks = 0, sends = 0, results: [OCApprovalOutcome] = []
        await queue.add(item("per_a")) {
            checks += 1
            return checks >= 3 ? api : nil
        } send: { _, left in
            sends += 1
            #expect(left < .seconds(5))
            return .allowedOnce
        } finish: { results.append($0) }.value
        #expect(sends == 1)
        #expect(results == [.allowedOnce])
        #expect(queue.pending.isEmpty)
    }

    @Test @MainActor func answerWithoutAServerEndsStillOpenAndUnsent() async throws {
        let queue = OCApprovalQueue(limit: .milliseconds(150)), waiting = item("per_a")
        var sends = 0, results: [OCApprovalOutcome] = []
        let task = queue.add(waiting, connection: { nil }, send: { _, _ in sends += 1; return .allowedOnce },
                             finish: { results.append($0) })
        // A server that can't be reached yet doesn't end the wait; its reason is shown when time runs out.
        queue.notConnected(waiting.id, "Server is asleep.", final: false)
        #expect(queue.isPending(waiting.id))
        await task.value
        #expect(sends == 0)
        #expect(results == [.failed("Server is asleep.")])
        #expect(results.first?.stillOpen == true)
    }

    @Test @MainActor func anotherServersAnswerWaitsUntilThatServerIsOpen() async throws {
        let queue = OCApprovalQueue(limit: .seconds(5)), first = item("per_a"), second = item("per_b"), api = try api()
        var open = "a", sent: [String] = []
        queue.add(first, connection: { open == "a" ? api : nil },
                  send: { _, _ in sent.append("per_a"); return .allowedOnce }, finish: { _ in })
        let last = queue.add(second, connection: {
            // Only the answer that is next may move the app to its server.
            if queue.pending.first?.id == second.id { open = "b" }
            return open == "b" ? api : nil
        }, send: { _, _ in sent.append("per_b"); return .declined }, finish: { _ in })
        await last.value
        #expect(sent == ["per_a", "per_b"])
    }

    @Test @MainActor func aSecondTapNeverDropsTheFirstAnswer() async throws {
        let queue = OCApprovalQueue(limit: .seconds(5)), api = try api()
        let connected = Mutex(false)
        var sent: [String] = [], results: [OCApprovalOutcome] = []
        queue.add(item("per_a"), connection: { connected.withLock { $0 } ? api : nil },
                  send: { _, _ in sent.append("per_a"); return .allowedOnce }, finish: { results.append($0) })
        let last = queue.add(item("per_b"), connection: { connected.withLock { $0 } ? api : nil },
                             send: { _, _ in sent.append("per_b"); return .declined }, finish: { results.append($0) })
        connected.withLock { $0 = true }
        await last.value
        #expect(sent == ["per_a", "per_b"])
        #expect(results == [.allowedOnce, .declined])
    }

    @Test @MainActor func anAnswerForAnUnknownServerFailsAtOnceWithoutHoldingUpTheNext() async throws {
        let queue = OCApprovalQueue(limit: .seconds(60)), lost = item("per_a"), api = try api()
        var results: [OCApprovalOutcome] = []
        queue.add(lost, connection: { nil }, send: { _, _ in .allowedOnce }, finish: { results.append($0) })
        let last = queue.add(item("per_b"), connection: { api }, send: { _, _ in .declined }, finish: { results.append($0) })
        queue.notConnected(lost.id, "Not connected to that server.", final: true)
        await last.value
        #expect(results == [.failed("Not connected to that server."), .declined])
    }

    // MARK: The floating window

    @Test @MainActor func anAlertsRequestComesInFrontOfTheFloatingWindow() throws {
        let api = try OCAPI(baseURL: #require(URL(string: "https://watch-fixture.invalid")), token: "fixture-token")
        let watch = OCWatch(client: OCSessionClient(api: api))
        watch.takeOver(.desktop, in: "/work/app")
        watch.opened = "ses_detail"
        watch.picker = OCWatchPickerPresentation(displayed: "ses_detail", preferred: nil)
        watch.bringToFront()
        #expect(watch.opened == nil)
        #expect(watch.picker == nil)
        #expect(watch.turn == nil)
        #expect(watch.foregroundRequests == 1)
    }
}