import Foundation
import Testing
@testable import OpenCodeKit

@Suite("Live voice widget destination")
@MainActor
struct OCVoiceShortcutTests {
    @Test func defaultsToEverythingEvenWithARecentChannel() async throws {
        let (history, defaults) = historyFixture()
        let recent = try channel("ideas")
        let home = try channel("all", primary: true)
        history.remember(recent, profile: "one")
        #expect(OCVoiceShortcutChoice.saved(in: defaults) == .everything)

        let destination = try await history.resolve(.everything, profile: "one", everything: { home }) { _ in
            Issue.record("Everything shouldn’t look up the last channel")
            return recent
        }
        #expect(destination == home)
    }

    @Test func lastVoiceUsesOnlyTheSavedCallForTheSameServer() async throws {
        let (history, _) = historyFixture()
        let recent = try channel("ideas")
        let home = try channel("all", primary: true)
        history.remember(recent, profile: "one")

        let chosen = try await history.resolve(.lastVoice, profile: "one", everything: { home }) { id in
            #expect(id == "ideas")
            return recent
        }
        #expect(chosen == recent)

        let otherServer = try await history.resolve(.lastVoice, profile: "two", everything: { home }) { _ in
            Issue.record("A new server shouldn’t look up another server’s last call")
            return recent
        }
        #expect(otherServer == home)
    }

    @Test func deletedOrMovedChannelNeverStartsElsewhere() async throws {
        let (history, _) = historyFixture()
        let home = try channel("all", primary: true)
        history.remember(try channel("ideas"), profile: "one")
        let moved = try channel("ideas", directory: "/work/new-location")
        let replaced = try await history.resolve(.lastVoice, profile: "one", everything: { home }) { _ in moved }
        #expect(replaced == nil)

        let deleted = try await history.resolve(.lastVoice, profile: "one", everything: { home }) { _ in
            throw OCError("Not found", status: 404)
        }
        #expect(deleted == nil)
    }

    @Test func normalizedProjectIDKeepsLastVoiceInTheSameChannel() async throws {
        let (history, defaults) = historyFixture()
        defaults.set(Data(#"{"id":"ideas","directory":"/work/ideas","project":"legacy-project","workspace":"workspace"}"#.utf8),
                     forKey: "unbound.voiceShortcut.last.one")
        let home = try channel("all", primary: true)
        let migrated = try channel("ideas", project: "normalized-project", workspace: "workspace")
        let chosen = try await history.resolve(.lastVoice, profile: "one", everything: { home }) { id in
            #expect(id == "ideas")
            return migrated
        }
        #expect(chosen == migrated)

        let moved = try channel("ideas", project: "normalized-project", workspace: "another-workspace")
        let otherWorkspace = try await history.resolve(.lastVoice, profile: "one", everything: { home }) { _ in moved }
        #expect(otherWorkspace == nil)
    }

    @Test func differentLinuxDirectorySpellingsNeverStartVoice() async throws {
        let (history, _) = historyFixture()
        history.remember(try channel("ideas", directory: "/work/caf\u{e9}", project: "one"), profile: "one")
        let moved = try channel("ideas", directory: "/work/cafe\u{301}", project: "two")
        let destination = try await history.resolve(.lastVoice, profile: "one", everything: { nil }) { _ in moved }
        #expect(destination == nil)
    }

    @Test func transientFailureDoesNotRedirectVoiceToAnotherConversation() async throws {
        let (history, _) = historyFixture()
        let home = try channel("all", primary: true)
        history.remember(try channel("ideas"), profile: "one")
        await #expect(throws: OCError.self) {
            try await history.resolve(.lastVoice, profile: "one", everything: {
                Issue.record("A failed read must not open a different conversation")
                return home
            }) { _ in throw OCError("Unavailable", status: 503) }
        }
    }

    private func historyFixture() -> (OCVoiceShortcutHistory, UserDefaults) {
        let defaults = UserDefaults(suiteName: "fixture.voice-widget." + UUID().uuidString)!
        return (.init(defaults: defaults), defaults)
    }

    private func channel(_ id: String, primary: Bool = false, directory: String = "/work/ideas",
                         project: String? = nil, workspace: String? = nil) throws -> OCSession {
        try .init(raw: ["id": .string(id), "projectID": project.map(OCValue.string) ?? .null,
                        "location": ["directory": .string(directory), "workspaceID": workspace.map(OCValue.string) ?? .null],
                        "metadata": [OCSidebarPresentation.key: ["primary": .bool(primary)]]])
    }
}
