import Foundation
import Testing
@testable import OpenCodeKit

@Suite @MainActor struct OCArtifactPageStateTests {
    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    @Test func aMultimegabyteObjectOutlivesThePageAndRevision() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = try #require(OCArtifactItem(published: ["id": "art_plan", "title": "Plan", "entry": "index.html"], workspace: nil))
        let file = OCArtifactPageState.file(for: item, profile: "home", in: folder)
        let old = OCArtifactPageState(file: file)
        let object = #"{"cards":[{"id":3,"notes":""# + String(repeating: "画", count: 800_000) + #""}]}"#
        #expect(!old.isInUse)
        #expect(try await old.handle(.load, generation: old.generation) == .loaded("null"))
        #expect(old.isInUse)
        #expect(try await old.handle(.save(object), generation: old.generation) == .saved)
        #expect(old.hasSavedState)

        let revised = OCArtifactPageState(file: OCArtifactPageState.file(for: item.named("New design"), profile: "home", in: folder))
        let response = try await revised.handle(.load, generation: revised.generation)
        guard case .loaded(let saved) = response else { Issue.record("Expected a JSON object"); return }
        #expect(saved.utf8.count > 2_000_000)
        let decoder = JSONDecoder()
        #expect(try decoder.decode(OCValue.self, from: Data(saved.utf8)) == decoder.decode(OCValue.self, from: Data(object.utf8)))
        #expect(try file.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(OCArtifactPageState.file(for: item, profile: "work", in: folder) != file)
        let other = try #require(OCArtifactItem(published: ["id": "art_other", "title": "Plan", "entry": "index.html"], workspace: nil))
        #expect(OCArtifactPageState.file(for: other, profile: "home", in: folder) != file)
    }

    @Test func invalidAndOversizeInputCannotReplaceTheLastGoodSave() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = OCArtifactPageState(file: folder.appending(path: "state.json"))
        #expect(try await state.handle(.save(#"{"rows":[1]}"#), generation: state.generation) == .saved)
        for invalid in ["[1]", "null", "12", "{", #"{"large":""# + String(repeating: "x", count: 4 * 1_024 * 1_024) + #""}"#] {
            await #expect(throws: (any Error).self) { try await state.handle(.save(invalid), generation: state.generation) }
        }
        #expect(try await state.handle(.load, generation: state.generation) == .loaded(#"{"rows":[1]}"#))
        #expect(OCArtifactPageState.Request(["stateAction": "reset"]) == nil)
        #expect(OCArtifactPageState.Request(["stateAction": "load", "chat": "ses_other"]) == nil)
        #expect(OCArtifactPageState.Request(["stateAction": "save", "json": "{}"]) == .save("{}"))
    }

    @Test func deviceResetRejectsAnOldPagesSaveAndANewPageStartsEmpty() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "state.json")
        let state = OCArtifactPageState(file: file)
        let previous = state.generation
        _ = try await state.handle(.save(#"{"moved":true}"#), generation: previous)
        try await state.reset()
        #expect(!state.hasSavedState && state.generation != previous)
        await #expect(throws: (any Error).self) { try await state.handle(.save(#"{"stale":true}"#), generation: previous) }
        let reopened = OCArtifactPageState(file: file)
        #expect(try await reopened.handle(.load, generation: reopened.generation) == .loaded("null"))
    }

    @Test func aDiskFailureNeverAcknowledgesAnUnwrittenSave() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let blocked = folder.appending(path: "not-a-folder")
        try Data("unrelated".utf8).write(to: blocked)
        let state = OCArtifactPageState(file: blocked.appending(path: "state.json"))
        await #expect(throws: (any Error).self) { try await state.handle(.save("{}"), generation: state.generation) }
        #expect(!state.hasSavedState)
        #expect(try Data(contentsOf: blocked) == Data("unrelated".utf8))
    }
}

private extension OCArtifactPageState {
    func handle(_ request: Request, generation: UUID) async throws -> Reply {
        try await withCheckedThrowingContinuation { result in
            receive(request, generation: generation) { result.resume(with: $0) }
        }
    }
}
