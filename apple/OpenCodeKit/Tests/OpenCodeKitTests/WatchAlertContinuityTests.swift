import Foundation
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