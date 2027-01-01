import Foundation
import Testing
@testable import OpenCodeKit

struct OCHomeWidgetTests {
    private let date = Date(timeIntervalSince1970: 10_000)
    private let revision = UUID(uuidString: "CF93C307-6A8C-4C7E-8DEB-6BFD2E10B9C2")!

    @Test func onlyFreshVerifiedZeroLooksLikeZero() {
        let read = OCHomeWidgetSnapshot.Count(value: 0, verifiedAt: date)
        #expect(read.current(at: date) == 0)
        #expect(read.current(at: date.addingTimeInterval(1799)) == 0)
        #expect(read.current(at: date.addingTimeInterval(1800)) == nil)
        #expect(read.current(at: date.addingTimeInterval(-1)) == nil)
        #expect(OCHomeWidgetSnapshot.Count(value: -1, verifiedAt: date).current(at: date) == nil)
    }

    @Test func sharedFileOnlyCarriesApprovedDisplayFields() throws {
        let count = OCHomeWidgetSnapshot.Count(value: 2, verifiedAt: date)
        let snapshot = OCHomeWidgetSnapshot(revision: revision, project: "Fixture", needs: count, activity: count)
        let data = try JSONEncoder().encode(snapshot)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["schema", "revision", "project", "needs", "activity"])
        let needs = try #require(object["needs"] as? [String: Any])
        #expect(Set(needs.keys) == ["value", "verifiedAt"])
        #expect(OCHomeWidgetSnapshot.decode(data) == snapshot)
        #expect(OCHomeWidgetSnapshot.decode(Data("partial file".utf8)) == nil)
    }

    @Test func favoriteRoutesRequireCurrentRevisionAndCarryNoSessionIdentity() throws {
        for action: OCHomeWidgetRoute.Action in [.project, .message, .dictation] {
            let route = OCHomeWidgetRoute(action: action, revision: revision)
            #expect(OCHomeWidgetRoute(url: route.url) == route)
            #expect(route.matches(revision))
            #expect(!route.matches(UUID()))
            #expect(!route.matches(nil))
        }
        for suffix in ["message", "voice", "message/extra", "activity?session=ses_private", "project#outside",
                       "message?r=\(revision)&r=\(revision)"] {
            let url = try #require(URL(string: "unbound://home-widget/" + suffix))
            #expect(OCHomeWidgetRoute(url: url) == nil)
        }
        for action: OCHomeWidgetRoute.Action in [.needs, .activity] {
            let route = OCHomeWidgetRoute(action: action)
            #expect(OCHomeWidgetRoute(url: route.url)?.matches(nil) == true)
        }
    }

    @Test func needsProofRejectsTruncatedOrMalformedNativeReplies() throws {
        let path = "/fixture"
        let good: OCValue = ["location": ["directory": "/fixture"], "data": [
            ["id": "req-one", "sessionID": "one"], ["id": "req-two", "sessionID": "other"]
        ]]
        let asks = OCHomeWidgetEvidence.requests(in: good, folder: path, owners: ["one"], kind: .permission)
        #expect(asks?.map(\.id) == ["one.permission.req-one"])
        let malformed: OCValue = ["location": ["directory": "/fixture"], "data": [["sessionID": "one"]]]
        #expect(OCHomeWidgetEvidence.requests(in: malformed, folder: path, owners: ["one"], kind: .permission) == nil)
        #expect(OCHomeWidgetEvidence.requests(in: good, folder: "/different", owners: ["one"], kind: .permission) == nil)
        #expect(OCHomeWidgetEvidence.requests(in: ["data": []], folder: path, owners: ["one"], kind: .permission) == nil)
        let unassigned: OCValue = ["location": ["directory": "/fixture"], "data": [["id": "frm_folder"]]]
        #expect(OCHomeWidgetEvidence.requests(in: unassigned, folder: path, owners: ["one"], kind: .form) == [])
    }

    #if os(iOS)
    @MainActor
    @Test func forgettingWhileCompanionsAreAbsentDropsLocalChoicesOnly() throws {
        let suite = "unbound-home-forget-fixture." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = "https://fixture.invalid"
        defaults.set(true, forKey: "unbound.homeWidgets.details")
        defaults.set(server, forKey: "unbound.homeWidgets.profile")
        defaults.set(try JSONEncoder().encode(["profile": server, "session": "fixture-project"]),
                     forKey: "unbound.homeWidgets.favorite")
        let store = OCHomeWidgets(defaults: defaults, included: false, file: {
            Issue.record("The core build must not look up the widget container.")
            return nil
        }, reload: { _ in Issue.record("The core build must not reload a widget.") })
        #expect(!store.acceptsCounts(profile: server, revision: store.revision))
        store.forget("https://different.invalid")
        #expect(defaults.string(forKey: "unbound.homeWidgets.profile") == server)
        #expect(defaults.data(forKey: "unbound.homeWidgets.favorite") != nil)
        store.forget(server)
        #expect(defaults.object(forKey: "unbound.homeWidgets.profile") == nil)
        #expect(defaults.object(forKey: "unbound.homeWidgets.favorite") == nil)
        #expect(defaults.bool(forKey: "unbound.homeWidgets.details"))
    }

    @MainActor
    @Test func optOutRemovesDetailsAndOldWritesCannotRestoreThem() throws {
        let name = "unbound-home-fixture." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let folder = FileManager.default.temporaryDirectory.appending(component: name)
        let file = folder.appending(component: "snapshot.json")
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }

        var reloads = Set<String>()
        let store = OCHomeWidgets(defaults: defaults, included: true, file: { file }, reload: { reloads.insert($0) })
        let profile = "https://fixture.invalid"
        store.selectProfile(profile)
        let initial = store.revision
        store.publish(profile: profile, revision: initial, project: "Fixture", needs: .init(value: 0, verifiedAt: date), activity: nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))

        store.setEnabled(true)
        let optedIn = store.revision
        store.publish(profile: profile, revision: optedIn, project: "Fixture", needs: .init(value: 0, verifiedAt: date), activity: nil)
        let saved = OCHomeWidgetSnapshot.decode(try Data(contentsOf: file))
        #expect(saved?.needs?.value == 0)
        #expect(saved?.project == "Fixture")
        reloads.removeAll()
        store.publish(profile: profile, revision: optedIn, project: "Fixture",
                      needs: .init(value: 0, verifiedAt: date.addingTimeInterval(1)), activity: nil)
        #expect(OCHomeWidgetSnapshot.decode(try Data(contentsOf: file)) == saved)
        #expect(reloads.isEmpty)

        store.setEnabled(false)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        store.setEnabled(true)
        store.publish(profile: profile, revision: optedIn, project: "Fixture", needs: nil, activity: nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(reloads == ["UnboundLauncher", "UnboundNeedsYou", "UnboundActivity"])
    }
    #endif
}
